import 'package:dio/dio.dart';
import '../models/iaq_models.dart';

/// Health check summary returned by the Python FastAPI server on the laptop.
class ServerHealthStatus {
  final bool reachable;
  final bool mqttConnected;
  final String? activeModel;
  final int availableHours;
  final String message;

  const ServerHealthStatus({
    required this.reachable,
    this.mqttConnected = false,
    this.activeModel,
    this.availableHours = 0,
    required this.message,
  });
}

/// Dio REST client talking to the Python FastAPI AI Worker (`GET /health`, `/history`, `/forecast/latest`, `/alerts`, `/thresholds`).
class IaqApiClient {
  final Dio _dio;

  IaqApiClient([Dio? dio])
      : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 4),
                receiveTimeout: const Duration(seconds: 8),
                sendTimeout: const Duration(seconds: 5),
                headers: {'Accept': 'application/json'},
              ),
            );

  static String normalizeBaseUrl(String raw) {
    var url = raw.trim();
    if (url.isEmpty) return '';
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'http://$url';
    }
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    return url;
  }

  Future<ServerHealthStatus> checkHealth(
    String rawBaseUrl,
    String deviceId,
  ) async {
    final base = normalizeBaseUrl(rawBaseUrl);
    if (base.isEmpty) {
      return const ServerHealthStatus(
        reachable: false,
        message: 'Alamat REST API laptop belum diisi.',
      );
    }
    try {
      final res = await _dio.get<Map<String, dynamic>>('$base/health');
      final data = res.data ?? const {};
      final hoursMap =
          (data['hourly_hours_available'] as Map<String, dynamic>?) ?? const {};
      final hours = (hoursMap[deviceId] as num?)?.toInt() ?? 0;
      final model = data['active_model']?.toString();
      final mqttOk = data['mqtt_connected'] == true;

      return ServerHealthStatus(
        reachable: true,
        mqttConnected: mqttOk,
        activeModel: model,
        availableHours: hours,
        message:
            'Terhubung ke AI Worker! Model: ${model ?? "cold-start"}, Data valid: $hours jam.',
      );
    } catch (e) {
      return ServerHealthStatus(
        reachable: false,
        message:
            'Server laptop ($base) tidak terjangkau. Pastikan `python -m app.main` menyala & satu jaringan Wi-Fi.',
      );
    }
  }

  Future<(ForecastData, Map<String, dynamic>)> fetchLatestForecast({
    required String rawBaseUrl,
    required String deviceId,
  }) async {
    final base = normalizeBaseUrl(rawBaseUrl);
    final res = await _dio.get<Map<String, dynamic>>(
      '$base/forecast/latest',
      queryParameters: {'device_id': deviceId},
    );
    final json = res.data ?? const {};
    return (ForecastData.fromJson(json), json);
  }

  Future<(ForecastData, Map<String, dynamic>)> triggerForecast({
    required String rawBaseUrl,
    required String deviceId,
    bool retrain = false,
  }) async {
    final base = normalizeBaseUrl(rawBaseUrl);
    final res = await _dio.post<Map<String, dynamic>>(
      '$base/forecast/trigger',
      queryParameters: {
        'device_id': deviceId,
        'retrain': retrain,
      },
    );
    final json = res.data ?? const {};
    return (ForecastData.fromJson(json), json);
  }

  Future<List<HistoryPoint>> fetchHistory({
    required String rawBaseUrl,
    required String deviceId,
    required String resolution,
    required int hours,
    int limit = 720,
  }) async {
    final base = normalizeBaseUrl(rawBaseUrl);
    final res = await _dio.get<Map<String, dynamic>>(
      '$base/history',
      queryParameters: {
        'device_id': deviceId,
        'resolution': resolution,
        'hours': hours,
        'limit': limit,
      },
    );
    final items = (res.data?['items'] as List<dynamic>?) ?? const [];
    return items
        .whereType<Map<String, dynamic>>()
        .map(HistoryPoint.fromApiJson)
        .toList();
  }

  Future<List<AlertLogItem>> fetchAlerts({
    required String rawBaseUrl,
    required String deviceId,
    int limit = 100,
  }) async {
    final base = normalizeBaseUrl(rawBaseUrl);
    final res = await _dio.get<Map<String, dynamic>>(
      '$base/alerts',
      queryParameters: {
        'device_id': deviceId,
        'limit': limit,
      },
    );
    final items = (res.data?['items'] as List<dynamic>?) ?? const [];
    return items
        .whereType<Map<String, dynamic>>()
        .map((e) => AlertLogItem.fromJson(e, fallbackDeviceId: deviceId))
        .toList();
  }

  Future<ThresholdConfig> fetchThresholds(String rawBaseUrl) async {
    final base = normalizeBaseUrl(rawBaseUrl);
    final res = await _dio.get<Map<String, dynamic>>('$base/thresholds');
    return ThresholdConfig.fromApiJson(res.data ?? const {});
  }

  Future<ThresholdConfig> updateThresholds({
    required String rawBaseUrl,
    required ThresholdConfig config,
    required String deviceId,
  }) async {
    final base = normalizeBaseUrl(rawBaseUrl);
    final res = await _dio.put<Map<String, dynamic>>(
      '$base/thresholds',
      data: config.toApiUpdatePayload(deviceId),
    );
    final updatedJson =
        (res.data?['thresholds'] as Map<String, dynamic>?) ?? const {};
    return ThresholdConfig.fromApiJson(updatedJson);
  }
}
