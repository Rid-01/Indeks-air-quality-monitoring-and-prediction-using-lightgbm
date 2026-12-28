#pragma once

#include <Arduino.h>
#include <WiFi.h>
#include <atomic>
#include <esp_event.h>
#include <esp_idf_version.h>
#include <mqtt_client.h>

#include "alert_manager.h"
#include "iaq_types.h"
#include "offline_buffer.h"

/// Native ESP-IDF FreeRTOS MQTT & Wi-Fi manager supporting:
/// - Clean non-overlapping Wi-Fi state machine (eliminates 0x3006 ESP_ERR_WIFI_STATE)
/// - Indonesian Ch 1-13 country config, WPA2/WPA3-SAE PWE_BOTH, and adaptive ESP32-S3 RF profiles
///   (8.5 dBm / 11 dBm 11b/g / 15 dBm / 19.5 dBm) to defeat `reason=2 (auth expired)`
/// - True QoS 1 (PUBACK verified), signed packet headers (`hdr`), 60s keep-alive, and LittleFS replay.
class MqttManager {
public:
  MqttManager(AlertManager& alertMgr, OfflineBuffer& offlineBuf);

  /// Initialize Wi-Fi, hardware chip ID, LWT header, and MQTT topics.
  void begin();

  /// Non-blocking network & offline-buffer maintenance tick (call every ~50-100ms from Task_MQTT).
  void tick();

  /// Allocate next monotonic packet sequence number (>= 1) for header signing.
  uint32_t nextSequence();

  /// Return 4-char uppercase hardware eFuse MAC tail (e.g. "A994").
  const String& getChipIdHex() const { return _chipIdHex; }

  /// Return count of QoS 1 PUBACK confirmations received from the MQTT broker.
  uint32_t getPubAckCount() const { return _pubAckCount.load(); }

  /// Number of MQTT disconnections since boot (connection stability diagnostics).
  uint32_t getMqttDisconnectCount() const { return _mqttDisconnectCount.load(); }

  /// Number of Wi-Fi station disconnections since boot.
  uint32_t getWifiDisconnectCount() const { return _wifiDisconnectCount.load(); }

  /// Publish signed telemetry JSON at QoS 1 (automatically diverts into OfflineBuffer when offline).
  bool publishTelemetryJson(const String& payloadJson);

  /// Publish signed hysteresis alert transition JSON at QoS 1 to `iaq_rido/{device_id}/alert`.
  bool publishAlertEvent(const AlertEventMsg& ev);

  /// Return current UTC Unix epoch seconds if NTP has synced, otherwise 0.
  uint32_t getUnixEpoch() const;

  bool isWifiConnected() const { return _wifiHasIp.load() && (WiFi.status() == WL_CONNECTED); }
  bool isMqttConnected() const { return _mqttConnected.load(); }
  int  getWifiRssi() const { return (WiFi.status() == WL_CONNECTED) ? WiFi.RSSI() : -100; }

  /// Consume pending clean-air dust calibration request received via MQTT `/cmd`.
  bool consumeCalibrationRequest();

private:
  void _applyIndonesiaCountryChannels();
  void _scanTargetSsidOnBoot();
  void _startWifiAttempt(bool isInitialBoot);
  void _configureFallbackDns();
  void _maintainWifi();
  void _maintainNtp();
  void _startOrRecoverMqttClient();
  void _publishOnlineStatus();
  void _flushOfflinePackets();
  void _handleIncomingCommand(const char* payload, int length);

  static void _mqttEventHandler(
      void* handlerArgs,
      esp_event_base_t base,
      int32_t eventId,
      void* eventData);
  void _onMqttEvent(esp_mqtt_event_handle_t event);
  void _logMqttError(esp_mqtt_event_handle_t event);
  static const char* _wifiReasonText(uint8_t reason);

  AlertManager&            _alertMgr;
  OfflineBuffer&           _offlineBuf;
  esp_mqtt_client_handle_t _mqttClient;

  String   _cleanSsid;
  String   _cleanPass;
  String   _cleanBrokerHost;
  String   _chipIdHex;
  String   _clientId;
  String   _lwtPayload;
  String   _topicTelemetry;
  String   _topicStatus;
  String   _topicAlert;
  String   _topicCmd;

  uint32_t              _lastWifiAttemptMs;
  uint32_t              _lastMqttKickMs;
  uint32_t              _lastOfflineFlushMs;
  uint32_t              _wifiProfileIdx;
  uint8_t               _detectedChannel;
  std::atomic<uint32_t> _wifiDisconnectedAtMs;
  std::atomic<uint32_t> _wifiGotIpMs;
  std::atomic<uint32_t> _packetSeq;
  std::atomic<uint32_t> _pubAckCount;
  std::atomic<uint32_t> _mqttDisconnectCount;
  std::atomic<uint32_t> _wifiDisconnectCount;
  std::atomic<uint32_t> _mqttConnectedSinceMs;
  std::atomic<uint8_t>  _lastWifiReason;
  bool                  _ntpConfigured;
  bool                  _mqttStarted;
  bool                  _staNetifInitialized;
  std::atomic<bool>     _wifiConnecting;
  std::atomic<bool>     _wifiHasIp;
  std::atomic<bool>     _pendingMqttReconnectKick;
  std::atomic<bool>     _mqttConnected;
  std::atomic<bool>     _calibrationRequested;
};
