import 'package:flutter/material.dart';
import '../constants/iaq_defaults.dart';
import '../models/iaq_models.dart';

/// Smart-Home Material 3 Light and Dark theme with vibrant semantic palettes.
class AppTheme {
  AppTheme._();

  static const Color _seedTeal = Color(0xFF0D9488);

  static ThemeData light() {
    final scheme = ColorScheme.fromSeed(
      seedColor: _seedTeal,
      brightness: Brightness.light,
    );
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      colorScheme: scheme,
      scaffoldBackgroundColor: const Color(0xFFF1F5F9),
      appBarTheme: AppBarTheme(
        backgroundColor: const Color(0xFFF1F5F9),
        foregroundColor: const Color(0xFF0F172A),
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      cardTheme: CardThemeData(
        color: Colors.white,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: const BorderSide(color: Color(0xFFE2E8F0)),
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: Colors.white,
        indicatorColor: const Color(0xFFCCFBF1),
        elevation: 3,
        height: 66,
        labelTextStyle: WidgetStateProperty.all(
          const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: const Color(0xFFF8FAFC),
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
        ),
      ),
    );
  }

  static ThemeData dark() {
    final scheme = ColorScheme.fromSeed(
      seedColor: _seedTeal,
      brightness: Brightness.dark,
    );
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: scheme,
      scaffoldBackgroundColor: const Color(0xFF0B1120),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xFF0B1120),
        foregroundColor: Color(0xFFF8FAFC),
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      cardTheme: CardThemeData(
        color: const Color(0xFF131C2E),
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: const BorderSide(color: Color(0xFF1E2D4A)),
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: const Color(0xFF111827),
        indicatorColor: const Color(0xFF115E59),
        height: 66,
        labelTextStyle: WidgetStateProperty.all(
          const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: const Color(0xFF0F172A),
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: Color(0xFF334155)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: Color(0xFF334155)),
        ),
      ),
    );
  }

  /// Consistent semantic color for IAQ category (`Baik`=Green, `Sedang`=Amber, `Buruk`=Red).
  static Color categoryColor(String category) {
    switch (category) {
      case 'Buruk':
        return IaqDefaults.badColor;
      case 'Sedang':
        return IaqDefaults.moderateColor;
      case 'Baik':
      default:
        return IaqDefaults.goodColor;
    }
  }

  static Color categorySoftBg(String category, bool isDark) {
    final base = categoryColor(category);
    return base.withValues(alpha: isDark ? 0.20 : 0.12);
  }

  /// Rich gradient colors for the top Smart-Home Hero Banner.
  static List<Color> heroGradient({
    required bool hasData,
    required IaqCategory category,
    required bool isDark,
  }) {
    if (!hasData) {
      return isDark
          ? const [Color(0xFF1E293B), Color(0xFF0F172A)]
          : const [Color(0xFF0F766E), Color(0xFF1E3A8A)];
    }
    switch (category) {
      case IaqCategory.baik:
        return const [Color(0xFF059669), Color(0xFF0D9488)];
      case IaqCategory.sedang:
        return const [Color(0xFFD97706), Color(0xFFEA580C)];
      case IaqCategory.buruk:
        return const [Color(0xFFE11D48), Color(0xFFB91C1C)];
    }
  }

  /// Distinct vibrant accent color per sensor type so cards look lively even when idle.
  static Color metricAccent(SensorMetricType metric) {
    switch (metric) {
      case SensorMetricType.eco2:
        return const Color(0xFF0D9488); // Teal
      case SensorMetricType.tvoc:
        return const Color(0xFF0284C7); // Sky Blue
      case SensorMetricType.dust:
        return const Color(0xFF7C3AED); // Violet
      case SensorMetricType.aqiUba:
        return const Color(0xFF16A34A); // Emerald
      case SensorMetricType.temp:
        return const Color(0xFFF97316); // Warm Orange
      case SensorMetricType.rh:
        return const Color(0xFF2563EB); // Ocean Blue
    }
  }

  /// Plain-Indonesian human subtitle explaining each sensor at a glance.
  static String metricSubtitle(SensorMetricType metric) {
    switch (metric) {
      case SensorMetricType.eco2:
        return 'Napas & kepadatan ruangan';
      case SensorMetricType.tvoc:
        return 'Bau & uap bahan kimia';
      case SensorMetricType.dust:
        return 'Partikel debu & asap halus';
      case SensorMetricType.aqiUba:
        return 'Rapor langsung sensor (1–5)';
      case SensorMetricType.temp:
        return 'Suhu kenyamanan kamar';
      case SensorMetricType.rh:
        return 'Kadar uap air di udara';
    }
  }
}
