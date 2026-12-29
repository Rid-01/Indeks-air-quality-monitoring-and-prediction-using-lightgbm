#pragma once

#include <Arduino.h>

// =============================================================================
// Firmware Metadata
// =============================================================================
#define FIRMWARE_VERSION                "2.0.0-mhz19c-dht11"
static constexpr int MQTT_QOS_LEVEL     = 1;              // Guaranteed delivery (QoS 1 with PUBACK)
static constexpr uint16_t MHZ19C_WARMUP_SEC = 60;         // 1-minute (60s) MH-Z19C preheat per Winsen MH-Z19C datasheet

// =============================================================================
// Hardware Pin Mapping (ESP32-S3)
// =============================================================================
#if CONFIG_IDF_TARGET_ESP32S3
  // 1. Winsen MH-Z19C NDIR CO2 Sensor via Hardware UART1 (no external library)
  #define PIN_MHZ19_RX                  8     // ESP32 RX1 <- MH-Z19C TX
  #define PIN_MHZ19_TX                  9     // ESP32 TX1 -> MH-Z19C RX

  // 2. DHT11 Temperature & Humidity Sensor
  #define PIN_DHT11                     15    // DHT11 DATA pin (min 2s read interval)

  // 3. Sharp GP2Y1010AU0F Optical Dust / PM2.5 Sensor (ADC1 on ESP32-S3 is GPIO 1..10)
  #define PIN_DUST_LED                  5     // Sharp GP2Y1010AU0F Pin 3 (LED IRED control, active LOW)
  #define PIN_DUST_ADC                  4     // Sharp GP2Y1010AU0F Pin 5 Vo via 2x10k divider (ADC1_CH3)

  // Local Alert LED Indicators (contiguous safe header pins on ESP32-S3, avoiding USB GPIO19/20)
  #define PIN_LED_GREEN                 16    // IAQ Baik indicator
  #define PIN_LED_YELLOW                17    // IAQ Sedang indicator
  #define PIN_LED_RED                   18    // IAQ Buruk indicator
#else
  // Classic ESP32 (ESP-WROOM-32 DevKitC V4) fallback pin mapping
  #define PIN_MHZ19_RX                  16
  #define PIN_MHZ19_TX                  17
  #define PIN_DHT11                     15
  #define PIN_DUST_LED                  4
  #define PIN_DUST_ADC                  34
  #define PIN_LED_GREEN                 26
  #define PIN_LED_YELLOW                27
  #define PIN_LED_RED                   14
#endif

// =============================================================================
// MH-Z19C UART1, DHT11, & Sharp GP2Y1010AU0F Sensor Constants
// =============================================================================
static constexpr uint32_t MHZ19_BAUDRATE        = 9600;
static constexpr uint32_t MHZ19_TIMEOUT_MS      = 120;
static constexpr uint32_t DHT11_MIN_INTERVAL_MS = 2000;   // DHT11 hardware requires >= 2s between reads

// Voltage divider: R1 = 10 kOhm, R2 = 10 kOhm -> Vo_sensor = V_adc * 2.0
static constexpr float DUST_R1_KOHM             = 10.0f;
static constexpr float DUST_R2_KOHM             = 10.0f;
static constexpr float DUST_DIVIDER_RATIO       = (DUST_R1_KOHM + DUST_R2_KOHM) / DUST_R2_KOHM;

// Sharp GP2Y1010AU0F datasheet pulse timing:
// Total LED pulse = 320 us, ADC sampling point = 280 us after LED turn-on, cycle = 10 ms
static constexpr uint32_t DUST_SAMPLE_DELAY_US  = 280;
static constexpr uint32_t DUST_PULSE_HOLD_US    = 40;     // 280 + 40 = 320 us total pulse
static constexpr uint32_t DUST_CYCLE_PERIOD_MS  = 10;     // 10 ms period per optical pulse
static constexpr int      DUST_MULTI_SAMPLES    = 8;      // 8 samples averaged per 1-second cycle

// Default clean-air baseline voltage Vo (Volts) & sensitivity (0.5V per 100 ug/m3 => 200 ug/m3 per Volt)
static constexpr float DUST_DEFAULT_VOC_CLEAN_V = 0.60f;
static constexpr float DUST_SENSITIVITY_UGM3_V  = 200.0f;

// =============================================================================
// FreeRTOS Task Timing, Cores, Priorities, Stack Sizes & Watchdog
// =============================================================================
static constexpr uint32_t SENSOR_PERIOD_MS             = 1000;  // Task_Sensor acquisition every 1s
static constexpr uint32_t MQTT_PUBLISH_WINDOW_SAMPLES  = 2;     // Aggregate 2 samples => fast ~2s live app updates
static constexpr uint32_t WIFI_RECONNECT_MS            = 20000;
static constexpr uint32_t MQTT_RECONNECT_MS            = 5000;
static constexpr uint32_t MQTT_NET_TIMEOUT_MS          = 15000;
static constexpr int      MQTT_KEEPALIVE_SEC           = 60;
static constexpr uint32_t TASK_WDT_TIMEOUT_SEC         = 20;

static constexpr BaseType_t CORE_SENSOR_TASK    = 1;
static constexpr BaseType_t CORE_ALERT_TASK     = 1;
static constexpr BaseType_t CORE_MQTT_TASK      = 0;      // Run alongside Wi-Fi/LWIP stack on Core 0

static constexpr UBaseType_t PRIO_SENSOR_TASK   = 3;
static constexpr UBaseType_t PRIO_ALERT_TASK    = 2;
static constexpr UBaseType_t PRIO_MQTT_TASK     = 2;

static constexpr uint32_t STACK_SENSOR_TASK     = 4096;
static constexpr uint32_t STACK_ALERT_TASK      = 4096;
static constexpr uint32_t STACK_MQTT_TASK       = 8192;

// =============================================================================
// Default Internal IAQ Thresholds & Hysteresis Margins (4-Feature Active Schema)
// =============================================================================
static constexpr float DEFAULT_ECO2_GOOD_MAX    = 1000.0f;
static constexpr float DEFAULT_ECO2_MOD_MAX     = 1500.0f;
static constexpr float DEFAULT_ECO2_HYST        = 50.0f;

static constexpr float DEFAULT_DUST_GOOD_MAX    = 35.0f;
static constexpr float DEFAULT_DUST_MOD_MAX     = 75.0f;
static constexpr float DEFAULT_DUST_HYST        = 3.0f;

// =============================================================================
// NTP & Offline Buffer Limits
// =============================================================================
#define NTP_SERVER_1                    "pool.ntp.org"
#define NTP_SERVER_2                    "time.google.com"
static constexpr size_t OFFLINE_RAM_RING_CAP    = 32;
static constexpr size_t OFFLINE_FS_MAX_LINES    = 180;
#define OFFLINE_FS_PATH                 "/offline_telemetry.jsonl"
