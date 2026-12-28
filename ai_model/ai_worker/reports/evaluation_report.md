# Laporan Evaluasi Model Prediksi Kualitas Udara (Horizon 1–6 Jam)

- **Device ID:** `sim-01`
- **Versi Model Aktif:** `lightgbm_v1`
- **Jumlah Data Latih Valid:** `720` jam (~30.0 hari)
- **Skema Validasi:** `TimeSeriesSplit (5-fold expanding window, tanpa kebocoran masa depan)`
- **Strategi Multi-Horizon:** *Direct Multi-Horizon* (`3 parameter × 6 horizon × 3 kuantil = 54 model LightGBM`)

## 1. Tabel Perbandingan Rata-Rata Metrik (Seluruh Horizon 1–6 Jam)

| Parameter | Model | MAE | RMSE | MAPE (%) | Cakupan P10–P90 (%) |
|---|---|---:|---:|---:|---:|
| eCO2 (ppm) | Persistence | 523.900 | 729.620 | 35.85% | - |
| eCO2 (ppm) | Seasonal Naive (24h) | 291.150 | 508.081 | 20.13% | - |
| eCO2 (ppm) | Random Forest | 183.270 | 312.167 | 11.20% | - |
| eCO2 (ppm) | **LightGBM (P50)** | **188.932** | **321.355** | **12.07%** | 58.96% |
| TVOC (ppb) | Persistence | 62.473 | 95.815 | 45.45% | - |
| TVOC (ppb) | Seasonal Naive (24h) | 45.763 | 78.623 | 31.13% | - |
| TVOC (ppb) | Random Forest | 42.856 | 63.411 | 32.10% | - |
| TVOC (ppb) | **LightGBM (P50)** | **33.534** | **61.612** | **20.17%** | 59.24% |
| Indeks Debu (µg/m³ est.) | Persistence | 6.615 | 9.765 | 28.19% | - |
| Indeks Debu (µg/m³ est.) | Seasonal Naive (24h) | 4.749 | 8.070 | 19.05% | - |
| Indeks Debu (µg/m³ est.) | Random Forest | 3.713 | 5.927 | 15.14% | - |
| Indeks Debu (µg/m³ est.) | **LightGBM (P50)** | **3.169** | **5.839** | **11.49%** | 62.55% |

## 2. Grafik Evaluasi yang Dihasilkan

1. `figures/01_perbandingan_model_metrik.png` — Perbandingan MAE, RMSE, dan MAPE antar metode.
2. `figures/02_error_per_horizon.png` — Kenaikan RMSE pada horizon 1 hingga 6 jam ke depan.
3. `figures/03_contoh_prediksi_p10_p90.png` — Contoh prediksi aktual vs P50 dan pita ketidakpastian P10–P90.
4. `figures/04_feature_importance_lightgbm.png` — Peringkat fitur lag, rolling, tren, siklus waktu, dan suhu/RH.

> **Catatan Metodologis:** Evaluasi di atas dilakukan pada dataset sintetis 30 hari dengan dinamika
> fisik *mass-balance* okupansi ruangan, siklus diurnal/akhir pekan, dan lonjakan sporadis TVOC/debu.
> Nilai metrik numerik perlu divalidasi ulang saat perangkat ESP32 mengumpulkan data sensor riil >= 7 hari.
