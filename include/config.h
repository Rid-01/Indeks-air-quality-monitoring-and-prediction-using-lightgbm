#pragma once

#include <Arduino.h>

// =============================================================================
// Firmware Metadata
// =============================================================================
#define FIRMWARE_VERSION                "1.2.0-rtos-fast"
static constexpr int MQTT_QOS_LEVEL     = 1;              // Guaranteed delivery (QoS 1 with PUBACK)
static constexpr uint16_t ENS160_WARMUP_SEC = 180;        // 3-minute (180s) ENS160 heater warm-up countdown

// =============================================================================
// Hardware Pin Mapping (ESP32-S3 )
// =============================================================================

  // ESP32-S3 hardware note:
  
  // (ADC1 on ESP32-S3 is GPIO 1..10). These pins match your tested ESP32-S3 setup:
  #define PIN_I2C_SDA                   8     // ENS160 + AHT21 SDA
  #define PIN_I2C_SCL                   9     // ENS160 + AHT21 SCL
  #define PIN_DUST_LED                  5     // Sharp GP2Y1010AU0F Pin 3 (LED IRED control, active LOW)
  #define PIN_DUST_ADC                  4     // Sharp GP2Y1010AU0F Pin 5 Vo via 2x10k divider (ADC1_CH3)

  // Local Alert Actuators (contiguous safe header pins on ESP32-S3, avoiding USB GPIO19/20 & PSRAM)
  #define PIN_BUZZER                    15    // Active buzzer (HIGH = ON)
  #define PIN_LED_GREEN                 16    // IAQ Baik indicator
  #define PIN_LED_YELLOW                17    // IAQ Sedang indicator
  #define PIN_LED_RED                   18    // IAQ Buruk indicator


// =============================================================================
// I2C & Sharp GP2Y1010AU0F Optical Dust Sensor Constants
// =============================================================================
#define ENS160_I2C_ADDR_PRIMARY         0x53
#define ENS160_I2C_ADDR_FALLBACK        0x52

// Voltage divider: R1 = 10 kOhm, R2 = 10 kOhm -> Vo_sensor = V_adc * 2.0
static constexpr float DUST_R1_KOHM             = 10.0f;
static constexpr float DUST_R2_KOHM             = 10.0f;
static constexpr float DUST_DIVIDER_RATIO       = (DUST_R1_KOHM + DUST_R2_KOHM) / DUST_R2_KOHM;

// Sharp GP2Y1010AU0F datasheet pulse timing:
// Total LED pulse = 320 us, ADC sampling point = 280 us after LED turn-on, cycle = 10 ms
static constexpr uint32_t DUST_SAMPLE_DELAY_US  = 280;
static constexpr uint32_t DUST_PULSE_HOLD_US    = 40;   // 280 + 40 = 320 us total pulse
static constexpr uint32_t DUST_CYCLE_PERIOD_MS  = 10;   // 10 ms period per optical pulse
static constexpr int      DUST_MULTI_SAMPLES    = 8;    // 8 samples averaged per 1-second cycle

// Default clean-air baseline voltage Vo (Volts) & sensitivity (0.5V per 100 ug/m3 => 200 ug/m3 per Volt)
static constexpr float DUST_DEFAULT_VOC_CLEAN_V = 0.60f;
static constexpr float DUST_SENSITIVITY_UGM3_V  = 200.0f;

// =============================================================================
// FreeRTOS Task Timing, Cores, Priorities, Stack Sizes & Watchdog
// =============================================================================
static constexpr uint32_t SENSOR_PERIOD_MS      = 1000;   // Task_Sensor acquisition every 1s
static constexpr uint32_t MQTT_PUBLISH_WINDOW_SAMPLES = 2; // Aggregate 2 samples => fast ~2s live app updates
static constexpr uint32_t WIFI_RECONNECT_MS     = 20000;  // 20s full window so WPA2/WPA3 + Hotspot DHCP never get interrupted
static constexpr uint32_t MQTT_RECONNECT_MS     = 5000;
static constexpr uint32_t MQTT_NET_TIMEOUT_MS   = 15000;  // 15s TCP/CONNACK timeout for 4G cellular latency to global brokers
// MQTT keep-alive: broker declares the device dead (publishes LWT "offline") after ~1.5x this
// value without traffic. 60 s tolerates short 4G/hotspot stalls without false "offline" events.
static constexpr int      MQTT_KEEPALIVE_SEC    = 60;
static constexpr uint32_t TASK_WDT_TIMEOUT_SEC  = 20;     // Hardware Task Watchdog timeout

static constexpr BaseType_t CORE_SENSOR_TASK    = 1;
static constexpr BaseType_t CORE_ALERT_TASK     = 1;
static constexpr BaseType_t CORE_MQTT_TASK      = 0;      // Run alongside Wi-Fi/LWIP stack on Core 0

static constexpr UBaseType_t PRIO_SENSOR_TASK   = 3;
static constexpr UBaseType_t PRIO_ALERT_TASK    = 2;
static constexpr UBaseType_t PRIO_MQTT_TASK     = 2;

static constexpr uint32_t STACK_SENSOR_TASK     = 4096;
static constexpr uint32_t STACK_ALERT_TASK      = 4096;
static constexpr uint32_t STACK_MQTT_TASK       = 8192;   // Larger stack for TLS + ArduinoJson + LittleFS

// =============================================================================
// Default Internal IAQ Thresholds & Hysteresis Margins
// =============================================================================
static constexpr float DEFAULT_ECO2_GOOD_MAX    = 1000.0f;
static constexpr float DEFAULT_ECO2_MOD_MAX     = 1500.0f;
static constexpr float DEFAULT_ECO2_HYST        = 50.0f;

static constexpr float DEFAULT_TVOC_GOOD_MAX    = 220.0f;
static constexpr float DEFAULT_TVOC_MOD_MAX     = 660.0f;
static constexpr float DEFAULT_TVOC_HYST        = 20.0f;

static constexpr float DEFAULT_DUST_GOOD_MAX    = 35.0f;
static constexpr float DEFAULT_DUST_MOD_MAX     = 75.0f;
static constexpr float DEFAULT_DUST_HYST        = 3.0f;

static constexpr uint8_t DEFAULT_AQI_GOOD_MAX   = 2;
static constexpr uint8_t DEFAULT_AQI_MOD_MAX    = 3;

// =============================================================================
// NTP & Offline Buffer Limits
// =============================================================================
#define NTP_SERVER_1                    "pool.ntp.org"
#define NTP_SERVER_2                    "time.google.com"
static constexpr size_t OFFLINE_RAM_RING_CAP    = 32;     // Fast RAM fallback buffer
static constexpr size_t OFFLINE_FS_MAX_LINES    = 180;    // Max JSON lines stored in LittleFS (~15 min @ 5s)
#define OFFLINE_FS_PATH                 "/offline_telemetry.jsonl"
