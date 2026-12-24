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
  var priorType = current.priorType;
  final latCtrl = TextEditingController(
    text: current.manualLat?.toStringAsFixed(4) ?? '',
  );
  final lngCtrl = TextEditingController(
    text: current.manualLng?.toStringAsFixed(4) ?? '',
  );
  final weekCtrl = TextEditingController(
    text: current.manualWeek?.toString() ?? '',
  );
  return showDialog<RegionSetting>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) => AlertDialog(
        title: const Text('地区与先验设置'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '实时取景固定使用「时空先验」（地点 + 季节）。\n'
                '批量识别：照片有 GPS 时优先用照片位置；无 GPS 时，若在下方选了「手动坐标」则用输入的地点和周数，'
                '否则默认不加位置先验（也可在单张详情页单独选地点和周数重识别）。\n'
                '声音识别与批量识别可在此切换时空先验或地区先验（全年分布）。',
              ),
              const SizedBox(height: 12),
              const Text('先验类型', style: TextStyle(fontWeight: FontWeight.bold)),
              RadioListTile<GeoPriorType>(
                title: const Text('时空先验（地点 + 季节）'),
                value: GeoPriorType.spatiotemporal,
                groupValue: priorType,
                onChanged: (v) => setLocal(() => priorType = v!),
              ),
              if (priorType == GeoPriorType.spatiotemporal)
                TextField(
                  controller: weekCtrl,
                  decoration: const InputDecoration(
                    labelText: '周数（1–48，留空自动按拍摄/当前日期）',
                  ),
                  keyboardType: TextInputType.number,
                ),
              RadioListTile<GeoPriorType>(
                title: const Text('地区先验（全年分布）'),
                value: GeoPriorType.regionOnly,
                groupValue: priorType,
                onChanged: (v) => setLocal(() => priorType = v!),
              ),
              const Divider(),
              const Text('位置来源', style: TextStyle(fontWeight: FontWeight.bold)),
              RadioListTile<RegionFilterMode>(
                title: const Text('关闭（全球候选）'),
                value: RegionFilterMode.off,
                groupValue: mode,
                onChanged: (v) => setLocal(() => mode = v!),
              ),
              RadioListTile<RegionFilterMode>(
                title: const Text('手动坐标（用于批量 / 实时 / 声音）'),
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
              final parsedWeek = int.tryParse(weekCtrl.text.trim());
              final manualWeek =
                  (parsedWeek != null && parsedWeek >= 1 && parsedWeek <= 48)
                      ? parsedWeek
                      : null;
              Navigator.pop(
                ctx,
                RegionSetting(
                  mode: mode,
                  manualLat: lat,
                  manualLng: lng,
                  manualWeek: manualWeek,
                  priorType: priorType,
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
