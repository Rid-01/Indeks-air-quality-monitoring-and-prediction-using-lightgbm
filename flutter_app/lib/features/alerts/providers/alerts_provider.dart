import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/database/local_cache_db.dart';
import '../../../core/models/iaq_models.dart';
import '../../../core/network/iaq_api_client.dart';
import '../../../core/notifications/local_notification_service.dart';
import '../../settings/providers/settings_provider.dart';

class AlertsState {
  final List<AlertLogItem> items;
  final IaqCategory? filterCategory;
  final bool isLoading;
  final bool syncedWithServer;

  const AlertsState({
    this.items = const [],
    this.filterCategory,
    this.isLoading = false,
    this.syncedWithServer = false,
  });

  List<AlertLogItem> get filteredItems {
    if (filterCategory == null) return items;
    return items.where((e) => e.category == filterCategory).toList();
  }

  AlertsState copyWith({
    List<AlertLogItem>? items,
    IaqCategory? filterCategory,
    bool clearFilter = false,
    bool? isLoading,
    bool? syncedWithServer,
  }) {
    return AlertsState(
      items: items ?? this.items,
      filterCategory:
          clearFilter ? null : (filterCategory ?? this.filterCategory),
      isLoading: isLoading ?? this.isLoading,
      syncedWithServer: syncedWithServer ?? this.syncedWithServer,
    );
  }
}

class AlertsNotifier extends StateNotifier<AlertsState> {
  final LocalCacheDatabase _db;
  final IaqApiClient _api;
  final Ref _ref;

  AlertsNotifier(this._db, this._api, this._ref) : super(const AlertsState()) {
    refresh();
  }

  Future<void> refresh() async {
    final settings = _ref.read(settingsProvider);
    state = state.copyWith(isLoading: true);

    List<AlertLogItem> localItems = const [];
    try {
      localItems = await _db.getCachedAlerts(deviceId: settings.deviceId);
      if (mounted && localItems.isNotEmpty) {
        state = state.copyWith(items: localItems);
      }
    } catch (_) {}

    try {
      final remote = await _api.fetchAlerts(
        rawBaseUrl: settings.apiBaseUrl,
        deviceId: settings.deviceId,
      );
      for (final item in remote) {
        try {
          await _db.insertAlert(item);
        } catch (_) {}
      }
      final merged = await _db.getCachedAlerts(deviceId: settings.deviceId);
      if (mounted) {
        state = state.copyWith(
          items: merged.isNotEmpty ? merged : remote,
          isLoading: false,
          syncedWithServer: true,
        );
      }
    } catch (_) {
      if (mounted) {
        state = state.copyWith(
          items: localItems,
          isLoading: false,
          syncedWithServer: false,
        );
      }
    }
  }

  Future<void> ingestLiveAlert(
    AlertLogItem alert, {
    required bool triggerNotification,
  }) async {
    try {
      await _db.insertAlert(alert);
    } catch (_) {}

    // Deduplicate against top entry within 5 seconds
    final exists = state.items.any(
      (e) =>
          e.category == alert.category &&
          (e.ts - alert.ts).abs() <= 5 &&
          e.deviceId == alert.deviceId,
    );
    if (!exists && mounted) {
      final updated = [alert, ...state.items];
      if (updated.length > 200) updated.removeLast();
      state = state.copyWith(items: updated);
    }

    if (triggerNotification &&
        (alert.category == IaqCategory.buruk ||
            alert.category == IaqCategory.sedang)) {
      await LocalNotificationService.instance.notifyAlert(alert);
    }
  }

  void setFilter(IaqCategory? cat) {
    if (cat == null) {
      state = state.copyWith(clearFilter: true);
    } else {
      state = state.copyWith(filterCategory: cat);
    }
  }

  Future<void> clearLocalAlerts() async {
    final deviceId = _ref.read(settingsProvider).deviceId;
    try {
      await _db.clearAlerts(deviceId);
    } catch (_) {}
    if (mounted) {
      state = state.copyWith(items: const []);
    }
  }
}

final alertsProvider =
    StateNotifierProvider<AlertsNotifier, AlertsState>((ref) {
  return AlertsNotifier(
    ref.watch(localCacheDbProvider),
    ref.watch(apiClientProvider),
    ref,
  );
});
