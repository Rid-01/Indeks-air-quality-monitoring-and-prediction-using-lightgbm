# Aplikasi Flutter — Monitoring & Prediksi Kualitas Udara Dalam Ruangan (Tahap C)

Aplikasi mobile/desktop berbasis **Flutter + Riverpod** (arsitektur *feature-first*) untuk memantau kualitas udara *real-time* dari **ESP32 / Simulator** via **MQTT** dan menampilkan prediksi **1–6 jam ke depan (LightGBM P10/P50/P90)** dari **AI Worker Python**.

## Fitur Utama
- **Dashboard Real-Time:** Gauge kategori kualitas udara (`Baik` Hijau, `Sedang` Kuning, `Buruk` Merah — dari parameter terburuk), kartu `eCO2`, `TVOC`, `Indeks Debu (µg/m³ estimasi)`, `AQI-UBA`, `Suhu`, `RH`, indikator `Online/Offline`, serta badge otomatis **`Mode Simulasi`** jika `device_id` diawali `sim-`.
- **Penanganan State Lengkap:** *Connecting*, *Broker/Device Offline*, *Data Basi (>30 detik)*, *Warm-Up Sensor (`valid: false`)*, dan *Cold-Start AI (`status: "learning"`)*.
- **Fleksibel untuk Uji Koneksi ESP32:** Mendukung **HiveMQ Cloud (TLS Port 8883 + Username/Password)** sekaligus **Broker Publik (`broker.hivemq.com` Port 1883)** lewat preset 1-klik di menu **Pengaturan**, lengkap dengan kotak diagnostik topik dan tombol **Tes Loopback MQTT**.
- **Cache Offline Lokal (Drift SQLite) & Penyimpanan Terenkripsi (`flutter_secure_storage`)**.
- **Notifikasi Lokal (`flutter_local_notifications`)** tanpa Firebase/FCM.
- **Mode Terang & Mode Gelap (Dark Mode)**.

## Cara Menjalankan
```powershell
cd "E:\APPIoT\flutter_apptubesiot"
flutter pub get
flutter run
```

## Format Topik & JSON untuk Tes Koneksi dari ESP32
Samakan pengaturan di menu **Pengaturan** aplikasi dengan kode ESP32 Anda:
- **Topik Telemetri:** `iaq_rido/<device_id>/telemetry` *(contoh: `iaq_rido/esp32-01/telemetry`)*
- **Topik Status (Retained/LWT):** `iaq_rido/<device_id>/status` -> `"online"` atau `{"status":"online"}`
- **Contoh Payload JSON Telemetri:**
```json
{
  "device_id": "esp32-01",
  "ts": 1734300000,
  "fw": "1.0.0",
  "valid": true,
  "temp_c": 27.6,
  "rh": 64.2,
  "eco2_ppm": 620,
  "tvoc_ppb": 145,
  "aqi_uba": 2,
  "dust_ugm3": 21.5,
  "wifi_rssi": -56
}
```
*(Catatan: Jika NTP pada ESP32 belum diset saat uji awal, field `ts` boleh dikosongkan/0 dan aplikasi akan menempelkan jam HP otomatis).*
