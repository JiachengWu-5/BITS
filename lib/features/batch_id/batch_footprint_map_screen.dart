import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_marker_cluster/flutter_map_marker_cluster.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:latlong2/latlong.dart';

import '../../shared/providers/settings_providers.dart';
import '../../shared/utils/app_icons.dart';
import '../../shared/widgets/map_source_picker.dart';
import '../../shared/widgets/open_street_map_tile_layer.dart';
import 'batch_detail_screen.dart';
import 'batch_id_controller.dart';
import 'batch_record.dart';

/// Interactive personal birding footprint map plotting GPS-tagged batch records.
/// Uses the shared selectable tile source configuration (interactive use only).
class BatchFootprintMapScreen extends ConsumerStatefulWidget {
  const BatchFootprintMapScreen({
    super.key,
    this.reviewController,
    required this.records,
    required this.threshold,
  });

  final BatchIdController? reviewController;
  final List<BatchRecord> records;
  final double threshold;

  @override
  ConsumerState<BatchFootprintMapScreen> createState() =>
      _BatchFootprintMapScreenState();
}

class _BatchFootprintMapScreenState
    extends ConsumerState<BatchFootprintMapScreen> {
  final MapController _mapController = MapController();
  bool _mapReady = false;

  @override
  void dispose() {
    _mapController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mapSource = ref.watch(mapTileSourceProvider);
    final located = (widget.reviewController?.store?.records ?? widget.records)
        .where((r) => r.latitude != null && r.longitude != null)
        .toList();
    final uniqueSpecies = <String>{
      for (final r in located)
        for (final h in r.speciesForGrouping(widget.threshold))
          h.scientificName,
    };

    if (located.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: const Text('观鸟足迹地图')),
        body: const Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              '暂无带 GPS 坐标的批量记录。\n导入包含位置信息的照片后，这里会自动生成足迹地图。',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }

    ref.listen<MapTileSource>(mapTileSourceProvider, (prev, next) {
      if (prev == null || prev.usesGcj02 == next.usesGcj02 || !_mapReady) {
        return;
      }
      final remapped = remapPointBetweenSources(
        _mapController.camera.center,
        prev,
        next,
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _mapReady) {
          _mapController.move(remapped, _mapController.camera.zoom);
        }
      });
    });

    var sumLat = 0.0;
    var sumLng = 0.0;
    for (final r in located) {
      sumLat += r.latitude!;
      sumLng += r.longitude!;
    }
    final center = mapDisplayPoint(
      LatLng(sumLat / located.length, sumLng / located.length),
      mapSource,
    );

    final markers = <Marker>[
      for (final r in located)
        Marker(
          point: mapDisplayPoint(LatLng(r.latitude!, r.longitude!), mapSource),
          width: 44,
          height: 44,
          child: GestureDetector(
            onTap: () async {
              await Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => BatchDetailScreen(
                    record: r,
                    threshold: widget.threshold,
                    reviewController: widget.reviewController,
                  ),
                ),
              );
              if (mounted && widget.reviewController != null) setState(() {});
            },
            child: Tooltip(
              message:
                  r.displayHit(widget.threshold)?.displayName ?? r.sourceName,
              child: Container(
                decoration: BoxDecoration(
                  color: theme.colorScheme.primary,
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 2),
                ),
                child: const Icon(
                  AppIcons.locationOnFilled,
                  color: Colors.white,
                  size: 20,
                ),
              ),
            ),
          ),
        ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: Text('观鸟足迹 · ${located.length} 条 / ${uniqueSpecies.length} 种'),
        actions: const [MapSourcePickerButton()],
      ),
      body: FlutterMap(
        mapController: _mapController,
        options: MapOptions(
          initialCenter: center,
          initialZoom: located.length == 1 ? 12 : 6,
          minZoom: kOsmMinZoom,
          onMapReady: () => _mapReady = true,
        ),
        children: [
          ...buildMapTileLayers(mapSource),
          MarkerClusterLayerWidget(
            options: MarkerClusterLayerOptions(
              maxClusterRadius: 50,
              size: const Size(44, 44),
              markers: markers,
              builder: (ctx, cluster) => Container(
                decoration: BoxDecoration(
                  color: theme.colorScheme.primaryContainer,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: theme.colorScheme.primary,
                    width: 2,
                  ),
                ),
                alignment: Alignment.center,
                child: Text(
                  '${cluster.length}',
                  style: TextStyle(
                    color: theme.colorScheme.onPrimaryContainer,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
          ),
          RichAttributionWidget(
            attributions: buildMapSourceAttributions(mapSource),
          ),
        ],
      ),
    );
  }
}
