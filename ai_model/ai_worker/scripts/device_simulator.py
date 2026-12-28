"""
ESP32 Device Simulator for end-to-end testing without physical hardware.

Features:
  - Publishes identical telemetry JSON and topic structure as the real ESP32 firmware:
      * iaq_rido/{device_id}/telemetry
      * iaq_rido/{device_id}/status (retained + Last Will "offline")
      * iaq_rido/{device_id}/alert  (hysteresis threshold transitions)
      * Subscribes to iaq_rido/{device_id}/cmd (dynamic threshold updates from Flutter)
  - Default `device_id` is "sim-01" (triggers "Mode Simulasi" badge in Flutter app).
  - Supports time-lapse acceleration (`--speedup`) so 1-6h forecast updates can be
    demonstrated live in minutes during a university presentation.
  - Supports `--mode mqtt|sqlite|both` so local testing works even without internet.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import signal
import ssl
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, Optional

import numpy as np
import paho.mqtt.client as mqtt

WORKER_ROOT = Path(__file__).resolve().parent.parent
if str(WORKER_ROOT) not in sys.path:
    sys.path.insert(0, str(WORKER_ROOT))

from app.aggregator import aggregate_telemetry_hourly
from app.config import get_settings, load_thresholds, save_thresholds
from app.database import Database
from app.iaq import HysteresisAlertTracker, derive_ens160_aqi_uba
from app.packet_header import (
    SRC_ESP32_HW,
    SRC_PY_SIM,
    build_alert_header,
    build_status_header,
    build_telemetry_header,
    is_simulation_device,
)
from app.schemas import AlertEvent, PacketHeader, TelemetryPayload


class Esp32DeviceSimulator:
    """Stateful physical-like indoor sensor simulator publishing over TLS MQTT and/or SQLite."""

    def __init__(
        self,
        device_id: str = "sim-01",
        interval_sec: float = 5.0,
        speedup: float = 1.0,
        warmup_packets: int = 3,
        scenario: str = "auto",
        mode: str = "mqtt",
        seed: int = 101,
    ) -> None:
        self.settings = get_settings()
        self.device_id = device_id
        self.interval_sec = max(0.2, interval_sec)
        self.speedup = max(1.0, speedup)
        self.warmup_remaining = max(0, warmup_packets)
        self.warmup_total_sec = max(1, int(round(max(1, warmup_packets) * self.interval_sec)))
        self.scenario = scenario
        self.mode = mode
        self.rng = np.random.default_rng(seed)

        self.thresholds = load_thresholds()
        self.alert_tracker = HysteresisAlertTracker()
        self.db: Optional[Database] = (
            Database(self.settings.sqlite_db_path)
            if mode in ("sqlite", "both")
            else None
        )

        # Simulated clock starts from max(current time, latest DB timestamp + 60s)
        self.sim_ts = float(int(time.time()))
        if self.db is not None:
            latest = self.db.get_latest_telemetry(device_id)
            if latest and latest["ts"] >= self.sim_ts:
                self.sim_ts = float(latest["ts"] + 60)

        # Continuous internal sensor physics state
        self.eco2 = 540.0
        self.tvoc_spike = 0.0
        self.dust_spike = 0.0
        self.running = True

        self.topic_prefix = f"{self.settings.mqtt_topic_prefix}/{self.device_id}"
        self.mqtt_client: Optional[mqtt.Client] = None
        self.mqtt_connected = False
        self.packet_seq = 0
        self.chip_id = "SIM01"
        self.header_src = (
            SRC_PY_SIM if is_simulation_device(self.device_id) else SRC_ESP32_HW
        )

    def _next_seq(self) -> int:
        self.packet_seq += 1
        return self.packet_seq

    def _setup_mqtt(self) -> None:
        username = (
            os.getenv("SIM_MQTT_USERNAME", "").strip()
            or self.settings.mqtt_username
        )
        password = (
            os.getenv("SIM_MQTT_PASSWORD", "").strip()
            or self.settings.mqtt_password
        )
        if not self.settings.mqtt_host:
            raise RuntimeError(
                "MQTT_HOST is empty in `.env`. Fill HiveMQ Cloud host or run with `--mode sqlite`."
            )

        client_id = f"iaq-sim-{self.device_id}-{int(time.time()) % 10000}"
        client = mqtt.Client(
            mqtt.CallbackAPIVersion.VERSION2,
            client_id=client_id,
            protocol=mqtt.MQTTv311,
        )
        if username:
            client.username_pw_set(username, password)

        if self.settings.mqtt_use_tls:
            ctx = ssl.create_default_context()
            client.tls_set_context(ctx)

        # Configure signed Last Will and Testament (LWT) on status topic (QoS 1, retained)
        lwt_payload = json.dumps(
            {
                "hdr": build_status_header(
                    device_id=self.device_id,
                    seq=0,
                    status="offline",
                    src=self.header_src,
                    chip_id=self.chip_id,
                ),
                "device_id": self.device_id,
                "status": "offline",
                "fw": "1.1.0-sim",
                "ts": int(time.time()),
            }
        )
        client.will_set(
            f"{self.topic_prefix}/status",
            payload=lwt_payload,
            qos=1,
            retain=True,
        )

        client.on_connect = self._on_connect
        client.on_disconnect = self._on_disconnect
        client.on_message = self._on_message
        client.reconnect_delay_set(min_delay=1, max_delay=30)

        print(
            f"[Simulator] Connecting to HiveMQ TLS broker "
            f"{self.settings.mqtt_host}:{self.settings.mqtt_port} as {client_id}..."
        )
        client.connect(self.settings.mqtt_host, self.settings.mqtt_port, keepalive=60)
        client.loop_start()
        self.mqtt_client = client

    def _on_connect(
        self,
        client: mqtt.Client,
        userdata: Any,
        flags: Any,
        reason_code: Any,
        properties: Any = None,
    ) -> None:
        if reason_code == 0:
            self.mqtt_connected = True
            print(f"[Simulator] Connected to MQTT broker. Topic root: {self.topic_prefix}")
            online_payload = json.dumps(
                {
                    "hdr": build_status_header(
                        device_id=self.device_id,
                        seq=self._next_seq(),
                        status="online",
                        src=self.header_src,
                        chip_id=self.chip_id,
                    ),
                    "device_id": self.device_id,
                    "status": "online",
                    "fw": "1.1.0-sim",
                    "ts": int(self.sim_ts),
                }
            )
            client.publish(
                f"{self.topic_prefix}/status",
                payload=online_payload,
                qos=1,
                retain=True,
            )
            client.subscribe(f"{self.topic_prefix}/cmd", qos=1)
        else:
            print(f"[Simulator] MQTT connection failed with reason: {reason_code}")

    def _on_disconnect(
        self,
        client: mqtt.Client,
        userdata: Any,
        disconnect_flags: Any,
        reason_code: Any,
        properties: Any = None,
    ) -> None:
        self.mqtt_connected = False
        if self.running:
            print(f"[Simulator] Disconnected (reason={reason_code}). Auto-reconnecting...")

    def _on_message(
        self, client: mqtt.Client, userdata: Any, msg: mqtt.MQTTMessage
    ) -> None:
        """Handle live threshold update commands published to iaq_rido/{device_id}/cmd."""
        try:
            data = json.loads(msg.payload.decode("utf-8"))
            if data.get("cmd") == "set_thresholds" and "thresholds" in data:
                self.thresholds = save_thresholds(data["thresholds"])
                print("[Simulator] Updated local thresholds via MQTT /cmd!")
        except Exception as exc:
            print(f"[Simulator] Invalid /cmd payload ignored: {exc}")

    def _step_physics(self, dt_seconds: float) -> TelemetryPayload:
        dt_min = max(0.05, dt_seconds / 60.0)
        local_dt = datetime.fromtimestamp(self.sim_ts + 7 * 3600, tz=timezone.utc)
        local_hour = local_dt.hour + local_dt.minute / 60.0

        diurnal = 2.2 * math.sin(2.0 * math.pi * (local_hour - 8.5) / 24.0)
        temp_c = round(float(27.6 + diurnal + self.rng.normal(0.0, 0.12)), 2)
        rh = round(float(np.clip(65.5 - 3.0 * diurnal + self.rng.normal(0.0, 0.5), 35.0, 92.0)), 2)

        # Scenario presets for live classroom demo
        if self.scenario == "clean":
            occ, vent = 0.5, 0.05
        elif self.scenario == "crowded":
            occ, vent = 4.5, 0.010
        elif self.scenario == "voc_spike":
            occ, vent = 1.8, 0.018
            if self.tvoc_spike < 450.0:
                self.tvoc_spike = 780.0
        elif self.scenario == "dust_spike":
            occ, vent = 1.5, 0.020
            if self.dust_spike < 45.0:
                self.dust_spike = 88.0
        else:
            # Automatic realistic diurnal variation
            if 17.5 <= local_hour <= 22.5:
                occ, vent = 2.6, 0.014
            elif 6.5 <= local_hour <= 9.0:
                occ, vent = 2.0, 0.035
            elif 0.0 <= local_hour < 6.5:
                occ, vent = 1.0, 0.012
            else:
                occ, vent = 1.1, 0.024

            if self.rng.random() < 0.015 * min(dt_min, 5.0):
                self.tvoc_spike += float(self.rng.uniform(220.0, 620.0))
            if self.rng.random() < 0.012 * min(dt_min, 5.0):
                self.dust_spike += float(self.rng.uniform(25.0, 65.0))

        # Integrate over dt_min using exact exponential step so large time-lapse steps stay stable
        decay_factor = math.exp(-vent * dt_min)
        steady_co2 = 418.0 + (11.5 * occ) / max(vent, 1e-4)
        self.eco2 = steady_co2 + (self.eco2 - steady_co2) * decay_factor

        self.tvoc_spike *= math.exp(-0.025 * dt_min)
        self.dust_spike *= math.exp(-0.030 * dt_min)

        is_valid = self.warmup_remaining == 0
        if self.warmup_remaining > 0:
            self.warmup_remaining -= 1

        if is_valid:
            meas_eco2 = round(float(max(400.0, self.eco2 + self.rng.normal(0.0, 10.0))), 1)
            meas_tvoc = round(
                float(max(10.0, 55.0 + 36.0 * occ + self.tvoc_spike + self.rng.normal(0.0, 7.0))),
                1,
            )
            aqi_uba = derive_ens160_aqi_uba(meas_eco2, meas_tvoc)
        else:
            meas_eco2 = 400.0
            meas_tvoc = 0.0
            aqi_uba = 1

        meas_dust = round(
            float(max(2.0, 14.0 + 4.0 * occ + self.dust_spike + self.rng.normal(0.0, 1.5))),
            2,
        )
        rssi = int(np.clip(round(-54 + self.rng.normal(0.0, 3.0)), -85, -35))

        ts_int = int(self.sim_ts)
        seq = self._next_seq()
        hdr_dict = build_telemetry_header(
            device_id=self.device_id,
            seq=seq,
            ts=ts_int,
            valid=is_valid,
            sensor_mask=7,
            src=self.header_src,
            chip_id=self.chip_id,
        )
        warmup_rem_sec = (
            0
            if is_valid
            else max(1, int(round((self.warmup_remaining + 1) * self.interval_sec)))
        )
        return TelemetryPayload(
            hdr=PacketHeader.model_validate(hdr_dict),
            device_id=self.device_id,
            ts=ts_int,
            fw="1.2.0-sim",
            valid=is_valid,
            warmup_rem_s=warmup_rem_sec,
            warmup_total_s=self.warmup_total_sec,
            sensor_ok={"ens160": True, "aht21": True, "dust": True},
            temp_c=temp_c,
            rh=rh,
            eco2_ppm=meas_eco2,
            tvoc_ppb=meas_tvoc,
            aqi_uba=aqi_uba,
            dust_ugm3=meas_dust,
            wifi_rssi=rssi,
        )

    def run(self, max_packets: int = 0) -> None:
        if self.mode in ("mqtt", "both"):
            self._setup_mqtt()

        sent = 0
        dt_sim = self.interval_sec * self.speedup
        print(
            f"[Simulator] Started device_id='{self.device_id}' | mode={self.mode} | "
            f"interval={self.interval_sec}s | speedup={self.speedup}x (dt_sim={dt_sim:.1f}s/packet) | "
            f"scenario={self.scenario}"
        )

        try:
            while self.running:
                payload = self._step_physics(dt_sim)
                payload_dict = payload.model_dump()
                payload_json = json.dumps(payload_dict, ensure_ascii=False)

                # Evaluate local hysteresis alert (identical logic to ESP32 Task_Alert)
                alert_event: Optional[AlertEvent] = None
                if payload.valid:
                    vals = {
                        "eco2_ppm": payload.eco2_ppm,
                        "tvoc_ppb": payload.tvoc_ppb,
                        "dust_ugm3": payload.dust_ugm3,
                        "aqi_uba": float(payload.aqi_uba),
                    }
                    new_cat, prev_cat, changed, triggers = self.alert_tracker.update(
                        vals, self.thresholds
                    )
                    if changed:
                        trig_str = ", ".join(triggers) if triggers else "normal"
                        alert_seq = self._next_seq()
                        alert_hdr = build_alert_header(
                            device_id=self.device_id,
                            seq=alert_seq,
                            ts=payload.ts,
                            category=new_cat,
                            src=self.header_src,
                            chip_id=self.chip_id,
                        )
                        alert_event = AlertEvent(
                            hdr=PacketHeader.model_validate(alert_hdr),
                            device_id=self.device_id,
                            ts=payload.ts,
                            category=new_cat,
                            prev_category=prev_cat,
                            triggers=triggers,
                            values=vals,
                            message=(
                                f"Kategori berubah {prev_cat} -> {new_cat} "
                                f"(pemicu: {trig_str})"
                            ),
                        )

                if self.mqtt_client is not None:
                    self.mqtt_client.publish(
                        f"{self.topic_prefix}/telemetry",
                        payload=payload_json,
                        qos=1,
                        retain=False,
                    )
                    if alert_event is not None:
                        self.mqtt_client.publish(
                            f"{self.topic_prefix}/alert",
                            payload=json.dumps(alert_event.model_dump(), ensure_ascii=False),
                            qos=1,
                            retain=False,
                        )

                if self.db is not None:
                    self.db.insert_telemetry(payload)
                    if alert_event is not None and alert_event.category in ("Sedang", "Buruk"):
                        self.db.insert_alert(alert_event)
                    if sent % 10 == 0:
                        aggregate_telemetry_hourly(
                            self.db,
                            device_id=self.device_id,
                            since_ts=payload.ts - 7200,
                        )

                sent += 1
                ts_label = datetime.fromtimestamp(payload.ts, tz=timezone.utc).strftime(
                    "%Y-%m-%d %H:%M:%S UTC"
                )
                status_tag = "VALID" if payload.valid else "WARM-UP(valid=false)"
                print(
                    f"[{sent:04d}] {ts_label} | {status_tag} | "
                    f"eCO2={payload.eco2_ppm:.0f}ppm TVOC={payload.tvoc_ppb:.0f}ppb "
                    f"Dust={payload.dust_ugm3:.1f}ug/m3 T={payload.temp_c:.1f}C RH={payload.rh:.1f}%"
                )
                if alert_event is not None:
                    print(f"       >>> ALERT: {alert_event.message}")

                if 0 < max_packets <= sent:
                    break

                self.sim_ts += dt_sim
                time.sleep(self.interval_sec)
        finally:
            self.shutdown()

    def shutdown(self) -> None:
        self.running = False
        if self.mqtt_client is not None:
            if self.mqtt_connected:
                offline_payload = json.dumps(
                    {
                        "hdr": build_status_header(
                            device_id=self.device_id,
                            seq=self._next_seq(),
                            status="offline",
                            src=self.header_src,
                            chip_id=self.chip_id,
                        ),
                        "device_id": self.device_id,
                        "status": "offline",
                        "fw": "1.1.0-sim",
                        "ts": int(self.sim_ts),
                    }
                )
                self.mqtt_client.publish(
                    f"{self.topic_prefix}/status",
                    payload=offline_payload,
                    qos=1,
                    retain=True,
                )
            self.mqtt_client.loop_stop()
            self.mqtt_client.disconnect()
            print("[Simulator] Disconnected cleanly (status=offline retained).")


def main() -> None:
    parser = argparse.ArgumentParser(description="IAQ ESP32 MQTT/SQLite Device Simulator")
    parser.add_argument("--device-id", type=str, default="sim-01", help="Simulated device ID (default: sim-01)")
    parser.add_argument("--interval", type=float, default=5.0, help="Real-time publish interval in seconds (default: 5.0)")
    parser.add_argument(
        "--speedup",
        type=float,
        default=1.0,
        help="Time-lapse multiplier (e.g. 120 = 10 sim-minutes per 5 real seconds)",
    )
    parser.add_argument(
        "--warmup-packets",
        type=int,
        default=3,
        help="Initial warm-up packets sent with valid=false (default: 3)",
    )
    parser.add_argument(
        "--scenario",
        choices=["auto", "clean", "crowded", "voc_spike", "dust_spike"],
        default="auto",
        help="Simulation physical scenario preset",
    )
    parser.add_argument(
        "--mode",
        choices=["mqtt", "sqlite", "both"],
        default="mqtt",
        help="Output transport: mqtt (HiveMQ TLS), sqlite (offline local test), or both",
    )
    parser.add_argument(
        "--max-packets",
        type=int,
        default=0,
        help="Stop after N packets (0 = run continuously)",
    )
    parser.add_argument("--seed", type=int, default=101, help="RNG seed")
    args = parser.parse_args()

    sim = Esp32DeviceSimulator(
        device_id=args.device_id,
        interval_sec=args.interval,
        speedup=args.speedup,
        warmup_packets=args.warmup_packets,
        scenario=args.scenario,
        mode=args.mode,
        seed=args.seed,
    )

    def _sig_handler(signum: int, frame: Any) -> None:
        print("\n[Simulator] Stopping...")
        sim.running = False

    signal.signal(signal.SIGINT, _sig_handler)
    signal.signal(signal.SIGTERM, _sig_handler)
    sim.run(max_packets=args.max_packets)


if __name__ == "__main__":
    main()
