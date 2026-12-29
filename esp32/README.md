# Firmware ESP32-S3 FreeRTOS — Sistem Monitoring Kualitas Udara (`v2.0.0-mhz19c-dht11`)

Firmware sistem tertanam berbasis **ESP32-S3 + FreeRTOS (Arduino Framework / PlatformIO)** tanpa `delay()` pemblokir (*non-blocking deterministic architecture*), siap terhubung ke **Aplikasi Flutter (`Indeks Air Quality`)** dan **AI Worker Python (LightGBM)**.

---

## 1. Struktur Proyek PlatformIO

```text
esp32/
├── platformio.ini              # Konfigurasi board esp32_master (ESP32-S3) & esp32_classic (ESP32) + pustaka
├── .gitignore                  # Melindungi include/secrets.h agar kredensial tidak ter-commit
├── include/
│   ├── secrets.h.example       # Template kredensial Wi-Fi 2.4 GHz & Broker MQTT
│   ├── secrets.h               # File kredensial aktif (di-ignore Git; isi SSID & password di sini)
│   ├── config.h                # Pin GPIO, konstanta sensor, parameter FreeRTOS, & ambang batas IAQ
│   ├── iaq_types.h             # Struct data Queue (SensorSample, AlertEventMsg, ThresholdSettings)
│   ├── packet_header.h         # Generator header bertanda tangan IAQ-RTOS/1.1 (checksum FNV-1a + seq)
│   ├── sensor_driver.h         # Antarmuka driver MH-Z19C (UART1), DHT11 (GPIO 15), & Sharp GP2Y1010AU0F
│   ├── alert_manager.h         # Antarmuka logika histeresis + kontrol 3 LED non-blocking
│   ├── offline_buffer.h        # Antarmuka buffer offline RAM Ring + LittleFS
│   └── mqtt_manager.h          # Antarmuka Wi-Fi adaptif, NTP, esp_mqtt_client QoS 1, LWT, & /cmd
└── src/
    ├── sensor_driver.cpp       # Protokol raw 9-byte MH-Z19C, polling DHT11 >=2s, pulsa 320µs Sharp + NVS
    ├── alert_manager.cpp       # Histeresis anti-chatter, kedip warm-up, indikator LED lokal tanpa internet
    ├── offline_buffer.cpp      # Penyimpanan JSONL ke LittleFS saat offline & kirim ulang saat online
    ├── mqtt_manager.cpp        # Reconnect Wi-Fi/MQTT QoS 1, LWT signed status, & handler perintah /cmd
    └── main.cpp                # Inisialisasi Queue, Task Watchdog (20s), Task_Sensor, Task_Alert, Task_MQTT
```

---

## 2. Diagram Alur Task & Queue FreeRTOS

```text
┌─────────────────────────────────────────────────────────────────────────┐
│ Task_Sensor (Core 1, Prio 3, vTaskDelayUntil 1000 ms, Watchdog 20s)     │
│  1. Baca MH-Z19C via UART1 (9600 bps, raw 0xFF 0x01 0x86 ... 0x79)      │
│     + countdown warm-up 60 detik (`valid`: false selama warm-up)        │
│  2. Baca DHT11 di GPIO 15 (interval aman >= 2000 ms + guard !isnan)     │
│  3. Baca Sharp GP2Y1010AU0F (8x pulsa 320µs, sampling ADC di 280µs)     │
└───────────────────┬─────────────────────────────────┬───────────────────┘
                    │ gAlertQueue (depth 4)           │ gMqttSampleQueue (depth 16)
                    ▼                                 ▼
┌───────────────────────────────────────┐ ┌───────────────────────────────────────────┐
│ Task_Alert (Core 1, Prio 2, 20 Hz)    │ │ Task_MQTT (Core 0, Prio 2, Window 2 dtk)  │
│  • Evaluasi ambang + histeresis       │ │  • Agregasi 2 sampel (update tiap ~2s)    │
│  • Kontrol 3 LED (Hijau/Kuning/Merah) │ │  • Tanda tangan header IAQ-RTOS/1.1       │
│  • Kedip indikator saat warm-up       │ │  • Auto-reconnect Wi-Fi, NTP & MQTT QoS 1 │
│  • Tetap jalan 100% walau Wi-Fi mati  │ │  • Offline -> LittleFS; Online -> flush   │
└───────────────────┬───────────────────┘ └─────────────────────▲─────────────────────┘
                    │ gAlertPublishQueue (depth 8)              │
                    └───────────────────────────────────────────┘
```

---

## 3. Tabel Wiring & Pemetaan Pin GPIO

> **Catatan Penting ESP32-S3:** Pin **ADC1** yang aman dipakai bersamaan dengan Wi-Fi berada pada `GPIO 1` s.d. `GPIO 10`. Pin USB bawaan (`GPIO 19` & `GPIO 20`) dihindari agar Serial Monitor USB CDC tetap stabil.

| Modul / Komponen | Pin Modul | Sambungan Rangkaian Tambahan | Pin **ESP32-S3** *(Aktif)* | *(Ref. ESP32 Klasik)* |
|---|---|---|---|---|
| **Winsen MH-Z19C** | `Vin` / `VCC` | Catu daya **5V** (wajib 4.5–5.5V) | **`5V`** (`VBUS`) | `5V` |
| **Winsen MH-Z19C** | `GND` | Langsung ke `GND` bersama | **`GND`** | `GND` |
| **Winsen MH-Z19C** | `TX` | Silang ke **RX1** ESP32 | **`GPIO 8`** | `GPIO 16` |
| **Winsen MH-Z19C** | `RX` | Silang ke **TX1** ESP32 | **`GPIO 9`** | `GPIO 17` |
| **DHT11** | `VCC` / `+` | Catu daya **3.3V** (jangan 5V untuk keamanan pin ESP32-S3) | **`3V3`** | `3V3` |
| **DHT11** | `DATA` / `OUT` | Jalur data (tambah pull-up `10 kΩ` ke `3V3` jika DHT11 4-kaki tanpa modul) | **`GPIO 15`** | `GPIO 15` |
| **DHT11** | `GND` / `-` | Langsung ke `GND` bersama | **`GND`** | `GND` |
| **Sharp GP2Y1010AU0F** | `Pin 1 (V-LED)` | Lewat **Resistor `150 Ω`** ke `5V` + **Kapasitor `220 µF`** ke `GND` | **`5V` (via 150 Ω)** | `5V` (via 150 Ω) |
| **Sharp GP2Y1010AU0F** | `Pin 2 (LED-GND)` | Langsung ke `GND` | **`GND`** | `GND` |
| **Sharp GP2Y1010AU0F** | `Pin 3 (LED)` | Kontrol pulsa LED IR (aktif LOW, 320 µs) | **`GPIO 5`** | `GPIO 4` |
| **Sharp GP2Y1010AU0F** | `Pin 4 (S-GND)` | Langsung ke `GND` | **`GND`** | `GND` |
| **Sharp GP2Y1010AU0F** | `Pin 5 (Vo)` | **Voltage Divider `2× 10 kΩ`**: `Vo -> R1(10kΩ) -> GPIO 4` & `GPIO 4 -> R2(10kΩ) -> GND` | **`GPIO 4` (ADC1)** | `GPIO 34` (ADC1) |
| **Sharp GP2Y1010AU0F** | `Pin 6 (Vcc)` | Langsung ke rel `5V` (`VBUS`) | **`5V`** | `5V` |
| **LED Hijau (`Baik`)** | Anoda `(+)` | Seri resistor `220–330 Ω`, Katoda `(-)` ke `GND` | **`GPIO 16`** | `GPIO 26` |
| **LED Kuning (`Sedang`)** | Anoda `(+)` | Seri resistor `220–330 Ω`, Katoda `(-)` ke `GND` | **`GPIO 17`** | `GPIO 27` |
| **LED Merah (`Buruk`)** | Anoda `(+)` | Seri resistor `220–330 Ω`, Katoda `(-)` ke `GND` | **`GPIO 18`** | `GPIO 14` |

---

## 4. Prosedur Kalibrasi Baseline Udara Bersih (Sensor Debu Sharp)

Karena setiap unit Sharp GP2Y1010AU0F memiliki tegangan *offset* udara bersih ($V_{OC}$) yang sedikit berbeda (`0.40 V – 0.75 V`), lakukan kalibrasi satu kali agar tersimpan permanen di memori **NVS Flash** ESP32:

1. Tempatkan sensor di ruangan yang udaranya bersih/tenang dan biarkan menyala $\ge 2$ menit.
2. Buka **PlatformIO Serial Monitor** (`115200 baud`).
3. Ketik huruf **`C`** lalu tekan Enter *(atau kirim JSON `{"cmd":"calibrate_dust"}` ke topik `iaq_rido/esp32-01/cmd`)*.
4. Firmware mengambil **40 sampel pulsa optik**, menghitung rata-rata $V_{OC}$ udara bersih, dan menyimpannya ke **NVS Flash** (`[Sensor] Calibration saved to NVS! New Vo_clean = 0.xxx V`).

---

## 5. Cara Upload & Menghubungkan ke Aplikasi Flutter

1. Salin `include/secrets.h.example` menjadi `include/secrets.h`, lalu isi kredensial Wi-Fi **2.4 GHz** Anda:
   ```cpp
   #define WIFI_SSID     "Nama_WiFi_2.4GHz"
   #define WIFI_PASSWORD "Password_WiFi"
   #define DEVICE_ID     "esp32-01"
   ```
2. Compile & upload ke board ESP32-S3:
   ```powershell
   pio run -e esp32_master -t upload
   pio device monitor
   ```
   *(Gunakan `-e esp32_classic` jika memakai ESP-WROOM-32 standar).*
3. Buka aplikasi **Indeks Air Quality** di HP → masuk tab **Pengaturan** → pilih **`Alat ESP32 (esp32-01)`** → tekan **`Simpan & Hubungkan MQTT`**.
