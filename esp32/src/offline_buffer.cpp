#include "offline_buffer.h"
#include <LittleFS.h>

OfflineBuffer::OfflineBuffer()
    : _mutex(xSemaphoreCreateMutex()),
      _fsReady(false),
      _fsLineCount(0),
      _ramHead(0),
      _ramTail(0),
      _ramCount(0) {}

void OfflineBuffer::begin() {
  if (xSemaphoreTake(_mutex, pdMS_TO_TICKS(1000)) == pdTRUE) {
    _fsReady = LittleFS.begin(true);
    if (_fsReady && LittleFS.exists(OFFLINE_FS_PATH)) {
      File f = LittleFS.open(OFFLINE_FS_PATH, FILE_READ);
      if (f) {
        _fsLineCount = 0;
        while (f.available()) {
          String line = f.readStringUntil('\n');
          line.trim();
          if (line.length() > 2) {
            _fsLineCount++;
          }
        }
        f.close();
      }
    }
    xSemaphoreGive(_mutex);
  }
  Serial.printf(
      "[Buffer] Offline store ready | LittleFS=%s | Pending packets=%u\n",
      _fsReady ? "MOUNTED" : "RAM_FALLBACK",
      static_cast<unsigned>(_fsLineCount));
}

void OfflineBuffer::push(const String& jsonLine) {
  if (jsonLine.isEmpty()) return;

  if (xSemaphoreTake(_mutex, pdMS_TO_TICKS(300)) != pdTRUE) return;

  if (_fsReady) {
    if (_fsLineCount >= OFFLINE_FS_MAX_LINES) {
      _compactFsLocked();
    }
    File f = LittleFS.open(OFFLINE_FS_PATH, FILE_APPEND);
    if (f) {
      f.println(jsonLine);
      f.close();
      _fsLineCount++;
      xSemaphoreGive(_mutex);
      return;
    }
  }

  // Fallback to circular RAM buffer (overwrites oldest when full)
  _ramRing[_ramTail] = jsonLine;
  _ramTail = (_ramTail + 1) % OFFLINE_RAM_RING_CAP;
  if (_ramCount == OFFLINE_RAM_RING_CAP) {
    _ramHead = (_ramHead + 1) % OFFLINE_RAM_RING_CAP;
  } else {
    _ramCount++;
  }

  xSemaphoreGive(_mutex);
}

bool OfflineBuffer::popOldest(String& outJsonLine) {
  if (xSemaphoreTake(_mutex, pdMS_TO_TICKS(300)) != pdTRUE) return false;

  // 1. Drain RAM ring buffer first if present
  if (_ramCount > 0) {
    outJsonLine = _ramRing[_ramHead];
    _ramRing[_ramHead] = "";
    _ramHead = (_ramHead + 1) % OFFLINE_RAM_RING_CAP;
    _ramCount--;
    xSemaphoreGive(_mutex);
    return true;
  }

  // 2. Drain oldest line from LittleFS queue
  if (_fsReady && _fsLineCount > 0 && LittleFS.exists(OFFLINE_FS_PATH)) {
    File src = LittleFS.open(OFFLINE_FS_PATH, FILE_READ);
    if (!src) {
      _fsLineCount = 0;
      xSemaphoreGive(_mutex);
      return false;
    }

    bool grabbedFirst = false;
    File tmp = LittleFS.open("/offline_tmp.jsonl", FILE_WRITE);
    size_t remaining = 0;

    while (src.available()) {
      String line = src.readStringUntil('\n');
      line.trim();
      if (line.length() <= 2) continue;

      if (!grabbedFirst) {
        outJsonLine = line;
        grabbedFirst = true;
      } else if (tmp) {
        tmp.println(line);
        remaining++;
      }
    }
    src.close();

    if (tmp) {
      tmp.close();
      LittleFS.remove(OFFLINE_FS_PATH);
      if (remaining > 0) {
        LittleFS.rename("/offline_tmp.jsonl", OFFLINE_FS_PATH);
      } else {
        LittleFS.remove("/offline_tmp.jsonl");
      }
      _fsLineCount = remaining;
    } else {
      LittleFS.remove(OFFLINE_FS_PATH);
      _fsLineCount = 0;
    }

    xSemaphoreGive(_mutex);
    return grabbedFirst;
  }

  xSemaphoreGive(_mutex);
  return false;
}

void OfflineBuffer::_compactFsLocked() {
  // Drop oldest 50% of lines when LittleFS cap is reached so flash never fills up
  if (!LittleFS.exists(OFFLINE_FS_PATH)) {
    _fsLineCount = 0;
    return;
  }
  File src = LittleFS.open(OFFLINE_FS_PATH, FILE_READ);
  if (!src) return;

  File tmp = LittleFS.open("/offline_tmp.jsonl", FILE_WRITE);
  if (!tmp) {
    src.close();
    return;
  }

  size_t skipTarget = _fsLineCount / 2;
  size_t idx = 0;
  size_t kept = 0;
  while (src.available()) {
    String line = src.readStringUntil('\n');
    line.trim();
    if (line.length() <= 2) continue;
    if (idx++ >= skipTarget) {
      tmp.println(line);
      kept++;
    }
  }
  src.close();
  tmp.close();

  LittleFS.remove(OFFLINE_FS_PATH);
  LittleFS.rename("/offline_tmp.jsonl", OFFLINE_FS_PATH);
  _fsLineCount = kept;
}

size_t OfflineBuffer::count() const {
  size_t total = 0;
  if (xSemaphoreTake(_mutex, pdMS_TO_TICKS(100)) == pdTRUE) {
    total = _fsLineCount + _ramCount;
    xSemaphoreGive(_mutex);
  }
  return total;
}
