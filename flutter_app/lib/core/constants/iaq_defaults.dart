import 'package:flutter/material.dart';

/// Shared constants, internal IAQ scale thresholds, and MQTT topic builders.
class IaqDefaults {
  IaqDefaults._();

  // Default broker configuration (user can switch between HiveMQ Cloud 8883 & Public 1883 in Settings)
  static const String defaultPublicBroker = 'broker.hivemq.com';
  static const int defaultPublicPort = 1883;
  static const int defaultTlsPort = 8883;
  static const String defaultTopicPrefix = 'iaq_rido';
  static const String defaultDeviceId = 'sim-01';
  static const String defaultApiBaseUrl = 'http://localhost:8000';

  // Data staleness threshold in seconds (> 30s triggers "Data Basi" warning banner)
  static const int staleDataSeconds = 30;

  // Grace period (~20s) before declaring ESP32 offline when recent telemetry arrived
  static const int offlineGraceSeconds = 20;

  // Consistent semantic category colors (Green, Yellow/Amber, Red)
  static const Color goodColor = Color(0xFF22C55E);
  static const Color moderateColor = Color(0xFFEAB308);
  static const Color badColor = Color(0xFFEF4444);

  // Default internal IAQ thresholds (can be customized in Settings & synced to Laptop/ESP32)
  static const double eco2GoodMax = 1000.0;
  static const double eco2ModerateMax = 1500.0;

  static const double tvocGoodMax = 220.0;
  static const double tvocModerateMax = 660.0;

  static const double dustGoodMax = 35.0;
  static const double dustModerateMax = 75.0;

  static const int aqiGoodMax = 2;
  static const int aqiModerateMax = 3;

  // MQTT Topic builders matching ESP32 firmware and Python AI Worker
  static String telemetryTopic(String prefix, String deviceId) =>
      '${_clean(prefix)}/$deviceId/telemetry';

  static String statusTopic(String prefix, String deviceId) =>
      '${_clean(prefix)}/$deviceId/status';

  static String alertTopic(String prefix, String deviceId) =>
      '${_clean(prefix)}/$deviceId/alert';

  static String forecastTopic(String prefix, String deviceId) =>
      '${_clean(prefix)}/$deviceId/ai/forecast';

  static String commandTopic(String prefix, String deviceId) =>
      '${_clean(prefix)}/$deviceId/cmd';

  static String _clean(String prefix) =>
      prefix.trim().replaceAll(RegExp(r'^/+|/+$'), '');
}
