#include <Arduino.h>
#include <ArduinoJson.h>
#include <algorithm>
#include <esp_idf_version.h>
#include <esp_task_wdt.h>
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include <freertos/semphr.h>
#include <freertos/task.h>

#include "alert_manager.h"
#include "config.h"
#include "iaq_types.h"
#include "mqtt_manager.h"
#include "offline_buffer.h"
#include "packet_header.h"
#include "secrets.h"
#include "sensor_driver.h"

static SemaphoreHandle_t gI2cMutex           = nullptr;
static QueueHandle_t     gAlertQueue         = nullptr;
static QueueHandle_t     gMqttSampleQueue    = nullptr;
static QueueHandle_t     gAlertPublishQueue  = nullptr;

static SensorDriver*     gSensorDriver       = nullptr;
static AlertManager      gAlertManager;
static OfflineBuffer     gOfflineBuffer;
static MqttManager       gMqttManager(gAlertManager, gOfflineBuffer);

static float computeMean(const float* values, size_t count) {
  if (count == 0) return 0.0f;
  float sum = 0.0f;
  for (size_t i = 0; i < count; ++i) {
    sum += values[i];
  }
  return sum / static_cast<float>(count);
}

static void registerCurrentTaskWithWatchdog() {
  esp_task_wdt_add(nullptr);
}

// =============================================================================
// TASK 1: Task_Sensor (Core 1, Priority 3 — Deterministic 1 Hz Acquisition)
// =============================================================================
static void Task_Sensor(void* pvParameters) {
  (void)pvParameters;
  registerCurrentTaskWithWatchdog();

  TickType_t lastWakeTick = xTaskGetTickCount();

  for (;;) {
    esp_task_wdt_reset();

    while (Serial.available() > 0) {
      char ch = static_cast<char>(Serial.read());
      if (ch == 'c' || ch == 'C') {
        gSensorDriver->calibrateCleanAirBaseline(40);
      } else if (ch == 's' || ch == 'S') {
        Serial.printf(
            "[Diag] Heap=%u B | WiFi=%s (%d dBm, drops=%u) | MQTT=%s (drops=%u, QoS1 PUBACKs=%u) | OfflineBuf=%u | Vo_clean=%.3f V\n",
            ESP.getFreeHeap(),
            gMqttManager.isWifiConnected() ? "UP" : "DOWN",
            gMqttManager.getWifiRssi(),
            static_cast<unsigned>(gMqttManager.getWifiDisconnectCount()),
            gMqttManager.isMqttConnected() ? "UP" : "DOWN",
            static_cast<unsigned>(gMqttManager.getMqttDisconnectCount()),
            static_cast<unsigned>(gMqttManager.getPubAckCount()),
            static_cast<unsigned>(gOfflineBuffer.count()),
            gSensorDriver->getCleanAirBaseline());
      }
    }

    if (gMqttManager.consumeCalibrationRequest()) {
      gSensorDriver->calibrateCleanAirBaseline(40);
    }

    SensorSample sample = gSensorDriver->readSample(gMqttManager.getUnixEpoch());

    if (xQueueSend(gAlertQueue, &sample, 0) != pdTRUE) {
      SensorSample dropped;
      xQueueReceive(gAlertQueue, &dropped, 0);
      xQueueSend(gAlertQueue, &sample, 0);
    }

    if (xQueueSend(gMqttSampleQueue, &sample, 0) != pdTRUE) {
      SensorSample dropped;
      xQueueReceive(gMqttSampleQueue, &dropped, 0);
      xQueueSend(gMqttSampleQueue, &sample, 0);
    }

    // Print clear per-sensor status so disconnected wires immediately show NO DATA
    char ensBuf[44];
    char ahtBuf[36];
    char dustBuf[56];

    if (sample.ensOk) {
      snprintf(ensBuf, sizeof(ensBuf), "eCO2=%4.0fppm TVOC=%4.0fppb AQI=%u",
               sample.eco2Ppm, sample.tvocPpb, sample.aqiUba);
    } else {
      snprintf(ensBuf, sizeof(ensBuf), "ENS160=NO DATA(check sensor)");
    }

    if (sample.ahtOk) {
      snprintf(ahtBuf, sizeof(ahtBuf), "T=%.1fC RH=%.1f%%", sample.tempC, sample.rh);
    } else {
      snprintf(ahtBuf, sizeof(ahtBuf), "AHT21=NO DATA(check sensor)");
    }

    if (sample.dustOk) {
      snprintf(dustBuf, sizeof(dustBuf), "Dust=%5.1fug/m3(Vo=%.2fV/%umV)",
               sample.dustUgm3,
               sample.dustRawVo,
               static_cast<unsigned>(gSensorDriver->getLastDustAdcMv()));
    } else {
      snprintf(dustBuf, sizeof(dustBuf), "Dust=NO DATA(Vo=%.2fV/%umV, check 5V/pin)",
               sample.dustRawVo,
               static_cast<unsigned>(gSensorDriver->getLastDustAdcMv()));
    }

    char validTag[22];
    if (!sample.valid && sample.ensOk && sample.warmupRemainingSec > 0) {
      snprintf(validTag, sizeof(validTag), "WARMUP(%3us)",
               static_cast<unsigned>(sample.warmupRemainingSec));
    } else {
      snprintf(validTag, sizeof(validTag), "valid=%s",
               sample.valid ? "true " : "false");
    }

    Serial.printf("[1Hz] %s | %s | %s | %s\n",
                  validTag,
                  ensBuf,
                  dustBuf,
                  ahtBuf);

    vTaskDelayUntil(&lastWakeTick, pdMS_TO_TICKS(SENSOR_PERIOD_MS));
  }
}

// =============================================================================
// TASK 2: Task_Alert (Core 1, Priority 2 — Local Hysteresis, LEDs & Buzzer)
// =============================================================================
static void Task_Alert(void* pvParameters) {
  (void)pvParameters;
  registerCurrentTaskWithWatchdog();

  SensorSample sample{};
  AlertEventMsg alertEv{};

  for (;;) {
    esp_task_wdt_reset();

    if (xQueueReceive(gAlertQueue, &sample, pdMS_TO_TICKS(50)) == pdTRUE) {
      if (gAlertManager.evaluateSample(sample, alertEv)) {
        Serial.printf("[Alert] IAQ Transition: %s -> %s\n",
                      iaqLevelToString(alertEv.prevLevel),
                      iaqLevelToString(alertEv.newLevel));
        xQueueSend(gAlertPublishQueue, &alertEv, 0);
      }
    }

    gAlertManager.tickActuators();
  }
}

// =============================================================================
// TASK 3: Task_MQTT (Core 0, Priority 2 — Median Window, Wi-Fi/MQTT & LittleFS)
// =============================================================================
static void Task_MQTT(void* pvParameters) {
  (void)pvParameters;
  registerCurrentTaskWithWatchdog();

  float bufTemp[MQTT_PUBLISH_WINDOW_SAMPLES];
  float bufRh[MQTT_PUBLISH_WINDOW_SAMPLES];
  float bufEco2[MQTT_PUBLISH_WINDOW_SAMPLES];
  float bufTvoc[MQTT_PUBLISH_WINDOW_SAMPLES];
  float bufDust[MQTT_PUBLISH_WINDOW_SAMPLES];

  size_t cntAht   = 0;
  size_t cntEns   = 0;
  size_t cntDust  = 0;
  size_t cntValid = 0;
  uint8_t maxAqi  = 1;
  uint16_t latestWarmupRem = 0;
  size_t collected = 0;

  SensorSample incoming{};
  AlertEventMsg alertMsg{};

  for (;;) {
    esp_task_wdt_reset();
    gMqttManager.tick();

    while (xQueueReceive(gAlertPublishQueue, &alertMsg, 0) == pdTRUE) {
      gMqttManager.publishAlertEvent(alertMsg);
    }

    while (xQueueReceive(gMqttSampleQueue, &incoming, pdMS_TO_TICKS(50)) == pdTRUE) {
      if (incoming.ahtOk) {
        bufTemp[cntAht] = incoming.tempC;
        bufRh[cntAht]   = incoming.rh;
        cntAht++;
      }
      if (incoming.ensOk) {
        bufEco2[cntEns] = incoming.eco2Ppm;
        bufTvoc[cntEns] = incoming.tvocPpb;
        if (incoming.aqiUba > maxAqi) maxAqi = incoming.aqiUba;
        latestWarmupRem = incoming.warmupRemainingSec;
        cntEns++;
      }
      if (incoming.dustOk) {
        bufDust[cntDust] = incoming.dustUgm3;
        cntDust++;
      }
      if (incoming.valid) cntValid++;
      collected++;

      if (collected >= MQTT_PUBLISH_WINDOW_SAMPLES) {
        // Tolerate momentary 1-sample glitch within the fast 2-second window
        bool ahtOk  = (cntAht  > 0);
        bool ensOk  = (cntEns  > 0);
        bool dustOk = (cntDust > 0);
        bool windowValid = (cntValid > 0) && (latestWarmupRem == 0) && ahtOk && ensOk && dustOk;

        uint32_t epoch = gMqttManager.getUnixEpoch();
        uint32_t pktTs = (epoch > 0) ? epoch : (millis() / 1000);
        uint32_t pktSeq = gMqttManager.nextSequence();

        JsonDocument doc;
        IaqPacketHeader::attachTelemetryHeader(
            doc,
            DEVICE_ID,
            pktSeq,
            pktTs,
            windowValid,
            ensOk,
            ahtOk,
            dustOk,
            gMqttManager.getChipIdHex());
        doc["device_id"]      = DEVICE_ID;
        doc["ts"]             = pktTs;
        doc["fw"]             = FIRMWARE_VERSION;
        doc["valid"]          = windowValid;
        doc["warmup_rem_s"]   = ensOk ? latestWarmupRem : 0;
        doc["warmup_total_s"] = ENS160_WARMUP_SEC;

        // Explicit per-sensor health object so Flutter displays "No data, check the sensor"
        JsonObject sOk = doc["sensor_ok"].to<JsonObject>();
        sOk["ens160"] = ensOk;
        sOk["aht21"]  = ahtOk;
        sOk["dust"]   = dustOk;

        if (ahtOk) {
          doc["temp_c"] = serialized(String(computeMean(bufTemp, cntAht), 2));
          doc["rh"]     = serialized(String(computeMean(bufRh, cntAht), 2));
        } else {
          doc["temp_c"] = nullptr;
          doc["rh"]     = nullptr;
        }

        if (ensOk) {
          doc["eco2_ppm"] = serialized(String(computeMean(bufEco2, cntEns), 1));
          doc["tvoc_ppb"] = serialized(String(computeMean(bufTvoc, cntEns), 1));
          doc["aqi_uba"]  = maxAqi;
        } else {
          doc["eco2_ppm"] = nullptr;
          doc["tvoc_ppb"] = nullptr;
          doc["aqi_uba"]  = nullptr;
        }

        if (dustOk) {
          doc["dust_ugm3"] = serialized(String(computeMean(bufDust, cntDust), 2));
        } else {
          doc["dust_ugm3"] = nullptr;
        }

        doc["wifi_rssi"] = gMqttManager.getWifiRssi();

        String payload;
        serializeJson(doc, payload);
        gMqttManager.publishTelemetryJson(payload);

        collected       = 0;
        cntAht          = 0;
        cntEns          = 0;
        cntDust         = 0;
        cntValid        = 0;
        maxAqi          = 1;
        latestWarmupRem = 0;
      }
    }
  }
}

void setup() {
  Serial.begin(115200);
  uint32_t t0 = millis();
  while (!Serial && (millis() - t0 < 1500)) {
    vTaskDelay(pdMS_TO_TICKS(20));
  }

  Serial.println("\n=======================================================");
  Serial.printf(" IAQ FreeRTOS Node (%s) | Device: %s\n", FIRMWARE_VERSION, DEVICE_ID);
  Serial.println(" Commands: [C] Calibrate Dust Clean-Air | [S] Status");
  Serial.println("=======================================================");

  gI2cMutex          = xSemaphoreCreateMutex();
  gAlertQueue        = xQueueCreate(4,  sizeof(SensorSample));
  gMqttSampleQueue   = xQueueCreate(16, sizeof(SensorSample));
  gAlertPublishQueue = xQueueCreate(8,  sizeof(AlertEventMsg));

  if (!gI2cMutex || !gAlertQueue || !gMqttSampleQueue || !gAlertPublishQueue) {
    Serial.println("[FATAL] Failed allocating FreeRTOS primitives!");
    ESP.restart();
  }

  gSensorDriver = new SensorDriver(gI2cMutex);
  gSensorDriver->begin();
  gAlertManager.begin();
  gOfflineBuffer.begin();
  gMqttManager.begin();

#if ESP_IDF_VERSION >= ESP_IDF_VERSION_VAL(5, 0, 0)
  esp_task_wdt_config_t twdtCfg = {
      .timeout_ms     = TASK_WDT_TIMEOUT_SEC * 1000,
      .idle_core_mask = 0,
      .trigger_panic  = true,
  };
  esp_task_wdt_reconfigure(&twdtCfg);
#else
  esp_task_wdt_init(TASK_WDT_TIMEOUT_SEC, true);
#endif

  xTaskCreatePinnedToCore(
      Task_Sensor, "Task_Sensor", STACK_SENSOR_TASK,
      nullptr, PRIO_SENSOR_TASK, nullptr, CORE_SENSOR_TASK);

  xTaskCreatePinnedToCore(
      Task_Alert, "Task_Alert", STACK_ALERT_TASK,
      nullptr, PRIO_ALERT_TASK, nullptr, CORE_ALERT_TASK);

  xTaskCreatePinnedToCore(
      Task_MQTT, "Task_MQTT", STACK_MQTT_TASK,
      nullptr, PRIO_MQTT_TASK, nullptr, CORE_MQTT_TASK);

  Serial.println("[RTOS] Spawned Task_Sensor(Core1), Task_Alert(Core1), Task_MQTT(Core0).");
}

void loop() {
  vTaskDelay(pdMS_TO_TICKS(2000));
}
