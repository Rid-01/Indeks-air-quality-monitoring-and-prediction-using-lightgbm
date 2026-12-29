"""
Time-series feature engineering for 1-6 hour direct multi-horizon IAQ forecasting
using the 4 active sensor features: CO2 (`eco2`), Temperature (`temp_c`), Humidity (`rh`), and Dust (`dust`).

Constructs strictly causal features at origin hour `t`:
  - Lags: 1, 2, 3, 6, 12, 24 hours for targets (CO2, Dust) & covariates (Temp, RH)
  - Rolling statistics: rolling mean and std over 3, 6, 12, 24 hour windows
  - Trend differences (momentum): 1h, 3h, 6h, and 24h deltas
  - Cyclical calendar encodings: sin/cos of local hour-of-day and day-of-week + weekend flag
  - Environmental covariates: ambient temperature (C) and relative humidity (%)
"""

from __future__ import annotations

from typing import Dict, List, Tuple

import numpy as np
import pandas as pd

TARGET_COLUMNS: Dict[str, str] = {
    "eco2": "eco2_mean",
    "dust": "dust_mean",
}

PHYSICAL_LOWER_BOUNDS: Dict[str, float] = {
    "eco2": 400.0,
    "dust": 0.0,
}

HORIZONS: List[int] = [1, 2, 3, 4, 5, 6]
TARGET_LAGS: List[int] = [1, 2, 3, 6, 12, 24]
ENV_LAGS: List[int] = [1, 3, 6, 24]
ROLLING_WINDOWS: List[int] = [3, 6, 12, 24]


def prepare_regular_hourly_grid(
    hourly_rows: List[Dict],
    max_interp_gap_hours: int = 2,
) -> pd.DataFrame:
    """
    Convert hourly SQLite records into a regular 1-hour UTC DatetimeIndex grid.
    Short outages (<= `max_interp_gap_hours`) are causally forward-filled; longer gaps stay NaN.
    """
    if not hourly_rows:
        return pd.DataFrame()

    df = pd.DataFrame(hourly_rows).copy()
    df = df.sort_values("hour_ts").drop_duplicates(subset=["hour_ts"], keep="last")
    df["dt_utc"] = pd.to_datetime(df["hour_ts"], unit="s", utc=True)
    df = df.set_index("dt_utc")

    numeric_cols = [
        "temp_c_mean",
        "rh_mean",
        "eco2_mean",
        "eco2_max",
        "dust_mean",
        "dust_max",
        "sample_count",
    ]
    existing_num_cols = [c for c in numeric_cols if c in df.columns]

    full_idx = pd.date_range(
        start=df.index.min(),
        end=df.index.max(),
        freq="1h",
        tz="UTC",
    )
    grid = df[existing_num_cols].reindex(full_idx)
    grid["is_observed"] = grid["eco2_mean"].notna().astype(int)

    interp_cols = [c for c in existing_num_cols if c != "sample_count"]
    grid[interp_cols] = grid[interp_cols].ffill(limit=max_interp_gap_hours)
    grid["sample_count"] = grid["sample_count"].fillna(0).astype(int)
    grid["hour_ts"] = (grid.index.astype("int64") // 10**9).astype(int)
    return grid


def build_feature_frame(
    hourly_grid: pd.DataFrame,
    local_tz_offset_hours: int = 7,
) -> Tuple[pd.DataFrame, List[str]]:
    """
    Compute all lag, rolling, trend-difference, cyclical time, and environmental features
    from the 4 active sensor parameters (`eco2`, `dust`, `temp_c`, `rh`).
    Returns (df_with_features, ordered_feature_column_names).
    """
    if hourly_grid.empty:
        return pd.DataFrame(), []

    df = hourly_grid.copy()
    feats: Dict[str, pd.Series] = {}

    # 1. Current level & intra-hour peak spread features at origin t
    for short_name, col in TARGET_COLUMNS.items():
        feats[f"{short_name}_curr"] = df[col]
        max_col = f"{short_name}_max"
        if max_col in df.columns:
            feats[f"{short_name}_peak_spread"] = (df[max_col] - df[col]).clip(lower=0.0)

    feats["temp_c_curr"] = df["temp_c_mean"]
    feats["rh_curr"] = df["rh_mean"]

    # 2. Lag features (1, 2, 3, 6, 12, 24 hours)
    for short_name, col in TARGET_COLUMNS.items():
        for lag in TARGET_LAGS:
            feats[f"{short_name}_lag_{lag}h"] = df[col].shift(lag)

    for env_name, col in (("temp_c", "temp_c_mean"), ("rh", "rh_mean")):
        for lag in ENV_LAGS:
            feats[f"{env_name}_lag_{lag}h"] = df[col].shift(lag)

    # 3. Rolling mean & rolling std (strictly causal: window ending at t)
    for short_name, col in TARGET_COLUMNS.items():
        for w in ROLLING_WINDOWS:
            roll = df[col].rolling(window=w, min_periods=max(2, w // 2))
            feats[f"{short_name}_roll_mean_{w}h"] = roll.mean()
            feats[f"{short_name}_roll_std_{w}h"] = roll.std().fillna(0.0)

    for env_name, col in (("temp_c", "temp_c_mean"), ("rh", "rh_mean")):
        for w in (6, 24):
            roll = df[col].rolling(window=w, min_periods=2)
            feats[f"{env_name}_roll_mean_{w}h"] = roll.mean()
            feats[f"{env_name}_roll_std_{w}h"] = roll.std().fillna(0.0)

    # 4. Trend difference / momentum features
    for short_name, col in TARGET_COLUMNS.items():
        for d in (1, 3, 6, 24):
            feats[f"{short_name}_diff_{d}h"] = df[col] - df[col].shift(d)

    feats["temp_c_diff_3h"] = df["temp_c_mean"] - df["temp_c_mean"].shift(3)
    feats["rh_diff_3h"] = df["rh_mean"] - df["rh_mean"].shift(3)

    # 5. Cyclical calendar features (aligned to local time UTC+7 by default)
    local_idx = df.index + pd.Timedelta(hours=local_tz_offset_hours)
    hours = local_idx.hour.to_numpy(dtype=float)
    dows = local_idx.dayofweek.to_numpy(dtype=float)

    feats["sin_hour"] = pd.Series(np.sin(2.0 * np.pi * hours / 24.0), index=df.index)
    feats["cos_hour"] = pd.Series(np.cos(2.0 * np.pi * hours / 24.0), index=df.index)
    feats["sin_dow"] = pd.Series(np.sin(2.0 * np.pi * dows / 7.0), index=df.index)
    feats["cos_dow"] = pd.Series(np.cos(2.0 * np.pi * dows / 7.0), index=df.index)
    feats["is_weekend"] = pd.Series((dows >= 5).astype(float), index=df.index)

    feat_df = pd.DataFrame(feats, index=df.index)
    feature_cols = list(feat_df.columns)
    combined = pd.concat([df, feat_df], axis=1)
    return combined, feature_cols


def build_supervised_dataset(
    featured_df: pd.DataFrame,
    feature_cols: List[str],
    target_key: str,
    horizon: int,
) -> Tuple[pd.DataFrame, pd.Series, pd.Series, pd.Series]:
    """
    Build leak-free supervised learning arrays for `target_key` ('eco2' | 'dust')
    and forecast `horizon` (1..6 hours ahead).
    """
    target_col = TARGET_COLUMNS[target_key]
    y_target = featured_df[target_col].shift(-horizon)
    y_persist = featured_df[target_col]
    seasonal_lag = 24 - horizon
    y_seasonal = featured_df[target_col].shift(seasonal_lag)

    valid_mask = (
        featured_df[feature_cols].notna().all(axis=1)
        & y_target.notna()
        & y_persist.notna()
        & y_seasonal.notna()
    )

    X = featured_df.loc[valid_mask, feature_cols].copy()
    y = y_target.loc[valid_mask].copy()
    y_p = y_persist.loc[valid_mask].copy()
    y_sn = y_seasonal.loc[valid_mask].copy()
    return X, y, y_p, y_sn
