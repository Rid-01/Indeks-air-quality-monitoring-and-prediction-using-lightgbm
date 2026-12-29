#pragma once

#include <Arduino.h>
#include <ArduinoJson.h>
#include "config.h"

namespace IaqPacketHeader {

static constexpr const char* PROTO_VERSION = "IAQ-RTOS/1.1";
static constexpr const char* SRC_ESP32_HW  = "esp32_hw";
static constexpr const char* PROTO_SALT    = "IAQ2026";

/// Compute 32-bit FNV-1a checksum over an ASCII string and format as 8-char uppercase HEX.
inline String computeFnv1aHex(const String& canonical) {
  uint32_t hash = 0x811C9DC5u;
  const uint8_t* bytes = reinterpret_cast<const uint8_t*>(canonical.c_str());
  const size_t len = canonical.length();
  for (size_t i = 0; i < len; ++i) {
    hash ^= static_cast<uint32_t>(bytes[i]);
    hash *= 0x01000193u;
  }
  char hexBuf[9];
  snprintf(hexBuf, sizeof(hexBuf), "%08X", static_cast<unsigned>(hash));
  return String(hexBuf);
}

/// Return 4-digit uppercase hexadecimal tail of the ESP32 factory eFuse MAC.
inline String getHardwareChipIdHex() {
  uint16_t tail = static_cast<uint16_t>(ESP.getEfuseMac() & 0xFFFFULL);
  char buf[5];
  snprintf(buf, sizeof(buf), "%04X", static_cast<unsigned>(tail));
  return String(buf);
}

/// Build 3-bit sensor presence bitmask: bit2=MH-Z19C, bit1=DHT11, bit0=Sharp Dust.
inline uint8_t buildSensorMask(bool mhzOk, bool dhtOk, bool dustOk) {
  return static_cast<uint8_t>((mhzOk ? 4 : 0) | (dhtOk ? 2 : 0) | (dustOk ? 1 : 0));
}

/// Attach verified `hdr` block onto a `/telemetry` JSON document.
inline void attachTelemetryHeader(
    JsonDocument& doc,
    const char* deviceId,
    uint32_t seq,
    uint32_t ts,
    bool valid,
    bool mhzOk,
    bool dhtOk,
    bool dustOk,
    const String& chipId) {
  const uint8_t mask = buildSensorMask(mhzOk, dhtOk, dustOk);
  String canonical;
  canonical.reserve(96);
  canonical += "T|";
  canonical += PROTO_VERSION;
  canonical += '|';
  canonical += SRC_ESP32_HW;
  canonical += '|';
  canonical += deviceId;
  canonical += '|';
  canonical += String(seq);
  canonical += '|';
  canonical += String(ts);
  canonical += '|';
  canonical += (valid ? '1' : '0');
  canonical += '|';
  canonical += String(static_cast<unsigned>(mask));
  canonical += '|';
  canonical += chipId;
  canonical += '|';
  canonical += PROTO_SALT;

  JsonObject hdr = doc["hdr"].to<JsonObject>();
  hdr["proto"]   = PROTO_VERSION;
  hdr["src"]     = SRC_ESP32_HW;
  hdr["seq"]     = seq;
  hdr["qos"]     = MQTT_QOS_LEVEL;
  hdr["chip_id"] = chipId;
  hdr["chk"]     = computeFnv1aHex(canonical);
}

/// Attach verified `hdr` block onto a `/status` JSON document (including LWT where seq=0).
inline void attachStatusHeader(
    JsonDocument& doc,
    const char* deviceId,
    uint32_t seq,
    const char* statusLower,
    const String& chipId) {
  String canonical;
  canonical.reserve(80);
  canonical += "S|";
  canonical += PROTO_VERSION;
  canonical += '|';
  canonical += SRC_ESP32_HW;
  canonical += '|';
  canonical += deviceId;
  canonical += '|';
  canonical += String(seq);
  canonical += '|';
  canonical += statusLower;
  canonical += '|';
  canonical += chipId;
  canonical += '|';
  canonical += PROTO_SALT;

  JsonObject hdr = doc["hdr"].to<JsonObject>();
  hdr["proto"]   = PROTO_VERSION;
  hdr["src"]     = SRC_ESP32_HW;
  hdr["seq"]     = seq;
  hdr["qos"]     = MQTT_QOS_LEVEL;
  hdr["chip_id"] = chipId;
  hdr["chk"]     = computeFnv1aHex(canonical);
}

/// Attach verified `hdr` block onto an `/alert` JSON document.
inline void attachAlertHeader(
    JsonDocument& doc,
    const char* deviceId,
    uint32_t seq,
    uint32_t ts,
    const char* categoryLabel,
    const String& chipId) {
  String canonical;
  canonical.reserve(96);
  canonical += "A|";
  canonical += PROTO_VERSION;
  canonical += '|';
  canonical += SRC_ESP32_HW;
  canonical += '|';
  canonical += deviceId;
  canonical += '|';
  canonical += String(seq);
  canonical += '|';
  canonical += String(ts);
  canonical += '|';
  canonical += categoryLabel;
  canonical += '|';
  canonical += chipId;
  canonical += '|';
  canonical += PROTO_SALT;

  JsonObject hdr = doc["hdr"].to<JsonObject>();
  hdr["proto"]   = PROTO_VERSION;
  hdr["src"]     = SRC_ESP32_HW;
  hdr["seq"]     = seq;
  hdr["qos"]     = MQTT_QOS_LEVEL;
  hdr["chip_id"] = chipId;
  hdr["chk"]     = computeFnv1aHex(canonical);
}

}  // namespace IaqPacketHeader
