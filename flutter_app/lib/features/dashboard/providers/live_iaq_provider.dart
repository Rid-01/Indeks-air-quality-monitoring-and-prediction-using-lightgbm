import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/constants/iaq_defaults.dart';
import '../../../core/models/iaq_models.dart';
import '../../../core/network/mqtt_client_service.dart';
import '../../../core/network/packet_header_validator.dart';
import '../../alerts/providers/alerts_provider.dart';
import '../../forecast/providers/forecast_provider.dart';
import '../../history/providers/history_provider.dart';
import '../../settings/providers/settings_provider.dart';

/// Explicit separation between phone-to-broker connection and ESP32-to-broker presence.
enum DevicePresenceStatus {
  brokerConnecting,
  brokerDisconnected,
  deviceOnline,
  connectionUnstable,
  deviceOffline,
}

/// Immutable snapshot of live MQTT & device telemetry status for Dashboard & Detail screens.
class LiveIaqState {
  final MqttLinkState mqttState;
  final String? mqttError;
  final bool deviceReportedOnline;
  final TelemetryData? latest;
  final List<TelemetryData> liveBuffer;
  final int? secondsSinceLastPacket;
  final int packetsReceivedCount;
  final PacketHeaderInfo? lastVerifiedHeader;
  final int rejectedPacketsCount;
  final String? lastRejectionReason;
  final int? warmupCountdownSec;
  final int warmupTotalSec;

  const LiveIaqState({
    this.mqttState = MqttLinkState.disconnected,
    this.mqttError,
    this.deviceReportedOnline = false,
    this.latest,
    this.liveBuffer = const [],
    this.secondsSinceLastPacket,
    this.packetsReceivedCount = 0,
    this.lastVerifiedHeader,
    this.rejectedPacketsCount = 0,
    this.lastRejectionReason,
    this.warmupCountdownSec,
    this.warmupTotalSec = 180,
  });

  bool get isConnecting => mqttState == MqttLinkState.connecting;

  bool get isBrokerConnected => mqttState == MqttLinkState.connected;

  /// True when data age exceeds 30 seconds (spec requirement: data basi > 30 detik).
  bool get isDataStale =>
      latest != null &&
      secondsSinceLastPacket != null &&
      secondsSinceLastPacket! > IaqDefaults.staleDataSeconds;

  /// True during ENS160 warm-up or sensor fault (`"valid": false`).
  bool get isWarmUpOrInvalid => latest != null && !latest!.valid;

  /// True specifically when all sensors are connected and ENS160 is in its heater warm-up phase.
  bool get isActivelyWarmingUp =>
      latest != null && !latest!.valid && !latest!.anySensorMissing;

  /// Normalized 0.0 .. 1.0 progress of the ENS160 heater warm-up timer.
  double get warmupProgress {
    final rem = warmupCountdownSec;
    if (rem == null || warmupTotalSec <= 0) return 0.0;
    return ((warmupTotalSec - rem) / warmupTotalSec).clamp(0.0, 1.0);
  }

  /// Evaluates 5-state presence distinguishing phone-vs-broker disconnect, ~20s grace period
  /// ("Koneksi tidak stabil"), and genuine ESP32 offline state.
  DevicePresenceStatus get presenceStatus {
    if (mqttState == MqttLinkState.connecting) {
      return DevicePresenceStatus.brokerConnecting;
    }
    if (mqttState != MqttLinkState.connected) {
      return DevicePresenceStatus.brokerDisconnected;
    }

    final age = secondsSinceLastPacket;
    if (deviceReportedOnline) {
      if (age == null || age <= IaqDefaults.offlineGraceSeconds) {
        return DevicePresenceStatus.deviceOnline;
      }
      if (age <= 45) {
        return DevicePresenceStatus.connectionUnstable;
      }
      return DevicePresenceStatus.deviceOffline;
    } else {
      // Grace period: if data arrived < ~20s ago, show "Koneksi tidak stabil" instead of flickering Offline
      if (age != null && age <= IaqDefaults.offlineGraceSeconds) {
        return DevicePresenceStatus.connectionUnstable;
      }
      return DevicePresenceStatus.deviceOffline;
    }
  }

  bool get isConnectionUnstable =>
      presenceStatus == DevicePresenceStatus.connectionUnstable;

  /// Device is considered active (not offline) when online or within the 20s unstable grace period.
  bool get isDeviceOnline =>
      presenceStatus == DevicePresenceStatus.deviceOnline ||
      presenceStatus == DevicePresenceStatus.connectionUnstable;

  LiveIaqState copyWith({
    MqttLinkState? mqttState,
    String? mqttError,
    bool clearError = false,
    bool? deviceReportedOnline,
    TelemetryData? latest,
    List<TelemetryData>? liveBuffer,
    int? secondsSinceLastPacket,
    int? packetsReceivedCount,
    PacketHeaderInfo? lastVerifiedHeader,
    int? rejectedPacketsCount,
    String? lastRejectionReason,
    int? warmupCountdownSec,
    bool clearWarmupCountdown = false,
    int? warmupTotalSec,
  }) {
    return LiveIaqState(
      mqttState: mqttState ?? this.mqttState,
      mqttError: clearError ? null : (mqttError ?? this.mqttError),
      deviceReportedOnline: deviceReportedOnline ?? this.deviceReportedOnline,
      latest: latest ?? this.latest,
      liveBuffer: liveBuffer ?? this.liveBuffer,
      secondsSinceLastPacket:
          secondsSinceLastPacket ?? this.secondsSinceLastPacket,
      packetsReceivedCount: packetsReceivedCount ?? this.packetsReceivedCount,
      lastVerifiedHeader: lastVerifiedHeader ?? this.lastVerifiedHeader,
      rejectedPacketsCount: rejectedPacketsCount ?? this.rejectedPacketsCount,
      lastRejectionReason: lastRejectionReason ?? this.lastRejectionReason,
      warmupCountdownSec: clearWarmupCountdown
          ? null
          : (warmupCountdownSec ?? this.warmupCountdownSec),
      warmupTotalSec: warmupTotalSec ?? this.warmupTotalSec,
    );
  }
}

/// Orchestrates real-time MQTT subscriptions, 1-second staleness watchdog,
/// local Drift telemetry caching, and fallback hysteresis alert detection.
class LiveIaqNotifier extends StateNotifier<LiveIaqState> {
  final MqttClientService _mqtt;
  final Ref _ref;

  StreamSubscription<MqttLinkState>? _stateSub;
  StreamSubscription<MqttIncomingPacket>? _packetSub;
  Timer? _stalenessTimer;

  // Local fallback hysteresis state in case ESP32 sketch only publishes /telemetry
  IaqCategory _localTrackedCategory = IaqCategory.baik;
  DateTime? _lastDeviceAlertReceivedAt;

  // QoS 1 duplicate packet suppression windows (stores "CHIP|SEQ|TS")
  final List<String> _seenTelemetryKeys = <String>[];
  final List<String> _seenAlertKeys = <String>[];
  int _simLoopbackSeq = 0;

  // Monotonic sequence tracker to prevent replayed LittleFS offline packets from overwriting live dashboard
  String? _lastLiveChipId;
  int _highestLiveSeq = 0;

  // Anchor for smooth 1-second ENS160 warm-up countdown interpolation between MQTT packets
  int? _anchorWarmupRemSec;
  int _anchorWarmupTotalSec = 180;
  DateTime? _anchorWarmupAt;

  bool _recordAndCheckUnique(List<String> ring, String key, int maxCap) {
    if (ring.contains(key)) return false;
    ring.add(key);
    if (ring.length > maxCap) {
      ring.removeAt(0);
    }
    return true;
  }

  LiveIaqNotifier(this._mqtt, this._ref) : super(const LiveIaqState()) {
    _bindStreams();
    _startStalenessWatchdog();
  }

  void _bindStreams() {
    _stateSub = _mqtt.stateStream.listen((linkState) {
      if (!mounted) return;
      state = state.copyWith(
        mqttState: linkState,
        mqttError: _mqtt.lastError,
        clearError: _mqtt.lastError == null,
        deviceReportedOnline: linkState == MqttLinkState.connected
            ? state.deviceReportedOnline
            : false,
      );
    });

    _packetSub = _mqtt.packetStream.listen(_handleIncomingPacket);
  }

  void _startStalenessWatchdog() {
    _stalenessTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || state.latest == null) return;
      final now = DateTime.now();
      final age = now.difference(state.latest!.receivedAt).inSeconds;

      int? tickedWarmup = state.warmupCountdownSec;
      if (state.isActivelyWarmingUp &&
          _anchorWarmupRemSec != null &&
          _anchorWarmupAt != null) {
        final elapsed = now.difference(_anchorWarmupAt!).inSeconds;
        tickedWarmup = math.max(0, _anchorWarmupRemSec! - elapsed);
      }

      if (age != state.secondsSinceLastPacket ||
          tickedWarmup != state.warmupCountdownSec) {
        state = state.copyWith(
          secondsSinceLastPacket: age,
          warmupCountdownSec: tickedWarmup,
        );
      }
    });
  }

  Future<bool> connectWithCurrentSettings() async {
    final s = _ref.read(settingsProvider);
    final prefix = s.topicPrefix;
    final dev = s.deviceId;

    final topics = [
      IaqDefaults.telemetryTopic(prefix, dev),
      IaqDefaults.statusTopic(prefix, dev),
      IaqDefaults.alertTopic(prefix, dev),
      IaqDefaults.forecastTopic(prefix, dev),
    ];

    return _mqtt.connect(
      host: s.mqttHost,
      port: s.mqttPort,
      useTls: s.mqttUseTls,
      username: s.mqttUsername,
      password: s.mqttPassword,
      initialTopics: topics,
    );
  }

  void _handleIncomingPacket(MqttIncomingPacket pkt) {
    if (!mounted) return;
    final s = _ref.read(settingsProvider);
    final topic = pkt.topic.trim();
    final raw = pkt.payload.trim();

    final tTelemetry = IaqDefaults.telemetryTopic(s.topicPrefix, s.deviceId);
    final tStatus = IaqDefaults.statusTopic(s.topicPrefix, s.deviceId);
    final tAlert = IaqDefaults.alertTopic(s.topicPrefix, s.deviceId);
    final tForecast = IaqDefaults.forecastTopic(s.topicPrefix, s.deviceId);

    try {
      if (topic == tTelemetry) {
        final decoded = jsonDecode(raw);
        if (decoded is! Map<String, dynamic>) return;

        // Gatekeeper (Opsi A): verify IAQ-RTOS/1.1 packet header & checksum BEFORE marking online
        final check = PacketHeaderValidator.verifyTelemetryPacket(
          decoded,
          s.deviceId,
        );
        if (!check.valid || check.header == null) {
          debugPrint(
            '[Gatekeeper] Rejected telemetry on ${s.deviceId}: ${check.reason}',
          );
          state = state.copyWith(
            rejectedPacketsCount: state.rejectedPacketsCount + 1,
            lastRejectionReason: check.reason,
          );
          return;
        }

        final hdr = check.header!;
        final sample = TelemetryData.fromJson(
          decoded,
          fallbackDeviceId: s.deviceId,
        );

        // QoS 1 deduplication: ignore identical retransmission (DUP=1)
        final dedupKey = '${hdr.chipId}|${hdr.seq}|${sample.ts}';
        if (!_recordAndCheckUnique(_seenTelemetryKeys, dedupKey, 64)) {
          debugPrint('[QoS1] Ignored duplicate telemetry seq=${hdr.seq}');
          return;
        }

        // Detect ESP32 reboot vs out-of-order LittleFS offline-buffer replay:
        // If seq drops back to <= 3 after higher sequences, the ESP32 rebooted -> reset sequence tracker.
        if (_lastLiveChipId != hdr.chipId ||
            (hdr.seq <= 3 && _highestLiveSeq > 8)) {
          _lastLiveChipId = hdr.chipId;
          _highestLiveSeq = 0;
        }

        if (hdr.seq < _highestLiveSeq) {
          // Out-of-order historical packet flushed from LittleFS offline buffer:
          // Save to local Drift history cache ONLY — never overwrite fresher live dashboard state!
          debugPrint(
            '[ReplayGuard] Cached historical offline packet seq=${hdr.seq} (< live seq=$_highestLiveSeq) without overwriting dashboard.',
          );
          state = state.copyWith(
            packetsReceivedCount: state.packetsReceivedCount + 1,
          );
          _cacheOfflineReplayPointOnly(sample);
          return;
        }
        _highestLiveSeq = hdr.seq;

        // Synchronize smooth 1-second warm-up countdown anchor
        int? nextWarmupRem;
        bool clearWarmup = false;
        int nextWarmupTotal = sample.warmupTotalSec;
        if (sample.valid || sample.anySensorMissing) {
          _anchorWarmupRemSec = null;
          _anchorWarmupAt = null;
          clearWarmup = true;
        } else if (sample.warmupRemainingSec != null &&
            sample.warmupRemainingSec! > 0) {
          _anchorWarmupRemSec = sample.warmupRemainingSec!;
          _anchorWarmupTotalSec = sample.warmupTotalSec;
          _anchorWarmupAt = DateTime.now();
          nextWarmupRem = sample.warmupRemainingSec!;
        } else {
          // Fallback 180s timer if legacy firmware omitted `warmup_rem_s`
          if (_anchorWarmupRemSec == null || _anchorWarmupAt == null) {
            _anchorWarmupRemSec = 180;
            _anchorWarmupTotalSec = 180;
            _anchorWarmupAt = DateTime.now();
          }
          final elapsed = DateTime.now().difference(_anchorWarmupAt!).inSeconds;
          nextWarmupRem = math.max(0, _anchorWarmupRemSec! - elapsed);
          nextWarmupTotal = _anchorWarmupTotalSec;
        }

        final updatedBuf = [...state.liveBuffer, sample];
        if (updatedBuf.length > 90) {
          updatedBuf.removeAt(0);
        }

        state = state.copyWith(
          latest: sample,
          liveBuffer: updatedBuf,
          deviceReportedOnline: true,
          secondsSinceLastPacket: 0,
          packetsReceivedCount: state.packetsReceivedCount + 1,
          lastVerifiedHeader: hdr,
          warmupCountdownSec: nextWarmupRem,
          clearWarmupCountdown: clearWarmup,
          warmupTotalSec: nextWarmupTotal,
        );

        _cacheAndCheckLocalAlert(sample, s);
      } else if (topic == tStatus) {
        // Gatekeeper (Opsi A): verify signed status / LWT header so stale unsigned retained status cannot fake online state
        final check = PacketHeaderValidator.verifyStatusPacket(raw, s.deviceId);
        if (!check.valid || check.payload == null) {
          debugPrint(
            '[Gatekeeper] Rejected status on ${s.deviceId}: ${check.reason}',
          );
          state = state.copyWith(
            rejectedPacketsCount: state.rejectedPacketsCount + 1,
            lastRejectionReason: check.reason,
          );
          return;
        }
        final st = check.payload!['status']?.toString().toLowerCase();
        final online = st == 'online';
        // Fresh online announcement with low seq indicates ESP32 just booted
        if (online && (check.header?.seq ?? 99) <= 2) {
          _highestLiveSeq = 0;
        }
        state = state.copyWith(
          deviceReportedOnline: online,
          lastVerifiedHeader: check.header ?? state.lastVerifiedHeader,
        );
      } else if (topic == tAlert) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          final check = PacketHeaderValidator.verifyAlertPacket(
            decoded,
            s.deviceId,
          );
          if (!check.valid || check.header == null) {
            debugPrint(
              '[Gatekeeper] Rejected alert on ${s.deviceId}: ${check.reason}',
            );
            state = state.copyWith(
              rejectedPacketsCount: state.rejectedPacketsCount + 1,
              lastRejectionReason: check.reason,
            );
            return;
          }
          final alert = AlertLogItem.fromJson(
            decoded,
            fallbackDeviceId: s.deviceId,
          );
          final dedupKey =
              '${check.header!.chipId}|${check.header!.seq}|${alert.ts}';
          if (!_recordAndCheckUnique(_seenAlertKeys, dedupKey, 32)) {
            return;
          }
          _lastDeviceAlertReceivedAt = DateTime.now();
          _localTrackedCategory = alert.category;
          _ref.read(alertsProvider.notifier).ingestLiveAlert(
                alert,
                triggerNotification: s.notificationsEnabled,
              );
        }
      } else if (topic == tForecast) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          _ref.read(forecastProvider.notifier).ingestMqttForecast(decoded);
        }
      }
    } catch (_) {
      // Ignore malformed JSON packets safely without crashing the stream
    }
  }

  Future<void> _cacheOfflineReplayPointOnly(TelemetryData sample) async {
    if (!sample.valid) return;
    final thresholds = _ref.read(thresholdsProvider);
    final eval = thresholds.evaluateWorst(
      eco2: sample.eco2Ppm,
      tvoc: sample.tvocPpb,
      dust: sample.dustUgm3,
      aqiUba: sample.aqiUba,
    );
    try {
      await _ref.read(localCacheDbProvider).cacheHistoryPoints(
        deviceId: sample.deviceId,
        resolution: 'raw',
        points: [
          HistoryPoint(
            ts: sample.ts,
            tempC: sample.tempC,
            rh: sample.rh,
            eco2Ppm: sample.eco2Ppm,
            tvocPpb: sample.tvocPpb,
            dustUgm3: sample.dustUgm3,
            aqiUba: sample.aqiUba,
            category: eval.overall,
          ),
        ],
      );
    } catch (_) {}
  }

  Future<void> _cacheAndCheckLocalAlert(
    TelemetryData sample,
    AppSettings settings,
  ) async {
    if (!sample.valid) return;

    final thresholds = _ref.read(thresholdsProvider);
    final eval = thresholds.evaluateWorst(
      eco2: sample.eco2Ppm,
      tvoc: sample.tvocPpb,
      dust: sample.dustUgm3,
      aqiUba: sample.aqiUba,
    );

    // Save raw point into local Drift cache so History 1h works offline immediately
    try {
      await _ref.read(localCacheDbProvider).cacheHistoryPoints(
        deviceId: sample.deviceId,
        resolution: 'raw',
        points: [
          HistoryPoint(
            ts: sample.ts,
            tempC: sample.tempC,
            rh: sample.rh,
            eco2Ppm: sample.eco2Ppm,
            tvocPpb: sample.tvocPpb,
            dustUgm3: sample.dustUgm3,
            aqiUba: sample.aqiUba,
            category: eval.overall,
          ),
        ],
      );
    } catch (_) {}

    // Client-side hysteresis fallback if device didn't send a separate /alert packet
    final recentDeviceAlert = _lastDeviceAlertReceivedAt != null &&
        DateTime.now().difference(_lastDeviceAlertReceivedAt!).inSeconds < 12;
    if (recentDeviceAlert) return;

    final prev = _localTrackedCategory;
    IaqCategory next = prev;

    if (eval.overall.rank > prev.rank) {
      // Escalate immediately on threshold breach
      next = eval.overall;
    } else if (eval.overall.rank < prev.rank) {
      // De-escalate only when comfortably below threshold (simple 5% hysteresis margin)
      final hystCheck = thresholds.copyWith(
        eco2GoodMax: thresholds.eco2GoodMax - 50,
        eco2ModerateMax: thresholds.eco2ModerateMax - 50,
        tvocGoodMax: thresholds.tvocGoodMax - 20,
        tvocModerateMax: thresholds.tvocModerateMax - 20,
        dustGoodMax: thresholds.dustGoodMax - 3,
        dustModerateMax: thresholds.dustModerateMax - 3,
      );
      final deEval = hystCheck.evaluateWorst(
        eco2: sample.eco2Ppm,
        tvoc: sample.tvocPpb,
        dust: sample.dustUgm3,
        aqiUba: sample.aqiUba,
      );
      if (deEval.overall.rank < prev.rank) {
        next = deEval.overall;
      }
    }

    if (next != prev) {
      _localTrackedCategory = next;
      if (next == IaqCategory.sedang || next == IaqCategory.buruk) {
        final trigText = eval.triggers.isNotEmpty
            ? eval.triggers.join(', ')
            : 'parameter sensor';
        final alert = AlertLogItem(
          deviceId: sample.deviceId,
          ts: sample.ts,
          category: next,
          prevCategory: prev,
          triggers: eval.triggers,
          message:
              'Kualitas udara naik ke ${next.label} (pemicu: $trigText — eCO2 ${sample.eco2Ppm.toStringAsFixed(0)} ppm, TVOC ${sample.tvocPpb.toStringAsFixed(0)} ppb, Debu ${sample.dustUgm3.toStringAsFixed(1)} µg/m³).',
        );
        await _ref.read(alertsProvider.notifier).ingestLiveAlert(
              alert,
              triggerNotification: settings.notificationsEnabled,
            );
      }
    }
  }

  /// Publish a signed simulation loopback packet (STRICTLY allowed ONLY in `sim-*` simulation mode).
  bool publishLoopbackTestPacket() {
    final s = _ref.read(settingsProvider);
    if (!s.isSimulationMode) {
      // Never inject fake packets onto a physical hardware device topic (e.g. esp32-01)
      return false;
    }
    final topic = IaqDefaults.telemetryTopic(s.topicPrefix, s.deviceId);
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    _simLoopbackSeq += 1;
    final hdr = PacketHeaderValidator.buildSimTelemetryHeader(
      deviceId: s.deviceId,
      seq: _simLoopbackSeq,
      ts: nowSec,
      valid: true,
      sensorMask: 7,
    );
    return _mqtt.publishJson(topic, {
      'hdr': hdr,
      'device_id': s.deviceId,
      'ts': nowSec,
      'fw': '1.1.0-loopback',
      'valid': true,
      'sensor_ok': {
        'ens160': true,
        'aht21': true,
        'dust': true,
      },
      'temp_c': 27.8,
      'rh': 63.5,
      'eco2_ppm': 645,
      'tvoc_ppb': 138,
      'aqi_uba': 2,
      'dust_ugm3': 21.4,
      'wifi_rssi': -52,
    });
  }

  /// Reset live buffer when user changes target device_id in Settings.
  void resetForDeviceSwitch() {
    _localTrackedCategory = IaqCategory.baik;
    _seenTelemetryKeys.clear();
    _seenAlertKeys.clear();
    _lastLiveChipId = null;
    _highestLiveSeq = 0;
    _anchorWarmupRemSec = null;
    _anchorWarmupAt = null;
    state = const LiveIaqState(mqttState: MqttLinkState.connecting);
    _ref.read(historyProvider.notifier).loadHistory();
    _ref.read(forecastProvider.notifier).clearAndReloadForDeviceSwitch();
    _ref.read(alertsProvider.notifier).refresh();
  }

  @override
  void dispose() {
    _stateSub?.cancel();
    _packetSub?.cancel();
    _stalenessTimer?.cancel();
    super.dispose();
  }
}

final liveIaqProvider =
    StateNotifierProvider<LiveIaqNotifier, LiveIaqState>((ref) {
  final mqtt = ref.watch(mqttServiceProvider);
  return LiveIaqNotifier(mqtt, ref);
});
