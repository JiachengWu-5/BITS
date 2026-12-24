import 'package:flutter/material.dart';

import 'location_fill_controls.dart';
import 'region_distribution.dart';
import 'shared_region.dart';

/// Shared "地区筛选" dialog used by Settings and the batch analysis screen.
/// Returns the chosen setting, or null when cancelled.
Future<RegionSetting?> showRegionSettingDialog(
  BuildContext context,
  RegionSetting current, {
  CurrentLocationFetcher? fetchCurrentLocation,
  MapLocationPicker? pickOnMap,
}) {
  return showDialog<RegionSetting>(
    context: context,
    builder: (ctx) => _RegionSettingDialog(
      current: current,
      fetchCurrentLocation: fetchCurrentLocation,
      pickOnMap: pickOnMap,
    ),
  );
}

class _RegionSettingDialog extends StatefulWidget {
  const _RegionSettingDialog({
    required this.current,
    this.fetchCurrentLocation,
    this.pickOnMap,
  });

  final RegionSetting current;
  final CurrentLocationFetcher? fetchCurrentLocation;
  final MapLocationPicker? pickOnMap;

  @override
  State<_RegionSettingDialog> createState() => _RegionSettingDialogState();
}

class _RegionSettingDialogState extends State<_RegionSettingDialog> {
  late RegionFilterMode _mode = widget.current.mode;
  late GeoPriorType _priorType = widget.current.priorType;
  late final TextEditingController _latCtrl = TextEditingController(
    text: widget.current.manualLat?.toStringAsFixed(4) ?? '',
  );
  late final TextEditingController _lngCtrl = TextEditingController(
    text: widget.current.manualLng?.toStringAsFixed(4) ?? '',
  );
  late final TextEditingController _weekCtrl = TextEditingController(
    text: widget.current.manualWeek?.toString() ?? '',
  );

  @override
  void dispose() {
    _latCtrl.dispose();
    _lngCtrl.dispose();
    _weekCtrl.dispose();
    super.dispose();
  }

  void _confirm() {
    var lat = widget.current.manualLat;
    var lng = widget.current.manualLng;
    if (_mode == RegionFilterMode.manual) {
      lat = double.tryParse(_latCtrl.text.trim()) ?? lat;
      lng = double.tryParse(_lngCtrl.text.trim()) ?? lng;
    }
    final parsedWeek = int.tryParse(_weekCtrl.text.trim());
    final manualWeek =
        (parsedWeek != null && parsedWeek >= 1 && parsedWeek <= 48)
        ? parsedWeek
        : null;
    Navigator.pop(
      context,
      RegionSetting(
        mode: _mode,
        manualLat: lat,
        manualLng: lng,
        manualWeek: manualWeek,
        priorType: _priorType,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('地区与先验设置'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '实时取景固定使用「时空先验」（地点 + 季节）。开始前会询问是否允许查询手机当前时间和位置。\n'
              '批量识别开始前会询问是否允许查询手机当前时间和位置。允许后，没有照片 GPS、也没有单张指定地点时，默认用手机当前位置，并按时空先验计算；'
              '若在下方选了「手动坐标」则用输入的地点和周数。不允许查询时，无 GPS 的照片不加位置先验。'
              '也可在单张详情页单独选地点和周数重识别。\n'
              '声音识别与批量识别可在此切换时空先验或地区先验（全年分布）。默认是时空先验。',
            ),
            const SizedBox(height: 12),
            const Text('先验类型', style: TextStyle(fontWeight: FontWeight.bold)),
            RadioListTile<GeoPriorType>(
              title: const Text('时空先验（地点 + 季节）'),
              value: GeoPriorType.spatiotemporal,
              groupValue: _priorType,
              onChanged: (v) => setState(() => _priorType = v!),
            ),
            if (_priorType == GeoPriorType.spatiotemporal)
              TextField(
                controller: _weekCtrl,
                decoration: const InputDecoration(
                  labelText: '周数（1–48，留空自动按拍摄/当前日期）',
                ),
                keyboardType: TextInputType.number,
              ),
            RadioListTile<GeoPriorType>(
              title: const Text('地区先验（全年分布）'),
              value: GeoPriorType.regionOnly,
              groupValue: _priorType,
              onChanged: (v) => setState(() => _priorType = v!),
            ),
            const Divider(),
            const Text('位置来源', style: TextStyle(fontWeight: FontWeight.bold)),
            RadioListTile<RegionFilterMode>(
              title: const Text('关闭（全球候选）'),
              value: RegionFilterMode.off,
              groupValue: _mode,
              onChanged: (v) => setState(() => _mode = v!),
            ),
            RadioListTile<RegionFilterMode>(
              title: const Text('手动坐标（用于批量 / 实时 / 声音）'),
              value: RegionFilterMode.manual,
              groupValue: _mode,
              onChanged: (v) => setState(() => _mode = v!),
            ),
            if (_mode == RegionFilterMode.manual) ...[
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
            ],
            RadioListTile<RegionFilterMode>(
              title: const Text('跟随应用位置设置'),
              value: RegionFilterMode.followSettings,
              groupValue: _mode,
              onChanged: (v) => setState(() => _mode = v!),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _confirm, child: const Text('确定')),
      ],
    );
  }
}
