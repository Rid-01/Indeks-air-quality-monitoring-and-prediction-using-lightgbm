import 'package:flutter/material.dart';
import '../constants/iaq_defaults.dart';

/// Supported IAQ categories on the internal project scale (non-ISPU).
enum IaqCategory {
  baik('Baik', 0),
  sedang('Sedang', 1),
  buruk('Buruk', 2);

  final String label;
  final int rank;
  const IaqCategory(this.label, this.rank);

  static IaqCategory fromLabel(String? raw) {
    switch (raw?.trim()) {
      case 'Buruk':
        return IaqCategory.buruk;
      case 'Sedang':
        return IaqCategory.sedang;
      case 'Baik':
      default:
        return IaqCategory.baik;
    }
  }
}

/// Active 4 sensor parameters displayed in cards & detail charts:
/// `eco2` (MH-Z19C), `dust` (Sharp GP2Y1010AU0F), `temp` (DHT11), and `rh` (DHT11).
enum SensorMetricType {
  eco2(
    key: 'eco2_ppm',
    title: 'CO2 (MH-Z19C)',
    unit: 'ppm',
    description:
        'Konsentrasi gas karbon dioksida (CO2) hasil pengukuran inframerah NDIR Winsen MH-Z19C via UART1 (9600 bps). Berkorelasi langsung dengan kepadatan orang dan sirkulasi ventilasi ruangan.',
  ),
  dust(
    key: 'dust_ugm3',
    title: 'Indeks Debu (µg/m³ estimasi)',
    unit: 'µg/m³ est.',
    description:
        'Estimasi optik kepadatan debu / PM2.5 menggunakan Sharp GP2Y1010AU0F (pulsa LED IR 320µs, sampling 280µs, kompensasi baseline udara bersih).',
  ),
  temp(
    key: 'temp_c',
    title: 'Suhu Ruangan',
    unit: '°C',
    description:
        'Suhu udara ambien dari sensor DHT11 (GPIO 15, interval pembacaan aman ≥ 2 detik). Digunakan juga sebagai fitur lingkungan pada model prediksi AI LightGBM.',
  ),
  rh(
    key: 'rh',
    title: 'Kelembapan (RH)',
    unit: '%',
    description:
        'Kelembapan relatif udara dari sensor DHT11 (GPIO 15). Digunakan bersama suhu sebagai fitur lingkungan pada model prediksi AI LightGBM.',
  );

  final String key;
  final String title;
  final String unit;
  final String description;

  const SensorMetricType({
    required this.key,
    required this.title,
    required this.unit,
    required this.description,
  });
}

/// Configurable threshold limits shared across Flutter, AI Worker, and ESP32.
class ThresholdConfig {
  final double eco2GoodMax;
  final double eco2ModerateMax;
  final double dustGoodMax;
  final double dustModerateMax;

  const ThresholdConfig({
    this.eco2GoodMax = IaqDefaults.eco2GoodMax,
    this.eco2ModerateMax = IaqDefaults.eco2ModerateMax,
    this.dustGoodMax = IaqDefaults.dustGoodMax,
    this.dustModerateMax = IaqDefaults.dustModerateMax,
  });

  ThresholdConfig copyWith({
    double? eco2GoodMax,
    double? eco2ModerateMax,
    double? dustGoodMax,
    double? dustModerateMax,
  }) {
    return ThresholdConfig(
      eco2GoodMax: eco2GoodMax ?? this.eco2GoodMax,
      eco2ModerateMax: eco2ModerateMax ?? this.eco2ModerateMax,
      dustGoodMax: dustGoodMax ?? this.dustGoodMax,
      dustModerateMax: dustModerateMax ?? this.dustModerateMax,
    );
  }

  /// Evaluate single metric category according to internal IAQ rules.
  IaqCategory classifyMetric(SensorMetricType metric, double value) {
    switch (metric) {
      case SensorMetricType.eco2:
        if (value < eco2GoodMax) return IaqCategory.baik;
        if (value <= eco2ModerateMax) return IaqCategory.sedang;
        return IaqCategory.buruk;
      case SensorMetricType.dust:
        if (value < dustGoodMax) return IaqCategory.baik;
        if (value <= dustModerateMax) return IaqCategory.sedang;
        return IaqCategory.buruk;
      case SensorMetricType.temp:
      case SensorMetricType.rh:
        return IaqCategory.baik;
    }
  }

  /// Compute overall IAQ category as the WORST category across connected pollutant parameters.
  ({IaqCategory overall, List<String> triggers}) evaluateWorst({
    double? eco2,
    double? dust,
  }) {
    final entries = <String, IaqCategory>{
      if (eco2 != null) 'CO2': classifyMetric(SensorMetricType.eco2, eco2),
      if (dust != null) 'Debu': classifyMetric(SensorMetricType.dust, dust),
    };

    var worst = IaqCategory.baik;
    for (final cat in entries.values) {
      if (cat.rank > worst.rank) worst = cat;
    }

    final triggers = entries.entries
        .where((e) => e.value == worst && worst != IaqCategory.baik)
        .map((e) => e.key)
        .toList();

    return (overall: worst, triggers: triggers);
  }

  factory ThresholdConfig.fromApiJson(Map<String, dynamic> json) {
    final params = (json['parameters'] as Map<String, dynamic>?) ?? json;
    Map<String, dynamic>? p(String k) => params[k] as Map<String, dynamic>?;

    return ThresholdConfig(
      eco2GoodMax:
          (p('eco2_ppm')?['good_max'] as num?)?.toDouble() ??
          IaqDefaults.eco2GoodMax,
      eco2ModerateMax:
          (p('eco2_ppm')?['moderate_max'] as num?)?.toDouble() ??
          IaqDefaults.eco2ModerateMax,
      dustGoodMax:
          (p('dust_ugm3')?['good_max'] as num?)?.toDouble() ??
          IaqDefaults.dustGoodMax,
      dustModerateMax:
          (p('dust_ugm3')?['moderate_max'] as num?)?.toDouble() ??
          IaqDefaults.dustModerateMax,
    );
  }

  Map<String, dynamic> toApiUpdatePayload(String deviceId) {
    return {
      'device_id': deviceId,
      'parameters': {
        'eco2_ppm': {
          'good_max': eco2GoodMax,
          'moderate_max': eco2ModerateMax,
        },
        'dust_ugm3': {
          'good_max': dustGoodMax,
          'moderate_max': dustModerateMax,
        },
      },
    };
  }

  Map<String, dynamic> toMqttCmdPayload() {
    return {
      'cmd': 'set_thresholds',
      'ts': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'thresholds': toApiUpdatePayload(''),
    };
  }
}

/// Real-time 4-feature telemetry sample received from ESP32 (MH-Z19C + DHT11 + Sharp) or simulator.
class TelemetryData {
  final String deviceId;
  final int ts;
  final String fw;
  final bool valid;
  final int? warmupRemainingSec;
  final int warmupTotalSec;
  final bool mhz19cOk;
  final bool dht11Ok;
  final bool dustOk;
  final double tempC;
  final double rh;
  final double eco2Ppm;
  final double dustUgm3;
  final int wifiRssi;
  final DateTime receivedAt;

  const TelemetryData({
    required this.deviceId,
    required this.ts,
    required this.fw,
    required this.valid,
    this.warmupRemainingSec,
    this.warmupTotalSec = 180,
    this.mhz19cOk = true,
    this.dht11Ok = true,
    this.dustOk = true,
    required this.tempC,
    required this.rh,
    required this.eco2Ppm,
    required this.dustUgm3,
    required this.wifiRssi,
    required this.receivedAt,
  });

  bool isMetricOk(SensorMetricType type) {
    switch (type) {
      case SensorMetricType.eco2:
        return mhz19cOk;
      case SensorMetricType.dust:
        return dustOk;
      case SensorMetricType.temp:
      case SensorMetricType.rh:
        return dht11Ok;
    }
  }

  bool get anySensorMissing => !mhz19cOk || !dht11Ok || !dustOk;
  bool get allSensorsMissing => !mhz19cOk && !dht11Ok && !dustOk;

  List<String> get missingSensorNames => [
        if (!mhz19cOk) 'MH-Z19C',
        if (!dht11Ok) 'DHT11',
        if (!dustOk) 'Sharp Debu',
      ];

  /// Parses canonical keys (`eco2_ppm`, `temp_c`, `rh`, `dust_ugm3`) and short aliases (`eco2`, `temp`, `hum`, `pm25`/`dust`).
  factory TelemetryData.fromJson(
    Map<String, dynamic> json, {
    String fallbackDeviceId = 'esp32-01',
  }) {
    final nowEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    bool hasNonNullKey(List<String> keys) {
      for (final k in keys) {
        if (json.containsKey(k) && json[k] != null) return true;
      }
      return false;
    }

    bool hasExplicitNullKey(List<String> keys) {
      for (final k in keys) {
        if (json.containsKey(k) && json[k] == null) return true;
      }
      return false;
    }

    double readDouble(List<String> keys, [double fallback = 0.0]) {
      for (final k in keys) {
        final v = json[k];
        if (v is num) return v.toDouble();
        if (v is String) {
          final parsed = double.tryParse(v);
          if (parsed != null) return parsed;
        }
      }
      return fallback;
    }

    int readInt(List<String> keys, [int fallback = 0]) {
      for (final k in keys) {
        final v = json[k];
        if (v is num) return v.round();
        if (v is String) {
          final parsed = int.tryParse(v);
          if (parsed != null) return parsed;
        }
      }
      return fallback;
    }

    final sensorOkMap = json['sensor_ok'] is Map<String, dynamic>
        ? (json['sensor_ok'] as Map<String, dynamic>)
        : null;

    final mhzOk = sensorOkMap?['mhz19c'] is bool
        ? (sensorOkMap!['mhz19c'] as bool)
        : (sensorOkMap?['ens160'] is bool
            ? (sensorOkMap!['ens160'] as bool)
            : (!hasExplicitNullKey(['eco2_ppm', 'eco2', 'co2']) &&
                hasNonNullKey(['eco2_ppm', 'eco2', 'co2'])));

    final dhtOk = sensorOkMap?['dht11'] is bool
        ? (sensorOkMap!['dht11'] as bool)
        : (sensorOkMap?['aht21'] is bool
            ? (sensorOkMap!['aht21'] as bool)
            : (!hasExplicitNullKey(['temp_c', 'temp', 'rh', 'hum']) &&
                hasNonNullKey(['temp_c', 'temp', 'rh', 'hum'])));

    final dstOk = sensorOkMap?['dust'] is bool
        ? (sensorOkMap!['dust'] as bool)
        : (!hasExplicitNullKey(['dust_ugm3', 'dust', 'pm25']) &&
            hasNonNullKey(['dust_ugm3', 'dust', 'pm25']));

    final rawValid = json['valid'];
    final isValid = (rawValid == null
            ? true
            : (rawValid == true || rawValid == 1 || rawValid == 'true')) &&
        mhzOk &&
        dhtOk &&
        dstOk;

    int rawTs = readInt(['ts', 'timestamp'], nowEpoch);
    if (rawTs > 9999999999) {
      rawTs = rawTs ~/ 1000;
    }
    if (rawTs < 1000000000) {
      rawTs = nowEpoch;
    }

    final int? parsedWarmupRem =
        json.containsKey('warmup_rem_s') && json['warmup_rem_s'] != null
            ? readInt(['warmup_rem_s'], 0).clamp(0, 7200)
            : null;
    final int parsedWarmupTotal =
        readInt(['warmup_total_s'], 180).clamp(1, 7200);

    return TelemetryData(
      deviceId: (json['device_id'] ?? fallbackDeviceId).toString(),
      ts: rawTs,
      fw: (json['fw'] ?? '2.0.0').toString(),
      valid: isValid,
      warmupRemainingSec: parsedWarmupRem,
      warmupTotalSec: parsedWarmupTotal,
      mhz19cOk: mhzOk,
      dht11Ok: dhtOk,
      dustOk: dstOk,
      tempC: readDouble(['temp_c', 'temp', 'temperature'], 0.0),
      rh: readDouble(['rh', 'hum', 'humidity'], 0.0),
      eco2Ppm: readDouble(['eco2_ppm', 'eco2', 'co2'], 0.0),
      dustUgm3: readDouble(['dust_ugm3', 'dust', 'pm25'], 0.0),
      wifiRssi: readInt(['wifi_rssi', 'rssi'], -60),
      receivedAt: DateTime.now(),
    );
  }

  double valueFor(SensorMetricType type) {
    switch (type) {
      case SensorMetricType.eco2:
        return eco2Ppm;
      case SensorMetricType.dust:
        return dustUgm3;
      case SensorMetricType.temp:
        return tempC;
      case SensorMetricType.rh:
        return rh;
    }
  }
}

/// P10 / P50 / P90 probabilistic prediction triple.
class QuantileBand {
  final double p10;
  final double p50;
  final double p90;

  const QuantileBand({
    required this.p10,
    required this.p50,
    required this.p90,
  });

  factory QuantileBand.fromJson(Map<String, dynamic> json) {
    return QuantileBand(
      p10: (json['p10'] as num?)?.toDouble() ?? 0.0,
      p50: (json['p50'] as num?)?.toDouble() ?? 0.0,
      p90: (json['p90'] as num?)?.toDouble() ?? 0.0,
    );
  }

  Map<String, dynamic> toJson() => {'p10': p10, 'p50': p50, 'p90': p90};
}

/// Single forecast horizon item (h_hours = 1..6) for CO2 (`eco2`) and Dust/PM2.5 (`dust`).
class ForecastHorizonItem {
  final int hHours;
  final QuantileBand eco2;
  final QuantileBand dust;
  final IaqCategory category;

  const ForecastHorizonItem({
    required this.hHours,
    required this.eco2,
    required this.dust,
    required this.category,
  });

  factory ForecastHorizonItem.fromJson(Map<String, dynamic> json) {
    return ForecastHorizonItem(
      hHours: (json['h_hours'] as num?)?.toInt() ?? 1,
      eco2: QuantileBand.fromJson(
        (json['eco2'] as Map<String, dynamic>?) ?? const {},
      ),
      dust: QuantileBand.fromJson(
        (json['dust'] as Map<String, dynamic>?) ??
            (json['pm25'] as Map<String, dynamic>?) ??
            const {},
      ),
      category: IaqCategory.fromLabel(json['category']?.toString()),
    );
  }

  QuantileBand bandFor(SensorMetricType metric) {
    switch (metric) {
      case SensorMetricType.dust:
        return dust;
      case SensorMetricType.eco2:
      case SensorMetricType.temp:
      case SensorMetricType.rh:
        return eco2;
    }
  }
}

/// Complete 1-6 hour AI forecast payload from MQTT or FastAPI.
class ForecastData {
  final String deviceId;
  final int generatedAt;
  final String model;
  final String status; // "ok" | "pretrained" | "learning" | "no_data"
  final String? message;
  final String? trainedOn;
  final int? ownValidHours;
  final List<ForecastHorizonItem> horizons;

  const ForecastData({
    required this.deviceId,
    required this.generatedAt,
    required this.model,
    required this.status,
    this.message,
    this.trainedOn,
    this.ownValidHours,
    required this.horizons,
  });

  bool get isLearning => status.toLowerCase() == 'learning';
  bool get isPretrained => status.toLowerCase() == 'pretrained';
  bool get isNoData =>
      status.toLowerCase() == 'no_data' || horizons.isEmpty;

  factory ForecastData.fromJson(Map<String, dynamic> json) {
    final rawList = (json['horizons'] as List<dynamic>?) ?? const [];
    final parsed = rawList
        .whereType<Map<String, dynamic>>()
        .map(ForecastHorizonItem.fromJson)
        .toList()
      ..sort((a, b) => a.hHours.compareTo(b.hHours));

    return ForecastData(
      deviceId: (json['device_id'] ?? IaqDefaults.defaultDeviceId).toString(),
      generatedAt: (json['generated_at'] as num?)?.toInt() ??
          (DateTime.now().millisecondsSinceEpoch ~/ 1000),
      model: (json['model'] ?? 'none').toString(),
      status: (json['status'] ?? 'no_data').toString(),
      message: json['message']?.toString(),
      trainedOn: json['trained_on']?.toString(),
      ownValidHours: (json['own_valid_hours'] as num?)?.toInt(),
      horizons: parsed,
    );
  }
}

/// Historical 4-feature data point supporting both raw and hourly aggregated REST/cache records.
class HistoryPoint {
  final int ts;
  final double tempC;
  final double rh;
  final double eco2Ppm;
  final double dustUgm3;
  final IaqCategory category;

  const HistoryPoint({
    required this.ts,
    required this.tempC,
    required this.rh,
    required this.eco2Ppm,
    required this.dustUgm3,
    required this.category,
  });

  factory HistoryPoint.fromApiJson(Map<String, dynamic> json) {
    final ts = (json['hour_ts'] ?? json['ts'] ?? 0) as num;
    final temp = (json['temp_c_mean'] ?? json['temp_c'] ?? json['temp'] ?? 0) as num;
    final rh = (json['rh_mean'] ?? json['rh'] ?? json['hum'] ?? 0) as num;
    final eco2 = (json['eco2_mean'] ?? json['eco2_ppm'] ?? json['eco2'] ?? 400) as num;
    final dust = (json['dust_mean'] ?? json['dust_ugm3'] ?? json['dust'] ?? json['pm25'] ?? 0) as num;

    return HistoryPoint(
      ts: ts.toInt(),
      tempC: temp.toDouble(),
      rh: rh.toDouble(),
      eco2Ppm: eco2.toDouble(),
      dustUgm3: dust.toDouble(),
      category: IaqCategory.fromLabel(json['category']?.toString()),
    );
  }

  double valueFor(SensorMetricType type) {
    switch (type) {
      case SensorMetricType.eco2:
        return eco2Ppm;
      case SensorMetricType.dust:
        return dustUgm3;
      case SensorMetricType.temp:
        return tempC;
      case SensorMetricType.rh:
        return rh;
    }
  }
}

/// Alert event logged when IAQ crosses threshold boundaries.
class AlertLogItem {
  final String deviceId;
  final int ts;
  final IaqCategory category;
  final IaqCategory prevCategory;
  final List<String> triggers;
  final String message;

  const AlertLogItem({
    required this.deviceId,
    required this.ts,
    required this.category,
    required this.prevCategory,
    required this.triggers,
    required this.message,
  });

  factory AlertLogItem.fromJson(
    Map<String, dynamic> json, {
    String fallbackDeviceId = 'sim-01',
  }) {
    final rawTriggers = json['triggers'];
    final triggersList = rawTriggers is List
        ? rawTriggers.map((e) => e.toString()).toList()
        : <String>[];

    return AlertLogItem(
      deviceId: (json['device_id'] ?? fallbackDeviceId).toString(),
      ts: (json['ts'] as num?)?.toInt() ??
          (DateTime.now().millisecondsSinceEpoch ~/ 1000),
      category: IaqCategory.fromLabel(json['category']?.toString()),
      prevCategory: IaqCategory.fromLabel(json['prev_category']?.toString()),
      triggers: triggersList,
      message: (json['message'] ?? 'Perubahan status kualitas udara').toString(),
    );
  }
}

/// Persisted user settings (MQTT credentials stored securely via flutter_secure_storage).
class AppSettings {
  final String mqttHost;
  final int mqttPort;
  final bool mqttUseTls;
  final String mqttUsername;
  final String mqttPassword;
  final String topicPrefix;
  final String deviceId;
  final String apiBaseUrl;
  final ThemeMode themeMode;
  final bool notificationsEnabled;

  const AppSettings({
    this.mqttHost = IaqDefaults.defaultPublicBroker,
    this.mqttPort = IaqDefaults.defaultPublicPort,
    this.mqttUseTls = false,
    this.mqttUsername = '',
    this.mqttPassword = '',
    this.topicPrefix = IaqDefaults.defaultTopicPrefix,
    this.deviceId = IaqDefaults.defaultDeviceId,
    this.apiBaseUrl = IaqDefaults.defaultApiBaseUrl,
    this.themeMode = ThemeMode.system,
    this.notificationsEnabled = true,
  });

  bool get isSimulationMode => deviceId.trim().toLowerCase().startsWith('sim-');

  AppSettings copyWith({
    String? mqttHost,
    int? mqttPort,
    bool? mqttUseTls,
    String? mqttUsername,
    String? mqttPassword,
    String? topicPrefix,
    String? deviceId,
    String? apiBaseUrl,
    ThemeMode? themeMode,
    bool? notificationsEnabled,
  }) {
    return AppSettings(
      mqttHost: mqttHost ?? this.mqttHost,
      mqttPort: mqttPort ?? this.mqttPort,
      mqttUseTls: mqttUseTls ?? this.mqttUseTls,
      mqttUsername: mqttUsername ?? this.mqttUsername,
      mqttPassword: mqttPassword ?? this.mqttPassword,
      topicPrefix: topicPrefix ?? this.topicPrefix,
      deviceId: deviceId ?? this.deviceId,
      apiBaseUrl: apiBaseUrl ?? this.apiBaseUrl,
      themeMode: themeMode ?? this.themeMode,
      notificationsEnabled: notificationsEnabled ?? this.notificationsEnabled,
    );
  }
}
