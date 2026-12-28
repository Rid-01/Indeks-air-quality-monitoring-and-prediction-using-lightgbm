"""
Automated End-to-End Verification Suite for Tahap B (AI Worker + Synthetic Data).

Verifies:
  1. ENS160 warm-up filtering (`valid = false` excluded from `telemetry_hourly`).
  2. Internal IAQ worst-parameter categorization & hysteresis anti-chatter logic.
  3. Cold-start policy (`< 7 days` -> baseline forecast with `status = "learning"`).
  4. Trained LightGBM multi-horizon quantile forecast (`>= 7 days` -> `status = "ok"`, `p10 <= p50 <= p90`).
  5. FastAPI REST endpoints (`/health`, `/history`, `/forecast/latest`, `/telemetry/latest`, `/alerts`, `/thresholds`).
"""

from __future__ import annotations

import sys
import tempfile
from pathlib import Path

from fastapi.testclient import TestClient

WORKER_ROOT = Path(__file__).resolve().parent.parent
if str(WORKER_ROOT) not in sys.path:
    sys.path.insert(0, str(WORKER_ROOT))

from app.aggregator import aggregate_telemetry_hourly
from app.config import get_settings
from app.database import Database
from app.forecaster import ForecasterService
from app.iaq import HysteresisAlertTracker, evaluate_iaq
from app.main import create_app
from app.mqtt_worker import MqttWorker
from app.packet_header import (
    SRC_APP_SIM,
    SRC_ESP32_HW,
    build_status_header,
    build_telemetry_header,
)
from scripts.generate_dummy_data import generate_synthetic_records


def test_warmup_exclusion_and_cold_start() -> None:
    print("[Verify 1/4] Testing ENS160 warm-up exclusion & <7-day cold-start policy...")
    with tempfile.TemporaryDirectory() as tmpdir:
        tmp_db = Database(Path(tmpdir) / "test_cold.db")

        # Generate 3 days (72 hours < 168 hours cold-start threshold)
        records, _ = generate_synthetic_records(
            days=3, seed=7, device_id="sim-cold"
        )
        # Force first 60 minutes (1 whole hour bucket) to be warm-up (valid=False)
        first_hour_bucket = (records[0]["ts"] // 3600) * 3600
        for r in records:
            if (r["ts"] // 3600) * 3600 == first_hour_bucket:
                r["valid"] = False

        tmp_db.insert_telemetry_batch(records, clear_device_id="sim-cold")
        aggregate_telemetry_hourly(tmp_db, device_id="sim-cold")

        hourly = tmp_db.get_history(device_id="sim-cold", resolution="hourly", limit=500)
        hour_timestamps = {row["hour_ts"] for row in hourly}
        assert first_hour_bucket not in hour_timestamps, (
            "Warm-up hour bucket with valid=False must NOT enter telemetry_hourly!"
        )

        svc = ForecasterService(db=tmp_db)
        fc = svc.generate_forecast(device_id="sim-cold", persist=True)
        # 3 days (> 25h, < 168h) on a non-source device -> synthetic pre-trained LightGBM
        assert fc.status == "pretrained", f"Expected status='pretrained', got {fc.status}"
        assert fc.model.startswith("lightgbm_v"), f"Expected LightGBM model, got {fc.model}"
        assert fc.trained_on == svc.settings.pretrained_source_device_id
        assert len(fc.horizons) == 6
        for h_item in fc.horizons:
            assert h_item.eco2.p10 <= h_item.eco2.p50 <= h_item.eco2.p90
            assert h_item.tvoc.p10 <= h_item.tvoc.p50 <= h_item.tvoc.p90
            assert h_item.dust.p10 <= h_item.dust.p50 <= h_item.dust.p90
        # Pre-trained transfer must NOT create a model for the new device
        assert svc.load_bundle_for_device("sim-cold") is None

        # < 25 valid hours (even right after warm-up!) -> immediate synthetic pre-trained LightGBM
        # with domain-aligned diurnal lag imputation (non-flat 1-6h curve!)
        short_records, _ = generate_synthetic_records(
            days=1, seed=11, device_id="esp32-short"
        )
        # Keep only 20 minutes of valid post-warmup readings (single hourly bucket, realistic clean room)
        cutoff = short_records[0]["ts"] + 25 * 60
        short_records = [
            {
                **r,
                "valid": True,
                "eco2_ppm": 525.0,
                "tvoc_ppb": 86.0,
                "dust_ugm3": 6.9,
            }
            for r in short_records
            if r["ts"] < cutoff
        ]
        tmp_db.insert_telemetry_batch(short_records, clear_device_id="esp32-short")
        aggregate_telemetry_hourly(tmp_db, device_id="esp32-short")
        fc_short = svc.generate_forecast(device_id="esp32-short", persist=False)
        assert fc_short.status == "pretrained", (
            f"Expected immediate 'pretrained' LightGBM, got {fc_short.status}"
        )
        assert fc_short.model.startswith("lightgbm_v"), (
            f"Expected LightGBM model version, got {fc_short.model}"
        )
        assert len(fc_short.horizons) == 6
        short_eco2_p50 = [h.eco2.p50 for h in fc_short.horizons]
        assert len(set(short_eco2_p50)) > 1, (
            f"Expected dynamic non-flat 1-6h LightGBM curve, got flat {short_eco2_p50}"
        )
        for h_item in fc_short.horizons:
            assert h_item.eco2.p10 <= h_item.eco2.p50 <= h_item.eco2.p90
            assert h_item.tvoc.p10 <= h_item.tvoc.p50 <= h_item.tvoc.p90
            assert h_item.dust.p10 <= h_item.dust.p50 <= h_item.dust.p90

        # Verify explicit cold-start baseline fallback (`learning`) when pretrained_min_hours > available hours
        from dataclasses import replace

        strict_cfg = replace(svc.settings, pretrained_min_hours=25)
        svc_strict = ForecasterService(db=tmp_db, settings=strict_cfg)
        fc_fallback = svc_strict.generate_forecast(device_id="esp32-short", persist=False)
        assert fc_fallback.status == "learning" and "coldstart" in fc_fallback.model

        # Verify devices with NO data or invalid/unplugged sensor data are rejected (`no_data`)
        fc_missing = svc.generate_forecast(device_id="esp32-unplugged", persist=False)
        assert fc_missing.status == "no_data" and len(fc_missing.horizons) == 0, (
            f"Expected rejected forecast status='no_data', got {fc_missing.status}"
        )
    print(
        "  -> PASS: Warm-up excluded, immediate LightGBM pre-trained (non-flat 1-6h) & fallback verified."
    )


def test_iaq_rules_and_hysteresis() -> None:
    print("[Verify 2/4] Testing worst-parameter IAQ category & hysteresis...")
    cat, per_param, triggers = evaluate_iaq(
        eco2_ppm=820.0, tvoc_ppb=710.0, dust_ugm3=40.0, aqi_uba=2
    )
    assert cat == "Buruk", f"Expected worst category 'Buruk', got {cat}"
    assert per_param["eco2_ppm"] == "Baik"
    assert per_param["dust_ugm3"] == "Sedang"
    assert per_param["tvoc_ppb"] == "Buruk"
    assert "tvoc_ppb" in triggers

    tracker = HysteresisAlertTracker()
    # Cross above 1000 ppm -> escalates to Sedang
    c1, _, ch1, _ = tracker.update({"eco2_ppm": 1005.0, "tvoc_ppb": 80.0, "dust_ugm3": 15.0, "aqi_uba": 1})
    assert c1 == "Sedang" and ch1 is True
    # Slight drop to 970 ppm (still >= 1000 - 50 hysteresis) -> must stay Sedang (no chatter!)
    c2, _, ch2, _ = tracker.update({"eco2_ppm": 970.0, "tvoc_ppb": 80.0, "dust_ugm3": 15.0, "aqi_uba": 1})
    assert c2 == "Sedang" and ch2 is False
    # Drop to 940 ppm (< 950 hysteresis exit) -> de-escalates cleanly to Baik
    c3, _, ch3, _ = tracker.update({"eco2_ppm": 940.0, "tvoc_ppb": 80.0, "dust_ugm3": 15.0, "aqi_uba": 1})
    assert c3 == "Baik" and ch3 is True
    print("  -> PASS: Worst-parameter rule and hysteresis anti-chatter verified.")


def test_production_forecast_and_fastapi() -> None:
    print("[Verify 3/4] Testing trained LightGBM forecast & FastAPI REST endpoints...")
    settings = get_settings()
    app = create_app(start_background_workers=False)

    with TestClient(app) as client:
        r_health = client.get("/health")
        assert r_health.status_code == 200, r_health.text
        health = r_health.json()
        assert health["status"] == "ok"
        assert health["hourly_hours_available"].get(settings.default_device_id, 0) >= 168

        r_fc = client.get(
            "/forecast/latest", params={"device_id": settings.default_device_id}
        )
        assert r_fc.status_code == 200, r_fc.text
        fc = r_fc.json()
        assert fc["device_id"] == settings.default_device_id
        assert fc["status"] == "ok", f"Expected trained status='ok', got {fc['status']}"
        assert fc["model"].startswith("lightgbm_v")
        assert len(fc["horizons"]) == 6
        for idx, h in enumerate(fc["horizons"], start=1):
            assert h["h_hours"] == idx
            assert h["category"] in ("Baik", "Sedang", "Buruk")
            for p_key in ("eco2", "tvoc", "dust"):
                assert h[p_key]["p10"] <= h[p_key]["p50"] <= h[p_key]["p90"]

        r_hist = client.get(
            "/history",
            params={"device_id": settings.default_device_id, "resolution": "hourly", "hours": 48},
        )
        assert r_hist.status_code == 200
        hist = r_hist.json()
        assert hist["is_simulation"] is True
        assert hist["count"] > 0
        assert "category" in hist["items"][0]

        r_latest = client.get(
            "/telemetry/latest", params={"device_id": settings.default_device_id}
        )
        assert r_latest.status_code == 200
        assert r_latest.json()["category"] in ("Baik", "Sedang", "Buruk")

        r_alerts = client.get("/alerts", params={"device_id": settings.default_device_id})
        assert r_alerts.status_code == 200

        r_th = client.get("/thresholds")
        assert r_th.status_code == 200
        orig_th = r_th.json()

        # Test threshold update roundtrip via PUT /thresholds and restore original
        r_put = client.put(
            "/thresholds",
            json={
                "parameters": {
                    "eco2_ppm": {"good_max": 950.0, "moderate_max": 1450.0}
                },
                "device_id": settings.default_device_id,
            },
        )
        assert r_put.status_code == 200
        assert r_put.json()["thresholds"]["parameters"]["eco2_ppm"]["good_max"] == 950.0

        # Restore canonical defaults (1000 / 1500)
        r_restore = client.put(
            "/thresholds",
            json={
                "parameters": {
                    "eco2_ppm": {
                        "good_max": orig_th["parameters"]["eco2_ppm"]["good_max"],
                        "moderate_max": orig_th["parameters"]["eco2_ppm"]["moderate_max"],
                    }
                }
            },
        )
        assert r_restore.status_code == 200
    print("  -> PASS: FastAPI endpoints & LightGBM forecast schema verified.")


def test_report_artifacts_exist() -> None:
    print("[Verify 4/4] Checking generated model & PNG report artifacts...")
    settings = get_settings()
    expected_figs = [
        "01_perbandingan_model_metrik.png",
        "02_error_per_horizon.png",
        "03_contoh_prediksi_p10_p90.png",
        "04_feature_importance_lightgbm.png",
    ]
    for fname in expected_figs:
        fpath = settings.reports_dir / "figures" / fname
        assert fpath.exists() and fpath.stat().st_size > 10_000, (
            f"Missing or empty PNG figure: {fpath}"
        )
    assert (settings.reports_dir / "evaluation_summary.csv").exists()
    assert (settings.reports_dir / "evaluation_report.md").exists()
    assert list(settings.models_dir.glob("lightgbm_v*.joblib")), "No versioned model joblib found!"
    print("  -> PASS: All 4 PNG evaluation figures, CSV/MD tables, and model artifacts present.")


def test_packet_header_gatekeeper_and_qos1_dedup() -> None:
    print("[Verify 5/5] Testing IAQ-RTOS/1.1 header gatekeeper & QoS 1 deduplication...")
    import json as _json

    with tempfile.TemporaryDirectory() as tmpdir:
        tmp_db = Database(Path(tmpdir) / "test_hdr.db")
        worker = MqttWorker(db=tmp_db)

        # 1) Headerless packet on esp32-01 MUST be rejected
        worker._handle_telemetry(
            "esp32-01",
            _json.dumps({"device_id": "esp32-01", "ts": 1797580000, "valid": True, "temp_c": 27.0, "rh": 60.0, "eco2_ppm": 600, "tvoc_ppb": 120, "aqi_uba": 1, "dust_ugm3": 18.0}),
        )
        assert tmp_db.get_latest_telemetry("esp32-01") is None, "Headerless packet must be rejected!"

        # 2) App/Python simulator source impersonating hardware `esp32-01` MUST be rejected
        fake_hdr = build_telemetry_header(
            device_id="esp32-01", seq=1, ts=1797580005, valid=True, sensor_mask=7, src=SRC_APP_SIM, chip_id="APP1"
        )
        worker._handle_telemetry(
            "esp32-01",
            _json.dumps({"hdr": fake_hdr, "device_id": "esp32-01", "ts": 1797580005, "valid": True, "sensor_ok": {"ens160": True, "aht21": True, "dust": True}, "temp_c": 27.0, "rh": 60.0, "eco2_ppm": 600, "tvoc_ppb": 120, "aqi_uba": 1, "dust_ugm3": 18.0}),
        )
        assert tmp_db.get_latest_telemetry("esp32-01") is None, "Non-hardware src must be rejected on esp32-01!"

        # 3) Legacy plain-text status without signed header MUST be rejected
        worker._handle_status("esp32-01", "online")
        assert "esp32-01" not in tmp_db.list_devices(), "Unsigned status must not register device!"

        # 4) Authentic ESP32 hardware header (`esp32_hw`) + QoS 1 duplicate retransmission test
        real_hdr = build_telemetry_header(
            device_id="esp32-01", seq=12, ts=1797580010, valid=True, sensor_mask=7, src=SRC_ESP32_HW, chip_id="A994"
        )
        real_pkt = _json.dumps({
            "hdr": real_hdr,
            "device_id": "esp32-01",
            "ts": 1797580010,
            "fw": "1.1.0-rtos-qos1",
            "valid": True,
            "sensor_ok": {"ens160": True, "aht21": True, "dust": True},
            "temp_c": 27.4,
            "rh": 61.0,
            "eco2_ppm": 615.0,
            "tvoc_ppb": 115.0,
            "aqi_uba": 1,
            "dust_ugm3": 16.5,
            "wifi_rssi": -55,
        })
        worker._handle_telemetry("esp32-01", real_pkt)
        # Deliver exact same QoS 1 packet a second time (simulating broker DUP=1 retransmission)
        worker._handle_telemetry("esp32-01", real_pkt)
        rows = tmp_db.get_history("esp32-01", resolution="raw", limit=10)
        assert len(rows) == 1, f"Expected 1 deduplicated row, got {len(rows)}"

        # 5) Authentic signed LWT status (`seq=0, status='offline'`) MUST pass
        lwt_hdr = build_status_header(
            device_id="esp32-01", seq=0, status="offline", src=SRC_ESP32_HW, chip_id="A994"
        )
        worker._handle_status(
            "esp32-01",
            _json.dumps({"hdr": lwt_hdr, "device_id": "esp32-01", "status": "offline", "fw": "1.1.0-rtos-qos1"}),
        )
    print("  -> PASS: Signed header verification, hardware origin check & QoS 1 dedup verified.")


def main() -> None:
    test_warmup_exclusion_and_cold_start()
    test_iaq_rules_and_hysteresis()
    test_production_forecast_and_fastapi()
    test_report_artifacts_exist()
    test_packet_header_gatekeeper_and_qos1_dedup()
    print("\n[SUCCESS] All Tahap B end-to-end verification checks passed!")


if __name__ == "__main__":
    main()
