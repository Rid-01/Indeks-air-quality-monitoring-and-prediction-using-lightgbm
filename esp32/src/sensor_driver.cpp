#include "sensor_driver.h"
#include <Preferences.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include "config.h"

static const char* NVS_CAL_NAMESPACE = "iaq_cal";
static const char* NVS_KEY_VOC_CLEAN = "voc_clean";

// Sharp GP2Y1010AU0F physical presence bounds (Volts at Pin 5 Vo ahead of 2x10k divider):
// With R2=10k to GND installed, an unplugged sensor drops cleanly to 0 mV (Vo = 0.00 V).
static constexpr float   DUST_MIN_CONNECTED_VO            = 0.025f;
static constexpr float   DUST_MAX_CONNECTED_VO            = 3.95f;
static constexpr uint8_t DUST_DISCONNECT_DEBOUNCE_SAMPLES = 3;
static constexpr float   DUST_CLEAN_DEADBAND_UGM3         = 1.5f;

// Debounce counts for UART MH-Z19C and single-wire DHT11 before declaring sensor disconnected
static constexpr uint8_t MHZ_DISCONNECT_DEBOUNCE_SAMPLES  = 3;
static constexpr uint8_t DHT_DISCONNECT_DEBOUNCE_READS    = 3;

SensorDriver::SensorDriver()
    : _dht(PIN_DHT11, DHT11),
      _dhtReady(false),
      _mhzReady(false),
      _hasSavedBaseline(false),
      _dustFilterPrimed(false),
      _dhtFailStreak(DHT_DISCONNECT_DEBOUNCE_READS),
      _mhzFailStreak(MHZ_DISCONNECT_DEBOUNCE_SAMPLES),
      _dustFailStreak(DUST_DISCONNECT_DEBOUNCE_SAMPLES),
      _mhzOnlineSinceMs(0),
      _lastDhtReadMs(0),
      _lastDustAdcMv(0),
      _smoothedDustVo(0.0f),
      _lastTempC(NAN),
      _lastRh(NAN),
      _lastCo2Ppm(NAN),
      _vocCleanV(DUST_DEFAULT_VOC_CLEAN_V) {}

void SensorDriver::begin() {
  // 1. Sharp GP2Y1010AU0F GPIO & ADC1 setup
  pinMode(PIN_DUST_LED, OUTPUT);
  digitalWrite(PIN_DUST_LED, HIGH);  // Sharp IRED is active-LOW; keep OFF when idle

  analogReadResolution(12);
  analogSetPinAttenuation(PIN_DUST_ADC, ADC_11db);
  (void)analogReadMilliVolts(PIN_DUST_ADC);

  Preferences prefs;
  if (prefs.begin(NVS_CAL_NAMESPACE, true)) {
    if (prefs.isKey(NVS_KEY_VOC_CLEAN)) {
      _vocCleanV = prefs.getFloat(NVS_KEY_VOC_CLEAN, DUST_DEFAULT_VOC_CLEAN_V);
      _hasSavedBaseline = true;
    }
    prefs.end();
  }
  if (_vocCleanV < DUST_MIN_CONNECTED_VO || _vocCleanV > 2.50f) {
    _vocCleanV = DUST_DEFAULT_VOC_CLEAN_V;
    _hasSavedBaseline = false;
  }

  // 2. Winsen MH-Z19C UART1 initialization (RX=GPIO8, TX=GPIO9, 9600 8N1, no external library)
  Serial1.begin(MHZ19_BAUDRATE, SERIAL_8N1, PIN_MHZ19_RX, PIN_MHZ19_TX);
  Serial1.setTimeout(MHZ19_TIMEOUT_MS);
  while (Serial1.available() > 0) {
    (void)Serial1.read();
  }

  uint16_t initCo2 = 0;
  if (_queryMhz19cPpm(initCo2)) {
    _mhzReady = true;
    _mhzFailStreak = 0;
    _mhzOnlineSinceMs = millis();
    _lastCo2Ppm = static_cast<float>(initCo2);
  }

  // 3. DHT11 initialization on GPIO 15
  _dht.begin();

  Serial.printf(
      "[Sensor] Init check | MH-Z19C(UART1 RX=%d/TX=%d)=%s (Warmup=%us) | DHT11=GPIO%d | Dust ADC=GPIO%d LED=GPIO%d Vo_clean=%.3fV\n",
      PIN_MHZ19_RX,
      PIN_MHZ19_TX,
      _mhzReady ? "CONNECTED" : "WAITING RESPONSE",
      static_cast<unsigned>(MHZ19C_WARMUP_SEC),
      PIN_DHT11,
      PIN_DUST_ADC,
      PIN_DUST_LED,
      _vocCleanV);
}

bool SensorDriver::_queryMhz19cPpm(uint16_t& outCo2Ppm) {
  // Drain any stale unread bytes before issuing a fresh 9-byte request
  while (Serial1.available() > 0) {
    (void)Serial1.read();
  }

  // Raw 9-byte Winsen MH-Z19C Read CO2 Concentration command (0xFF 0x01 0x86 ... 0x79)
  static const uint8_t kReadCmd[9] = {
      0xFF, 0x01, 0x86, 0x00, 0x00, 0x00, 0x00, 0x00, 0x79
  };
  if (Serial1.write(kReadCmd, sizeof(kReadCmd)) != sizeof(kReadCmd)) {
    return false;
  }
  Serial1.flush();

  // Wait for 9-byte response frame starting with 0xFF 0x86 within MHZ19_TIMEOUT_MS
  uint8_t resp[9] = {0};
  uint32_t tStart = millis();
  bool gotStart = false;

  while ((millis() - tStart) < MHZ19_TIMEOUT_MS) {
    if (Serial1.available() > 0) {
      int b = Serial1.read();
      if (b == 0xFF) {
        resp[0] = 0xFF;
        gotStart = true;
        break;
      }
    } else {
      vTaskDelay(pdMS_TO_TICKS(4));
    }
  }

  if (!gotStart) {
    return false;
  }

  size_t idx = 1;
  while (idx < 9 && (millis() - tStart) < MHZ19_TIMEOUT_MS) {
    if (Serial1.available() > 0) {
      resp[idx++] = static_cast<uint8_t>(Serial1.read());
    } else {
      vTaskDelay(pdMS_TO_TICKS(2));
    }
  }

  if (idx < 9) {
    return false;
  }

  // Validate response header (0xFF, 0x86) and Winsen 2's-complement checksum
  if (resp[0] != 0xFF || resp[1] != 0x86) {
    return false;
  }

  uint8_t sum = 0;
  for (int i = 1; i < 8; ++i) {
    sum = static_cast<uint8_t>(sum + resp[i]);
  }
  const uint8_t expectedChecksum = static_cast<uint8_t>(0xFFu - sum + 1u);
  if (resp[8] != expectedChecksum) {
    return false;
  }

  const uint16_t ppm =
      (static_cast<uint16_t>(resp[2]) << 8) | static_cast<uint16_t>(resp[3]);
  // Sanity bounds for MH-Z19C NDIR range (valid readings sit within 250..10000 ppm)
  if (ppm < 250 || ppm > 10000) {
    return false;
  }

  outCo2Ppm = ppm;
  return true;
}

void SensorDriver::_pollDht11IfDue() {
  const uint32_t now = millis();
  // Enforce >= 2000 ms minimum interval between DHT11 hardware reads
  if (_lastDhtReadMs != 0 && (now - _lastDhtReadMs) < DHT11_MIN_INTERVAL_MS) {
    return;
  }
  _lastDhtReadMs = now;

  const float t = _dht.readTemperature();
  const float h = _dht.readHumidity();

  if (!isnan(t) && !isnan(h) &&
      t >= -10.0f && t <= 70.0f &&
      h >= 1.0f && h <= 100.0f) {
    _lastTempC = t;
    _lastRh = constrain(h, 1.0f, 100.0f);
    _dhtReady = true;
    _dhtFailStreak = 0;
  } else {
    if (_dhtFailStreak < DHT_DISCONNECT_DEBOUNCE_READS) {
      _dhtFailStreak++;
    }
    if (_dhtFailStreak >= DHT_DISCONNECT_DEBOUNCE_READS) {
      _dhtReady = false;
      _lastTempC = NAN;
      _lastRh = NAN;
    }
  }
}

SharpDustMeasurement SensorDriver::_sampleSharpDust(int samples) {
  if (samples < 1) samples = 1;

  float accVoOn  = 0.0f;
  float accVoOff = 0.0f;
  uint32_t accMv = 0;

  for (int i = 0; i < samples; ++i) {
    uint32_t mvOff = analogReadMilliVolts(PIN_DUST_ADC);

    // Sharp GP2Y1010AU0F datasheet 320 us LED pulse, sampling ADC at 280 us
    digitalWrite(PIN_DUST_LED, LOW);
    delayMicroseconds(DUST_SAMPLE_DELAY_US);
    uint32_t mvOn = analogReadMilliVolts(PIN_DUST_ADC);
    delayMicroseconds(DUST_PULSE_HOLD_US);
    digitalWrite(PIN_DUST_LED, HIGH);

    accVoOff += (static_cast<float>(mvOff) / 1000.0f) * DUST_DIVIDER_RATIO;
    accVoOn  += (static_cast<float>(mvOn)  / 1000.0f) * DUST_DIVIDER_RATIO;
    accMv    += mvOn;

    if (i + 1 < samples) {
      vTaskDelay(pdMS_TO_TICKS(DUST_CYCLE_PERIOD_MS));
    }
  }

  SharpDustMeasurement m{};
  m.avgVoOn  = accVoOn  / static_cast<float>(samples);
  m.avgVoOff = accVoOff / static_cast<float>(samples);
  m.avgAdcMv = accMv    / static_cast<uint32_t>(samples);

  float opticalDelta = m.avgVoOn - m.avgVoOff;
  m.rawConnected =
      (m.avgVoOn >= DUST_MIN_CONNECTED_VO && m.avgVoOn <= DUST_MAX_CONNECTED_VO) ||
      (opticalDelta >= 0.015f && m.avgVoOn <= DUST_MAX_CONNECTED_VO);

  _lastDustAdcMv = m.avgAdcMv;
  return m;
}

SensorSample SensorDriver::readSample(uint32_t currentEpochTs) {
  SensorSample out{};
  out.uptimeMs           = millis();
  out.epochTs            = currentEpochTs;
  out.valid              = false;
  out.dhtOk              = false;
  out.mhzOk              = false;
  out.dustOk             = false;
  out.warmupRemainingSec = 0;
  out.tempC              = NAN;
  out.rh                 = NAN;
  out.eco2Ppm            = NAN;
  out.dustRawVo          = 0.0f;
  out.dustUgm3           = NAN;

  // 1. Read DHT11 (polled at most once every 2000 ms, never emits NaN)
  _pollDht11IfDue();
  if (_dhtReady && !isnan(_lastTempC) && !isnan(_lastRh)) {
    out.dhtOk = true;
    out.tempC = _lastTempC;
    out.rh    = _lastRh;
  }

  // 2. Read Winsen MH-Z19C via raw 9-byte UART1 frame + compute 180s preheat countdown
  uint16_t rawCo2 = 0;
  if (_queryMhz19cPpm(rawCo2)) {
    if (!_mhzReady || _mhzOnlineSinceMs == 0) {
      _mhzOnlineSinceMs = millis();
    }
    _mhzReady = true;
    _mhzFailStreak = 0;
    _lastCo2Ppm = static_cast<float>(rawCo2);
  } else {
    if (_mhzFailStreak < MHZ_DISCONNECT_DEBOUNCE_SAMPLES) {
      _mhzFailStreak++;
    }
    if (_mhzFailStreak >= MHZ_DISCONNECT_DEBOUNCE_SAMPLES) {
      _mhzReady = false;
      _mhzOnlineSinceMs = 0;
      _lastCo2Ppm = NAN;
    }
  }

  if (_mhzReady && !isnan(_lastCo2Ppm)) {
    out.mhzOk   = true;
    out.eco2Ppm = _lastCo2Ppm;
    const uint32_t elapsedSec = (millis() - _mhzOnlineSinceMs) / 1000;
    if (elapsedSec < MHZ19C_WARMUP_SEC) {
      out.warmupRemainingSec = static_cast<uint16_t>(MHZ19C_WARMUP_SEC - elapsedSec);
    } else {
      out.warmupRemainingSec = 0;
    }
  }

  // 3. Read Sharp GP2Y1010AU0F with 3s disconnect debounce & adaptive EMA filter
  SharpDustMeasurement dust = _sampleSharpDust(DUST_MULTI_SAMPLES);
  if (dust.rawConnected) {
    _dustFailStreak = 0;
    if (!_dustFilterPrimed) {
      _smoothedDustVo = dust.avgVoOn;
      _dustFilterPrimed = true;
    } else {
      float alpha = (fabsf(dust.avgVoOn - _smoothedDustVo) > 0.08f) ? 0.72f : 0.30f;
      _smoothedDustVo = (1.0f - alpha) * _smoothedDustVo + alpha * dust.avgVoOn;
    }

    if (!_hasSavedBaseline && _smoothedDustVo < _vocCleanV && _smoothedDustVo >= DUST_MIN_CONNECTED_VO) {
      _vocCleanV = 0.90f * _vocCleanV + 0.10f * _smoothedDustVo;
    }

    out.dustOk    = true;
    out.dustRawVo = _smoothedDustVo;
    float dustEst = (_smoothedDustVo - _vocCleanV) * DUST_SENSITIVITY_UGM3_V;
    out.dustUgm3  = (dustEst < DUST_CLEAN_DEADBAND_UGM3) ? 0.0f : dustEst;
  } else {
    if (_dustFailStreak < DUST_DISCONNECT_DEBOUNCE_SAMPLES) {
      _dustFailStreak++;
    }
    if (_dustFilterPrimed && _dustFailStreak < DUST_DISCONNECT_DEBOUNCE_SAMPLES) {
      out.dustOk    = true;
      out.dustRawVo = _smoothedDustVo;
      float dustEst = (_smoothedDustVo - _vocCleanV) * DUST_SENSITIVITY_UGM3_V;
      out.dustUgm3  = (dustEst < DUST_CLEAN_DEADBAND_UGM3) ? 0.0f : dustEst;
    } else {
      _dustFilterPrimed = false;
      out.dustOk        = false;
      out.dustRawVo     = dust.avgVoOn;
      out.dustUgm3      = NAN;
    }
  }

  // Sample is valid for AI training/forecasting only when all 3 sensors are connected & preheat finished
  out.valid = out.dhtOk && out.mhzOk && out.dustOk && (out.warmupRemainingSec == 0);
  return out;
}

float SensorDriver::calibrateCleanAirBaseline(int numSamples) {
  Serial.printf(
      "[Sensor] Starting Sharp GP2Y1010AU0F clean-air baseline calibration (%d samples)...\n",
      numSamples);
  SharpDustMeasurement m = _sampleSharpDust(numSamples);

  if (m.rawConnected && m.avgVoOn <= 1.80f) {
    _smoothedDustVo   = m.avgVoOn;
    _dustFilterPrimed = true;
    setCleanAirBaseline(m.avgVoOn);
    Serial.printf(
        "[Sensor] Calibration saved to NVS! New Vo_clean = %.3f V (ADC=%u mV)\n",
        _vocCleanV,
        static_cast<unsigned>(m.avgAdcMv));
  } else {
    Serial.printf(
        "[Sensor] ERROR: Dust sensor not detected (Vo=%.3f V, ADC=%u mV). Check 5V pin & Sharp Pin 1..6 order!\n",
        m.avgVoOn,
        static_cast<unsigned>(m.avgAdcMv));
  }
  return _vocCleanV;
}

void SensorDriver::setCleanAirBaseline(float voVolts) {
  _vocCleanV = constrain(voVolts, DUST_MIN_CONNECTED_VO, 2.50f);
  _hasSavedBaseline = true;
  Preferences prefs;
  if (prefs.begin(NVS_CAL_NAMESPACE, false)) {
    prefs.putFloat(NVS_KEY_VOC_CLEAN, _vocCleanV);
    prefs.end();
  }
}
