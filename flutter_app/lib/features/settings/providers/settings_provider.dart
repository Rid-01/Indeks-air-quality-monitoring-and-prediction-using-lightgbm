import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/constants/iaq_defaults.dart';
import '../../../core/database/local_cache_db.dart';
import '../../../core/models/iaq_models.dart';
import '../../../core/network/iaq_api_client.dart';
import '../../../core/network/mqtt_client_service.dart';
import '../../../core/storage/secure_settings_storage.dart';

/// Core infrastructure providers.
final secureStorageProvider = Provider<SecureSettingsStorage>((ref) {
  return const SecureSettingsStorage();
});

final localCacheDbProvider = Provider<LocalCacheDatabase>((ref) {
  final db = LocalCacheDatabase();
  ref.onDispose(() {
    db.close();
  });
  return db;
});

final apiClientProvider = Provider<IaqApiClient>((ref) {
  return IaqApiClient();
});

final mqttServiceProvider = Provider<MqttClientService>((ref) {
  final service = MqttClientService();
  ref.onDispose(service.dispose);
  return service;
});

/// Emits true once initial encrypted settings have finished loading from storage.
final settingsLoadedProvider = StateProvider<bool>((ref) => false);

/// Manages persisted MQTT broker credentials, device_id, API URL, and theme mode.
class SettingsNotifier extends StateNotifier<AppSettings> {
  final SecureSettingsStorage _storage;
  final Ref _ref;

  SettingsNotifier(this._storage, this._ref) : super(const AppSettings()) {
    _load();
  }

  Future<void> _load() async {
    final loaded = await _storage.loadSettings();
    if (mounted) {
      state = loaded;
      _ref.read(settingsLoadedProvider.notifier).state = true;
    }
  }

  Future<void> updateSettings(AppSettings next) async {
    state = next;
    await _storage.saveSettings(next);
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    final next = state.copyWith(themeMode: mode);
    state = next;
    await _storage.saveSettings(next);
  }

  Future<void> setNotificationsEnabled(bool enabled) async {
    final next = state.copyWith(notificationsEnabled: enabled);
    state = next;
    await _storage.saveSettings(next);
  }
}

final settingsProvider =
    StateNotifierProvider<SettingsNotifier, AppSettings>((ref) {
  final storage = ref.watch(secureStorageProvider);
  return SettingsNotifier(storage, ref);
});

/// Manages shared IAQ threshold limits and syncs updates to FastAPI & ESP32 MQTT `/cmd`.
class ThresholdsNotifier extends StateNotifier<ThresholdConfig> {
  final SecureSettingsStorage _storage;
  final IaqApiClient _api;
  final MqttClientService _mqtt;
  final Ref _ref;

  ThresholdsNotifier(this._storage, this._api, this._mqtt, this._ref)
      : super(const ThresholdConfig()) {
    _init();
  }

  Future<void> _init() async {
    final local = await _storage.loadThresholds();
    if (mounted) state = local;
  }

  Future<void> pullFromServer() async {
    final apiUrl = _ref.read(settingsProvider).apiBaseUrl;
    try {
      final remote = await _api.fetchThresholds(apiUrl);
      if (mounted) {
        state = remote;
        await _storage.saveThresholds(remote);
      }
    } catch (_) {
      // Offline from laptop server: keep local thresholds
    }
  }

  Future<String> saveAndSync(ThresholdConfig next) async {
    state = next;
    await _storage.saveThresholds(next);

    final settings = _ref.read(settingsProvider);
    final cmdTopic = IaqDefaults.commandTopic(
      settings.topicPrefix,
      settings.deviceId,
    );
    final sentMqtt = _mqtt.publishJson(cmdTopic, next.toMqttCmdPayload());

    bool sentApi = false;
    try {
      final remote = await _api.updateThresholds(
        rawBaseUrl: settings.apiBaseUrl,
        config: next,
        deviceId: settings.deviceId,
      );
      state = remote;
      await _storage.saveThresholds(remote);
      sentApi = true;
    } catch (_) {
      sentApi = false;
    }

    if (sentApi && sentMqtt) {
      return 'Ambang batas disimpan & disinkronkan ke Server Laptop serta MQTT ESP32!';
    } else if (sentMqtt) {
      return 'Ambang batas disimpan di HP & dikirim via MQTT ke ESP32 (Server Laptop offline).';
    } else if (sentApi) {
      return 'Ambang batas disimpan di HP & Server Laptop (MQTT sedang tidak terhubung).';
    }
    return 'Ambang batas disimpan secara lokal di HP.';
  }

  Future<String> resetToDefaults() async {
    return saveAndSync(const ThresholdConfig());
  }
}

final thresholdsProvider =
    StateNotifierProvider<ThresholdsNotifier, ThresholdConfig>((ref) {
  return ThresholdsNotifier(
    ref.watch(secureStorageProvider),
    ref.watch(apiClientProvider),
    ref.watch(mqttServiceProvider),
    ref,
  );
});
