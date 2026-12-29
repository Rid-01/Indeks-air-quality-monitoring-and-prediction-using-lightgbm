# Firmware ESP32-S3 FreeRTOS — Sistem Monitoring Kualitas Udara (Tahap A)

Firmware sistem tertanam berbasis **ESP32-S3 + FreeRTOS (Arduino Framework / PlatformIO)** tanpa `delay()` pemblokir (*non-blocking deterministic architecture*), siap terhubung ke **Aplikasi Flutter** dan **AI Worker Python**.

---

## 1. Struktur Proyek PlatformIO

```text
E:\Master_ESP32\
├── platformio.ini              # Konfigurasi board ESP32-S3 (dan profil opsional ESP32 klasik) + pustaka
├── .gitignore                  # Melindungi include/secrets.h agar password tidak ter-commit
├── include/
│   ├── secrets.h.example       # Template kredensial Wi-Fi/Hotspot & Broker MQTT
│   ├── secrets.h               # File kredensial aktif (isi nama Hotspot & password Anda di sini!)
│   ├── config.h                # Pin GPIO, konstanta pembagi tegangan 2x10kΩ, parameter FreeRTOS & ambang
│   ├── iaq_types.h             # Struct data Queue (SensorSample, AlertEventMsg, ThresholdSettings)
│   ├── sensor_driver.h         # Antarmuka driver ENS160 + AHT21 (I2C Mutex) + Sharp GP2Y1010AU0F
│   ├── alert_manager.h         # Antarmuka logika histeresis + kontrol LED & Buzzer non-blocking
│   ├── offline_buffer.h        # Antarmuka buffer offline LittleFS + RAM Ring Buffer
│   └── mqtt_manager.h          # Antarmuka Wi-Fi, NTP, MQTT (Publik 1883 & TLS 8883), LWT, dan /cmd
└── src/
    ├── sensor_driver.cpp       # Pulsa LED 320µs (sampling 280µs), kompensasi suhu/RH, kalibrasi NVS
    ├── alert_manager.cpp       # Histeresis anti-chatter, kedip warm-up, alarm lokal tetap jalan tanpa internet
    ├── offline_buffer.cpp      # Penyimpanan JSON ke flash LittleFS saat offline & kirim ulang saat online
    ├── mqtt_manager.cpp        # Reconnect otomatis, LWT status retained, listener update ambang /cmd
    └── main.cpp                # Inisialisasi Mutex, Queue, Task Watchdog, Task_Sensor, Task_Alert, Task_MQTT
```

---

## 2. Diagram Alur Task, Queue, & Mutex FreeRTOS

```text
                       ┌──────────────────────┐
                       │   Mutex: gI2cMutex   │ (Melindungi Bus I2C Wire)
                       └──────────┬───────────┘
                                  ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ Task_Sensor (Core 1, Prio 3, vTaskDelayUntil 1000 ms, Watchdog Aktif)   │
│  1. Baca Suhu & RH AHT21 -> kirim kompensasi ke ENS160                  │
│  2. Baca eCO2, TVOC, AQI-UBA & cek register warm-up (`valid`: true/false)│
│  3. Sampling debu Sharp GP2Y1010AU0F (8x pulsa 320µs, sampling di 280µs)│
└───────────────────┬─────────────────────────────────┬───────────────────┘
                    │ gAlertQueue (depth 4)           │ gMqttSampleQueue (depth 16)
                    ▼                                 ▼
┌───────────────────────────────────────┐ ┌───────────────────────────────────────────┐
│ Task_Alert (Core 1, Prio 2, 20 Hz)    │ │ Task_MQTT (Core 0, Prio 2, Window 5 dtk)  │
│  • Evaluasi ambang + histeresis       │ │  • Hitung MEDIAN dari 5 sampel (tiap 5s)  │
│  • Kontrol LED Hijau/Kuning/Merah     │ │  • Auto-reconnect Wi-Fi, NTP & MQTT       │
│  • Pola bunyi Buzzer non-blocking     │ │  • Jika offline -> simpan ke LittleFS     │
│  • Tetap jalan 100% walau Wi-Fi mati! │ │  • Jika online  -> kirim JSON + flush FS  │
└───────────────────┬───────────────────┘ └─────────────────────▲─────────────────────┘
                    │ gAlertPublishQueue (depth 8)              │
                    └───────────────────────────────────────────┘
```

---

## 3. Tabel Wiring & Komponen (Khusus Board ESP32-S3 Anda)

> **Catatan Penting Perbedaan Pin ESP32-S3 vs Gambar ESP32 Klasik:**
> Pada silikon chip **ESP32-S3**, nomor **`GPIO 22` memang tidak ada secara fisik**, dan **`GPIO 34` tidak memiliki fitur analog ADC** (ADC1 pada ESP32-S3 yang aman dipakai bersamaan dengan Wi-Fi hanya berada di **`GPIO 1` s.d. `GPIO 10`**). Oleh karena itu, seluruh rangkaian komponen luar (`2× 10 kΩ`, `150 Ω`, `220 µF` pada catu `5V`) tetap **100% sama persis dengan gambar skema Anda**, dengan pemetaan pin ke header **ESP32-S3** sebagai berikut:

| Modul / Komponen | Pin Modul | Sambungan Rangkaian Tambahan | Pin **ESP32-S3** *(Aktif)* | *(Ref. ESP32 Klasik)* |
|---|---|---|---|---|
| **ENS160 + AHT21** | `VIN` | Langsung ke rel `3.3V` | **`3V3`** | `3V3` |
| **ENS160 + AHT21** | `GND` | Langsung ke `GND` bersama | **`GND`** | `GND` |
| **ENS160 + AHT21** | `SDA` | Jalur data I2C | **`GPIO 8`** | `GPIO 21` |
| **ENS160 + AHT21** | `SCL` | Jalur clock I2C | **`GPIO 9`** | `GPIO 22` |
| **Sharp GP2Y1010AU0F** | `Pin 1 (V-LED)` | Lewat **Resistor `150 Ω`** ke `5V` + **Kapasitor `220 µF`** ke `GND` | **`5V` (via 150Ω)** | `5V` (via 150Ω) |
| **Sharp GP2Y1010AU0F** | `Pin 2 (LED-GND)` | Langsung ke `GND` | **`GND`** | `GND` |
| **Sharp GP2Y1010AU0F** | `Pin 3 (LED)` | Kontrol pulsa LED IR (aktif LOW) | **`GPIO 5`** | `GPIO 4` |
| **Sharp GP2Y1010AU0F** | `Pin 4 (S-GND)` | Langsung ke `GND` | **`GND`** | `GND` |
| **Sharp GP2Y1010AU0F** | `Pin 5 (Vo)` | **Voltage Divider `2× 10 kΩ`**: `Vo -> R1(10kΩ) -> Pin ADC` & `Pin ADC -> R2(10kΩ) -> GND` | **`GPIO 4` (ADC1)** | `GPIO 34` (ADC1) |
| **Sharp GP2Y1010AU0F** | `Pin 6 (Vcc)` | Langsung ke rel `5V` (`VBUS`) | **`5V`** | `5V` |
| **Buzzer Aktif 3.3V** | `(+)` / `I/O` | Langsung (atau via NPN 2N2222 jika buzzer 5V), `(-)` ke `GND` | **`GPIO 15`** | `GPIO 25` |
| **LED Hijau (`Baik`)** | Anoda `(+)` | Seri resistor `220–330 Ω`, Katoda `(-)` ke `GND` | **`GPIO 16`** | `GPIO 26` |
| **LED Kuning (`Sedang`)** | Anoda `(+)` | Seri resistor `220–330 Ω`, Katoda `(-)` ke `GND` | **`GPIO 17`** | `GPIO 27` |
| **LED Merah (`Buruk`)** | Anoda `(+)` | Seri resistor `220–330 Ω`, Katoda `(-)` ke `GND` | **`GPIO 18`** | `GPIO 14` |

---

## 4. Prosedur Kalibrasi Baseline Udara Bersih (Sensor Debu Sharp)

Karena setiap unit Sharp GP2Y1010AU0F memiliki tegangan *offset* udara bersih ($V_{OC}$) yang sedikit berbeda (umumnya `0.40 V – 0.75 V`), lakukan kalibrasi 1 kali berikut agar pembacaan debu akurat dan tersimpan permanen di memori Flash NVS ESP32:

1. Tempatkan sensor di ruangan yang udaranya bersih/tenang (bebas asap/debu berterbangan) dan biarkan menyala $\ge 2$ menit.
2. Buka **PlatformIO Serial Monitor** (`115200 baud`).
3. Ketik huruf **`C`** lalu tekan Enter (atau kirim JSON `{"cmd":"calibrate_dust"}` ke topik `iaq_rido/esp32-01/cmd`).
4. Firmware otomatis mengambil **40 sampel pulsa optik**, menghitung rata-rata tegangan $V_{OC}$ udara bersih, dan menyimpannya ke **NVS Flash** (`[Sensor] Calibration saved to NVS! New Vo_clean = 0.xxx V`). Nilai ini tidak akan hilang walau ESP32 dimatikan.

---

## 5. Cara Upload & Menghubungkan ke Aplikasi Flutter

1. Buka file `include/secrets.h`, lalu isi **nama Hotspot HP** dan **password Hotspot HP** Anda:
   ```cpp
   #define WIFI_SSID     "Nama_Hotspot_HP_Anda"
   #define WIFI_PASSWORD "Password_Hotspot_Anda"
   #define DEVICE_ID     "esp32-01"
   ```
2. Compile & upload ke board ESP32-S3:
   ```powershell
   pio run -e esp32_master -t upload
   pio device monitor
   ```
3. Buka **Aplikasi Flutter** di HP -> masuk tab **Pengaturan** -> pilih chip **`Alat ESP32 (esp32-01)`** -> tekan **`Simpan & Hubungkan MQTT`**.
   Badge *Mode Simulasi* di aplikasi akan otomatis hilang dan Dashboard langsung menampilkan pembacaan sensor fisik ESP32-S3 Anda!
