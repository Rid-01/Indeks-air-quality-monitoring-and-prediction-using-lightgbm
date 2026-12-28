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
import '../providers/forecast_provider.dart';

/// Smart-Home AI Forecast Screen (1-6 hours ahead with P10-P90 uncertainty band).
class ForecastScreen extends ConsumerWidget {
  const ForecastScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final fcState = ref.watch(forecastProvider);
    final live = ref.watch(liveIaqProvider);
    final thresholds = ref.watch(thresholdsProvider);
    final settings = ref.watch(settingsProvider);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final forecast = fcState.forecast;

    // Strictly reject displaying forecast curves when live device sensors are invalid/missing
    // OR when the AI Worker explicitly rejected forecasting (`status == "no_data"`).
    final liveSensorInvalid = live.latest != null &&
        (!live.latest!.valid || live.latest!.anySensorMissing);
    final forecastRejected =
        liveSensorInvalid || (forecast != null && forecast.isNoData);

    // Determine worst predicted category across next 6 hours for summary banner
    var worstPredicted = IaqCategory.baik;
    if (forecast != null && !forecastRejected) {
      for (final h in forecast.horizons) {
        if (h.category.rank > worstPredicted.rank) {
          worstPredicted = h.category;
        }
      }
    }

    return Scaffold(
      appBar: AppBar(
        title: ResponsiveFrame(
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  'Prediksi AI (1–6 Jam)',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
              IconButton(
                tooltip: 'Hitung Ulang Prediksi',
                onPressed: fcState.isLoading
                    ? null
                    : () => ref
                        .read(forecastProvider.notifier)
                        .fetchLatest(triggerRecalculate: true),
                icon: const Icon(Icons.bolt_rounded),
              ),
              IconButton(
                tooltip: 'Segarkan',
                onPressed: fcState.isLoading
                    ? null
                    : () => ref.read(forecastProvider.notifier).fetchLatest(),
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
              if (fcState.isLoading)
                const Padding(
                  padding: EdgeInsets.only(bottom: 10),
                  child: LinearProgressIndicator(minHeight: 3),
                ),

              if (forecastRejected)
                Card(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                    side: BorderSide(
                      color: IaqDefaults.badColor.withValues(alpha: 0.55),
                      width: 1.4,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: IaqDefaults.badColor.withValues(alpha: 0.14),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.sensors_off_rounded,
                            size: 36,
                            color: IaqDefaults.badColor,
                          ),
                        ),
                        const SizedBox(height: 14),
                        const Text(
                          'Prediksi AI Ditolak — Data Tidak Valid / Belum Ada',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 16,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          forecast?.message ??
                              'Perangkat "${settings.deviceId}" belum memiliki pembacaan sensor yang valid '
                                  '(sensor belum dipasang atau sedang pemanasan). '
                                  'Pastikan seluruh sensor terbaca normal di Dashboard agar AI dapat membuat prediksi.',
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                )
              else if (fcState.errorMessage != null && forecast == null)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: Theme.of(context)
                                .colorScheme
                                .primary
                                .withValues(alpha: 0.12),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            Icons.auto_awesome_rounded,
                            size: 34,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ),
                        const SizedBox(height: 14),
                        const Text(
                          'Menunggu Server Peramal AI di Laptop',
                          style: TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 16,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Nyalakan `python -m app.main` di folder ai_worker laptop (${settings.apiBaseUrl}) untuk melihat grafik ramalan 1–6 jam ke depan.',
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 16),
                        FilledButton.icon(
                          onPressed: () =>
                              ref.read(forecastProvider.notifier).fetchLatest(),
                          icon: const Icon(Icons.refresh_rounded),
                          label: const Text('Muat Ramalan Sekarang'),
                        ),
                      ],
                    ),
                  ),
                ),

              if (forecast != null && !forecastRejected) ...[
                // Vibrant Gradient Outlook Summary Banner
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: AppTheme.heroGradient(
                        hasData: true,
                        category: worstPredicted,
                        isDark: isDark,
                      ),
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(22),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          _MiniTag(text: 'Model: ${forecast.model}'),
                          _MiniTag(
                            text: forecast.isLearning
                                ? 'Baseline Sementara'
                                : forecast.isPretrained
                                    ? 'LightGBM • Training Data Sintetis'
                                    : 'LightGBM • Data Asli Perangkat',
                          ),
                          if (forecast.ownValidHours != null)
                            _MiniTag(
                              text:
                                  'Data perangkat: ${forecast.ownValidHours} jam',
                            ),
                          _MiniTag(
                            text:
                                'Update ${DateFormat('HH:mm').format(DateTime.fromMillisecondsSinceEpoch(forecast.generatedAt * 1000))}',
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(
                        worstPredicted == IaqCategory.baik
                            ? '6 Jam ke Depan Udara Diprediksi Tetap Baik'
                            : 'Perhatian: Potensi Udara ${worstPredicted.label} dalam 6 Jam ke Depan',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 19,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      if (forecast.isLearning || forecast.isPretrained) ...[
                        const SizedBox(height: 4),
                        Text(
                          forecast.message ??
                              (forecast.isPretrained
                                  ? 'Model LightGBM hasil training data sintetis 30 hari, memprediksi kurva 1–6 jam langsung dari pembacaan sensor real-time perangkat ini.'
                                  : 'Mode Pembelajaran: memakai baseline sementara hingga histori sensor cukup.'),
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.88),
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 14),

                SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<SensorMetricType>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(
                        value: SensorMetricType.eco2,
                        label: Text('eCO2'),
                        icon: Icon(Icons.co2_rounded, size: 17),
                      ),
                      ButtonSegment(
                        value: SensorMetricType.tvoc,
                        label: Text('TVOC'),
                        icon: Icon(Icons.air_rounded, size: 17),
                      ),
                      ButtonSegment(
                        value: SensorMetricType.dust,
                        label: Text('Debu'),
                        icon: Icon(Icons.blur_on_rounded, size: 17),
                      ),
                    ],
                    selected: {fcState.selectedMetric},
                    onSelectionChanged: (sel) => ref
                        .read(forecastProvider.notifier)
                        .selectMetric(sel.first),
                  ),
                ),
                const SizedBox(height: 14),

                Card(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 16, 18, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Kurva Ramalan ${fcState.selectedMetric.title}',
                          style:
                              Theme.of(context).textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.w800,
                                  ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          'Garis tegas = tebakan utama (P50) • Bayangan warna = rentang batas bawah P10 s.d. atas P90',
                          style:
                              Theme.of(context).textTheme.labelSmall?.copyWith(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant,
                                  ),
                        ),
                        const SizedBox(height: 18),
                        SizedBox(
                          height: 235,
                          child: _ForecastFanChart(
                            horizons: forecast.horizons,
                            metric: fcState.selectedMetric,
                            thresholds: thresholds,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 18),

                Text(
                  'Perkiraan Kondisi Tiap Jam',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                ),
                const SizedBox(height: 10),

                GridView(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 500,
                    mainAxisExtent: 122,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 10,
                  ),
                  children: forecast.horizons.map((h) {
                    final targetTime = DateTime.fromMillisecondsSinceEpoch(
                      (forecast.generatedAt + h.hHours * 3600) * 1000,
                    );
                    final catColor = AppTheme.categoryColor(h.category.label);
                    return Card(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Row(
                              children: [
                                Text(
                                  '+${h.hHours} Jam (${DateFormat('HH:00').format(targetTime)})',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                    fontSize: 13.5,
                                  ),
                                ),
                                const Spacer(),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: AppTheme.categorySoftBg(
                                      h.category.label,
                                      isDark,
                                    ),
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(color: catColor),
                                  ),
                                  child: Text(
                                    h.category.label,
                                    style: TextStyle(
                                      fontWeight: FontWeight.w800,
                                      fontSize: 11.5,
                                      color: catColor,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            Row(
                              children: [
                                Expanded(
                                  child: _HorizonParamColumn(
                                    label: 'eCO2 (ppm)',
                                    band: h.eco2,
                                    decimals: 0,
                                  ),
                                ),
                                Expanded(
                                  child: _HorizonParamColumn(
                                    label: 'TVOC (ppb)',
                                    band: h.tvoc,
                                    decimals: 0,
                                  ),
                                ),
                                Expanded(
                                  child: _HorizonParamColumn(
                                    label: 'Debu (µg/m³)',
                                    band: h.dust,
                                    decimals: 1,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    );
                  }).toList(),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _MiniTag extends StatelessWidget {
  final String text;
  const _MiniTag({required this.text});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.20),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Text(
        text,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 11,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _ForecastFanChart extends StatelessWidget {
  final List<ForecastHorizonItem> horizons;
  final SensorMetricType metric;
  final ThresholdConfig thresholds;

  const _ForecastFanChart({
    required this.horizons,
    required this.metric,
    required this.thresholds,
  });

  @override
  Widget build(BuildContext context) {
    if (horizons.isEmpty) {
      return const Center(child: Text('Data horizon kosong.'));
    }

    final p10Spots = <FlSpot>[];
    final p50Spots = <FlSpot>[];
    final p90Spots = <FlSpot>[];

    double minY = double.infinity;
    double maxY = double.negativeInfinity;

    for (final h in horizons) {
      final x = h.hHours.toDouble();
      final b = h.bandFor(metric);
      p10Spots.add(FlSpot(x, b.p10));
      p50Spots.add(FlSpot(x, b.p50));
      p90Spots.add(FlSpot(x, b.p90));
      minY = math.min(minY, b.p10);
      maxY = math.max(maxY, b.p90);
    }

    final (goodLimit, modLimit) = switch (metric) {
      SensorMetricType.tvoc => (
        thresholds.tvocGoodMax,
        thresholds.tvocModerateMax
      ),
      SensorMetricType.dust => (
        thresholds.dustGoodMax,
        thresholds.dustModerateMax
      ),
      _ => (thresholds.eco2GoodMax, thresholds.eco2ModerateMax),
    };

    maxY = math.max(maxY, goodLimit * 1.05);
    final pad = math.max(2.0, (maxY - minY) * 0.18);
    final chartMinY = math.max(0.0, minY - pad);
    final chartMaxY = maxY + pad;
    final accent = AppTheme.metricAccent(metric);

    return LineChart(
      LineChartData(
        minX: 1,
        maxX: 6,
        minY: chartMinY,
        maxY: chartMaxY,
        gridData: const FlGridData(show: true, drawVerticalLine: true),
        borderData: FlBorderData(show: false),
        extraLinesData: ExtraLinesData(
          horizontalLines: [
            HorizontalLine(
              y: goodLimit,
              color: IaqDefaults.goodColor.withValues(alpha: 0.75),
              strokeWidth: 1.3,
              dashArray: [6, 4],
            ),
            if (modLimit <= chartMaxY * 1.25)
              HorizontalLine(
                y: modLimit,
                color: IaqDefaults.badColor.withValues(alpha: 0.75),
                strokeWidth: 1.3,
                dashArray: [6, 4],
              ),
          ],
        ),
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
              interval: 1,
              reservedSize: 28,
              getTitlesWidget: (val, _) => Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '+${val.toInt()}j',
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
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
        betweenBarsData: [
          BetweenBarsData(
            fromIndex: 0,
            toIndex: 2,
            color: accent.withValues(alpha: 0.22),
          ),
        ],
        lineTouchData: LineTouchData(
          touchTooltipData: LineTouchTooltipData(
            getTooltipColor: (_) => const Color(0xE60F172A),
            getTooltipItems: (spots) {
              return spots.map((spot) {
                final label = spot.barIndex == 0
                    ? 'P10'
                    : (spot.barIndex == 1 ? 'P50' : 'P90');
                return LineTooltipItem(
                  '$label: ${spot.y.toStringAsFixed(1)}',
                  TextStyle(
                    color: spot.barIndex == 1
                        ? Colors.tealAccent
                        : Colors.white70,
                    fontWeight: spot.barIndex == 1
                        ? FontWeight.w800
                        : FontWeight.w500,
                    fontSize: 11.5,
                  ),
                );
              }).toList();
            },
          ),
        ),
        lineBarsData: [
          LineChartBarData(
            spots: p10Spots,
            isCurved: true,
            preventCurveOverShooting: true,
            color: accent.withValues(alpha: 0.45),
            barWidth: 1.3,
            dashArray: [4, 4],
            dotData: const FlDotData(show: false),
          ),
          LineChartBarData(
            spots: p50Spots,
            isCurved: true,
            preventCurveOverShooting: true,
            color: accent,
            barWidth: 3.2,
            dotData: const FlDotData(show: true),
          ),
          LineChartBarData(
            spots: p90Spots,
            isCurved: true,
            preventCurveOverShooting: true,
            color: accent.withValues(alpha: 0.45),
            barWidth: 1.3,
            dashArray: [4, 4],
            dotData: const FlDotData(show: false),
          ),
        ],
      ),
    );
  }
}

class _HorizonParamColumn extends StatelessWidget {
  final String label;
  final QuantileBand band;
  final int decimals;

  const _HorizonParamColumn({
    required this.label,
    required this.band,
    required this.decimals,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontSize: 10.5,
              ),
        ),
        Text(
          band.p50.toStringAsFixed(decimals),
          style: Theme.of(context).textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w800,
              ),
        ),
        Text(
          '${band.p10.toStringAsFixed(decimals)}–${band.p90.toStringAsFixed(decimals)}',
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                fontSize: 10,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
        ),
      ],
    );
  }
}
