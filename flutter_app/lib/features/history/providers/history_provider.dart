import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/database/local_cache_db.dart';
import '../../../core/models/iaq_models.dart';
import '../../../core/network/iaq_api_client.dart';
import '../../settings/providers/settings_provider.dart';

/// Selectable historical time windows for the History screen.
enum HistoryRange {
  h1Raw(label: '1 Jam', resolution: 'raw', hours: 1, limit: 120),
  h6(label: '6 Jam', resolution: 'hourly', hours: 6, limit: 24),
  h24(label: '24 Jam', resolution: 'hourly', hours: 24, limit: 48),
  d7(label: '7 Hari', resolution: 'hourly', hours: 168, limit: 200),
  d30(label: '30 Hari', resolution: 'hourly', hours: 720, limit: 740);

  final String label;
  final String resolution;
  final int hours;
  final int limit;

  const HistoryRange({
    required this.label,
    required this.resolution,
    required this.hours,
    required this.limit,
  });
}

class HistoryState {
  final HistoryRange range;
  final SensorMetricType metric;
  final List<HistoryPoint> points;
  final bool isLoading;
  final bool isOfflineCache;
  final String? infoMessage;

  const HistoryState({
    this.range = HistoryRange.h24,
    this.metric = SensorMetricType.eco2,
    this.points = const [],
    this.isLoading = false,
    this.isOfflineCache = false,
    this.infoMessage,
  });

  HistoryState copyWith({
    HistoryRange? range,
    SensorMetricType? metric,
    List<HistoryPoint>? points,
    bool? isLoading,
    bool? isOfflineCache,
    String? infoMessage,
    bool clearInfo = false,
  }) {
    return HistoryState(
      range: range ?? this.range,
      metric: metric ?? this.metric,
      points: points ?? this.points,
      isLoading: isLoading ?? this.isLoading,
      isOfflineCache: isOfflineCache ?? this.isOfflineCache,
      infoMessage: clearInfo ? null : (infoMessage ?? this.infoMessage),
    );
  }
}

class HistoryNotifier extends StateNotifier<HistoryState> {
  final LocalCacheDatabase _db;
  final IaqApiClient _api;
  final Ref _ref;

  HistoryNotifier(this._db, this._api, this._ref)
      : super(const HistoryState()) {
    loadHistory();
  }

  Future<void> setRange(HistoryRange next) async {
    if (state.range == next) return;
    state = state.copyWith(range: next);
    await loadHistory();
  }

  void setMetric(SensorMetricType next) {
    state = state.copyWith(metric: next);
  }

  Future<void> loadHistory() async {
    final settings = _ref.read(settingsProvider);
    final r = state.range;
    state = state.copyWith(isLoading: true, clearInfo: true);

    try {
      final remote = await _api.fetchHistory(
        rawBaseUrl: settings.apiBaseUrl,
        deviceId: settings.deviceId,
        resolution: r.resolution,
        hours: r.hours,
        limit: r.limit,
      );
      try {
        await _db.cacheHistoryPoints(
          deviceId: settings.deviceId,
          resolution: r.resolution,
          points: remote,
        );
      } catch (_) {}

      if (mounted) {
        state = state.copyWith(
          points: remote,
          isLoading: false,
          isOfflineCache: false,
          clearInfo: true,
        );
      }
    } catch (_) {
      // Fallback to Drift local SQLite cache (includes live MQTT packets cached on phone!)
      try {
        final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        var cached = await _db.getCachedHistory(
          deviceId: settings.deviceId,
          resolution: r.resolution,
          sinceTs: nowSec - r.hours * 3600,
          limit: r.limit,
        );
        // If hourly cache is empty during pure ESP32->MQTT direct test, show cached raw points!
        if (cached.isEmpty && r.resolution == 'hourly') {
          cached = await _db.getCachedHistory(
            deviceId: settings.deviceId,
            resolution: 'raw',
            sinceTs: nowSec - r.hours * 3600,
            limit: r.limit,
          );
        }
        if (mounted) {
          state = state.copyWith(
            points: cached,
            isLoading: false,
            isOfflineCache: true,
            infoMessage: cached.isNotEmpty
                ? 'Menampilkan data cache lokal Drift (Server REST Laptop belum terhubung).'
                : 'Belum ada riwayat tersimpan. Nyalakan Server AI Worker di laptop atau biarkan MQTT mengumpulkan sampel.',
          );
        }
      } catch (_) {
        if (mounted) {
          state = state.copyWith(
            points: const [],
            isLoading: false,
            isOfflineCache: true,
            infoMessage: 'Tidak dapat memuat riwayat dari server maupun cache.',
          );
        }
      }
    }
  }
}

final historyProvider =
    StateNotifierProvider<HistoryNotifier, HistoryState>((ref) {
  return HistoryNotifier(
    ref.watch(localCacheDbProvider),
    ref.watch(apiClientProvider),
    ref,
  );
});
