import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import '../../shared/providers/detection_label_style_provider.dart';
import '../../shared/services/media_save_service.dart';
import '../../shared/widgets/in_app_video_player.dart';
import '../explore/widgets/species_info_overlay.dart';
import '../history/services/share_file_params.dart';
import 'region_distribution.dart';
import 'video_frame_extractor.dart';
import 'video_frame_labeler.dart';

/// Imports a local video (or opens an existing batch video record), runs
/// per-frame bird detection + annotation burning, plays back both the labeled
/// and original versions in-app, and exports/saves the labeled `.mp4`.
class VideoLabelScreen extends ConsumerStatefulWidget {
  const VideoLabelScreen({
    super.key,
    this.initialVideoPath,
    this.initialLabeledPath,
    this.initialTitle,
    this.regionLat,
    this.regionLng,
    this.priorType = GeoPriorType.spatiotemporal,
    this.manualWeek,
    this.onCompleted,
  });

  final String? initialVideoPath;
  final String? initialLabeledPath;
  final String? initialTitle;
  final double? regionLat;
  final double? regionLng;
  final GeoPriorType priorType;
  final int? manualWeek;
  final Future<void> Function(VideoAnnotateResult result)? onCompleted;

  @override
  ConsumerState<VideoLabelScreen> createState() => _VideoLabelScreenState();
}

class _VideoLabelScreenState extends ConsumerState<VideoLabelScreen> {
  String? _inputPath;
  String? _labeledPath;
  VideoMetadataInfo? _info;
  VideoAnnotateResult? _result;

  late DetectionLabelStyle _style;
  VideoAnnotateDensity _density = VideoAnnotateDensity.everyFrame;
  VideoClassifyQuality _quality = VideoClassifyQuality.tracked;

  bool _running = false;
  bool _cancelled = false;
  bool _saving = false;
  bool _showLabeled = true;
  VideoAnnotateProgress? _progress;
  String? _error;

  @override
  void initState() {
    super.initState();
    _style = ref.read(detectionLabelStyleProvider);
    _inputPath = widget.initialVideoPath;
    if (widget.initialLabeledPath != null &&
        widget.initialLabeledPath!.isNotEmpty &&
        File(widget.initialLabeledPath!).existsSync()) {
      _labeledPath = widget.initialLabeledPath;
      _showLabeled = true;
    } else {
      _showLabeled = false;
    }
    if (_inputPath != null && _inputPath!.isNotEmpty) {
      unawaited(_loadInfo(_inputPath!));
    }
  }

  Future<void> _loadInfo(String path) async {
    final info = await VideoFrameExtractor.getVideoInfo(path);
    if (!mounted) return;
    setState(() => _info = info);
  }

  Future<void> _pickVideo() async {
    if (_running) return;
    final picked = await FilePicker.pickFiles(
      allowMultiple: false,
      type: FileType.custom,
      allowedExtensions: const ['mp4', 'mov'],
    );
    final path = picked?.files.firstOrNull?.path;
    if (path == null || path.isEmpty) return;
    setState(() {
      _inputPath = path;
      _labeledPath = null;
      _result = null;
      _showLabeled = false;
      _error = null;
    });
    await _loadInfo(path);
  }

  Future<void> _startAnnotation() async {
    final input = _inputPath;
    if (input == null || input.isEmpty || _running) return;
    setState(() {
      _running = true;
      _cancelled = false;
      _error = null;
      _progress = const VideoAnnotateProgress(
        stage: VideoAnnotateStage.decoding,
        progress: 0.0,
      );
    });
    try {
      final res = await VideoFrameLabeler.annotateVideo(
        inputPath: input,
        style: _style,
        density: _density,
        quality: _quality,
        regionLat: widget.regionLat,
        regionLng: widget.regionLng,
        priorType: widget.priorType,
        manualWeek: widget.manualWeek,
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
        isCancelled: () => _cancelled,
      );
      if (widget.onCompleted != null) {
        await widget.onCompleted!(res);
      }
      if (!mounted) return;
      setState(() {
        _result = res;
        _labeledPath = res.outputPath;
        _showLabeled = true;
        _running = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '逐帧标注完成：共 ${res.annotatedFrames} 帧，检出 ${res.detectedFrames} 帧',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _running = false;
        _error = _cancelled ? '已取消标注' : '标注失败：$e';
      });
    }
  }

  void _cancel() {
    if (!_running) return;
    setState(() => _cancelled = true);
    unawaited(VideoFrameExtractor.cancelDecode());
  }

  Future<void> _saveLabeledToGallery() async {
    final path = _labeledPath;
    if (path == null || !File(path).existsSync() || _saving) return;
    setState(() => _saving = true);
    try {
      final saved = await MediaSaveService.saveFile(
        path,
        fileName: p.basename(path),
        mimeType: 'video/mp4',
        subfolder: 'BITS',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('带标注视频已保存到 $saved')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _shareLabeled() async {
    final path = _labeledPath;
    if (path == null || !File(path).existsSync()) return;
    await SharePlus.instance.share(shareParamsForFile(path));
  }

  String _stageText(VideoAnnotateProgress p) {
    final pct = (p.progress * 100).round().clamp(0, 100);
    return switch (p.stage) {
      VideoAnnotateStage.decoding => '1/3 正在顺序解码视频帧… $pct%',
      VideoAnnotateStage.detecting =>
        '2/3 正在逐帧识鸟 ${p.processedFrames}/${p.totalFrames}'
            '${p.latestSpecies == null ? '' : ' · ${p.latestSpecies}'}',
      VideoAnnotateStage.burning => '3/3 正在合成带标注视频（保留原音轨）… $pct%',
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final input = _inputPath;
    final hasLabeled = _labeledPath != null && File(_labeledPath!).existsSync();
    final activePath = (_showLabeled && hasLabeled) ? _labeledPath : input;
    final info = _info;
    final estStride = info == null
        ? 1
        : VideoLabelHelper.computeFrameStride(
            sourceFps: info.fps,
            density: _density,
            durationMs: info.durationMs,
          );
    final estAnnotated = info == null
        ? 0
        : (info.estimatedFrameCount / estStride).ceil().clamp(0, 1500);

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.initialTitle ?? '视频逐帧标注'),
        actions: [
          if (hasLabeled) ...[
            IconButton(
              tooltip: '保存带标注视频到相册',
              onPressed: _saving ? null : _saveLabeledToGallery,
              icon: _saving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.download_outlined),
            ),
            IconButton(
              tooltip: '导出 / 分享带标注视频 (.mp4)',
              onPressed: _shareLabeled,
              icon: const Icon(Icons.share_outlined),
            ),
          ],
          if (!_running && input != null)
            IconButton(
              tooltip: '更换视频',
              onPressed: _pickVideo,
              icon: const Icon(Icons.folder_open_outlined),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(14),
        children: [
          if (activePath == null)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  children: [
                    Icon(
                      Icons.movie_filter_outlined,
                      size: 48,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      '导入本地观鸟视频（.mp4 / .mov），逐帧自动框选识别并生成可播放、可保存、可导出的带标注视频。',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      onPressed: _pickVideo,
                      icon: const Icon(Icons.video_library_outlined),
                      label: const Text('选择视频文件'),
                    ),
                  ],
                ),
              ),
            )
          else ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: InlineVideoPlayer(
                videoPath: activePath,
                title: _showLabeled && hasLabeled
                    ? '带标注 · ${p.basename(activePath)}'
                    : p.basename(activePath),
                maxHeight: 340,
              ),
            ),
            if (hasLabeled)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  alignment: WrapAlignment.center,
                  children: [
                    ChoiceChip(
                      label: const Text('带标注视频'),
                      selected: _showLabeled,
                      onSelected: (_) => setState(() => _showLabeled = true),
                    ),
                    ChoiceChip(
                      label: const Text('原视频'),
                      selected: !_showLabeled,
                      onSelected: (_) => setState(() => _showLabeled = false),
                    ),
                  ],
                ),
              ),
            if (hasLabeled)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _saving ? null : _saveLabeledToGallery,
                        icon: const Icon(Icons.download_outlined),
                        label: const Text('保存到相册'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _shareLabeled,
                        icon: const Icon(Icons.share_outlined),
                        label: const Text('导出 / 分享'),
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      p.basename(input ?? activePath),
                      style: theme.textTheme.titleSmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (info != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        '${info.width}×${info.height} · ${info.fps.toStringAsFixed(0)}fps · '
                        '${(info.durationMs / 1000).toStringAsFixed(1)}秒 · '
                        '预计标注约 $estAnnotated 帧',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (_result != null && _result!.topHits.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text('检出鸟种', style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final h in _result!.topHits)
                    ActionChip(
                      label: Text(
                        '${h.displayName} ${(h.confidence * 100).toStringAsFixed(0)}%',
                      ),
                      onPressed: () => SpeciesInfoOverlay.show(
                        context,
                        ref,
                        scientificName: h.scientificName,
                        commonName: h.displayName,
                      ),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('标注样式', style: theme.textTheme.labelLarge),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      children: [
                        ChoiceChip(
                          label: const Text('常规框 + 标签'),
                          selected: _style == DetectionLabelStyle.regular,
                          onSelected: _running
                              ? null
                              : (_) => setState(
                                    () => _style = DetectionLabelStyle.regular,
                                  ),
                        ),
                        ChoiceChip(
                          label: const Text('雷霆大字'),
                          selected: _style == DetectionLabelStyle.endfield,
                          onSelected: _running
                              ? null
                              : (_) => setState(
                                    () => _style = DetectionLabelStyle.endfield,
                                  ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text('抽帧密度', style: theme.textTheme.labelLarge),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final d in VideoAnnotateDensity.values)
                          ChoiceChip(
                            label: Text(d.labelZh),
                            selected: _density == d,
                            onSelected: _running
                                ? null
                                : (_) => setState(() => _density = d),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text('识别策略', style: theme.textTheme.labelLarge),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final q in VideoClassifyQuality.values)
                          ChoiceChip(
                            label: Text(q.labelZh),
                            selected: _quality == q,
                            onSelected: _running
                                ? null
                                : (_) => setState(() => _quality = q),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  _error!,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
            if (_running && _progress != null) ...[
              const SizedBox(height: 14),
              Text(_stageText(_progress!)),
              const SizedBox(height: 8),
              LinearProgressIndicator(value: _progress!.progress),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: _cancel,
                  icon: const Icon(Icons.stop_circle_outlined),
                  label: const Text('取消'),
                ),
              ),
            ] else ...[
              const SizedBox(height: 14),
              FilledButton.icon(
                onPressed: _startAnnotation,
                icon: const Icon(Icons.movie_filter_outlined),
                label: Text(hasLabeled ? '重新逐帧标注' : '开始逐帧标注'),
              ),
            ],
          ],
        ],
      ),
    );
  }
}
