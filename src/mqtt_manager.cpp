#include "mqtt_manager.h"
#include <ArduinoJson.h>
#include <cstring>
#include <esp_wifi.h>
#include <lwip/dns.h>
#include <lwip/ip_addr.h>
#include <time.h>
#include "config.h"
#include "packet_header.h"
#include "secrets.h"

// Cooldown after an exhausted Wi-Fi attempt before trying the next RF profile
static constexpr uint32_t WIFI_RETRY_COOLDOWN_MS = 4000;

MqttManager::MqttManager(AlertManager& alertMgr, OfflineBuffer& offlineBuf)
    : _alertMgr(alertMgr),
      _offlineBuf(offlineBuf),
      _mqttClient(nullptr),
      _lastWifiAttemptMs(0),
      _lastMqttKickMs(0),
      _lastOfflineFlushMs(0),
      _wifiProfileIdx(0),
      _detectedChannel(0),
      _wifiDisconnectedAtMs(0),
      _wifiGotIpMs(0),
      _packetSeq(0),
      _pubAckCount(0),
      _mqttDisconnectCount(0),
      _wifiDisconnectCount(0),
      _mqttConnectedSinceMs(0),
      _lastWifiReason(0),
      _ntpConfigured(false),
      _mqttStarted(false),
      _staNetifInitialized(false),
      _wifiConnecting(false),
      _wifiHasIp(false),
      _pendingMqttReconnectKick(false),
      _mqttConnected(false),
      _calibrationRequested(false) {}

uint32_t MqttManager::nextSequence() {
  return _packetSeq.fetch_add(1) + 1;
}

void MqttManager::_applyIndonesiaCountryChannels() {
  // Enable all 13 2.4 GHz channels (Ch 1..13) used by Android & Windows 11 hotspots in Indonesia
  // (ESP-IDF default "01" world-safe mode restricts active probing to Ch 1..11 only).
  wifi_country_t idCountry = {};
  idCountry.cc[0]         = 'I';
  idCountry.cc[1]         = 'D';
  idCountry.cc[2]         = 0;
  idCountry.schan         = 1;
  idCountry.nchan         = 13;
  idCountry.max_tx_power  = 78;
  idCountry.policy        = WIFI_COUNTRY_POLICY_AUTO;
  esp_wifi_set_country(&idCountry);
}

void MqttManager::_configureFallbackDns() {
  ip_addr_t dnsFallback;
  IP_ADDR4(&dnsFallback, 8, 8, 8, 8);
  dns_setserver(1, &dnsFallback);
}

void MqttManager::_scanTargetSsidOnBoot() {
  Serial.printf("[Net] Scanning 2.4 GHz (Ch 1-13) for SSID '%s'...\n", _cleanSsid.c_str());
  int n = WiFi.scanNetworks(/*async=*/false, /*show_hidden=*/true);
  if (n <= 0) {
    Serial.println("[Net] WARNING: 0 Wi-Fi networks detected on 2.4 GHz! Check antenna / hotspot.");
    return;
  }

  int foundIdx = -1;
  int bestRssi = -999;
  for (int i = 0; i < n; ++i) {
    if (WiFi.SSID(i) == _cleanSsid && WiFi.RSSI(i) > bestRssi) {
      bestRssi = WiFi.RSSI(i);
      foundIdx = i;
    }
  }

  if (foundIdx >= 0) {
    _detectedChannel = static_cast<uint8_t>(WiFi.channel(foundIdx));
    Serial.printf(
        "[Net] Found target SSID '%s' | Channel=%u | RSSI=%d dBm | AuthMode=%d\n",
        _cleanSsid.c_str(),
        static_cast<unsigned>(_detectedChannel),
        WiFi.RSSI(foundIdx),
        static_cast<int>(WiFi.encryptionType(foundIdx)));
  } else {
    _detectedChannel = 0;
    Serial.printf(
        "[Net] WARNING: SSID '%s' NOT FOUND on 2.4 GHz! (Ensure Hotspot is ON, 2.4 GHz band selected, exact uppercase/lowercase).\n",
        _cleanSsid.c_str());
    Serial.print("[Net] Nearby 2.4 GHz SSIDs seen: ");
    int shown = 0;
    for (int i = 0; i < n && shown < 5; ++i) {
      if (WiFi.SSID(i).length() > 0) {
        if (shown > 0) Serial.print(", ");
        Serial.printf("'%s'(Ch%d,%ddBm)",
                      WiFi.SSID(i).c_str(),
                      WiFi.channel(i),
                      WiFi.RSSI(i));
        shown++;
      }
    }
    Serial.println();
  }
  WiFi.scanDelete();
}

void MqttManager::_startWifiAttempt(bool isInitialBoot) {
  // 1. Ensure STA state machine is completely IDLE before touching esp_wifi_set_config
  //    (eliminates Arduino 3.3.5 `0x3006: ESP_ERR_WIFI_STATE` completely!)
  WiFi.setAutoReconnect(false);
  esp_wifi_disconnect();
  if (isInitialBoot) {
    delay(150);
  } else {
    vTaskDelay(pdMS_TO_TICKS(220));
  }

  // 2. Initialize Arduino netif & DHCP once WITHOUT auto-connecting (`connect=false`)
  if (!_staNetifInitialized) {
    WiFi.begin(_cleanSsid.c_str(), _cleanPass.c_str(), 0, nullptr, /*connect=*/false);
    _staNetifInitialized = true;
  }

  _applyIndonesiaCountryChannels();
  esp_wifi_set_ps(WIFI_PS_NONE);
  esp_wifi_set_bandwidth(WIFI_IF_STA, WIFI_BW_HT20);

  // 3. Cycle through 4 adaptive ESP32-S3 RF & 802.11 protocol profiles across retries:
  //    Profile 0: 8.5 dBm + Full 11b/g/n/ax (fixes ESP32-S3 PCB antenna reflection & USB 5V droop `reason=2`)
  //    Profile 1: 11 dBm  + Legacy 802.11b/g only (bypasses picky Android/Win11 Wi-Fi 6 / 11n HT bugs)
  //    Profile 2: 15 dBm  + 802.11b/g/n
  //    Profile 3: 19.5 dBm + Full 11b/g/n/ax (max range if hotspot is far away)
  const uint32_t profile = _wifiProfileIdx % 4;
  _wifiProfileIdx++;

  wifi_power_t txPwr = WIFI_POWER_8_5dBm;
  const char* profileDesc = "8.5dBm + Full-HT20 (anti-reflection)";
  uint8_t protoMask = WIFI_PROTOCOL_11B | WIFI_PROTOCOL_11G | WIFI_PROTOCOL_11N;
#ifdef WIFI_PROTOCOL_11AX
  protoMask |= WIFI_PROTOCOL_11AX;
#endif

  if (profile == 1) {
    txPwr = WIFI_POWER_11dBm;
    protoMask = WIFI_PROTOCOL_11B | WIFI_PROTOCOL_11G;
    profileDesc = "11dBm + Legacy-802.11b/g (compat mode)";
  } else if (profile == 2) {
    txPwr = WIFI_POWER_15dBm;
    protoMask = WIFI_PROTOCOL_11B | WIFI_PROTOCOL_11G | WIFI_PROTOCOL_11N;
    profileDesc = "15dBm + 802.11b/g/n";
  } else if (profile == 3) {
    txPwr = WIFI_POWER_19_5dBm;
    profileDesc = "19.5dBm + Max-Range";
  }

  esp_wifi_set_protocol(WIFI_IF_STA, protoMask);
  WiFi.setTxPower(txPwr);

  // 4. Write clean ESP-IDF 5.x STA config with WPA2/WPA3-SAE PWE_BOTH + optional PMF
  wifi_config_t conf = {};
  std::strncpy(reinterpret_cast<char*>(conf.sta.ssid), _cleanSsid.c_str(), sizeof(conf.sta.ssid) - 1);
  std::strncpy(reinterpret_cast<char*>(conf.sta.password), _cleanPass.c_str(), sizeof(conf.sta.password) - 1);
  conf.sta.scan_method        = WIFI_ALL_CHANNEL_SCAN;
  conf.sta.sort_method        = WIFI_CONNECT_AP_BY_SIGNAL;
  conf.sta.channel            = (profile == 0) ? _detectedChannel : 0;
  conf.sta.threshold.rssi     = -127;
  conf.sta.threshold.authmode = (_cleanPass.length() > 0) ? WIFI_AUTH_WPA_PSK : WIFI_AUTH_OPEN;
  conf.sta.pmf_cfg.capable    = true;
  conf.sta.pmf_cfg.required   = false;
#if ESP_IDF_VERSION >= ESP_IDF_VERSION_VAL(5, 0, 0)
  conf.sta.sae_pwe_h2e        = WPA3_SAE_PWE_BOTH;
  conf.sta.failure_retry_cnt  = 2;
#endif

  esp_err_t cfgErr = esp_wifi_set_config(WIFI_IF_STA, &conf);
  if (cfgErr != ESP_OK) {
    Serial.printf("[Net] esp_wifi_set_config warning: 0x%x (%s)\n",
                  static_cast<unsigned>(cfgErr), esp_err_to_name(cfgErr));
  }

  _wifiConnecting = true;
  _lastWifiAttemptMs = millis();

  Serial.printf("[Net] Connecting to '%s' | Profile #%u (%s)...\n",
                _cleanSsid.c_str(),
                static_cast<unsigned>(profile + 1),
                profileDesc);

  esp_err_t connErr = esp_wifi_connect();
  if (connErr != ESP_OK) {
    _wifiConnecting = false;
    _wifiDisconnectedAtMs = millis();
    Serial.printf("[Net] esp_wifi_connect failed: 0x%x (%s)\n",
                  static_cast<unsigned>(connErr), esp_err_to_name(connErr));
  }
}

void MqttManager::begin() {
  _cleanSsid       = String(WIFI_SSID);
  _cleanPass       = String(WIFI_PASSWORD);
  _cleanBrokerHost = String(MQTT_BROKER_HOST);
  _cleanSsid.trim();
  _cleanPass.trim();
  _cleanBrokerHost.trim();

  _chipIdHex = IaqPacketHeader::getHardwareChipIdHex();
  _clientId  = String("iaq-") + String(DEVICE_ID) + "-" + _chipIdHex + "-" +
               String(static_cast<unsigned>(esp_random() & 0xFFFF), HEX);

  String root     = String(MQTT_TOPIC_PREFIX) + "/" + String(DEVICE_ID);
  _topicTelemetry = root + "/telemetry";
  _topicStatus    = root + "/status";
  _topicAlert     = root + "/alert";
  _topicCmd       = root + "/cmd";

  // Pre-build signed Last Will & Testament (LWT) payload with QoS 1 & header verification
  JsonDocument lwtDoc;
  IaqPacketHeader::attachStatusHeader(lwtDoc, DEVICE_ID, 0, "offline", _chipIdHex);
  lwtDoc["device_id"] = DEVICE_ID;
  lwtDoc["status"]    = "offline";
  lwtDoc["fw"]        = FIRMWARE_VERSION;
  _lwtPayload = "";
  serializeJson(lwtDoc, _lwtPayload);

  // Clean start: disable NVS persistence & Arduino's aggressive 1s autoReconnect loop
  WiFi.persistent(false);
  WiFi.setAutoReconnect(false);
  WiFi.mode(WIFI_STA);
  WiFi.setSleep(false);
  _applyIndonesiaCountryChannels();

  WiFi.onEvent(
      [this](arduino_event_id_t event, arduino_event_info_t info) {
        (void)event;
        (void)info;
        Serial.println("[Net] Wi-Fi associated with AP! Waiting for DHCP IP...");
      },
      ARDUINO_EVENT_WIFI_STA_CONNECTED);

  WiFi.onEvent(
      [this](arduino_event_id_t event, arduino_event_info_t info) {
        (void)event;
        _wifiHasIp = true;
        _wifiConnecting = false;
        _wifiGotIpMs = millis();
        _configureFallbackDns();
        if (_mqttStarted && !_mqttConnected.load()) {
          _pendingMqttReconnectKick = true;
        }
        IPAddress ip(info.got_ip.ip_info.ip.addr);
        IPAddress gw(info.got_ip.ip_info.gw.addr);
        Serial.printf(
            "[Net] Wi-Fi GOT IP! IP=%s | Gateway=%s | DNS0=%s | RSSI=%d dBm\n",
            ip.toString().c_str(),
            gw.toString().c_str(),
            WiFi.dnsIP(0).toString().c_str(),
            WiFi.RSSI());
      },
      ARDUINO_EVENT_WIFI_STA_GOT_IP);

  WiFi.onEvent(
      [this](arduino_event_id_t event, arduino_event_info_t info) {
        (void)event;
        _wifiHasIp = false;
        _wifiConnecting = false;
        _wifiDisconnectedAtMs = millis();
        uint32_t dropNum = _wifiDisconnectCount.fetch_add(1) + 1;
        uint8_t reason = info.wifi_sta_disconnected.reason;
        _lastWifiReason = reason;
        Serial.printf("[Net] Wi-Fi DISCONNECTED #%u | reason=%u (%s) | uptime=%lus\n",
                      static_cast<unsigned>(dropNum),
                      static_cast<unsigned>(reason),
                      _wifiReasonText(reason),
                      static_cast<unsigned long>(millis() / 1000));
      },
      ARDUINO_EVENT_WIFI_STA_DISCONNECTED);

  _scanTargetSsidOnBoot();

  Serial.printf(
      "[Net] Target SSID='%s' (pass_len=%u) | Broker=%s:%d (TLS=%d, QoS=%d, KeepAlive=%ds) | ChipID=%s\n",
      _cleanSsid.c_str(),
      static_cast<unsigned>(_cleanPass.length()),
      _cleanBrokerHost.c_str(),
      MQTT_BROKER_PORT,
      MQTT_USE_TLS,
      MQTT_QOS_LEVEL,
      MQTT_KEEPALIVE_SEC,
      _chipIdHex.c_str());

  _startWifiAttempt(/*isInitialBoot=*/true);
}

void MqttManager::tick() {
  _maintainWifi();
  if (isWifiConnected()) {
    _maintainNtp();
    _startOrRecoverMqttClient();
    if (_mqttConnected.load()) {
      _flushOfflinePackets();
    }
  }
}

void MqttManager::_maintainWifi() {
  if (isWifiConnected()) return;

  uint32_t now = millis();

  if (_wifiConnecting.load()) {
    // Allow up to WIFI_RECONNECT_MS (20s) for scan + WPA handshake + DHCP before aborting stuck attempt
    if (now - _lastWifiAttemptMs >= WIFI_RECONNECT_MS) {
      Serial.println("[Net] Wi-Fi connection attempt timed out (20s). Rotating RF profile...");
      _startWifiAttempt(/*isInitialBoot=*/false);
    }
    return;
  }

  // Driver is already IDLE after DISCONNECTED event -> wait 4s cooldown, then rotate to next RF profile
  if (now - _wifiDisconnectedAtMs.load() >= WIFI_RETRY_COOLDOWN_MS) {
    _startWifiAttempt(/*isInitialBoot=*/false);
  }
}

void MqttManager::_maintainNtp() {
  if (!_ntpConfigured) {
    configTime(0, 0, NTP_SERVER_1, NTP_SERVER_2);
    _ntpConfigured = true;
    Serial.println("[Net] Triggered NTP UTC time sync.");
  }
}

uint32_t MqttManager::getUnixEpoch() const {
  time_t now = 0;
  time(&now);
  if (now > 1700000000) {
    return static_cast<uint32_t>(now);
  }
  return 0;
}

void MqttManager::_startOrRecoverMqttClient() {
  uint32_t now = millis();
  if (now - _wifiGotIpMs.load() < 1500) {
    return;
  }

  if (_mqttStarted) {
    if (_mqttConnected.load()) return;

    if (_pendingMqttReconnectKick.load() || (now - _lastMqttKickMs >= 20000)) {
      _pendingMqttReconnectKick = false;
      _lastMqttKickMs = now;

      IPAddress brokerIp;
      if (WiFi.hostByName(_cleanBrokerHost.c_str(), brokerIp)) {
        // Warn clearly if campus/captive portal hijacked DNS to a private 10.x.x.x address!
        if (brokerIp[0] == 10) {
          Serial.printf(
              "[MQTT] WARNING: '%s' resolved to private IP %s! Your internet source is behind a Campus Firewall / Captive Portal blocking MQTT!\n",
              _cleanBrokerHost.c_str(),
              brokerIp.toString().c_str());
        } else {
          Serial.printf(
              "[MQTT] DNS OK (%s -> %s). Reconnecting MQTT...\n",
              _cleanBrokerHost.c_str(),
              brokerIp.toString().c_str());
        }
        esp_mqtt_client_reconnect(_mqttClient);
      } else {
        _configureFallbackDns();
        Serial.printf(
            "[MQTT] ERROR: DNS lookup failed for '%s'! Check Hotspot internet data / quota.\n",
            _cleanBrokerHost.c_str());
      }
    }
    return;
  }

  IPAddress resolvedIp;
  if (WiFi.hostByName(_cleanBrokerHost.c_str(), resolvedIp)) {
    if (resolvedIp[0] == 10) {
      Serial.printf(
          "[MQTT] WARNING: '%s' hijacked to private Campus IP %s (MQTT port 1883 will likely be blocked by campus firewall!)\n",
          _cleanBrokerHost.c_str(),
          resolvedIp.toString().c_str());
    } else {
      Serial.printf("[MQTT] DNS resolved '%s' -> %s (public internet OK!)\n",
                    _cleanBrokerHost.c_str(),
                    resolvedIp.toString().c_str());
    }
  } else if (now - _lastMqttKickMs < 5000) {
    return;
  } else {
    _lastMqttKickMs = now;
    _configureFallbackDns();
    Serial.printf(
        "[MQTT] WARNING: Initial DNS lookup for '%s' timed out (check Hotspot mobile data!). Trying anyway...\n",
        _cleanBrokerHost.c_str());
  }

  esp_mqtt_client_config_t cfg = {};

#if ESP_IDF_VERSION >= ESP_IDF_VERSION_VAL(5, 0, 0)
  cfg.broker.address.hostname  = _cleanBrokerHost.c_str();
  cfg.broker.address.port      = MQTT_BROKER_PORT;
  cfg.broker.address.transport = MQTT_USE_TLS ? MQTT_TRANSPORT_OVER_SSL : MQTT_TRANSPORT_OVER_TCP;

  #if MQTT_USE_TLS
    #if MQTT_TLS_INSECURE
      cfg.broker.verification.skip_cert_common_name_check = true;
    #else
      cfg.broker.verification.certificate = MQTT_ROOT_CA_PEM;
    #endif
  #endif

  cfg.credentials.client_id = _clientId.c_str();
  if (strlen(MQTT_USERNAME) > 0) {
    cfg.credentials.username                = MQTT_USERNAME;
    cfg.credentials.authentication.password = MQTT_PASSWORD;
  }

  cfg.session.last_will.topic   = _topicStatus.c_str();
  cfg.session.last_will.msg     = _lwtPayload.c_str();
  cfg.session.last_will.msg_len = static_cast<int>(_lwtPayload.length());
  cfg.session.last_will.qos     = MQTT_QOS_LEVEL;
  cfg.session.last_will.retain  = 1;
  cfg.session.keepalive         = MQTT_KEEPALIVE_SEC;
  cfg.session.protocol_ver      = MQTT_PROTOCOL_V_3_1_1;

  cfg.network.reconnect_timeout_ms = MQTT_RECONNECT_MS;
  cfg.network.timeout_ms           = MQTT_NET_TIMEOUT_MS;
  cfg.buffer.size                  = 1536;
  cfg.buffer.out_size              = 1536;
#else
  cfg.host         = _cleanBrokerHost.c_str();
  cfg.port         = MQTT_BROKER_PORT;
  cfg.transport    = MQTT_USE_TLS ? MQTT_TRANSPORT_OVER_SSL : MQTT_TRANSPORT_OVER_TCP;
  cfg.protocol_ver = MQTT_PROTOCOL_V_3_1_1;

  #if MQTT_USE_TLS
    #if MQTT_TLS_INSECURE
      cfg.skip_cert_common_name_check = true;
    #else
      cfg.cert_pem = MQTT_ROOT_CA_PEM;
    #endif
  #endif

  cfg.client_id = _clientId.c_str();
  if (strlen(MQTT_USERNAME) > 0) {
    cfg.username = MQTT_USERNAME;
    cfg.password = MQTT_PASSWORD;
  }

  cfg.lwt_topic   = _topicStatus.c_str();
  cfg.lwt_msg     = _lwtPayload.c_str();
  cfg.lwt_msg_len = static_cast<int>(_lwtPayload.length());
  cfg.lwt_qos     = MQTT_QOS_LEVEL;
  cfg.lwt_retain  = 1;
  cfg.keepalive   = MQTT_KEEPALIVE_SEC;

  cfg.reconnect_timeout_ms = MQTT_RECONNECT_MS;
  cfg.network_timeout_ms   = MQTT_NET_TIMEOUT_MS;
  cfg.buffer_size          = 1536;
  cfg.out_buffer_size      = 1536;
#endif

  _mqttClient = esp_mqtt_client_init(&cfg);
  if (_mqttClient == nullptr) {
    Serial.println("[MQTT] Failed initializing esp_mqtt_client!");
    return;
  }

  esp_mqtt_client_register_event(
      _mqttClient,
      MQTT_EVENT_ANY,
      &MqttManager::_mqttEventHandler,
      this);

  Serial.printf("[MQTT] Starting native QoS %d client -> %s:%d as %s (keep-alive=%ds, timeout=%ums)...\n",
                MQTT_QOS_LEVEL,
                _cleanBrokerHost.c_str(),
                MQTT_BROKER_PORT,
                _clientId.c_str(),
                MQTT_KEEPALIVE_SEC,
                static_cast<unsigned>(MQTT_NET_TIMEOUT_MS));

  if (esp_mqtt_client_start(_mqttClient) == ESP_OK) {
    _mqttStarted = true;
    _lastMqttKickMs = now;
  } else {
    Serial.println("[MQTT] esp_mqtt_client_start failed!");
  }
}

void MqttManager::_mqttEventHandler(
    void* handlerArgs,
    esp_event_base_t base,
    int32_t eventId,
    void* eventData) {
  (void)base;
  (void)eventId;
  if (handlerArgs != nullptr && eventData != nullptr) {
    static_cast<MqttManager*>(handlerArgs)->_onMqttEvent(
        static_cast<esp_mqtt_event_handle_t>(eventData));
  }
}

void MqttManager::_onMqttEvent(esp_mqtt_event_handle_t event) {
  switch (event->event_id) {
    case MQTT_EVENT_CONNECTED: {
      _mqttConnected = true;
      _mqttConnectedSinceMs = millis();
      Serial.printf(
          "[MQTT] CONNECTED to %s:%d! Subscribing %s (QoS %d) & publishing signed online status...\n",
          _cleanBrokerHost.c_str(),
          MQTT_BROKER_PORT,
          _topicCmd.c_str(),
          MQTT_QOS_LEVEL);
      esp_mqtt_client_subscribe(_mqttClient, _topicCmd.c_str(), MQTT_QOS_LEVEL);
      _publishOnlineStatus();
      break;
    }

    case MQTT_EVENT_DISCONNECTED: {
      bool wasConnected = _mqttConnected.load();
      _mqttConnected = false;
      if (wasConnected) {
        uint32_t dropNum = _mqttDisconnectCount.fetch_add(1) + 1;
        uint32_t aliveSec = (millis() - _mqttConnectedSinceMs.load()) / 1000;
        Serial.printf(
            "[MQTT] DISCONNECTED #%u after %lus online | Wi-Fi=%s (%d dBm) | uptime=%lus. Auto-reconnect in %ums...\n",
            static_cast<unsigned>(dropNum),
            static_cast<unsigned long>(aliveSec),
            isWifiConnected() ? "UP" : "DOWN",
            getWifiRssi(),
            static_cast<unsigned long>(millis() / 1000),
            static_cast<unsigned>(MQTT_RECONNECT_MS));
      } else {
        Serial.printf(
            "[MQTT] Connect attempt failed (Wi-Fi=%s, RSSI=%d dBm). Retrying in %ums...\n",
            isWifiConnected() ? "UP" : "DOWN",
            getWifiRssi(),
            static_cast<unsigned>(MQTT_RECONNECT_MS));
      }
      break;
    }

    case MQTT_EVENT_PUBLISHED: {
      _pubAckCount.fetch_add(1);
      break;
    }

    case MQTT_EVENT_DATA: {
      if (event->current_data_offset == 0 &&
          event->data != nullptr &&
          event->data_len > 0) {
        _handleIncomingCommand(event->data, event->data_len);
      }
      break;
    }

    case MQTT_EVENT_ERROR: {
      _logMqttError(event);
      break;
    }

    default:
      break;
  }
}

void MqttManager::_logMqttError(esp_mqtt_event_handle_t event) {
  esp_mqtt_error_codes_t* err = event->error_handle;
  if (err == nullptr) {
    Serial.println("[MQTT] ERROR: unknown (no error handle).");
    return;
  }

  if (err->error_type == MQTT_ERROR_TYPE_CONNECTION_REFUSED) {
    const char* why = "unknown";
    switch (err->connect_return_code) {
      case MQTT_CONNECTION_REFUSE_PROTOCOL:           why = "wrong MQTT protocol version"; break;
      case MQTT_CONNECTION_REFUSE_ID_REJECTED:        why = "client ID rejected"; break;
      case MQTT_CONNECTION_REFUSE_SERVER_UNAVAILABLE: why = "broker server unavailable"; break;
      case MQTT_CONNECTION_REFUSE_BAD_USERNAME:       why = "bad username"; break;
      case MQTT_CONNECTION_REFUSE_NOT_AUTHORIZED:     why = "not authorized (check username/password)"; break;
      default: break;
    }
    Serial.printf("[MQTT] ERROR: broker REFUSED connection (code=%d: %s)\n",
                  static_cast<int>(err->connect_return_code), why);
  } else if (err->error_type == MQTT_ERROR_TYPE_TCP_TRANSPORT) {
    int sockErr = err->esp_transport_sock_errno;
    const char* hint = "network transport error";
    if (sockErr == 113 || sockErr == 118) hint = "host unreachable (no internet route on Wi-Fi/Hotspot)";
    else if (sockErr == 104) hint = "connection reset by broker / firewall";
    else if (sockErr == 111) hint = "connection refused (port closed/blocked)";
    else if (sockErr == 110 || sockErr == 11 || sockErr == 119) hint = "TCP timeout (4G stall or Wi-Fi firewall blocking port 1883)";
    else if (sockErr == 0) hint = "DNS lookup failure or socket timeout (check Hotspot internet!)";
    Serial.printf("[MQTT] ERROR: TCP transport failed (errno=%d: %s, esp_err=0x%x)\n",
                  sockErr, hint, static_cast<unsigned>(err->esp_tls_last_esp_err));
  } else {
    Serial.printf("[MQTT] ERROR: error_type=%d\n", static_cast<int>(err->error_type));
  }
}

const char* MqttManager::_wifiReasonText(uint8_t reason) {
  switch (reason) {
    case 0:   return "none";
    case 1:   return "unspecified";
    case 2:   return "auth expired (RF reflection / WPA3-SAE mismatch — rotating RF profile)";
    case 3:   return "AP deauthenticated station";
    case 4:   return "inactivity timeout";
    case 6:   return "class2 frame from non-auth STA";
    case 7:   return "class3 frame from non-assoc STA";
    case 8:   return "station left AP";
    case 15:  return "4-way WPA handshake timeout (check password or WPA2 setting)";
    case 23:  return "802.1X auth failed";
    case 200: return "beacon timeout (weak signal or hotspot went to sleep)";
    case 201: return "SSID not found (check 2.4 GHz band & exact SSID name!)";
    case 202: return "authentication failed (check password or switch Hotspot security to WPA2)";
    case 203: return "association failed";
    case 204: return "handshake timeout (check password)";
    case 205: return "connection failed";
    default:  return "other Wi-Fi reason";
  }
}

void MqttManager::_publishOnlineStatus() {
  if (_mqttClient == nullptr) return;

  uint32_t seq = nextSequence();
  uint32_t ts  = getUnixEpoch();

  JsonDocument onDoc;
  IaqPacketHeader::attachStatusHeader(onDoc, DEVICE_ID, seq, "online", _chipIdHex);
  onDoc["device_id"] = DEVICE_ID;
  onDoc["status"]    = "online";
  onDoc["fw"]        = FIRMWARE_VERSION;
  if (ts > 0) onDoc["ts"] = ts;

  String onlinePayload;
  serializeJson(onDoc, onlinePayload);
  esp_mqtt_client_publish(
      _mqttClient,
      _topicStatus.c_str(),
      onlinePayload.c_str(),
      static_cast<int>(onlinePayload.length()),
      MQTT_QOS_LEVEL,
      /*retain=*/1);
}

bool MqttManager::publishTelemetryJson(const String& payloadJson) {
  if (isWifiConnected() && _mqttConnected.load() && _mqttClient != nullptr) {
    int msgId = esp_mqtt_client_publish(
        _mqttClient,
        _topicTelemetry.c_str(),
        payloadJson.c_str(),
        static_cast<int>(payloadJson.length()),
        MQTT_QOS_LEVEL,
        /*retain=*/0);
    if (msgId >= 0) {
      return true;
    }
  }

  // Only buffer genuinely valid, NTP-timestamped measurements into LittleFS offline storage.
  // Skipping pre-NTP boot / warm-up / unplugged-sensor packets prevents stale "Check Sensor"
  // history from flooding the live dashboard upon reconnect.
  if (getUnixEpoch() > 1700000000 && payloadJson.indexOf("\"valid\":true") >= 0) {
    _offlineBuf.push(payloadJson);
    Serial.printf("[MQTT] Offline -> buffered valid QoS1 packet (queued=%u)\n",
                  static_cast<unsigned>(_offlineBuf.count()));
  }
  return false;
}

void MqttManager::_flushOfflinePackets() {
  if (_offlineBuf.count() == 0 || !_mqttConnected.load() || _mqttClient == nullptr) return;

  uint32_t now = millis();
  if (now - _lastOfflineFlushMs < 1000) return;
  _lastOfflineFlushMs = now;

  int sent = 0;
  while (sent < 2) {
    String queuedJson;
    if (!_offlineBuf.popOldest(queuedJson)) break;

    // Discard any legacy invalid / pre-NTP packets left in LittleFS from earlier tests
    if (queuedJson.indexOf("\"valid\":false") >= 0) {
      continue;
    }

    int msgId = esp_mqtt_client_publish(
        _mqttClient,
        _topicTelemetry.c_str(),
        queuedJson.c_str(),
        static_cast<int>(queuedJson.length()),
        MQTT_QOS_LEVEL,
        /*retain=*/0);
    if (msgId >= 0) {
      sent++;
      Serial.printf("[MQTT] Flushed 1 buffered QoS1 packet (msg_id=%d, remaining=%u)\n",
                    msgId,
                    static_cast<unsigned>(_offlineBuf.count()));
    } else {
      _offlineBuf.push(queuedJson);
      break;
    }
  }
}

bool MqttManager::publishAlertEvent(const AlertEventMsg& ev) {
  if (!isWifiConnected() || !_mqttConnected.load() || _mqttClient == nullptr) return false;

  uint32_t seq = nextSequence();
  uint32_t ts  = (ev.epochTs > 0) ? ev.epochTs : getUnixEpoch();
  if (ts == 0) ts = millis() / 1000;
  const char* catLabel = iaqLevelToString(ev.newLevel);

  JsonDocument doc;
  IaqPacketHeader::attachAlertHeader(doc, DEVICE_ID, seq, ts, catLabel, _chipIdHex);
  doc["device_id"]     = DEVICE_ID;
  doc["ts"]            = ts;
  doc["category"]      = catLabel;
  doc["prev_category"] = iaqLevelToString(ev.prevLevel);

  JsonArray triggers = doc["triggers"].to<JsonArray>();
  if (ev.trigEco2) triggers.add("eco2_ppm");
  if (ev.trigTvoc) triggers.add("tvoc_ppb");
  if (ev.trigDust) triggers.add("dust_ugm3");
  if (ev.trigAqi)  triggers.add("aqi_uba");

  JsonObject vals = doc["values"].to<JsonObject>();
  vals["eco2_ppm"]  = serialized(String(ev.eco2Ppm, 1));
  vals["tvoc_ppb"]  = serialized(String(ev.tvocPpb, 1));
  vals["dust_ugm3"] = serialized(String(ev.dustUgm3, 2));
  vals["aqi_uba"]   = ev.aqiUba;

  String msgText = String("Status kualitas udara berubah ") +
                   iaqLevelToString(ev.prevLevel) + " -> " + catLabel;
  doc["message"] = msgText;

  String out;
  serializeJson(doc, out);
  int msgId = esp_mqtt_client_publish(
      _mqttClient,
      _topicAlert.c_str(),
      out.c_str(),
      static_cast<int>(out.length()),
      MQTT_QOS_LEVEL,
      /*retain=*/0);
  return msgId >= 0;
}

void MqttManager::_handleIncomingCommand(const char* payload, int length) {
  JsonDocument doc;
  DeserializationError err = deserializeJson(doc, payload, static_cast<size_t>(length));
  if (err) {
    Serial.printf("[MQTT] Invalid /cmd JSON ignored: %s\n", err.c_str());
    return;
  }

  const char* cmd = doc["cmd"] | "";
  if (strcmp(cmd, "set_thresholds") == 0) {
    ThresholdSettings next = _alertMgr.getThresholds();
    JsonVariant params = doc["thresholds"]["parameters"];
    if (params.isNull()) {
      params = doc["parameters"];
    }
    if (!params.isNull()) {
      next.eco2GoodMax = params["eco2_ppm"]["good_max"]     | next.eco2GoodMax;
      next.eco2ModMax  = params["eco2_ppm"]["moderate_max"] | next.eco2ModMax;
      next.tvocGoodMax = params["tvoc_ppb"]["good_max"]     | next.tvocGoodMax;
      next.tvocModMax  = params["tvoc_ppb"]["moderate_max"] | next.tvocModMax;
      next.dustGoodMax = params["dust_ugm3"]["good_max"]    | next.dustGoodMax;
      next.dustModMax  = params["dust_ugm3"]["moderate_max"]| next.dustModMax;
      _alertMgr.updateThresholds(next);
      Serial.printf(
          "[MQTT] Updated thresholds via /cmd! eCO2(%.0f/%.0f) TVOC(%.0f/%.0f) Dust(%.0f/%.0f)\n",
          next.eco2GoodMax, next.eco2ModMax,
          next.tvocGoodMax, next.tvocModMax,
          next.dustGoodMax, next.dustModMax);
    }
  } else if (strcmp(cmd, "calibrate_dust") == 0) {
    _calibrationRequested = true;
    Serial.println("[MQTT] Received remote dust baseline calibration request.");
  }
}

bool MqttManager::consumeCalibrationRequest() {
  if (_calibrationRequested.load()) {
    _calibrationRequested = false;
    return true;
  }
  return false;
}
