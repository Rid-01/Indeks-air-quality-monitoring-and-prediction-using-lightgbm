import 'dart:convert';
import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:flutter/foundation.dart';
import '../models/iaq_models.dart';

/// Platform-aware local cache:
/// - On Android / Windows / iOS / Linux / macOS: uses native Drift SQLite (`_NativeDriftDb`).
/// - On Flutter Web (Chrome/Edge): uses zero-config in-memory cache so no wasm worker setup is required.
class LocalCacheDatabase {
  final _NativeDriftDb? _nativeDb;

  // Web in-memory fallback stores
  final Map<String, List<HistoryPoint>> _webHistory = {};
  final Map<String, Map<String, dynamic>> _webForecasts = {};
  final Map<String, List<AlertLogItem>> _webAlerts = {};

  LocalCacheDatabase([QueryExecutor? customExecutor])
      : _nativeDb = kIsWeb ? null : _NativeDriftDb(customExecutor);

  Future<void> close() async {
    await _nativeDb?.close();
  }

  Future<void> cacheHistoryPoints({
    required String deviceId,
    required String resolution,
    required List<HistoryPoint> points,
  }) async {
    if (points.isEmpty) return;
    if (kIsWeb || _nativeDb == null) {
      final key = '$deviceId|$resolution';
      final mapByTs = <int, HistoryPoint>{
        for (final p in (_webHistory[key] ?? const <HistoryPoint>[])) p.ts: p,
      };
      for (final p in points) {
        mapByTs[p.ts] = p;
      }
      final sorted = mapByTs.values.toList()
        ..sort((a, b) => a.ts.compareTo(b.ts));
      _webHistory[key] = sorted;
      return;
    }
    await _nativeDb.cacheHistoryPoints(
      deviceId: deviceId,
      resolution: resolution,
      points: points,
    );
  }

  Future<List<HistoryPoint>> getCachedHistory({
    required String deviceId,
    required String resolution,
    int? sinceTs,
    int limit = 720,
  }) async {
    if (kIsWeb || _nativeDb == null) {
      final key = '$deviceId|$resolution';
      final minTs = sinceTs ?? 0;
      final filtered = (_webHistory[key] ?? const <HistoryPoint>[])
          .where((p) => p.ts >= minTs)
          .toList();
      if (filtered.length <= limit) return filtered;
      return filtered.sublist(filtered.length - limit);
    }
    return _nativeDb.getCachedHistory(
      deviceId: deviceId,
      resolution: resolution,
      sinceTs: sinceTs,
      limit: limit,
    );
  }

  Future<void> cacheForecast(
    String deviceId,
    Map<String, dynamic> rawJson,
  ) async {
    if (kIsWeb || _nativeDb == null) {
      _webForecasts[deviceId] = Map<String, dynamic>.from(rawJson);
      return;
    }
    await _nativeDb.cacheForecast(deviceId, rawJson);
  }

  Future<ForecastData?> getCachedForecast(String deviceId) async {
    if (kIsWeb || _nativeDb == null) {
      final raw = _webForecasts[deviceId];
      return raw != null ? ForecastData.fromJson(raw) : null;
    }
    return _nativeDb.getCachedForecast(deviceId);
  }

  Future<void> insertAlert(AlertLogItem item) async {
    if (kIsWeb || _nativeDb == null) {
      final list = _webAlerts.putIfAbsent(item.deviceId, () => []);
      final exists = list.any(
        (e) => e.ts == item.ts && e.category == item.category,
      );
      if (!exists) {
        list.insert(0, item);
        if (list.length > 150) list.removeLast();
      }
      return;
    }
    await _nativeDb.insertAlert(item);
  }

  Future<List<AlertLogItem>> getCachedAlerts({
    required String deviceId,
    int limit = 150,
  }) async {
    if (kIsWeb || _nativeDb == null) {
      final list = _webAlerts[deviceId] ?? const <AlertLogItem>[];
      return list.take(limit).toList();
    }
    return _nativeDb.getCachedAlerts(deviceId: deviceId, limit: limit);
  }

  Future<void> clearAlerts(String deviceId) async {
    if (kIsWeb || _nativeDb == null) {
      _webAlerts.remove(deviceId);
      return;
    }
    await _nativeDb.clearAlerts(deviceId);
  }
}

class _NativeDriftDb extends GeneratedDatabase {
  _NativeDriftDb([QueryExecutor? executor])
      : super(executor ?? driftDatabase(name: 'iaq_local_cache_v1'));

  @override
  int get schemaVersion => 1;

  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await customStatement('''
            CREATE TABLE IF NOT EXISTS cached_history (
              device_id TEXT NOT NULL,
              resolution TEXT NOT NULL,
              ts INTEGER NOT NULL,
              temp_c REAL NOT NULL,
              rh REAL NOT NULL,
              eco2_ppm REAL NOT NULL,
              tvoc_ppb REAL NOT NULL,
              dust_ugm3 REAL NOT NULL,
              aqi_uba INTEGER NOT NULL,
              category TEXT NOT NULL,
              PRIMARY KEY (device_id, resolution, ts)
            );
          ''');
          await customStatement('''
            CREATE TABLE IF NOT EXISTS cached_forecasts (
              device_id TEXT PRIMARY KEY,
              payload_json TEXT NOT NULL,
              updated_at INTEGER NOT NULL
            );
          ''');
          await customStatement('''
            CREATE TABLE IF NOT EXISTS cached_alerts (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              device_id TEXT NOT NULL,
              ts INTEGER NOT NULL,
              category TEXT NOT NULL,
              prev_category TEXT NOT NULL,
              triggers_json TEXT NOT NULL,
              message TEXT NOT NULL,
              UNIQUE(device_id, ts, category)
            );
          ''');
        },
      );

  Future<void> cacheHistoryPoints({
    required String deviceId,
    required String resolution,
    required List<HistoryPoint> points,
  }) async {
    if (points.isEmpty) return;
    await batch((b) {
      for (final p in points) {
        b.customStatement(
          '''
          INSERT OR REPLACE INTO cached_history (
            device_id, resolution, ts, temp_c, rh,
            eco2_ppm, tvoc_ppb, dust_ugm3, aqi_uba, category
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ''',
          [
            deviceId,
            resolution,
            p.ts,
            p.tempC,
            p.rh,
            p.eco2Ppm,
            p.tvocPpb,
            p.dustUgm3,
            p.aqiUba,
            p.category.label,
          ],
        );
      }
    });
  }

  Future<List<HistoryPoint>> getCachedHistory({
    required String deviceId,
    required String resolution,
    int? sinceTs,
    int limit = 720,
  }) async {
    final minTs = sinceTs ?? 0;
    final rows = await customSelect(
      '''
      SELECT * FROM (
        SELECT ts, temp_c, rh, eco2_ppm, tvoc_ppb, dust_ugm3, aqi_uba, category
        FROM cached_history
        WHERE device_id = ? AND resolution = ? AND ts >= ?
        ORDER BY ts DESC
        LIMIT ?
      ) ORDER BY ts ASC
      ''',
      variables: [
        Variable.withString(deviceId),
        Variable.withString(resolution),
        Variable.withInt(minTs),
        Variable.withInt(limit),
      ],
    ).get();

    return rows
        .map(
          (r) => HistoryPoint(
            ts: r.read<int>('ts'),
            tempC: r.read<double>('temp_c'),
            rh: r.read<double>('rh'),
            eco2Ppm: r.read<double>('eco2_ppm'),
            tvocPpb: r.read<double>('tvoc_ppb'),
            dustUgm3: r.read<double>('dust_ugm3'),
            aqiUba: r.read<int>('aqi_uba'),
            category: IaqCategory.fromLabel(r.read<String>('category')),
          ),
        )
        .toList();
  }

  Future<void> cacheForecast(
    String deviceId,
    Map<String, dynamic> rawJson,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await customInsert(
      '''
      INSERT OR REPLACE INTO cached_forecasts (device_id, payload_json, updated_at)
      VALUES (?, ?, ?)
      ''',
      variables: [
        Variable.withString(deviceId),
        Variable.withString(jsonEncode(rawJson)),
        Variable.withInt(now),
      ],
    );
  }

  Future<ForecastData?> getCachedForecast(String deviceId) async {
    final rows = await customSelect(
      'SELECT payload_json FROM cached_forecasts WHERE device_id = ? LIMIT 1',
      variables: [Variable.withString(deviceId)],
    ).get();
    if (rows.isEmpty) return null;
    final decoded = jsonDecode(rows.first.read<String>('payload_json'))
        as Map<String, dynamic>;
    return ForecastData.fromJson(decoded);
  }

  Future<void> insertAlert(AlertLogItem item) async {
    await customInsert(
      '''
      INSERT OR IGNORE INTO cached_alerts (
        device_id, ts, category, prev_category, triggers_json, message
      ) VALUES (?, ?, ?, ?, ?, ?)
      ''',
      variables: [
        Variable.withString(item.deviceId),
        Variable.withInt(item.ts),
        Variable.withString(item.category.label),
        Variable.withString(item.prevCategory.label),
        Variable.withString(jsonEncode(item.triggers)),
        Variable.withString(item.message),
      ],
    );
  }

  Future<List<AlertLogItem>> getCachedAlerts({
    required String deviceId,
    int limit = 150,
  }) async {
    final rows = await customSelect(
      '''
      SELECT device_id, ts, category, prev_category, triggers_json, message
      FROM cached_alerts
      WHERE device_id = ?
      ORDER BY ts DESC, id DESC
      LIMIT ?
      ''',
      variables: [
        Variable.withString(deviceId),
        Variable.withInt(limit),
      ],
    ).get();

    return rows.map((r) {
      final rawTrig = jsonDecode(r.read<String>('triggers_json'));
      final triggers = rawTrig is List
          ? rawTrig.map((e) => e.toString()).toList()
          : <String>[];
      return AlertLogItem(
        deviceId: r.read<String>('device_id'),
        ts: r.read<int>('ts'),
        category: IaqCategory.fromLabel(r.read<String>('category')),
        prevCategory: IaqCategory.fromLabel(r.read<String>('prev_category')),
        triggers: triggers,
        message: r.read<String>('message'),
      );
    }).toList();
  }

  Future<void> clearAlerts(String deviceId) async {
    await customStatement(
      'DELETE FROM cached_alerts WHERE device_id = ?',
      [deviceId],
    );
  }
}
