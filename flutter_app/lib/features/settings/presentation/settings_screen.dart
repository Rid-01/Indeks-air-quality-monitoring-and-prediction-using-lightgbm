import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/constants/iaq_defaults.dart';
import '../../../core/models/iaq_models.dart';
import '../../../core/notifications/local_notification_service.dart';
import '../../../core/widgets/responsive_frame.dart';
import '../../dashboard/providers/live_iaq_provider.dart';
import '../providers/settings_provider.dart';

/// Decluttered Smart-Home Settings screen:
/// - Visual broker mode cards (hides Username/Password when Public 1883 is selected)
/// - Collapsible advanced sections for MQTT Topic Diagnostics, Laptop API, and Thresholds
class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  late final TextEditingController _hostCtrl;
  late final TextEditingController _portCtrl;
  late final TextEditingController _userCtrl;
  late final TextEditingController _passCtrl;
  late final TextEditingController _prefixCtrl;
  late final TextEditingController _deviceCtrl;
  late final TextEditingController _apiCtrl;

  late final TextEditingController _eco2GoodCtrl;
  late final TextEditingController _eco2ModCtrl;
  late final TextEditingController _tvocGoodCtrl;
  late final TextEditingController _tvocModCtrl;
  late final TextEditingController _dustGoodCtrl;
  late final TextEditingController _dustModCtrl;

  bool _useTls = false;
  bool _obscurePass = true;
  String? _apiCheckMessage;
  bool _checkingApi = false;
  bool _initializedFromState = false;

  @override
  void initState() {
    super.initState();
    _hostCtrl = TextEditingController();
    _portCtrl = TextEditingController();
    _userCtrl = TextEditingController();
    _passCtrl = TextEditingController();
    _prefixCtrl = TextEditingController();
    _deviceCtrl = TextEditingController();
    _apiCtrl = TextEditingController();

    _eco2GoodCtrl = TextEditingController();
    _eco2ModCtrl = TextEditingController();
    _tvocGoodCtrl = TextEditingController();
    _tvocModCtrl = TextEditingController();
    _dustGoodCtrl = TextEditingController();
    _dustModCtrl = TextEditingController();
  }

  void _populateControllers(AppSettings s, ThresholdConfig t) {
    _hostCtrl.text = s.mqttHost;
    _portCtrl.text = s.mqttPort.toString();
    _useTls = s.mqttUseTls;
    _userCtrl.text = s.mqttUsername;
    _passCtrl.text = s.mqttPassword;
    _prefixCtrl.text = s.topicPrefix;
    _deviceCtrl.text = s.deviceId;
    _apiCtrl.text = s.apiBaseUrl;

    _eco2GoodCtrl.text = t.eco2GoodMax.toStringAsFixed(0);
    _eco2ModCtrl.text = t.eco2ModerateMax.toStringAsFixed(0);
    _tvocGoodCtrl.text = t.tvocGoodMax.toStringAsFixed(0);
    _tvocModCtrl.text = t.tvocModerateMax.toStringAsFixed(0);
    _dustGoodCtrl.text = t.dustGoodMax.toStringAsFixed(0);
    _dustModCtrl.text = t.dustModerateMax.toStringAsFixed(0);
  }

  @override
  void dispose() {
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _userCtrl.dispose();
    _passCtrl.dispose();
    _prefixCtrl.dispose();
    _deviceCtrl.dispose();
    _apiCtrl.dispose();
    _eco2GoodCtrl.dispose();
    _eco2ModCtrl.dispose();
    _tvocGoodCtrl.dispose();
    _tvocModCtrl.dispose();
    _dustGoodCtrl.dispose();
    _dustModCtrl.dispose();
    super.dispose();
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
    );
  }

  Future<void> _saveAndReconnectMqtt() async {
    final current = ref.read(settingsProvider);
    final port = int.tryParse(_portCtrl.text.trim()) ??
        (_useTls ? IaqDefaults.defaultTlsPort : IaqDefaults.defaultPublicPort);
    final nextDevice = _deviceCtrl.text.trim().isEmpty
        ? IaqDefaults.defaultDeviceId
        : _deviceCtrl.text.trim();
    final deviceChanged = nextDevice != current.deviceId;

    final next = current.copyWith(
      mqttHost: _hostCtrl.text.trim(),
      mqttPort: port,
      mqttUseTls: _useTls,
      mqttUsername: _useTls ? _userCtrl.text.trim() : '',
      mqttPassword: _useTls ? _passCtrl.text : '',
      topicPrefix: _prefixCtrl.text.trim().isEmpty
          ? IaqDefaults.defaultTopicPrefix
          : _prefixCtrl.text.trim(),
      deviceId: nextDevice,
      apiBaseUrl: _apiCtrl.text.trim(),
    );

    await ref.read(settingsProvider.notifier).updateSettings(next);
    if (deviceChanged) {
      ref.read(liveIaqProvider.notifier).resetForDeviceSwitch();
    }
    final ok = await ref
        .read(liveIaqProvider.notifier)
        .connectWithCurrentSettings();
    _showSnack(
      ok
          ? 'Berhasil terhubung ke ${next.mqttHost} (${next.deviceId})!'
          : 'Koneksi gagal. Periksa alamat broker atau akun HiveMQ Anda.',
    );
  }

  Future<void> _testLaptopApi() async {
    setState(() {
      _checkingApi = true;
      _apiCheckMessage = null;
    });

    final current = ref.read(settingsProvider);
    final updated = current.copyWith(apiBaseUrl: _apiCtrl.text.trim());
    await ref.read(settingsProvider.notifier).updateSettings(updated);

    final status = await ref
        .read(apiClientProvider)
        .checkHealth(updated.apiBaseUrl, updated.deviceId);
    if (status.reachable) {
      await ref.read(thresholdsProvider.notifier).pullFromServer();
      final freshTh = ref.read(thresholdsProvider);
      _eco2GoodCtrl.text = freshTh.eco2GoodMax.toStringAsFixed(0);
      _eco2ModCtrl.text = freshTh.eco2ModerateMax.toStringAsFixed(0);
      _tvocGoodCtrl.text = freshTh.tvocGoodMax.toStringAsFixed(0);
      _tvocModCtrl.text = freshTh.tvocModerateMax.toStringAsFixed(0);
      _dustGoodCtrl.text = freshTh.dustGoodMax.toStringAsFixed(0);
      _dustModCtrl.text = freshTh.dustModerateMax.toStringAsFixed(0);
    }

    if (mounted) {
      setState(() {
        _checkingApi = false;
        _apiCheckMessage = status.message;
      });
    }
  }

  Future<void> _saveThresholds() async {
    final eco2G = double.tryParse(_eco2GoodCtrl.text.trim()) ?? 1000;
    final eco2M = double.tryParse(_eco2ModCtrl.text.trim()) ?? 1500;
    final tvocG = double.tryParse(_tvocGoodCtrl.text.trim()) ?? 220;
    final tvocM = double.tryParse(_tvocModCtrl.text.trim()) ?? 660;
    final dustG = double.tryParse(_dustGoodCtrl.text.trim()) ?? 35;
    final dustM = double.tryParse(_dustModCtrl.text.trim()) ?? 75;

    if (eco2G >= eco2M || tvocG >= tvocM || dustG >= dustM) {
      _showSnack('Batas "Baik" harus lebih kecil daripada batas "Sedang"!');
      return;
    }

    final cfg = ThresholdConfig(
      eco2GoodMax: eco2G,
      eco2ModerateMax: eco2M,
      tvocGoodMax: tvocG,
      tvocModerateMax: tvocM,
      dustGoodMax: dustG,
      dustModerateMax: dustM,
    );
    final msg = await ref.read(thresholdsProvider.notifier).saveAndSync(cfg);
    _showSnack(msg);
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final thresholds = ref.watch(thresholdsProvider);
    final loaded = ref.watch(settingsLoadedProvider);
    final live = ref.watch(liveIaqProvider);

    if (loaded && !_initializedFromState) {
      _populateControllers(settings, thresholds);
      _initializedFromState = true;
    }

    final previewPrefix = _prefixCtrl.text.trim().isEmpty
        ? settings.topicPrefix
        : _prefixCtrl.text.trim();
    final previewDev = _deviceCtrl.text.trim().isEmpty
        ? settings.deviceId
        : _deviceCtrl.text.trim();

    return Scaffold(
      appBar: AppBar(
        title: const ResponsiveFrame(
          child: Text(
            'Pengaturan',
            style: TextStyle(fontWeight: FontWeight.w800),
          ),
        ),
      ),
      body: SingleChildScrollView(
        child: ResponsiveFrame(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
          child: Column(
            children: [
              // CARD 1: Quick & Clean MQTT Connection
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.router_rounded,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                          const SizedBox(width: 10),
                          const Expanded(
                            child: Text(
                              'Koneksi Alat & Broker MQTT',
                              style: TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 16,
                              ),
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: live.isBrokerConnected
                                  ? const Color(0xFF22C55E).withValues(alpha: 0.14)
                                  : Colors.grey.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              live.isBrokerConnected
                                  ? (live.presenceStatus ==
                                          DevicePresenceStatus.deviceOnline
                                      ? 'Broker & Alat Online'
                                      : (live.presenceStatus ==
                                              DevicePresenceStatus
                                                  .connectionUnstable
                                          ? 'Koneksi Tidak Stabil'
                                          : 'Broker OK • Alat Offline'))
                                  : 'HP Terputus Broker',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w800,
                                color: live.isBrokerConnected
                                    ? const Color(0xFF16A34A)
                                    : Colors.grey,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),

                      // Clean 2-Card Broker Mode Picker
                      Row(
                        children: [
                          Expanded(
                            child: _ModeSelectTile(
                              selected: !_useTls,
                              icon: Icons.public_rounded,
                              title: 'Broker Publik',
                              subtitle: 'Gratis tanpa akun (1883)',
                              onTap: () {
                                setState(() {
                                  _useTls = false;
                                  _hostCtrl.text = 'broker.hivemq.com';
                                  _portCtrl.text = '1883';
                                });
                              },
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: _ModeSelectTile(
                              selected: _useTls,
                              icon: Icons.lock_rounded,
                              title: 'HiveMQ Cloud',
                              subtitle: 'Privat & Aman (TLS 8883)',
                              onTap: () {
                                setState(() {
                                  _useTls = true;
                                  if (_hostCtrl.text == 'broker.hivemq.com') {
                                    _hostCtrl.text =
                                        'your-cluster.s1.eu.hivemq.cloud';
                                  }
                                  _portCtrl.text = '8883';
                                });
                              },
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),

                      Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: TextField(
                              controller: _hostCtrl,
                              decoration: const InputDecoration(
                                labelText: 'Alamat Host Broker',
                                prefixIcon: Icon(Icons.dns_rounded, size: 19),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            flex: 1,
                            child: TextField(
                              controller: _portCtrl,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                labelText: 'Port',
                              ),
                            ),
                          ),
                        ],
                      ),

                      // Only show Username & Password fields when HiveMQ Cloud TLS is active!
                      if (_useTls) ...[
                        const SizedBox(height: 10),
                        TextField(
                          controller: _userCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Username MQTT',
                            prefixIcon: Icon(
                              Icons.person_outline_rounded,
                              size: 19,
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        TextField(
                          controller: _passCtrl,
                          obscureText: _obscurePass,
                          decoration: InputDecoration(
                            labelText: 'Password MQTT',
                            prefixIcon: const Icon(
                              Icons.key_rounded,
                              size: 19,
                            ),
                            suffixIcon: IconButton(
                              icon: Icon(
                                _obscurePass
                                    ? Icons.visibility_off_rounded
                                    : Icons.visibility_rounded,
                                size: 18,
                              ),
                              onPressed: () => setState(
                                () => _obscurePass = !_obscurePass,
                              ),
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 14),

                      // Quick Device Picker
                      Text(
                        'Sumber Perangkat yang Dipantau',
                        style: Theme.of(context).textTheme.labelMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          ChoiceChip(
                            label: const Text('Simulator (sim-01)'),
                            selected: _deviceCtrl.text.trim() == 'sim-01',
                            onSelected: (_) =>
                                setState(() => _deviceCtrl.text = 'sim-01'),
                          ),
                          ChoiceChip(
                            label: const Text('Alat ESP32 (esp32-01)'),
                            selected: _deviceCtrl.text.trim() == 'esp32-01',
                            onSelected: (_) =>
                                setState(() => _deviceCtrl.text = 'esp32-01'),
                          ),
                          SizedBox(
                            width: 170,
                            child: TextField(
                              controller: _deviceCtrl,
                              onChanged: (_) => setState(() {}),
                              decoration: const InputDecoration(
                                labelText: 'ID Perangkat',
                                isDense: true,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),

                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          FilledButton.icon(
                            onPressed: _saveAndReconnectMqtt,
                            icon: const Icon(Icons.wifi_tethering_rounded),
                            label: const Text('Simpan & Hubungkan MQTT'),
                          ),
                          if (live.isBrokerConnected)
                            OutlinedButton.icon(
                              onPressed: () {
                                final ok = ref
                                    .read(liveIaqProvider.notifier)
                                    .publishLoopbackTestPacket();
                                _showSnack(
                                  ok
                                      ? 'Contoh data uji terkirim! Cek tab Dashboard.'
                                      : 'Gagal mengirim data uji.',
                                );
                              },
                              icon: const Icon(Icons.bolt_rounded, size: 18),
                              label: const Text('Kirim Data Uji'),
                            ),
                        ],
                      ),

                      const SizedBox(height: 6),
                      Theme(
                        data: Theme.of(context)
                            .copyWith(dividerColor: Colors.transparent),
                        child: ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          title: Text(
                            'Lihat Alamat Topik MQTT untuk Kode ESP32',
                            style: Theme.of(context)
                                .textTheme
                                .labelMedium
                                ?.copyWith(
                                  color: Theme.of(context).colorScheme.primary,
                                  fontWeight: FontWeight.w700,
                                ),
                          ),
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: TextField(
                                controller: _prefixCtrl,
                                onChanged: (_) => setState(() {}),
                                decoration: const InputDecoration(
                                  labelText: 'Prefix Topik MQTT',
                                  hintText: 'iaq_rido',
                                ),
                              ),
                            ),
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: Theme.of(context)
                                    .colorScheme
                                    .surfaceContainerHighest
                                    .withValues(alpha: 0.45),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: SelectableText(
                                'Telemetri : ${IaqDefaults.telemetryTopic(previewPrefix, previewDev)}\n'
                                'Status    : ${IaqDefaults.statusTopic(previewPrefix, previewDev)}\n'
                                'Alert     : ${IaqDefaults.alertTopic(previewPrefix, previewDev)}\n'
                                'Prediksi  : ${IaqDefaults.forecastTopic(previewPrefix, previewDev)}',
                                style: const TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 12,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),

              // CARD 2: Appearance & Notifications
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.palette_outlined,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                          const SizedBox(width: 10),
                          const Text(
                            'Tema & Notifikasi',
                            style: TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 16,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<ThemeMode>(
                          showSelectedIcon: false,
                          segments: const [
                            ButtonSegment(
                              value: ThemeMode.system,
                              label: Text('Sistem'),
                              icon: Icon(Icons.brightness_auto_rounded, size: 17),
                            ),
                            ButtonSegment(
                              value: ThemeMode.light,
                              label: Text('Terang'),
                              icon: Icon(Icons.light_mode_rounded, size: 17),
                            ),
                            ButtonSegment(
                              value: ThemeMode.dark,
                              label: Text('Gelap'),
                              icon: Icon(Icons.dark_mode_rounded, size: 17),
                            ),
                          ],
                          selected: {settings.themeMode},
                          onSelectionChanged: (sel) => ref
                              .read(settingsProvider.notifier)
                              .setThemeMode(sel.first),
                        ),
                      ),
                      const SizedBox(height: 8),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text(
                          'Notifikasi Peringatan Udara Buruk',
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 14,
                          ),
                        ),
                        subtitle: const Text(
                          'Beri peringatan di HP saat kualitas udara turun ke Sedang / Buruk.',
                          style: TextStyle(fontSize: 12),
                        ),
                        value: settings.notificationsEnabled,
                        onChanged: (v) => ref
                            .read(settingsProvider.notifier)
                            .setNotificationsEnabled(v),
                      ),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: OutlinedButton.icon(
                          onPressed: () {
                            LocalNotificationService.instance.notifyAlert(
                              AlertLogItem(
                                deviceId: settings.deviceId,
                                ts: DateTime.now().millisecondsSinceEpoch ~/
                                    1000,
                                category: IaqCategory.buruk,
                                prevCategory: IaqCategory.sedang,
                                triggers: const ['eCO2'],
                                message:
                                    'Contoh notifikasi peringatan udara buruk.',
                              ),
                              force: true,
                            );
                            _showSnack('Uji notifikasi lokal dikirim.');
                          },
                          icon: const Icon(
                            Icons.notifications_active_outlined,
                            size: 17,
                          ),
                          label: const Text('Tes Notifikasi Lokal'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),

              // CARD 3: Collapsible Advanced Settings (Laptop AI Server & Custom Thresholds)
              Card(
                child: Theme(
                  data: Theme.of(context)
                      .copyWith(dividerColor: Colors.transparent),
                  child: Column(
                    children: [
                      ExpansionTile(
                        leading: Icon(
                          Icons.computer_rounded,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                        title: const Text(
                          'Server AI Laptop (Prediksi & Riwayat)',
                          style: TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 14.5,
                          ),
                        ),
                        subtitle: Text(
                          settings.apiBaseUrl,
                          style: const TextStyle(fontSize: 12),
                        ),
                        childrenPadding:
                            const EdgeInsets.fromLTRB(18, 4, 18, 16),
                        children: [
                          TextField(
                            controller: _apiCtrl,
                            decoration: const InputDecoration(
                              labelText: 'Alamat Server Python (Port 8000)',
                              hintText:
                                  'http://localhost:8000 atau http://192.168.1.15:8000',
                            ),
                          ),
                          if (_apiCheckMessage != null) ...[
                            const SizedBox(height: 8),
                            Text(
                              _apiCheckMessage!,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                          const SizedBox(height: 10),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: FilledButton.tonalIcon(
                              onPressed: _checkingApi ? null : _testLaptopApi,
                              icon: const Icon(Icons.network_check_rounded),
                              label: const Text('Simpan & Cek Server Laptop'),
                            ),
                          ),
                        ],
                      ),
                      const Divider(height: 1),
                      ExpansionTile(
                        leading: Icon(
                          Icons.tune_rounded,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                        title: const Text(
                          'Batas Ambang Kualitas Udara',
                          style: TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 14.5,
                          ),
                        ),
                        subtitle: const Text(
                          'Sesuaikan batas kategori Baik, Sedang, dan Buruk',
                          style: TextStyle(fontSize: 12),
                        ),
                        childrenPadding:
                            const EdgeInsets.fromLTRB(18, 4, 18, 18),
                        children: [
                          _ThresholdRow(
                            title: 'eCO2 (ppm)',
                            goodCtrl: _eco2GoodCtrl,
                            modCtrl: _eco2ModCtrl,
                          ),
                          const SizedBox(height: 10),
                          _ThresholdRow(
                            title: 'TVOC (ppb)',
                            goodCtrl: _tvocGoodCtrl,
                            modCtrl: _tvocModCtrl,
                          ),
                          const SizedBox(height: 10),
                          _ThresholdRow(
                            title: 'Debu (µg/m³)',
                            goodCtrl: _dustGoodCtrl,
                            modCtrl: _dustModCtrl,
                          ),
                          const SizedBox(height: 14),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: Wrap(
                              spacing: 10,
                              runSpacing: 8,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                FilledButton.icon(
                                  onPressed: _saveThresholds,
                                  icon: const Icon(Icons.save_rounded, size: 18),
                                  label: const Text('Simpan Ambang'),
                                ),
                                OutlinedButton(
                                  onPressed: () async {
                                    final msg = await ref
                                        .read(thresholdsProvider.notifier)
                                        .resetToDefaults();
                                    _populateControllers(
                                      ref.read(settingsProvider),
                                      ref.read(thresholdsProvider),
                                    );
                                    _showSnack(msg);
                                  },
                                  child: const Text('Reset Default'),
                                ),
                              ],
                            ),
                          ),
                        ],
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

class _ModeSelectTile extends StatelessWidget {
  final bool selected;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _ModeSelectTile({
    required this.selected,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: selected ? primary.withValues(alpha: 0.12) : null,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected
                ? primary
                : Theme.of(context).colorScheme.outlineVariant,
            width: selected ? 1.8 : 1.0,
          ),
        ),
        child: Row(
          children: [
            Icon(icon, size: 20, color: selected ? primary : null),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 13,
                      color: selected ? primary : null,
                    ),
                  ),
                  Text(
                    subtitle,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          fontSize: 10.5,
                        ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ThresholdRow extends StatelessWidget {
  final String title;
  final TextEditingController goodCtrl;
  final TextEditingController modCtrl;

  const _ThresholdRow({
    required this.title,
    required this.goodCtrl,
    required this.modCtrl,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 105,
          child: Text(
            title,
            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
          ),
        ),
        Expanded(
          child: TextField(
            controller: goodCtrl,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'Baik'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: modCtrl,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'Sedang'),
          ),
        ),
      ],
    );
  }
}
