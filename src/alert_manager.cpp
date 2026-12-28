#include "alert_manager.h"
#include <Preferences.h>
#include "config.h"

static const char* NVS_TH_NAMESPACE = "iaq_thresh";

AlertManager::AlertManager()
    : _mutex(xSemaphoreCreateMutex()),
      _thresholds(),
      _eco2Level(IaqLevel::BAIK),
      _tvocLevel(IaqLevel::BAIK),
      _dustLevel(IaqLevel::BAIK),
      _aqiLevel(IaqLevel::BAIK),
      _overallLevel(IaqLevel::BAIK),
      _isValidSample(false),
      _warmupBlinkToggleMs(0),
      _warmupBlinkPhase(false),
      _chirpsRemaining(0),
      _buzzerActive(false),
      _lastBuzzerEdgeMs(0),
      _lastBurukCycleMs(0) {}

void AlertManager::begin() {
  pinMode(PIN_BUZZER, OUTPUT);
  pinMode(PIN_LED_GREEN, OUTPUT);
  pinMode(PIN_LED_YELLOW, OUTPUT);
  pinMode(PIN_LED_RED, OUTPUT);

  digitalWrite(PIN_BUZZER, LOW);
  digitalWrite(PIN_LED_GREEN, HIGH);
  digitalWrite(PIN_LED_YELLOW, LOW);
  digitalWrite(PIN_LED_RED, LOW);

  Preferences prefs;
  if (prefs.begin(NVS_TH_NAMESPACE, true)) {
    _thresholds.eco2GoodMax = prefs.getFloat("eco2_g", DEFAULT_ECO2_GOOD_MAX);
    _thresholds.eco2ModMax  = prefs.getFloat("eco2_m", DEFAULT_ECO2_MOD_MAX);
    _thresholds.tvocGoodMax = prefs.getFloat("tvoc_g", DEFAULT_TVOC_GOOD_MAX);
    _thresholds.tvocModMax  = prefs.getFloat("tvoc_m", DEFAULT_TVOC_MOD_MAX);
    _thresholds.dustGoodMax = prefs.getFloat("dust_g", DEFAULT_DUST_GOOD_MAX);
    _thresholds.dustModMax  = prefs.getFloat("dust_m", DEFAULT_DUST_MOD_MAX);
    prefs.end();
  }
}

IaqLevel AlertManager::_evalWithHysteresis(
    IaqLevel prev,
    float val,
    float goodMax,
    float modMax,
    float hyst,
    bool isDiscrete) {
  if (prev == IaqLevel::BAIK) {
    if (val > modMax) return IaqLevel::BURUK;
    if (isDiscrete ? (val > goodMax) : (val >= goodMax)) return IaqLevel::SEDANG;
    return IaqLevel::BAIK;
  }

  if (prev == IaqLevel::SEDANG) {
    if (val > modMax) return IaqLevel::BURUK;
    float lowerExit = goodMax - hyst;
    if (isDiscrete ? (val <= lowerExit) : (val < lowerExit)) return IaqLevel::BAIK;
    return IaqLevel::SEDANG;
  }

  // Currently BURUK: only step down once value falls below (modMax - hyst)
  float upperExit = modMax - hyst;
  if (val <= upperExit) {
    float lowerExit = goodMax - hyst;
    if (isDiscrete ? (val <= lowerExit) : (val < lowerExit)) return IaqLevel::BAIK;
    return IaqLevel::SEDANG;
  }
  return IaqLevel::BURUK;
}

bool AlertManager::evaluateSample(
    const SensorSample& sample,
    AlertEventMsg& outEvent) {
  bool ensReadyAndNormal = sample.ensOk && (sample.ensStatus == 0);
  bool anyPollutantSensorValid = ensReadyAndNormal || sample.dustOk;

  _isValidSample = anyPollutantSensorValid;
  if (!anyPollutantSensorValid) {
    // No valid pollutant reading yet (all sensors unplugged or ENS160 warming up)
    return false;
  }

  ThresholdSettings th = getThresholds();

  if (ensReadyAndNormal) {
    _eco2Level = _evalWithHysteresis(
        _eco2Level, sample.eco2Ppm, th.eco2GoodMax, th.eco2ModMax, th.eco2Hyst, false);
    _tvocLevel = _evalWithHysteresis(
        _tvocLevel, sample.tvocPpb, th.tvocGoodMax, th.tvocModMax, th.tvocHyst, false);
    _aqiLevel = _evalWithHysteresis(
        _aqiLevel,
        static_cast<float>(sample.aqiUba),
        static_cast<float>(th.aqiGoodMax),
        static_cast<float>(th.aqiModMax),
        0.0f,
        true);
  } else {
    _eco2Level = IaqLevel::BAIK;
    _tvocLevel = IaqLevel::BAIK;
    _aqiLevel  = IaqLevel::BAIK;
  }

  if (sample.dustOk) {
    _dustLevel = _evalWithHysteresis(
        _dustLevel, sample.dustUgm3, th.dustGoodMax, th.dustModMax, th.dustHyst, false);
  } else {
    _dustLevel = IaqLevel::BAIK;
  }

  // Worst-parameter rule
  uint8_t maxRank = static_cast<uint8_t>(_eco2Level);
  if (static_cast<uint8_t>(_tvocLevel) > maxRank) maxRank = static_cast<uint8_t>(_tvocLevel);
  if (static_cast<uint8_t>(_dustLevel) > maxRank) maxRank = static_cast<uint8_t>(_dustLevel);
  if (static_cast<uint8_t>(_aqiLevel) > maxRank)  maxRank = static_cast<uint8_t>(_aqiLevel);

  IaqLevel nextOverall = static_cast<IaqLevel>(maxRank);
  IaqLevel prevOverall = _overallLevel;
  bool changed = (nextOverall != prevOverall);
  _overallLevel = nextOverall;

  _applyLedState(true, _overallLevel);

  if (changed) {
    if (nextOverall == IaqLevel::SEDANG && prevOverall == IaqLevel::BAIK) {
      // Emit 2 short notification chirps on transition into Sedang
      _chirpsRemaining = 2;
    } else if (nextOverall == IaqLevel::BURUK) {
      // Trigger immediate urgent double-beep cycle
      _chirpsRemaining = 4;
      _lastBurukCycleMs = millis();
    } else if (nextOverall == IaqLevel::BAIK) {
      _chirpsRemaining = 0;
      _buzzerActive = false;
      digitalWrite(PIN_BUZZER, LOW);
    }

    outEvent.epochTs   = sample.epochTs;
    outEvent.newLevel  = nextOverall;
    outEvent.prevLevel = prevOverall;
    outEvent.eco2Ppm   = ensReadyAndNormal ? sample.eco2Ppm : 0.0f;
    outEvent.tvocPpb   = ensReadyAndNormal ? sample.tvocPpb : 0.0f;
    outEvent.dustUgm3  = sample.dustOk ? sample.dustUgm3 : 0.0f;
    outEvent.aqiUba    = ensReadyAndNormal ? sample.aqiUba : 1;
    outEvent.trigEco2  = (_eco2Level == nextOverall && nextOverall != IaqLevel::BAIK);
    outEvent.trigTvoc  = (_tvocLevel == nextOverall && nextOverall != IaqLevel::BAIK);
    outEvent.trigDust  = (_dustLevel == nextOverall && nextOverall != IaqLevel::BAIK);
    outEvent.trigAqi   = (_aqiLevel  == nextOverall && nextOverall != IaqLevel::BAIK);
    return true;
  }

  return false;
}

void AlertManager::_applyLedState(bool sampleValid, IaqLevel level) {
  if (!sampleValid) return;
  digitalWrite(PIN_LED_GREEN,  level == IaqLevel::BAIK   ? HIGH : LOW);
  digitalWrite(PIN_LED_YELLOW, level == IaqLevel::SEDANG ? HIGH : LOW);
  digitalWrite(PIN_LED_RED,    level == IaqLevel::BURUK  ? HIGH : LOW);
}

void AlertManager::tickActuators() {
  uint32_t now = millis();

  // 1. Gentle warm-up blink when ENS160 is not yet valid
  if (!_isValidSample) {
    if (now - _warmupBlinkToggleMs >= 600) {
      _warmupBlinkToggleMs = now;
      _warmupBlinkPhase = !_warmupBlinkPhase;
      digitalWrite(PIN_LED_GREEN,  _warmupBlinkPhase ? HIGH : LOW);
      digitalWrite(PIN_LED_YELLOW, _warmupBlinkPhase ? LOW  : HIGH);
      digitalWrite(PIN_LED_RED,    LOW);
    }
    if (_buzzerActive) {
      _buzzerActive = false;
      digitalWrite(PIN_BUZZER, LOW);
    }
    return;
  }

  // 2. Periodic repeat alarm every 4 seconds while air remains in BURUK state
  if (_overallLevel == IaqLevel::BURUK && _chirpsRemaining == 0) {
    if (now - _lastBurukCycleMs >= 4000) {
      _lastBurukCycleMs = now;
      _chirpsRemaining = 4; // 2 pulses (ON-OFF-ON-OFF)
    }
  }

  // 3. Non-blocking chirp state machine (120 ms per edge)
  if (_chirpsRemaining > 0 && (now - _lastBuzzerEdgeMs >= 130)) {
    _lastBuzzerEdgeMs = now;
    _buzzerActive = !_buzzerActive;
    digitalWrite(PIN_BUZZER, _buzzerActive ? HIGH : LOW);
    if (!_buzzerActive) {
      _chirpsRemaining--;
    }
  } else if (_chirpsRemaining == 0 && _buzzerActive) {
    _buzzerActive = false;
    digitalWrite(PIN_BUZZER, LOW);
  }
}

void AlertManager::updateThresholds(const ThresholdSettings& next) {
  if (next.eco2GoodMax >= next.eco2ModMax ||
      next.tvocGoodMax >= next.tvocModMax ||
      next.dustGoodMax >= next.dustModMax) {
    return; // Reject invalid thresholds
  }

  if (xSemaphoreTake(_mutex, pdMS_TO_TICKS(200)) == pdTRUE) {
    _thresholds = next;
    xSemaphoreGive(_mutex);
  }

  Preferences prefs;
  if (prefs.begin(NVS_TH_NAMESPACE, false)) {
    prefs.putFloat("eco2_g", next.eco2GoodMax);
    prefs.putFloat("eco2_m", next.eco2ModMax);
    prefs.putFloat("tvoc_g", next.tvocGoodMax);
    prefs.putFloat("tvoc_m", next.tvocModMax);
    prefs.putFloat("dust_g", next.dustGoodMax);
    prefs.putFloat("dust_m", next.dustModMax);
    prefs.end();
  }
}

ThresholdSettings AlertManager::getThresholds() const {
  ThresholdSettings copy;
  if (xSemaphoreTake(_mutex, pdMS_TO_TICKS(100)) == pdTRUE) {
    copy = _thresholds;
    xSemaphoreGive(_mutex);
  }
  return copy;
}
