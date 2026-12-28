import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../l10n/app_localizations.dart';
import '../../shared/providers/detection_label_style_provider.dart';
import 'annotated_photo_export.dart';
import 'batch_compare_screen.dart';
import 'batch_culling_helper.dart';
import 'batch_detail_screen.dart';
import 'batch_footprint_map_screen.dart';
import 'batch_id_controller.dart';
import 'batch_photo_location.dart';
import 'batch_record.dart';
import 'photo_review_library.dart';
import 'batch_scan.dart';
import 'batch_store.dart';
import 'batch_summary_poster_screen.dart';
import 'live_camera_screen.dart';
import 'phone_query.dart';
import 'region_distribution.dart';
import 'region_setting_dialog.dart';
import 'shared_region.dart';
import 'video_label_screen.dart';
import '../../shared/utils/uuid.dart';

/// Default confidence threshold. On the user's 25 sample photos, with the app's
/// own preprocessing, confident bird crops scored >= 0.58 while detected but
/// doubtful crops scored <= 0.37, so 0.50 sits in the gap.
const double kDefaultBatchThreshold = 0.5;
const String _thresholdKey = 'batch_id_confidence_threshold';

class BatchIdScreen extends ConsumerStatefulWidget {
  const BatchIdScreen({super.key});

  @override
  ConsumerState<BatchIdScreen> createState() => _BatchIdScreenState();
}

class _BatchIdScreenState extends ConsumerState<BatchIdScreen>
    with SingleTickerProviderStateMixin {
  late final BatchIdController _controller;
  late final TabController _tabs;
  double _threshold = kDefaultBatchThreshold;
  bool _selecting = false;
  final Set<String> _selectedIds = {};
  RegionFilterMode _regionMode = RegionFilterMode.followSettings;
  GeoPriorType _priorType = GeoPriorType.spatiotemporal;
  double? _manualLat;
  double? _manualLng;
  int? _manualWeek;
  static const _regionModeKey = 'batch_id_region_mode';
  static const _regionLatKey = 'batch_id_region_lat';
  static const _regionLngKey = 'batch_id_region_lng';

  @override
  void initState() {
    super.initState();
    _controller = BatchIdController();
    _tabs = TabController(length: 6, vsync: this);
    _controller.addListener(_onChanged);
    _tabs.addListener(_onChanged);
    _controller.ensureStore();
    _loadThreshold();
    _loadRegion();
  }

  Future<void> _loadThreshold() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = prefs.getDouble(_thresholdKey);
      if (v != null && mounted) {
        setState(() => _threshold = v.clamp(0.0, 1.0).toDouble());
      }
    } catch (_) {}
  }

  Future<void> _saveThreshold(double v) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_thresholdKey, v);
    } catch (_) {}
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _tabs.removeListener(_onChanged);
    _controller.dispose();
    _tabs.dispose();
    super.dispose();
  }

  void _enterSelectionWith(String id) {
    setState(() {
      _selecting = true;
      _selectedIds.add(id);
    });
  }

  void _toggleSelected(String id) {
    setState(() {
      if (!_selectedIds.remove(id)) {
        _selectedIds.add(id);
      }
      if (_selectedIds.isEmpty) {
        _selecting = false;
      }
    });
  }

  void _exitSelection() {
    setState(() {
      _selecting = false;
      _selectedIds.clear();
    });
  }

  Set<String> _visibleIdsForActiveTab(BatchStore? store) {
    if (store == null) return const {};
    return switch (_tabs.index) {
      0 => store.records.map((r) => r.id).toSet(),
      1 => {
          for (final g in groupBurstPhotos(store.records))
            for (final r in g.records) r.id,
        },
      2 => {
          for (final list in store.groupBySpecies(threshold: _threshold).values)
            for (final r in list) r.id,
        },
      3 => {
          for (final list in store.groupByDate().values)
            for (final r in list) r.id,
        },
      5 => store.unidentified(_threshold).map((r) => r.id).toSet(),
      _ => store.records.map((r) => r.id).toSet(),
    };
  }

  void _toggleSelectAll(BatchStore? store) {
    final visible = _visibleIdsForActiveTab(store);
    if (visible.isEmpty) return;
    final allSelected = visible.every(_selectedIds.contains);
    setState(() {
      if (allSelected) {
        _selectedIds.removeAll(visible);
      } else {
        _selectedIds.addAll(visible);
      }
    });
  }

  void _selectAllRejected(BatchStore? store) {
    if (store == null) return;
    final rejectedIds = store.records
        .where((r) => r.isRejected)
        .map((r) => r.id)
        .toSet();
    if (rejectedIds.isEmpty) return;
    setState(() {
      _selecting = true;
      _selectedIds
        ..clear()
        ..addAll(rejectedIds);
    });
  }

  Future<void> _confirmAndDeleteIds(Set<String> ids) async {
    if (ids.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除已选的 ${ids.length} 条识别记录？'),
        content: const Text(
          '只清除本机批量识别存档，不删除手机原图/原录音，也不影响录音会话。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final removed = await _controller.deleteRecords(ids);
    if (!mounted) return;
    setState(() {
      _selectedIds.removeAll(ids);
      _selecting = false;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已删除 $removed 条记录')),
    );
  }

  Future<bool> _deleteSingleRecord(BatchRecord record) async {
    final removed = await _controller.deleteRecord(record.id);
    if (removed && mounted) {
      setState(() {
        _selectedIds.remove(record.id);
        if (_selectedIds.isEmpty) _selecting = false;
      });
    }
    return removed;
  }

  Future<void> _openVideoLabeler() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => VideoLabelScreen(
          regionLat: _manualLat,
          regionLng: _manualLng,
          priorType: _priorType,
          manualWeek: _manualWeek,
          onCompleted: (res) async {
            final record = BatchRecord(
              id: generateUuidV4(),
              sourcePath: res.inputPath,
              sourceName: res.inputPath.split(RegExp(r'[/\\]')).last,
              kind: BatchMediaKind.video,
              analyzedAt: DateTime.now(),
              topHits: res.topHits,
              detections: res.bestDetections,
              birdDetected: res.detectedFrames > 0,
              labeledVideoPath: res.outputPath,
              labeledVideoStyle: res.style.name,
            );
            await _controller.addRecord(record);
          },
        ),
      ),
    );
  }


  Future<void> _loadRegion() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final mode = prefs.getString(_regionModeKey);
      final prior = prefs.getString(RegionSetting.priorTypeKey);
      final lat = prefs.getDouble(_regionLatKey);
      final lng = prefs.getDouble(_regionLngKey);
      final rawWeek = prefs.getInt(RegionSetting.weekKey);
      final week =
          (rawWeek != null && rawWeek >= 1 && rawWeek <= 48) ? rawWeek : null;
      if (!mounted) return;
      setState(() {
        if (mode != null) {
          _regionMode = RegionFilterMode.values.firstWhere(
            (e) => e.name == mode,
            orElse: () => RegionFilterMode.followSettings,
          );
        }
        if (prior != null) {
          _priorType = GeoPriorType.values.firstWhere(
            (e) => e.name == prior,
            orElse: () => GeoPriorType.spatiotemporal,
          );
        }
        _manualLat = lat;
        _manualLng = lng;
        _manualWeek = week;
      });
      _applyRegionToController();
    } catch (_) {}
  }

  Future<void> _saveRegion() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_regionModeKey, _regionMode.name);
      await prefs.setString(RegionSetting.priorTypeKey, _priorType.name);
      if (_manualLat != null) await prefs.setDouble(_regionLatKey, _manualLat!);
      if (_manualLng != null) await prefs.setDouble(_regionLngKey, _manualLng!);
      if (_manualWeek != null && _manualWeek! >= 1 && _manualWeek! <= 48) {
        await prefs.setInt(RegionSetting.weekKey, _manualWeek!);
      } else {
        await prefs.remove(RegionSetting.weekKey);
      }
    } catch (_) {}
  }

  void _applyRegionToController() {
    _controller.regionMode = _regionMode;
    _controller.priorType = _priorType;
    _controller.manualRegionLat = _manualLat;
    _controller.manualRegionLng = _manualLng;
    _controller.manualRegionWeek = _manualWeek;
  }

  String get _regionLabel {
    final weekSuffix =
        (_priorType == GeoPriorType.spatiotemporal && _manualWeek != null)
            ? '·第$_manualWeek周'
            : '';
    final typeSuffix =
        (_priorType == GeoPriorType.spatiotemporal ? ' · 时空' : ' · 地区') +
            weekSuffix;
    switch (_regionMode) {
      case RegionFilterMode.off:
        return '先验：关';
      case RegionFilterMode.manual:
        if (_manualLat == null || _manualLng == null) {
          return '手动先验（未设坐标）$typeSuffix';
        }
        return '手动 ${_manualLat!.toStringAsFixed(1)},${_manualLng!.toStringAsFixed(1)}$typeSuffix';
      case RegionFilterMode.followSettings:
        return '批量优先GPS$typeSuffix';
    }
  }

  Future<void> _editRegion() async {
    // Reload first so a change made in Settings is shown here.
    await _loadRegion();
    if (!mounted) return;
    final chosen = await showRegionSettingDialog(
      context,
      RegionSetting(
        mode: _regionMode,
        manualLat: _manualLat,
        manualLng: _manualLng,
        manualWeek: _manualWeek,
        priorType: _priorType,
      ),
    );
    if (chosen != null && mounted) {
      setState(() {
        _regionMode = chosen.mode;
        _priorType = chosen.priorType;
        _manualLat = chosen.manualLat;
        _manualLng = chosen.manualLng;
        _manualWeek = chosen.manualWeek;
      });
      _applyRegionToController();
      await _saveRegion();
    }
  }

  Future<BatchRecord?> _reanalyzeWithLocation(
    BatchRecord record,
    double? lat,
    double? lng,
    int? week,
    GeoPriorType priorType,
    bool clearLocationPrior,
  ) async {
    try {
      final updated = await _controller.reanalyzePhoto(
        record,
        overrideLat: lat,
        overrideLng: lng,
        overrideWeek: week,
        overridePriorType: priorType,
        clearLocationPrior: clearLocationPrior,
      );
      if (mounted) setState(() {});
      return updated;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('重新识别失败：$e')),
        );
      }
      return null;
    }
  }

  Future<void> _editThreshold() async {
    var v = _threshold;
    final result = await showDialog<double>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('置信度门槛'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('仅用于录音：低于 ${(v * 100).toStringAsFixed(0)}% 的结果归入“未识别”。照片不设置信度门槛。',
                ),
              Slider(
                value: v,
                min: 0.05,
                max: 0.95,
                divisions: 18,
                label: '${(v * 100).toStringAsFixed(0)}%',
                onChanged: (nv) => setLocal(() => v = nv),
              ),
              TextButton(
                onPressed: () => setLocal(() => v = kDefaultBatchThreshold),
                child: const Text('恢复默认 50%'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, v),
              child: const Text('确定'),
            ),
          ],
        ),
      ),
    );
    if (result != null) {
      setState(() => _threshold = result);
      await _saveThreshold(result);
    }
  }

  Future<void> _openLiveCamera() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => LiveCameraScreen(
          threshold: _threshold,
          regionMode: _regionMode,
          manualLat: _manualLat,
          manualLng: _manualLng,
        ),
      ),
    );
    // The live screen writes to the same store file; reload it.
    _controller.store = null;
    await _controller.ensureStore();
  }

  Future<void> _pickAndAnalyze() async {
    final result = await FilePicker.pickFiles(
      allowMultiple: true,
      type: FileType.custom,
      allowedExtensions: const [
        'jpg',
        'jpeg',
        'png',
        'webp',
        'wav',
        'flac',
        'mp3',
        'm4a',
        'ogg',
        'mp4',
        'mov',
      ],
    );
    if (result == null || result.files.isEmpty) return;
    final paths = result.files
        .map((f) => f.path)
        .whereType<String>()
        .where((p) => p.isNotEmpty)
        .toList();
    if (paths.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无法读取所选文件路径')),
      );
      return;
    }
    _applyRegionToController();
    _controller.clearRunPhoneQuery();
    if (shouldAskBatchPhoneQuery(_regionMode)) {
      if (!mounted) return;
      final allow = await showPhoneTimeLocationConfirmDialog(
        context,
        body: kBatchPhoneQueryBody,
      );
      if (!mounted) return;
      if (allow == null) return;
      if (allow) {
        final queried = await queryPhoneTimeAndLocation();
        if (!mounted) return;
        _controller.applyRunPhoneQuery(
          queriedAt: queried.queriedAt,
          latitude: queried.latitude,
          longitude: queried.longitude,
        );
        if (!queried.hasLocation) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('无法获取当前位置，本次不加手机定位先验')),
          );
        }
      }
    }
    if (!mounted) return;
    await _controller.analyzePaths(paths, chooseScan: _chooseScan);
  }

  Future<BatchScan?> _chooseScan() async {
    if (!mounted) return null;
    final l10n = AppLocalizations.of(context)!;
    return showDialog<BatchScan>(
      context: context,
      builder: (dialog) => SimpleDialog(
        title: Text(l10n.batchScanTitle),
        children: [
          for (final mode in BatchScan.values)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialog, mode),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    mode == BatchScan.quick
                        ? l10n.batchScanQuick
                        : l10n.batchScanDetailed,
                    style: Theme.of(dialog).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    mode == BatchScan.quick
                        ? l10n.batchScanQuickHint
                        : l10n.batchScanDetailedHint,
                  ),
                ],
              ),
            ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: Text(l10n.cancel),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _exportAnnotatedPhotos() async {
    final store = _controller.store;
    if (store == null) return;
    final photos = annotatedPhotosForExport(store.records);
    if (photos.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('没有可导出的标注照片')),
      );
      return;
    }
    final choice = await showAnnotatedPhotoExportDialog(
      context,
      photoCount: photos.length,
    );
    if (choice == null || !mounted) return;

    var saved = 0;
    Object? lastError;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => const AlertDialog(
        content: Row(
          children: [
            CircularProgressIndicator(),
            SizedBox(width: 16),
            Expanded(child: Text('正在保存标注图…')),
          ],
        ),
      ),
    );
    try {
      final style = ref.read(detectionLabelStyleProvider);
      for (final record in photos) {
        try {
          await exportAnnotatedPhoto(
            record: record,
            style: style,
            showConfidence: choice.showConfidence,
          );
          saved++;
        } catch (e) {
          lastError = e;
        }
      }
    } finally {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
    }
    if (!mounted) return;
    final msg = lastError == null
        ? '已保存 $saved 张标注图到本机相册 Pictures/BITS'
        : '已保存 $saved 张，部分失败：$lastError';
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _exportCsv() async {
    final store = _controller.store;
    if (store == null || store.records.isEmpty) return;
    store.threshold = _threshold;
    final file = await store.exportCsvFile();
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path)],
        subject: '鸟类批量识别导出',
        text: 'Batch bird ID CSV export',
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final store = _controller.store;
    final busy = _controller.phase == BatchIdPhase.loading ||
        _controller.phase == BatchIdPhase.running;
    final unidentifiedCount = store?.unidentified(_threshold).length ?? 0;
    final visibleIds = _visibleIdsForActiveTab(store);
    final allVisibleSelected =
        visibleIds.isNotEmpty && visibleIds.every(_selectedIds.contains);
    final hasRejected = store?.records.any((r) => r.isRejected) ?? false;
    final errorColor = Theme.of(context).colorScheme.error;
    return Scaffold(
      appBar: AppBar(
        leading: _selecting
            ? IconButton(
                tooltip: '取消选择',
                onPressed: _exitSelection,
                icon: const Icon(Icons.close),
              )
            : null,
        title: _selecting
            ? Text('已选 ${_selectedIds.length} 项')
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('批量识别'),
                  Text(
                    _regionLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                  ),
                ],
              ),
        bottom: TabBar(
          controller: _tabs,
          isScrollable: true,
          tabs: [
            const Tab(text: '结果'),
            const Tab(text: '连拍选片'),
            const Tab(text: '按物种'),
            const Tab(text: '按日期'),
            const Tab(text: '名录'),
            Tab(text: '未识别（$unidentifiedCount）'),
          ],
        ),
        actions: _selecting
            ? [
                IconButton(
                  tooltip: allVisibleSelected ? '取消全选' : '全选当前页',
                  onPressed: visibleIds.isEmpty
                      ? null
                      : () => _toggleSelectAll(store),
                  icon: Icon(
                    allVisibleSelected ? Icons.deselect : Icons.select_all,
                  ),
                ),
                if (hasRejected)
                  IconButton(
                    tooltip: '勾选全部已标废',
                    onPressed: () => _selectAllRejected(store),
                    icon: const Icon(Icons.thumb_down_outlined),
                  ),
                IconButton(
                  tooltip: '删除所选',
                  onPressed: _selectedIds.isEmpty
                      ? null
                      : () => _confirmAndDeleteIds(
                            Set<String>.of(_selectedIds),
                          ),
                  icon: Icon(
                    Icons.delete_outline,
                    color: _selectedIds.isEmpty ? null : errorColor,
                  ),
                ),
              ]
            : [
                IconButton(
                  tooltip: '视频逐帧标注',
                  onPressed: busy ? null : _openVideoLabeler,
                  icon: const Icon(Icons.movie_filter_outlined),
                ),
                IconButton(
                  tooltip: '保存标注图',
              onPressed: store == null ||
                      annotatedPhotosForExport(store.records).isEmpty
                  ? null
                  : _exportAnnotatedPhotos,
              icon: const Icon(Icons.save_alt),
            ),
                IconButton(
                  tooltip: '选择删除',
                  onPressed: store == null || store.records.isEmpty || busy
                      ? null
                      : () => setState(() => _selecting = true),
                  icon: const Icon(Icons.checklist),
                ),
                PopupMenuButton<String>(
                  tooltip: '更多功能',
                  icon: const Icon(Icons.more_vert),
                  onSelected: (action) async {
                    switch (action) {
                      case 'footprint':
                        if (store == null || store.records.isEmpty) return;
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => BatchFootprintMapScreen(
                              reviewController: _controller,
                              records: store.records,
                              threshold: _threshold,
                            ),
                          ),
                        );
                        break;
                      case 'poster':
                        if (store == null || store.records.isEmpty) return;
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => BatchSummaryPosterScreen(
                              records: store.records,
                              lifeList: store.lifeList(threshold: _threshold),
                              threshold: _threshold,
                            ),
                          ),
                        );
                        break;
                      case 'region':
                        if (!busy) await _editRegion();
                        break;
                      case 'threshold':
                        await _editThreshold();
                        break;
                      case 'export_csv':
                        if (store != null && store.records.isNotEmpty) {
                          await _exportCsv();
                        }
                        break;
                      case 'clear_all':
                        if (store == null || store.records.isEmpty || busy) {
                          return;
                        }
                        final ok = await showDialog<bool>(
                          context: context,
                          builder: (ctx) => AlertDialog(
                            title: const Text('清空全部批量记录？'),
                            content: const Text('只清除本机批量识别存档，不影响录音会话。'),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(ctx, false),
                                child: const Text('取消'),
                              ),
                              FilledButton(
                                style: FilledButton.styleFrom(
                                  backgroundColor:
                                      Theme.of(ctx).colorScheme.error,
                                  foregroundColor:
                                      Theme.of(ctx).colorScheme.onError,
                                ),
                                onPressed: () => Navigator.pop(ctx, true),
                                child: const Text('清空'),
                              ),
                            ],
                          ),
                        );
                        if (ok == true) {
                          await store.clear();
                          _exitSelection();
                        }
                        break;
                    }
                  },
                  itemBuilder: (_) {
                    final hasRecords = store != null && store.records.isNotEmpty;
                    return [
                      PopupMenuItem(
                        value: 'footprint',
                        enabled: hasRecords,
                        child: const ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.map_outlined),
                          title: Text('观鸟足迹地图'),
                        ),
                      ),
                      PopupMenuItem(
                        value: 'poster',
                        enabled: hasRecords,
                        child: const ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.auto_awesome_outlined),
                          title: Text('生成观鸟总结海报'),
                        ),
                      ),
                      PopupMenuItem(
                        value: 'region',
                        enabled: !busy,
                        child: ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            _regionMode == RegionFilterMode.off
                                ? Icons.public
                                : Icons.travel_explore,
                          ),
                          title: const Text('地区与时空先验'),
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'threshold',
                        child: ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.tune),
                          title: Text('录音置信度门槛'),
                        ),
                      ),
                      PopupMenuItem(
                        value: 'export_csv',
                        enabled: hasRecords,
                        child: const ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.ios_share),
                          title: Text('导出 CSV'),
                        ),
                      ),
                      const PopupMenuDivider(),
                      PopupMenuItem(
                        value: 'clear_all',
                        enabled: hasRecords && !busy,
                        child: ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            Icons.delete_outline,
                            color: hasRecords && !busy ? errorColor : null,
                          ),
                          title: Text(
                            '清空全部记录',
                            style: TextStyle(
                              color: hasRecords && !busy ? errorColor : null,
                            ),
                          ),
                        ),
                      ),
                    ];
                  },
                ),
              ],
      ),
      floatingActionButton: _selecting
          ? null
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                FloatingActionButton.extended(
                  heroTag: 'live_camera',
                  onPressed: busy ? null : _openLiveCamera,
                  icon: const Icon(Icons.camera_alt_outlined),
                  label: const Text('实时取景'),
                ),
                const SizedBox(height: 10),
                FloatingActionButton.extended(
                  heroTag: 'batch_pick',
                  onPressed: busy ? null : _pickAndAnalyze,
                  icon: busy
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.library_add),
                  label: Text(busy ? '识别中…' : '选择照片/录音'),
                ),
              ],
            ),
      body: Column(
        children: [
          if (busy || _controller.phase == BatchIdPhase.error)
            _ProgressBanner(controller: _controller),
          Expanded(
            child: TabBarView(
              controller: _tabs,
              children: [
                _RecordsList(
                  showReview: true,
                  records: store?.records.reversed.toList() ?? const [],
                  threshold: _threshold,
                  initialPriorType: _priorType,
                  initialWeek: _manualWeek,
                  selectionMode: _selecting,
                  selectedIds: _selectedIds,
                  onToggleSelect: _toggleSelected,
                  onLongPressSelect: _enterSelectionWith,
                  onDeleteRecord: _deleteSingleRecord,
                  onAttachLabeledVideo: _controller.attachLabeledVideo,
                  onReanalyzeWithLocation: _reanalyzeWithLocation,
                  reviewController: _controller,
                  onToggleFavorite: _controller.toggleFavorite,
                  onToggleRejected: _controller.toggleRejected,
                  emptyHint:
                      '点右下角选择多张照片、录音或视频，或打开实时取景。\n照片走 OSEA 图像模型，录音走 BirdNET，视频声画联合识别。',
                ),
                _BurstCullingTab(
                  records: store?.records ?? const [],
                  threshold: _threshold,
                  reviewController: _controller,
                  onToggleFavorite: _controller.toggleFavorite,
                  onToggleRejected: _controller.toggleRejected,
                  onDeleteIds: _confirmAndDeleteIds,
                  onDeleteRecord: _deleteSingleRecord,
                ),
                _GroupedList(
                  groups: _speciesGroups(store),
                  threshold: _threshold,
                  initialPriorType: _priorType,
                  initialWeek: _manualWeek,
                  selectionMode: _selecting,
                  selectedIds: _selectedIds,
                  onToggleSelect: _toggleSelected,
                  onLongPressSelect: _enterSelectionWith,
                  onDeleteRecord: _deleteSingleRecord,
                  onAttachLabeledVideo: _controller.attachLabeledVideo,
                  onReanalyzeWithLocation: _reanalyzeWithLocation,
                  reviewController: _controller,
                  onToggleFavorite: _controller.toggleFavorite,
                  onToggleRejected: _controller.toggleRejected,
                  emptyHint: '暂无按物种分组的结果',
                ),
                _GroupedList(
                  groups: _dateGroups(store),
                  threshold: _threshold,
                  initialPriorType: _priorType,
                  initialWeek: _manualWeek,
                  selectionMode: _selecting,
                  selectedIds: _selectedIds,
                  onToggleSelect: _toggleSelected,
                  onLongPressSelect: _enterSelectionWith,
                  onDeleteRecord: _deleteSingleRecord,
                  onAttachLabeledVideo: _controller.attachLabeledVideo,
                  onReanalyzeWithLocation: _reanalyzeWithLocation,
                  reviewController: _controller,
                  onToggleFavorite: _controller.toggleFavorite,
                  onToggleRejected: _controller.toggleRejected,
                  emptyHint: '暂无按日期分组的结果（依赖 EXIF 拍摄时间）',
                ),
                _LifeListView(
                  entries: store?.lifeList(threshold: _threshold) ?? const [],
                ),
                _RecordsList(
                  records:
                      store?.unidentified(_threshold).reversed.toList() ??
                          const [],
                  threshold: _threshold,
                  initialPriorType: _priorType,
                  initialWeek: _manualWeek,
                  selectionMode: _selecting,
                  selectedIds: _selectedIds,
                  onToggleSelect: _toggleSelected,
                  onLongPressSelect: _enterSelectionWith,
                  onDeleteRecord: _deleteSingleRecord,
                  onAttachLabeledVideo: _controller.attachLabeledVideo,
                  onReanalyzeWithLocation: _reanalyzeWithLocation,
                  reviewController: _controller,
                  onToggleFavorite: _controller.toggleFavorite,
                  onToggleRejected: _controller.toggleRejected,
                  emptyHint: '没有未识别的记录',
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Map<String, List<BatchRecord>> _speciesGroups(BatchStore? store) {
    if (store == null) return {};
    final raw = store.groupBySpecies(threshold: _threshold);
    final mapped = <String, List<BatchRecord>>{};
    for (final e in raw.entries) {
      BatchSpeciesHit? top;
      for (final r in e.value) {
        for (final h in r.speciesForGrouping(_threshold)) {
          if (h.scientificName == e.key) {
            top = h;
            break;
          }
        }
        if (top != null) break;
      }
      final label = top == null
          ? e.key
          : (top.commonNameZh.isNotEmpty ? top.commonNameZh : top.commonNameEn) +
              ' · ' +
              e.key;
      mapped[label] = e.value;
    }
    return mapped;
  }

  Map<String, List<BatchRecord>> _dateGroups(BatchStore? store) {
    if (store == null) return {};
    return store.groupByDate();
  }
}

class _ProgressBanner extends StatelessWidget {
  const _ProgressBanner({required this.controller});
  final BatchIdController controller;

  @override
  Widget build(BuildContext context) {
    if (controller.phase == BatchIdPhase.error) {
      return MaterialBanner(
        content: Text(controller.errorMessage ?? '批量识别失败'),
        actions: [
          TextButton(
            onPressed: () => ScaffoldMessenger.of(context).clearMaterialBanners(),
            child: const Text('关闭'),
          ),
        ],
      );
    }
    final total = controller.total == 0 ? 1 : controller.total;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            controller.phase == BatchIdPhase.loading
                ? '正在加载模型…'
                : '正在识别 ${controller.processed}/$total  ${controller.currentName ?? ''}',
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: controller.phase == BatchIdPhase.loading
                ? null
                : controller.processed / total,
          ),
        ],
      ),
    );
  }
}

class _RecordsList extends StatelessWidget {
  final bool showReview;

  const _RecordsList({
    this.showReview = false,
    required this.records,
    required this.emptyHint,
    required this.threshold,
    required this.initialPriorType,
    this.initialWeek,
    this.selectionMode = false,
    this.selectedIds = const {},
    this.onToggleSelect,
    this.onLongPressSelect,
    this.onDeleteRecord,
    this.onAttachLabeledVideo,
    required this.onReanalyzeWithLocation,
    required this.reviewController,
    required this.onToggleFavorite,
    required this.onToggleRejected,
  });
  final List<BatchRecord> records;
  final String emptyHint;
  final double threshold;
  final GeoPriorType initialPriorType;
  final int? initialWeek;
  final bool selectionMode;
  final Set<String> selectedIds;
  final ValueChanged<String>? onToggleSelect;
  final ValueChanged<String>? onLongPressSelect;
  final Future<bool> Function(BatchRecord record)? onDeleteRecord;
  final Future<BatchRecord> Function(
    BatchRecord record, {
    required String labeledVideoPath,
    required String style,
    List<BatchSpeciesHit>? topHits,
    List<BatchDetection>? detections,
    bool? birdDetected,
  })? onAttachLabeledVideo;
  final Future<BatchRecord?> Function(
    BatchRecord record,
    double? lat,
    double? lng,
    int? week,
    GeoPriorType priorType,
    bool clearLocationPrior,
  ) onReanalyzeWithLocation;
  final BatchIdController reviewController;
  final Future<BatchRecord> Function(BatchRecord record) onToggleFavorite;
  final Future<BatchRecord> Function(BatchRecord record) onToggleRejected;

  @override
  Widget build(BuildContext context) {
    if (records.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(emptyHint, textAlign: TextAlign.center),
        ),
      );
    }
    final hasReview = showReview && !selectionMode &&
        records.any((r) => r.kind == BatchMediaKind.photo);
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 150),
      itemCount: records.length + (hasReview ? 1 : 0),
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        if (hasReview && index == 0) {
          return ReviewEntry(controller: reviewController, photos: records);
        }
        final i = hasReview ? index - 1 : index;
        return RecordTile(
          record: records[i],
          threshold: threshold,
          initialPriorType: initialPriorType,
          initialWeek: initialWeek,
          selectionMode: selectionMode,
          selected: selectedIds.contains(records[i].id),
          onToggleSelect: onToggleSelect == null
              ? null
              : () => onToggleSelect!(records[i].id),
          onLongPress: onLongPressSelect == null
              ? null
              : () => onLongPressSelect!(records[i].id),
          onDelete: onDeleteRecord,
          onAttachLabeledVideo: onAttachLabeledVideo,
          onReanalyzeWithLocation: onReanalyzeWithLocation,
          reviewController: reviewController,
          onToggleFavorite: onToggleFavorite,
          onToggleRejected: onToggleRejected,
          compareCandidates: records,
        );
      },
    );
  }
}

class _BurstCullingTab extends StatefulWidget {
  const _BurstCullingTab({
    required this.records,
    required this.threshold,
    required this.reviewController,
    required this.onToggleFavorite,
    required this.onToggleRejected,
    this.onDeleteIds,
    this.onDeleteRecord,
  });

  final List<BatchRecord> records;
  final double threshold;
  final BatchIdController reviewController;
  final Future<BatchRecord> Function(BatchRecord record) onToggleFavorite;
  final Future<BatchRecord> Function(BatchRecord record) onToggleRejected;
  final Future<void> Function(Set<String> ids)? onDeleteIds;
  final Future<bool> Function(BatchRecord record)? onDeleteRecord;

  @override
  State<_BurstCullingTab> createState() => _BurstCullingTabState();
}

class _BurstCullingTabState extends State<_BurstCullingTab> {
  bool _hideRejected = false;

  @override
  Widget build(BuildContext context) {
    final groups = groupBurstPhotos(widget.records);
    if (groups.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            '暂无可分组的连拍照片。\n导入 5 秒内连续拍摄的同鸟种照片后，会自动按清晰度/曝光/构图评分并推荐保留最佳张。',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    final rejectedIds = <String>{
      for (final g in groups)
        for (final r in g.records)
          if (r.isRejected) r.id,
    };
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 150),
      children: [
        SwitchListTile(
          title: const Text('隐藏已标废照片'),
          value: _hideRejected,
          onChanged: (v) => setState(() => _hideRejected = v),
        ),
        if (rejectedIds.isNotEmpty && widget.onDeleteIds != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(context).colorScheme.error,
                ),
                onPressed: () => widget.onDeleteIds!(rejectedIds),
                icon: const Icon(Icons.delete_outline, size: 18),
                label: Text('删除全部已标废 (${rejectedIds.length})'),
              ),
            ),
          ),
        for (final g in groups)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${g.displayName} · 连拍 ${g.records.length} 张',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                      if (g.records.length >= 2)
                        TextButton.icon(
                          onPressed: () {
                            final ranked = List<BatchRecord>.of(g.records)
                              ..sort((a, b) =>
                                  (b.effectiveQualityScore ?? 0)
                                      .compareTo(a.effectiveQualityScore ?? 0));
                            Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) => BatchCompareScreen(
                                  first: ranked[0],
                                  second: ranked[1],
                                  onToggleFavorite: widget.onToggleFavorite,
                                  onToggleRejected: widget.onToggleRejected,
                                ),
                              ),
                            );
                          },
                          icon: const Icon(Icons.compare, size: 18),
                          label: const Text('对比前2张'),
                        ),
                    ],
                  ),
                  for (final r in g.records)
                    if (!_hideRejected || !r.isRejected)
                      ListTile(
                        dense: true,
                        leading: Icon(
                          r.id == g.recommendedId
                              ? Icons.workspace_premium
                              : Icons.photo_outlined,
                          color: r.id == g.recommendedId ? Colors.amber : null,
                        ),
                        title: Text(
                          '${r.sourceName}'
                          '${r.id == g.recommendedId ? ' · 推荐保留' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '画质 ${(r.effectiveQualityScore ?? 0).toStringAsFixed(0)}'
                          '${r.top!.isManual ? '' : ' · 置信 ${(r.top!.confidence * 100).toStringAsFixed(0)}%'}'
                          '${r.isFavorite ? ' · 已精选' : ''}'
                          '${r.isRejected ? ' · 已标废' : ''}',
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              icon: Icon(
                                r.isFavorite ? Icons.star : Icons.star_border,
                                color: r.isFavorite ? Colors.amber : null,
                                size: 20,
                              ),
                              onPressed: () => widget.onToggleFavorite(r),
                            ),
                            IconButton(
                              tooltip: r.isRejected ? '恢复' : '标废',
                              icon: Icon(
                                r.isRejected
                                    ? Icons.thumb_down
                                    : Icons.thumb_down_outlined,
                                color: r.isRejected ? Colors.redAccent : null,
                                size: 20,
                              ),
                              onPressed: () => widget.onToggleRejected(r),
                            ),
                          ],
                        ),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => BatchDetailScreen(
                              record: r,
                              threshold: widget.threshold,
                              reviewController: widget.reviewController,
                              onToggleFavorite: widget.onToggleFavorite,
                              onToggleRejected: widget.onToggleRejected,
                              onDelete: widget.onDeleteRecord,
                              compareCandidates: g.records,
                            ),
                          ),
                        ),
                      ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _GroupedList extends StatelessWidget {
  const _GroupedList({
    required this.groups,
    required this.emptyHint,
    required this.threshold,
    required this.initialPriorType,
    this.initialWeek,
    this.selectionMode = false,
    this.selectedIds = const {},
    this.onToggleSelect,
    this.onLongPressSelect,
    this.onDeleteRecord,
    this.onAttachLabeledVideo,
    required this.onReanalyzeWithLocation,
    required this.reviewController,
    required this.onToggleFavorite,
    required this.onToggleRejected,
  });
  final Map<String, List<BatchRecord>> groups;
  final String emptyHint;
  final double threshold;
  final GeoPriorType initialPriorType;
  final int? initialWeek;
  final bool selectionMode;
  final Set<String> selectedIds;
  final ValueChanged<String>? onToggleSelect;
  final ValueChanged<String>? onLongPressSelect;
  final Future<bool> Function(BatchRecord record)? onDeleteRecord;
  final Future<BatchRecord> Function(
    BatchRecord record, {
    required String labeledVideoPath,
    required String style,
    List<BatchSpeciesHit>? topHits,
    List<BatchDetection>? detections,
    bool? birdDetected,
  })? onAttachLabeledVideo;
  final Future<BatchRecord?> Function(
    BatchRecord record,
    double? lat,
    double? lng,
    int? week,
    GeoPriorType priorType,
    bool clearLocationPrior,
  ) onReanalyzeWithLocation;
  final BatchIdController reviewController;
  final Future<BatchRecord> Function(BatchRecord record) onToggleFavorite;
  final Future<BatchRecord> Function(BatchRecord record) onToggleRejected;

  @override
  Widget build(BuildContext context) {
    if (groups.isEmpty) {
      return Center(child: Text(emptyHint));
    }
    final keys = groups.keys.toList();
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 150),
      itemCount: keys.length,
      itemBuilder: (context, i) {
        final key = keys[i];
        final items = groups[key]!;
        return Card(
          child: ExpansionTile(
            title: Text('$key（${items.length}）'),
            children: items
                .map((r) => RecordTile(
                      record: r,
                      threshold: threshold,
                      initialPriorType: initialPriorType,
                      initialWeek: initialWeek,
                      selectionMode: selectionMode,
                      selected: selectedIds.contains(r.id),
                      onToggleSelect: onToggleSelect == null
                          ? null
                          : () => onToggleSelect!(r.id),
                      onLongPress: onLongPressSelect == null
                          ? null
                          : () => onLongPressSelect!(r.id),
                      onDelete: onDeleteRecord,
                      onAttachLabeledVideo: onAttachLabeledVideo,
                      onReanalyzeWithLocation: onReanalyzeWithLocation,
                      reviewController: reviewController,
                      onToggleFavorite: onToggleFavorite,
                      onToggleRejected: onToggleRejected,
                      compareCandidates: items,
                    ))
                .toList(),
          ),
        );
      },
    );
  }
}

class _LifeListView extends StatelessWidget {
  const _LifeListView({required this.entries});
  final List<LifeListEntry> entries;

  @override
  Widget build(BuildContext context) {
    if (entries.isEmpty) {
      return const Center(child: Text('名录为空'));
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 150),
      itemCount: entries.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (context, i) {
        final e = entries[i];
        return ListTile(
          title: Text(e.displayName),
          subtitle: Text(
            '${e.scientificName}\n首次 ${e.firstSeen} · 最近 ${e.lastSeen}',
          ),
          isThreeLine: true,
          trailing: Text(
            e.bestConfidence == 0
                ? '${e.count}×'
                : '${e.count}×\n${(e.bestConfidence * 100).toStringAsFixed(0)}%',
          ),
        );
      },
    );
  }
}

/// One record row. Below-threshold or undetected records are titled 未识别;
/// the model's guess is only shown as a low-confidence candidate.
class RecordTile extends ConsumerWidget {
  const RecordTile({
    super.key,
    required this.record,
    required this.threshold,
    this.initialPriorType = GeoPriorType.spatiotemporal,
    this.initialWeek,
    this.onReanalyzeWithLocation,
    this.reviewController,
    this.onToggleFavorite,
    this.onToggleRejected,
    this.onDelete,
    this.onAttachLabeledVideo,
    this.selectionMode = false,
    this.selected = false,
    this.onToggleSelect,
    this.onLongPress,
    this.compareCandidates = const [],
  });
  final BatchRecord record;
  final double threshold;
  final GeoPriorType initialPriorType;
  final int? initialWeek;
  final Future<BatchRecord?> Function(
    BatchRecord record,
    double? lat,
    double? lng,
    int? week,
    GeoPriorType priorType,
    bool clearLocationPrior,
  )? onReanalyzeWithLocation;
  final BatchIdController? reviewController;
  final Future<BatchRecord> Function(BatchRecord record)? onToggleFavorite;
  final Future<BatchRecord> Function(BatchRecord record)? onToggleRejected;
  final Future<bool> Function(BatchRecord record)? onDelete;
  final Future<BatchRecord> Function(
    BatchRecord record, {
    required String labeledVideoPath,
    required String style,
    List<BatchSpeciesHit>? topHits,
    List<BatchDetection>? detections,
    bool? birdDetected,
  })? onAttachLabeledVideo;
  final bool selectionMode;
  final bool selected;
  final VoidCallback? onToggleSelect;
  final VoidCallback? onLongPress;
  final List<BatchRecord> compareCandidates;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final l = AppLocalizations.of(context);
    final showReviewStatus = record.kind == BatchMediaKind.photo &&
        (record.reviewStatus != PhotoReviewStatus.pending ||
            record.hasUncertainPhotoCandidate(threshold));
    final reason = record.unidentifiedReason(threshold);
    final top = record.displayHit(threshold);
    final kindIcon = switch (record.kind) {
      BatchMediaKind.photo => Icons.photo_outlined,
      BatchMediaKind.audio => Icons.audiotrack_outlined,
      BatchMediaKind.video => Icons.movie_outlined,
    };
    final q = record.effectiveQualityScore;
    final species = record.speciesForGrouping(threshold);
    final title = reason != null
        ? '未识别（${reason.labelZh}）'
        : species.length > 1
            ? species.map((h) => h.displayName).join('、')
            : (top?.displayName ?? '无结果');
    return Card(
      color: selectionMode && selected
          ? theme.colorScheme.primaryContainer.withValues(alpha: 0.35)
          : null,
      child: ListTile(
        leading: selectionMode
            ? Checkbox(
                value: selected,
                onChanged: (_) => onToggleSelect?.call(),
              )
            : Icon(kindIcon,
                color: reason != null ? theme.colorScheme.outline : null),
        title: Text(
          '$title${record.isFavorite ? ' ★' : ''}${record.isRejected ? ' [废]' : ''}',
        ),
        subtitle: Text(
          [
            if (showReviewStatus && l != null) reviewLabel(l, record.reviewStatus),
            record.sourceName,
            if (record.hasTimedVideoHits)
              top?.seenAtMs != null
                  ? AppLocalizations.of(context)!.batchVisualCandidate
                  : AppLocalizations.of(context)!.batchAudioCandidate,
            if (reason != null && top != null)
              '低置信度候选：${top.displayName} ${(top.confidence * 100).toStringAsFixed(1)}%',
            if (reason == null && top != null) top.scientificName,
            if (reason == null && top != null && !top.isManual)
              '置信度 ${(top.confidence * 100).toStringAsFixed(1)}%',
            if (q != null) '画质 ${q.toStringAsFixed(0)}',
            if (record.kind == BatchMediaKind.photo &&
                record.detections.length > 1)
              '检测到 ${record.detections.length} 只鸟',
            if (record.captureTime != null) '拍摄 ${record.captureTime}',
            if (record.latitude != null && record.longitude != null)
              'GPS ${record.latitude!.toStringAsFixed(5)}, ${record.longitude!.toStringAsFixed(5)}',
            if (record.hasLabeledVideo) '已生成带标注视频',
            if (record.error != null) record.error!,
          ].join('\n'),
        ),
        isThreeLine: true,
        onLongPress: canExportAnnotatedPhoto(record)
            ? () => promptSaveAnnotatedPhoto(
                  context,
                  record: record,
                  style: ref.read(detectionLabelStyleProvider),
                )
            : null,
        onTap: selectionMode
            ? onToggleSelect
            : () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => BatchDetailScreen(
                      record: record,
                      threshold: threshold,
                      initialPriorType: initialPriorType,
                      initialWeek: initialWeek,
                      onReanalyzeWithLocation: onReanalyzeWithLocation,
                      reviewController: reviewController,
                      onToggleFavorite: onToggleFavorite,
                      onToggleRejected: onToggleRejected,
                      onDelete: onDelete,
                      onAttachLabeledVideo: onAttachLabeledVideo,
                      compareCandidates: compareCandidates,
                    ),
                  ),
                ),
        trailing: top == null
            ? null
            : Text(
                reason != null
                    ? '未识别'
                    : top.isManual
                    ? AppLocalizations.of(context)!.detectionSourceManual
                    : '${(top.confidence * 100).toStringAsFixed(0)}%',
                style: theme.textTheme.titleMedium,
              ),
      ),
    );
  }
}
