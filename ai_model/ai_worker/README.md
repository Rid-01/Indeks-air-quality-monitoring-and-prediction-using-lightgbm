# AI Worker & Simulator Data Dummy — Sistem Monitoring & Prediksi Kualitas Udara (Tahap B)

Layanan backend Python yang berjalan di **laptop** untuk:
1. **Generator Data Historis Sintetis 30 Hari** (resolusi 1 menit + agregasi per jam) dengan pola fisik & aktivitas manusia yang realistis.
2. **Simulator Perangkat ESP32 (`sim-01`)** melalui **HiveMQ Cloud (TLS Port 8883)** dengan opsi *time-lapse* (`--speedup`) agar demo prediksi terlihat dalam hitungan menit tanpa hardware.
3. **Ingestion MQTT -> SQLite (WAL mode)** untuk telemetri, status *Last Will* (`online`/`offline`), dan log peringatan (`alert`).
4. **Agregasi Per Jam Valid-Only** (otomatis mengecualikan sampel *warm-up* ENS160 `"valid": false`).
5. **Prediksi Multi-Horizon 1–6 Jam (LightGBM Quantile P10/P50/P90)** dengan strategi *Direct Multi-Horizon*, evaluasi terhadap *Persistence*, *Seasonal Naive (24h)*, dan *Random Forest*, *cold-start* otomatis bertahap (`no_data` → `learning` < 25 jam → `pretrained` = LightGBM hasil data simulasi `sim-01` dipakai untuk data asli ESP32 → `ok` = LightGBM dilatih ulang dari data asli perangkat setelah ≥ 7 hari), serta penyimpanan versi model **per perangkat** (`models/latest_<device_id>.json`).
6. **REST API FastAPI** yang diakses aplikasi Flutter melalui IP Wi-Fi laptop pada jaringan lokal yang sama.

---

## 1. Struktur Folder

```text
Tugas besar AI,Embedeed,IoT/
├── config/
│   └── thresholds.json                 # Satu-satunya sumber konfigurasi ambang batas & histeresis IAQ
└── ai_worker/
    ├── .env.example                    # Template variabel lingkungan (salin ke .env)
    ├── requirements.txt                # Dependensi Python
    ├── Dockerfile                      # Opsional: image Docker
    ├── docker-compose.yml              # Opsional: orkestrasi Docker Compose
    ├── app/
    │   ├── config.py                   # Loader .env & manajemen thresholds.json thread-safe
    │   ├── iaq.py                      # Evaluasi kategori terburuk (Baik/Sedang/Buruk) & histeresis
    │   ├── schemas.py                  # Kontrak JSON Pydantic (Telemetry, Forecast, Alert, Health)
    │   ├── database.py                 # Manajer SQLite WAL (telemetry_raw, telemetry_hourly, forecasts, alerts)
    │   ├── aggregator.py               # Agregasi per jam khusus data valid=true
    │   ├── features.py                 # Lag (1,2,3,6,12,24j), rolling mean/std, tren diff, sin/cos waktu, suhu & RH
    │   ├── forecaster.py               # Direct Multi-Horizon LightGBM Quantile + Cold-start + Versioning
    │   ├── mqtt_worker.py              # Klien MQTT TLS (subscribe telemetri/status/alert, publish forecast retained)
    │   ├── scheduler.py                # Penjadwal agregasi, publish forecast, dan retrain periodik
    │   └── main.py                     # Server FastAPI (/health, /history, /forecast/latest, /alerts, /thresholds)
    ├── scripts/
    │   ├── generate_dummy_data.py      # Generator 30 hari data sintetis 1-menit -> SQLite + CSV
    │   ├── train_and_evaluate.py       # Evaluasi TimeSeriesSplit + simpan model + simpan 4 grafik PNG laporan
    │   ├── device_simulator.py         # Simulator perangkat MQTT TLS (device_id "sim-01", mode time-lapse)
    │   └── verify_pipeline.py          # Pengujian otomatis end-to-end seluruh pipeline
    ├── data/                           # Database SQLite (iaq.db) & ekspor CSV sintetis
    ├── models/                         # Artefak model berversi (lightgbm_v1.joblib, latest.json)
    └── reports/
        ├── evaluation_summary.csv      # Tabel ringkasan MAE, RMSE, MAPE, PICP
        ├── evaluation_by_horizon.csv   # Rincian error per horizon 1..6 jam
        ├── evaluation_report.md        # Ringkasan tabel siap tempel ke laporan tugas besar
        └── figures/                    # 4 grafik PNG resolusi tinggi (200 DPI) untuk laporan
```

---

## 2. Instalasi di Laptop (Windows & Linux)

### A. Windows (PowerShell)
```powershell
cd "ai_worker"
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt
Copy-Item .env.example .env
```
*(Catatan: Jika muncul peringatan ExecutionPolicy saat aktivasi venv di PowerShell, jalankan `Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass` terlebih dahulu, atau panggil langsung `.\.venv\Scripts\python.exe`).*

### B. Linux / macOS (Bash)
```bash
cd ai_worker
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
cp .env.example .env
```
*(Catatan Linux: LightGBM membutuhkan `libgomp1`. Pada Ubuntu/Debian pastikan terpasang via `sudo apt-get install libgomp1`).*

---

## 3. Konfigurasi `.env` & HiveMQ Cloud

Edit file `ai_worker/.env` dan sesuaikan kredensial cluster **HiveMQ Cloud** Anda:
```ini
MQTT_ENABLED=true
MQTT_HOST=xxxxxx.s1.eu.hivemq.cloud
MQTT_PORT=8883
MQTT_USERNAME=iaq_worker_user
MQTT_PASSWORD=password_anda
MQTT_USE_TLS=true
MQTT_TOPIC_PREFIX=iaq_rido
DEFAULT_DEVICE_ID=sim-01
```
> **Tips Pengujian Offline (Tanpa Internet/Broker):** Jika Anda belum membuat akun HiveMQ Cloud, ubah `MQTT_ENABLED=false` di `.env` dan jalankan simulator dengan `--mode sqlite`. Seluruh pipeline SQLite, training AI, dan REST API FastAPI tetap berjalan 100% normal!

### Saran ACL (Access Control List) di HiveMQ Cloud
Buat minimal 3 akun kredensial terpisah di *HiveMQ Cloud -> Access Management*:
1. **Perangkat / Simulator (`iaq_sim_user` / `iaq_esp32_01`)**:
   - *Publish*: `iaq_rido/sim-01/telemetry`, `iaq_rido/sim-01/status`, `iaq_rido/sim-01/alert`
   - *Subscribe*: `iaq_rido/sim-01/cmd`
2. **AI Worker Laptop (`iaq_worker_user`)**:
   - *Subscribe*: `iaq_rido/+/telemetry`, `iaq_rido/+/status`, `iaq_rido/+/alert`
   - *Publish*: `iaq_rido/+/ai/forecast`, `iaq_rido/+/cmd`
3. **Aplikasi Flutter (`iaq_app_user`)**:
   - *Subscribe*: `iaq_rido/+/telemetry`, `iaq_rido/+/status`, `iaq_rido/+/alert`, `iaq_rido/+/ai/forecast`
   - *(Perubahan ambang batas dikirim lewat `PUT /thresholds` di FastAPI atau publish ke `iaq_rido/{device_id}/cmd`).*

---

## 4. Urutan Menjalankan Sistem (End-to-End Tanpa Hardware)

Pastikan Anda berada di dalam folder `ai_worker` dengan `.venv` aktif:

### Langkah 1 — Bangkitkan Data Historis Sintetis 30 Hari
```bash
python scripts/generate_dummy_data.py --days 30 --seed 42 --device-id sim-01
```
Perintah ini mengisi `data/iaq.db` (~42.800 sampel 1-menit + 720 baris agregasi per jam + riwayat alert) serta mengekspor CSV ke `data/`.

### Langkah 2 — Latih Model LightGBM & Hasilkan Grafik Evaluasi Laporan
```bash
python scripts/train_and_evaluate.py --device-id sim-01 --splits 5 --seed 42
```
Perintah ini:
- Mengevaluasi **Persistence**, **Seasonal Naive (24h)**, **Random Forest**, dan **LightGBM Quantile (P10/P50/P90)** memakai 5-fold `TimeSeriesSplit`.
- Menyimpan model aktif `models/lightgbm_v1.joblib`.
- Menyimpan tabel laporan di `reports/evaluation_report.md` dan 4 grafik PNG di `reports/figures/`.

### Langkah 3 — Jalankan Server AI Worker + FastAPI
```bash
python -m app.main
```
- Dokumentasi interaktif Swagger UI tersedia di: `http://localhost:8000/docs`
- Untuk menghubungkan **Aplikasi Flutter di HP** (Wi-Fi yang sama):
  - Cek IPv4 laptop Anda (`ipconfig` di Windows / `hostname -I` di Linux), misal `192.168.1.15`.
  - Masukkan `http://192.168.1.15:8000` di menu **Pengaturan -> Alamat REST API** pada aplikasi Flutter.
  - Pastikan Windows Firewall mengizinkan port TCP `8000` pada jaringan *Private*.

### Langkah 4 — Jalankan Simulator Perangkat (Buka Terminal Kedua)
- **Mode Real-Time ke HiveMQ Cloud (tiap 5 detik, diawali 3 paket warm-up):**
  ```bash
  python scripts/device_simulator.py --device-id sim-01 --interval 5 --warmup-packets 3 --mode mqtt
  ```
- **Mode Time-Lapse untuk Demo Dosen (1 jam simulasi berlalu tiap 30 detik nyata!):**
  ```bash
  python scripts/device_simulator.py --device-id sim-01 --interval 2.5 --speedup 120 --mode both
  ```
  *(Set `FORECAST_INTERVAL_SECONDS=30` di `.env` saat demo time-lapse agar forecast baru otomatis dipublish tiap 30 detik).*
- **Injeksi Skenario Lonjakan Peringatan (`Buruk`):**
  ```bash
  python scripts/device_simulator.py --device-id sim-01 --scenario voc_spike --interval 3 --mode mqtt
  ```
  Pilihan `--scenario`: `auto` | `clean` | `crowded` | `voc_spike` | `dust_spike`.

### Langkah 5 — Jalankan Pengujian Verifikasi Otomatis
```bash
python scripts/verify_pipeline.py
```

---

## 5. Daftar Endpoint REST API FastAPI

| Method | Endpoint | Parameter Utama | Deskripsi |
|---|---|---|---|
| `GET` | `/health` | - | Status server, koneksi MQTT, versi model aktif, jumlah jam valid per device |
| `GET` | `/forecast/latest` | `device_id=sim-01` | Prediksi terbaru 1–6 jam (`p10`, `p50`, `p90`, `category`, `status: ok\|pretrained\|learning\|no_data`) |
| `POST` | `/forecast/trigger` | `device_id=sim-01`, `retrain=false` | Paksa agregasi + hitung/publish ulang prediksi (dan opsional retrain model baru) |
| `GET` | `/history` | `device_id`, `resolution=hourly\|raw`, `hours=24` | Data riwayat untuk grafik aplikasi Flutter |
| `GET` | `/telemetry/latest` | `device_id=sim-01` | Pembacaan sensor terakhir + indikator basi (`stale > 30s`) + kategori |
| `GET` | `/alerts` | `device_id`, `limit=100` | Riwayat log peringatan pelanggaran ambang batas |
| `GET` | `/thresholds` | - | Membaca konfigurasi ambang batas & warna dari `config/thresholds.json` |
| `PUT` | `/thresholds` | JSON Body | Mengubah ambang batas di `config/thresholds.json` & kirim perintah MQTT `/cmd` |
