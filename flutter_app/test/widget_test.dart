import 'package:flutter/material.dart';
import 'package:flutter_apptubesiot/core/models/iaq_models.dart';
import 'package:flutter_apptubesiot/core/network/mqtt_client_service.dart';
import 'package:flutter_apptubesiot/core/network/packet_header_validator.dart';
import 'package:flutter_apptubesiot/core/widgets/chart_axis_helper.dart';
import 'package:flutter_apptubesiot/features/dashboard/providers/live_iaq_provider.dart';
import 'package:flutter_apptubesiot/features/dashboard/widgets/iaq_category_gauge.dart';
import 'package:flutter_apptubesiot/main.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('IAQ Model & Threshold Rules', () {
    test('Worst-parameter rule selects Buruk when any parameter exceeds moderate_max', () {
      const cfg = ThresholdConfig();
      final res = cfg.evaluateWorst(
        eco2: 780,
        tvoc: 310,
        dust: 82,
        aqiUba: 2,
      );
      expect(res.overall, IaqCategory.buruk);
      expect(res.triggers, contains('Debu'));
    });

    test('AppSettings detects Mode Simulasi when device_id starts with sim-', () {
      const s1 = AppSettings(deviceId: 'sim-01');
      const s2 = AppSettings(deviceId: 'esp32-kamar');
      expect(s1.isSimulationMode, isTrue);
      expect(s2.isSimulationMode, isFalse);
    });

    test('TelemetryData marks unplugged sensors as missing (no data)', () {
      final unplugged = TelemetryData.fromJson({
        'device_id': 'esp32-01',
        'ts': 1734350000,
        'valid': false,
        'sensor_ok': {'ens160': false, 'aht21': false, 'dust': true},
        'temp_c': null,
        'rh': null,
        'eco2_ppm': null,
        'tvoc_ppb': null,
        'aqi_uba': null,
        'dust_ugm3': 22.5,
      });
      expect(unplugged.ens160Ok, isFalse);
      expect(unplugged.aht21Ok, isFalse);
      expect(unplugged.dustOk, isTrue);
      expect(unplugged.isMetricOk(SensorMetricType.eco2), isFalse);
      expect(unplugged.isMetricOk(SensorMetricType.dust), isTrue);
    });

    test('PacketHeaderValidator rejects unsigned or non-hardware packets on esp32-01', () {
      // 1. Missing header -> rejected
      final noHdr = PacketHeaderValidator.verifyTelemetryPacket({
        'device_id': 'esp32-01',
        'ts': 1797580000,
        'valid': true,
      }, 'esp32-01');
      expect(noHdr.valid, isFalse);

      // 2. App simulation header attempting to impersonate physical esp32-01 -> rejected
      final simHdr = PacketHeaderValidator.buildSimTelemetryHeader(
        deviceId: 'esp32-01',
        seq: 1,
        ts: 1797580000,
        valid: true,
      );
      final fakeOnEsp = PacketHeaderValidator.verifyTelemetryPacket({
        'hdr': simHdr,
        'device_id': 'esp32-01',
        'ts': 1797580000,
        'valid': true,
      }, 'esp32-01');
      expect(fakeOnEsp.valid, isFalse);

      // 3. Same app_sim header on sim-01 -> accepted
      final validOnSim = PacketHeaderValidator.verifyTelemetryPacket({
        'hdr': PacketHeaderValidator.buildSimTelemetryHeader(
          deviceId: 'sim-01',
          seq: 1,
          ts: 1797580000,
          valid: true,
        ),
        'device_id': 'sim-01',
        'ts': 1797580000,
        'valid': true,
        'sensor_ok': {'ens160': true, 'aht21': true, 'dust': true},
      }, 'sim-01');
      expect(validOnSim.valid, isTrue);

      // 4. Genuine esp32_hw signed packet on esp32-01 -> accepted & matches Python/C++ hex vector
      final espChk = PacketHeaderValidator.computeFnv1aHex(
        'T|IAQ-RTOS/1.1|esp32_hw|esp32-01|7|1797580000|1|7|A994|IAQ2026',
      );
      expect(espChk, '6776126E');
      final validEsp = PacketHeaderValidator.verifyTelemetryPacket({
        'hdr': {
          'proto': 'IAQ-RTOS/1.1',
          'src': 'esp32_hw',
          'seq': 7,
          'qos': 1,
          'chip_id': 'A994',
          'chk': espChk,
        },
        'device_id': 'esp32-01',
        'ts': 1797580000,
        'valid': true,
        'sensor_ok': {'ens160': true, 'aht21': true, 'dust': true},
      }, 'esp32-01');
      expect(validEsp.valid, isTrue);
      expect(validEsp.header?.seq, 7);
    });

    test('LiveIaqState enforces 20s grace period (Koneksi tidak stabil) & distinguishes HP vs ESP32 offline', () {
      // 1. Phone disconnected from broker -> brokerDisconnected ("HP terputus dari broker")
      const phoneOffline = LiveIaqState(
        mqttState: MqttLinkState.disconnected,
        deviceReportedOnline: false,
      );
      expect(
        phoneOffline.presenceStatus,
        DevicePresenceStatus.brokerDisconnected,
      );

      // 2. Phone connected to broker, ESP32 reported offline ONLY 8s after last packet (< 20s grace)
      //    -> must be connectionUnstable ("Koneksi tidak stabil"), NOT immediately offline!
      const graceState = LiveIaqState(
        mqttState: MqttLinkState.connected,
        deviceReportedOnline: false,
        secondsSinceLastPacket: 8,
      );
      expect(
        graceState.presenceStatus,
        DevicePresenceStatus.connectionUnstable,
      );
      expect(graceState.isDeviceOnline, isTrue);

      // 3. Phone connected to broker, > 20s elapsed after ESP32 offline -> deviceOffline ("ESP32 offline")
      const espOffline = LiveIaqState(
        mqttState: MqttLinkState.connected,
        deviceReportedOnline: false,
        secondsSinceLastPacket: 25,
      );
      expect(espOffline.presenceStatus, DevicePresenceStatus.deviceOffline);
      expect(espOffline.isDeviceOnline, isFalse);
    });

    test('Warm-up countdown parses warmup_rem_s and formats MM:SS & progress accurately', () {
      final sample = TelemetryData.fromJson({
        'device_id': 'esp32-01',
        'ts': 1798115500,
        'valid': false,
        'warmup_rem_s': 135,
        'warmup_total_s': 180,
        'sensor_ok': {'ens160': true, 'aht21': true, 'dust': true},
        'temp_c': 28.5,
        'rh': 60.0,
        'eco2_ppm': 440,
        'tvoc_ppb': 35,
        'aqi_uba': 1,
        'dust_ugm3': 1.2,
      });
      expect(sample.warmupRemainingSec, 135);
      expect(sample.warmupTotalSec, 180);
      expect(IaqCategoryGauge.formatWarmupMmSs(135), '02:15');
      expect(IaqCategoryGauge.formatWarmupHuman(135), '2 menit 15 detik');

      final st = LiveIaqState(
        mqttState: MqttLinkState.connected,
        deviceReportedOnline: true,
        latest: sample,
        warmupCountdownSec: 90,
        warmupTotalSec: 180,
      );
      expect(st.isActivelyWarmingUp, isTrue);
      expect(st.warmupProgress, closeTo(0.50, 0.001));
    });

    test('ChartAxisHelper selects non-overlapping X-axis ticks across N=2..120 (including N=23)', () {
      for (int n = 2; n <= 120; n++) {
        final ticks = ChartAxisHelper.selectTimeTickIndices(n).toList()..sort();
        expect(ticks.first, 0);
        expect(ticks.last, n - 1);
        expect(ticks.length, lessThanOrEqualTo(4));
        if (n >= 5) {
          final span = (n - 1).toDouble();
          for (int i = 1; i < ticks.length; i++) {
            final gapRatio = (ticks[i] - ticks[i - 1]) / span;
            // Every adjacent timestamp pair must be separated by at least 28% of plot width
            expect(
              gapRatio,
              greaterThanOrEqualTo(0.28),
              reason: 'Ticks $ticks too close for n=$n',
            );
          }
        }
      }
    });
  });

  for (final viewport in [
    ('Mobile 390x844', const Size(390, 844)),
    ('Desktop Chrome 1366x800', const Size(1366, 800)),
  ]) {
    testWidgets('All 5 tabs render cleanly on ${viewport.$1} without overflow', (tester) async {
      tester.view.physicalSize = viewport.$2;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        const ProviderScope(
          child: IaqMonitorApp(autoConnectMqtt: false),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('Indeks Air Quality'), findsOneWidget);
      expect(find.text('Mode Simulasi'), findsOneWidget);
      expect(find.text('Indeks Debu (µg/m³ estimasi)'), findsOneWidget);

      await tester.tap(find.text('Prediksi'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Prediksi AI (1–6 Jam)'), findsOneWidget);

      await tester.tap(find.text('Riwayat'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Riwayat Kualitas Udara'), findsOneWidget);

      await tester.tap(find.text('Peringatan'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Log Peringatan'), findsOneWidget);

      await tester.tap(find.text('Pengaturan'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Koneksi Alat & Broker MQTT'), findsOneWidget);
      expect(find.text('Broker Publik'), findsOneWidget);
      expect(find.text('HiveMQ Cloud'), findsOneWidget);
    });
  }
}
