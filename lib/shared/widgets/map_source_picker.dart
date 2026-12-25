// =============================================================================
// Map Source Picker — Shared bottom sheet & buttons for switching basemaps
// =============================================================================

import 'package:birdnet_live/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/settings_providers.dart';
import '../utils/app_icons.dart';
import 'open_street_map_tile_layer.dart';

/// Opens a modal sheet letting the user switch between Mainland China and
/// global basemap tile sources.
Future<void> showMapSourcePickerSheet(BuildContext context, WidgetRef ref) {
  final isZh =
      (AppLocalizations.of(context)?.localeName ?? '').startsWith('zh');
  final current = ref.read(mapTileSourceProvider);

  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    useSafeArea: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                isZh ? '切换地图源' : 'Map tile source',
                style: Theme.of(ctx).textTheme.titleMedium,
              ),
            ),
          ),
          for (final source in MapTileSource.values)
            ListTile(
              leading: Icon(
                source == current ? AppIcons.checkCircle : AppIcons.layers,
                color: source == current
                    ? Theme.of(ctx).colorScheme.primary
                    : null,
              ),
              title: Text(source.labelForLocale(isZh ? 'zh' : 'en')),
              subtitle: Text(
                _subtitleForSource(source, isZh: isZh),
                style: Theme.of(ctx).textTheme.bodySmall,
              ),
              onTap: () {
                ref.read(mapTileSourceProvider.notifier).set(source);
                Navigator.of(ctx).pop();
              },
            ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
}

String _subtitleForSource(MapTileSource source, {required bool isZh}) {
  return switch (source) {
    MapTileSource.amapRoad => isZh
        ? '国内直连秒开，自动纠偏与轨迹对齐（底层仍保存 WGS-84）'
        : 'Fast in Mainland China with automatic WGS-84 alignment',
    MapTileSource.amapSatellite => isZh
        ? '卫星影像叠加路网与地名注记，适合野外找林地/湿地'
        : 'Satellite imagery with road & place labels (China)',
    MapTileSource.osm => isZh
        ? '国际开源地图（WGS-84，国内网络可能无法加载）'
        : 'OpenStreetMap global tiles (WGS-84)',
    MapTileSource.esriSatellite => isZh
        ? '全球高分卫星影像（WGS-84，无需纠偏）'
        : 'Global Esri satellite imagery (WGS-84)',
  };
}

/// AppBar action icon button that opens [showMapSourcePickerSheet].
class MapSourcePickerButton extends ConsumerWidget {
  const MapSourcePickerButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isZh =
        (AppLocalizations.of(context)?.localeName ?? '').startsWith('zh');
    return IconButton(
      icon: const Icon(AppIcons.layers),
      tooltip: isZh ? '切换地图源' : 'Map tile source',
      onPressed: () => showMapSourcePickerSheet(context, ref),
    );
  }
}

/// Compact circular overlay button for inline map previews.
class MapSourceOverlayButton extends ConsumerWidget {
  const MapSourceOverlayButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final isZh =
        (AppLocalizations.of(context)?.localeName ?? '').startsWith('zh');
    return Material(
      color: theme.colorScheme.surface.withValues(alpha: 0.8),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: () => showMapSourcePickerSheet(context, ref),
        child: Tooltip(
          message: isZh ? '切换地图源' : 'Map tile source',
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Icon(
              AppIcons.layers,
              size: 20,
              color: theme.colorScheme.onSurface,
              semanticLabel: isZh ? '切换地图源' : 'Map tile source',
            ),
          ),
        ),
      ),
    );
  }
}
