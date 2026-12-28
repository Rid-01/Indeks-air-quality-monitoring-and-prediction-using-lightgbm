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
  float   eco2GoodMax = DEFAULT_ECO2_GOOD_MAX;
  float   eco2ModMax  = DEFAULT_ECO2_MOD_MAX;
  float   eco2Hyst    = DEFAULT_ECO2_HYST;

  float   tvocGoodMax = DEFAULT_TVOC_GOOD_MAX;
  float   tvocModMax  = DEFAULT_TVOC_MOD_MAX;
  float   tvocHyst    = DEFAULT_TVOC_HYST;

  float   dustGoodMax = DEFAULT_DUST_GOOD_MAX;
  float   dustModMax  = DEFAULT_DUST_MOD_MAX;
  float   dustHyst    = DEFAULT_DUST_HYST;

  uint8_t aqiGoodMax  = DEFAULT_AQI_GOOD_MAX;
  uint8_t aqiModMax   = DEFAULT_AQI_MOD_MAX;
};

/// Single 1-second sensor reading produced by Task_Sensor and sent over FreeRTOS queues.
/// Tracks per-sensor hardware connection health (`ahtOk`, `ensOk`, `dustOk`) independently.
struct SensorSample {
  uint32_t uptimeMs;
  uint32_t epochTs;      // Unix epoch UTC if NTP synced, else 0
  bool     valid;        // True ONLY when all sensors are connected AND ENS160 finished warm-up
  bool     ahtOk;        // True if AHT21 responded with valid temp & RH
  bool     ensOk;        // True if ENS160 responded over I2C
  bool     dustOk;       // True if Sharp GP2Y1010AU0F output voltage is within connected range
  uint8_t  ensStatus;          // Raw ENS160 validity flag (0=Normal, 1=Warm-up, 2=Init, 3=Invalid)
  uint16_t warmupRemainingSec; // Remaining ENS160 warm-up seconds (180..0) for live app countdown
  float    tempC;
  float    rh;
  float    eco2Ppm;
  float    tvocPpb;
  uint8_t  aqiUba;       // 1..5
  float    dustRawVo;    // Reconstructed Sharp output voltage Vo (Volts)
  float    dustUgm3;     // Estimated dust index (ug/m3 est.)
};

/// Alert transition event queued from Task_Alert to Task_MQTT.
struct AlertEventMsg {
  uint32_t epochTs;
  IaqLevel newLevel;
  IaqLevel prevLevel;
  float    eco2Ppm;
  float    tvocPpb;
  float    dustUgm3;
  uint8_t  aqiUba;
  bool     trigEco2;
  bool     trigTvoc;
  bool     trigDust;
  bool     trigAqi;
};
