#pragma once

#include <Arduino.h>
#include <Wire.h>
#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>
#include <Adafruit_AHTX0.h>
#include <DFRobot_ENS160.h>
#include "iaq_types.h"

/// Detailed optical & electrical reading from Sharp GP2Y1010AU0F.
struct SharpDustMeasurement {
  float avgVoOn;          // Reconstructed sensor Pin 5 Vo (Volts) at 280 us IR LED ON
  float avgVoOff;         // Reconstructed sensor Pin 5 Vo (Volts) with IR LED OFF
  uint32_t avgAdcMv;      // Raw millivolts measured directly on ESP32 ADC pin
  bool rawConnected;      // True when driven voltage is above 0V floor (R2=10k pulls open pin to 0mV)
};

/// Thread-safe driver for AHT21 + ENS160 (over Mutex-protected I2C) and Sharp GP2Y1010AU0F (ADC1)
/// with per-sensor hardware connection verification, EMA dust stabilization, and warm-up timer.
class SensorDriver {
public:
  explicit SensorDriver(SemaphoreHandle_t i2cMutex);

  void begin();
  SensorSample readSample(uint32_t currentEpochTs);
  float calibrateCleanAirBaseline(int numSamples = 50);
  void setCleanAirBaseline(float voVolts);

  float getCleanAirBaseline() const { return _vocCleanV; }
  uint32_t getLastDustAdcMv() const { return _lastDustAdcMv; }
  bool isAhtOnline() const { return _ahtReady; }
  bool isEnsOnline() const { return _ensReady; }

private:
  static bool _pingI2cAddressLocked(uint8_t addr);
  bool _tryInitI2cSensorsLocked();
  SharpDustMeasurement _sampleSharpDust(int samples);

  SemaphoreHandle_t   _i2cMutex;
  Adafruit_AHTX0      _aht;
  DFRobot_ENS160_I2C  _ensPrimary;
  DFRobot_ENS160_I2C  _ensFallback;
  DFRobot_ENS160_I2C* _ensActive;
  uint8_t             _ensActiveAddr;

  bool     _ahtReady;
  bool     _ensReady;
  bool     _hasSavedBaseline;
  bool     _dustFilterPrimed;
  uint8_t  _dustFailStreak;
  uint32_t _ensOnlineSinceMs;
  uint32_t _lastReinitAttemptMs;
  uint32_t _lastDustAdcMv;
  float    _smoothedDustVo;
  float    _lastTempC;
  float    _lastRh;
  float    _vocCleanV;
};
