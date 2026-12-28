"""
Generate 30 days of realistic 1-minute indoor air quality (IAQ) synthetic data,
seed the SQLite database (`telemetry_raw`, `telemetry_hourly`, `alerts`),
and export CSV files for analysis and university report documentation.

Physical & behavioral effects modeled:
  1. Diurnal temperature & inverse relative humidity cycle + multi-day weather drift.
  2. Weekday vs weekend room occupancy profiles with daily timing jitter.
  3. Mass-balance ODE dynamics for eCO2 driven by occupant count & ventilation rate.
  4. Exponential TVOC spikes (cooking, cleaning spray, perfume) + temperature outgassing.
  5. Dust spikes (sweeping, window opening traffic dust) + gravitational settling.
  6. ENS160 startup warm-up periods (`valid = false`, excluded from hourly aggregation).
  7. Realistic sensor noise, random packet drops, and multi-minute Wi-Fi/power outages.
"""

from __future__ import annotations

import argparse
import math
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Tuple

import numpy as np
import pandas as pd

# Ensure `ai_worker/` is importable regardless of current working directory
WORKER_ROOT = Path(__file__).resolve().parent.parent
if str(WORKER_ROOT) not in sys.path:
    sys.path.insert(0, str(WORKER_ROOT))

from app.aggregator import aggregate_telemetry_hourly
from app.config import get_settings, load_thresholds
from app.database import Database
from app.iaq import HysteresisAlertTracker, derive_ens160_aqi_uba
from app.schemas import AlertEvent


def _simulate_occupancy_profile(
    local_hour_float: float,
    is_weekend: bool,
    day_jitter_hours: float,
    crowd_boost: int,
) -> Tuple[float, float]:
    """
    Return (effective_occupant_Load, ventilation_rate_per_min) for a study/living room.
    Occupant load is scaled in adult-equivalent metabolic units.
    """
    h = (local_hour_float + day_jitter_hours) % 24.0

    if not is_weekend:
        # Weekday pattern: sleep -> morning prep -> mostly away midday -> evening study peak
        if 0.0 <= h < 6.2:
            occ = 1.0  # One sleeping occupant (lower metabolic rate)
            vent = 0.012  # Closed bedroom/AC
        elif 6.2 <= h < 8.8:
            occ = 2.0
            vent = 0.038  # Morning activity + window opened briefly
        elif 8.8 <= h < 12.0:
            occ = 0.2
            vent = 0.025  # Away at campus lectures
        elif 12.0 <= h < 13.8:
            occ = 1.2
            vent = 0.025  # Lunch break return
        elif 13.8 <= h < 17.0:
            occ = 0.3
            vent = 0.022  # Afternoon classes
        elif 17.0 <= h < 22.5:
            occ = 2.4 + crowd_boost  # Evening study / group project session
            vent = 0.014  # Door/windows mostly closed in evening
        else:
            occ = 1.2
            vent = 0.013
    else:
        # Weekend pattern: late wake-up, sustained daytime & evening room presence
        if 0.0 <= h < 8.0:
            occ = 1.1
            vent = 0.012
        elif 8.0 <= h < 11.5:
            occ = 2.2
            vent = 0.035  # Morning cleaning & airing out room
        elif 11.5 <= h < 17.5:
            occ = 1.8 + 0.5 * crowd_boost
            vent = 0.020
        elif 17.5 <= h < 23.0:
            occ = 2.1 + crowd_boost
            vent = 0.015
        else:
            occ = 1.2
            vent = 0.013

    return occ, vent


def generate_synthetic_records(
    days: int = 30,
    seed: int = 42,
    device_id: str = "sim-01",
    end_epoch: int | None = None,
    local_tz_offset_hours: int = 7,
) -> Tuple[List[Dict[str, Any]], List[AlertEvent]]:
    """
    Synthesize 1-minute resolution telemetry records for `days` days ending at `end_epoch`.
    Uses UTC+7 (WIB) local diurnal phase by default while storing standard UTC Unix epochs.
    """
    rng = np.random.default_rng(seed)
    total_minutes = days * 24 * 60

    if end_epoch is None:
        # Align to the top of the current hour so the last hourly bucket is complete
        now_aligned = (int(time.time()) // 3600) * 3600
        end_epoch = now_aligned

    start_epoch = end_epoch - total_minutes * 60

    # Pre-sample multi-minute Wi-Fi/power outage blocks (5 outages across 30 days)
    outage_windows: List[Tuple[int, int]] = []
    num_outages = max(2, days // 6)
    candidate_starts = rng.integers(
        low=180, high=max(360, total_minutes - 360), size=num_outages
    )
    for s_idx in sorted(int(x) for x in candidate_starts):
        duration = int(rng.integers(12, 95))  # 12 to 95 minutes missing block
        outage_windows.append((s_idx, min(total_minutes - 10, s_idx + duration)))

    outage_mask = np.zeros(total_minutes, dtype=bool)
    warmup_mask = np.zeros(total_minutes, dtype=bool)
    # Initial boot warm-up (first 3 minutes of deployment)
    warmup_mask[:3] = True

    for s_idx, e_idx in outage_windows:
        outage_mask[s_idx:e_idx] = True
        # First 3 minutes right after power/reboot recovery are ENS160 warm-up (`valid = false`)
        warmup_end = min(total_minutes, e_idx + 3)
        warmup_mask[e_idx:warmup_end] = True

    # Random isolated packet drops (~0.4% of minutes)
    random_drop_mask = rng.random(total_minutes) < 0.004

    # Pre-sample per-day timing jitter and evening group-study boost
    num_days = days + 2
    day_jitters = rng.normal(0.0, 0.35, size=num_days)
    day_crowd_boosts = rng.choice([0, 0, 0, 1, 2], size=num_days)

    # State variables for continuous physical evolution
    outdoor_co2 = 418.0
    eco2_state = 480.0
    tvoc_spike_state = 0.0
    dust_spike_state = 0.0
    weather_temp_drift = 0.0
    weather_rh_drift = 0.0

    thresholds = load_thresholds()
    alert_tracker = HysteresisAlertTracker()

    records: List[Dict[str, Any]] = []
    alerts: List[AlertEvent] = []

    for m in range(total_minutes):
        ts = start_epoch + m * 60
        local_ts = ts + local_tz_offset_hours * 3600
        local_dt = datetime.fromtimestamp(local_ts, tz=timezone.utc)
        day_idx = m // 1440
        local_hour = (
            local_dt.hour + local_dt.minute / 60.0
        )
        is_weekend = local_dt.weekday() >= 5

        # Slow multi-day weather front (Ornstein-Uhlenbeck / AR(1) drift)
        weather_temp_drift = 0.9992 * weather_temp_drift + rng.normal(0.0, 0.035)
        weather_rh_drift = 0.9990 * weather_rh_drift + rng.normal(0.0, 0.14)

        # Diurnal indoor temperature (peaks ~14:30 local time, trough ~04:30)
        diurnal_temp = 2.3 * math.sin(2.0 * math.pi * (local_hour - 8.5) / 24.0)
        true_temp = 27.6 + diurnal_temp + weather_temp_drift

        # Relative humidity inversely tracks temperature
        true_rh = np.clip(
            66.0 - 3.1 * diurnal_temp + weather_rh_drift,
            42.0,
            88.0,
        )

        # Occupancy & ventilation rate
        occ, vent_rate = _simulate_occupancy_profile(
            local_hour_float=local_hour,
            is_weekend=is_weekend,
            day_jitter_hours=float(day_jitters[day_idx]),
            crowd_boost=int(day_crowd_boosts[day_idx]),
        )

        # Physical mass-balance step (1 minute) for eCO2
        # Generation ~ 11.5 ppm/min per occupant equivalent in a ~35 m^3 room
        co2_generation = 11.5 * occ + rng.normal(0.0, 0.8)
        eco2_state += co2_generation - vent_rate * (eco2_state - outdoor_co2)
        eco2_state = max(outdoor_co2 - 10.0, eco2_state)

        # TVOC dynamics: baseline outgassing (increases with temp & occupancy) + sporadic spikes
        # Cooking/spray probability higher during morning (07-08:30) and evening (18-20:30)
        if 7.0 <= local_hour <= 8.5 or 18.0 <= local_hour <= 20.5:
            voc_event_prob = 0.0045
        else:
            voc_event_prob = 0.0007
        if rng.random() < voc_event_prob:
            tvoc_spike_state += float(rng.uniform(180.0, 720.0))
        # Decay spike with ~45 min time constant + faster decay when ventilation is high
        tvoc_spike_state *= max(0.85, 1.0 - (0.016 + 0.45 * vent_rate))

        temp_outgassing_factor = 1.0 + 0.06 * (true_temp - 26.0)
        tvoc_baseline = (52.0 + 38.0 * occ) * max(0.75, temp_outgassing_factor)
        true_tvoc = max(15.0, tvoc_baseline + tvoc_spike_state)

        # Dust dynamics: baseline + activity resuspension + window/sweeping spikes
        if (7.0 <= local_hour <= 9.0) or (16.5 <= local_hour <= 18.5):
            dust_event_prob = 0.0038
        else:
            dust_event_prob = 0.0006
        if rng.random() < dust_event_prob:
            dust_spike_state += float(rng.uniform(18.0, 65.0))
        # Settling + ventilation removal (~35 min decay constant)
        dust_spike_state *= 0.972

        dust_baseline = 13.5 + 4.2 * occ + (3.5 if 16.0 <= local_hour <= 19.0 else 0.0)
        true_dust = max(3.0, dust_baseline + dust_spike_state)

        # Skip emitting record if inside a simulated outage or random packet drop
        if outage_mask[m] or (random_drop_mask[m] and not warmup_mask[m]):
            continue

        is_valid = not bool(warmup_mask[m])

        # Add realistic sensor measurement noise
        meas_temp = round(float(true_temp + rng.normal(0.0, 0.15)), 2)
        meas_rh = round(float(np.clip(true_rh + rng.normal(0.0, 0.6), 25.0, 96.0)), 2)

        if is_valid:
            meas_eco2 = round(
                float(max(400.0, eco2_state + rng.normal(0.0, 14.0))), 1
            )
            meas_tvoc = round(
                float(max(5.0, true_tvoc + rng.normal(0.0, 9.0))), 1
            )
            meas_aqi = derive_ens160_aqi_uba(meas_eco2, meas_tvoc)
        else:
            # ENS160 warm-up phase outputs uncalibrated placeholder readings and valid=False
            meas_eco2 = 400.0
            meas_tvoc = 0.0
            meas_aqi = 1

        meas_dust = round(
            float(max(1.0, true_dust + rng.normal(0.0, 1.8))), 2
        )
        wifi_rssi = int(np.clip(round(-56 + rng.normal(0.0, 4.0)), -85, -38))

        record = {
            "device_id": device_id,
            "ts": ts,
            "fw": "1.0.0-sim",
            "valid": is_valid,
            "temp_c": meas_temp,
            "rh": meas_rh,
            "eco2_ppm": meas_eco2,
            "tvoc_ppb": meas_tvoc,
            "aqi_uba": meas_aqi,
            "dust_ugm3": meas_dust,
            "wifi_rssi": wifi_rssi,
        }
        records.append(record)

        # Evaluate hysteresis alert state on valid samples (subsample check once every 5 mins)
        if is_valid and (m % 5 == 0):
            vals = {
                "eco2_ppm": meas_eco2,
                "tvoc_ppb": meas_tvoc,
                "dust_ugm3": meas_dust,
                "aqi_uba": float(meas_aqi),
            }
            new_cat, prev_cat, changed, triggers = alert_tracker.update(vals, thresholds)
            if changed and new_cat in ("Sedang", "Buruk"):
                trig_str = ", ".join(triggers) if triggers else "multi-parameter"
                alerts.append(
                    AlertEvent(
                        device_id=device_id,
                        ts=ts,
                        category=new_cat,
                        prev_category=prev_cat,
                        triggers=triggers,
                        values={
                            "eco2_ppm": meas_eco2,
                            "tvoc_ppb": meas_tvoc,
                            "dust_ugm3": meas_dust,
                            "aqi_uba": float(meas_aqi),
                        },
                        message=f"Status kualitas udara berubah {prev_cat} -> {new_cat} (pemicu: {trig_str})",
                    )
                )

    return records, alerts


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Generate 30-day realistic synthetic IAQ dataset and seed SQLite."
    )
    parser.add_argument("--days", type=int, default=30, help="Number of days to generate (default: 30)")
    parser.add_argument("--seed", type=int, default=42, help="Random seed for reproducibility (default: 42)")
    parser.add_argument("--device-id", type=str, default="sim-01", help="Device ID (default: sim-01)")
    parser.add_argument(
        "--no-csv",
        action="store_true",
        help="Skip exporting CSV files to data/",
    )
    args = parser.parse_args()

    settings = get_settings()
    db = Database(settings.sqlite_db_path)

    print(
        f"[Generator] Generating {args.days} days of 1-minute synthetic IAQ data "
        f"(seed={args.seed}, device_id={args.device_id})..."
    )
    t0 = time.perf_counter()
    records, alerts = generate_synthetic_records(
        days=args.days,
        seed=args.seed,
        device_id=args.device_id,
    )

    inserted = db.insert_telemetry_batch(records, clear_device_id=args.device_id)
    with db.connect() as conn:
        conn.execute("DELETE FROM alerts WHERE device_id = ?", (args.device_id,))
    # Keep the most recent 250 historical alert events so SQLite stays clean
    for alert in alerts[-250:]:
        db.insert_alert(alert)

    hourly_rows = aggregate_telemetry_hourly(db, device_id=args.device_id)
    hourly_data = db.get_history(
        device_id=args.device_id, resolution="hourly", limit=args.days * 24 + 24
    )

    valid_count = sum(1 for r in records if r["valid"])
    warmup_count = len(records) - valid_count
    expected_full = args.days * 24 * 60
    missing_count = expected_full - len(records)

    if not args.no_csv:
        data_dir = settings.sqlite_db_path.parent
        data_dir.mkdir(parents=True, exist_ok=True)
        raw_csv = data_dir / f"synthetic_1min_{args.device_id}.csv"
        hourly_csv = data_dir / f"synthetic_hourly_{args.device_id}.csv"
        pd.DataFrame(records).to_csv(raw_csv, index=False)
        pd.DataFrame(hourly_data).to_csv(hourly_csv, index=False)
        print(f"[Generator] Exported CSVs:\n  - {raw_csv}\n  - {hourly_csv}")

    elapsed = time.perf_counter() - t0
    print(
        f"[Generator] Completed in {elapsed:.2f}s:\n"
        f"  - Raw 1-min rows inserted : {inserted:,} (valid: {valid_count:,}, warm-up/invalid: {warmup_count})\n"
        f"  - Simulated missing points: {missing_count:,} ({100.0 * missing_count / expected_full:.2f}%)\n"
        f"  - Hourly aggregated rows  : {len(hourly_data):,} (in `{settings.sqlite_db_path}`)\n"
        f"  - Alert transitions logged: {min(len(alerts), 250)}"
    )


if __name__ == "__main__":
    main()
