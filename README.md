# Indeks Air Quality — Monitoring & Prediksi Kualitas Udara Dalam Ruangan (ESP32-S3 + MQTT + LightGBM + Flutter)

Sistem pemantauan kualitas udara dalam ruangan (*Indoor Air Quality / IAQ*) secara *real-time* sekaligus prediksi probabilistik **1–6 jam ke depan** berbasis **LightGBM Quantile Regression**. Proyek ini mengintegrasikan 3 pilar utama — **Embedded Systems (ESP32-S3 FreeRTOS)**, **Internet of Things (MQTT QoS 1 & REST API)**, dan **Artificial Intelligence (LightGBM Multi-Horizon)** — dengan antarmuka aplikasi mobile **Flutter**.

---

## Daftar Isi

1. [Fitur Utama](#1-fitur-utama)
2. [Arsitektur & Cara Kerja Sistem](#2-arsitektur--cara-kerja-sistem)
3. [Struktur Repositori](#3-struktur-repositori)
4. [Hardware & Pemetaan Pin (Wiring)](#4-hardware--pemetaan-pin-wiring)
5. [Arsitektur Firmware ESP32-S3 (FreeRTOS)](#5-arsitektur-firmware-esp32-s3-freertos)
6. [Protokol MQTT & Format Payload JSON](#6-protokol-mqtt--format-payload-json)
7. [Skala Kategori IAQ & Histeresis](#7-skala-kategori-iaq--histeresis)
8. [Model AI & Evaluasi LightGBM](#8-model-ai--evaluasi-lightgbm)
9. [Aplikasi Mobile Flutter](#9-aplikasi-mobile-flutter)
10. [Panduan Instalasi & Menjalankan Sistem](#10-panduan-instalasi--menjalankan-sistem)
11. [Kalibrasi Baseline Sensor Debu Sharp](#11-kalibrasi-baseline-sensor-debu-sharp)
12. [Lisensi](#12-lisensi)

---

## 1. Fitur Utama

- **Embedded Systems (`esp32/`)**
  - Arsitektur **FreeRTOS** deterministik 3-task tanpa `delay()` pemblokir dengan **Task Watchdog Timer (20 detik)**.
  - Pembacaan 3 sensor fisik untuk **4 parameter aktif**: `eco2_ppm` (**Winsen MH-Z19C** NDIR via UART1 protokol raw 9-byte + checksum), `temp_c` & `rh` (**DHT11** via GPIO 15 dengan guard anti-`NaN`), dan `dust_ugm3` (**Sharp GP2Y1010AU0F** via pulsa optik 320 µs & sampling ADC1 di 280 µs).
  - Indikator status lokal **3 LED (Hijau / Kuning / Merah)** dengan logika **histeresis** agar lampu tidak berkedip di sekitar ambang batas — tetap berfungsi meski tanpa internet.
  - **Offline Buffer (RAM Ring + LittleFS)** untuk menyimpan data telemetri saat Wi-Fi/MQTT putus lalu mengirim ulang otomatis saat terhubung kembali.
- **IoT & Komunikasi (`MQTT QoS 1 + FastAPI`)**
  - Pengiriman **MQTT QoS 1** (*PUBACK guaranteed delivery*) dengan **Last Will and Testament (LWT)** untuk deteksi status online/offline perangkat.
  - Protokol header bertanda tangan **`IAQ-RTOS/1.1`** (checksum FNV-1a, nomor urut monotonik `seq`, dan bitmask kesehatan sensor `sensor_ok`) untuk mencegah paket palsu, duplikat, atau *replay* menimpa tampilan *live*.
  - Sinkronisasi konfigurasi ambang batas & perintah kalibrasi jarak jauh melalui topik `/cmd` dan REST API FastAPI.
- **Artificial Intelligence (`ai_model/`)**
  - **Direct Multi-Horizon LightGBM Quantile Regression** (`P10`, `P50`, `P90`) untuk meramalkan **CO2** dan **Indeks Debu** 1 hingga 6 jam ke depan (`2 parameter × 6 horizon × 3 kuantil = 36 model`).
  - Validasi ketat menggunakan **TimeSeriesSplit (5-fold expanding window)** tanpa kebocoran data masa depan, dibandingkan terhadap 3 baseline (*Persistence*, *Seasonal Naive 24h*, dan *Random Forest*).
  - Strategi *pre-trained transfer* dari dataset sintetis 30 hari (`sim-01`) sehingga prediksi langsung aktif saat perangkat baru dipasang, dan dapat dilatih ulang dengan data riil perangkat.
- **Aplikasi Mobile (`flutter_app/`)**
  - Aplikasi **Indeks Air Quality** (Riverpod + `fl_chart` + `mqtt_client` + `drift` SQLite lokal + notifikasi lokal).
  - Menampilkan pembacaan 4 sensor *real-time*, hitungan mundur *warm-up* sensor, deteksi sensor terlepas (*check the sensor*), kurva prediksi P10–P50–P90, grafik riwayat, dan pengaturan perangkat/ambang batas.

---

## 2. Arsitektur & Cara Kerja Sistem

```text
┌────────────────────────────────────────────────────────────────────────────┐
│ 1. NODE HARDWARE (ESP32-S3 + FreeRTOS)                                     │
│  [MH-Z19C UART1] + [DHT11 GPIO15] + [Sharp Dust ADC1]                      │
│        │                                                                   │
│        ▼                                                                   │
│  Task_Sensor (Core 1, 1 Hz) ──► Task_Alert (Core 1, Histeresis + 3 LED)    │
│        │                                                                   │
│        ▼ (Agregasi 2 sampel ≈ 2 detik + Header FNV-1a IAQ-RTOS/1.1)        │
│  Task_MQTT (Core 0, Wi-Fi + NTP + MQTT QoS 1 + LittleFS Offline Buffer)    │
└────────────────────────────────────┬───────────────────────────────────────┘
                                     │ MQTT QoS 1 (HiveMQ Public / TLS)
                                     ▼
┌────────────────────────────────────────────────────────────────────────────┐
│ 2. BROKER MQTT                                                             │
│  Topik: iaq_rido/<device_id>/{telemetry, status, alert, ai/forecast, cmd}  │
└───────────────┬──────────────────────────────────────────┬─────────────────┘
                │                                          │
                ▼                                          ▼
┌──────────────────────────────────────────┐  ┌──────────────────────────────┐
│ 3. PYTHON AI WORKER (Laptop / Server)    │  │ 4. APLIKASI MOBILE FLUTTER   │
│  • Verifikasi header & simpan SQLite WAL │  │  • Live Dashboard (4 fitur)  │
│  • Agregasi per jam (hanya valid = 1)    │  │  • Deteksi sensor / warm-up  │
│  • Inferensi 36 model LightGBM (1–6 jam) │  │  • Grafik Prediksi P10–P90   │
│  • Publish balik ke .../ai/forecast      │  │  • Riwayat (REST + Drift DB) │
│  • FastAPI REST Server (:8000)           │  │  • Notifikasi & Pengaturan   │
└──────────────────────────────────────────┘  └──────────────────────────────┘
```

### Alur Kerja Singkat
1. **Akuisisi (1 Hz):** `Task_Sensor` membaca MH-Z19C (UART1), DHT11 (interval aman ≥ 2 detik), dan Sharp GP2Y1010AU0F (8 pulsa optik + filter EMA adaptif). Selama 60 detik pertama sejak MH-Z19C aktif, flag `valid` bernilai `false` dan `warmup_rem_s` menghitung mundur.
2. **Evaluasi Lokal:** `Task_Alert` menghitung kategori IAQ (**Baik / Sedang / Buruk**) dengan histeresis dan langsung menyalakan LED Hijau/Kuning/Merah.
3. **Pengiriman IoT (~2 detik):** `Task_MQTT` merata-ratakan 2 sampel, menandatangani paket dengan header `IAQ-RTOS/1.1` (FNV-1a checksum + `seq`), lalu mengirim ke broker MQTT dengan **QoS 1**. Jika internet putus, paket disimpan di LittleFS dan dikirim ulang saat online.
4. **Penyimpanan & Prediksi AI:** AI Worker memverifikasi header paket, menyimpannya ke SQLite (`data/iaq.db`), melakukan agregasi per jam, lalu menjalankan **LightGBM Quantile (`P10/P50/P90`)** untuk memprediksi CO2 dan debu 1–6 jam ke depan. Hasil prediksi dipublikasikan balik ke topik `ai/forecast` (retained) dan tersedia via REST API.
5. **Visualisasi di HP:** Aplikasi Flutter menerima paket telemetri & prediksi secara *real-time* dari broker MQTT, memverifikasi integritas header, menyimpan cache riwayat lokal (Drift), dan menampilkan peringatan jika udara memburuk.

---

## 3. Struktur Repositori

```text
Indeks-air-quality-monitoring-and-prediction-using-lightgbm/
├── README.md                          # Dokumentasi utama proyek
├── LICENSE                            # Lisensi MIT
├── .gitignore                         # Aturan pengabaian file lokal & kredensial
├── esp32/                             # Firmware ESP32-S3 FreeRTOS (PlatformIO)
│   ├── platformio.ini                 # Konfigurasi board esp32_master (ESP32-S3) & esp32_classic
│   ├── include/
│   │   ├── config.h                   # Pemetaan pin GPIO, timing FreeRTOS, ambang batas & konstanta sensor
│   │   ├── iaq_types.h                # Struct data Queue (SensorSample, AlertEventMsg, ThresholdSettings)
│   │   ├── packet_header.h            # Generator header & checksum FNV-1a protokol IAQ-RTOS/1.1
│   │   ├── sensor_driver.h            # Antarmuka driver MH-Z19C, DHT11, & Sharp GP2Y1010AU0F
│   │   ├── alert_manager.h            # Antarmuka histeresis & kontrol 3 LED indikator
│   │   ├── offline_buffer.h           # Antarmuka buffer offline RAM + LittleFS
│   │   ├── mqtt_manager.h             # Antarmuka Wi-Fi, NTP, esp_mqtt_client QoS 1, LWT, & /cmd
│   │   └── secrets.h.example          # Template kredensial Wi-Fi & broker MQTT
│   └── src/
│       ├── main.cpp                   # Entry point FreeRTOS (Task_Sensor, Task_Alert, Task_MQTT, Watchdog)
│       ├── sensor_driver.cpp          # Protokol UART1 MH-Z19C, polling DHT11, pulsa 320µs Sharp + kalibrasi NVS
│       ├── alert_manager.cpp          # Evaluasi kategori IAQ + histeresis + kontrol LED non-blocking
│       ├── offline_buffer.cpp         # Penyimpanan & pengiriman ulang JSONL LittleFS
│       └── mqtt_manager.cpp           # Manajemen koneksi Wi-Fi adaptif, MQTT QoS 1, & handler perintah /cmd
├── ai_model/                          # Backend Python AI Worker, Training, & Konfigurasi
│   ├── config/
│   │   └── thresholds.json            # Konfigurasi ambang batas IAQ & histeresis (single source of truth)
│   └── ai_worker/
│       ├── requirements.txt           # Dependensi Python (LightGBM, FastAPI, paho-mqtt, scikit-learn, dll.)
│       ├── .env.example               # Template konfigurasi broker MQTT, device_id, & interval prediksi
│       ├── Dockerfile & docker-compose.yml
│       ├── app/
│       │   ├── main.py                # Server FastAPI + lifecycle MQTT worker & scheduler
│       │   ├── mqtt_worker.py         # Subscriber telemetri QoS 1 & publisher hasil prediksi
│       │   ├── packet_header.py       # Verifikator header FNV-1a IAQ-RTOS/1.1
│       │   ├── database.py            # SQLite WAL storage (raw, hourly, forecasts, alerts, model_registry)
│       │   ├── aggregator.py          # Agregasi data valid per jam
│       │   ├── features.py            # Rekayasa fitur lag, rolling, tren, & siklikal waktu
│       │   ├── forecaster.py          # Training & inferensi 36 model LightGBM Quantile (P10/P50/P90)
│       │   ├── iaq.py                 # Klasifikasi kategori IAQ & perhitungan risiko
│       │   ├── schemas.py             # Skema Pydantic request/response
│       │   └── config.py              # Loader konfigurasi .env & thresholds.json
│       ├── scripts/
│       │   ├── generate_dummy_data.py # Generator dataset sintetis 30 hari (sim-01, 4 fitur)
│       │   ├── train_and_evaluate.py  # Training, evaluasi TimeSeriesSplit 5-fold, & buat grafik laporan
│       │   ├── verify_pipeline.py     # Uji end-to-end pipeline database, model, & inferensi
│       │   └── device_simulator.py    # Simulator ESP32 untuk pengujian tanpa hardware
│       ├── data/                      # SQLite database (iaq.db) & ekspor CSV sintetis
│       ├── models/                    # Artefak model terlatih (lightgbm_v*.joblib & metadata JSON)
│       └── reports/                   # Laporan evaluasi Markdown & 4 grafik PNG
└── flutter_app/                       # Aplikasi Mobile Flutter ("Indeks Air Quality")
    ├── pubspec.yaml
    ├── assets/icon/                   # Ikon aplikasi kustom
    ├── lib/
    │   ├── main.dart
    │   ├── core/                      # Tema, model data, validator header, MQTT service, Drift DB, helper grafik
    │   └── features/                  # Fitur Dashboard, Prediksi AI, Riwayat, Detail Sensor, Peringatan, Pengaturan
    └── test/                          # Unit & widget test Flutter
```

---

## 4. Hardware & Pemetaan Pin (Wiring)

### Daftar Komponen Utama
1. **Mikrokontroler:** ESP32-S3 *(utama)* atau ESP-WROOM-32 *(opsional via env `esp32_classic`)*.
2. **Sensor CO2:** Winsen **MH-Z19C** (NDIR, komunikasi UART 9600 bps, catu daya 5V).
3. **Sensor Suhu & Kelembapan:** **DHT11** (single-wire digital, catu daya 3.3V).
4. **Sensor Debu / PM2.5:** **Sharp GP2Y1010AU0F** (optik, catu daya 5V + resistor `150 Ω` + kapasitor `220 µF` + pembagi tegangan `2× 10 kΩ`).
5. **Indikator Lokal:** 3 LED (Hijau, Kuning, Merah) + 3 resistor seri `220–330 Ω`.

### Tabel Pemetaan Pin GPIO

> **Catatan Penting ESP32-S3:** Pada ESP32-S3, pin **ADC1** yang aman digunakan bersamaan dengan Wi-Fi berada pada `GPIO 1` s.d. `GPIO 10`. Pin USB bawaan (`GPIO 19` & `GPIO 20`) sengaja dihindari agar Serial Monitor USB CDC tetap stabil.

| Modul / Komponen | Pin Modul | Rangkaian Tambahan / Catatan | Pin **ESP32-S3** *(Aktif)* | Pin **ESP32 Klasik** *(Fallback)* |
|---|---|---|---|---|
| **Winsen MH-Z19C** | `Vin` / `VCC` | Catu daya **5V** (wajib 4.5–5.5V agar pembacaan stabil) | **`5V`** (`VBUS`) | `5V` |
| **Winsen MH-Z19C** | `GND` | Ground bersama | **`GND`** | `GND` |
| **Winsen MH-Z19C** | `TX` | Terhubung ke **RX1** ESP32 (silang TX → RX) | **`GPIO 8`** | `GPIO 16` |
| **Winsen MH-Z19C** | `RX` | Terhubung ke **TX1** ESP32 (silang RX → TX) | **`GPIO 9`** | `GPIO 17` |
| **DHT11** | `VCC` / `+` | Catu daya **3.3V** (jangan 5V untuk keamanan pin ESP32-S3) | **`3V3`** | `3V3` |
| **DHT11** | `DATA` / `OUT` | Jalur data (tambah pull-up `10 kΩ` ke `3V3` jika DHT11 4-kaki tanpa modul) | **`GPIO 15`** | `GPIO 15` |
| **DHT11** | `GND` / `-` | Ground bersama | **`GND`** | `GND` |
| **Sharp GP2Y1010AU0F** | `Pin 1 (V-LED)` | Ke `5V` melalui **resistor `150 Ω`**, dan **kapasitor `220 µF`** ke `GND` | **`5V` (via 150 Ω)** | `5V` (via 150 Ω) |
| **Sharp GP2Y1010AU0F** | `Pin 2 (LED-GND)` | Ground bersama | **`GND`** | `GND` |
| **Sharp GP2Y1010AU0F** | `Pin 3 (LED)` | Kontrol pulsa LED IR (aktif LOW, 320 µs) | **`GPIO 5`** | `GPIO 4` |
| **Sharp GP2Y1010AU0F** | `Pin 4 (S-GND)` | Ground bersama | **`GND`** | `GND` |
| **Sharp GP2Y1010AU0F** | `Pin 5 (Vo)` | **Pembagi tegangan `2× 10 kΩ`**: `Vo → R1(10k) → GPIO 4` dan `GPIO 4 → R2(10k) → GND` | **`GPIO 4`** (ADC1) | `GPIO 34` (ADC1) |
| **Sharp GP2Y1010AU0F** | `Pin 6 (Vcc)` | Catu daya **5V** | **`5V`** | `5V` |
| **LED Hijau (`Baik`)** | Anoda `(+)` | Seri resistor `220–330 Ω`, Katoda `(-)` ke `GND` | **`GPIO 16`** | `GPIO 26` |
| **LED Kuning (`Sedang`)** | Anoda `(+)` | Seri resistor `220–330 Ω`, Katoda `(-)` ke `GND` | **`GPIO 17`** | `GPIO 27` |
| **LED Merah (`Buruk`)** | Anoda `(+)` | Seri resistor `220–330 Ω`, Katoda `(-)` ke `GND` | **`GPIO 18`** | `GPIO 14` |

### Catatan Rangkaian Pembagi Tegangan Sharp GP2Y1010AU0F
Tegangan keluaran `Vo` Sharp GP2Y1010AU0F dapat mencapai ~`3.6 V`, sedangkan rentang aman pembacaan ADC ESP32-S3 lebih optimal di bawah `2.5 V`. Pembagi tegangan `R1 = 10 kΩ` dan `R2 = 10 kΩ` membagi tegangan menjadi setengahnya (`Vo_sensor = V_adc × 2.0`), lalu firmware mengalikannya kembali dengan `DUST_DIVIDER_RATIO = 2.0`. Pastikan kaki **R2** dan kaki **negatif (`-`) kapasitor `220 µF`** terhubung ke **`GND`**, bukan ke `5V`.

---

## 5. Arsitektur Firmware ESP32-S3 (FreeRTOS)

Firmware menggunakan 3 task FreeRTOS yang dipisahkan berdasarkan core agar proses jaringan Wi-Fi/MQTT tidak pernah mengganggu ketepatan waktu pembacaan sensor:

| Task | Core | Prioritas | Stack | Periode / Peran |
|---|---:|---:|---:|---|
| **`Task_Sensor`** | Core 1 | 3 | 4096 B | Eksekusi deterministik tiap `1000 ms` (`vTaskDelayUntil`). Membaca MH-Z19C (raw command `0xFF 0x01 0x86 ... 0x79` + validasi checksum), DHT11 (interval ≥ 2000 ms), dan Sharp Dust (8 sampel pulsa 320 µs, sampling di 280 µs). Mengirim `SensorSample` ke `gAlertQueue` dan `gMqttQueue`. |
| **`Task_Alert`** | Core 1 | 2 | 4096 B | Menerima sampel dari `gAlertQueue`, menerapkan histeresis anti-chatter, mengendalikan 3 LED (kedip saat warm-up, menyala solid sesuai kategori), dan mengirim event perubahan kategori ke `gAlertPublishQueue`. |
| **`Task_MQTT`** | Core 0 | 2 | 8192 B | Berjalan di core yang sama dengan stack Wi-Fi/LWIP. Mengelola koneksi Wi-Fi, sinkronisasi waktu NTP, agregasi 2 sampel (~2 detik), penandatanganan header `IAQ-RTOS/1.1`, publish MQTT QoS 1 (`esp_mqtt_client`), LWT, serta penyimpanan/pengiriman ulang LittleFS saat offline. |

Seluruh task dipantau oleh **ESP-IDF Task Watchdog Timer (`20 detik`)** agar perangkat otomatis pulih jika terjadi *hang*.

---

## 6. Protokol MQTT & Format Payload JSON

### Daftar Topik MQTT
Default prefix topik: `iaq_rido`, default device ID: `esp32-01` (dapat diubah di `secrets.h`, `.env`, dan tab Pengaturan aplikasi).

| Topik | Arah | QoS | Retained | Fungsi |
|---|---|---:|:---:|---|
| `iaq_rido/<device_id>/telemetry` | ESP32 → Broker | 1 | Tidak | Data telemetri 4 sensor tiap ~2 detik |
| `iaq_rido/<device_id>/status` | ESP32 → Broker | 1 | Ya | Status `"online"` saat terkoneksi & `"offline"` via LWT |
| `iaq_rido/<device_id>/alert` | ESP32 → Broker | 1 | Tidak | Notifikasi transisi kategori IAQ (`Baik` / `Sedang` / `Buruk`) |
| `iaq_rido/<device_id>/ai/forecast` | AI Worker → Broker | 1 | Ya | Hasil prediksi probabilistik 1–6 jam ke depan (`P10/P50/P90`) |
| `iaq_rido/<device_id>/cmd` | App / Worker → ESP32 | 1 | Tidak | Perintah jarak jauh (update ambang batas & kalibrasi debu) |

### Contoh Payload JSON Telemetri (`/telemetry`)
```json
{
  "hdr": {
    "proto": "IAQ-RTOS/1.1",
    "src": "esp32",
    "seq": 42,
    "qos": 1,
    "chip_id": "A1B2C3D4E5F6",
    "fw": "2.0.0-mhz19c-dht11",
    "chk": "9F4A21C0"
  },
  "device_id": "esp32-01",
  "ts": 1798477534,
  "valid": true,
  "warmup_rem_s": 0,
  "warmup_total_s": 60,
  "sensor_ok": {
    "mhz19c": true,
    "dht11": true,
    "dust": true
  },
  "temp_c": 28.50,
  "rh": 58.00,
  "eco2_ppm": 845,
  "dust_ugm3": 14.20
}
```
> Jika salah satu sensor terlepas atau gagal dibaca, nilai parameternya dikirim sebagai `null` dengan `sensor_ok.<sensor> = false` dan `valid = false`, sehingga aplikasi menampilkan peringatan **"Check the sensor"** dan AI menolak prediksi yang tidak valid.

---

## 7. Skala Kategori IAQ & Histeresis

Didefinisikan terpusat di [`ai_model/config/thresholds.json`](ai_model/config/thresholds.json) (*Internal IAQ Scale, Non-ISPU*):

| Parameter | Baik (Hijau) | Sedang (Kuning) | Buruk (Merah) | Margin Histeresis |
|---|---|---|---|---|
| **CO2 — MH-Z19C (`eco2_ppm`)** | `≤ 1000 ppm` | `1001 – 1500 ppm` | `> 1500 ppm` | `50 ppm` |
| **Indeks Debu — Sharp (`dust_ugm3`)** | `≤ 35 µg/m³` | `35.1 – 75 µg/m³` | `> 75 µg/m³` | `3 µg/m³` |

Kategori keseluruhan ditentukan oleh **kondisi terburuk** (*worst-case*) di antara kedua parameter tersebut. Suhu (`temp_c`) dan kelembapan (`rh`) ditampilkan untuk kenyamanan termal serta menjadi fitur input penting bagi model prediksi AI.

---

## 8. Model AI & Evaluasi LightGBM

### Desain Model
- **Algoritma Utama:** **LightGBM Quantile Regression** (`alpha = 0.10, 0.50, 0.90`).
- **Fitur Input (4 Parameter Sensor + Fitur Waktu):** `eco2_ppm`, `temp_c`, `rh`, `dust_ugm3` yang diperkaya dengan fitur *lag* (1–24 jam), *rolling mean/std*, tren perubahan, serta representasi siklikal jam & hari (`sin`/`cos`).
- **Target Prediksi:** `eco2_ppm` dan `dust_ugm3` untuk horizon **+1, +2, +3, +4, +5, +6 jam** (`2 × 6 × 3 = 36` model).
- **Keluaran:** Nilai prediksi utama (**P50**) beserta pita ketidakpastian (**P10–P90**) dan estimasi kategori IAQ 6 jam ke depan.

### Hasil Evaluasi (TimeSeriesSplit 5-Fold, 720 Jam Data `sim-01`)

| Parameter | Model | MAE | RMSE | MAPE (%) | Cakupan P10–P90 |
|---|---|---:|---:|---:|---:|
| **CO2 (`eco2_ppm`)** | Persistence | 510.18 | 718.19 | 34.59% | - |
| **CO2 (`eco2_ppm`)** | Seasonal Naive (24h) | 293.45 | 519.88 | 20.03% | - |
| **CO2 (`eco2_ppm`)** | Random Forest | 218.72 | 355.31 | 13.77% | - |
| **CO2 (`eco2_ppm`)** | **LightGBM (P50)** | **201.26** | **341.36** | **12.56%** | 61.59% |
| **Debu (`dust_ugm3`)** | Persistence | 6.52 | 9.70 | 27.39% | - |
| **Debu (`dust_ugm3`)** | Seasonal Naive (24h) | 4.88 | 7.91 | 20.16% | - |
| **Debu (`dust_ugm3`)** | Random Forest | 4.28 | 6.28 | 17.90% | - |
| **Debu (`dust_ugm3`)** | **LightGBM (P50)** | **3.60** | **6.06** | **13.53%** | 58.38% |

Grafik evaluasi lengkap tersimpan di `ai_model/ai_worker/reports/figures/`.

### Endpoint REST API FastAPI (`http://<IP-Laptop>:8000`)
- `GET /health` — Status server, broker MQTT, dan model aktif
- `GET /telemetry/latest` — Sampel telemetri terakhir dari database
- `GET /history` — Riwayat data mentah (`raw`) atau agregasi per jam (`hourly`)
- `GET /forecast/latest` — Hasil prediksi AI 1–6 jam terakhir
- `POST /forecast/trigger` — Memicu inferensi prediksi AI secara manual
- `GET /alerts` — Riwayat peringatan kualitas udara
- `GET /thresholds` & `PUT /thresholds` — Membaca atau memperbarui ambang batas IAQ

---

## 9. Aplikasi Mobile Flutter

Aplikasi **Indeks Air Quality** (`flutter_app/`) memiliki 5 tab utama:
1. **Dashboard:** Gauge kategori IAQ, 4 kartu sensor (*CO2*, *Indeks Debu*, *Suhu*, *Kelembapan*), indikator status koneksi (Online / Tidak Stabil / ESP32 Offline / HP Terputus dari Broker), dan *countdown* warm-up sensor.
2. **Prediksi AI (1–6 Jam):** Kurva ramalan interaktif `P50` dengan area ketidakpastian `P10–P90` untuk CO2 dan Debu, ringkasan risiko, dan tombol pemicu prediksi.
3. **Riwayat:** Grafik tren historis (dari REST API + cache lokal **Drift SQLite** agar tetap bisa dibaca saat offline).
4. **Peringatan:** Log perubahan kualitas udara beserta notifikasi lokal Android.
5. **Pengaturan:** Konfigurasi broker MQTT, Device ID (`esp32-01` / `sim-01`), alamat REST API server AI, dan penyesuaian ambang batas IAQ.

---

## 10. Panduan Instalasi & Menjalankan Sistem

### A. Firmware ESP32-S3 (`esp32/`)
1. Salin `esp32/include/secrets.h.example` menjadi `esp32/include/secrets.h`, lalu isi kredensial Wi-Fi 2.4 GHz dan broker MQTT:
   ```cpp
   #define WIFI_SSID     "Nama_WiFi_2.4GHz"
   #define WIFI_PASSWORD "Password_WiFi"
   #define DEVICE_ID     "esp32-01"
   ```
2. Build & upload melalui PlatformIO (VS Code atau CLI):
   ```powershell
   cd esp32
   pio run -e esp32_master -t upload
   pio device monitor
   ```
   *(Gunakan `-e esp32_classic` jika memakai board ESP-WROOM-32 standar).*

### B. Server AI Worker Python (`ai_model/ai_worker/`)
1. Buat virtual environment & install dependensi:
   ```powershell
   cd ai_model\ai_worker
   python -m venv .venv
   .\.venv\Scripts\pip.exe install -r requirements.txt
   ```
2. Salin `.env.example` menjadi `.env` (sesuaikan `MQTT_BROKER_HOST`, `MQTT_TOPIC_PREFIX`, dll. jika perlu).
3. *(Opsional jika mulai dari database kosong)* Buat data sintetis 30 hari dan latih model LightGBM:
   ```powershell
   .\.venv\Scripts\python.exe -m scripts.generate_dummy_data
   .\.venv\Scripts\python.exe -m scripts.train_and_evaluate
   .\.venv\Scripts\python.exe -m scripts.verify_pipeline
   ```
4. Jalankan server AI & MQTT worker:
   ```powershell
   .\.venv\Scripts\python.exe -m app.main
   ```

### C. Aplikasi Mobile Flutter (`flutter_app/`)
1. Install paket dan jalankan ke perangkat Android / emulator:
   ```powershell
   cd flutter_app
   flutter pub get
   flutter run
   ```
2. Buka tab **Pengaturan** di aplikasi → pastikan Device ID **`esp32-01`** dan alamat broker MQTT cocok → tekan **Simpan & Hubungkan MQTT**.

---

## 11. Kalibrasi Baseline Sensor Debu Sharp

Setiap unit sensor optik Sharp GP2Y1010AU0F memiliki tegangan *offset* udara bersih ($V_{OC}$) yang sedikit berbeda (`0.40 V – 0.75 V`). Kalibrasi cukup dilakukan satu kali karena nilainya disimpan permanen di memori **NVS Flash** ESP32:

1. Letakkan alat di ruangan berudara bersih dan tenang selama ≥ 2 menit.
2. Buka **Serial Monitor** (`115200 baud`).
3. Ketik huruf **`C`** lalu tekan Enter *(atau kirim payload `{"cmd":"calibrate_dust"}` ke topik `iaq_rido/esp32-01/cmd`)*.
4. Firmware mengambil 40 sampel pulsa optik, menghitung rata-rata $V_{OC}$ udara bersih, dan menyimpannya ke NVS Flash (`Calibration saved to NVS!`).

---

## 12. Lisensi

Proyek ini dilisensikan di bawah [MIT License](LICENSE).
