"""Pydantic data contracts matching ESP32 MQTT payloads and Flutter REST API responses."""

from __future__ import annotations

from typing import Any, Dict, List, Literal, Optional
from pydantic import BaseModel, Field, model_validator


class PacketHeader(BaseModel):
    """Signed packet header (`hdr`) attached by ESP32 firmware or authorized simulator."""

    proto: str = Field(default="IAQ-RTOS/1.1")
    src: str = Field(default="esp32_hw")
    seq: int = Field(..., ge=0)
    qos: int = Field(default=1, ge=0, le=2)
    chip_id: str = Field(..., min_length=1)
    chk: str = Field(..., min_length=8, max_length=8)


class TelemetryPayload(BaseModel):
    """
    Exact telemetry JSON payload sent by ESP32 (MH-Z19C + DHT11 + Sharp GP2Y1010AU0F)
    or device_simulator using the 4 active features (`eco2_ppm`, `temp_c`, `rh`, `dust_ugm3`).
    """

    hdr: Optional[PacketHeader] = Field(
        default=None,
        description="Signed IAQ-RTOS/1.1 packet header (required on live MQTT ingestion)",
    )
    device_id: str = Field(..., min_length=1, examples=["sim-01"])
    ts: int = Field(..., description="Unix epoch timestamp in seconds")
    fw: str = Field(default="2.0.0", description="Firmware version string")
    valid: bool = Field(
        default=True,
        description="False during MH-Z19C preheat or when any physical sensor is disconnected",
    )
    warmup_rem_s: Optional[int] = Field(
        default=None,
        ge=0,
        description="Remaining MH-Z19C NDIR preheat countdown in seconds",
    )
    warmup_total_s: Optional[int] = Field(
        default=None,
        ge=1,
        description="Total MH-Z19C preheat duration in seconds (default 180)",
    )
    sensor_ok: Optional[Dict[str, bool]] = Field(
        default=None,
        description="Per-sensor hardware connection flags (mhz19c, dht11, dust)",
    )
    temp_c: Optional[float] = Field(
        default=None,
        description="Ambient temperature in Celsius from DHT11 (null if disconnected)",
    )
    rh: Optional[float] = Field(
        default=None,
        description="Relative humidity in percent from DHT11 (null if disconnected)",
    )
    eco2_ppm: Optional[float] = Field(
        default=None,
        description="NDIR CO2 concentration in ppm from Winsen MH-Z19C (null if disconnected)",
    )
    dust_ugm3: Optional[float] = Field(
        default=None,
        ge=0.0,
        description="Estimated dust / PM2.5 index in ug/m3 from Sharp GP2Y1010AU0F (null if disconnected)",
    )
    wifi_rssi: int = Field(default=-60, description="Wi-Fi signal strength in dBm")

    @model_validator(mode="before")
    @classmethod
    def normalize_short_key_aliases(cls, raw: Any) -> Any:
        """Accept short key aliases (`eco2`, `temp`, `hum`, `pm25`/`dust`) cleanly."""
        if not isinstance(raw, dict):
            return raw
        data = dict(raw)
        if "eco2_ppm" not in data and "eco2" in data:
            data["eco2_ppm"] = data["eco2"]
        if "temp_c" not in data and "temp" in data:
            data["temp_c"] = data["temp"]
        if "rh" not in data and "hum" in data:
            data["rh"] = data["hum"]
        if "dust_ugm3" not in data:
            if "pm25" in data:
                data["dust_ugm3"] = data["pm25"]
            elif "dust" in data:
                data["dust_ugm3"] = data["dust"]
        # Strip any legacy tvoc / aqi_uba keys
        data.pop("tvoc_ppb", None)
        data.pop("tvoc", None)
        data.pop("aqi_uba", None)
        return data

    @model_validator(mode="after")
    def enforce_invalid_when_sensor_missing(self) -> "TelemetryPayload":
        missing_any = any(
            v is None
            for v in (
                self.temp_c,
                self.rh,
                self.eco2_ppm,
                self.dust_ugm3,
            )
        )
        sensor_fault = bool(
            self.sensor_ok and any(not ok for ok in self.sensor_ok.values())
        )
        if missing_any or sensor_fault:
            self.valid = False
        return self


class QuantilePrediction(BaseModel):
    """Probabilistic P10 / P50 / P90 prediction for a single IAQ parameter."""

    p10: float
    p50: float
    p90: float


class HorizonForecast(BaseModel):
    """Single-step ahead forecast (h_hours = 1..6) for CO2 (`eco2`) and Dust/PM2.5 (`dust`)."""

    h_hours: int = Field(..., ge=1, le=6)
    eco2: QuantilePrediction
    dust: QuantilePrediction
    category: Literal["Baik", "Sedang", "Buruk"]


class ForecastPayload(BaseModel):
    """Exact forecast JSON published to iaq_rido/{device_id}/ai/forecast."""

    device_id: str
    generated_at: int
    model: str
    status: Literal["ok", "pretrained", "learning", "no_data"]
    message: Optional[str] = None
    trained_on: Optional[str] = Field(
        default=None,
        description="device_id whose dataset trained the model (e.g. 'sim-01' for pre-trained)",
    )
    own_valid_hours: Optional[int] = Field(
        default=None,
        description="Number of valid hourly buckets collected from this device so far",
    )
    horizons: List[HorizonForecast]


class AlertEvent(BaseModel):
    """Alert payload logged to SQLite and published to iaq_rido/{device_id}/alert."""

    hdr: Optional[PacketHeader] = None
    device_id: str
    ts: int
    category: Literal["Baik", "Sedang", "Buruk"]
    prev_category: Literal["Baik", "Sedang", "Buruk"]
    triggers: List[str]
    values: Dict[str, float]
    message: str


class ThresholdParamUpdate(BaseModel):
    good_max: float
    moderate_max: float


class ThresholdUpdateRequest(BaseModel):
    """Request body for PUT /thresholds from the Flutter settings screen."""

    parameters: Dict[str, ThresholdParamUpdate]
    hysteresis: Optional[Dict[str, float]] = None
    device_id: Optional[str] = Field(
        default=None,
        description="Optional target device_id to broadcast iaq_rido/{device_id}/cmd over MQTT",
    )


class HealthResponse(BaseModel):
    status: str
    timestamp: int
    mqtt_connected: bool
    mqtt_enabled: bool
    db_path: str
    active_model: Optional[str]
    devices_tracked: int
    hourly_hours_available: Dict[str, int]
