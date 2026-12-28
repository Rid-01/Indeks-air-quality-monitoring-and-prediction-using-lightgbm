"""
FastAPI REST Server + Integrated MQTT & Forecasting Worker Entrypoint.

Exposes LAN-accessible endpoints for the Flutter mobile application:
  - GET  /health
  - GET  /history
  - GET  /forecast/latest
  - POST /forecast/trigger
  - GET  /telemetry/latest
  - GET  /alerts
  - GET  /thresholds
  - PUT  /thresholds
"""

from __future__ import annotations

import logging
import time
from contextlib import asynccontextmanager
from typing import Any, Dict, Literal, Optional

import uvicorn
from fastapi import FastAPI, HTTPException, Query
from fastapi.middleware.cors import CORSMiddleware

from app.aggregator import aggregate_telemetry_hourly
from app.config import get_settings, load_thresholds, save_thresholds
from app.database import Database
from app.forecaster import ForecasterService
from app.iaq import evaluate_iaq
from app.mqtt_worker import MqttWorker
from app.scheduler import WorkerScheduler
from app.schemas import ForecastPayload, HealthResponse, ThresholdUpdateRequest

settings = get_settings()
logging.basicConfig(
    level=getattr(logging, settings.log_level, logging.INFO),
    format="%(asctime)s | %(levelname)-7s | %(name)s | %(message)s",
)
logger = logging.getLogger("iaq.api")


def create_app(start_background_workers: bool = True) -> FastAPI:
    """Application factory supporting both full production runtime and isolated unit testing."""
    cfg = get_settings()
    db = Database(cfg.sqlite_db_path)
    forecaster = ForecasterService(db=db, settings=cfg)
    mqtt_worker = MqttWorker(db=db, settings=cfg, forecaster=forecaster)
    scheduler = WorkerScheduler(
        db=db, forecaster=forecaster, mqtt_worker=mqtt_worker, settings=cfg
    )

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        if start_background_workers:
            mqtt_worker.start()
            scheduler.start()
        try:
            yield
        finally:
            if start_background_workers:
                scheduler.stop()
                mqtt_worker.stop()

    app = FastAPI(
        title="IAQ Monitoring & Forecasting AI Worker API",
        description=(
            "REST API & AI Forecasting Worker (LightGBM Quantile 1-6h) "
            "for ESP32 Indoor Air Quality Monitoring System."
        ),
        version="1.0.0",
        lifespan=lifespan,
    )

    # Allow access from Flutter Mobile / Desktop / Web over local Wi-Fi network
    app.add_middleware(
        CORSMiddleware,
        allow_origins=["*"],
        allow_credentials=True,
        allow_methods=["*"],
        allow_headers=["*"],
    )

    # Attach services to app.state for clean dependency access
    app.state.db = db
    app.state.forecaster = forecaster
    app.state.mqtt_worker = mqtt_worker
    app.state.scheduler = scheduler

    @app.get("/health", response_model=HealthResponse, tags=["System"])
    def get_health() -> HealthResponse:
        active_rec = db.get_active_model_record(cfg.default_device_id)
        bundle = forecaster.load_active_bundle()
        active_model = (
            active_rec["version"]
            if active_rec
            else (bundle["version"] if bundle else None)
        )
        hourly_counts = db.get_hourly_counts_by_device()
        devices = db.list_devices()
        return HealthResponse(
            status="ok",
            timestamp=int(time.time()),
            mqtt_connected=mqtt_worker.connected,
            mqtt_enabled=cfg.mqtt_enabled,
            db_path=str(db.db_path),
            active_model=active_model,
            devices_tracked=len(devices),
            hourly_hours_available=hourly_counts,
        )

    @app.get("/forecast/latest", response_model=ForecastPayload, tags=["Forecast"])
    def get_latest_forecast(
        device_id: str = Query(
            default=cfg.default_device_id,
            description="Target device ID (e.g. sim-01 or esp32-01)",
        ),
    ) -> Dict[str, Any]:
        latest_raw = db.get_latest_telemetry(device_id)
        if latest_raw is None or not latest_raw.get("valid"):
            fresh = forecaster.generate_forecast(device_id=device_id, persist=True)
            mqtt_worker.publish_forecast(fresh)
            return fresh.model_dump()

        cached = db.get_latest_forecast(device_id)
        cached_status = str(cached.get("status", "")) if cached else ""
        cached_gen_ts = int(cached.get("generated_at", 0)) if cached else 0
        latest_ts = int(latest_raw.get("ts", 0))

        # Recompute immediately if no cache exists, cache was rejected/cold-start baseline,
        # or newer live telemetry arrived > 15s after the cached forecast
        if (
            cached is not None
            and cached_status not in ("no_data", "learning")
            and (latest_ts - cached_gen_ts) <= 15
        ):
            return cached

        aggregate_telemetry_hourly(db, device_id=device_id, since_ts=latest_ts - 3600)
        fresh = forecaster.generate_forecast(device_id=device_id, persist=True)
        mqtt_worker.publish_forecast(fresh)
        return fresh.model_dump()

    @app.post("/forecast/trigger", response_model=ForecastPayload, tags=["Forecast"])
    def trigger_forecast(
        device_id: str = Query(default=cfg.default_device_id),
        retrain: bool = Query(
            default=False,
            description="Set true to retrain a new LightGBM version before generating forecast",
        ),
    ) -> Dict[str, Any]:
        aggregate_telemetry_hourly(db, device_id=device_id)
        if retrain:
            counts = db.get_hourly_counts_by_device()
            if counts.get(device_id, 0) < cfg.cold_start_min_hours:
                raise HTTPException(
                    status_code=400,
                    detail=(
                        f"Data belum cukup untuk training LightGBM: tersedia {counts.get(device_id, 0)} jam, "
                        f"minimal {cfg.cold_start_min_hours} jam (7 hari)."
                    ),
                )
            forecaster.train_and_save(device_id=device_id)

        fresh = forecaster.generate_forecast(device_id=device_id, persist=True)
        mqtt_worker.publish_forecast(fresh)
        return fresh.model_dump()

    @app.get("/history", tags=["Telemetry"])
    def get_history(
        device_id: str = Query(default=cfg.default_device_id),
        resolution: Literal["hourly", "raw"] = Query(
            default="hourly",
            description="Data resolution: 'hourly' aggregated or 'raw' packets",
        ),
        hours: Optional[int] = Query(
            default=None,
            ge=1,
            le=2160,
            description="Convenience window: last N hours relative to latest sample",
        ),
        start_ts: Optional[int] = Query(default=None),
        end_ts: Optional[int] = Query(default=None),
        limit: int = Query(default=720, ge=1, le=5000),
    ) -> Dict[str, Any]:
        effective_start = start_ts
        if hours is not None and effective_start is None:
            latest = db.get_latest_telemetry(device_id)
            anchor_ts = latest["ts"] if latest else int(time.time())
            effective_start = anchor_ts - hours * 3600

        rows = db.get_history(
            device_id=device_id,
            resolution=resolution,
            start_ts=effective_start,
            end_ts=end_ts,
            limit=limit,
        )
        thresholds = load_thresholds()
        enriched = []
        for r in rows:
            item = dict(r)
            if resolution == "hourly":
                cat, _, _ = evaluate_iaq(
                    eco2_ppm=item["eco2_mean"],
                    tvoc_ppb=item["tvoc_mean"],
                    dust_ugm3=item["dust_mean"],
                    aqi_uba=item["aqi_uba_max"],
                    thresholds=thresholds,
                )
            else:
                cat, _, _ = evaluate_iaq(
                    eco2_ppm=item["eco2_ppm"],
                    tvoc_ppb=item["tvoc_ppb"],
                    dust_ugm3=item["dust_ugm3"],
                    aqi_uba=item["aqi_uba"],
                    thresholds=thresholds,
                )
            item["category"] = cat
            enriched.append(item)

        return {
            "device_id": device_id,
            "is_simulation": device_id.startswith("sim-"),
            "resolution": resolution,
            "count": len(enriched),
            "items": enriched,
        }

    @app.get("/telemetry/latest", tags=["Telemetry"])
    def get_latest_telemetry(
        device_id: str = Query(default=cfg.default_device_id),
    ) -> Dict[str, Any]:
        latest = db.get_latest_telemetry(device_id)
        if latest is None:
            raise HTTPException(
                status_code=404,
                detail=f"Belum ada telemetri untuk device_id='{device_id}'.",
            )
        thresholds = load_thresholds()
        overall_cat, per_param, triggers = evaluate_iaq(
            eco2_ppm=latest["eco2_ppm"],
            tvoc_ppb=latest["tvoc_ppb"],
            dust_ugm3=latest["dust_ugm3"],
            aqi_uba=latest["aqi_uba"],
            thresholds=thresholds,
        )
        age_sec = max(0, int(time.time()) - int(latest["ts"]))
        return {
            "device_id": device_id,
            "is_simulation": device_id.startswith("sim-"),
            "stale": age_sec > 30,
            "age_seconds": age_sec,
            "category": overall_cat,
            "parameter_categories": per_param,
            "triggers": triggers,
            "telemetry": latest,
        }

    @app.get("/alerts", tags=["Alerts"])
    def get_alerts(
        device_id: Optional[str] = Query(default=None),
        limit: int = Query(default=100, ge=1, le=1000),
        start_ts: Optional[int] = Query(default=None),
        end_ts: Optional[int] = Query(default=None),
    ) -> Dict[str, Any]:
        items = db.get_alerts(
            device_id=device_id,
            limit=limit,
            start_ts=start_ts,
            end_ts=end_ts,
        )
        return {"count": len(items), "items": items}

    @app.get("/thresholds", tags=["Configuration"])
    def get_thresholds() -> Dict[str, Any]:
        return load_thresholds()

    @app.put("/thresholds", tags=["Configuration"])
    def update_thresholds(req: ThresholdUpdateRequest) -> Dict[str, Any]:
        try:
            payload_dict = {
                "parameters": {
                    k: v.model_dump() for k, v in req.parameters.items()
                }
            }
            if req.hysteresis is not None:
                payload_dict["hysteresis"] = req.hysteresis
            updated = save_thresholds(payload_dict)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

        target_dev = req.device_id or cfg.default_device_id
        mqtt_sent = mqtt_worker.publish_threshold_command(target_dev, updated)
        return {
            "thresholds": updated,
            "mqtt_cmd_published": mqtt_sent,
            "target_device_id": target_dev,
        }

    return app


app = create_app()


def main() -> None:
    cfg = get_settings()
    uvicorn.run(
        "app.main:app",
        host=cfg.api_host,
        port=cfg.api_port,
        reload=False,
        log_level=cfg.log_level.lower(),
    )


if __name__ == "__main__":
    main()
