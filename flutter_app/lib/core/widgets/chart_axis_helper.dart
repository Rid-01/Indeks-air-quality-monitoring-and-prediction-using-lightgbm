import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

/// Shared axis-label helpers that prevent X-axis timestamp collisions (including
/// fl_chart's forced `maxX` tick) and right-edge clipping on mobile viewports.
class ChartAxisHelper {
  ChartAxisHelper._();

  /// Select up to 4 evenly spaced integer indices across `[0 .. pointCount - 1]`
  /// guaranteeing a minimum horizontal gap of >= 28.5% of the plot width for all N >= 2.
  static Set<int> selectTimeTickIndices(int pointCount) {
    if (pointCount <= 0) return const <int>{};
    if (pointCount == 1) return const <int>{0};

    final lastIdx = pointCount - 1;
    if (lastIdx == 1) {
      // N = 2 -> start and end (100% gap)
      return const <int>{0, 1};
    }
    if (lastIdx <= 11) {
      // N = 3..12 -> 3 evenly spaced labels (start, middle, end; >= 40% gap)
      return <int>{0, (lastIdx / 2).round(), lastIdx};
    }
    // N >= 13 -> 4 labels (start, ~1/3, ~2/3, end; min gap >= 28.57% of chart width)
    return <int>{
      0,
      (lastIdx / 3).round(),
      ((2 * lastIdx) / 3).round(),
      lastIdx,
    };
  }

  /// Build a non-overlapping bottom X-axis timestamp widget with edge-anchor compensation
  /// so the first and last timestamps stay cleanly inside the card bounds.
  static Widget buildBottomTimeLabel({
    required double val,
    required int pointCount,
    required Set<int> tickIndices,
    required String Function(int index) formatLabel,
    double fontSize = 10,
  }) {
    final idx = val.round();
    if (idx < 0 ||
        idx >= pointCount ||
        (val - idx).abs() > 0.05 ||
        !tickIndices.contains(idx)) {
      return const SizedBox.shrink();
    }

    final lastIdx = pointCount - 1;
    double dxShift = 0.0;
    if (pointCount > 1) {
      if (idx == 0) {
        dxShift = 0.22;
      } else if (idx == lastIdx) {
        dxShift = -0.38;
      }
    }

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: FractionalTranslation(
        translation: Offset(dxShift, 0),
        child: Text(
          formatLabel(idx),
          maxLines: 1,
          softWrap: false,
          style: TextStyle(
            fontSize: fontSize,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
  }

  /// Suppress fl_chart's automatic min/max Y boundary labels when they sit too close
  /// (< 35% of `appliedInterval`) to an interior horizontal grid label.
  static bool shouldShowYLabel(double val, TitleMeta meta) {
    final step = meta.appliedInterval;
    if (step <= 0) return true;

    final isMin = (val - meta.min).abs() < 1e-4;
    final isMax = (val - meta.max).abs() < 1e-4;
    if (!isMin && !isMax) return true;

    if (isMin) {
      final nextGrid = (meta.min / step).ceil() * step;
      if (nextGrid <= meta.max && (nextGrid - meta.min).abs() < step * 0.38) {
        return false;
      }
    }
    if (isMax) {
      final prevGrid = (meta.max / step).floor() * step;
      if (prevGrid >= meta.min && (meta.max - prevGrid).abs() < step * 0.38) {
        return false;
      }
    }
    return true;
  }
}
