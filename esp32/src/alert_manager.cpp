#include "alert_manager.h"
#include <Preferences.h>
#include "config.h"

static const char* NVS_TH_NAMESPACE = "iaq_thresh";

AlertManager::AlertManager()
    : _mutex(xSemaphoreCreateMutex()),
      _thresholds(),
      _eco2Level(IaqLevel::BAIK),
      _dustLevel(IaqLevel::BAIK),
      _overallLevel(IaqLevel::BAIK),
      _isValidSample(false),
      _warmupBlinkToggleMs(0),
      _warmupBlinkPhase(false) {}

void AlertManager::begin() {
  pinMode(PIN_LED_GREEN, OUTPUT);
  pinMode(PIN_LED_YELLOW, OUTPUT);
  pinMode(PIN_LED_RED, OUTPUT);

  digitalWrite(PIN_LED_GREEN, HIGH);
  digitalWrite(PIN_LED_YELLOW, LOW);
  digitalWrite(PIN_LED_RED, LOW);

  Preferences prefs;
  if (prefs.begin(NVS_TH_NAMESPACE, true)) {
    _thresholds.eco2GoodMax = prefs.getFloat("eco2_g", DEFAULT_ECO2_GOOD_MAX);
    _thresholds.eco2ModMax  = prefs.getFloat("eco2_m", DEFAULT_ECO2_MOD_MAX);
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
  bool mhzReadyAndWarm = sample.mhzOk && (sample.warmupRemainingSec == 0);
  bool anyPollutantSensorValid = mhzReadyAndWarm || sample.dustOk;

  _isValidSample = anyPollutantSensorValid;
  if (!anyPollutantSensorValid) {
    return false;
  }

  ThresholdSettings th = getThresholds();

  if (mhzReadyAndWarm) {
    _eco2Level = _evalWithHysteresis(
        _eco2Level, sample.eco2Ppm, th.eco2GoodMax, th.eco2ModMax, th.eco2Hyst, false);
  } else {
    _eco2Level = IaqLevel::BAIK;
  }

  if (sample.dustOk) {
    _dustLevel = _evalWithHysteresis(
        _dustLevel, sample.dustUgm3, th.dustGoodMax, th.dustModMax, th.dustHyst, false);
  } else {
    _dustLevel = IaqLevel::BAIK;
  }

  // Worst-parameter rule across active pollutant sensors (CO2 & Dust)
  uint8_t maxRank = static_cast<uint8_t>(_eco2Level);
  if (static_cast<uint8_t>(_dustLevel) > maxRank) {
    maxRank = static_cast<uint8_t>(_dustLevel);
  }

  IaqLevel nextOverall = static_cast<IaqLevel>(maxRank);
  IaqLevel prevOverall = _overallLevel;
  bool changed = (nextOverall != prevOverall);
  _overallLevel = nextOverall;

  _applyLedState(true, _overallLevel);

  if (changed) {
    outEvent.epochTs   = sample.epochTs;
    outEvent.newLevel  = nextOverall;
    outEvent.prevLevel = prevOverall;
    outEvent.eco2Ppm   = mhzReadyAndWarm ? sample.eco2Ppm : 0.0f;
    outEvent.dustUgm3  = sample.dustOk ? sample.dustUgm3 : 0.0f;
    outEvent.trigEco2  = (_eco2Level == nextOverall && nextOverall != IaqLevel::BAIK);
    outEvent.trigDust  = (_dustLevel == nextOverall && nextOverall != IaqLevel::BAIK);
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

  // Gentle warm-up blink when MH-Z19C is still preheating
  if (!_isValidSample) {
    if (now - _warmupBlinkToggleMs >= 600) {
      _warmupBlinkToggleMs = now;
      _warmupBlinkPhase = !_warmupBlinkPhase;
      digitalWrite(PIN_LED_GREEN,  _warmupBlinkPhase ? HIGH : LOW);
      digitalWrite(PIN_LED_YELLOW, _warmupBlinkPhase ? LOW  : HIGH);
      digitalWrite(PIN_LED_RED,    LOW);
    }
  }
}

void AlertManager::updateThresholds(const ThresholdSettings& next) {
  if (next.eco2GoodMax >= next.eco2ModMax ||
      next.dustGoodMax >= next.dustModMax) {
    return;
  }

  if (xSemaphoreTake(_mutex, pdMS_TO_TICKS(200)) == pdTRUE) {
    _thresholds = next;
    xSemaphoreGive(_mutex);
  }

  Preferences prefs;
  if (prefs.begin(NVS_TH_NAMESPACE, false)) {
    prefs.putFloat("eco2_g", next.eco2GoodMax);
    prefs.putFloat("eco2_m", next.eco2ModMax);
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
