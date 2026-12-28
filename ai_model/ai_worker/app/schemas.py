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
    """Exact telemetry JSON payload sent by ESP32 or device_simulator."""

    hdr: Optional[PacketHeader] = Field(
        default=None,
        description="Signed IAQ-RTOS/1.1 packet header (required on live MQTT ingestion)",
    )
    device_id: str = Field(..., min_length=1, examples=["sim-01"])
    ts: int = Field(..., description="Unix epoch timestamp in seconds")
    fw: str = Field(default="1.0.0", description="Firmware version string")
    valid: bool = Field(
        default=True,
        description="False during ENS160 warm-up or when any physical sensor is disconnected",
    )
    warmup_rem_s: Optional[int] = Field(
        default=None,
        ge=0,
        description="Remaining ENS160 heater warm-up countdown in seconds",
    )
    warmup_total_s: Optional[int] = Field(
        default=None,
        ge=1,
        description="Total ENS160 heater warm-up duration in seconds (default 180)",
    )
    sensor_ok: Optional[Dict[str, bool]] = Field(
        default=None,
        description="Per-sensor hardware connection flags (ens160, aht21, dust)",
    )
    temp_c: Optional[float] = Field(default=None, description="Ambient temperature in Celsius (null if AHT21 disconnected)")
    rh: Optional[float] = Field(default=None, description="Relative humidity in percent (null if AHT21 disconnected)")
    eco2_ppm: Optional[float] = Field(default=None, description="Equivalent CO2 in ppm (null if ENS160 disconnected)")
    tvoc_ppb: Optional[float] = Field(default=None, description="Total VOC in ppb (null if ENS160 disconnected)")
    aqi_uba: Optional[int] = Field(default=None, ge=1, le=5, description="ENS160 AQI-UBA rating 1-5 (null if ENS160 disconnected)")
    dust_ugm3: Optional[float] = Field(
        default=None,
        ge=0.0,
        description="Estimated dust index in ug/m3 (null if Sharp GP2Y1010AU0F disconnected)",
    )
    wifi_rssi: int = Field(default=-60, description="Wi-Fi signal strength in dBm")

    @model_validator(mode="after")
    def enforce_invalid_when_sensor_missing(self) -> "TelemetryPayload":
        missing_any = any(
            v is None
            for v in (
                self.temp_c,
                self.rh,
                self.eco2_ppm,
                self.tvoc_ppb,
                self.aqi_uba,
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
    """Single-step ahead forecast (h_hours = 1..6)."""

    h_hours: int = Field(..., ge=1, le=6)
    eco2: QuantilePrediction
    tvoc: QuantilePrediction
    dust: QuantilePrediction
    category: Literal["Baik", "Sedang", "Buruk"]


class ForecastPayload(BaseModel):
    """Exact forecast JSON published to iaq_rido/{device_id}/ai/forecast."""

    device_id: str
    generated_at: int
    model: str
    # ok         -> LightGBM trained on this device's own data (>= 7 days)
    # pretrained -> LightGBM trained on synthetic data, fed with this device's real data
    # learning   -> cold-start baseline (Persistence / Seasonal Naive)
    # no_data    -> rejected (no valid sensor data)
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
