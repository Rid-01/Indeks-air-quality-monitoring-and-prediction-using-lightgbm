import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import '../models/iaq_models.dart';

/// Local system notification manager (without Firebase/FCM) for IAQ threshold alerts.
class LocalNotificationService {
  LocalNotificationService._();
  static final LocalNotificationService instance = LocalNotificationService._();

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;
  DateTime? _lastAlertTime;
  int _notifIdCounter = 100;

  Future<void> init() async {
    if (_initialized || kIsWeb) return;
    try {
      const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
      const darwinInit = DarwinInitializationSettings(
        requestAlertPermission: true,
        requestBadgePermission: true,
        requestSoundPermission: true,
      );
      const linuxInit = LinuxInitializationSettings(
        defaultActionName: 'Buka Aplikasi',
      );

      const settings = InitializationSettings(
        android: androidInit,
        iOS: darwinInit,
        macOS: darwinInit,
        linux: linuxInit,
      );

      await _plugin.initialize(settings);

      // Request Android 13+ notification permission if running on Android
      final androidImpl = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      await androidImpl?.requestNotificationsPermission();

      _initialized = true;
    } catch (e) {
      debugPrint('[Notifications] Init skipped or unsupported on platform: $e');
    }
  }

  /// Show high-priority local notification when IAQ deteriorates to Sedang or Buruk.
  Future<void> notifyAlert(
    AlertLogItem alert, {
    bool force = false,
  }) async {
    if (!_initialized || kIsWeb) return;

    // Enforce 45-second anti-spam cooldown unless manually triggered from Settings
    final now = DateTime.now();
    if (!force &&
        _lastAlertTime != null &&
        now.difference(_lastAlertTime!).inSeconds < 45) {
      return;
    }
    _lastAlertTime = now;

    final isBuruk = alert.category == IaqCategory.buruk;
    final title = isBuruk
        ? 'PERINGATAN: Kualitas Udara BURUK!'
        : 'Perhatian: Kualitas Udara Sedang';

    const androidDetails = AndroidNotificationDetails(
      'iaq_alerts_channel',
      'Peringatan Kualitas Udara',
      channelDescription:
          'Notifikasi lokal saat eCO2, TVOC, atau Debu melebihi ambang batas aman.',
      importance: Importance.max,
      priority: Priority.high,
    );
    const details = NotificationDetails(
      android: androidDetails,
      iOS: DarwinNotificationDetails(),
    );

    try {
      _notifIdCounter = (_notifIdCounter + 1) % 9000 + 100;
      await _plugin.show(
        _notifIdCounter,
        title,
        alert.message,
        details,
      );
    } catch (e) {
      debugPrint('[Notifications] Failed to display notification: $e');
    }
  }
}
