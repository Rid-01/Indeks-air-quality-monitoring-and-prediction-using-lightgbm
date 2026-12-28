"""Centralized environment settings and shared IAQ threshold configuration loader."""

from __future__ import annotations

import copy
import json
import os
import threading
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict

from dotenv import load_dotenv

# Base directory is `ai_worker/`
BASE_DIR = Path(__file__).resolve().parent.parent
REPO_ROOT = BASE_DIR.parent

# Load `.env` from `ai_worker/.env` if available
load_dotenv(BASE_DIR / ".env")

_THRESHOLD_LOCK = threading.Lock()

DEFAULT_THRESHOLDS: Dict[str, Any] = {
    "version": 1,
    "updated_at": "2026-12-15T00:00:00Z",
    "scale_name": "Internal IAQ Scale (Non-ISPU)",
    "colors": {
        "Baik": "#22C55E",
        "Sedang": "#EAB308",
        "Buruk": "#EF4444",
    },
    "hysteresis": {
        "eco2_ppm": 50.0,
        "tvoc_ppb": 20.0,
        "dust_ugm3": 3.0,
        "aqi_uba": 0,
    },
    "parameters": {
        "eco2_ppm": {
            "label": "eCO2",
            "unit": "ppm",
            "good_max": 1000.0,
            "moderate_max": 1500.0,
        },
        "tvoc_ppb": {
            "label": "TVOC",
            "unit": "ppb",
            "good_max": 220.0,
            "moderate_max": 660.0,
        },
        "dust_ugm3": {
            "label": "Indeks Debu (estimasi)",
            "unit": "µg/m³ est.",
            "good_max": 35.0,
            "moderate_max": 75.0,
        },
        "aqi_uba": {
            "label": "AQI-UBA (ENS160)",
            "unit": "level (1-5)",
            "good_max": 2,
            "moderate_max": 3,
        },
    },
}


def _resolve_path(raw_path: str) -> Path:
    """Resolve relative paths against `ai_worker/` directory."""
    p = Path(raw_path)
    if p.is_absolute():
        return p
    return (BASE_DIR / p).resolve()


def _env_bool(key: str, default: bool) -> bool:
    val = os.getenv(key)
    if val is None:
        return default
    return val.strip().lower() in {"1", "true", "yes", "on"}


@dataclass(frozen=True)
class Settings:
    """Immutable runtime settings loaded from environment variables."""

    mqtt_enabled: bool
    mqtt_host: str
    mqtt_port: int
    mqtt_username: str
    mqtt_password: str
    mqtt_use_tls: bool
    mqtt_topic_prefix: str

    default_device_id: str
    sqlite_db_path: Path
    thresholds_path: Path
    models_dir: Path
    reports_dir: Path

    cold_start_min_hours: int
    pretrained_source_device_id: str
    pretrained_min_hours: int
    forecast_interval_seconds: int
    retrain_interval_hours: int

    api_host: str
    api_port: int
    log_level: str


def get_settings() -> Settings:
    """Build Settings object from current environment variables."""
    return Settings(
        mqtt_enabled=_env_bool("MQTT_ENABLED", True),
        mqtt_host=os.getenv("MQTT_HOST", "").strip(),
        mqtt_port=int(os.getenv("MQTT_PORT", "8883")),
        mqtt_username=os.getenv("MQTT_USERNAME", "").strip(),
        mqtt_password=os.getenv("MQTT_PASSWORD", "").strip(),
        mqtt_use_tls=_env_bool("MQTT_USE_TLS", True),
        mqtt_topic_prefix=os.getenv("MQTT_TOPIC_PREFIX", "iaq_rido").strip("/"),
        default_device_id=os.getenv("DEFAULT_DEVICE_ID", "sim-01").strip(),
        sqlite_db_path=_resolve_path(os.getenv("SQLITE_DB_PATH", "data/iaq.db")),
        thresholds_path=_resolve_path(
            os.getenv("THRESHOLDS_PATH", "../config/thresholds.json")
        ),
        models_dir=_resolve_path(os.getenv("MODELS_DIR", "models")),
        reports_dir=_resolve_path(os.getenv("REPORTS_DIR", "reports")),
        cold_start_min_hours=int(os.getenv("COLD_START_MIN_HOURS", "168")),
        # Device whose (synthetic) dataset trains the shared pre-trained model
        pretrained_source_device_id=os.getenv(
            "PRETRAINED_SOURCE_DEVICE_ID", "sim-01"
        ).strip(),
        # Minimum own valid hours before a device may use the pre-trained model
        # (0 = immediate LightGBM inference as soon as valid live sensor data arrives,
        # using baseline-aligned diurnal lag imputation until 24h of real lags accumulate)
        pretrained_min_hours=int(os.getenv("PRETRAINED_MIN_HOURS", "0")),
        forecast_interval_seconds=int(
            os.getenv("FORECAST_INTERVAL_SECONDS", "300")
        ),
        retrain_interval_hours=int(os.getenv("RETRAIN_INTERVAL_HOURS", "24")),
        api_host=os.getenv("API_HOST", "0.0.0.0"),
        api_port=int(os.getenv("API_PORT", "8000")),
        log_level=os.getenv("LOG_LEVEL", "INFO").upper(),
    )


def load_thresholds(path: Path | None = None) -> Dict[str, Any]:
    """Load IAQ threshold config from JSON file, creating default file if missing."""
    target = path or get_settings().thresholds_path
    with _THRESHOLD_LOCK:
        if not target.exists():
            target.parent.mkdir(parents=True, exist_ok=True)
            data = copy.deepcopy(DEFAULT_THRESHOLDS)
            target.write_text(
                json.dumps(data, indent=2, ensure_ascii=False), encoding="utf-8"
            )
            return data
        raw = json.loads(target.read_text(encoding="utf-8"))
        # Merge with defaults so missing keys never break evaluation
        merged = copy.deepcopy(DEFAULT_THRESHOLDS)
        merged.update({k: v for k, v in raw.items() if k != "parameters"})
        if "parameters" in raw and isinstance(raw["parameters"], dict):
            for param_key, param_cfg in raw["parameters"].items():
                if param_key in merged["parameters"]:
                    merged["parameters"][param_key].update(param_cfg)
                else:
                    merged["parameters"][param_key] = param_cfg
        return merged


def save_thresholds(
    updates: Dict[str, Any], path: Path | None = None
) -> Dict[str, Any]:
    """Validate and persist updated thresholds into the single shared config file."""
    target = path or get_settings().thresholds_path
    current = load_thresholds(target)

    with _THRESHOLD_LOCK:
        if "parameters" in updates and isinstance(updates["parameters"], dict):
            for key, cfg in updates["parameters"].items():
                if key not in current["parameters"]:
                    continue
                good_max = float(cfg.get("good_max", current["parameters"][key]["good_max"]))
                mod_max = float(
                    cfg.get("moderate_max", current["parameters"][key]["moderate_max"])
                )
                if good_max >= mod_max:
                    raise ValueError(
                        f"Parameter '{key}': good_max ({good_max}) must be strictly less than moderate_max ({mod_max})."
                    )
                if key == "aqi_uba":
                    current["parameters"][key]["good_max"] = int(round(good_max))
                    current["parameters"][key]["moderate_max"] = int(round(mod_max))
                else:
                    current["parameters"][key]["good_max"] = good_max
                    current["parameters"][key]["moderate_max"] = mod_max

        if "hysteresis" in updates and isinstance(updates["hysteresis"], dict):
            for key, val in updates["hysteresis"].items():
                if key in current["hysteresis"]:
                    h_val = float(val)
                    if h_val < 0:
                        raise ValueError(f"Hysteresis for '{key}' cannot be negative.")
                    current["hysteresis"][key] = h_val

        current["version"] = int(current.get("version", 1)) + 1
        current["updated_at"] = datetime.now(timezone.utc).strftime(
            "%Y-%m-%dT%H:%M:%SZ"
        )
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(
            json.dumps(current, indent=2, ensure_ascii=False), encoding="utf-8"
        )
        return current
