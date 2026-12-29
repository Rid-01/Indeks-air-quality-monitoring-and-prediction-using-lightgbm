# Indeks Air Quality — Aplikasi Mobile Flutter

Aplikasi mobile berbasis **Flutter + Riverpod** (arsitektur *feature-first*) untuk memantau kualitas udara dalam ruangan secara *real-time* dari **ESP32-S3 (MH-Z19C + DHT11 + Sharp GP2Y1010AU0F)** via **MQTT QoS 1** dan menampilkan prediksi probabilistik **1–6 jam ke depan (LightGBM `P10/P50/P90`)** dari **AI Worker Python**.

---

## Fitur Utama
- **Dashboard Real-Time (4 Parameter Aktif):** Gauge kategori kualitas udara (`Baik` Hijau, `Sedang` Kuning, `Buruk` Merah — berdasarkan kondisi terburuk), 4 kartu sensor (**CO2 / MH-Z19C**, **Indeks Debu / Sharp**, **Suhu / DHT11**, **Kelembapan / DHT11**), serta badge otomatis **`Mode Simulasi`** jika `device_id` diawali `sim-`.
- **Deteksi Status & Kesehatan Sensor Lengkap:**
  - Membedakan status **Online**, **Koneksi Tidak Stabil** (*grace period* ~20 detik), **ESP32 Offline**, dan **HP Terputus dari Broker**.
  - **Timer Countdown Warm-Up** otomatis mengikuti `warmup_rem_s` & `warmup_total_s` dari ESP32 (60 detik untuk MH-Z19C).
  - Deteksi per sensor (`sensor_ok`): menampilkan peringatan **"No data, check the sensor"** jika salah satu sensor terlepas.
  - **Gatekeeper Header `IAQ-RTOS/1.1`:** Memverifikasi checksum FNV-1a, dedup QoS 1, dan *replay guard* berbasis nomor urut & timestamp (otomatis mendeteksi ESP32 restart tanpa perlu membuka ulang aplikasi).
- **Prediksi AI (1–6 Jam):** Kurva interaktif `P50` dengan rentang ketidakpastian `P10–P90` untuk **CO2** dan **Debu**, ringkasan risiko, dan tombol pemicu prediksi manual.
- **Riwayat & Cache Offline:** Grafik tren historis dari REST API FastAPI yang tersimpan lokal via **Drift SQLite (`schemaVersion = 2`)** agar tetap bisa diakses saat offline.
- **Notifikasi Lokal & Pengaturan Fleksibel:** Notifikasi via `flutter_local_notifications` tanpa Firebase, penyimpanan kredensial terenkripsi (`flutter_secure_storage`), preset 1-klik **Broker Publik (`1883`)** / **HiveMQ Cloud TLS (`8883`)**, serta Mode Terang & Gelap.

---

## Cara Menjalankan

```powershell
cd flutter_app
flutter pub get
flutter run
```

Untuk verifikasi analisis kode dan pengujian unit/widget:
```powershell
dart analyze
flutter test
```

---

## Topik MQTT & Contoh Payload JSON

Samakan pengaturan di tab **Pengaturan** aplikasi dengan konfigurasi firmware ESP32:
- **Telemetri:** `iaq_rido/<device_id>/telemetry` *(contoh: `iaq_rido/esp32-01/telemetry`)*
- **Status (Retained / LWT):** `iaq_rido/<device_id>/status`
- **Peringatan:** `iaq_rido/<device_id>/alert`
- **Prediksi AI (Retained):** `iaq_rido/<device_id>/ai/forecast`
- **Perintah:** `iaq_rido/<device_id>/cmd`

Contoh payload telemetri yang diterima aplikasi:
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
