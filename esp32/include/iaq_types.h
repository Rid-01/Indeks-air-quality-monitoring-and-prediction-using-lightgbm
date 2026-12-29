#pragma once

#include <Arduino.h>
#include "config.h"

/// Discrete IAQ severity levels matching Flutter app and Python AI worker.
enum class IaqLevel : uint8_t {
  BAIK   = 0,
  SEDANG = 1,
  BURUK  = 2
};

inline const char* iaqLevelToString(IaqLevel lvl) {
  switch (lvl) {
    case IaqLevel::BURUK:  return "Buruk";
    case IaqLevel::SEDANG: return "Sedang";
    case IaqLevel::BAIK:
    default:               return "Baik";
  }
}

/// Runtime configurable thresholds (persisted in NVS & updatable via MQTT `/cmd`).
struct ThresholdSettings {
  float eco2GoodMax = DEFAULT_ECO2_GOOD_MAX;
  float eco2ModMax  = DEFAULT_ECO2_MOD_MAX;
  float eco2Hyst    = DEFAULT_ECO2_HYST;

  float dustGoodMax = DEFAULT_DUST_GOOD_MAX;
  float dustModMax  = DEFAULT_DUST_MOD_MAX;
  float dustHyst    = DEFAULT_DUST_HYST;
};

/// Single 1-second sensor reading produced by Task_Sensor and sent over FreeRTOS queues.
/// Tracks per-sensor hardware connection health (`dhtOk`, `mhzOk`, `dustOk`) independently.
struct SensorSample {
  uint32_t uptimeMs;
  uint32_t epochTs;            // Unix epoch UTC if NTP synced, else 0
  bool     valid;              // True ONLY when all 3 sensors are connected AND MH-Z19C finished warm-up
  bool     dhtOk;              // True if DHT11 returned non-NaN temperature & humidity
  bool     mhzOk;              // True if Winsen MH-Z19C responded with valid 9-byte UART frame & checksum
  bool     dustOk;             // True if Sharp GP2Y1010AU0F output voltage is within connected range
  uint16_t warmupRemainingSec; // Remaining MH-Z19C preheat seconds (180..0) for live app countdown
  float    tempC;              // Ambient temperature from DHT11 (C)
  float    rh;                 // Relative humidity from DHT11 (%)
  float    eco2Ppm;            // NDIR CO2 concentration from Winsen MH-Z19C (ppm)
  float    dustRawVo;          // Reconstructed Sharp output voltage Vo (Volts)
  float    dustUgm3;           // Estimated dust / PM2.5 index from Sharp GP2Y1010AU0F (ug/m3)
};

/// Alert transition event queued from Task_Alert to Task_MQTT.
struct AlertEventMsg {
  uint32_t epochTs;
  IaqLevel newLevel;
  IaqLevel prevLevel;
  float    eco2Ppm;
  float    dustUgm3;
  bool     trigEco2;
  bool     trigDust;
};
