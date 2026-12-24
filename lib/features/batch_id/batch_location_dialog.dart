import 'package:flutter/material.dart';

import 'location_fill_controls.dart';
import 'region_distribution.dart';

class BatchLocationChoice {
  const BatchLocationChoice({
    required this.lat,
    required this.lng,
    required this.week,
    required this.type,
    required this.clear,
  });

  final double? lat;
  final double? lng;
  final int? week;
  final GeoPriorType type;
  final bool clear;
}

/// Per-photo dialog: fill coordinates by current location, place, or map,
/// while keeping manual latitude and longitude entry.
Future<BatchLocationChoice?> showBatchLocationDialog(
  BuildContext context, {
  String initialLat = '',
  String initialLng = '',
  String initialWeek = '',
  GeoPriorType initialPriorType = GeoPriorType.spatiotemporal,
  CurrentLocationFetcher? fetchCurrentLocation,
  MapLocationPicker? pickOnMap,
}) {
  return showDialog<BatchLocationChoice>(
    context: context,
    builder: (ctx) => _BatchLocationDialog(
      initialLat: initialLat,
      initialLng: initialLng,
      initialWeek: initialWeek,
      initialPriorType: initialPriorType,
      fetchCurrentLocation: fetchCurrentLocation,
      pickOnMap: pickOnMap,
    ),
  );
}

class _BatchLocationDialog extends StatefulWidget {
  const _BatchLocationDialog({
    required this.initialLat,
    required this.initialLng,
    required this.initialWeek,
    required this.initialPriorType,
    this.fetchCurrentLocation,
    this.pickOnMap,
  });

  final String initialLat;
  final String initialLng;
  final String initialWeek;
  final GeoPriorType initialPriorType;
  final CurrentLocationFetcher? fetchCurrentLocation;
  final MapLocationPicker? pickOnMap;

  @override
  State<_BatchLocationDialog> createState() => _BatchLocationDialogState();
}

class _BatchLocationDialogState extends State<_BatchLocationDialog> {
  late final TextEditingController _latCtrl = TextEditingController(
    text: widget.initialLat,
  );
  late final TextEditingController _lngCtrl = TextEditingController(
    text: widget.initialLng,
  );
  late final TextEditingController _weekCtrl = TextEditingController(
    text: widget.initialWeek,
  );
  late GeoPriorType _selectedType = widget.initialPriorType;

  @override
  void dispose() {
    _latCtrl.dispose();
    _lngCtrl.dispose();
    _weekCtrl.dispose();
    super.dispose();
  }

  void _submit({required bool clearIfInvalid}) {
    final lat = double.tryParse(_latCtrl.text.trim());
    final lng = double.tryParse(_lngCtrl.text.trim());
    final rawWeek = int.tryParse(_weekCtrl.text.trim());
    final week = (rawWeek != null && rawWeek >= 1 && rawWeek <= 48)
        ? rawWeek
        : null;
    if (lat == null || lng == null) {
      if (!clearIfInvalid) return;
      Navigator.pop(
        context,
        BatchLocationChoice(
          lat: null,
          lng: null,
          week: null,
          type: _selectedType,
          clear: true,
        ),
      );
      return;
    }
    Navigator.pop(
      context,
      BatchLocationChoice(
        lat: lat,
        lng: lng,
        week: week,
        type: _selectedType,
        clear: false,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('设置地点与周数'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LocationFillControls(
              latCtrl: _latCtrl,
              lngCtrl: _lngCtrl,
              fetchCurrentLocation: widget.fetchCurrentLocation,
              pickOnMap: widget.pickOnMap,
              onFilled: () => setState(() {}),
            ),
            TextField(
              controller: _latCtrl,
              decoration: const InputDecoration(labelText: '纬度'),
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
                signed: true,
              ),
            ),
            TextField(
              controller: _lngCtrl,
              decoration: const InputDecoration(labelText: '经度'),
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
                signed: true,
              ),
            ),
            const SizedBox(height: 8),
            RadioListTile<GeoPriorType>(
              title: const Text('时空先验（地点 + 季节）'),
              value: GeoPriorType.spatiotemporal,
              groupValue: _selectedType,
              onChanged: (v) => setState(() => _selectedType = v!),
            ),
            if (_selectedType == GeoPriorType.spatiotemporal)
              TextField(
                controller: _weekCtrl,
                decoration: const InputDecoration(labelText: '周数（1–48，留空自动）'),
                keyboardType: TextInputType.number,
              ),
            RadioListTile<GeoPriorType>(
              title: const Text('地区先验（全年分布）'),
              value: GeoPriorType.regionOnly,
              groupValue: _selectedType,
              onChanged: (v) => setState(() => _selectedType = v!),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(
            context,
            BatchLocationChoice(
              lat: null,
              lng: null,
              week: null,
              type: _selectedType,
              clear: true,
            ),
          ),
          child: const Text('不加位置先验'),
        ),
        FilledButton(
          onPressed: () => _submit(clearIfInvalid: true),
          child: const Text('重新识别'),
        ),
      ],
    );
  }
}
