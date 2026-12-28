import 'package:flutter/material.dart';
import '../../../core/constants/iaq_defaults.dart';
import '../../../core/models/iaq_models.dart';
import '../../../core/theme/app_theme.dart';

/// Compact Smart-Home Sensor Card with vibrant icon badge, plain-Indonesian subtitle,
/// bold readout, 3-zone color indicator bar, and explicit "No data, check the sensor" state.
class SensorMetricCard extends StatelessWidget {
  final SensorMetricType metric;
  final bool isSensorMissing;
  final double? rawValue;
  final String valueText;
  final IaqCategory? category;
  final double? goodMax;
  final double? moderateMax;
  final String limitHint;
  final IconData icon;
  final VoidCallback onTap;

  const SensorMetricCard({
    super.key,
    required this.metric,
    this.isSensorMissing = false,
    required this.rawValue,
    required this.valueText,
    required this.category,
    this.goodMax,
    this.moderateMax,
    required this.limitHint,
    required this.icon,
    required this.onTap,
  });

  String get _shortSensorLabel {
    switch (metric) {
      case SensorMetricType.eco2:
        return 'eCO2';
      case SensorMetricType.tvoc:
        return 'TVOC';
      case SensorMetricType.dust:
        return 'Dust';
      case SensorMetricType.aqiUba:
        return 'AQI';
      case SensorMetricType.temp:
        return 'Temp';
      case SensorMetricType.rh:
        return 'Humidity';
    }
  }

  double? _computeBarPosition() {
    if (isSensorMissing || rawValue == null) return null;
    final v = rawValue!;

    if (goodMax == null || moderateMax == null) {
      if (metric == SensorMetricType.temp) {
        return ((v - 18.0) / 18.0).clamp(0.05, 0.95);
      }
      return ((v - 20.0) / 75.0).clamp(0.05, 0.95);
    }

    final g = goodMax!;
    final m = moderateMax!;
    if (v <= 0) return 0.04;
    if (v < g) {
      return ((v / g) * 0.33).clamp(0.03, 0.33);
    } else if (v <= m) {
      final span = (m - g) <= 0 ? 1.0 : (m - g);
      return (0.33 + ((v - g) / span) * 0.34).clamp(0.34, 0.67);
    } else {
      final over = (v - m) / (m * 0.6 + 1.0);
      return (0.67 + over * 0.33).clamp(0.68, 0.97);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final sensorAccent = isSensorMissing
        ? IaqDefaults.badColor
        : AppTheme.metricAccent(metric);
    final statusColor = category != null
        ? AppTheme.categoryColor(category!.label)
        : sensorAccent;
    final barPos = _computeBarPosition();

    return Card(
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(
          color: isSensorMissing
              ? IaqDefaults.badColor.withValues(alpha: 0.55)
              : (isDark ? const Color(0xFF1E2D4A) : const Color(0xFFE2E8F0)),
          width: isSensorMissing ? 1.4 : 1.0,
        ),
      ),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(15, 13, 15, 13),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              // Top header: Tinted icon + Title/Subtitle + Status / Sensor Error Badge
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: sensorAccent.withValues(
                        alpha: isDark ? 0.22 : 0.12,
                      ),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      isSensorMissing ? Icons.sensors_off_rounded : icon,
                      size: 19,
                      color: sensorAccent,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          metric.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              Theme.of(context).textTheme.labelLarge?.copyWith(
                                    fontWeight: FontWeight.w800,
                                    fontSize: 13,
                                  ),
                        ),
                        Text(
                          AppTheme.metricSubtitle(metric),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              Theme.of(context).textTheme.labelSmall?.copyWith(
                                    fontSize: 11,
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant,
                                  ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (isSensorMissing)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: IaqDefaults.badColor.withValues(
                          alpha: isDark ? 0.22 : 0.12,
                        ),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Text(
                        'Check Sensor',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w800,
                          color: IaqDefaults.badColor,
                        ),
                      ),
                    )
                  else if (category != null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: AppTheme.categorySoftBg(category!.label, isDark),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        category!.label,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          color: statusColor,
                        ),
                      ),
                    )
                  else
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 18,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                ],
              ),

              // Middle row: Large reading OR explicit "No data" warning
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: isSensorMissing
                    ? Text(
                        '$_shortSensorLabel no data',
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w900,
                              color: IaqDefaults.badColor,
                            ),
                      )
                    : Row(
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        children: [
                          Text(
                            valueText,
                            style: Theme.of(context)
                                .textTheme
                                .headlineSmall
                                ?.copyWith(
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: -0.5,
                                ),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            metric.unit,
                            style: Theme.of(context)
                                .textTheme
                                .labelMedium
                                ?.copyWith(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ],
                      ),
              ),

              // Bottom row: Visual 3-zone color indicator bar + diagnostic hint
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _SegmentedColorBar(
                    position: barPos,
                    isThresholdBar: !isSensorMissing && goodMax != null,
                    accentColor: sensorAccent,
                    isFault: isSensorMissing,
                  ),
                  const SizedBox(height: 5),
                  Text(
                    isSensorMissing
                        ? '$_shortSensorLabel no data, check the sensor!'
                        : limitHint,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          fontSize: 10.5,
                          fontWeight: isSensorMissing
                              ? FontWeight.w700
                              : FontWeight.w400,
                          color: isSensorMissing
                              ? IaqDefaults.badColor
                              : Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SegmentedColorBar extends StatelessWidget {
  final double? position;
  final bool isThresholdBar;
  final Color accentColor;
  final bool isFault;

  const _SegmentedColorBar({
    required this.position,
    required this.isThresholdBar,
    required this.accentColor,
    this.isFault = false,
  });

  @override
  Widget build(BuildContext context) {
    if (isFault) {
      return Container(
        height: 6,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(6),
          color: IaqDefaults.badColor.withValues(alpha: 0.35),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        return SizedBox(
          height: 10,
          child: Stack(
            alignment: Alignment.centerLeft,
            children: [
              if (isThresholdBar)
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: SizedBox(
                    height: 6,
                    child: Row(
                      children: [
                        Expanded(
                          child: Container(
                            color: IaqDefaults.goodColor.withValues(
                              alpha: position == null ? 0.30 : 0.85,
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Expanded(
                          child: Container(
                            color: IaqDefaults.moderateColor.withValues(
                              alpha: position == null ? 0.30 : 0.85,
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Expanded(
                          child: Container(
                            color: IaqDefaults.badColor.withValues(
                              alpha: position == null ? 0.30 : 0.85,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              else
                Container(
                  height: 6,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(6),
                    gradient: LinearGradient(
                      colors: [
                        accentColor.withValues(
                          alpha: position == null ? 0.20 : 0.40,
                        ),
                        accentColor.withValues(
                          alpha: position == null ? 0.35 : 0.90,
                        ),
                      ],
                    ),
                  ),
                ),
              if (position != null && width > 12)
                Positioned(
                  left: (position!.clamp(0.0, 1.0) * (width - 10)),
                  child: Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: const Color(0xFF0F172A),
                        width: 2.2,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
