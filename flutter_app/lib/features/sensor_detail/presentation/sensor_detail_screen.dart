import 'dart:math' as math;
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../../core/constants/iaq_defaults.dart';
import '../../../core/models/iaq_models.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/chart_axis_helper.dart';
import '../../../core/widgets/responsive_frame.dart';
import '../../dashboard/providers/live_iaq_provider.dart';
import '../../settings/providers/settings_provider.dart';

/// Responsive Sensor Detail Screen with vibrant header accent and live trend chart.
class SensorDetailScreen extends ConsumerWidget {
  final SensorMetricType metric;

  const SensorDetailScreen({super.key, required this.metric});

  (double?, double?) _thresholdsFor(ThresholdConfig cfg) {
    switch (metric) {
      case SensorMetricType.eco2:
        return (cfg.eco2GoodMax, cfg.eco2ModerateMax);
      case SensorMetricType.tvoc:
        return (cfg.tvocGoodMax, cfg.tvocModerateMax);
      case SensorMetricType.dust:
        return (cfg.dustGoodMax, cfg.dustModerateMax);
      case SensorMetricType.aqiUba:
        return (cfg.aqiGoodMax.toDouble(), cfg.aqiModerateMax.toDouble());
      case SensorMetricType.temp:
      case SensorMetricType.rh:
        return (null, null);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final live = ref.watch(liveIaqProvider);
    final thresholds = ref.watch(thresholdsProvider);
    final accent = AppTheme.metricAccent(metric);

    final buffer =
        live.liveBuffer.where((e) => e.isMetricOk(metric)).toList();
    final latest = live.latest;
    final sensorMissing = latest != null && !latest.isMetricOk(metric);
    final currentVal =
        (latest != null && !sensorMissing) ? latest.valueFor(metric) : null;
    final hasCategory =
        metric != SensorMetricType.temp && metric != SensorMetricType.rh;
    final cat = (currentVal != null && hasCategory)
        ? thresholds.classifyMetric(metric, currentVal)
        : null;

    final values = buffer.map((e) => e.valueFor(metric)).toList();
    final minVal = values.isNotEmpty ? values.reduce(math.min) : null;
    final maxVal = values.isNotEmpty ? values.reduce(math.max) : null;
    final avgVal = values.isNotEmpty
        ? values.reduce((a, b) => a + b) / values.length
        : null;

    final (goodLimit, modLimit) = _thresholdsFor(thresholds);

    return Scaffold(
      appBar: AppBar(
        title: Text(
          metric.title,
          style: const TextStyle(fontWeight: FontWeight.w800),
        ),
      ),
      body: SingleChildScrollView(
        child: ResponsiveFrame(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
          child: Column(
            children: [
              // Gradient metric header banner
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [accent, accent.withValues(alpha: 0.78)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(22),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            AppTheme.metricSubtitle(metric),
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.88),
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 6),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.baseline,
                              textBaseline: TextBaseline.alphabetic,
                              children: [
                                Text(
                                  sensorMissing
                                      ? 'No data, check the sensor'
                                      : (currentVal != null
                                          ? (metric == SensorMetricType.aqiUba ||
                                                  metric ==
                                                      SensorMetricType.eco2 ||
                                                  metric ==
                                                      SensorMetricType.tvoc
                                              ? currentVal.toStringAsFixed(0)
                                              : currentVal.toStringAsFixed(1))
                                          : '--'),
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: sensorMissing ? 22 : 38,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                                if (!sensorMissing) ...[
                                  const SizedBox(width: 6),
                                  Text(
                                    metric.unit,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (cat != null)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.22),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.4),
                          ),
                        ),
                        child: Text(
                          cat.label.toUpperCase(),
                          style: const TextStyle(
                            fontWeight: FontWeight.w900,
                            color: Colors.white,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 12),

              Row(
                children: [
                  Expanded(
                    child: _StatMiniCard(
                      label: 'Terendah',
                      value: minVal != null ? minVal.toStringAsFixed(1) : '--',
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _StatMiniCard(
                      label: 'Rata-Rata',
                      value: avgVal != null ? avgVal.toStringAsFixed(1) : '--',
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _StatMiniCard(
                      label: 'Tertinggi',
                      value: maxVal != null ? maxVal.toStringAsFixed(1) : '--',
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),

              Card(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 16, 18, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Grafik Live (${buffer.length} paket terakhir)',
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w800,
                            ),
                      ),
                      const SizedBox(height: 16),
                      SizedBox(
                        height: 230,
                        child: buffer.length < 2
                            ? const Center(
                                child: Text(
                                  'Menunggu minimal 2 kiriman data untuk menampilkan grafik...',
                                  textAlign: TextAlign.center,
                                ),
                              )
                            : _buildLiveChart(
                                context,
                                buffer,
                                goodLimit,
                                modLimit,
                                accent,
                              ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),

              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.info_outline_rounded,
                              size: 18, color: accent),
                          const SizedBox(width: 8),
                          Text(
                            'Penjelasan Parameter & Sensor',
                            style: Theme.of(context)
                                .textTheme
                                .titleSmall
                                ?.copyWith(fontWeight: FontWeight.w800),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        metric.description,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLiveChart(
    BuildContext context,
    List<TelemetryData> buffer,
    double? goodLimit,
    double? modLimit,
    Color accent,
  ) {
    final spots = <FlSpot>[];
    double yMin = double.infinity;
    double yMax = double.negativeInfinity;

    for (int i = 0; i < buffer.length; i++) {
      final y = buffer[i].valueFor(metric);
      spots.add(FlSpot(i.toDouble(), y));
      if (y < yMin) yMin = y;
      if (y > yMax) yMax = y;
    }

    if (goodLimit != null) {
      yMax = math.max(yMax, goodLimit * 1.05);
    }
    final pad = math.max(1.0, (yMax - yMin) * 0.18);
    final chartMinY = math.max(0.0, yMin - pad);
    final chartMaxY = yMax + pad;
    final tickIndices = ChartAxisHelper.selectTimeTickIndices(buffer.length);

    return LineChart(
      LineChartData(
        minX: 0,
        maxX: (buffer.length - 1).toDouble(),
        minY: chartMinY,
        maxY: chartMaxY,
        extraLinesData: ExtraLinesData(
          horizontalLines: [
            if (goodLimit != null)
              HorizontalLine(
                y: goodLimit,
                color: IaqDefaults.goodColor.withValues(alpha: 0.75),
                strokeWidth: 1.3,
                dashArray: [6, 4],
              ),
            if (modLimit != null && modLimit <= chartMaxY * 1.3)
              HorizontalLine(
                y: modLimit,
                color: IaqDefaults.badColor.withValues(alpha: 0.75),
                strokeWidth: 1.3,
                dashArray: [6, 4],
              ),
          ],
        ),
        gridData: const FlGridData(show: true, drawVerticalLine: false),
        borderData: FlBorderData(show: false),
        titlesData: FlTitlesData(
          topTitles: const AxisTitles(
            sideTitles: SideTitles(showTitles: false),
          ),
          rightTitles: const AxisTitles(
            sideTitles: SideTitles(showTitles: false),
          ),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 28,
              interval: 1,
              getTitlesWidget: (val, _) =>
                  ChartAxisHelper.buildBottomTimeLabel(
                val: val,
                pointCount: buffer.length,
                tickIndices: tickIndices,
                fontSize: 10,
                formatLabel: (idx) =>
                    DateFormat('HH:mm:ss').format(buffer[idx].receivedAt),
              ),
            ),
          ),
          leftTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 44,
              getTitlesWidget: (val, meta) {
                if (!ChartAxisHelper.shouldShowYLabel(val, meta)) {
                  return const SizedBox.shrink();
                }
                return Text(
                  val.toStringAsFixed(0),
                  style: const TextStyle(fontSize: 10.5),
                );
              },
            ),
          ),
        ),
        lineTouchData: LineTouchData(
          touchTooltipData: LineTouchTooltipData(
            getTooltipColor: (_) => const Color(0xE60F172A),
            getTooltipItems: (touchedSpots) {
              return touchedSpots.map((s) {
                final idx = s.x.round().clamp(0, buffer.length - 1);
                final ts =
                    DateFormat('HH:mm:ss').format(buffer[idx].receivedAt);
                return LineTooltipItem(
                  '$ts\n${s.y.toStringAsFixed(1)} ${metric.unit}',
                  const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 11.5,
                  ),
                );
              }).toList();
            },
          ),
        ),
        lineBarsData: [
          LineChartBarData(
            spots: spots,
            isCurved: true,
            preventCurveOverShooting: true,
            color: accent,
            barWidth: 2.8,
            dotData: FlDotData(show: buffer.length <= 20),
            belowBarData: BarAreaData(
              show: true,
              color: accent.withValues(alpha: 0.16),
            ),
          ),
        ],
      ),
    );
  }
}

class _StatMiniCard extends StatelessWidget {
  final String label;
  final String value;

  const _StatMiniCard({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        child: Column(
          children: [
            Text(
              label,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
            const SizedBox(height: 4),
            Text(
              value,
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
            ),
          ],
        ),
      ),
    );
  }
}
