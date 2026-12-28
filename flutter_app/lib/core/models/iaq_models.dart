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

/// Identifiers for individual sensor parameters displayed in cards & detail charts.
enum SensorMetricType {
  eco2(
    key: 'eco2_ppm',
    title: 'eCO2',
    unit: 'ppm',
    description:
        'Estimasi ekuivalen karbon dioksida dari sensor ENS160 (dikompensasi suhu & RH AHT21). Berkorelasi erat dengan kepadatan orang dan ventilasi ruangan.',
  ),
  tvoc(
    key: 'tvoc_ppb',
    title: 'TVOC',
    unit: 'ppb',
    description:
        'Total senyawa organik volatil (uap masakan, semprotan parfum/disinfektan, cat, atau pembersih ruangan) yang dideteksi sensor ENS160.',
  ),
  dust(
    key: 'dust_ugm3',
    title: 'Indeks Debu (µg/m³ estimasi)',
    unit: 'µg/m³ est.',
    description:
        'Estimasi optik kepadatan debu menggunakan Sharp GP2Y1010AU0F (pulsa LED IR 320µs, sampling 280µs, kompensasi baseline udara bersih). Bukan instrumen referensi PM2.5 standar.',
  ),
  aqiUba(
    key: 'aqi_uba',
    title: 'AQI-UBA (ENS160)',
    unit: 'Skala 1–5',
    description:
        'Indeks kualitas udara dalam ruangan skala UBA Jerman (1=Sangat Baik, 2=Baik, 3=Sedang, 4=Buruk, 5=Sangat Buruk) langsung dari register chip ENS160.',
  ),
  temp(
    key: 'temp_c',
    title: 'Suhu Ruangan',
    unit: '°C',
    description:
        'Suhu udara ambien dari sensor AHT21. Dikirim ke ENS160 setiap pembacaan untuk kompensasi sensitivitas gas.',
  ),
  rh(
    key: 'rh',
    title: 'Kelembapan (RH)',
    unit: '%',
    description:
        'Kelembapan relatif udara dari sensor AHT21. Digunakan untuk kompensasi silang kelembapan pada sensor ENS160.',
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
  final double tvocGoodMax;
  final double tvocModerateMax;
  final double dustGoodMax;
  final double dustModerateMax;
  final int aqiGoodMax;
  final int aqiModerateMax;

  const ThresholdConfig({
    this.eco2GoodMax = IaqDefaults.eco2GoodMax,
    this.eco2ModerateMax = IaqDefaults.eco2ModerateMax,
    this.tvocGoodMax = IaqDefaults.tvocGoodMax,
    this.tvocModerateMax = IaqDefaults.tvocModerateMax,
    this.dustGoodMax = IaqDefaults.dustGoodMax,
    this.dustModerateMax = IaqDefaults.dustModerateMax,
    this.aqiGoodMax = IaqDefaults.aqiGoodMax,
    this.aqiModerateMax = IaqDefaults.aqiModerateMax,
  });

  ThresholdConfig copyWith({
    double? eco2GoodMax,
    double? eco2ModerateMax,
    double? tvocGoodMax,
    double? tvocModerateMax,
    double? dustGoodMax,
    double? dustModerateMax,
    int? aqiGoodMax,
    int? aqiModerateMax,
  }) {
    return ThresholdConfig(
      eco2GoodMax: eco2GoodMax ?? this.eco2GoodMax,
      eco2ModerateMax: eco2ModerateMax ?? this.eco2ModerateMax,
      tvocGoodMax: tvocGoodMax ?? this.tvocGoodMax,
      tvocModerateMax: tvocModerateMax ?? this.tvocModerateMax,
      dustGoodMax: dustGoodMax ?? this.dustGoodMax,
      dustModerateMax: dustModerateMax ?? this.dustModerateMax,
      aqiGoodMax: aqiGoodMax ?? this.aqiGoodMax,
      aqiModerateMax: aqiModerateMax ?? this.aqiModerateMax,
    );
  }

  /// Evaluate single metric category according to internal IAQ rules.
  IaqCategory classifyMetric(SensorMetricType metric, double value) {
    switch (metric) {
      case SensorMetricType.eco2:
        if (value < eco2GoodMax) return IaqCategory.baik;
        if (value <= eco2ModerateMax) return IaqCategory.sedang;
        return IaqCategory.buruk;
      case SensorMetricType.tvoc:
        if (value < tvocGoodMax) return IaqCategory.baik;
        if (value <= tvocModerateMax) return IaqCategory.sedang;
        return IaqCategory.buruk;
      case SensorMetricType.dust:
        if (value < dustGoodMax) return IaqCategory.baik;
        if (value <= dustModerateMax) return IaqCategory.sedang;
        return IaqCategory.buruk;
      case SensorMetricType.aqiUba:
        if (value <= aqiGoodMax) return IaqCategory.baik;
        if (value <= aqiModerateMax) return IaqCategory.sedang;
        return IaqCategory.buruk;
      case SensorMetricType.temp:
      case SensorMetricType.rh:
        return IaqCategory.baik;
    }
  }

  /// Compute overall IAQ category as the WORST category across connected parameters only.
  ({IaqCategory overall, List<String> triggers}) evaluateWorst({
    double? eco2,
    double? tvoc,
    double? dust,
    int? aqiUba,
  }) {
    final entries = <String, IaqCategory>{
      if (eco2 != null) 'eCO2': classifyMetric(SensorMetricType.eco2, eco2),
      if (tvoc != null) 'TVOC': classifyMetric(SensorMetricType.tvoc, tvoc),
      if (dust != null) 'Debu': classifyMetric(SensorMetricType.dust, dust),
      if (aqiUba != null)
        'AQI-UBA': classifyMetric(SensorMetricType.aqiUba, aqiUba.toDouble()),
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
    final params =
        (json['parameters'] as Map<String, dynamic>?) ?? json;
    Map<String, dynamic>? p(String k) => params[k] as Map<String, dynamic>?;

    return ThresholdConfig(
      eco2GoodMax:
          (p('eco2_ppm')?['good_max'] as num?)?.toDouble() ??
          IaqDefaults.eco2GoodMax,
      eco2ModerateMax:
          (p('eco2_ppm')?['moderate_max'] as num?)?.toDouble() ??
          IaqDefaults.eco2ModerateMax,
      tvocGoodMax:
          (p('tvoc_ppb')?['good_max'] as num?)?.toDouble() ??
          IaqDefaults.tvocGoodMax,
      tvocModerateMax:
          (p('tvoc_ppb')?['moderate_max'] as num?)?.toDouble() ??
          IaqDefaults.tvocModerateMax,
      dustGoodMax:
          (p('dust_ugm3')?['good_max'] as num?)?.toDouble() ??
          IaqDefaults.dustGoodMax,
      dustModerateMax:
          (p('dust_ugm3')?['moderate_max'] as num?)?.toDouble() ??
          IaqDefaults.dustModerateMax,
      aqiGoodMax:
          (p('aqi_uba')?['good_max'] as num?)?.toInt() ??
          IaqDefaults.aqiGoodMax,
      aqiModerateMax:
          (p('aqi_uba')?['moderate_max'] as num?)?.toInt() ??
          IaqDefaults.aqiModerateMax,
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
        'tvoc_ppb': {
          'good_max': tvocGoodMax,
          'moderate_max': tvocModerateMax,
        },
        'dust_ugm3': {
          'good_max': dustGoodMax,
          'moderate_max': dustModerateMax,
        },
        'aqi_uba': {
          'good_max': aqiGoodMax,
          'moderate_max': aqiModerateMax,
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

/// Real-time telemetry sample received from ESP32 or device_simulator.py.
/// Tracks per-sensor hardware health (`ens160Ok`, `aht21Ok`, `dustOk`) so unplugged
/// sensors display "No data, check the sensor" instead of misleading placeholder values.
class TelemetryData {
  final String deviceId;
  final int ts;
  final String fw;
  final bool valid;
  final int? warmupRemainingSec;
  final int warmupTotalSec;
  final bool ens160Ok;
  final bool aht21Ok;
  final bool dustOk;
  final double tempC;
  final double rh;
  final double eco2Ppm;
  final double tvocPpb;
  final int aqiUba;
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
    this.ens160Ok = true,
    this.aht21Ok = true,
    this.dustOk = true,
    required this.tempC,
    required this.rh,
    required this.eco2Ppm,
    required this.tvocPpb,
    required this.aqiUba,
    required this.dustUgm3,
    required this.wifiRssi,
    required this.receivedAt,
  });

  bool isMetricOk(SensorMetricType type) {
    switch (type) {
      case SensorMetricType.eco2:
      case SensorMetricType.tvoc:
      case SensorMetricType.aqiUba:
        return ens160Ok;
      case SensorMetricType.dust:
        return dustOk;
      case SensorMetricType.temp:
      case SensorMetricType.rh:
        return aht21Ok;
    }
  }

  bool get anySensorMissing => !ens160Ok || !aht21Ok || !dustOk;
  bool get allSensorsMissing => !ens160Ok && !aht21Ok && !dustOk;

  List<String> get missingSensorNames => [
        if (!ens160Ok) 'ENS160',
        if (!aht21Ok) 'AHT21',
        if (!dustOk) 'Sharp Debu',
      ];

  /// Accepts canonical keys, short aliases, and nullable values / `sensor_ok` flags for unplugged sensors.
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

    final ensOk = sensorOkMap?['ens160'] is bool
        ? (sensorOkMap!['ens160'] as bool)
        : (!hasExplicitNullKey(['eco2_ppm', 'eco2', 'tvoc_ppb', 'tvoc']) &&
            hasNonNullKey(['eco2_ppm', 'eco2', 'tvoc_ppb', 'tvoc']));

    final ahtOk = sensorOkMap?['aht21'] is bool
        ? (sensorOkMap!['aht21'] as bool)
        : (!hasExplicitNullKey(['temp_c', 'temp', 'rh', 'hum']) &&
            hasNonNullKey(['temp_c', 'temp', 'rh', 'hum']));

    final dstOk = sensorOkMap?['dust'] is bool
        ? (sensorOkMap!['dust'] as bool)
        : (!hasExplicitNullKey(['dust_ugm3', 'dust', 'pm25']) &&
            hasNonNullKey(['dust_ugm3', 'dust', 'pm25']));

    final rawValid = json['valid'];
    final isValid = (rawValid == null
            ? true
            : (rawValid == true || rawValid == 1 || rawValid == 'true')) &&
        ensOk &&
        ahtOk &&
        dstOk;

    int rawTs = readInt(['ts', 'timestamp'], nowEpoch);
    if (rawTs > 9999999999) {
      rawTs = rawTs ~/ 1000;
    }
    if (rawTs < 1000000000) {
      rawTs = nowEpoch;
    }

    final int? parsedWarmupRem = json.containsKey('warmup_rem_s') &&
            json['warmup_rem_s'] != null
        ? readInt(['warmup_rem_s'], 0).clamp(0, 7200)
        : null;
    final int parsedWarmupTotal =
        readInt(['warmup_total_s'], 180).clamp(1, 7200);

    return TelemetryData(
      deviceId: (json['device_id'] ?? fallbackDeviceId).toString(),
      ts: rawTs,
      fw: (json['fw'] ?? '1.0.0').toString(),
      valid: isValid,
      warmupRemainingSec: parsedWarmupRem,
      warmupTotalSec: parsedWarmupTotal,
      ens160Ok: ensOk,
      aht21Ok: ahtOk,
      dustOk: dstOk,
      tempC: readDouble(['temp_c', 'temp', 'temperature'], 0.0),
      rh: readDouble(['rh', 'hum', 'humidity'], 0.0),
      eco2Ppm: readDouble(['eco2_ppm', 'eco2', 'co2'], 0.0),
      tvocPpb: readDouble(['tvoc_ppb', 'tvoc', 'voc'], 0.0),
      aqiUba: readInt(['aqi_uba', 'aqi'], 1).clamp(1, 5),
      dustUgm3: readDouble(['dust_ugm3', 'dust', 'pm25'], 0.0),
      wifiRssi: readInt(['wifi_rssi', 'rssi'], -60),
      receivedAt: DateTime.now(),
    );
  }

  double valueFor(SensorMetricType type) {
    switch (type) {
      case SensorMetricType.eco2:
        return eco2Ppm;
      case SensorMetricType.tvoc:
        return tvocPpb;
      case SensorMetricType.dust:
        return dustUgm3;
      case SensorMetricType.aqiUba:
        return aqiUba.toDouble();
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

/// Single forecast horizon item (h_hours = 1..6).
class ForecastHorizonItem {
  final int hHours;
  final QuantileBand eco2;
  final QuantileBand tvoc;
  final QuantileBand dust;
  final IaqCategory category;

  const ForecastHorizonItem({
    required this.hHours,
    required this.eco2,
    required this.tvoc,
    required this.dust,
    required this.category,
  });

  factory ForecastHorizonItem.fromJson(Map<String, dynamic> json) {
    return ForecastHorizonItem(
      hHours: (json['h_hours'] as num?)?.toInt() ?? 1,
      eco2: QuantileBand.fromJson(
        (json['eco2'] as Map<String, dynamic>?) ?? const {},
      ),
      tvoc: QuantileBand.fromJson(
        (json['tvoc'] as Map<String, dynamic>?) ?? const {},
      ),
      dust: QuantileBand.fromJson(
        (json['dust'] as Map<String, dynamic>?) ?? const {},
      ),
      category: IaqCategory.fromLabel(json['category']?.toString()),
    );
  }

  QuantileBand bandFor(SensorMetricType metric) {
    switch (metric) {
      case SensorMetricType.tvoc:
        return tvoc;
      case SensorMetricType.dust:
        return dust;
      case SensorMetricType.eco2:
      default:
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
  final String? trainedOn; // device_id whose dataset trained the model
  final int? ownValidHours; // valid hourly buckets collected from this device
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

  /// LightGBM trained on synthetic data, fed with this device's real readings.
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

/// Historical data point supporting both raw and hourly aggregated REST/cache records.
class HistoryPoint {
  final int ts;
  final double tempC;
  final double rh;
  final double eco2Ppm;
  final double tvocPpb;
  final double dustUgm3;
  final int aqiUba;
  final IaqCategory category;

  const HistoryPoint({
    required this.ts,
    required this.tempC,
    required this.rh,
    required this.eco2Ppm,
    required this.tvocPpb,
    required this.dustUgm3,
    required this.aqiUba,
    required this.category,
  });

  factory HistoryPoint.fromApiJson(Map<String, dynamic> json) {
    final ts = (json['hour_ts'] ?? json['ts'] ?? 0) as num;
    final temp = (json['temp_c_mean'] ?? json['temp_c'] ?? 0) as num;
    final rh = (json['rh_mean'] ?? json['rh'] ?? 0) as num;
    final eco2 = (json['eco2_mean'] ?? json['eco2_ppm'] ?? 400) as num;
    final tvoc = (json['tvoc_mean'] ?? json['tvoc_ppb'] ?? 0) as num;
    final dust = (json['dust_mean'] ?? json['dust_ugm3'] ?? 0) as num;
    final aqi = (json['aqi_uba_max'] ?? json['aqi_uba'] ?? 1) as num;

    return HistoryPoint(
      ts: ts.toInt(),
      tempC: temp.toDouble(),
      rh: rh.toDouble(),
      eco2Ppm: eco2.toDouble(),
      tvocPpb: tvoc.toDouble(),
      dustUgm3: dust.toDouble(),
      aqiUba: aqi.toInt(),
      category: IaqCategory.fromLabel(json['category']?.toString()),
    );
  }

  double valueFor(SensorMetricType type) {
    switch (type) {
      case SensorMetricType.eco2:
        return eco2Ppm;
      case SensorMetricType.tvoc:
        return tvocPpb;
      case SensorMetricType.dust:
        return dustUgm3;
      case SensorMetricType.aqiUba:
        return aqiUba.toDouble();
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

  /// Rule from spec: display "Mode Simulasi" badge whenever device_id starts with "sim-".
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
