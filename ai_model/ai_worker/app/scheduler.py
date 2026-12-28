"""
Periodic background scheduler for hourly aggregation, 1-6h forecast publishing,
and scheduled LightGBM model retraining.
"""

from __future__ import annotations

import logging
import threading
import time
from typing import Dict, Optional

from app.aggregator import aggregate_telemetry_hourly
from app.config import Settings, get_settings
from app.database import Database
from app.forecaster import ForecasterService
from app.mqtt_worker import MqttWorker

logger = logging.getLogger("iaq.scheduler")


class WorkerScheduler:
    """Runs periodic aggregation, forecast inference/publishing, and model retraining."""

    def __init__(
        self,
        db: Database,
        forecaster: ForecasterService,
        mqtt_worker: MqttWorker,
        settings: Optional[Settings] = None,
    ) -> None:
        self.settings = settings or get_settings()
        self.db = db
        self.forecaster = forecaster
        self.mqtt_worker = mqtt_worker

        self._stop_event = threading.Event()
        self._thread: Optional[threading.Thread] = None
        self._last_retrain_by_device: Dict[str, float] = {}

    def start(self) -> None:
        if self._thread is not None and self._thread.is_alive():
            return
        self._stop_event.clear()
        self._thread = threading.Thread(
            target=self._loop, name="iaq-worker-scheduler", daemon=True
        )
        self._thread.start()
        logger.info(
            "Background scheduler started (forecast_interval=%ds, retrain_interval=%dh).",
            self.settings.forecast_interval_seconds,
            self.settings.retrain_interval_hours,
        )

    def stop(self) -> None:
        self._stop_event.set()
        if self._thread is not None:
            self._thread.join(timeout=3.0)
        logger.info("Background scheduler stopped.")

    def run_cycle_once(self, force_retrain: bool = False) -> None:
        """Execute one aggregation + optional retrain + forecast publish cycle across devices."""
        devices = self.db.list_devices()
        if not devices:
            devices = [self.settings.default_device_id]

        now = time.time()
        retrain_period_sec = self.settings.retrain_interval_hours * 3600.0

        for device_id in devices:
            try:
                # Refresh recent 48 hours of hourly buckets from valid raw telemetry
                latest_raw = self.db.get_latest_telemetry(device_id)
                since_ts = (latest_raw["ts"] - 48 * 3600) if latest_raw else None
                aggregate_telemetry_hourly(
                    self.db, device_id=device_id, since_ts=since_ts
                )

                hourly_counts = self.db.get_hourly_counts_by_device()
                avail_hours = hourly_counts.get(device_id, 0)

                # Check if scheduled retraining is due and cold-start threshold (>= 7 days) is satisfied.
                # `strict=True`: a device without its OWN model must never inherit another device's
                # training timestamp (e.g. esp32-01 must not wait for sim-01's retrain schedule).
                active_rec = self.db.get_active_model_record(device_id, strict=True)
                last_trained = (
                    float(active_rec["trained_at"])
                    if active_rec
                    else self._last_retrain_by_device.get(device_id, 0.0)
                )
                should_retrain = force_retrain or (
                    avail_hours >= self.settings.cold_start_min_hours
                    and (now - last_trained) >= retrain_period_sec
                )

                if should_retrain and avail_hours >= self.settings.cold_start_min_hours:
                    logger.info(
                        "Scheduled retrain triggered for device '%s' (%d valid hours)...",
                        device_id,
                        avail_hours,
                    )
                    bundle = self.forecaster.train_and_save(device_id=device_id)
                    self._last_retrain_by_device[device_id] = now
                    logger.info(
                        "Retrained new active model version '%s' for device '%s'.",
                        bundle["version"],
                        device_id,
                    )

                forecast = self.forecaster.generate_forecast(
                    device_id=device_id, persist=True
                )
                self.mqtt_worker.publish_forecast(forecast)
            except Exception as exc:
                logger.exception(
                    "Scheduler cycle error for device_id='%s': %s", device_id, exc
                )

    def _loop(self) -> None:
        # Run an initial forecast sync right after startup
        self.run_cycle_once(force_retrain=False)
        interval = max(10, self.settings.forecast_interval_seconds)
        while not self._stop_event.wait(timeout=interval):
            self.run_cycle_once(force_retrain=False)
