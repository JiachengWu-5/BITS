import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/providers/field_guide_provider.dart';
import '../../../shared/providers/settings_providers.dart';
import '../../../shared/services/field_guide_service.dart';
import '../explore_providers.dart';

/// Compact card shown on the Explore screen (and in Settings) allowing the user
/// to optionally download or delete the offline field-guide photos and
/// descriptions. Nothing is ever downloaded automatically.
class FieldGuideBanner extends ConsumerWidget {
  const FieldGuideBanner({super.key, this.inSettings = false});

  final bool inSettings;

  Future<void> _startDownload(WidgetRef ref) async {
    final taxonomy = await ref.read(taxonomyServiceProvider.future);
    final locale = ref.read(effectiveSpeciesLocaleProvider);
    await ref
        .read(fieldGuideProvider.notifier)
        .startDownload(species: taxonomy.allSpecies, activeLocale: locale);
  }

  Future<void> _confirmDelete(BuildContext context, WidgetRef ref) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.fieldGuideDeleteConfirmTitle),
        content: Text(l10n.fieldGuideDeleteConfirmBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(l10n.fieldGuideDeleteButton),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await ref.read(fieldGuideProvider.notifier).deleteData();
    }
  }

  String _progressLabel(AppLocalizations l10n, FieldGuideProgress p) {
    switch (p.phase) {
      case FieldGuideDownloadPhase.descriptionsDownload:
        final rec = (p.downloadedBytes / (1024 * 1024)).toStringAsFixed(1);
        final tot = p.totalBytes > 0
            ? (p.totalBytes / (1024 * 1024)).toStringAsFixed(1)
            : '74.0';
        return l10n.fieldGuideDownloadingDescriptions(rec, tot);
      case FieldGuideDownloadPhase.descriptionsExtract:
        return l10n.fieldGuideExtractingDescriptions;
      case FieldGuideDownloadPhase.imagesDownload:
        return l10n.fieldGuideDownloadingImages(p.completedItems, p.totalItems);
      case FieldGuideDownloadPhase.finalizing:
        return l10n.fieldGuideFinalizing;
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(fieldGuideProvider);
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context)!;

    final margin = inSettings
        ? const EdgeInsets.symmetric(horizontal: 16, vertical: 8)
        : const EdgeInsets.fromLTRB(12, 6, 12, 4);

    if (state.status == FieldGuideStatus.installed && state.manifest != null) {
      final m = state.manifest!;
      final sizeMb = (m.installedBytes / (1024 * 1024)).toStringAsFixed(1);
      return Padding(
        padding: margin,
        child: Material(
          color: theme.colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                Icon(
                  Icons.menu_book_rounded,
                  size: 18,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.fieldGuideInstalledSummary(m.imageCount, sizeMb),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => _confirmDelete(context, ref),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: theme.colorScheme.error,
                  ),
                  child: Text(l10n.fieldGuideDeleteButton),
                ),
              ],
            ),
          ),
        ),
      );
    }

    if (state.status == FieldGuideStatus.downloading) {
      final progress =
          state.progress ??
          const FieldGuideProgress(
            phase: FieldGuideDownloadPhase.descriptionsDownload,
            fraction: 0.0,
          );
      final pct = (progress.fraction * 100).clamp(0, 100).toStringAsFixed(0);
      return Padding(
        padding: margin,
        child: Card(
          margin: EdgeInsets.zero,
          elevation: 0,
          color: theme.colorScheme.secondaryContainer.withAlpha(110),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        _progressLabel(l10n, progress),
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text('$pct%', style: theme.textTheme.labelMedium),
                    const SizedBox(width: 4),
                    TextButton(
                      onPressed: () =>
                          ref.read(fieldGuideProvider.notifier).cancelDownload(),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      child: Text(l10n.cancel),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                LinearProgressIndicator(
                  value: progress.fraction > 0 ? progress.fraction : null,
                  borderRadius: BorderRadius.circular(4),
                ),
              ],
            ),
          ),
        ),
      );
    }

    // notInstalled or error
    return Padding(
      padding: margin,
      child: Card(
        margin: EdgeInsets.zero,
        elevation: 0,
        color: theme.colorScheme.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Icon(
                Icons.menu_book_outlined,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.fieldGuideTitle,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      state.status == FieldGuideStatus.error &&
                              state.errorMessage != null
                          ? l10n.fieldGuideDownloadFailed(state.errorMessage!)
                          : l10n.fieldGuideSubtitleNotInstalled(
                              FieldGuideService.estimatedDownloadMb,
                              FieldGuideService.estimatedInstalledMb,
                            ),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: state.status == FieldGuideStatus.error
                            ? theme.colorScheme.error
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: () => _startDownload(ref),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                child: Text(
                  state.status == FieldGuideStatus.error
                      ? l10n.retry
                      : l10n.fieldGuideDownloadButton,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
