import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../core/services/location_service.dart';
import '../../shared/utils/app_icons.dart';
import '../../shared/widgets/map_picker_screen.dart';
import 'bundled_places.dart';

typedef CurrentLocationFetcher =
    Future<({double latitude, double longitude})?> Function();
typedef MapLocationPicker =
    Future<({double latitude, double longitude})?> Function(
      BuildContext context, {
      double? initialLat,
      double? initialLng,
    });

Future<({double latitude, double longitude})?> fetchPhoneCoordinates() async {
  final loc = await LocationService().getCurrentLocation();
  if (loc == null) return null;
  return (latitude: loc.latitude, longitude: loc.longitude);
}

Future<({double latitude, double longitude})?> pickCoordinatesOnMap(
  BuildContext context, {
  double? initialLat,
  double? initialLng,
}) async {
  final result = await Navigator.of(context).push<LatLng>(
    MaterialPageRoute<LatLng>(
      builder: (_) =>
          MapPickerScreen(initialLat: initialLat, initialLon: initialLng),
    ),
  );
  if (result == null) return null;
  return (latitude: result.latitude, longitude: result.longitude);
}

void applyCoordinatesToFields({
  required TextEditingController latCtrl,
  required TextEditingController lngCtrl,
  required double latitude,
  required double longitude,
}) {
  latCtrl.text = latitude.toStringAsFixed(4);
  lngCtrl.text = longitude.toStringAsFixed(4);
}

Future<BundledPlace?> showPlacePickerDialog(BuildContext context) {
  return showDialog<BundledPlace>(
    context: context,
    builder: (ctx) => const _PlacePickerDialog(),
  );
}

/// Buttons that fill latitude and longitude without replacing manual entry.
class LocationFillControls extends StatefulWidget {
  const LocationFillControls({
    super.key,
    required this.latCtrl,
    required this.lngCtrl,
    this.fetchCurrentLocation,
    this.pickOnMap,
    this.onFilled,
  });

  final TextEditingController latCtrl;
  final TextEditingController lngCtrl;
  final CurrentLocationFetcher? fetchCurrentLocation;
  final MapLocationPicker? pickOnMap;
  final VoidCallback? onFilled;

  @override
  State<LocationFillControls> createState() => _LocationFillControlsState();
}

class _LocationFillControlsState extends State<LocationFillControls> {
  bool _locating = false;

  void _fill(double latitude, double longitude) {
    applyCoordinatesToFields(
      latCtrl: widget.latCtrl,
      lngCtrl: widget.lngCtrl,
      latitude: latitude,
      longitude: longitude,
    );
    widget.onFilled?.call();
  }

  Future<void> _useCurrentLocation() async {
    if (_locating) return;
    setState(() => _locating = true);
    try {
      final fetch = widget.fetchCurrentLocation ?? fetchPhoneCoordinates;
      final loc = await fetch();
      if (!mounted) return;
      if (loc == null) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('无法获取当前位置')));
        return;
      }
      _fill(loc.latitude, loc.longitude);
    } finally {
      if (mounted) setState(() => _locating = false);
    }
  }

  Future<void> _choosePlace() async {
    final place = await showPlacePickerDialog(context);
    if (place == null || !mounted) return;
    _fill(place.latitude, place.longitude);
  }

  Future<void> _pickOnMap() async {
    final pick = widget.pickOnMap ?? pickCoordinatesOnMap;
    final loc = await pick(
      context,
      initialLat: double.tryParse(widget.latCtrl.text.trim()),
      initialLng: double.tryParse(widget.lngCtrl.text.trim()),
    );
    if (loc == null || !mounted) return;
    _fill(loc.latitude, loc.longitude);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 4),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          OutlinedButton.icon(
            onPressed: _locating ? null : _useCurrentLocation,
            icon: _locating
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(AppIcons.myLocation, size: 18),
            label: const Text('使用当前位置'),
          ),
          OutlinedButton.icon(
            onPressed: _choosePlace,
            icon: const Icon(AppIcons.locationOn, size: 18),
            label: const Text('选择地点'),
          ),
          OutlinedButton.icon(
            onPressed: _pickOnMap,
            icon: const Icon(AppIcons.mapSheet, size: 18),
            label: const Text('在地图上选点'),
          ),
        ],
      ),
    );
  }
}

class _PlacePickerDialog extends StatefulWidget {
  const _PlacePickerDialog();

  @override
  State<_PlacePickerDialog> createState() => _PlacePickerDialogState();
}

class _PlacePickerDialogState extends State<_PlacePickerDialog> {
  final _queryCtrl = TextEditingController();
  late List<BundledPlace> _matches = searchBundledPlaces('');

  @override
  void dispose() {
    _queryCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('选择地点'),
      content: SizedBox(
        width: 360,
        height: 420,
        child: Column(
          children: [
            TextField(
              controller: _queryCtrl,
              decoration: const InputDecoration(
                labelText: '搜索地名',
                prefixIcon: Icon(AppIcons.search),
              ),
              onChanged: (value) {
                setState(() => _matches = searchBundledPlaces(value));
              },
            ),
            const SizedBox(height: 8),
            Expanded(
              child: _matches.isEmpty
                  ? const Center(child: Text('没有匹配的地点'))
                  : ListView.builder(
                      itemCount: _matches.length,
                      itemBuilder: (context, index) {
                        final place = _matches[index];
                        return ListTile(
                          dense: true,
                          title: Text(place.nameZh),
                          subtitle: Text(
                            '${place.regionZh} · '
                            '${place.latitude.toStringAsFixed(4)}, '
                            '${place.longitude.toStringAsFixed(4)}',
                          ),
                          onTap: () => Navigator.pop(context, place),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
      ],
    );
  }
}
