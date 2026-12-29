"""
Train and evaluate direct multi-horizon (1-6h) LightGBM Quantile models against:
  1. Persistence baseline (y_t)
  2. Seasonal Naive 24h baseline (y_{t+h-24})
  3. Random Forest comparator

Outputs:
  - Versioned LightGBM model artifact in `models/lightgbm_v*.joblib` + initial forecast in SQLite
  - CSV & Markdown comparison tables in `reports/`
  - 4 publication-ready PNG evaluation charts in `reports/figures/` for the university report
"""

from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path
from typing import Any, Dict

import matplotlib

# Non-interactive backend so chart generation works headlessly on Windows/Linux/Docker
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
import pandas as pd

WORKER_ROOT = Path(__file__).resolve().parent.parent
if str(WORKER_ROOT) not in sys.path:
    sys.path.insert(0, str(WORKER_ROOT))

from app.config import get_settings
from app.database import Database
from app.forecaster import ForecasterService

PARAM_TITLES = {
    "eco2": "CO2 / eCO2 (ppm)",
    "dust": "Indeks Debu / PM2.5 (µg/m³ est.)",
}

MODEL_ORDER = [
    "Persistence",
    "Seasonal Naive (24h)",
    "Random Forest",
    "LightGBM (P50)",
]

MODEL_COLORS = {
    "Persistence": "#94A3B8",
    "Seasonal Naive (24h)": "#F59E0B",
    "Random Forest": "#3B82F6",
    "LightGBM (P50)": "#10B981",
}


def _plot_model_comparison(summary_df: pd.DataFrame, out_path: Path) -> None:
    """Bar chart comparing mean MAE, RMSE, and MAPE across models for CO2 and Dust."""
    fig, axes = plt.subplots(2, 3, figsize=(14, 7.2))
    fig.suptitle(
        "Perbandingan Rata-Rata Error (Horizon 1-6 Jam): LightGBM vs Random Forest vs Baseline",
        fontsize=13,
        fontweight="bold",
        y=0.98,
    )

    metrics = [("mae", "MAE"), ("rmse", "RMSE"), ("mape_pct", "MAPE (%)")]
    params = ["eco2", "dust"]

    for r_idx, param in enumerate(params):
        sub = summary_df[summary_df["parameter"] == param].set_index("model")
        sub = sub.reindex(MODEL_ORDER)

        for c_idx, (m_col, m_title) in enumerate(metrics):
            ax = axes[r_idx, c_idx]
            vals = sub[m_col].to_numpy()
            bars = ax.bar(
                range(len(MODEL_ORDER)),
                vals,
                color=[MODEL_COLORS[m] for m in MODEL_ORDER],
                edgecolor="#1E293B",
                linewidth=0.6,
            )
            ax.set_title(f"{PARAM_TITLES[param]} — {m_title}", fontsize=10, fontweight="bold")
            ax.set_xticks(range(len(MODEL_ORDER)))
            ax.set_xticklabels(["Persist.", "Seasonal\nNaive", "Random\nForest", "LightGBM\n(P50)"], fontsize=8.5)
            ax.grid(axis="y", linestyle="--", alpha=0.35)

            max_val = float(np.nanmax(vals)) if len(vals) else 1.0
            ax.set_ylim(0, max_val * 1.22)
            for bar, v in zip(bars, vals):
                ax.text(
                    bar.get_x() + bar.get_width() / 2.0,
                    bar.get_height() + max_val * 0.03,
                    f"{v:.1f}",
                    ha="center",
                    va="bottom",
                    fontsize=8,
                    fontweight="bold",
                )

    plt.tight_layout(rect=[0, 0, 1, 0.95])
    fig.savefig(out_path, dpi=200)
    plt.close(fig)


def _plot_error_by_horizon(detail_df: pd.DataFrame, out_path: Path) -> None:
    """Line plot of RMSE across forecast horizons h = 1..6 hours for CO2 and Dust."""
    fig, axes = plt.subplots(1, 2, figsize=(11.5, 4.6))
    fig.suptitle(
        "Profil Kenaikan RMSE Berdasarkan Horizon Prediksi (1 s.d. 6 Jam ke Depan)",
        fontsize=13,
        fontweight="bold",
        y=1.01,
    )

    for idx, param in enumerate(["eco2", "dust"]):
        ax = axes[idx]
        sub = detail_df[detail_df["parameter"] == param]
        for model_name in MODEL_ORDER:
            m_sub = sub[sub["model"] == model_name].sort_values("horizon_h")
            ax.plot(
                m_sub["horizon_h"],
                m_sub["rmse"],
                marker="o",
                linewidth=2.2 if "LightGBM" in model_name else 1.6,
                label=model_name,
                color=MODEL_COLORS[model_name],
            )
        ax.set_title(PARAM_TITLES[param], fontsize=11, fontweight="bold")
        ax.set_xlabel("Horizon Prediksi (Jam)")
        ax.set_ylabel("RMSE")
        ax.set_xticks([1, 2, 3, 4, 5, 6])
        ax.grid(True, linestyle="--", alpha=0.35)
        if idx == 0:
            ax.legend(fontsize=8.5, loc="upper left")

    plt.tight_layout()
    fig.savefig(out_path, dpi=200, bbox_inches="tight")
    plt.close(fig)


def _plot_forecast_fan_chart(sample_traces: Dict[str, Dict[str, Any]], out_path: Path) -> None:
    """Plot actual vs LightGBM P50 + P10-P90 uncertainty band on a 72-hour test fold slice (h=3h)."""
    fig, axes = plt.subplots(2, 1, figsize=(13, 7.0), sharex=True)
    fig.suptitle(
        "Contoh Prediksi Uji (Horizon h = 3 Jam): Nilai Aktual vs LightGBM P50 & Pita Kuantil P10–P90",
        fontsize=12.5,
        fontweight="bold",
        y=0.98,
    )

    for idx, param in enumerate(["eco2", "dust"]):
        ax = axes[idx]
        tr = sample_traces[param]
        x = np.arange(len(tr["actual"]))

        ax.fill_between(
            x,
            tr["p10"],
            tr["p90"],
            color="#10B981",
            alpha=0.22,
            label="Pita Ketidakpastian P10–P90 (LightGBM)",
        )
        ax.plot(x, tr["actual"], color="#0F172A", linewidth=1.8, label="Aktual (Data Uji)")
        ax.plot(
            x,
            tr["p50"],
            color="#059669",
            linewidth=1.8,
            linestyle="-",
            label="Prediksi LightGBM (P50)",
        )
        ax.plot(
            x,
            tr["seasonal_naive"],
            color="#F59E0B",
            linewidth=1.2,
            linestyle="--",
            alpha=0.85,
            label="Baseline Seasonal Naive (24h)",
        )
        ax.set_ylabel(PARAM_TITLES[param], fontsize=10, fontweight="bold")
        ax.grid(True, linestyle="--", alpha=0.35)
        if idx == 0:
            ax.legend(loc="upper right", fontsize=8.5, ncol=2)

    axes[-1].set_xlabel("Indeks Jam pada Lipatan Data Uji Terakhir (72 Jam)")
    plt.tight_layout(rect=[0, 0, 1, 0.96])
    fig.savefig(out_path, dpi=200)
    plt.close(fig)


def _plot_feature_importance(bundle: Dict[str, Any], out_path: Path) -> None:
    """Horizontal bar plot of top 12 features per IAQ target parameter."""
    importances = bundle.get("feature_importances", {})
    fig, axes = plt.subplots(1, 2, figsize=(12, 5.5))
    fig.suptitle(
        "Top 12 Fitur Terpenting pada Model Direct Multi-Horizon LightGBM (Rata-Rata P50)",
        fontsize=12.5,
        fontweight="bold",
        y=1.01,
    )

    for idx, param in enumerate(["eco2", "dust"]):
        ax = axes[idx]
        top_items = list(importances.get(param, {}).items())[:12][::-1]
        names = [k for k, _ in top_items]
        scores = [v for _, v in top_items]
        ax.barh(names, scores, color="#0EA5E9", edgecolor="#0369A1")
        ax.set_title(PARAM_TITLES[param], fontsize=11, fontweight="bold")
        ax.set_xlabel("Rata-Rata Split Importance")
        ax.grid(axis="x", linestyle="--", alpha=0.35)
        ax.tick_params(axis="y", labelsize=8.5)

    plt.tight_layout()
    fig.savefig(out_path, dpi=200, bbox_inches="tight")
    plt.close(fig)


def _write_markdown_report(
    summary_df: pd.DataFrame,
    detail_df: pd.DataFrame,
    bundle: Dict[str, Any],
    out_md: Path,
) -> None:
    """Write a clean Indonesian Markdown evaluation summary ready for university report."""
    lines = [
        "# Laporan Evaluasi Model Prediksi Kualitas Udara (Horizon 1–6 Jam)",
        "",
        f"- **Device ID:** `{bundle['device_id']}`",
        f"- **Versi Model Aktif:** `{bundle['version']}`",
        f"- **Jumlah Data Latih Valid:** `{bundle['train_hours']}` jam (~{bundle['train_hours'] / 24:.1f} hari)",
        "- **Skema Validasi:** `TimeSeriesSplit (5-fold expanding window, tanpa kebocoran masa depan)`",
        "- **Strategi Multi-Horizon:** *Direct Multi-Horizon* (`2 parameter × 6 horizon × 3 kuantil = 36 model LightGBM`)",
        "- **Fitur Input (4 Sensor Parameter):** `eco2_ppm` (MH-Z19C), `temp_c` (DHT11), `rh` (DHT11), dan `dust_ugm3` (Sharp GP2Y1010AU0F)",
        "",
        "## 1. Tabel Perbandingan Rata-Rata Metrik (Seluruh Horizon 1–6 Jam)",
        "",
        "| Parameter | Model | MAE | RMSE | MAPE (%) | Cakupan P10–P90 (%) |",
        "|---|---|---:|---:|---:|---:|",
    ]

    for param in ["eco2", "dust"]:
        sub = summary_df[summary_df["parameter"] == param].set_index("model").reindex(MODEL_ORDER)
        for model_name, row in sub.iterrows():
            picp_str = (
                f"{row['picp_80_pct']:.2f}%"
                if not pd.isna(row["picp_80_pct"])
                else "-"
            )
            bold = "**" if model_name == "LightGBM (P50)" else ""
            lines.append(
                f"| {PARAM_TITLES[param]} | {bold}{model_name}{bold} | "
                f"{bold}{row['mae']:.3f}{bold} | {bold}{row['rmse']:.3f}{bold} | "
                f"{bold}{row['mape_pct']:.2f}%{bold} | {picp_str} |"
            )

    lines.extend(
        [
            "",
            "## 2. Grafik Evaluasi yang Dihasilkan",
            "",
            "1. `figures/01_perbandingan_model_metrik.png` — Perbandingan MAE, RMSE, dan MAPE antar metode.",
            "2. `figures/02_error_per_horizon.png` — Kenaikan RMSE pada horizon 1 hingga 6 jam ke depan.",
            "3. `figures/03_contoh_prediksi_p10_p90.png` — Contoh prediksi aktual vs P50 dan pita ketidakpastian P10–P90.",
            "4. `figures/04_feature_importance_lightgbm.png` — Peringkat fitur lag, rolling, tren, siklus waktu, dan suhu/RH.",
            "",
            "> **Catatan Metodologis:** Evaluasi di atas dilakukan pada dataset sintetis 30 hari dengan dinamika",
            "> fisik *mass-balance* okupansi ruangan, siklus diurnal/akhir pekan, dan lonjakan sporadis TVOC/debu.",
            "> Nilai metrik numerik perlu divalidasi ulang saat perangkat ESP32 mengumpulkan data sensor riil >= 7 hari.",
            "",
        ]
    )
    out_md.write_text("\n".join(lines), encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Evaluate IAQ models via TimeSeriesSplit, generate PNG charts, and train active LightGBM bundle."
    )
    parser.add_argument("--device-id", type=str, default="sim-01", help="Target device_id (default: sim-01)")
    parser.add_argument("--splits", type=int, default=5, help="Number of TimeSeriesSplit folds (default: 5)")
    parser.add_argument("--seed", type=int, default=42, help="Random seed (default: 42)")
    args = parser.parse_args()

    settings = get_settings()
    db = Database(settings.sqlite_db_path)
    service = ForecasterService(db=db, settings=settings)

    reports_dir = settings.reports_dir
    figures_dir = reports_dir / "figures"
    figures_dir.mkdir(parents=True, exist_ok=True)

    print(
        f"[Trainer] Running {args.splits}-fold TimeSeriesSplit evaluation for device_id='{args.device_id}'..."
    )
    t0 = time.perf_counter()
    cv_result = service.evaluate_models_cv(
        device_id=args.device_id,
        n_splits=args.splits,
        seed=args.seed,
    )

    summary_df: pd.DataFrame = cv_result["summary_df"]
    detail_df: pd.DataFrame = cv_result["detail_df"]

    print("\n=== TABEL PERBANDINGAN MODEL VS BASELINE (RATA-RATA HORIZON 1-6 JAM) ===")
    print(summary_df.to_string(index=False))
    print("========================================================================\n")

    summary_csv = reports_dir / "evaluation_summary.csv"
    detail_csv = reports_dir / "evaluation_by_horizon.csv"
    summary_df.to_csv(summary_csv, index=False)
    detail_df.to_csv(detail_csv, index=False)

    print("[Trainer] Training final versioned LightGBM multi-horizon quantile artifact...")
    metrics_dict = summary_df.to_dict(orient="records")
    bundle = service.train_and_save(
        device_id=args.device_id,
        metrics_summary={"cv_summary": metrics_dict},
        seed=args.seed,
    )

    # Generate initial latest forecast in SQLite immediately
    forecast = service.generate_forecast(device_id=args.device_id, persist=True)

    print("[Trainer] Rendering PNG evaluation charts for report...")
    _plot_model_comparison(
        summary_df, figures_dir / "01_perbandingan_model_metrik.png"
    )
    _plot_error_by_horizon(
        detail_df, figures_dir / "02_error_per_horizon.png"
    )
    _plot_forecast_fan_chart(
        cv_result["sample_traces"], figures_dir / "03_contoh_prediksi_p10_p90.png"
    )
    _plot_feature_importance(
        bundle, figures_dir / "04_feature_importance_lightgbm.png"
    )

    report_md = reports_dir / "evaluation_report.md"
    _write_markdown_report(summary_df, detail_df, bundle, report_md)

    elapsed = time.perf_counter() - t0
    print(
        f"[Trainer] Completed in {elapsed:.1f}s!\n"
        f"  - Active model saved : {bundle['version']} (trained on {bundle['train_hours']} valid hours)\n"
        f"  - Latest forecast    : status='{forecast.status}', horizons={len(forecast.horizons)}\n"
        f"  - Report Markdown    : {report_md}\n"
        f"  - PNG charts folder  : {figures_dir}"
    )


if __name__ == "__main__":
    main()
