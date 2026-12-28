import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../../../core/models/iaq_models.dart';
import '../../../core/theme/app_theme.dart';
import '../providers/live_iaq_provider.dart';

/// Unified Smart-Home Gradient Hero Card (replaces pale gauge + stacked alert banners).
class IaqCategoryGauge extends StatelessWidget {
  final IaqCategory category;
  final List<String> triggers;
  final TelemetryData? telemetry;
  final ThresholdConfig thresholds;
  final AppSettings settings;
  final LiveIaqState liveState;
  final VoidCallback onReconnect;
  final VoidCallback onSendDemoPacket;
  final VoidCallback onOpenSettings;

  const IaqCategoryGauge({
    super.key,
    required this.category,
    required this.triggers,
    required this.telemetry,
    required this.thresholds,
    required this.settings,
    required this.liveState,
    required this.onReconnect,
    required this.onSendDemoPacket,
    required this.onOpenSettings,
  });

  double _computeNormalizedScore() {
    if (telemetry == null || telemetry!.allSensorsMissing) return 0.0;
    final t = telemetry!;

    double normParam(double val, double goodMax, double modMax) {
      if (val <= 0) return 0.05;
      if (val < goodMax) {
        return (val / goodMax) * 0.34;
      } else if (val <= modMax) {
        return 0.34 +
            ((val - goodMax) / math.max(1.0, modMax - goodMax)) * 0.33;
      } else {
        final over = (val - modMax) / math.max(1.0, modMax * 0.6);
        return (0.67 + over * 0.33).clamp(0.67, 0.98);
      }
    }

    final scores = <double>[
      if (t.ens160Ok)
        normParam(
          t.eco2Ppm,
          thresholds.eco2GoodMax,
          thresholds.eco2ModerateMax,
        ),
      if (t.ens160Ok)
        normParam(
          t.tvocPpb,
          thresholds.tvocGoodMax,
          thresholds.tvocModerateMax,
        ),
      if (t.dustOk)
        normParam(
          t.dustUgm3,
          thresholds.dustGoodMax,
          thresholds.dustModerateMax,
        ),
      if (t.ens160Ok) ((t.aqiUba - 1) / 4.0).clamp(0.08, 0.95),
    ];
    if (scores.isEmpty) return 0.0;
    return scores.reduce(math.max);
  }

  String _presencePillLabel() {
    switch (liveState.presenceStatus) {
      case DevicePresenceStatus.brokerConnecting:
        return 'Menyambung ke Broker...';
      case DevicePresenceStatus.brokerDisconnected:
        return 'HP terputus dari broker';
      case DevicePresenceStatus.deviceOnline:
        return 'Online • ${settings.deviceId}';
      case DevicePresenceStatus.connectionUnstable:
        return 'Koneksi tidak stabil • ${settings.deviceId}';
      case DevicePresenceStatus.deviceOffline:
        final devName = settings.isSimulationMode ? 'Simulator' : 'ESP32';
        return '$devName offline • ${settings.deviceId}';
    }
  }

  Color _presencePillColor() {
    switch (liveState.presenceStatus) {
      case DevicePresenceStatus.deviceOnline:
        return const Color(0xFF4ADE80);
      case DevicePresenceStatus.connectionUnstable:
        return const Color(0xFFFACC15);
      case DevicePresenceStatus.brokerConnecting:
        return const Color(0xFF38BDF8);
      case DevicePresenceStatus.brokerDisconnected:
      case DevicePresenceStatus.deviceOffline:
        return const Color(0xFFFCA5A5);
    }
  }

  static String formatWarmupMmSs(int seconds) {
    final clamped = math.max(0, seconds);
    final m = (clamped ~/ 60).toString().padLeft(2, '0');
    final s = (clamped % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  static String formatWarmupHuman(int seconds) {
    final clamped = math.max(0, seconds);
    final m = clamped ~/ 60;
    final s = clamped % 60;
    if (m > 0 && s > 0) return '$m menit $s detik';
    if (m > 0) return '$m menit';
    return '$s detik';
  }

  String _headlineText(bool hasData) {
    if (!hasData) {
      if (liveState.presenceStatus == DevicePresenceStatus.brokerDisconnected) {
        return 'HP Terputus dari Broker';
      }
      if (liveState.presenceStatus == DevicePresenceStatus.deviceOffline) {
        return settings.isSimulationMode ? 'Siap Memantau Udara' : 'ESP32 Offline';
      }
      return 'Siap Memantau Udara';
    }
    if (telemetry!.allSensorsMissing) return 'No Data — Check the Sensor';
    if (!telemetry!.valid && !telemetry!.anySensorMissing) {
      final rem = liveState.warmupCountdownSec;
      if (rem != null && rem > 0) {
        return 'Warm-up Sensor (${formatWarmupMmSs(rem)})';
      }
      return 'Pemanasan Sensor...';
    }
    switch (category) {
      case IaqCategory.baik:
        return 'Udara Segar & Baik';
      case IaqCategory.sedang:
        return 'Kualitas Udara Sedang';
      case IaqCategory.buruk:
        return 'Kualitas Udara Buruk!';
    }
  }

  String _adviceText(bool hasData) {
    if (!hasData) {
      if (liveState.presenceStatus == DevicePresenceStatus.brokerConnecting) {
        return 'Menghubungkan HP ke broker MQTT (${settings.mqttHost})...';
      }
      if (liveState.presenceStatus == DevicePresenceStatus.brokerDisconnected) {
        return liveState.mqttError ??
            'HP terputus dari broker MQTT (${settings.mqttHost}). Periksa internet HP atau tekan Hubungkan MQTT.';
      }
      if (!settings.isSimulationMode) {
        return 'HP terhubung ke broker (${settings.mqttHost}), tetapi ESP32 "${settings.deviceId}" masih offline / belum mengirim paket ber-header resmi.';
      }
      return 'HP terhubung ke broker (QoS 1)! Menunggu kiriman data dari simulator "${settings.deviceId}".';
    }

    if (liveState.presenceStatus == DevicePresenceStatus.brokerDisconnected) {
      return 'HP terputus dari broker MQTT (${settings.mqttHost}). Menampilkan rekaman terakhir sebelum koneksi HP putus.';
    }
    if (liveState.presenceStatus == DevicePresenceStatus.deviceOffline) {
      final devName = settings.isSimulationMode ? 'Simulator' : 'ESP32';
      return 'HP tetap terhubung ke broker, tetapi $devName "${settings.deviceId}" offline (tidak ada data baru >20 detik).';
    }
    if (liveState.presenceStatus == DevicePresenceStatus.connectionUnstable) {
      return 'Koneksi ${settings.deviceId} tidak stabil — menahan masa tenggang sebelum dinyatakan offline...';
    }
    if (telemetry!.allSensorsMissing) {
      return 'ESP32 terhubung, tetapi seluruh modul sensor (${telemetry!.missingSensorNames.join(", ")}) tidak terbaca. Periksa sambungan kabel sensor!';
    }
    if (telemetry!.anySensorMissing) {
      return 'Perhatian: Modul ${telemetry!.missingSensorNames.join(", ")} tidak terbaca (no data, check the sensor).';
    }
    if (!telemetry!.valid) {
      final rem = liveState.warmupCountdownSec;
      if (rem != null && rem > 0) {
        return 'Pemanas sensor ENS160 sedang stabilisasi awal — siap penuh sekitar ${formatWarmupHuman(rem)} lagi (dikecualikan dari training AI).';
      }
      return 'Sensor ENS160 sedang menyelesaikan warm-up akhir (data dikecualikan dari training AI).';
    }
    switch (category) {
      case IaqCategory.baik:
        return 'Seluruh gas & partikel debu dalam batas aman untuk beraktivitas.';
      case IaqCategory.sedang:
        return 'Mulai naik (${triggers.join(", ")}) — disarankan membuka ventilasi/jendela.';
      case IaqCategory.buruk:
        return 'Melebihi batas aman (${triggers.join(", ")}) — segera buka jendela atau nyalakan exhaust!';
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final hasData = telemetry != null;
    final allMissing = hasData && telemetry!.allSensorsMissing;
    final gradColors = allMissing
        ? const [Color(0xFF475569), Color(0xFF991B1B)]
        : AppTheme.heroGradient(
            hasData: hasData,
            category: category,
            isDark: isDark,
          );
    final score = _computeNormalizedScore();
    final isWide = MediaQuery.of(context).size.width >= 640;

    final timeLabel = hasData
        ? DateFormat('HH:mm:ss').format(telemetry!.receivedAt)
        : '--:--';

    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: gradColors,
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(24),
        boxShadow: [
          BoxShadow(
            color: gradColors.first.withValues(alpha: isDark ? 0.25 : 0.28),
            blurRadius: 18,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 1. Compact Glass Pill Row (Consolidates Online/Offline, Simulation Mode, Stale >30s, Warm-Up)
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _GlassPill(
                icon: Icons.circle,
                iconSize: 9,
                iconColor: _presencePillColor(),
                label: _presencePillLabel(),
                onTap: onOpenSettings,
              ),
              if (settings.isSimulationMode)
                _GlassPill(
                  icon: Icons.science_rounded,
                  iconColor: const Color(0xFFE9D5FF),
                  label: 'Mode Simulasi',
                  onTap: onOpenSettings,
                ),
              if (liveState.lastVerifiedHeader != null)
                _GlassPill(
                  icon: Icons.verified_rounded,
                  iconColor: const Color(0xFF86EFAC),
                  label:
                      'QoS ${liveState.lastVerifiedHeader!.qos} • Seq #${liveState.lastVerifiedHeader!.seq}',
                ),
              if (liveState.isDataStale)
                _GlassPill(
                  icon: Icons.schedule_rounded,
                  iconColor: const Color(0xFFFDE047),
                  label: 'Data basi (${liveState.secondsSinceLastPacket}d lalu)',
                ),
              if (hasData && telemetry!.anySensorMissing)
                const _GlassPill(
                  icon: Icons.sensors_off_rounded,
                  iconColor: Color(0xFFFCA5A5),
                  label: 'Check Sensor',
                )
              else if (liveState.isWarmUpOrInvalid)
                _GlassPill(
                  icon: Icons.hourglass_top_rounded,
                  iconColor: const Color(0xFFBAE6FD),
                  label: (liveState.warmupCountdownSec != null &&
                          liveState.warmupCountdownSec! > 0)
                      ? 'Warm-up • ${formatWarmupMmSs(liveState.warmupCountdownSec!)}'
                      : 'Warm-up Sensor',
                ),
              if (hasData)
                _GlassPill(
                  icon: Icons.update_rounded,
                  iconColor: Colors.white70,
                  label: timeLabel,
                ),
            ],
          ),
          const SizedBox(height: 18),

          // 2. Main Hero Content (Side-by-side on Laptop/Chrome, neat stack on Mobile)
          if (isWide)
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                _GlowingRingScore(
                  hasData: hasData && !allMissing,
                  centerOverride: allMissing ? 'NO DATA' : null,
                  score: score,
                  category: category,
                ),
                const SizedBox(width: 22),
                Expanded(
                  child: _HeroTextAndActions(
                    hasData: hasData,
                    isSimulationMode: settings.isSimulationMode,
                    headline: _headlineText(hasData),
                    advice: _adviceText(hasData),
                    liveState: liveState,
                    onReconnect: onReconnect,
                    onSendDemoPacket: onSendDemoPacket,
                  ),
                ),
              ],
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    _GlowingRingScore(
                      hasData: hasData && !allMissing,
                      centerOverride: allMissing ? 'NO DATA' : null,
                      score: score,
                      category: category,
                      size: 86,
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _headlineText(hasData),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 21,
                              fontWeight: FontWeight.w800,
                              height: 1.15,
                            ),
                          ),
                          const SizedBox(height: 5),
                          Text(
                            _adviceText(hasData),
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.90),
                              fontSize: 12.5,
                              height: 1.35,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (!hasData &&
                    (!liveState.isBrokerConnected ||
                        settings.isSimulationMode)) ...[
                  const SizedBox(height: 12),
                  _QuickHeroActionButtons(
                    liveState: liveState,
                    isSimulationMode: settings.isSimulationMode,
                    onReconnect: onReconnect,
                    onSendDemoPacket: onSendDemoPacket,
                  ),
                ],
              ],
            ),

          if (liveState.isActivelyWarmingUp &&
              liveState.warmupCountdownSec != null) ...[
            const SizedBox(height: 14),
            _WarmupCountdownBar(
              remainingSec: liveState.warmupCountdownSec!,
              totalSec: liveState.warmupTotalSec,
              progress: liveState.warmupProgress,
            ),
          ],

          const SizedBox(height: 18),

          // 3. Frosted Glass Room Comfort Bar (Suhu, Kelembapan, Wi-Fi RSSI)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.18),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: _ComfortMiniItem(
                        icon: Icons.thermostat_rounded,
                        label: 'Suhu Kamar',
                        value: !hasData
                            ? '-- °C'
                            : (telemetry!.aht21Ok
                                ? '${telemetry!.tempC.toStringAsFixed(1)} °C'
                                : 'No Data'),
                      ),
                    ),
                  ),
                ),
                Container(
                  width: 1,
                  height: 26,
                  margin: const EdgeInsets.symmetric(horizontal: 6),
                  color: Colors.white.withValues(alpha: 0.22),
                ),
                Expanded(
                  child: Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: _ComfortMiniItem(
                        icon: Icons.water_drop_rounded,
                        label: 'Kelembapan',
                        value: !hasData
                            ? '-- %'
                            : (telemetry!.aht21Ok
                                ? '${telemetry!.rh.toStringAsFixed(0)} %'
                                : 'No Data'),
                      ),
                    ),
                  ),
                ),
                Container(
                  width: 1,
                  height: 26,
                  margin: const EdgeInsets.symmetric(horizontal: 6),
                  color: Colors.white.withValues(alpha: 0.22),
                ),
                Expanded(
                  child: Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: _ComfortMiniItem(
                        icon: Icons.wifi_rounded,
                        label: 'Sinyal ESP',
                        value:
                            hasData ? '${telemetry!.wifiRssi} dBm' : '-- dBm',
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _HeroTextAndActions extends StatelessWidget {
  final bool hasData;
  final bool isSimulationMode;
  final String headline;
  final String advice;
  final LiveIaqState liveState;
  final VoidCallback onReconnect;
  final VoidCallback onSendDemoPacket;

  const _HeroTextAndActions({
    required this.hasData,
    required this.isSimulationMode,
    required this.headline,
    required this.advice,
    required this.liveState,
    required this.onReconnect,
    required this.onSendDemoPacket,
  });

  @override
  Widget build(BuildContext context) {
    final showButtons = !hasData &&
        (!liveState.isBrokerConnected || isSimulationMode);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          headline,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 26,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.3,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          advice,
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.90),
            fontSize: 13.5,
            height: 1.4,
          ),
        ),
        if (showButtons) ...[
          const SizedBox(height: 12),
          _QuickHeroActionButtons(
            liveState: liveState,
            isSimulationMode: isSimulationMode,
            onReconnect: onReconnect,
            onSendDemoPacket: onSendDemoPacket,
          ),
        ],
      ],
    );
  }
}

class _QuickHeroActionButtons extends StatelessWidget {
  final LiveIaqState liveState;
  final bool isSimulationMode;
  final VoidCallback onReconnect;
  final VoidCallback onSendDemoPacket;

  const _QuickHeroActionButtons({
    required this.liveState,
    required this.isSimulationMode,
    required this.onReconnect,
    required this.onSendDemoPacket,
  });

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        if (!liveState.isBrokerConnected)
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: const Color(0xFF0F172A),
              visualDensity: VisualDensity.compact,
            ),
            onPressed: liveState.isConnecting ? null : onReconnect,
            icon: const Icon(Icons.wifi_tethering_rounded, size: 17),
            label: const Text(
              'Hubungkan MQTT',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
        if (liveState.isBrokerConnected && isSimulationMode)
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: const Color(0xFF0F766E),
              visualDensity: VisualDensity.compact,
            ),
            onPressed: onSendDemoPacket,
            icon: const Icon(Icons.bolt_rounded, size: 17),
            label: const Text(
              'Kirim Contoh Data Uji',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
      ],
    );
  }
}

class _GlowingRingScore extends StatelessWidget {
  final bool hasData;
  final String? centerOverride;
  final double score;
  final IaqCategory category;
  final double size;

  const _GlowingRingScore({
    required this.hasData,
    this.centerOverride,
    required this.score,
    required this.category,
    this.size = 104,
  });

  @override
  Widget build(BuildContext context) {
    final centerText =
        centerOverride ?? (hasData ? category.label.toUpperCase() : '--');
    return SizedBox(
      width: size,
      height: size,
      child: TweenAnimationBuilder<double>(
        tween: Tween<double>(begin: 0.0, end: hasData ? score : 0.0),
        duration: const Duration(milliseconds: 600),
        curve: Curves.easeOutCubic,
        builder: (context, val, _) {
          return CustomPaint(
            painter: _RingArcPainter(progress: val, hasData: hasData),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    centerText,
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w900,
                      fontSize:
                          centerOverride != null ? size * 0.135 : size * 0.17,
                      letterSpacing: 0.5,
                    ),
                  ),
                  Text(
                    'STATUS',
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.72),
                      fontSize: 9.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.0,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _RingArcPainter extends CustomPainter {
  final double progress;
  final bool hasData;

  _RingArcPainter({required this.progress, required this.hasData});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2 - 7;
    final rect = Rect.fromCircle(center: center, radius: radius);

    const startAngle = 0.75 * math.pi;
    const totalSweep = 1.5 * math.pi;

    final bgPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.22)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 8.5
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, startAngle, totalSweep, false, bgPaint);

    if (hasData) {
      final fgPaint = Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 8.5
        ..strokeCap = StrokeCap.round;
      canvas.drawArc(
        rect,
        startAngle,
        (progress.clamp(0.08, 1.0)) * totalSweep,
        false,
        fgPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _RingArcPainter oldDelegate) {
    return oldDelegate.progress != progress || oldDelegate.hasData != hasData;
  }
}

class _GlassPill extends StatelessWidget {
  final IconData icon;
  final double iconSize;
  final Color iconColor;
  final String label;
  final VoidCallback? onTap;

  const _GlassPill({
    required this.icon,
    this.iconSize = 13,
    required this.iconColor,
    required this.label,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final pill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.20),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white.withValues(alpha: 0.20)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: iconSize, color: iconColor),
          const SizedBox(width: 6),
          Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return pill;
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: onTap,
      child: pill,
    );
  }
}

class _ComfortMiniItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;

  const _ComfortMiniItem({
    required this.icon,
    required this.label,
    required this.value,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: Colors.white.withValues(alpha: 0.85), size: 17),
        const SizedBox(width: 6),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.72),
                fontSize: 10.5,
              ),
            ),
            Text(
              value,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w800,
                fontSize: 13,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _WarmupCountdownBar extends StatelessWidget {
  final int remainingSec;
  final int totalSec;
  final double progress;

  const _WarmupCountdownBar({
    required this.remainingSec,
    required this.totalSec,
    required this.progress,
  });

  @override
  Widget build(BuildContext context) {
    final pct = (progress * 100).round().clamp(0, 100);
    final mmSs = IaqCategoryGauge.formatWarmupMmSs(remainingSec);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.white.withValues(alpha: 0.22)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.timer_outlined,
                size: 16,
                color: Color(0xFFBAE6FD),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  remainingSec > 0
                      ? 'Sisa waktu warm-up sensor: $mmSs'
                      : 'Menyelesaikan stabilisasi akhir...',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Text(
                '$pct%',
                style: const TextStyle(
                  color: Color(0xFFBAE6FD),
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 6,
              backgroundColor: Colors.white.withValues(alpha: 0.18),
              valueColor: const AlwaysStoppedAnimation<Color>(
                Color(0xFF7DD3FC),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
