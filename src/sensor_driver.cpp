#include "sensor_driver.h"
#include <Preferences.h>
#include "config.h"

static const char* NVS_CAL_NAMESPACE = "iaq_cal";
static const char* NVS_KEY_VOC_CLEAN = "voc_clean";
static constexpr uint8_t AHT21_I2C_ADDR = 0x38;

// Sharp GP2Y1010AU0F physical presence bounds (Volts at Pin 5 Vo ahead of 2x10k divider):
// With R2=10k to GND installed, an unplugged sensor drops cleanly to 0 mV (Vo = 0.00 V).
// Real connected Sharp units output >= 0.025 V (>= 12 mV at GPIO 4).
static constexpr float DUST_MIN_CONNECTED_VO   = 0.025f;
static constexpr float DUST_MAX_CONNECTED_VO   = 3.95f;
static constexpr uint8_t DUST_DISCONNECT_DEBOUNCE_SAMPLES = 3;  // Require 3s continuous 0V before "Check Sensor"
static constexpr float DUST_CLEAN_DEADBAND_UGM3 = 1.5f;         // Suppress +-10mV ADC clean-air noise floor

SensorDriver::SensorDriver(SemaphoreHandle_t i2cMutex)
    : _i2cMutex(i2cMutex),
      _ensPrimary(&Wire, ENS160_I2C_ADDR_PRIMARY),
      _ensFallback(&Wire, ENS160_I2C_ADDR_FALLBACK),
      _ensActive(&_ensPrimary),
      _ensActiveAddr(ENS160_I2C_ADDR_PRIMARY),
      _ahtReady(false),
      _ensReady(false),
      _hasSavedBaseline(false),
      _dustFilterPrimed(false),
      _dustFailStreak(DUST_DISCONNECT_DEBOUNCE_SAMPLES),
      _ensOnlineSinceMs(0),
      _lastReinitAttemptMs(0),
      _lastDustAdcMv(0),
      _smoothedDustVo(0.0f),
      _lastTempC(25.0f),
      _lastRh(55.0f),
      _vocCleanV(DUST_DEFAULT_VOC_CLEAN_V) {}

bool SensorDriver::_pingI2cAddressLocked(uint8_t addr) {
  Wire.beginTransmission(addr);
  return (Wire.endTransmission() == 0);
}

void SensorDriver::begin() {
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

  if (xSemaphoreTake(_i2cMutex, pdMS_TO_TICKS(500)) == pdTRUE) {
    Wire.setPins(PIN_I2C_SDA, PIN_I2C_SCL);
    Wire.begin(PIN_I2C_SDA, PIN_I2C_SCL, 100000);
    _tryInitI2cSensorsLocked();
    xSemaphoreGive(_i2cMutex);
  }

  Serial.printf(
      "[Sensor] Init check | AHT21=%s | ENS160=%s (Warmup=%us) | Dust ADC=GPIO%d LED=GPIO%d Vo_clean=%.3fV\n",
      _ahtReady ? "CONNECTED" : "NO DATA (check wiring)",
      _ensReady ? "CONNECTED" : "NO DATA (check wiring)",
      static_cast<unsigned>(ENS160_WARMUP_SEC),
      PIN_DUST_ADC,
      PIN_DUST_LED,
      _vocCleanV);
}

bool SensorDriver::_tryInitI2cSensorsLocked() {
  if (!_ahtReady && _pingI2cAddressLocked(AHT21_I2C_ADDR)) {
    _ahtReady = _aht.begin(&Wire);
  }

  if (!_ensReady) {
    if (_pingI2cAddressLocked(ENS160_I2C_ADDR_PRIMARY)) {
      if (_ensPrimary.begin() == NO_ERR) {
        _ensActive = &_ensPrimary;
        _ensActiveAddr = ENS160_I2C_ADDR_PRIMARY;
        _ensReady = true;
      }
    } else if (_pingI2cAddressLocked(ENS160_I2C_ADDR_FALLBACK)) {
      if (_ensFallback.begin() == NO_ERR) {
        _ensActive = &_ensFallback;
        _ensActiveAddr = ENS160_I2C_ADDR_FALLBACK;
        _ensReady = true;
      }
    }

    if (_ensReady) {
      _ensOnlineSinceMs = millis();
      _ensActive->setPWRMode(ENS160_STANDARD_MODE);
      _ensActive->setTempAndHum(_lastTempC, _lastRh);
    }
  }

  return _ahtReady && _ensReady;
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
  out.ahtOk              = false;
  out.ensOk              = false;
  out.dustOk             = false;
  out.ensStatus          = 3;
  out.warmupRemainingSec = 0;
  out.tempC              = NAN;
  out.rh                 = NAN;
  out.eco2Ppm            = NAN;
  out.tvocPpb            = NAN;
  out.aqiUba             = 0;
  out.dustRawVo          = 0.0f;
  out.dustUgm3           = NAN;

  if (xSemaphoreTake(_i2cMutex, pdMS_TO_TICKS(250)) == pdTRUE) {
    if ((!_ahtReady || !_ensReady) &&
        (millis() - _lastReinitAttemptMs >= 5000)) {
      _lastReinitAttemptMs = millis();
      _tryInitI2cSensorsLocked();
    }

    // 1. Check & read AHT21
    if (_ahtReady) {
      if (!_pingI2cAddressLocked(AHT21_I2C_ADDR)) {
        _ahtReady = false;
      } else {
        sensors_event_t humEvent, tempEvent;
        if (_aht.getEvent(&humEvent, &tempEvent) &&
            !isnan(tempEvent.temperature) &&
            !isnan(humEvent.relative_humidity) &&
            tempEvent.temperature > -20.0f &&
            tempEvent.temperature < 85.0f) {
          _lastTempC = tempEvent.temperature;
          _lastRh    = constrain(humEvent.relative_humidity, 0.0f, 100.0f);
          out.tempC  = _lastTempC;
          out.rh     = _lastRh;
          out.ahtOk  = true;
        } else {
          _ahtReady = false;
        }
      }
    }

    // 2. Check & read ENS160 + compute live 3-minute (180s) warm-up countdown
    if (_ensReady) {
      if (!_pingI2cAddressLocked(_ensActiveAddr)) {
        _ensReady = false;
        _ensOnlineSinceMs = 0;
      } else {
        if (out.ahtOk) {
          _ensActive->setTempAndHum(_lastTempC, _lastRh);
        }
        uint8_t  status = _ensActive->getENS160Status();
        uint16_t eco2   = _ensActive->getECO2();
        uint16_t tvoc   = _ensActive->getTVOC();
        uint8_t  aqi    = _ensActive->getAQI();

        out.ensStatus = status;
        if (status <= 2 && eco2 != 0 && eco2 != 0xFFFF) {
          out.ensOk   = true;
          out.eco2Ppm = static_cast<float>(eco2);
          out.tvocPpb = static_cast<float>(tvoc);
          out.aqiUba  = constrain(aqi, static_cast<uint8_t>(1), static_cast<uint8_t>(5));

          uint32_t elapsedSec = (millis() - _ensOnlineSinceMs) / 1000;
          if (status == 0) {
            // Chip explicitly reports Normal Operation -> warm-up complete
            out.warmupRemainingSec = 0;
          } else if (elapsedSec < ENS160_WARMUP_SEC) {
            // Count down smoothly from 180s (3 minutes) to 0s
            out.warmupRemainingSec = static_cast<uint16_t>(ENS160_WARMUP_SEC - elapsedSec);
          } else if (status == 1 && elapsedSec < (ENS160_WARMUP_SEC + 25)) {
            // Hold brief 2s tail if chip heater status=1 needs a few extra seconds past 180s
            out.warmupRemainingSec = 2;
          } else {
            // 3-minute MOX heater stabilization complete (including status=2 initial burn-in)
            out.warmupRemainingSec = 0;
          }
        } else if (status == 3 || eco2 == 0 || eco2 == 0xFFFF) {
          _ensReady = false;
          _ensOnlineSinceMs = 0;
        }
      }
    }

    xSemaphoreGive(_i2cMutex);
  }

  // 3. Check & read Sharp GP2Y1010AU0F with 3s disconnect debounce & adaptive EMA filter
  SharpDustMeasurement dust = _sampleSharpDust(DUST_MULTI_SAMPLES);
  if (dust.rawConnected) {
    _dustFailStreak = 0;
    if (!_dustFilterPrimed) {
      _smoothedDustVo = dust.avgVoOn;
      _dustFilterPrimed = true;
    } else {
      // Fast response on real dust/smoke surge (>0.08V jump), smooth EMA on steady clean-air noise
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
      // Hold previous valid smoothed reading across momentary 1-2s breadboard wire vibration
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

  // Training & forecast validity requires all sensors connected AND warm-up countdown finished
  out.valid = out.ahtOk && out.ensOk && out.dustOk && (out.warmupRemainingSec == 0);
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
