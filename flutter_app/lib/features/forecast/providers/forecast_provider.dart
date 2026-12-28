import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/database/local_cache_db.dart';
import '../../../core/models/iaq_models.dart';
import '../../../core/network/iaq_api_client.dart';
import '../../settings/providers/settings_provider.dart';

class ForecastState {
  final ForecastData? forecast;
  final SensorMetricType selectedMetric;
  final bool isLoading;
  final String sourceLabel;
  final String? errorMessage;

  const ForecastState({
    this.forecast,
    this.selectedMetric = SensorMetricType.eco2,
    this.isLoading = false,
    this.sourceLabel = 'Belum ada data',
    this.errorMessage,
  });

  ForecastState copyWith({
    ForecastData? forecast,
    bool clearForecast = false,
    SensorMetricType? selectedMetric,
    bool? isLoading,
    String? sourceLabel,
    String? errorMessage,
    bool clearError = false,
  }) {
    return ForecastState(
      forecast: clearForecast ? null : (forecast ?? this.forecast),
      selectedMetric: selectedMetric ?? this.selectedMetric,
      isLoading: isLoading ?? this.isLoading,
      sourceLabel: sourceLabel ?? this.sourceLabel,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }
}

class ForecastNotifier extends StateNotifier<ForecastState> {
  final LocalCacheDatabase _db;
  final IaqApiClient _api;
  final Ref _ref;

  ForecastNotifier(this._db, this._api, this._ref)
      : super(const ForecastState()) {
    fetchLatest();
  }

  void selectMetric(SensorMetricType metric) {
    if (metric == SensorMetricType.eco2 ||
        metric == SensorMetricType.tvoc ||
        metric == SensorMetricType.dust) {
      state = state.copyWith(selectedMetric: metric);
    }
  }

  void clearAndReloadForDeviceSwitch() {
    state = state.copyWith(
      clearForecast: true,
      clearError: true,
      sourceLabel: 'Memuat perangkat baru...',
    );
    fetchLatest();
  }

  /// Receive retained forecast payload directly from MQTT topic `iaq_rido/{device_id}/ai/forecast`.
  Future<void> ingestMqttForecast(Map<String, dynamic> rawJson) async {
    final parsed = ForecastData.fromJson(rawJson);
    try {
      await _db.cacheForecast(parsed.deviceId, rawJson);
    } catch (_) {}
    if (mounted) {
      state = state.copyWith(
        forecast: parsed,
        sourceLabel: 'MQTT Retained Live',
        isLoading: false,
        clearError: true,
      );
    }
  }

  /// Fetch latest forecast from Laptop FastAPI, falling back gracefully to Drift offline cache.
  Future<void> fetchLatest({bool triggerRecalculate = false}) async {
    final settings = _ref.read(settingsProvider);
    state = state.copyWith(isLoading: true, clearError: true);

    try {
      final (data, rawJson) = triggerRecalculate
          ? await _api.triggerForecast(
              rawBaseUrl: settings.apiBaseUrl,
              deviceId: settings.deviceId,
            )
          : await _api.fetchLatestForecast(
              rawBaseUrl: settings.apiBaseUrl,
              deviceId: settings.deviceId,
            );
      try {
        await _db.cacheForecast(settings.deviceId, rawJson);
      } catch (_) {}

      if (mounted) {
        state = state.copyWith(
          forecast: data,
          isLoading: false,
          sourceLabel: 'REST API AI Worker',
          clearError: true,
        );
      }
      return;
    } catch (_) {
      // Attempt local Drift SQLite cache fallback
      try {
        final cached = await _db.getCachedForecast(settings.deviceId);
        if (cached != null && mounted) {
          state = state.copyWith(
            forecast: cached,
            isLoading: false,
            sourceLabel: 'Cache Lokal (Server Laptop Offline)',
            clearError: true,
          );
          return;
        }
      } catch (_) {}

      if (mounted) {
        state = state.copyWith(
          isLoading: false,
          errorMessage:
              'Belum menerima prediksi dari MQTT maupun REST API Laptop (${settings.apiBaseUrl}). '
              'Pastikan AI Worker Python menyala atau terhubung ke HiveMQ.',
        );
      }
    }
  }
}

final forecastProvider =
    StateNotifierProvider<ForecastNotifier, ForecastState>((ref) {
  return ForecastNotifier(
    ref.watch(localCacheDbProvider),
    ref.watch(apiClientProvider),
    ref,
  );
});
