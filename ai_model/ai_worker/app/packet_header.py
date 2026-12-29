"""
IAQ-RTOS/1.1 Packet Header Signing & Gatekeeper Verification (QoS 1).

Ensures that telemetry, status (including LWT), and alert packets arriving over MQTT
carry a complete, authentic header (`hdr`) with a matching 32-bit FNV-1a checksum (`chk`)
and authorized origin (`src == "esp32_hw"` required for non-simulation devices).
"""

from __future__ import annotations

import json
from typing import Any, Dict, Optional, Tuple

PROTO_VERSION = "IAQ-RTOS/1.1"
PROTO_SALT = "IAQ2026"

SRC_ESP32_HW = "esp32_hw"
SRC_PY_SIM = "py_sim"
SRC_APP_SIM = "app_sim"

ALLOWED_SIM_SOURCES = {SRC_ESP32_HW, SRC_PY_SIM, SRC_APP_SIM}


def compute_fnv1a_hex(canonical: str) -> str:
    """Compute 32-bit FNV-1a checksum over UTF-8 bytes and return 8-char uppercase HEX."""
    h = 0x811C9DC5
    for b in canonical.encode("utf-8"):
        h ^= b
        h = (h * 0x01000193) & 0xFFFFFFFF
    return f"{h:08X}"


def is_simulation_device(device_id: str) -> bool:
    """Return True when `device_id` belongs to simulation namespace (`sim-*`)."""
    return device_id.strip().lower().startswith("sim-")


def extract_sensor_mask(data: Dict[str, Any]) -> int:
    """
    Build 3-bit sensor presence bitmask identical to ESP32 firmware:
    bit2 (4) = MH-Z19C (CO2), bit1 (2) = DHT11 (Temp/RH), bit0 (1) = Sharp Dust.
    """
    s_ok = data.get("sensor_ok")
    if isinstance(s_ok, dict):
        co2_ok = bool(s_ok.get("mhz19c", s_ok.get("ens160", False)))
        th_ok = bool(s_ok.get("dht11", s_ok.get("aht21", False)))
        dust_ok = bool(s_ok.get("dust", False))
    else:
        co2_ok = (data.get("eco2_ppm") is not None) or (data.get("eco2") is not None)
        th_ok = (
            (data.get("temp_c") is not None or data.get("temp") is not None)
            and (data.get("rh") is not None or data.get("hum") is not None)
        )
        dust_ok = (
            data.get("dust_ugm3") is not None
            or data.get("dust") is not None
            or data.get("pm25") is not None
        )
    return (4 if co2_ok else 0) | (2 if th_ok else 0) | (1 if dust_ok else 0)


def build_telemetry_header(
    *,
    device_id: str,
    seq: int,
    ts: int,
    valid: bool,
    sensor_mask: int,
    src: str = SRC_PY_SIM,
    chip_id: str = "SIM01",
    qos: int = 1,
) -> Dict[str, Any]:
    """Create signed `hdr` dictionary for a `/telemetry` JSON packet."""
    chip_norm = chip_id.strip().upper()
    valid_bit = 1 if valid else 0
    canonical = (
        f"T|{PROTO_VERSION}|{src}|{device_id}|{int(seq)}|{int(ts)}|"
        f"{valid_bit}|{int(sensor_mask)}|{chip_norm}|{PROTO_SALT}"
    )
    return {
        "proto": PROTO_VERSION,
        "src": src,
        "seq": int(seq),
        "qos": int(qos),
        "chip_id": chip_norm,
        "chk": compute_fnv1a_hex(canonical),
    }


def build_status_header(
    *,
    device_id: str,
    seq: int,
    status: str,
    src: str = SRC_PY_SIM,
    chip_id: str = "SIM01",
    qos: int = 1,
) -> Dict[str, Any]:
    """Create signed `hdr` dictionary for a `/status` JSON packet (`seq=0` allowed for LWT)."""
    chip_norm = chip_id.strip().upper()
    status_norm = status.strip().lower()
    canonical = (
        f"S|{PROTO_VERSION}|{src}|{device_id}|{int(seq)}|"
        f"{status_norm}|{chip_norm}|{PROTO_SALT}"
    )
    return {
        "proto": PROTO_VERSION,
        "src": src,
        "seq": int(seq),
        "qos": int(qos),
        "chip_id": chip_norm,
        "chk": compute_fnv1a_hex(canonical),
    }


def build_alert_header(
    *,
    device_id: str,
    seq: int,
    ts: int,
    category: str,
    src: str = SRC_PY_SIM,
    chip_id: str = "SIM01",
    qos: int = 1,
) -> Dict[str, Any]:
    """Create signed `hdr` dictionary for an `/alert` JSON packet."""
    chip_norm = chip_id.strip().upper()
    canonical = (
        f"A|{PROTO_VERSION}|{src}|{device_id}|{int(seq)}|{int(ts)}|"
        f"{category}|{chip_norm}|{PROTO_SALT}"
    )
    return {
        "proto": PROTO_VERSION,
        "src": src,
        "seq": int(seq),
        "qos": int(qos),
        "chip_id": chip_norm,
        "chk": compute_fnv1a_hex(canonical),
    }


def _validate_common_header(
    data: Dict[str, Any],
    expected_device_id: str,
    *,
    allow_zero_seq: bool = False,
) -> Tuple[bool, str, Optional[Dict[str, Any]]]:
    """Check header completeness, protocol version, device_id match, and hardware origin rule."""
    hdr = data.get("hdr")
    if not isinstance(hdr, dict):
        return False, "missing 'hdr' object", None

    required = ("proto", "src", "seq", "chip_id", "chk")
    for field in required:
        if field not in hdr or hdr[field] is None or str(hdr[field]).strip() == "":
            return False, f"incomplete header: missing '{field}'", None

    proto = str(hdr["proto"]).strip()
    if proto != PROTO_VERSION:
        return False, f"unsupported protocol '{proto}' (expected '{PROTO_VERSION}')", None

    payload_dev = str(data.get("device_id", "")).strip()
    if payload_dev != expected_device_id:
        return (
            False,
            f"device_id mismatch (payload='{payload_dev}' vs topic='{expected_device_id}')",
            None,
        )

    src = str(hdr["src"]).strip()
    if is_simulation_device(expected_device_id):
        if src not in ALLOWED_SIM_SOURCES:
            return False, f"unauthorized source '{src}' for simulation device", None
    else:
        if src != SRC_ESP32_HW:
            return (
                False,
                f"hardware device '{expected_device_id}' requires src='{SRC_ESP32_HW}', got '{src}'",
                None,
            )

    try:
        seq = int(hdr["seq"])
    except (TypeError, ValueError):
        return False, "non-integer 'seq' in header", None

    min_seq = 0 if allow_zero_seq else 1
    if seq < min_seq:
        return False, f"invalid seq={seq} (must be >= {min_seq})", None

    chk = str(hdr["chk"]).strip().upper()
    if len(chk) != 8:
        return False, "malformed 'chk' length", None

    norm_hdr = {
        "proto": proto,
        "src": src,
        "seq": seq,
        "qos": int(hdr.get("qos", 1)),
        "chip_id": str(hdr["chip_id"]).strip().upper(),
        "chk": chk,
    }
    return True, "ok", norm_hdr


def verify_telemetry_packet(
    data: Dict[str, Any], expected_device_id: str
) -> Tuple[bool, str]:
    """Verify completeness, hardware origin, and FNV-1a checksum of a `/telemetry` packet."""
    ok, reason, hdr = _validate_common_header(
        data, expected_device_id, allow_zero_seq=False
    )
    if not ok or hdr is None:
        return False, reason

    if "ts" not in data or data["ts"] is None:
        return False, "missing 'ts' in telemetry payload"

    try:
        ts = int(data["ts"])
    except (TypeError, ValueError):
        return False, "invalid 'ts' in telemetry payload"

    raw_valid = bool(data.get("valid", True))
    mask = extract_sensor_mask(data)
    # Match firmware: valid can only be true when all 3 sensors are present (mask == 7)
    effective_valid = raw_valid and (mask == 7)
    # Accept either raw_valid or effective_valid if firmware already set valid=False on missing sensor
    candidates = {1 if raw_valid else 0, 1 if effective_valid else 0}
    for valid_bit in candidates:
        canonical = (
            f"T|{hdr['proto']}|{hdr['src']}|{expected_device_id}|{hdr['seq']}|"
            f"{ts}|{valid_bit}|{mask}|{hdr['chip_id']}|{PROTO_SALT}"
        )
        if compute_fnv1a_hex(canonical) == hdr["chk"]:
            return True, "ok"

    return False, "header checksum ('chk') mismatch"


def verify_status_packet(
    raw_text: str, expected_device_id: str
) -> Tuple[bool, str, Optional[Dict[str, Any]]]:
    """Verify completeness, hardware origin, and FNV-1a checksum of a `/status` JSON packet."""
    if not raw_text.startswith("{"):
        return False, "legacy plain-text status without JSON header rejected", None

    try:
        data = json.loads(raw_text)
    except Exception:
        return False, "malformed JSON in status payload", None

    if not isinstance(data, dict):
        return False, "status payload is not a JSON object", None

    ok, reason, hdr = _validate_common_header(
        data, expected_device_id, allow_zero_seq=True
    )
    if not ok or hdr is None:
        return False, reason, None

    status_norm = str(data.get("status", "")).strip().lower()
    if status_norm not in {"online", "offline"}:
        return False, f"invalid status value '{status_norm}'", None

    canonical = (
        f"S|{hdr['proto']}|{hdr['src']}|{expected_device_id}|{hdr['seq']}|"
        f"{status_norm}|{hdr['chip_id']}|{PROTO_SALT}"
    )
    if compute_fnv1a_hex(canonical) != hdr["chk"]:
        return False, "status header checksum ('chk') mismatch", None

    return True, "ok", data


def verify_alert_packet(
    data: Dict[str, Any], expected_device_id: str
) -> Tuple[bool, str]:
    """Verify completeness, hardware origin, and FNV-1a checksum of an `/alert` JSON packet."""
    ok, reason, hdr = _validate_common_header(
        data, expected_device_id, allow_zero_seq=False
    )
    if not ok or hdr is None:
        return False, reason

    try:
        ts = int(data["ts"])
    except (KeyError, TypeError, ValueError):
        return False, "missing or invalid 'ts' in alert payload"

    category = str(data.get("category", "")).strip()
    canonical = (
        f"A|{hdr['proto']}|{hdr['src']}|{expected_device_id}|{hdr['seq']}|"
        f"{ts}|{category}|{hdr['chip_id']}|{PROTO_SALT}"
    )
    if compute_fnv1a_hex(canonical) != hdr["chk"]:
        return False, "alert header checksum ('chk') mismatch"

    return True, "ok"
