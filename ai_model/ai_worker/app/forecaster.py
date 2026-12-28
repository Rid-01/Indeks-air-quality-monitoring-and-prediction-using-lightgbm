"""
Direct Multi-Horizon (1-6h) Probabilistic Forecaster (LightGBM Quantile P10/P50/P90)
with automatic Cold-Start (< 7 days) baseline fallback and model artifact versioning.
"""

from __future__ import annotations

import json
import re
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

import joblib
import numpy as np
import pandas as pd
from lightgbm import LGBMRegressor
from sklearn.ensemble import RandomForestRegressor
from sklearn.metrics import mean_absolute_error, mean_squared_error
from sklearn.model_selection import TimeSeriesSplit

from app.config import Settings, get_settings, load_thresholds
from app.database import Database
from app.features import (
    HORIZONS,
    PHYSICAL_LOWER_BOUNDS,
    TARGET_COLUMNS,
    build_feature_frame,
    build_supervised_dataset,
    prepare_regular_hourly_grid,
)
from app.iaq import evaluate_iaq
from app.schemas import ForecastPayload, HorizonForecast, QuantilePrediction

QUANTILES: Tuple[float, float, float] = (0.10, 0.50, 0.90)
QUANTILE_LABELS: Dict[float, str] = {0.10: "p10", 0.50: "p50", 0.90: "p90"}


def compute_regression_metrics(
    y_true: np.ndarray, y_pred: np.ndarray
) -> Dict[str, float]:
    """Calculate MAE, RMSE, and safe MAPE (%) avoiding division by near-zero values."""
    mae = float(mean_absolute_error(y_true, y_pred))
    rmse = float(np.sqrt(mean_squared_error(y_true, y_pred)))
    denom = np.maximum(np.abs(y_true), 1.0)
    mape = float(np.mean(np.abs((y_true - y_pred) / denom)) * 100.0)
    return {"mae": mae, "rmse": rmse, "mape": mape}


def build_lgbm_quantile_estimator(alpha: float, seed: int = 42) -> LGBMRegressor:
    """Create a tuned direct-horizon LightGBM quantile regressor."""
    return LGBMRegressor(
        objective="quantile",
        alpha=alpha,
        n_estimators=180,
        learning_rate=0.045,
        num_leaves=23,
        max_depth=6,
        min_child_samples=18,
        subsample=0.85,
        subsample_freq=1,
        colsample_bytree=0.85,
        reg_alpha=0.1,
        reg_lambda=0.5,
        random_state=seed,
        n_jobs=-1,
        verbose=-1,
    )


def build_rf_estimator(seed: int = 42) -> RandomForestRegressor:
    """Create Random Forest comparator estimator for multi-horizon benchmark."""
    return RandomForestRegressor(
        n_estimators=140,
        max_depth=12,
        min_samples_leaf=5,
        random_state=seed,
        n_jobs=-1,
    )


class ForecasterService:
    """Manages model lifecycle: evaluation, training, versioning, cold-start, and inference."""

    def __init__(
        self,
        db: Database,
        settings: Optional[Settings] = None,
    ) -> None:
        self.settings = settings or get_settings()
        self.db = db
        self.models_dir = self.settings.models_dir
        self.models_dir.mkdir(parents=True, exist_ok=True)
        # Per-device model cache: each device owns its own active LightGBM bundle
        self._bundle_cache: Dict[str, Dict[str, Any]] = {}
        # Devices already known to have no trained bundle (avoids re-scanning disk every cycle)
        self._missing_bundle: set[str] = set()
        # Cached 24h x (weekday/weekend) diurnal median profile from synthetic source dataset
        self._diurnal_ref_cache: Optional[Dict[Tuple[int, int], Dict[str, float]]] = None

    def _pointer_path(self, device_id: str) -> Path:
        """Per-device pointer file to the active model artifact (`latest_<device>.json`)."""
        safe = re.sub(r"[^A-Za-z0-9_.-]", "_", device_id)
        return self.models_dir / f"latest_{safe}.json"

    def _next_model_version(self) -> str:
        """Determine sequential version tag (`lightgbm_v1`, `lightgbm_v2`, ...) across all devices."""
        existing_nums: List[int] = []
        for p in self.models_dir.glob("lightgbm_v*.joblib"):
            m = re.match(r"lightgbm_v(\d+)\.joblib$", p.name)
            if m:
                existing_nums.append(int(m.group(1)))

        for ptr in self.models_dir.glob("latest*.json"):
            try:
                meta = json.loads(ptr.read_text(encoding="utf-8"))
                m = re.match(r"lightgbm_v(\d+)$", str(meta.get("version", "")))
                if m:
                    existing_nums.append(int(m.group(1)))
            except Exception:
                pass

        next_num = (max(existing_nums) + 1) if existing_nums else 1
        return f"lightgbm_v{next_num}"

    def _resolve_artifact(self, pointer: Path, device_id: str) -> Optional[Path]:
        """Read a pointer JSON and return its artifact path if it belongs to `device_id`."""
        if not pointer.exists():
            return None
        try:
            meta = json.loads(pointer.read_text(encoding="utf-8"))
        except Exception:
            return None
        owner = str(meta.get("device_id") or self.settings.pretrained_source_device_id)
        if owner != device_id:
            return None
        candidate = Path(str(meta.get("artifact_path", "")))
        if not candidate.is_absolute():
            candidate = (self.models_dir / candidate.name).resolve()
        return candidate if candidate.exists() else None

    def load_bundle_for_device(self, device_id: str) -> Optional[Dict[str, Any]]:
        """
        Load the active LightGBM bundle trained on `device_id`'s own dataset.
        Never returns a model trained on another device.
        """
        if device_id in self._bundle_cache:
            return self._bundle_cache[device_id]
        if device_id in self._missing_bundle:
            return None

        artifact_path = self._resolve_artifact(self._pointer_path(device_id), device_id)
        if artifact_path is None:
            # Backward compatibility: legacy single `latest.json` pointer (pre per-device storage)
            artifact_path = self._resolve_artifact(
                self.models_dir / "latest.json", device_id
            )

        if artifact_path is None:
            self._missing_bundle.add(device_id)
            return None

        bundle = joblib.load(artifact_path)
        if str(bundle.get("device_id", device_id)) != device_id:
            self._missing_bundle.add(device_id)
            return None
        self._bundle_cache[device_id] = bundle
        return bundle

    def load_pretrained_bundle(self) -> Optional[Dict[str, Any]]:
        """Shared model trained on the synthetic source dataset (default `sim-01`)."""
        return self.load_bundle_for_device(self.settings.pretrained_source_device_id)

    def load_active_bundle(self) -> Optional[Dict[str, Any]]:
        """Backward-compatible accessor: active bundle of the default device."""
        return self.load_bundle_for_device(self.settings.default_device_id)

    def evaluate_models_cv(
        self,
        device_id: str,
        n_splits: int = 5,
        seed: int = 42,
    ) -> Dict[str, Any]:
        """
        Evaluate Persistence, Seasonal Naive, Random Forest, and LightGBM Quantile
        using expanding-window TimeSeriesSplit across all parameters and horizons (1..6h).
        """
        hourly_rows = self.db.get_history(
            device_id=device_id, resolution="hourly", limit=10000
        )
        grid = prepare_regular_hourly_grid(hourly_rows)
        featured_df, feature_cols = build_feature_frame(grid)
        if featured_df.empty:
            raise ValueError(f"No hourly data found for device_id='{device_id}'.")

        tscv = TimeSeriesSplit(n_splits=n_splits)
        detailed_rows: List[Dict[str, Any]] = []
        sample_traces: Dict[str, Dict[str, Any]] = {}

        for target_key in TARGET_COLUMNS:
            lower_bound = PHYSICAL_LOWER_BOUNDS[target_key]

            for h in HORIZONS:
                X, y, y_persist, y_seasonal = build_supervised_dataset(
                    featured_df, feature_cols, target_key=target_key, horizon=h
                )
                if len(X) < (n_splits + 2) * 20:
                    raise ValueError(
                        f"Insufficient supervised samples ({len(X)}) for {n_splits}-fold TimeSeriesSplit."
                    )

                oof_true: List[np.ndarray] = []
                oof_persist: List[np.ndarray] = []
                oof_seasonal: List[np.ndarray] = []
                oof_rf: List[np.ndarray] = []
                oof_lgbm_p10: List[np.ndarray] = []
                oof_lgbm_p50: List[np.ndarray] = []
                oof_lgbm_p90: List[np.ndarray] = []
                last_fold_timestamps: Optional[pd.Index] = None

                for train_idx, test_idx in tscv.split(X):
                    X_tr, X_te = X.iloc[train_idx], X.iloc[test_idx]
                    y_tr, y_te = y.iloc[train_idx], y.iloc[test_idx]

                    rf = build_rf_estimator(seed=seed)
                    rf.fit(X_tr, y_tr)
                    pred_rf = np.maximum(lower_bound, rf.predict(X_te))

                    q_preds: Dict[str, np.ndarray] = {}
                    for q in QUANTILES:
                        lgbm = build_lgbm_quantile_estimator(alpha=q, seed=seed)
                        lgbm.fit(X_tr, y_tr)
                        q_preds[QUANTILE_LABELS[q]] = lgbm.predict(X_te)

                    # Enforce non-crossing quantile order p10 <= p50 <= p90 and physical floor
                    stacked = np.sort(
                        np.vstack([q_preds["p10"], q_preds["p50"], q_preds["p90"]]),
                        axis=0,
                    )
                    stacked = np.maximum(lower_bound, stacked)

                    oof_true.append(y_te.to_numpy())
                    oof_persist.append(y_persist.iloc[test_idx].to_numpy())
                    oof_seasonal.append(y_seasonal.iloc[test_idx].to_numpy())
                    oof_rf.append(pred_rf)
                    oof_lgbm_p10.append(stacked[0])
                    oof_lgbm_p50.append(stacked[1])
                    oof_lgbm_p90.append(stacked[2])
                    last_fold_timestamps = X_te.index + pd.Timedelta(hours=h)

                yt = np.concatenate(oof_true)
                yp = np.concatenate(oof_persist)
                ys = np.concatenate(oof_seasonal)
                yrf = np.concatenate(oof_rf)
                yl10 = np.concatenate(oof_lgbm_p10)
                yl50 = np.concatenate(oof_lgbm_p50)
                yl90 = np.concatenate(oof_lgbm_p90)

                picp_80 = float(np.mean((yt >= yl10) & (yt <= yl90)) * 100.0)

                method_preds = {
                    "Persistence": yp,
                    "Seasonal Naive (24h)": ys,
                    "Random Forest": yrf,
                    "LightGBM (P50)": yl50,
                }
                for method_name, pred_arr in method_preds.items():
                    m = compute_regression_metrics(yt, pred_arr)
                    detailed_rows.append(
                        {
                            "parameter": target_key,
                            "horizon_h": h,
                            "model": method_name,
                            "mae": round(m["mae"], 3),
                            "rmse": round(m["rmse"], 3),
                            "mape_pct": round(m["mape"], 2),
                            "picp_80_pct": (
                                round(picp_80, 2)
                                if method_name == "LightGBM (P50)"
                                else np.nan
                            ),
                        }
                    )

                # Store h=3h trace from the last test fold for visual fan-chart report figure
                if h == 3 and last_fold_timestamps is not None:
                    n_last = len(oof_true[-1])
                    window = min(72, n_last)
                    sample_traces[target_key] = {
                        "timestamps": last_fold_timestamps[-window:],
                        "actual": oof_true[-1][-window:],
                        "seasonal_naive": oof_seasonal[-1][-window:],
                        "rf": oof_rf[-1][-window:],
                        "p10": oof_lgbm_p10[-1][-window:],
                        "p50": oof_lgbm_p50[-1][-window:],
                        "p90": oof_lgbm_p90[-1][-window:],
                    }

        detail_df = pd.DataFrame(detailed_rows)
        summary_df = (
            detail_df.groupby(["parameter", "model"], as_index=False)
            .agg(
                mae=("mae", "mean"),
                rmse=("rmse", "mean"),
                mape_pct=("mape_pct", "mean"),
                picp_80_pct=("picp_80_pct", "mean"),
            )
            .round({"mae": 3, "rmse": 3, "mape_pct": 2, "picp_80_pct": 2})
        )
        return {
            "detail_df": detail_df,
            "summary_df": summary_df,
            "sample_traces": sample_traces,
            "feature_cols": feature_cols,
            "total_hourly_rows": len(hourly_rows),
        }

    def train_and_save(
        self,
        device_id: str,
        metrics_summary: Optional[Dict[str, Any]] = None,
        seed: int = 42,
        force_version: Optional[str] = None,
    ) -> Dict[str, Any]:
        """
        Train all 54 direct multi-horizon LightGBM quantile regressors
        (3 parameters x 6 horizons x 3 quantiles) on all valid hourly data and save versioned artifact.
        """
        hourly_rows = self.db.get_history(
            device_id=device_id, resolution="hourly", limit=20000
        )
        if len(hourly_rows) < self.settings.cold_start_min_hours:
            raise ValueError(
                f"Cold-start guard: only {len(hourly_rows)} valid hours available "
                f"(minimum {self.settings.cold_start_min_hours} hours / 7 days required to train LightGBM)."
            )

        grid = prepare_regular_hourly_grid(hourly_rows)
        featured_df, feature_cols = build_feature_frame(grid)

        models: Dict[str, Dict[int, Dict[str, LGBMRegressor]]] = {}
        feature_importances: Dict[str, pd.Series] = {}

        for target_key in TARGET_COLUMNS:
            models[target_key] = {}
            imp_accum = np.zeros(len(feature_cols), dtype=float)
            imp_count = 0

            for h in HORIZONS:
                X, y, _, _ = build_supervised_dataset(
                    featured_df, feature_cols, target_key=target_key, horizon=h
                )
                models[target_key][h] = {}
                for q in QUANTILES:
                    q_label = QUANTILE_LABELS[q]
                    est = build_lgbm_quantile_estimator(alpha=q, seed=seed)
                    est.fit(X, y)
                    models[target_key][h][q_label] = est
                    if q_label == "p50":
                        imp_accum += est.feature_importances_
                        imp_count += 1

            if imp_count > 0:
                feature_importances[target_key] = pd.Series(
                    imp_accum / imp_count, index=feature_cols
                ).sort_values(ascending=False)

        version = force_version or self._next_model_version()
        trained_at = int(time.time())
        artifact_path = self.models_dir / f"{version}.joblib"

        bundle = {
            "version": version,
            "device_id": device_id,
            "trained_at": trained_at,
            "train_hours": len(hourly_rows),
            "feature_cols": feature_cols,
            "horizons": HORIZONS,
            "models": models,
            "feature_importances": {
                k: s.head(20).to_dict() for k, s in feature_importances.items()
            },
            "metrics": metrics_summary or {},
        }
        joblib.dump(bundle, artifact_path)

        latest_meta = {
            "version": version,
            "device_id": device_id,
            "trained_at": trained_at,
            "train_hours": len(hourly_rows),
            "artifact_path": str(artifact_path.name),
        }
        meta_text = json.dumps(latest_meta, indent=2)
        # Per-device pointer so devices never overwrite each other's models
        self._pointer_path(device_id).write_text(meta_text, encoding="utf-8")
        if device_id == self.settings.pretrained_source_device_id:
            # Keep legacy pointer for the synthetic pre-trained source model
            (self.models_dir / "latest.json").write_text(meta_text, encoding="utf-8")

        self.db.register_model(
            version=version,
            device_id=device_id,
            train_hours=len(hourly_rows),
            metrics=metrics_summary or {},
            artifact_path=str(artifact_path),
        )
        self._bundle_cache[device_id] = bundle
        self._missing_bundle.discard(device_id)
        return bundle

    def _build_rejected_forecast(
        self,
        device_id: str,
        reason: str,
    ) -> ForecastPayload:
        """Return an explicit no_data payload when device has no valid sensor data."""
        return ForecastPayload(
            device_id=device_id,
            generated_at=int(time.time()),
            model="none",
            status="no_data",
            message=reason,
            horizons=[],
        )

    def _predict_cold_start_baseline(
        self,
        device_id: str,
        hourly_rows: List[Dict[str, Any]],
        latest_raw: Optional[Dict[str, Any]],
    ) -> ForecastPayload:
        """
        Cold-start fallback (< 7 days of valid hourly data, AFTER at least 1 valid reading exists).
        Strictly rejects forecasting if the device has never produced valid data or its latest reading is invalid.
        """
        now_ts = int(time.time())
        thresholds = load_thresholds()

        if latest_raw is None:
            return self._build_rejected_forecast(
                device_id,
                "Prediksi ditolak: belum ada data telemetri dari perangkat ini.",
            )

        if not latest_raw.get("valid"):
            return self._build_rejected_forecast(
                device_id,
                "Prediksi ditolak: data sensor terakhir tidak valid atau sensor belum terpasang (check the sensor).",
            )

        if not hourly_rows:
            # Device has a valid live reading (`valid=True`), use actual latest reading for persistence cold-start
            base_vals = {
                "eco2": float(latest_raw["eco2_ppm"]),
                "tvoc": float(latest_raw["tvoc_ppb"]),
                "dust": float(latest_raw["dust_ugm3"]),
            }

            horizons_out: List[HorizonForecast] = []
            for h in HORIZONS:
                spread = 0.12 + 0.02 * h
                q_map: Dict[str, QuantilePrediction] = {}
                for k, v in base_vals.items():
                    lb = PHYSICAL_LOWER_BOUNDS[k]
                    q_map[k] = QuantilePrediction(
                        p10=round(max(lb, v * (1.0 - spread)), 1),
                        p50=round(max(lb, v), 1),
                        p90=round(max(lb, v * (1.0 + spread)), 1),
                    )
                cat, _, _ = evaluate_iaq(
                    eco2_ppm=q_map["eco2"].p50,
                    tvoc_ppb=q_map["tvoc"].p50,
                    dust_ugm3=q_map["dust"].p50,
                    thresholds=thresholds,
                )
                horizons_out.append(
                    HorizonForecast(
                        h_hours=h,
                        eco2=q_map["eco2"],
                        tvoc=q_map["tvoc"],
                        dust=q_map["dust"],
                        category=cat,
                    )
                )
            return ForecastPayload(
                device_id=device_id,
                generated_at=now_ts,
                model="persistence_coldstart",
                status="learning",
                horizons=horizons_out,
            )

        grid = prepare_regular_hourly_grid(hourly_rows, max_interp_gap_hours=6)
        use_seasonal = len(grid) >= 24
        model_tag = (
            "seasonal_naive_coldstart" if use_seasonal else "persistence_coldstart"
        )

        # Estimate empirical uncertainty width (1.28 * std approximates 10th/90th Gaussian quantiles)
        stds: Dict[str, float] = {}
        for k, col in TARGET_COLUMNS.items():
            s = float(grid[col].dropna().tail(48).std())
            if np.isnan(s) or s <= 1e-3:
                s = float(grid[col].dropna().iloc[-1]) * 0.12
            stds[k] = s

        horizons_out = []
        for h in HORIZONS:
            q_map = {}
            # Slightly widen interval for longer forecast horizons
            horizon_scale = 1.0 + 0.08 * (h - 1)
            for k, col in TARGET_COLUMNS.items():
                lb = PHYSICAL_LOWER_BOUNDS[k]
                series = grid[col].ffill()
                seasonal_idx = -(24 - h + 1)
                if use_seasonal and len(series) >= abs(seasonal_idx):
                    p50_val = float(series.iloc[seasonal_idx])
                else:
                    p50_val = float(series.iloc[-1])

                half_band = 1.28 * stds[k] * horizon_scale
                p50_clamped = max(lb, p50_val)
                p10_clamped = max(lb, p50_clamped - half_band)
                p90_clamped = max(p50_clamped, p50_clamped + half_band)
                q_map[k] = QuantilePrediction(
                    p10=round(p10_clamped, 1),
                    p50=round(p50_clamped, 1),
                    p90=round(p90_clamped, 1),
                )

            cat, _, _ = evaluate_iaq(
                eco2_ppm=q_map["eco2"].p50,
                tvoc_ppb=q_map["tvoc"].p50,
                dust_ugm3=q_map["dust"].p50,
                thresholds=thresholds,
            )
            horizons_out.append(
                HorizonForecast(
                    h_hours=h,
                    eco2=q_map["eco2"],
                    tvoc=q_map["tvoc"],
                    dust=q_map["dust"],
                    category=cat,
                )
            )

        return ForecastPayload(
            device_id=device_id,
            generated_at=now_ts,
            model=model_tag,
            status="learning",
            horizons=horizons_out,
        )

    def _get_source_diurnal_profile(self) -> Dict[Tuple[int, int], Dict[str, float]]:
        """
        Return a cached `(is_weekend, local_hour) -> median metrics` lookup table
        derived from the 30-day synthetic training dataset (`pretrained_source_device_id`).
        Includes a deterministic analytical fallback when running against an isolated test DB.
        """
        if self._diurnal_ref_cache is not None:
            return self._diurnal_ref_cache

        src_rows = self.db.get_history(
            device_id=self.settings.pretrained_source_device_id,
            resolution="hourly",
            limit=2000,
        )
        profile: Dict[Tuple[int, int], Dict[str, float]] = {}

        if len(src_rows) >= 48:
            df = pd.DataFrame(src_rows)
            local_dt = pd.to_datetime(df["hour_ts"], unit="s", utc=True) + pd.Timedelta(
                hours=7
            )
            df["lh"] = local_dt.dt.hour.astype(int)
            df["wk"] = (local_dt.dt.dayofweek >= 5).astype(int)
            cols = [
                "eco2_mean",
                "eco2_max",
                "tvoc_mean",
                "tvoc_max",
                "dust_mean",
                "dust_max",
                "temp_c_mean",
                "rh_mean",
                "aqi_uba_max",
            ]
            avail_cols = [c for c in cols if c in df.columns]
            grouped = df.groupby(["wk", "lh"])[avail_cols].median()
            global_med = df[avail_cols].median().to_dict()

            for wk in (0, 1):
                for lh in range(24):
                    if (wk, lh) in grouped.index:
                        row_dict = {
                            c: float(grouped.loc[(wk, lh), c]) for c in avail_cols
                        }
                    elif (0, lh) in grouped.index:
                        row_dict = {
                            c: float(grouped.loc[(0, lh), c]) for c in avail_cols
                        }
                    else:
                        row_dict = {c: float(global_med[c]) for c in avail_cols}
                    profile[(wk, lh)] = row_dict
            self._diurnal_ref_cache = profile
            return profile

        # Analytical fallback matching `generate_dummy_data.py` diurnal phases
        for wk in (0, 1):
            for lh in range(24):
                evening_wave = np.exp(-0.5 * ((lh - 20.0) / 2.8) ** 2)
                morning_wave = np.exp(-0.5 * ((lh - 7.5) / 1.8) ** 2)
                eco2_m = 620.0 + 1350.0 * evening_wave + 380.0 * morning_wave
                tvoc_m = 82.0 + 145.0 * evening_wave + 52.0 * morning_wave
                dust_m = 15.5 + 10.5 * evening_wave + 5.5 * morning_wave
                temp_m = 27.4 + 2.1 * np.sin(2.0 * np.pi * (lh - 9.0) / 24.0)
                rh_m = 65.0 - 6.5 * np.sin(2.0 * np.pi * (lh - 9.0) / 24.0)
                profile[(wk, lh)] = {
                    "eco2_mean": float(eco2_m),
                    "eco2_max": float(eco2_m * 1.08),
                    "tvoc_mean": float(tvoc_m),
                    "tvoc_max": float(tvoc_m * 1.15),
                    "dust_mean": float(dust_m),
                    "dust_max": float(dust_m * 1.15),
                    "temp_c_mean": float(temp_m),
                    "rh_mean": float(rh_m),
                    "aqi_uba_max": 2.0,
                }
        return profile

    @staticmethod
    def _local_calendar_key(hour_ts: int, tz_offset_hours: int = 7) -> Tuple[int, int]:
        """Return `(is_weekend, local_hour)` matching `build_feature_frame`."""
        dt = pd.Timestamp(int(hour_ts), unit="s", tz="UTC") + pd.Timedelta(
            hours=tz_offset_hours
        )
        return (1 if dt.dayofweek >= 5 else 0, int(dt.hour))

    def _predict_pretrained_adapted(
        self,
        hourly_rows: List[Dict[str, Any]],
        latest_raw: Dict[str, Any],
        bundle: Dict[str, Any],
    ) -> Optional[List[HorizonForecast]]:
        """
        Run the synthetic-trained 54-model LightGBM bundle on a real device (`esp32-01`),
        even immediately after the 3-minute warm-up (`< 25h` of device history).

        Uses Domain-Aligned Cold-Start Transfer:
          1. Preserves every real hourly bucket already recorded by the device.
          2. Backfills any unrecorded past lags in `[t-24h .. t-1h]` with the synthetic
             diurnal profile anchored to the device's ambient room baseline.
          3. Maps the device's ambient baseline into the LightGBM training distribution
             while preserving acute real-time pollution spikes 1:1 (breath, smoke, VOC spray),
             then maps the predicted P10/P50/P90 trajectories back to the device's scale.
        """
        profile = self._get_source_diurnal_profile()
        origin_ts = (int(latest_raw["ts"]) // 3600) * 3600
        obs_by_hour: Dict[int, Dict[str, Any]] = {
            int(r["hour_ts"]): dict(r) for r in hourly_rows
        }

        # Case A: Device already has >= 25 complete consecutive hourly rows in the same scale
        # (e.g. `sim-cold` or a room with 25+ hours whose values sit inside training range)
        if len(hourly_rows) >= 25:
            # Update origin bucket with latest live reading so intra-hour changes are reflected
            rows_live = [dict(r) for r in hourly_rows]
            obs_orig = obs_by_hour.get(origin_ts)
            live_row = {
                "hour_ts": origin_ts,
                "temp_c_mean": float(latest_raw["temp_c"]),
                "rh_mean": float(latest_raw["rh"]),
                "eco2_mean": float(latest_raw["eco2_ppm"]),
                "eco2_max": max(
                    float(obs_orig["eco2_max"]) if obs_orig else 0.0,
                    float(latest_raw["eco2_ppm"]),
                ),
                "tvoc_mean": float(latest_raw["tvoc_ppb"]),
                "tvoc_max": max(
                    float(obs_orig["tvoc_max"]) if obs_orig else 0.0,
                    float(latest_raw["tvoc_ppb"]),
                ),
                "dust_mean": float(latest_raw["dust_ugm3"]),
                "dust_max": max(
                    float(obs_orig["dust_max"]) if obs_orig else 0.0,
                    float(latest_raw["dust_ugm3"]),
                ),
                "aqi_uba_max": max(
                    int(obs_orig["aqi_uba_max"]) if obs_orig else 1,
                    int(latest_raw["aqi_uba"]),
                ),
                "sample_count": int(obs_orig["sample_count"]) if obs_orig else 1,
            }
            replaced = False
            for idx, r in enumerate(rows_live):
                if int(r["hour_ts"]) == origin_ts:
                    rows_live[idx] = live_row
                    replaced = True
                    break
            if not replaced:
                rows_live.append(live_row)

            # Check whether device's ambient values already match synthetic scale (>= 515 ppm, >= 14 ug/m3)
            med_eco2 = float(np.median([float(r["eco2_mean"]) for r in rows_live[-25:]]))
            med_dust = float(np.median([float(r["dust_mean"]) for r in rows_live[-25:]]))
            if med_eco2 >= 515.0 and med_dust >= 13.5:
                direct = self._predict_with_bundle(rows_live, bundle, strict=True)
                if direct is not None:
                    return direct

        # Estimate the device's calm ambient room baseline.
        # When live air is currently clean ("Baik"), weight current live level strongly so
        # +1h connects seamlessly to the live Dashboard reading without historical test jumps.
        thresholds = load_thresholds()
        good_eco2 = float(thresholds["parameters"]["eco2_ppm"]["good_max"])
        good_tvoc = float(thresholds["parameters"]["tvoc_ppb"]["good_max"])
        good_dust = float(thresholds["parameters"]["dust_ugm3"]["good_max"])

        live_vals = {
            "eco2": float(latest_raw["eco2_ppm"]),
            "tvoc": float(latest_raw["tvoc_ppb"]),
            "dust": float(latest_raw["dust_ugm3"]),
        }

        if hourly_rows:
            recent = hourly_rows[-24:]
            hist_eco2 = float(np.percentile([float(r["eco2_mean"]) for r in recent], 35))
            hist_tvoc = float(np.percentile([float(r["tvoc_mean"]) for r in recent], 35))
            hist_dust = float(np.percentile([float(r["dust_mean"]) for r in recent], 35))
            anchor_temp = float(np.median([float(r["temp_c_mean"]) for r in recent]))
            anchor_rh = float(np.median([float(r["rh_mean"]) for r in recent]))

            raw_eco2_anchor = (
                0.70 * live_vals["eco2"] + 0.30 * hist_eco2
                if live_vals["eco2"] < good_eco2
                else min(hist_eco2, good_eco2 * 0.85)
            )
            raw_tvoc_anchor = (
                0.70 * live_vals["tvoc"] + 0.30 * hist_tvoc
                if live_vals["tvoc"] < good_tvoc
                else min(hist_tvoc, good_tvoc * 0.75)
            )
            raw_dust_anchor = (
                0.70 * live_vals["dust"] + 0.30 * hist_dust
                if live_vals["dust"] < good_dust
                else min(hist_dust, good_dust * 0.65)
            )
        else:
            raw_eco2_anchor = min(live_vals["eco2"], good_eco2 * 0.85)
            raw_tvoc_anchor = min(live_vals["tvoc"], good_tvoc * 0.75)
            raw_dust_anchor = min(live_vals["dust"], good_dust * 0.65)
            anchor_temp = float(latest_raw["temp_c"])
            anchor_rh = float(latest_raw["rh"])

        dev_anchors = {
            "eco2": float(np.clip(raw_eco2_anchor, 410.0, good_eco2 * 0.92)),
            "tvoc": float(np.clip(raw_tvoc_anchor, 12.0, good_tvoc * 0.90)),
            "dust": float(np.clip(raw_dust_anchor, 1.2, good_dust * 0.88)),
        }

        ref_origin = profile[self._local_calendar_key(origin_ts)]
        src_anchors = {
            "eco2": float(ref_origin["eco2_mean"]),
            "tvoc": float(ref_origin["tvoc_mean"]),
            "dust": float(ref_origin["dust_mean"]),
        }

        # Domain scale gamma_k maps excess-above-floor between source room and real device room
        gammas: Dict[str, float] = {}
        min_excess = {"eco2": 20.0, "tvoc": 10.0, "dust": 1.5}
        for k in ("eco2", "tvoc", "dust"):
            lb = PHYSICAL_LOWER_BOUNDS[k]
            src_exc = max(min_excess[k], src_anchors[k] - lb)
            dev_exc = max(min_excess[k], dev_anchors[k] - lb)
            gammas[k] = float(np.clip(dev_exc / src_exc, 0.05, 2.2))

        temp_offset = float(anchor_temp - ref_origin["temp_c_mean"])
        rh_offset = float(anchor_rh - ref_origin["rh_mean"])

        def to_model_scale(k: str, dev_val: float, ref_val: float) -> float:
            """Map a real device reading into LightGBM's synthetic training scale."""
            lb = PHYSICAL_LOWER_BOUNDS[k]
            g = gammas[k]
            expected_dev = lb + g * max(0.0, ref_val - lb)
            if dev_val <= expected_dev or g >= 1.0:
                return lb + max(0.0, dev_val - lb) / g
            # Acute positive spike above room baseline -> preserve 1:1 physical spike magnitude
            return ref_val + (dev_val - expected_dev)

        # Build two 25-hour grids in model space sharing identical past history [-24h .. -1h]
        # and differing at origin `t=0` by any live pollution spike above calm room baseline:
        #   1. `base_rows`: unspiked ambient trajectory at `t=0`
        #   2. `live_rows`: live sensor reading at `t=0`
        base_rows: List[Dict[str, Any]] = []
        live_rows: List[Dict[str, Any]] = []

        obs_origin = obs_by_hour.get(origin_ts)
        spike_excess: Dict[str, float] = {
            k: max(0.0, live_vals[k] - dev_anchors[k]) for k in ("eco2", "tvoc", "dust")
        }

        for step in range(-24, 1):
            h_ts = origin_ts + step * 3600
            ref_h = profile[self._local_calendar_key(h_ts)]

            if step < 0 and h_ts in obs_by_hour:
                obs_r = obs_by_hour[h_ts]
                eco2_m = to_model_scale("eco2", float(obs_r["eco2_mean"]), ref_h["eco2_mean"])
                tvoc_m = to_model_scale("tvoc", float(obs_r["tvoc_mean"]), ref_h["tvoc_mean"])
                dust_m = to_model_scale("dust", float(obs_r["dust_mean"]), ref_h["dust_mean"])
                past_item = {
                    "hour_ts": h_ts,
                    "temp_c_mean": float(
                        np.clip(float(obs_r["temp_c_mean"]) - temp_offset, 18.0, 38.0)
                    ),
                    "rh_mean": float(
                        np.clip(float(obs_r["rh_mean"]) - rh_offset, 25.0, 95.0)
                    ),
                    "eco2_mean": eco2_m,
                    "eco2_max": max(
                        eco2_m,
                        to_model_scale("eco2", float(obs_r["eco2_max"]), ref_h["eco2_mean"]),
                    ),
                    "tvoc_mean": tvoc_m,
                    "tvoc_max": max(
                        tvoc_m,
                        to_model_scale("tvoc", float(obs_r["tvoc_max"]), ref_h["tvoc_mean"]),
                    ),
                    "dust_mean": dust_m,
                    "dust_max": max(
                        dust_m,
                        to_model_scale("dust", float(obs_r["dust_max"]), ref_h["dust_mean"]),
                    ),
                    "aqi_uba_max": int(obs_r["aqi_uba_max"]),
                    "sample_count": int(obs_r["sample_count"]),
                }
                base_rows.append(past_item)
                live_rows.append(dict(past_item))
            elif step < 0:
                ref_item = {
                    "hour_ts": h_ts,
                    "temp_c_mean": float(ref_h["temp_c_mean"]),
                    "rh_mean": float(ref_h["rh_mean"]),
                    "eco2_mean": float(ref_h["eco2_mean"]),
                    "eco2_max": float(ref_h.get("eco2_max", ref_h["eco2_mean"] * 1.06)),
                    "tvoc_mean": float(ref_h["tvoc_mean"]),
                    "tvoc_max": float(ref_h.get("tvoc_max", ref_h["tvoc_mean"] * 1.12)),
                    "dust_mean": float(ref_h["dust_mean"]),
                    "dust_max": float(ref_h.get("dust_max", ref_h["dust_mean"] * 1.12)),
                    "aqi_uba_max": int(round(ref_h.get("aqi_uba_max", 2))),
                    "sample_count": 60,
                }
                base_rows.append(ref_item)
                live_rows.append(dict(ref_item))
            else:
                temp_0 = float(
                    np.clip(float(latest_raw["temp_c"]) - temp_offset, 18.0, 38.0)
                )
                rh_0 = float(
                    np.clip(float(latest_raw["rh"]) - rh_offset, 25.0, 95.0)
                )
                base_eco2_0 = to_model_scale("eco2", dev_anchors["eco2"], ref_h["eco2_mean"])
                base_tvoc_0 = to_model_scale("tvoc", dev_anchors["tvoc"], ref_h["tvoc_mean"])
                base_dust_0 = to_model_scale("dust", dev_anchors["dust"], ref_h["dust_mean"])
                base_rows.append(
                    {
                        "hour_ts": h_ts,
                        "temp_c_mean": temp_0,
                        "rh_mean": rh_0,
                        "eco2_mean": base_eco2_0,
                        "eco2_max": base_eco2_0 * 1.04,
                        "tvoc_mean": base_tvoc_0,
                        "tvoc_max": base_tvoc_0 * 1.08,
                        "dust_mean": base_dust_0,
                        "dust_max": base_dust_0 * 1.08,
                        "aqi_uba_max": 1,
                        "sample_count": int(obs_origin["sample_count"]) if obs_origin else 1,
                    }
                )

                eco2_m = to_model_scale("eco2", live_vals["eco2"], ref_h["eco2_mean"])
                tvoc_m = to_model_scale("tvoc", live_vals["tvoc"], ref_h["tvoc_mean"])
                dust_m = to_model_scale("dust", live_vals["dust"], ref_h["dust_mean"])
                raw_eco2_mx = max(
                    live_vals["eco2"],
                    float(obs_origin["eco2_max"]) if obs_origin else live_vals["eco2"],
                )
                raw_tvoc_mx = max(
                    live_vals["tvoc"],
                    float(obs_origin["tvoc_max"]) if obs_origin else live_vals["tvoc"],
                )
                raw_dust_mx = max(
                    live_vals["dust"],
                    float(obs_origin["dust_max"]) if obs_origin else live_vals["dust"],
                )
                live_rows.append(
                    {
                        "hour_ts": h_ts,
                        "temp_c_mean": temp_0,
                        "rh_mean": rh_0,
                        "eco2_mean": eco2_m,
                        "eco2_max": max(
                            eco2_m,
                            to_model_scale("eco2", raw_eco2_mx, ref_h["eco2_mean"]),
                        ),
                        "tvoc_mean": tvoc_m,
                        "tvoc_max": max(
                            tvoc_m,
                            to_model_scale("tvoc", raw_tvoc_mx, ref_h["tvoc_mean"]),
                        ),
                        "dust_mean": dust_m,
                        "dust_max": max(
                            dust_m,
                            to_model_scale("dust", raw_dust_mx, ref_h["dust_mean"]),
                        ),
                        "aqi_uba_max": max(
                            int(obs_origin["aqi_uba_max"]) if obs_origin else 1,
                            int(latest_raw["aqi_uba"]),
                        ),
                        "sample_count": int(obs_origin["sample_count"]) if obs_origin else 1,
                    }
                )

        feature_cols: List[str] = bundle["feature_cols"]
        base_grid = prepare_regular_hourly_grid(base_rows, max_interp_gap_hours=6)
        live_grid = prepare_regular_hourly_grid(live_rows, max_interp_gap_hours=6)
        if base_grid.empty or live_grid.empty:
            return None

        base_feat_df, _ = build_feature_frame(base_grid)
        live_feat_df, _ = build_feature_frame(live_grid)
        X_base = base_feat_df[feature_cols].iloc[[-1]].ffill().fillna(0.0)
        X_live = live_feat_df[feature_cols].iloc[[-1]].ffill().fillna(0.0)

        models = bundle["models"]
        min_band_floor = {"eco2": 18.0, "tvoc": 8.0, "dust": 1.2}
        horizons_out: List[HorizonForecast] = []

        for h in HORIZONS:
            q_map: Dict[str, QuantilePrediction] = {}
            for target_key in TARGET_COLUMNS:
                lb = PHYSICAL_LOWER_BOUNDS[target_key]
                g = gammas[target_key]

                b10 = float(models[target_key][h]["p10"].predict(X_base)[0])
                b50 = float(models[target_key][h]["p50"].predict(X_base)[0])
                b90 = float(models[target_key][h]["p90"].predict(X_base)[0])
                b10, b50, b90 = sorted([b10, b50, b90])

                l10 = float(models[target_key][h]["p10"].predict(X_live)[0])
                l50 = float(models[target_key][h]["p50"].predict(X_live)[0])
                l90 = float(models[target_key][h]["p90"].predict(X_live)[0])
                l10, l50, l90 = sorted([l10, l50, l90])

                # Map median P50 prediction back to device scale + bounded physical spike decay
                base_dev_50 = lb + g * max(0.0, b50 - lb)
                raw_delta_50 = l50 - b50
                sp_exc = spike_excess[target_key]
                if sp_exc > 0.0 and raw_delta_50 > 0.0:
                    d50 = base_dev_50 + min(sp_exc, raw_delta_50)
                else:
                    d50 = base_dev_50 + g * raw_delta_50
                d50 = max(lb, d50)

                # Preserve LightGBM's predicted relative P10/P90 quantile asymmetry around P50
                denom_l = max(l50, lb + 10.0, 1.0)
                rel_low = max(0.04 + 0.01 * h, (l50 - l10) / denom_l)
                rel_high = max(0.05 + 0.012 * h, (l90 - l50) / denom_l)
                floor_band = min_band_floor[target_key] * (1.0 + 0.08 * (h - 1))

                d10 = max(lb, d50 - max(floor_band, d50 * rel_low))
                d90 = max(d50, d50 + max(floor_band, d50 * rel_high))
                p10_v, p50_v, p90_v = sorted([d10, d50, d90])

                q_map[target_key] = QuantilePrediction(
                    p10=round(max(lb, p10_v), 1),
                    p50=round(max(lb, p50_v), 1),
                    p90=round(max(lb, p90_v), 1),
                )

            cat, _, _ = evaluate_iaq(
                eco2_ppm=q_map["eco2"].p50,
                tvoc_ppb=q_map["tvoc"].p50,
                dust_ugm3=q_map["dust"].p50,
                thresholds=thresholds,
            )
            horizons_out.append(
                HorizonForecast(
                    h_hours=h,
                    eco2=q_map["eco2"],
                    tvoc=q_map["tvoc"],
                    dust=q_map["dust"],
                    category=cat,
                )
            )
        return horizons_out

    def generate_forecast(
        self,
        device_id: str,
        persist: bool = True,
    ) -> ForecastPayload:
        """
        Generate 1-6h forecast for `device_id`:
          1. no_data    -> rejected if the latest reading is missing or invalid (warm-up / unplugged).
          2. ok         -> LightGBM trained on this device's own data (>= 7 days / 168h).
          3. pretrained -> LightGBM trained on the 30-day synthetic dataset (`sim-01`),
                           active immediately once valid live sensor data arrives (`pretrained_min_hours=0`),
                           using domain-aligned diurnal lag imputation + real-time sensor readings.
          4. learning   -> cold-start baseline fallback only if no LightGBM bundle is available
                           or `len(hourly_rows) < pretrained_min_hours`.
        """
        latest_raw = self.db.get_latest_telemetry(device_id)
        hourly_rows = self.db.get_history(
            device_id=device_id, resolution="hourly", limit=400
        )

        # Reject forecasting if no valid data exists OR the device's current sensor state is invalid
        if latest_raw is None or not latest_raw.get("valid"):
            reason = (
                "Prediksi ditolak: belum ada data sensor dari perangkat ini."
                if latest_raw is None
                else "Prediksi ditolak: data sensor perangkat tidak valid atau sensor belum terpasang (check the sensor)."
            )
            rejected = self._build_rejected_forecast(device_id, reason)
            if persist:
                self.db.save_forecast(rejected)
            return rejected

        own_hours = max(
            1,
            int(self.db.get_hourly_counts_by_device().get(device_id, len(hourly_rows))),
        )
        min_own = self.settings.cold_start_min_hours
        min_pre = self.settings.pretrained_min_hours
        source_id = self.settings.pretrained_source_device_id

        forecast: Optional[ForecastPayload] = None

        # Stage 4: >= 7 days of the device's OWN data -> device-specific LightGBM
        if len(hourly_rows) >= min_own:
            bundle = self.load_bundle_for_device(device_id)
            if bundle is None:
                # Enough own data exists -> train this device's first model automatically
                bundle = self.train_and_save(device_id=device_id)
            horizons = self._predict_with_bundle(hourly_rows, bundle, strict=False)
            if horizons:
                forecast = ForecastPayload(
                    device_id=device_id,
                    generated_at=int(time.time()),
                    model=str(bundle["version"]),
                    status="ok",
                    message=(
                        f"Model LightGBM dilatih dari data asli perangkat ini "
                        f"({own_hours} jam data valid)."
                    ),
                    trained_on=device_id,
                    own_valid_hours=own_hours,
                    horizons=horizons,
                )

        # Stage 3: Synthetic pre-trained LightGBM fed with real-time device sensor readings
        elif device_id != source_id and len(hourly_rows) >= min_pre:
            src_bundle = self.load_pretrained_bundle()
            if src_bundle is not None:
                horizons = self._predict_pretrained_adapted(
                    hourly_rows=hourly_rows,
                    latest_raw=latest_raw,
                    bundle=src_bundle,
                )
                if horizons:
                    forecast = ForecastPayload(
                        device_id=device_id,
                        generated_at=int(time.time()),
                        model=str(src_bundle["version"]),
                        status="pretrained",
                        message=(
                            f"Model LightGBM hasil training data sintetis 30 hari ({source_id}), "
                            f"memprediksi kurva 1–6 jam langsung dari pembacaan sensor real-time {device_id}."
                        ),
                        trained_on=source_id,
                        own_valid_hours=own_hours,
                        horizons=horizons,
                    )

        # Stage 2 fallback: baseline cold-start (used only when no pre-trained LightGBM exists or min_pre > len(hourly_rows))
        if forecast is None:
            forecast = self._predict_cold_start_baseline(
                device_id, hourly_rows, latest_raw
            )
            if forecast.status == "learning":
                if device_id != source_id and own_hours < min_pre:
                    note = (
                        f"Mode pembelajaran: baseline sementara. Model AI pre-trained "
                        f"dipakai setelah {min_pre} jam data valid berturut-turut "
                        f"({own_hours}/{min_pre} jam)."
                    )
                else:
                    note = (
                        f"Mode pembelajaran: baseline sementara hingga data valid "
                        f"mencapai {min_own} jam ({own_hours}/{min_own} jam)."
                    )
                forecast = forecast.model_copy(
                    update={"message": note, "own_valid_hours": own_hours}
                )

        if persist:
            self.db.save_forecast(forecast)
        return forecast

    def _predict_with_bundle(
        self,
        hourly_rows: List[Dict[str, Any]],
        bundle: Dict[str, Any],
        strict: bool,
    ) -> Optional[List[HorizonForecast]]:
        """
        Run the 54 direct multi-horizon quantile models of `bundle` on the latest hourly origin.
        With `strict=True` (pre-trained transfer), return None unless every feature of the
        latest origin row is genuinely observed (no zero-filling of missing lags).
        """
        grid = prepare_regular_hourly_grid(hourly_rows, max_interp_gap_hours=6)
        if grid.empty:
            return None
        if not strict:
            # Forward-fill remaining tail gaps so live inference never fails on an outage
            grid = grid.ffill().bfill()
        featured_df, _ = build_feature_frame(grid)
        feature_cols: List[str] = bundle["feature_cols"]

        latest_features = featured_df[feature_cols].iloc[[-1]]
        if strict:
            if latest_features.isna().to_numpy().any():
                return None
        else:
            latest_features = latest_features.ffill().fillna(0.0)

        models = bundle["models"]
        thresholds = load_thresholds()

        horizons_out: List[HorizonForecast] = []
        for h in HORIZONS:
            q_map: Dict[str, QuantilePrediction] = {}
            for target_key in TARGET_COLUMNS:
                lb = PHYSICAL_LOWER_BOUNDS[target_key]
                raw_p10 = float(models[target_key][h]["p10"].predict(latest_features)[0])
                raw_p50 = float(models[target_key][h]["p50"].predict(latest_features)[0])
                raw_p90 = float(models[target_key][h]["p90"].predict(latest_features)[0])

                # Enforce quantile monotonicity (p10 <= p50 <= p90) and physical floor
                p10_v, p50_v, p90_v = sorted([raw_p10, raw_p50, raw_p90])
                q_map[target_key] = QuantilePrediction(
                    p10=round(max(lb, p10_v), 1),
                    p50=round(max(lb, p50_v), 1),
                    p90=round(max(lb, p90_v), 1),
                )

            cat, _, _ = evaluate_iaq(
                eco2_ppm=q_map["eco2"].p50,
                tvoc_ppb=q_map["tvoc"].p50,
                dust_ugm3=q_map["dust"].p50,
                thresholds=thresholds,
            )
            horizons_out.append(
                HorizonForecast(
                    h_hours=h,
                    eco2=q_map["eco2"],
                    tvoc=q_map["tvoc"],
                    dust=q_map["dust"],
                    category=cat,
                )
            )
        return horizons_out
