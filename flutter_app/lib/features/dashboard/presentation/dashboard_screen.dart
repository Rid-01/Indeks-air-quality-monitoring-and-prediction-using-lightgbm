import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/models/iaq_models.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/responsive_frame.dart';
import '../../forecast/providers/forecast_provider.dart';
import '../../sensor_detail/presentation/sensor_detail_screen.dart';
import '../../settings/providers/settings_provider.dart';
import '../providers/live_iaq_provider.dart';
import '../widgets/iaq_category_gauge.dart';
import '../widgets/sensor_metric_card.dart';

/// Smart-Home IAQ Dashboard: responsive centered container, rich gradient Hero Card,
/// proportional fixed-height sensor cards with color bars, and 1-6h forecast strip.
class DashboardScreen extends ConsumerWidget {
  final VoidCallback onJumpToForecast;
  final VoidCallback onJumpToSettings;

  const DashboardScreen({
    super.key,
    required this.onJumpToForecast,
    required this.onJumpToSettings,
  });

  void _openDetail(BuildContext context, SensorMetricType metric) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SensorDetailScreen(metric: metric),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final thresholds = ref.watch(thresholdsProvider);
    final live = ref.watch(liveIaqProvider);
    final forecastState = ref.watch(forecastProvider);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final sample = live.latest;
    final eval = sample != null
        ? thresholds.evaluateWorst(
            eco2: sample.ens160Ok ? sample.eco2Ppm : null,
            tvoc: sample.ens160Ok ? sample.tvocPpb : null,
            dust: sample.dustOk ? sample.dustUgm3 : null,
            aqiUba: sample.ens160Ok ? sample.aqiUba : null,
          )
        : (overall: IaqCategory.baik, triggers: <String>[]);

    return Scaffold(
      appBar: AppBar(
        title: ResponsiveFrame(
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Theme.of(context)
                      .colorScheme
                      .primary
                      .withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  Icons.air_rounded,
                  size: 20,
                  color: Theme.of(context).colorScheme.primary,
                ),
              ),
              const SizedBox(width: 10),
              const Expanded(
                child: Text(
                  'Indeks Air Quality',
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 19),
                ),
              ),
              IconButton(
                tooltip: 'Ganti Tema Terang / Gelap',
                onPressed: () {
                  final nextMode = isDark ? ThemeMode.light : ThemeMode.dark;
                  ref.read(settingsProvider.notifier).setThemeMode(nextMode);
                },
                icon: Icon(
                  isDark ? Icons.light_mode_rounded : Icons.dark_mode_rounded,
                  size: 20,
                ),
              ),
            ],
          ),
        ),
      ),
      body: RefreshIndicator(
        onRefresh: () async {
          await ref.read(liveIaqProvider.notifier).connectWithCurrentSettings();
          await ref.read(forecastProvider.notifier).fetchLatest();
        },
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: ResponsiveFrame(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 1. Unified Smart-Home Gradient Hero Banner
                IaqCategoryGauge(
                  category: eval.overall,
                  triggers: eval.triggers,
                  telemetry: sample,
                  thresholds: thresholds,
                  settings: settings,
                  liveState: live,
                  onReconnect: () => ref
                      .read(liveIaqProvider.notifier)
                      .connectWithCurrentSettings(),
                  onSendDemoPacket: () {
                    ref
                        .read(liveIaqProvider.notifier)
                        .publishLoopbackTestPacket();
                  },
                  onOpenSettings: onJumpToSettings,
                ),
                const SizedBox(height: 20),

                // 2. Section header
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    Text(
                      'Rincian Sensor Udara',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                          ),
                    ),
                    Text(
                      'Ketuk kartu untuk melihat grafik tren',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // 3. Fixed-height Responsive Grid (NEVER stretches into giant blank white boxes!)
                GridView(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 350,
                    mainAxisExtent: 152,
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 12,
                  ),
                  children: [
                    SensorMetricCard(
                      metric: SensorMetricType.eco2,
                      isSensorMissing: sample != null && !sample.ens160Ok,
                      rawValue:
                          (sample != null && sample.ens160Ok) ? sample.eco2Ppm : null,
                      valueText: (sample != null && sample.ens160Ok)
                          ? sample.eco2Ppm.toStringAsFixed(0)
                          : '--',
                      category: (sample != null && sample.ens160Ok)
                          ? thresholds.classifyMetric(
                              SensorMetricType.eco2,
                              sample.eco2Ppm,
                            )
                          : null,
                      goodMax: thresholds.eco2GoodMax,
                      moderateMax: thresholds.eco2ModerateMax,
                      limitHint:
                          'Aman <${thresholds.eco2GoodMax.toInt()} • Pengap >${thresholds.eco2ModerateMax.toInt()} ppm',
                      icon: Icons.co2_rounded,
                      onTap: () => _openDetail(context, SensorMetricType.eco2),
                    ),
                    SensorMetricCard(
                      metric: SensorMetricType.tvoc,
                      isSensorMissing: sample != null && !sample.ens160Ok,
                      rawValue:
                          (sample != null && sample.ens160Ok) ? sample.tvocPpb : null,
                      valueText: (sample != null && sample.ens160Ok)
                          ? sample.tvocPpb.toStringAsFixed(0)
                          : '--',
                      category: (sample != null && sample.ens160Ok)
                          ? thresholds.classifyMetric(
                              SensorMetricType.tvoc,
                              sample.tvocPpb,
                            )
                          : null,
                      goodMax: thresholds.tvocGoodMax,
                      moderateMax: thresholds.tvocModerateMax,
                      limitHint:
                          'Aman <${thresholds.tvocGoodMax.toInt()} • Pekat >${thresholds.tvocModerateMax.toInt()} ppb',
                      icon: Icons.air_rounded,
                      onTap: () => _openDetail(context, SensorMetricType.tvoc),
                    ),
                    SensorMetricCard(
                      metric: SensorMetricType.dust,
                      isSensorMissing: sample != null && !sample.dustOk,
                      rawValue:
                          (sample != null && sample.dustOk) ? sample.dustUgm3 : null,
                      valueText: (sample != null && sample.dustOk)
                          ? sample.dustUgm3.toStringAsFixed(1)
                          : '--',
                      category: (sample != null && sample.dustOk)
                          ? thresholds.classifyMetric(
                              SensorMetricType.dust,
                              sample.dustUgm3,
                            )
                          : null,
                      goodMax: thresholds.dustGoodMax,
                      moderateMax: thresholds.dustModerateMax,
                      limitHint:
                          'Bersih <${thresholds.dustGoodMax.toInt()} • Berdebu >${thresholds.dustModerateMax.toInt()} µg/m³',
                      icon: Icons.blur_on_rounded,
                      onTap: () => _openDetail(context, SensorMetricType.dust),
                    ),
                    SensorMetricCard(
                      metric: SensorMetricType.aqiUba,
                      isSensorMissing: sample != null && !sample.ens160Ok,
                      rawValue: (sample != null && sample.ens160Ok)
                          ? sample.aqiUba.toDouble()
                          : null,
                      valueText: (sample != null && sample.ens160Ok)
                          ? '${sample.aqiUba}'
                          : '--',
                      category: (sample != null && sample.ens160Ok)
                          ? thresholds.classifyMetric(
                              SensorMetricType.aqiUba,
                              sample.aqiUba.toDouble(),
                            )
                          : null,
                      goodMax: thresholds.aqiGoodMax.toDouble(),
                      moderateMax: thresholds.aqiModerateMax.toDouble(),
                      limitHint: 'Skor 1–2 Baik • 3 Sedang • 4–5 Buruk',
                      icon: Icons.speed_rounded,
                      onTap: () =>
                          _openDetail(context, SensorMetricType.aqiUba),
                    ),
                    SensorMetricCard(
                      metric: SensorMetricType.temp,
                      isSensorMissing: sample != null && !sample.aht21Ok,
                      rawValue:
                          (sample != null && sample.aht21Ok) ? sample.tempC : null,
                      valueText: (sample != null && sample.aht21Ok)
                          ? sample.tempC.toStringAsFixed(1)
                          : '--',
                      category: null,
                      limitHint: 'Kompensasi otomatis sensor ENS160',
                      icon: Icons.thermostat_rounded,
                      onTap: () => _openDetail(context, SensorMetricType.temp),
                    ),
                    SensorMetricCard(
                      metric: SensorMetricType.rh,
                      isSensorMissing: sample != null && !sample.aht21Ok,
                      rawValue:
                          (sample != null && sample.aht21Ok) ? sample.rh : null,
                      valueText: (sample != null && sample.aht21Ok)
                          ? sample.rh.toStringAsFixed(1)
                          : '--',
                      category: null,
                      limitHint: 'Nyaman ruangan: 45% – 70%',
                      icon: Icons.water_drop_rounded,
                      onTap: () => _openDetail(context, SensorMetricType.rh),
                    ),
                  ],
                ),
                const SizedBox(height: 20),

                // 4. Apple-Weather-style Horizontal 6-Hour Forecast Preview Card
                Card(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: onJumpToForecast,
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.all(7),
                                decoration: BoxDecoration(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .primary
                                      .withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Icon(
                                  Icons.auto_awesome_rounded,
                                  size: 18,
                                  color: Theme.of(context).colorScheme.primary,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'Ramalan AI 1–6 Jam ke Depan',
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleSmall
                                          ?.copyWith(
                                            fontWeight: FontWeight.w800,
                                          ),
                                    ),
                                    Text(
                                      (live.latest != null &&
                                                  (!live.latest!.valid ||
                                                      live.latest!
                                                          .anySensorMissing)) ||
                                              (forecastState.forecast != null &&
                                                  forecastState
                                                      .forecast!.isNoData)
                                          ? 'Prediksi ditolak: menunggu data sensor valid dari perangkat'
                                          : (forecastState.forecast != null
                                              ? 'Model aktif: ${forecastState.forecast!.model}'
                                              : 'Nyalakan AI Worker di laptop untuk melihat ramalan'),
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelSmall
                                          ?.copyWith(
                                            color: Theme.of(context)
                                                .colorScheme
                                                .onSurfaceVariant,
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                              if (forecastState.forecast?.isLearning == true ||
                                  forecastState.forecast?.isPretrained == true)
                                Container(
                                  margin: const EdgeInsets.only(right: 6),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: (forecastState.forecast?.isPretrained ==
                                                true
                                            ? Colors.teal
                                            : Colors.amber)
                                        .withValues(alpha: 0.2),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    forecastState.forecast?.isPretrained == true
                                        ? 'LightGBM AI'
                                        : 'Learning',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color:
                                          forecastState.forecast?.isPretrained ==
                                                  true
                                              ? Colors.teal
                                              : Colors.amber,
                                    ),
                                  ),
                                ),
                              const Icon(Icons.chevron_right_rounded),
                            ],
                          ),
                          if (forecastState.forecast != null &&
                              !forecastState.forecast!.isNoData &&
                              !(live.latest != null &&
                                  (!live.latest!.valid ||
                                      live.latest!.anySensorMissing))) ...[
                            const SizedBox(height: 14),
                            SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: forecastState.forecast!.horizons
                                    .map((h) {
                                  final c = AppTheme.categoryColor(
                                    h.category.label,
                                  );
                                  return Container(
                                    width: 102,
                                    margin: const EdgeInsets.only(right: 10),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 10,
                                    ),
                                    decoration: BoxDecoration(
                                      color: AppTheme.categorySoftBg(
                                        h.category.label,
                                        isDark,
                                      ),
                                      borderRadius: BorderRadius.circular(14),
                                      border: Border.all(
                                        color: c.withValues(alpha: 0.4),
                                      ),
                                    ),
                                    child: Column(
                                      children: [
                                        Text(
                                          '+${h.hHours} Jam',
                                          style: const TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        Text(
                                          h.category.label,
                                          style: TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w900,
                                            color: c,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          '${h.eco2.p50.toInt()} ppm',
                                          style: Theme.of(context)
                                              .textTheme
                                              .labelSmall
                                              ?.copyWith(fontSize: 10.5),
                                        ),
                                      ],
                                    ),
                                  );
                                }).toList(),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
