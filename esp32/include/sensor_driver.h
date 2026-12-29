#pragma once

#include <Arduino.h>
#include <DHT.h>
#include "iaq_types.h"

/// Detailed optical & electrical reading from Sharp GP2Y1010AU0F.
struct SharpDustMeasurement {
  float    avgVoOn;       // Reconstructed sensor Pin 5 Vo (Volts) at 280 us IR LED ON
  float    avgVoOff;      // Reconstructed sensor Pin 5 Vo (Volts) with IR LED OFF
  uint32_t avgAdcMv;      // Raw millivolts measured directly on ESP32 ADC pin
  bool     rawConnected;  // True when driven voltage is above 0V floor (R2=10k pulls open pin to 0mV)
};

/// Driver for Winsen MH-Z19C (UART1 raw 9-byte protocol), DHT11 (GPIO 15, >=2s interval),
/// and Sharp GP2Y1010AU0F (ADC1) with per-sensor disconnect detection and preheat countdown.
class SensorDriver {
public:
  SensorDriver();

  void begin();
  SensorSample readSample(uint32_t currentEpochTs);
  float calibrateCleanAirBaseline(int numSamples = 50);
  void setCleanAirBaseline(float voVolts);

  float getCleanAirBaseline() const { return _vocCleanV; }
  uint32_t getLastDustAdcMv() const { return _lastDustAdcMv; }
  bool isDhtOnline() const { return _dhtReady; }
  bool isMhzOnline() const { return _mhzReady; }

private:
  bool _queryMhz19cPpm(uint16_t& outCo2Ppm);
  void _pollDht11IfDue();
  SharpDustMeasurement _sampleSharpDust(int samples);

  DHT      _dht;
  bool     _dhtReady;
  bool     _mhzReady;
  bool     _hasSavedBaseline;
  bool     _dustFilterPrimed;
  uint8_t  _dhtFailStreak;
  uint8_t  _mhzFailStreak;
  uint8_t  _dustFailStreak;
  uint32_t _mhzOnlineSinceMs;
  uint32_t _lastDhtReadMs;
  uint32_t _lastDustAdcMv;
  float    _smoothedDustVo;
  float    _lastTempC;
  float    _lastRh;
  float    _lastCo2Ppm;
  float    _vocCleanV;
};
