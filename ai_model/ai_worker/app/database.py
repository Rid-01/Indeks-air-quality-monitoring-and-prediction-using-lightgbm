"""Thread-safe SQLite database manager using Write-Ahead Logging (WAL) for the 4-feature IAQ schema."""

from __future__ import annotations

import json
import sqlite3
import time
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Dict, Iterable, Iterator, List, Optional

from app.config import get_settings
from app.schemas import AlertEvent, ForecastPayload, TelemetryPayload


SCHEMA_SQL = """
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS telemetry_raw (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id TEXT NOT NULL,
    ts INTEGER NOT NULL,
    fw TEXT NOT NULL,
    valid INTEGER NOT NULL,
    temp_c REAL NOT NULL,
    rh REAL NOT NULL,
    eco2_ppm REAL NOT NULL,
    dust_ugm3 REAL NOT NULL,
    wifi_rssi INTEGER NOT NULL,
    received_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_telemetry_raw_device_ts
    ON telemetry_raw (device_id, ts);

CREATE INDEX IF NOT EXISTS idx_telemetry_raw_valid_ts
    ON telemetry_raw (device_id, valid, ts);

CREATE TABLE IF NOT EXISTS telemetry_hourly (
    device_id TEXT NOT NULL,
    hour_ts INTEGER NOT NULL,
    temp_c_mean REAL NOT NULL,
    rh_mean REAL NOT NULL,
    eco2_mean REAL NOT NULL,
    eco2_max REAL NOT NULL,
    dust_mean REAL NOT NULL,
    dust_max REAL NOT NULL,
    sample_count INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (device_id, hour_ts)
);

CREATE INDEX IF NOT EXISTS idx_telemetry_hourly_device_hour
    ON telemetry_hourly (device_id, hour_ts);

CREATE TABLE IF NOT EXISTS forecasts (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id TEXT NOT NULL,
    generated_at INTEGER NOT NULL,
    model_version TEXT NOT NULL,
    status TEXT NOT NULL,
    payload_json TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_forecasts_device_gen
    ON forecasts (device_id, generated_at DESC);

CREATE TABLE IF NOT EXISTS alerts (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id TEXT NOT NULL,
    ts INTEGER NOT NULL,
    category TEXT NOT NULL,
    prev_category TEXT NOT NULL,
    triggers_json TEXT NOT NULL,
    values_json TEXT NOT NULL,
    message TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_alerts_device_ts
    ON alerts (device_id, ts DESC);

CREATE TABLE IF NOT EXISTS device_status (
    device_id TEXT PRIMARY KEY,
    status TEXT NOT NULL,
    fw TEXT,
    last_telemetry_ts INTEGER,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS model_registry (
    version TEXT PRIMARY KEY,
    device_id TEXT NOT NULL,
    trained_at INTEGER NOT NULL,
    train_hours INTEGER NOT NULL,
    metrics_json TEXT NOT NULL,
    artifact_path TEXT NOT NULL,
    is_active INTEGER NOT NULL DEFAULT 1
);
"""


class Database:
    """Encapsulates SQLite connection lifecycle and 4-feature IAQ persistence queries."""

    def __init__(self, db_path: Optional[Path] = None) -> None:
        self.db_path = db_path or get_settings().sqlite_db_path
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._init_schema()

    @contextmanager
    def connect(self) -> Iterator[sqlite3.Connection]:
        conn = sqlite3.connect(
            str(self.db_path),
            timeout=10.0,
            check_same_thread=False,
        )
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA busy_timeout = 5000;")
        try:
            yield conn
            conn.commit()
        except Exception:
            conn.rollback()
            raise
        finally:
            conn.close()

    def _init_schema(self) -> None:
        with self.connect() as conn:
            # Automatically migrate legacy pre-v2 tables that still had `tvoc_ppb` / `tvoc_mean`
            raw_cols = {
                r["name"]
                for r in conn.execute("PRAGMA table_info(telemetry_raw)").fetchall()
            }
            if "tvoc_ppb" in raw_cols or "aqi_uba" in raw_cols:
                conn.executescript(
                    """
                    CREATE TABLE telemetry_raw_v2 (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        device_id TEXT NOT NULL,
                        ts INTEGER NOT NULL,
                        fw TEXT NOT NULL,
                        valid INTEGER NOT NULL,
                        temp_c REAL NOT NULL,
                        rh REAL NOT NULL,
                        eco2_ppm REAL NOT NULL,
                        dust_ugm3 REAL NOT NULL,
                        wifi_rssi INTEGER NOT NULL,
                        received_at INTEGER NOT NULL
                    );
                    INSERT INTO telemetry_raw_v2 (
                        id, device_id, ts, fw, valid, temp_c, rh,
                        eco2_ppm, dust_ugm3, wifi_rssi, received_at
                    )
                    SELECT id, device_id, ts, fw, valid, temp_c, rh,
                           eco2_ppm, dust_ugm3, wifi_rssi, received_at
                    FROM telemetry_raw;
                    DROP TABLE telemetry_raw;
                    ALTER TABLE telemetry_raw_v2 RENAME TO telemetry_raw;
                    DROP TABLE IF EXISTS telemetry_hourly;
                    DROP TABLE IF EXISTS forecasts;
                    """
                )
            else:
                hourly_cols = {
                    r["name"]
                    for r in conn.execute(
                        "PRAGMA table_info(telemetry_hourly)"
                    ).fetchall()
                }
                if "tvoc_mean" in hourly_cols or "aqi_uba_max" in hourly_cols:
                    conn.executescript(
                        """
                        DROP TABLE IF EXISTS telemetry_hourly;
                        DROP TABLE IF EXISTS forecasts;
                        """
                    )

            conn.executescript(SCHEMA_SQL)

    def insert_telemetry(self, item: TelemetryPayload) -> None:
        """Insert a single 4-feature telemetry message and touch device_status."""
        now = int(time.time())
        with self.connect() as conn:
            conn.execute(
                """
                INSERT INTO telemetry_raw (
                    device_id, ts, fw, valid, temp_c, rh,
                    eco2_ppm, dust_ugm3, wifi_rssi, received_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    item.device_id,
                    item.ts,
                    item.fw,
                    1 if item.valid else 0,
                    float(item.temp_c) if item.temp_c is not None else 0.0,
                    float(item.rh) if item.rh is not None else 0.0,
                    float(item.eco2_ppm) if item.eco2_ppm is not None else 0.0,
                    float(item.dust_ugm3) if item.dust_ugm3 is not None else 0.0,
                    item.wifi_rssi,
                    now,
                ),
            )
            conn.execute(
                """
                INSERT INTO device_status (device_id, status, fw, last_telemetry_ts, updated_at)
                VALUES (?, 'online', ?, ?, ?)
                ON CONFLICT(device_id) DO UPDATE SET
                    status = 'online',
                    fw = excluded.fw,
                    last_telemetry_ts = MAX(COALESCE(device_status.last_telemetry_ts, 0), excluded.last_telemetry_ts),
                    updated_at = excluded.updated_at
                """,
                (item.device_id, item.fw, item.ts, now),
            )

    def insert_telemetry_batch(
        self, rows: Iterable[Dict[str, Any]], clear_device_id: Optional[str] = None
    ) -> int:
        """Bulk insert synthetic or backfilled 4-feature telemetry records efficiently."""
        now = int(time.time())
        prepared = [
            (
                r["device_id"],
                int(r["ts"]),
                str(r.get("fw", "2.0.0-sim")),
                1 if r.get("valid", True) else 0,
                float(r["temp_c"]),
                float(r["rh"]),
                float(r["eco2_ppm"]),
                float(r["dust_ugm3"]),
                int(r.get("wifi_rssi", -55)),
                now,
            )
            for r in rows
        ]
        if not prepared:
            return 0

        with self.connect() as conn:
            if clear_device_id:
                conn.execute(
                    "DELETE FROM telemetry_raw WHERE device_id = ?", (clear_device_id,)
                )
                conn.execute(
                    "DELETE FROM telemetry_hourly WHERE device_id = ?",
                    (clear_device_id,),
                )
            conn.executemany(
                """
                INSERT INTO telemetry_raw (
                    device_id, ts, fw, valid, temp_c, rh,
                    eco2_ppm, dust_ugm3, wifi_rssi, received_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                prepared,
            )
            last_row = max(prepared, key=lambda x: x[1])
            conn.execute(
                """
                INSERT INTO device_status (device_id, status, fw, last_telemetry_ts, updated_at)
                VALUES (?, 'online', ?, ?, ?)
                ON CONFLICT(device_id) DO UPDATE SET
                    fw = excluded.fw,
                    last_telemetry_ts = excluded.last_telemetry_ts,
                    updated_at = excluded.updated_at
                """,
                (last_row[0], last_row[2], last_row[1], now),
            )
        return len(prepared)

    def update_device_status(
        self, device_id: str, status: str, fw: Optional[str] = None
    ) -> None:
        now = int(time.time())
        with self.connect() as conn:
            conn.execute(
                """
                INSERT INTO device_status (device_id, status, fw, last_telemetry_ts, updated_at)
                VALUES (?, ?, ?, NULL, ?)
                ON CONFLICT(device_id) DO UPDATE SET
                    status = excluded.status,
                    fw = COALESCE(excluded.fw, device_status.fw),
                    updated_at = excluded.updated_at
                """,
                (device_id, status, fw, now),
            )

    def save_forecast(self, forecast: ForecastPayload) -> None:
        payload_str = json.dumps(forecast.model_dump(), ensure_ascii=False)
        with self.connect() as conn:
            conn.execute(
                """
                INSERT INTO forecasts (device_id, generated_at, model_version, status, payload_json)
                VALUES (?, ?, ?, ?, ?)
                """,
                (
                    forecast.device_id,
                    forecast.generated_at,
                    forecast.model,
                    forecast.status,
                    payload_str,
                ),
            )

    def get_latest_forecast(self, device_id: str) -> Optional[Dict[str, Any]]:
        with self.connect() as conn:
            row = conn.execute(
                """
                SELECT payload_json FROM forecasts
                WHERE device_id = ?
                ORDER BY generated_at DESC, id DESC
                LIMIT 1
                """,
                (device_id,),
            ).fetchone()
            if not row:
                return None
            decoded = json.loads(row["payload_json"])
            # Ignore any legacy cached forecast containing removed tvoc fields
            horizons = decoded.get("horizons") or []
            if horizons and isinstance(horizons[0], dict) and "tvoc" in horizons[0]:
                return None
            return decoded

    def insert_alert(self, alert: AlertEvent) -> None:
        with self.connect() as conn:
            conn.execute(
                """
                INSERT INTO alerts (
                    device_id, ts, category, prev_category,
                    triggers_json, values_json, message
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    alert.device_id,
                    alert.ts,
                    alert.category,
                    alert.prev_category,
                    json.dumps(alert.triggers),
                    json.dumps(alert.values),
                    alert.message,
                ),
            )

    def get_alerts(
        self,
        device_id: Optional[str] = None,
        limit: int = 100,
        start_ts: Optional[int] = None,
        end_ts: Optional[int] = None,
    ) -> List[Dict[str, Any]]:
        clauses = ["1=1"]
        params: List[Any] = []
        if device_id:
            clauses.append("device_id = ?")
            params.append(device_id)
        if start_ts is not None:
            clauses.append("ts >= ?")
            params.append(start_ts)
        if end_ts is not None:
            clauses.append("ts <= ?")
            params.append(end_ts)
        params.append(limit)

        query = f"""
            SELECT id, device_id, ts, category, prev_category,
                   triggers_json, values_json, message
            FROM alerts
            WHERE {' AND '.join(clauses)}
            ORDER BY ts DESC, id DESC
            LIMIT ?
        """
        with self.connect() as conn:
            rows = conn.execute(query, params).fetchall()
        return [
            {
                "id": r["id"],
                "device_id": r["device_id"],
                "ts": r["ts"],
                "category": r["category"],
                "prev_category": r["prev_category"],
                "triggers": json.loads(r["triggers_json"]),
                "values": json.loads(r["values_json"]),
                "message": r["message"],
            }
            for r in rows
        ]

    def get_latest_telemetry(self, device_id: str) -> Optional[Dict[str, Any]]:
        with self.connect() as conn:
            row = conn.execute(
                """
                SELECT device_id, ts, fw, valid, temp_c, rh,
                       eco2_ppm, dust_ugm3, wifi_rssi
                FROM telemetry_raw
                WHERE device_id = ?
                ORDER BY ts DESC, id DESC
                LIMIT 1
                """,
                (device_id,),
            ).fetchone()
            if not row:
                return None
            result = dict(row)
            result["valid"] = bool(result["valid"])
            return result

    def get_history(
        self,
        device_id: str,
        resolution: str = "hourly",
        start_ts: Optional[int] = None,
        end_ts: Optional[int] = None,
        limit: int = 720,
    ) -> List[Dict[str, Any]]:
        """Query either hourly aggregated history or raw telemetry history in chronological order."""
        if resolution == "raw":
            clauses = ["device_id = ?"]
            params: List[Any] = [device_id]
            if start_ts is not None:
                clauses.append("ts >= ?")
                params.append(start_ts)
            if end_ts is not None:
                clauses.append("ts <= ?")
                params.append(end_ts)
            params.append(limit)
            sql = f"""
                SELECT * FROM (
                    SELECT device_id, ts, fw, valid, temp_c, rh,
                           eco2_ppm, dust_ugm3, wifi_rssi
                    FROM telemetry_raw
                    WHERE {' AND '.join(clauses)}
                    ORDER BY ts DESC
                    LIMIT ?
                ) sub ORDER BY ts ASC
            """
            with self.connect() as conn:
                rows = conn.execute(sql, params).fetchall()
            out = []
            for r in rows:
                d = dict(r)
                d["valid"] = bool(d["valid"])
                out.append(d)
            return out

        clauses = ["device_id = ?"]
        params = [device_id]
        if start_ts is not None:
            clauses.append("hour_ts >= ?")
            params.append(start_ts)
        if end_ts is not None:
            clauses.append("hour_ts <= ?")
            params.append(end_ts)
        params.append(limit)
        sql = f"""
            SELECT * FROM (
                SELECT device_id, hour_ts, temp_c_mean, rh_mean,
                       eco2_mean, eco2_max, dust_mean, dust_max, sample_count
                FROM telemetry_hourly
                WHERE {' AND '.join(clauses)}
                ORDER BY hour_ts DESC
                LIMIT ?
            ) sub ORDER BY hour_ts ASC
        """
        with self.connect() as conn:
            rows = conn.execute(sql, params).fetchall()
        return [dict(r) for r in rows]

    def get_hourly_counts_by_device(self) -> Dict[str, int]:
        with self.connect() as conn:
            rows = conn.execute(
                """
                SELECT device_id, COUNT(*) AS cnt
                FROM telemetry_hourly
                GROUP BY device_id
                """
            ).fetchall()
        return {r["device_id"]: int(r["cnt"]) for r in rows}

    def list_devices(self) -> List[str]:
        with self.connect() as conn:
            rows = conn.execute(
                """
                SELECT DISTINCT device_id FROM (
                    SELECT device_id FROM device_status
                    UNION
                    SELECT device_id FROM telemetry_hourly
                    UNION
                    SELECT device_id FROM telemetry_raw
                ) ORDER BY device_id
                """
            ).fetchall()
        return [r["device_id"] for r in rows]

    def register_model(
        self,
        version: str,
        device_id: str,
        train_hours: int,
        metrics: Dict[str, Any],
        artifact_path: str,
    ) -> None:
        now = int(time.time())
        with self.connect() as conn:
            conn.execute(
                "UPDATE model_registry SET is_active = 0 WHERE device_id = ?",
                (device_id,),
            )
            conn.execute(
                """
                INSERT OR REPLACE INTO model_registry (
                    version, device_id, trained_at, train_hours,
                    metrics_json, artifact_path, is_active
                ) VALUES (?, ?, ?, ?, ?, ?, 1)
                """,
                (
                    version,
                    device_id,
                    now,
                    train_hours,
                    json.dumps(metrics),
                    artifact_path,
                ),
            )

    def get_active_model_record(
        self, device_id: Optional[str] = None, strict: bool = False
    ) -> Optional[Dict[str, Any]]:
        """
        Return the active model record for `device_id`.
        With `strict=True`, never fall back to another device's model.
        """
        with self.connect() as conn:
            if device_id:
                row = conn.execute(
                    """
                    SELECT * FROM model_registry
                    WHERE device_id = ? AND is_active = 1
                    ORDER BY trained_at DESC LIMIT 1
                    """,
                    (device_id,),
                ).fetchone()
                if row:
                    return dict(row)
                if strict:
                    return None
            row = conn.execute(
                """
                SELECT * FROM model_registry
                WHERE is_active = 1
                ORDER BY trained_at DESC LIMIT 1
                """
            ).fetchone()
            return dict(row) if row else None
