import 'dart:math' as math;
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../../core/models/iaq_models.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/chart_axis_helper.dart';
import '../../../core/widgets/responsive_frame.dart';
import '../providers/history_provider.dart';

/// Responsive Smart-Home History Screen with colorful metric accents and offline fallback.
class HistoryScreen extends ConsumerWidget {
  const HistoryScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hState = ref.watch(historyProvider);
    final points = hState.points;
    final accent = AppTheme.metricAccent(hState.metric);

    final values = points.map((p) => p.valueFor(hState.metric)).toList();
    final minVal = values.isNotEmpty ? values.reduce(math.min) : null;
    final maxVal = values.isNotEmpty ? values.reduce(math.max) : null;
    final avgVal = values.isNotEmpty
        ? values.reduce((a, b) => a + b) / values.length
        : null;

    return Scaffold(
      appBar: AppBar(
        title: ResponsiveFrame(
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  'Riwayat Kualitas Udara',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
              IconButton(
                tooltip: 'Muat Ulang',
                onPressed: hState.isLoading
                    ? null
                    : () => ref.read(historyProvider.notifier).loadHistory(),
                icon: const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
        ),
      ),
      body: SingleChildScrollView(
        child: ResponsiveFrame(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (hState.isLoading)
                const Padding(
                  padding: EdgeInsets.only(bottom: 10),
                  child: LinearProgressIndicator(minHeight: 3),
                ),

              // Time range chips
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: HistoryRange.values.map((r) {
                    final selected = r == hState.range;
                    return Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(r.label),
                        selected: selected,
                        onSelected: (_) =>
                            ref.read(historyProvider.notifier).setRange(r),
                      ),
                    );
                  }).toList(),
                ),
              ),
              const SizedBox(height: 10),

              // Sensor parameter chips
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    SensorMetricType.eco2,
                    SensorMetricType.tvoc,
                    SensorMetricType.dust,
                    SensorMetricType.temp,
                    SensorMetricType.rh,
                  ].map((m) {
                    final selected = m == hState.metric;
                    return Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: FilterChip(
                        label: Text(
                          m == SensorMetricType.dust ? 'Debu (µg/m³)' : m.title,
                        ),
                        selected: selected,
                        onSelected: (_) =>
                            ref.read(historyProvider.notifier).setMetric(m),
                      ),
                    );
                  }).toList(),
                ),
              ),
              const SizedBox(height: 14),

              // Summary stats row
              Row(
                children: [
                  Expanded(
                    child: _SummaryBox(
                      label: 'Terendah',
                      value: minVal != null
                          ? '${minVal.toStringAsFixed(1)} ${hState.metric.unit}'
                          : '--',
                      accent: accent,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _SummaryBox(
                      label: 'Rata-Rata',
                      value: avgVal != null
                          ? '${avgVal.toStringAsFixed(1)} ${hState.metric.unit}'
                          : '--',
                      accent: accent,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _SummaryBox(
                      label: 'Tertinggi',
                      value: maxVal != null
                          ? '${maxVal.toStringAsFixed(1)} ${hState.metric.unit}'
                          : '--',
                      accent: accent,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),

              Card(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 18, 18, 18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 10,
                            height: 10,
                            decoration: BoxDecoration(
                              color: accent,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Grafik ${hState.metric.title} (${hState.range.label} • ${points.length} sampel)',
                              style: Theme.of(context)
                                  .textTheme
                                  .titleSmall
                                  ?.copyWith(fontWeight: FontWeight.w800),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 18),
                      SizedBox(
                        height: 260,
                        child: points.length < 2
                            ? Center(
                                child: Padding(
                                  padding: const EdgeInsets.all(16),
                                  child: Text(
                                    hState.infoMessage ??
                                        'Belum cukup data pada rentang waktu ini.',
                                    textAlign: TextAlign.center,
                                    style:
                                        Theme.of(context).textTheme.bodySmall,
                                  ),
                                ),
                              )
                            : _HistoryLineChart(
                                points: points,
                                metric: hState.metric,
                                range: hState.range,
                                accent: accent,
                              ),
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
}

class _HistoryLineChart extends StatelessWidget {
  final List<HistoryPoint> points;
  final SensorMetricType metric;
  final HistoryRange range;
  final Color accent;

  const _HistoryLineChart({
    required this.points,
    required this.metric,
    required this.range,
    required this.accent,
  });

  @override
  Widget build(BuildContext context) {
    final spots = <FlSpot>[];
    double minY = double.infinity;
    double maxY = double.negativeInfinity;

    for (int i = 0; i < points.length; i++) {
      final y = points[i].valueFor(metric);
      spots.add(FlSpot(i.toDouble(), y));
      minY = math.min(minY, y);
      maxY = math.max(maxY, y);
    }

    final pad = math.max(1.0, (maxY - minY) * 0.16);
    final dateFmt = (range == HistoryRange.d7 || range == HistoryRange.d30)
        ? DateFormat('dd/MM')
        : DateFormat('HH:mm');
    final tickIndices = ChartAxisHelper.selectTimeTickIndices(points.length);

    return LineChart(
      LineChartData(
        minX: 0,
        maxX: (points.length - 1).toDouble(),
        minY: math.max(0.0, minY - pad),
        maxY: maxY + pad,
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
                pointCount: points.length,
                tickIndices: tickIndices,
                fontSize: 10.5,
                formatLabel: (idx) => dateFmt.format(
                  DateTime.fromMillisecondsSinceEpoch(points[idx].ts * 1000),
                ),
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
            getTooltipItems: (touched) {
              return touched.map((s) {
                final idx = s.x.round().clamp(0, points.length - 1);
                final p = points[idx];
                final dt = DateFormat('dd/MM HH:mm').format(
                  DateTime.fromMillisecondsSinceEpoch(p.ts * 1000),
                );
                return LineTooltipItem(
                  '$dt (${p.category.label})\n${s.y.toStringAsFixed(1)} ${metric.unit}',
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
            isCurved: points.length <= 120,
            preventCurveOverShooting: true,
            color: accent,
            barWidth: 2.5,
            dotData: FlDotData(show: points.length <= 24),
            belowBarData: BarAreaData(
              show: true,
              gradient: LinearGradient(
                colors: [
                  accent.withValues(alpha: 0.24),
                  accent.withValues(alpha: 0.02),
                ],
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SummaryBox extends StatelessWidget {
  final String label;
  final String value;
  final Color accent;

  const _SummaryBox({
    required this.label,
    required this.value,
    required this.accent,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
        child: Column(
          children: [
            Text(
              label,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
            const SizedBox(height: 4),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                value,
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: accent,
                    ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
