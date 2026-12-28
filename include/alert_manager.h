#pragma once

#include <Arduino.h>
#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>
#include "iaq_types.h"

/// Evaluates IAQ thresholds with anti-chatter hysteresis and drives local LEDs & Buzzer
/// completely independent of Wi-Fi / MQTT availability.
class AlertManager {
public:
  AlertManager();

  /// Initialize GPIO pins for Buzzer & LEDs and load saved thresholds from NVS flash.
  void begin();

  /// Evaluate a new 1-second sensor sample. Returns true and populates `outEvent`
  /// whenever the overall IAQ category transitions to a new level.
  bool evaluateSample(const SensorSample& sample, AlertEventMsg& outEvent);

  /// Non-blocking 50ms actuator tick for buzzer patterns and warm-up LED blink.
  void tickActuators();

  /// Update thresholds dynamically (e.g. from MQTT `/cmd`) and persist to NVS flash.
  void updateThresholds(const ThresholdSettings& next);

  ThresholdSettings getThresholds() const;
  IaqLevel getCurrentLevel() const { return _overallLevel; }

private:
  static IaqLevel _evalWithHysteresis(
      IaqLevel prev,
      float val,
      float goodMax,
      float modMax,
      float hyst,
      bool isDiscrete);

  void _applyLedState(bool sampleValid, IaqLevel level);

  mutable SemaphoreHandle_t _mutex;
  ThresholdSettings         _thresholds;

  IaqLevel _eco2Level;
  IaqLevel _tvocLevel;
  IaqLevel _dustLevel;
  IaqLevel _aqiLevel;
  IaqLevel _overallLevel;

  bool     _isValidSample;
  uint32_t _warmupBlinkToggleMs;
  bool     _warmupBlinkPhase;

  // Non-blocking buzzer pattern state
  uint8_t  _chirpsRemaining;
  bool     _buzzerActive;
  uint32_t _lastBuzzerEdgeMs;
  uint32_t _lastBurukCycleMs;
};
