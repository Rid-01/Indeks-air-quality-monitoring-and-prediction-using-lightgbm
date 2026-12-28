"""Hourly telemetry aggregator that strictly filters out invalid/warm-up sensor samples."""

from __future__ import annotations

import time
from typing import Optional

from app.database import Database


def aggregate_telemetry_hourly(
    db: Database,
    device_id: Optional[str] = None,
    since_ts: Optional[int] = None,
) -> int:
    """
    Aggregate valid raw telemetry (`valid = 1`) into 1-hour buckets (`hour_ts = (ts // 3600) * 3600`).
    Warm-up samples (`valid = 0`) from ENS160 startup are intentionally excluded from training data.
    Returns number of hourly rows inserted or updated.
    """
    now = int(time.time())
    clauses = ["valid = 1"]
    params = []

    if device_id:
        clauses.append("device_id = ?")
        params.append(device_id)
    if since_ts is not None:
        # Align `since_ts` down to start of hour so partial current hour is fully recalculated
        aligned_since = (int(since_ts) // 3600) * 3600
        clauses.append("ts >= ?")
        params.append(aligned_since)

    where_sql = " AND ".join(clauses)
    sql = f"""
        INSERT INTO telemetry_hourly (
            device_id,
            hour_ts,
            temp_c_mean,
            rh_mean,
            eco2_mean,
            eco2_max,
            tvoc_mean,
            tvoc_max,
            dust_mean,
            dust_max,
            aqi_uba_max,
            sample_count,
            updated_at
        )
        SELECT
            device_id,
            (ts / 3600) * 3600 AS hour_ts,
            ROUND(AVG(temp_c), 3) AS temp_c_mean,
            ROUND(AVG(rh), 3) AS rh_mean,
            ROUND(AVG(eco2_ppm), 3) AS eco2_mean,
            ROUND(MAX(eco2_ppm), 3) AS eco2_max,
            ROUND(AVG(tvoc_ppb), 3) AS tvoc_mean,
            ROUND(MAX(tvoc_ppb), 3) AS tvoc_max,
            ROUND(AVG(dust_ugm3), 3) AS dust_mean,
            ROUND(MAX(dust_ugm3), 3) AS dust_max,
            MAX(aqi_uba) AS aqi_uba_max,
            COUNT(*) AS sample_count,
            {now} AS updated_at
        FROM telemetry_raw
        WHERE {where_sql}
        GROUP BY device_id, (ts / 3600) * 3600
        ON CONFLICT(device_id, hour_ts) DO UPDATE SET
            temp_c_mean  = excluded.temp_c_mean,
            rh_mean      = excluded.rh_mean,
            eco2_mean    = excluded.eco2_mean,
            eco2_max     = excluded.eco2_max,
            tvoc_mean    = excluded.tvoc_mean,
            tvoc_max     = excluded.tvoc_max,
            dust_mean    = excluded.dust_mean,
            dust_max     = excluded.dust_max,
            aqi_uba_max  = excluded.aqi_uba_max,
            sample_count = excluded.sample_count,
            updated_at   = excluded.updated_at;
    """
    with db.connect() as conn:
        cur = conn.execute(sql, params)
        return cur.rowcount
