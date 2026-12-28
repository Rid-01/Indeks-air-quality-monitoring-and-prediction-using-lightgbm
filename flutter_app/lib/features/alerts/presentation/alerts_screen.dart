import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../../core/models/iaq_models.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/responsive_frame.dart';
import '../providers/alerts_provider.dart';

/// Responsive Smart-Home Alert Log Screen.
class AlertsScreen extends ConsumerWidget {
  const AlertsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final aState = ref.watch(alertsProvider);
    final items = aState.filteredItems;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      appBar: AppBar(
        title: ResponsiveFrame(
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  'Log Peringatan',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
              IconButton(
                tooltip: 'Sinkronkan',
                onPressed: aState.isLoading
                    ? null
                    : () => ref.read(alertsProvider.notifier).refresh(),
                icon: const Icon(Icons.sync_rounded),
              ),
              IconButton(
                tooltip: 'Bersihkan Log',
                onPressed: items.isEmpty
                    ? null
                    : () =>
                        ref.read(alertsProvider.notifier).clearLocalAlerts(),
                icon: const Icon(Icons.delete_sweep_rounded),
              ),
            ],
          ),
        ),
      ),
      body: ResponsiveFrame(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (aState.isLoading) const LinearProgressIndicator(minHeight: 3),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  ChoiceChip(
                    label: const Text('Semua'),
                    selected: aState.filterCategory == null,
                    onSelected: (_) =>
                        ref.read(alertsProvider.notifier).setFilter(null),
                  ),
                  ChoiceChip(
                    label: const Text('Buruk'),
                    selected: aState.filterCategory == IaqCategory.buruk,
                    onSelected: (_) => ref
                        .read(alertsProvider.notifier)
                        .setFilter(IaqCategory.buruk),
                  ),
                  ChoiceChip(
                    label: const Text('Sedang'),
                    selected: aState.filterCategory == IaqCategory.sedang,
                    onSelected: (_) => ref
                        .read(alertsProvider.notifier)
                        .setFilter(IaqCategory.sedang),
                  ),
                ],
              ),
            ),
            Expanded(
              child: items.isEmpty
                  ? Center(
                      child: Card(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 28,
                            vertical: 32,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                padding: const EdgeInsets.all(16),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF22C55E)
                                      .withValues(alpha: 0.14),
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(
                                  Icons.shield_rounded,
                                  size: 38,
                                  color: Color(0xFF16A34A),
                                ),
                              ),
                              const SizedBox(height: 14),
                              const Text(
                                'Kondisi Aman — Tidak Ada Peringatan',
                                style: TextStyle(
                                  fontWeight: FontWeight.w800,
                                  fontSize: 15.5,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                'Riwayat akan tercatat otomatis saat udara melewati batas Sedang atau Buruk.',
                                textAlign: TextAlign.center,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ],
                          ),
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.only(top: 4, bottom: 24),
                      itemCount: items.length,
                      itemBuilder: (context, idx) {
                        final item = items[idx];
                        final color =
                            AppTheme.categoryColor(item.category.label);
                        final timeStr = DateFormat('dd/MM HH:mm:ss').format(
                          DateTime.fromMillisecondsSinceEpoch(item.ts * 1000),
                        );
                        return Card(
                          margin: const EdgeInsets.only(bottom: 10),
                          child: Padding(
                            padding: const EdgeInsets.all(14),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: AppTheme.categorySoftBg(
                                      item.category.label,
                                      isDark,
                                    ),
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: Icon(
                                    item.category == IaqCategory.buruk
                                        ? Icons.warning_amber_rounded
                                        : Icons.info_outline_rounded,
                                    color: color,
                                    size: 22,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Wrap(
                                        alignment: WrapAlignment.spaceBetween,
                                        spacing: 8,
                                        runSpacing: 4,
                                        children: [
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: AppTheme.categorySoftBg(
                                                item.category.label,
                                                isDark,
                                              ),
                                              borderRadius:
                                                  BorderRadius.circular(8),
                                            ),
                                            child: Text(
                                              '${item.prevCategory.label} → ${item.category.label}',
                                              style: TextStyle(
                                                fontWeight: FontWeight.w800,
                                                fontSize: 11.5,
                                                color: color,
                                              ),
                                            ),
                                          ),
                                          Text(
                                            timeStr,
                                            style: Theme.of(context)
                                                .textTheme
                                                .labelSmall,
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 6),
                                      Text(
                                        item.message,
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodyMedium,
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
