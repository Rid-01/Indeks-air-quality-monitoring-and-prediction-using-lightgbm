#pragma once

#include <Arduino.h>
#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>
#include "config.h"

/// Persistent LittleFS + RAM ring buffer for storing telemetry JSON while Wi-Fi or MQTT is offline.
class OfflineBuffer {
public:
  OfflineBuffer();

  /// Mount LittleFS partition (with automatic RAM ring fallback if FS mount fails).
  void begin();

  /// Push one serialized JSON telemetry line into offline storage.
  void push(const String& jsonLine);

  /// Pop the oldest buffered JSON telemetry line for replay upon MQTT reconnection.
  bool popOldest(String& outJsonLine);

  size_t count() const;

private:
  void _compactFsLocked();

  mutable SemaphoreHandle_t _mutex;
  bool   _fsReady;
  size_t _fsLineCount;

  // RAM Ring Buffer fallback
  String _ramRing[OFFLINE_RAM_RING_CAP];
  size_t _ramHead;
  size_t _ramTail;
  size_t _ramCount;
};
