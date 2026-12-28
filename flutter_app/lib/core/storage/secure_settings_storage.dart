import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../constants/iaq_defaults.dart';
import '../models/iaq_models.dart';

/// Encrypted local storage for MQTT credentials, API endpoint, and IAQ thresholds.
class SecureSettingsStorage {
  static const _kHost = 'iaq_mqtt_host';
  static const _kPort = 'iaq_mqtt_port';
  static const _kTls = 'iaq_mqtt_tls';
  static const _kUser = 'iaq_mqtt_user';
  static const _kPass = 'iaq_mqtt_pass';
  static const _kPrefix = 'iaq_topic_prefix';
  static const _kDeviceId = 'iaq_device_id';
  static const _kApiUrl = 'iaq_api_base_url';
  static const _kTheme = 'iaq_theme_mode';
  static const _kNotif = 'iaq_notifications_enabled';
  static const _kThresholds = 'iaq_thresholds_json';

  final FlutterSecureStorage _storage;

  const SecureSettingsStorage([
    this._storage = const FlutterSecureStorage(),
  ]);

  Future<AppSettings> loadSettings() async {
    try {
      final all = await _storage.readAll();
      final host = all[_kHost]?.trim();
      final port = int.tryParse(all[_kPort] ?? '');
      final tlsRaw = all[_kTls];
      final themeRaw = all[_kTheme];
      final notifRaw = all[_kNotif];

      final resolvedPort = port ?? IaqDefaults.defaultPublicPort;
      final resolvedTls = tlsRaw != null
          ? tlsRaw == 'true'
          : (resolvedPort == 8883);

      ThemeMode themeMode = ThemeMode.system;
      if (themeRaw == 'dark') themeMode = ThemeMode.dark;
      if (themeRaw == 'light') themeMode = ThemeMode.light;

      return AppSettings(
        mqttHost: (host != null && host.isNotEmpty)
            ? host
            : IaqDefaults.defaultPublicBroker,
        mqttPort: resolvedPort,
        mqttUseTls: resolvedTls,
        mqttUsername: all[_kUser] ?? '',
        mqttPassword: all[_kPass] ?? '',
        topicPrefix: (all[_kPrefix]?.trim().isNotEmpty ?? false)
            ? all[_kPrefix]!.trim()
            : IaqDefaults.defaultTopicPrefix,
        deviceId: (all[_kDeviceId]?.trim().isNotEmpty ?? false)
            ? all[_kDeviceId]!.trim()
            : IaqDefaults.defaultDeviceId,
        apiBaseUrl: (all[_kApiUrl]?.trim().isNotEmpty ?? false)
            ? all[_kApiUrl]!.trim()
            : IaqDefaults.defaultApiBaseUrl,
        themeMode: themeMode,
        notificationsEnabled: notifRaw == null ? true : (notifRaw == 'true'),
      );
    } catch (_) {
      return const AppSettings();
    }
  }

  Future<void> saveSettings(AppSettings s) async {
    try {
      final themeStr = switch (s.themeMode) {
        ThemeMode.dark => 'dark',
        ThemeMode.light => 'light',
        ThemeMode.system => 'system',
      };
      await Future.wait([
        _storage.write(key: _kHost, value: s.mqttHost.trim()),
        _storage.write(key: _kPort, value: s.mqttPort.toString()),
        _storage.write(key: _kTls, value: s.mqttUseTls.toString()),
        _storage.write(key: _kUser, value: s.mqttUsername.trim()),
        _storage.write(key: _kPass, value: s.mqttPassword),
        _storage.write(key: _kPrefix, value: s.topicPrefix.trim()),
        _storage.write(key: _kDeviceId, value: s.deviceId.trim()),
        _storage.write(key: _kApiUrl, value: s.apiBaseUrl.trim()),
        _storage.write(key: _kTheme, value: themeStr),
        _storage.write(key: _kNotif, value: s.notificationsEnabled.toString()),
      ]);
    } catch (_) {
      // Ignore platform channel errors inside headless widget tests
    }
  }

  Future<ThresholdConfig> loadThresholds() async {
    try {
      final raw = await _storage.read(key: _kThresholds);
      if (raw == null || raw.isEmpty) return const ThresholdConfig();
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      return ThresholdConfig.fromApiJson(decoded);
    } catch (_) {
      return const ThresholdConfig();
    }
  }

  Future<void> saveThresholds(ThresholdConfig cfg) async {
    try {
      final jsonStr = jsonEncode(cfg.toApiUpdatePayload(''));
      await _storage.write(key: _kThresholds, value: jsonStr);
    } catch (_) {}
  }
}
