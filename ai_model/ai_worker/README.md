# AI Worker & Simulator — Sistem Monitoring & Prediksi Kualitas Udara (LightGBM 4 Fitur)

Layanan backend Python untuk pemantauan kualitas udara dalam ruangan dan prediksi probabilistik **1–6 jam ke depan** menggunakan **4 parameter sensor aktif**:
- `eco2_ppm` — Winsen **MH-Z19C** (NDIR CO2, ppm)
- `temp_c` — **DHT11** (Suhu, °C)
- `rh` — **DHT11** (Kelembapan Relatif, %)
- `dust_ugm3` — **Sharp GP2Y1010AU0F** (Indeks Debu / PM2.5 estimasi, µg/m³)

---

## Kemampuan Utama
1. **Generator Data Historis Sintetis 30 Hari (`sim-01`)** — resolusi 1 menit + agregasi per jam dengan pola fisik *mass-balance* ruangan & siklus diurnal.
2. **Ingestion MQTT QoS 1 → SQLite (WAL mode)** — memverifikasi header bertanda tangan **`IAQ-RTOS/1.1`** (FNV-1a checksum + `seq` + `sensor_ok`) untuk telemetri, status *Last Will* (`online`/`offline`), dan log `alert`.
3. **Agregasi Per Jam Valid-Only** — otomatis mengecualikan sampel *warm-up* atau sensor terputus (`"valid": false`).
4. **Prediksi Multi-Horizon 1–6 Jam (LightGBM Quantile `P10/P50/P90`)** — strategi *Direct Multi-Horizon* (`2 target [eco2, dust] × 6 horizon × 3 kuantil = 36 model LightGBM`), divalidasi dengan **5-fold `TimeSeriesSplit`** terhadap *Persistence*, *Seasonal Naive (24h)*, dan *Random Forest*.
   - Mendukung **Pre-trained Transfer (`PRETRAINED_MIN_HOURS=0`)**: model LightGBM yang dilatih pada dataset sintetis 30 hari (`sim-01`) langsung aktif memprediksi perangkat riil (`esp32-01`) begitu data valid pertama diterima, lalu dapat dilatih ulang secara mandiri setelah perangkat mengumpulkan ≥ 7 hari data riil.
5. **REST API FastAPI (`:8000`)** — melayani riwayat, status, prediksi terbaru, pemicu prediksi manual, dan manajemen ambang batas.

---

## 1. Struktur Folder

```text
ai_model/
├── config/
│   └── thresholds.json                 # Konfigurasi ambang batas & histeresis IAQ (4 fitur)
└── ai_worker/
    ├── .env.example                    # Template variabel lingkungan (salin ke .env)
    ├── requirements.txt                # Dependensi Python
    ├── Dockerfile & docker-compose.yml # Opsional: deployment container
    ├── app/
    │   ├── config.py                   # Loader .env & manajemen thresholds.json thread-safe
    │   ├── iaq.py                      # Evaluasi kategori (Baik/Sedang/Buruk) & histeresis
    │   ├── schemas.py                  # Kontrak JSON Pydantic (Telemetry, Forecast, Alert, Health)
    │   ├── packet_header.py            # Verifikator header FNV-1a IAQ-RTOS/1.1
    │   ├── database.py                 # Manajer SQLite WAL (raw, hourly, forecasts, alerts, model_registry)
    │   ├── aggregator.py               # Agregasi per jam khusus data valid=true
    │   ├── features.py                 # Lag (1,2,3,6,12,24j), rolling mean/std, tren, sin/cos waktu, suhu & RH
    │   ├── forecaster.py               # 36 model LightGBM Quantile + Pre-trained Transfer + Versioning
    │   ├── mqtt_worker.py              # Klien MQTT QoS 1 (subscribe telemetri/status/alert, publish forecast)
    │   ├── scheduler.py                # Penjadwal agregasi, publish forecast, dan retrain periodik
    │   └── main.py                     # Server FastAPI (:8000)
    ├── scripts/
    │   ├── generate_dummy_data.py      # Generator 30 hari data sintetis 1-menit -> SQLite + CSV
    │   ├── train_and_evaluate.py       # Evaluasi 5-fold TimeSeriesSplit + simpan model + 4 grafik PNG
    │   ├── device_simulator.py         # Simulator perangkat MQTT (device_id "sim-01", mode time-lapse)
    │   └── verify_pipeline.py          # Pengujian otomatis end-to-end seluruh pipeline
    ├── data/                           # Database SQLite (iaq.db) & ekspor CSV sintetis
    ├── models/                         # Artefak model berversi (lightgbm_v*.joblib, latest_*.json)
    └── reports/
        ├── evaluation_summary.csv      # Ringkasan MAE, RMSE, MAPE, PICP
        ├── evaluation_by_horizon.csv   # Rincian error per horizon 1..6 jam
        ├── evaluation_report.md        # Laporan evaluasi siap pakai
        └── figures/                    # 4 grafik PNG resolusi tinggi (200 DPI)
```

---

## 2. Instalasi

### Windows (PowerShell)
```powershell
cd ai_model\ai_worker
python -m venv .venv
.\.venv\Scripts\pip.exe install -r requirements.txt
Copy-Item .env.example .env
```

### Linux / macOS (Bash)
```bash
cd ai_model/ai_worker
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
cp .env.example .env
```
*(Catatan Linux: LightGBM membutuhkan `libgomp1` — pasang via `sudo apt-get install libgomp1` pada Ubuntu/Debian).*

---

## 3. Konfigurasi `.env`

Edit `ai_worker/.env` sesuai broker MQTT yang digunakan (mendukung **Broker Publik `broker.hivemq.com:1883`** maupun **HiveMQ Cloud TLS `8883`**):
```ini
MQTT_ENABLED=true
MQTT_HOST=broker.hivemq.com
MQTT_PORT=1883
MQTT_USE_TLS=false
MQTT_TOPIC_PREFIX=iaq_rido
DEFAULT_DEVICE_ID=esp32-01
PRETRAINED_MIN_HOURS=0
```

---

## 4. Menjalankan Sistem

Dari folder `ai_model\ai_worker`:

1. **Bangkitkan Data Sintetis 30 Hari** *(jika database masih kosong)*:
   ```powershell
   .\.venv\Scripts\python.exe -m scripts.generate_dummy_data
   ```
2. **Latih Model LightGBM & Hasilkan Laporan Evaluasi**:
   ```powershell
   .\.venv\Scripts\python.exe -m scripts.train_and_evaluate
   ```
3. **Verifikasi Pipeline (Opsional)**:
   ```powershell
   .\.venv\Scripts\python.exe -m scripts.verify_pipeline
   ```
4. **Jalankan Server AI Worker + FastAPI**:
   ```powershell
   .\.venv\Scripts\python.exe -m app.main
   ```
   - Swagger UI: `http://localhost:8000/docs`
   - Untuk aplikasi Flutter di HP (Wi-Fi sama): masukkan `http://<IPv4-Laptop>:8000` pada menu **Pengaturan → Alamat REST API**.
5. **Simulator Tanpa Hardware (Opsional, Terminal Kedua)**:
   ```powershell
   .\.venv\Scripts\python.exe -m scripts.device_simulator --device-id sim-01 --interval 5 --mode mqtt
   ```
   Pilihan `--scenario`: `auto` | `clean` | `crowded` | `dust_spike`.

---

## 5. Daftar Endpoint REST API FastAPI

| Method | Endpoint | Parameter Utama | Deskripsi |
|---|---|---|---|
| `GET` | `/health` | - | Status server, koneksi MQTT, versi model aktif, jumlah jam valid per device |
| `GET` | `/forecast/latest` | `device_id=esp32-01` | Prediksi terbaru 1–6 jam (`p10`, `p50`, `p90`, `category`, `status`) |
| `POST` | `/forecast/trigger` | `device_id=esp32-01`, `retrain=false` | Paksa agregasi & hitung/publish ulang prediksi |
| `GET` | `/history` | `device_id`, `resolution=hourly\|raw`, `hours=24` | Data riwayat untuk grafik aplikasi Flutter |
| `GET` | `/telemetry/latest` | `device_id=esp32-01` | Pembacaan sensor terakhir + status basi (`stale`) + kategori |
| `GET` | `/alerts` | `device_id`, `limit=100` | Riwayat log peringatan pelanggaran ambang batas |
| `GET` | `/thresholds` | - | Membaca konfigurasi ambang batas dari `config/thresholds.json` |
| `PUT` | `/thresholds` | JSON Body | Memperbarui ambang batas & mengirim perintah MQTT `/cmd` ke ESP32 |
