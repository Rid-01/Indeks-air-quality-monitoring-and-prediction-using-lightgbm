import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../alerts/presentation/alerts_screen.dart';
import '../alerts/providers/alerts_provider.dart';
import '../dashboard/presentation/dashboard_screen.dart';
import '../dashboard/providers/live_iaq_provider.dart';
import '../forecast/presentation/forecast_screen.dart';
import '../history/presentation/history_screen.dart';
import '../settings/presentation/settings_screen.dart';
import '../settings/providers/settings_provider.dart';

/// Root bottom-navigation shell hosting the 5 primary screens.
class MainShellScreen extends ConsumerStatefulWidget {
  final bool autoConnectMqtt;

  const MainShellScreen({
    super.key,
    this.autoConnectMqtt = true,
  });

  @override
  ConsumerState<MainShellScreen> createState() => _MainShellScreenState();
}

class _MainShellScreenState extends ConsumerState<MainShellScreen> {
  int _selectedIndex = 0;
  bool _initialConnectTriggered = false;

  @override
  Widget build(BuildContext context) {
    // Automatically connect MQTT once encrypted settings finish loading
    ref.listen<bool>(settingsLoadedProvider, (prev, loaded) {
      if (widget.autoConnectMqtt && loaded && !_initialConnectTriggered) {
        _initialConnectTriggered = true;
        ref.read(liveIaqProvider.notifier).connectWithCurrentSettings();
      }
    });

    final alertCount = ref.watch(alertsProvider).items.length;

    return Scaffold(
      body: IndexedStack(
        index: _selectedIndex,
        children: [
          DashboardScreen(
            onJumpToForecast: () => setState(() => _selectedIndex = 1),
            onJumpToSettings: () => setState(() => _selectedIndex = 4),
          ),
          const ForecastScreen(),
          const HistoryScreen(),
          const AlertsScreen(),
          const SettingsScreen(),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _selectedIndex,
        onDestinationSelected: (idx) => setState(() => _selectedIndex = idx),
        destinations: [
          const NavigationDestination(
            icon: Icon(Icons.dashboard_outlined),
            selectedIcon: Icon(Icons.dashboard_rounded),
            label: 'Dashboard',
          ),
          const NavigationDestination(
            icon: Icon(Icons.auto_graph_outlined),
            selectedIcon: Icon(Icons.auto_graph_rounded),
            label: 'Prediksi',
          ),
          const NavigationDestination(
            icon: Icon(Icons.history_rounded),
            selectedIcon: Icon(Icons.manage_history_rounded),
            label: 'Riwayat',
          ),
          NavigationDestination(
            icon: Badge(
              isLabelVisible: alertCount > 0,
              label: Text(alertCount > 99 ? '99+' : '$alertCount'),
              child: const Icon(Icons.notifications_outlined),
            ),
            selectedIcon: const Icon(Icons.notifications_active_rounded),
            label: 'Peringatan',
          ),
          const NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings_rounded),
            label: 'Pengaturan',
          ),
        ],
      ),
    );
  }
}
