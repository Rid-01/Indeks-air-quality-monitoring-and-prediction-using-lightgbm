# Laporan Evaluasi Model Prediksi Kualitas Udara (Horizon 1–6 Jam)

- **Device ID:** `sim-01`
- **Versi Model Aktif:** `lightgbm_v2`
- **Jumlah Data Latih Valid:** `720` jam (~30.0 hari)
- **Skema Validasi:** `TimeSeriesSplit (5-fold expanding window, tanpa kebocoran masa depan)`
- **Strategi Multi-Horizon:** *Direct Multi-Horizon* (`2 parameter × 6 horizon × 3 kuantil = 36 model LightGBM`)
- **Fitur Input (4 Sensor Parameter):** `eco2_ppm` (MH-Z19C), `temp_c` (DHT11), `rh` (DHT11), dan `dust_ugm3` (Sharp GP2Y1010AU0F)

## 1. Tabel Perbandingan Rata-Rata Metrik (Seluruh Horizon 1–6 Jam)

| Parameter | Model | MAE | RMSE | MAPE (%) | Cakupan P10–P90 (%) |
|---|---|---:|---:|---:|---:|
| CO2 / eCO2 (ppm) | Persistence | 510.178 | 718.187 | 34.59% | - |
| CO2 / eCO2 (ppm) | Seasonal Naive (24h) | 293.449 | 519.878 | 20.03% | - |
| CO2 / eCO2 (ppm) | Random Forest | 218.716 | 355.309 | 13.77% | - |
| CO2 / eCO2 (ppm) | **LightGBM (P50)** | **201.261** | **341.361** | **12.56%** | 61.59% |
| Indeks Debu / PM2.5 (µg/m³ est.) | Persistence | 6.517 | 9.698 | 27.39% | - |
| Indeks Debu / PM2.5 (µg/m³ est.) | Seasonal Naive (24h) | 4.880 | 7.909 | 20.16% | - |
| Indeks Debu / PM2.5 (µg/m³ est.) | Random Forest | 4.276 | 6.276 | 17.90% | - |
| Indeks Debu / PM2.5 (µg/m³ est.) | **LightGBM (P50)** | **3.602** | **6.064** | **13.53%** | 58.38% |

## 2. Grafik Evaluasi yang Dihasilkan

1. `figures/01_perbandingan_model_metrik.png` — Perbandingan MAE, RMSE, dan MAPE antar metode.
2. `figures/02_error_per_horizon.png` — Kenaikan RMSE pada horizon 1 hingga 6 jam ke depan.
3. `figures/03_contoh_prediksi_p10_p90.png` — Contoh prediksi aktual vs P50 dan pita ketidakpastian P10–P90.
4. `figures/04_feature_importance_lightgbm.png` — Peringkat fitur lag, rolling, tren, siklus waktu, dan suhu/RH.

> **Catatan Metodologis:** Evaluasi di atas dilakukan pada dataset sintetis 30 hari dengan dinamika
> fisik *mass-balance* okupansi ruangan, siklus diurnal/akhir pekan, dan lonjakan sporadis TVOC/debu.
> Nilai metrik numerik perlu divalidasi ulang saat perangkat ESP32 mengumpulkan data sensor riil >= 7 hari.
