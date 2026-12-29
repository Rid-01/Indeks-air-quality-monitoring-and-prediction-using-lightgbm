"""
TLS MQTT Ingestion & Forecast Publisher Worker for HiveMQ Cloud (port 8883).

Responsibilities:
  - Subscribes to:
      * iaq_rido/+/telemetry -> validates & stores raw telemetry into SQLite
      * iaq_rido/+/status    -> tracks device online/offline Last Will state
      * iaq_rido/+/alert     -> stores local hysteresis alert events into SQLite
  - Publishes:
      * iaq_rido/{device_id}/ai/forecast (QoS 1, retained=True)
      * iaq_rido/{device_id}/cmd         (QoS 1, threshold update command)
"""

from __future__ import annotations

from collections import deque
import json
import logging
import ssl
import threading
import time
from typing import Any, Deque, Dict, Optional, Tuple

import paho.mqtt.client as mqtt

from app.aggregator import aggregate_telemetry_hourly
from app.config import Settings, get_settings, load_thresholds
from app.database import Database
from app.iaq import HysteresisAlertTracker
from app.packet_header import (
    verify_alert_packet,
    verify_status_packet,
    verify_telemetry_packet,
)
from app.schemas import AlertEvent, ForecastPayload, TelemetryPayload

logger = logging.getLogger("iaq.mqtt")


class MqttWorker:
    """Asynchronous MQTT client wrapper integrated with SQLite persistence."""

    def __init__(
        self,
        db: Database,
        settings: Optional[Settings] = None,
        forecaster: Optional[Any] = None,
    ) -> None:
        self.settings = settings or get_settings()
        self.db = db
        self.forecaster = forecaster
        self.client: Optional[mqtt.Client] = None
        self.connected = False
        self._running = False
        self._connect_thread: Optional[threading.Thread] = None
        self._last_agg_hour_by_device: Dict[str, int] = {}
        self._fallback_trackers: Dict[str, HysteresisAlertTracker] = {}
        self._recent_device_alert_ts: Dict[str, int] = {}
        self._seen_telemetry_keys: Dict[str, Deque[Tuple[str, int, int]]] = {}
        self._seen_alert_keys: Dict[str, Deque[Tuple[str, int, int]]] = {}
        self._last_telemetry_valid: Dict[str, bool] = {}
        self._last_live_forecast_mono: Dict[str, float] = {}
        self._inflight_forecast_devices: set[str] = set()
        self._forecast_trigger_lock = threading.Lock()
        self.rejected_packets_count: int = 0

    def _is_configured(self) -> bool:
        if not self.settings.mqtt_enabled:
            return False
        host = self.settings.mqtt_host
        if not host or "your-cluster-id" in host:
            return False
        return True

    def start(self) -> None:
        """Start MQTT client loop in background without blocking FastAPI startup."""
        if not self._is_configured():
            logger.warning(
                "MQTT worker not started: MQTT_ENABLED=false or MQTT_HOST is still placeholder in .env. "
                "Running in local REST + SQLite mode."
            )
            return

        self._running = True
        client_id = f"iaq-ai-worker-{int(time.time()) % 100000}"
        client = mqtt.Client(
            mqtt.CallbackAPIVersion.VERSION2,
            client_id=client_id,
            protocol=mqtt.MQTTv311,
        )

        if self.settings.mqtt_username:
            client.username_pw_set(
                self.settings.mqtt_username,
                self.settings.mqtt_password,
            )

        if self.settings.mqtt_use_tls:
            tls_ctx = ssl.create_default_context()
            client.tls_set_context(tls_ctx)

        client.on_connect = self._on_connect
        client.on_disconnect = self._on_disconnect
        client.on_message = self._on_message
        client.reconnect_delay_set(min_delay=1, max_delay=30)

        self.client = client
        self._connect_thread = threading.Thread(
            target=self._connect_loop, name="mqtt-connect-bootstrap", daemon=True
        )
        self._connect_thread.start()

    def _connect_loop(self) -> None:
        assert self.client is not None
        while self._running:
            try:
                logger.info(
                    "Connecting to MQTT broker %s:%d (TLS=%s)...",
                    self.settings.mqtt_host,
                    self.settings.mqtt_port,
                    self.settings.mqtt_use_tls,
                )
                self.client.connect(
                    self.settings.mqtt_host,
                    self.settings.mqtt_port,
                    keepalive=60,
                )
                self.client.loop_start()
                return
            except Exception as exc:
                logger.error(
                    "Initial MQTT connection attempt failed (%s). Retrying in 10s...",
                    exc,
                )
                time.sleep(10.0)

    def stop(self) -> None:
        """Disconnect cleanly from MQTT broker."""
        self._running = False
        if self.client is not None:
            try:
                self.client.loop_stop()
                self.client.disconnect()
            except Exception:
                pass
            self.connected = False
            logger.info("MQTT worker stopped.")

    def _on_connect(
        self,
        client: mqtt.Client,
        userdata: Any,
        flags: Any,
        reason_code: Any,
        properties: Any = None,
    ) -> None:
        if reason_code == 0:
            self.connected = True
            prefix = self.settings.mqtt_topic_prefix
            topics = [
                (f"{prefix}/+/telemetry", 1),
                (f"{prefix}/+/status", 1),
                (f"{prefix}/+/alert", 1),
            ]
            client.subscribe(topics)
            logger.info(
                "Connected to HiveMQ broker and subscribed to %s/+/{telemetry,status,alert}",
                prefix,
            )
        else:
            logger.error("MQTT broker rejected connection: reason_code=%s", reason_code)

    def _on_disconnect(
        self,
        client: mqtt.Client,
        userdata: Any,
        disconnect_flags: Any,
        reason_code: Any,
        properties: Any = None,
    ) -> None:
        self.connected = False
        if self._running:
            logger.warning("MQTT disconnected (reason=%s). Auto-reconnect active.", reason_code)

    def _on_message(
        self, client: mqtt.Client, userdata: Any, msg: mqtt.MQTTMessage
    ) -> None:
        topic_parts = msg.topic.strip("/").split("/")
        if len(topic_parts) < 3:
            return

        device_id = topic_parts[1]
        channel = topic_parts[2]
        raw_text = msg.payload.decode("utf-8", errors="replace").strip()

        try:
            if channel == "telemetry":
                self._handle_telemetry(device_id, raw_text)
            elif channel == "status":
                self._handle_status(device_id, raw_text)
            elif channel == "alert":
                self._handle_alert(device_id, raw_text)
        except Exception as exc:
            logger.warning("Failed processing MQTT message on %s: %s", msg.topic, exc)

    def _handle_telemetry(self, topic_device_id: str, raw_text: str) -> None:
        data = json.loads(raw_text)
        if not isinstance(data, dict):
            self.rejected_packets_count += 1
            return

        ok, reason = verify_telemetry_packet(data, topic_device_id)
        if not ok:
            self.rejected_packets_count += 1
            logger.warning(
                "[Gatekeeper] Rejected telemetry packet on device '%s': %s",
                topic_device_id,
                reason,
            )
            return

        hdr = data["hdr"]
        dedup_key = (
            str(hdr["chip_id"]).strip().upper(),
            int(hdr["seq"]),
            int(data["ts"]),
        )
        seen = self._seen_telemetry_keys.setdefault(topic_device_id, deque(maxlen=64))
        if dedup_key in seen:
            logger.debug(
                "[QoS1] Ignored duplicate telemetry retransmission (device=%s, seq=%d)",
                topic_device_id,
                dedup_key[1],
            )
            return
        seen.append(dedup_key)

        payload = TelemetryPayload.model_validate(data)
        self.db.insert_telemetry(payload)
        self.db.update_device_status(payload.device_id, status="online", fw=payload.fw)

        # Trigger lightweight incremental hourly aggregation whenever hour bucket advances
        hour_bucket = (payload.ts // 3600) * 3600
        prev_bucket = self._last_agg_hour_by_device.get(payload.device_id)
        if prev_bucket is None or hour_bucket != prev_bucket:
            aggregate_telemetry_hourly(
                self.db,
                device_id=payload.device_id,
                since_ts=hour_bucket - 3600,
            )
            self._last_agg_hour_by_device[payload.device_id] = hour_bucket

        # Instant live forecast trigger: immediately publish LightGBM forecast on first valid
        # telemetry after server startup / warm-up completion, and refresh every ~20s during live stream
        prev_valid = self._last_telemetry_valid.get(payload.device_id)
        self._last_telemetry_valid[payload.device_id] = bool(payload.valid)
        if self.forecaster is not None:
            now_mono = time.monotonic()
            last_fc = self._last_live_forecast_mono.get(payload.device_id, 0.0)
            should_trigger_valid = payload.valid and (
                prev_valid is not True or (now_mono - last_fc) >= 20.0
            )
            should_trigger_invalid = (not payload.valid) and (prev_valid is not False)
            if should_trigger_valid or should_trigger_invalid:
                self._schedule_instant_forecast(payload.device_id, payload.ts, payload.valid)

        # Server-side fallback hysteresis tracker if device hasn't published its own /alert recently
        if payload.valid:
            tracker = self._fallback_trackers.setdefault(
                payload.device_id, HysteresisAlertTracker()
            )
            vals = {
                "eco2_ppm": float(payload.eco2_ppm) if payload.eco2_ppm is not None else 0.0,
                "dust_ugm3": float(payload.dust_ugm3) if payload.dust_ugm3 is not None else 0.0,
            }
            new_cat, prev_cat, changed, triggers = tracker.update(
                vals, load_thresholds()
            )
            last_dev_alert = self._recent_device_alert_ts.get(payload.device_id, 0)
            if (
                changed
                and new_cat in ("Sedang", "Buruk")
                and abs(payload.ts - last_dev_alert) > 15
            ):
                trig_str = ", ".join(triggers) if triggers else "threshold"
                self.db.insert_alert(
                    AlertEvent(
                        device_id=payload.device_id,
                        ts=payload.ts,
                        category=new_cat,
                        prev_category=prev_cat,
                        triggers=triggers,
                        values=vals,
                        message=f"Kategori berubah {prev_cat} -> {new_cat} (pemicu: {trig_str})",
                    )
                )

    def _handle_status(self, topic_device_id: str, raw_text: str) -> None:
        ok, reason, data = verify_status_packet(raw_text, topic_device_id)
        if not ok or data is None:
            self.rejected_packets_count += 1
            logger.warning(
                "[Gatekeeper] Rejected status packet on device '%s': %s",
                topic_device_id,
                reason,
            )
            return

        status = str(data.get("status", "offline")).strip().lower()
        fw: Optional[str] = data.get("fw")
        self.db.update_device_status(topic_device_id, status=status, fw=fw)

    def _handle_alert(self, topic_device_id: str, raw_text: str) -> None:
        data = json.loads(raw_text)
        if not isinstance(data, dict):
            self.rejected_packets_count += 1
            return

        ok, reason = verify_alert_packet(data, topic_device_id)
        if not ok:
            self.rejected_packets_count += 1
            logger.warning(
                "[Gatekeeper] Rejected alert packet on device '%s': %s",
                topic_device_id,
                reason,
            )
            return

        hdr = data["hdr"]
        dedup_key = (
            str(hdr["chip_id"]).strip().upper(),
            int(hdr["seq"]),
            int(data["ts"]),
        )
        seen = self._seen_alert_keys.setdefault(topic_device_id, deque(maxlen=32))
        if dedup_key in seen:
            return
        seen.append(dedup_key)

        alert = AlertEvent.model_validate(data)
        self._recent_device_alert_ts[alert.device_id] = alert.ts
        self.db.insert_alert(alert)

    def _schedule_instant_forecast(
        self, device_id: str, sample_ts: int, is_valid: bool
    ) -> None:
        """Run non-blocking aggregation + LightGBM inference so MQTT loop never stalls."""
        with self._forecast_trigger_lock:
            if device_id in self._inflight_forecast_devices:
                return
            self._inflight_forecast_devices.add(device_id)
            if is_valid:
                self._last_live_forecast_mono[device_id] = time.monotonic()

        def _worker() -> None:
            try:
                if is_valid:
                    aggregate_telemetry_hourly(
                        self.db, device_id=device_id, since_ts=sample_ts - 3600
                    )
                if self.forecaster is not None:
                    fc = self.forecaster.generate_forecast(
                        device_id=device_id, persist=True
                    )
                    self.publish_forecast(fc)
            except Exception as exc:
                logger.warning(
                    "Instant forecast update failed for device '%s': %s",
                    device_id,
                    exc,
                )
            finally:
                with self._forecast_trigger_lock:
                    self._inflight_forecast_devices.discard(device_id)

        threading.Thread(
            target=_worker,
            name=f"instant-fc-{device_id}",
            daemon=True,
        ).start()

    def publish_forecast(self, forecast: ForecastPayload) -> bool:
        """Publish retained forecast payload to iaq_rido/{device_id}/ai/forecast."""
        if self.client is None or not self.connected:
            return False
        topic = f"{self.settings.mqtt_topic_prefix}/{forecast.device_id}/ai/forecast"
        payload_str = json.dumps(forecast.model_dump(), ensure_ascii=False)
        info = self.client.publish(topic, payload=payload_str, qos=1, retain=True)
        logger.info(
            "Published retained forecast to %s (model=%s, status=%s, rc=%s)",
            topic,
            forecast.model,
            forecast.status,
            info.rc,
        )
        return info.rc == mqtt.MQTT_ERR_SUCCESS

    def publish_threshold_command(
        self, device_id: str, thresholds: Dict[str, Any]
    ) -> bool:
        """Broadcast updated thresholds to iaq_rido/{device_id}/cmd so ESP32 updates local alert limits."""
        if self.client is None or not self.connected:
            return False
        topic = f"{self.settings.mqtt_topic_prefix}/{device_id}/cmd"
        cmd_payload = json.dumps(
            {
                "cmd": "set_thresholds",
                "ts": int(time.time()),
                "thresholds": {
                    "parameters": thresholds["parameters"],
                    "hysteresis": thresholds.get("hysteresis", {}),
                },
            },
            ensure_ascii=False,
        )
        info = self.client.publish(topic, payload=cmd_payload, qos=1, retain=False)
        logger.info("Published threshold update command to %s (rc=%s)", topic, info.rc)
        return info.rc == mqtt.MQTT_ERR_SUCCESS
