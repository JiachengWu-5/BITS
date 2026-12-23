import 'package:flutter/material.dart';

import 'region_distribution.dart';
import 'shared_region.dart';

/// Shared "地区筛选" dialog used by Settings and the batch analysis screen.
/// Returns the chosen setting, or null when cancelled.
Future<RegionSetting?> showRegionSettingDialog(
  BuildContext context,
  RegionSetting current,
) {
  var mode = current.mode;
  var presetId = current.presetId;
  final latCtrl = TextEditingController(
    text: current.manualLat?.toStringAsFixed(4) ?? '22.3000',
  );
  final lngCtrl = TextEditingController(
    text: current.manualLng?.toStringAsFixed(4) ?? '114.2000',
  );
  return showDialog<RegionSetting>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) => AlertDialog(
        title: const Text('地区筛选'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '照片识别和声音识别共用这个地区。所选位置周围约 ±1° 内有分布的鸟种，'
                '识别分数会提高；其他鸟种不会被删除，只是相对排后。',
              ),
              const SizedBox(height: 12),
              RadioListTile<RegionFilterMode>(
                title: const Text('关闭（全球候选）'),
                value: RegionFilterMode.off,
                groupValue: mode,
                onChanged: (v) => setLocal(() => mode = v!),
              ),
              RadioListTile<RegionFilterMode>(
                title: const Text('预设地区'),
                value: RegionFilterMode.preset,
                groupValue: mode,
                onChanged: (v) => setLocal(() => mode = v!),
              ),
              if (mode == RegionFilterMode.preset)
                Padding(
                  padding: const EdgeInsets.only(left: 16),
                  child: Column(
                    children: [
                      for (final p in kRegionPresets)
                        RadioListTile<String>(
                          dense: true,
                          title: Text(p.labelZh + ' (' + p.latitude.toStringAsFixed(1) + ', ' + p.longitude.toStringAsFixed(1) + ')'),
                          value: p.id,
                          groupValue: presetId,
                          onChanged: (v) => setLocal(() => presetId = v!),
                        ),
                    ],
                  ),
                ),
              RadioListTile<RegionFilterMode>(
                title: const Text('手动坐标'),
                value: RegionFilterMode.manual,
                groupValue: mode,
                onChanged: (v) => setLocal(() => mode = v!),
              ),
              if (mode == RegionFilterMode.manual) ...[
                TextField(
                  controller: latCtrl,
                  decoration: const InputDecoration(labelText: '纬度'),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                ),
                TextField(
                  controller: lngCtrl,
                  decoration: const InputDecoration(labelText: '经度'),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                ),
              ],
              RadioListTile<RegionFilterMode>(
                title: const Text('跟随应用位置设置'),
                value: RegionFilterMode.followSettings,
                groupValue: mode,
                onChanged: (v) => setLocal(() => mode = v!),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () {
              var lat = current.manualLat;
              var lng = current.manualLng;
              if (mode == RegionFilterMode.manual) {
                lat = double.tryParse(latCtrl.text.trim()) ?? lat;
                lng = double.tryParse(lngCtrl.text.trim()) ?? lng;
              }
              Navigator.pop(
                ctx,
                RegionSetting(
                  mode: mode,
                  presetId: presetId,
                  manualLat: lat,
                  manualLng: lng,
                ),
              );
            },
            child: const Text('确定'),
          ),
        ],
      ),
    ),
  );
}
