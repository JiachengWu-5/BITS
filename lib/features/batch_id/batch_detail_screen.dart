import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../l10n/app_localizations.dart';
import '../../shared/providers/detection_label_style_provider.dart';
import '../../shared/services/media_save_service.dart';
import '../../shared/utils/app_icons.dart';
import '../../shared/widgets/detection_label_style_toggle.dart';
import '../../shared/widgets/in_app_video_player.dart';
import 'annotated_photo_export.dart';
import 'annotated_photo_fullscreen.dart';
import 'batch_location_dialog.dart';
import '../explore/widgets/species_info_overlay.dart';
import '../history/services/share_file_params.dart';
import '../recording/audio_decoder.dart';
import '../recording/native_audio_decoder.dart';
import '../recording/native_mp3_encoder.dart';
import '../recording/wav_writer.dart';
import 'batch_compare_screen.dart';
import 'batch_id_controller.dart';
import 'batch_record.dart';
import 'photo_review_library.dart';
import 'batch_scan.dart';
import 'photo_with_boxes.dart';
import 'region_distribution.dart';
import 'video_label_screen.dart';

import 'detection_box_painter.dart';
export 'detection_box_painter.dart';
export 'photo_with_boxes.dart';

class BatchDetailScreen extends ConsumerStatefulWidget {
  const BatchDetailScreen({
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
  )?
  onReanalyzeWithLocation;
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
  final List<BatchRecord> compareCandidates;

  @override
  ConsumerState<BatchDetailScreen> createState() => _BatchDetailScreenState();
}

class _BatchDetailScreenState extends ConsumerState<BatchDetailScreen> {
  late BatchRecord _record = widget.record;
  final _inlinePlayer = GlobalKey<InlineVideoPlayerState>();

  Future<void> _playEvidence(int ms) async {
    await _inlinePlayer.currentState?.pauseForReview();
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => FullScreenVideoPlayerScreen(
          videoPath: _record.sourcePath,
          title: _record.sourceName,
          initialPosition: Duration(milliseconds: ms),
        ),
      ),
    );
  }

  bool _reanalyzing = false;
  bool _exporting = false;

  Future<void> _exportAnnotatedPhoto() async {
    if (_exporting || !canExportAnnotatedPhoto(_record)) return;
    final choice = await showAnnotatedPhotoExportDialog(context);
    if (choice == null || !mounted) return;
    setState(() => _exporting = true);
    try {
      final saved = await exportAnnotatedPhoto(
        record: _record,
        style: ref.read(detectionLabelStyleProvider),
        showConfidence: choice.showConfidence,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已保存到本机：${saved.location}')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('保存失败：$e')));
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }
  bool _exportingMedia = false;
  bool _showLabeledVideo = true;

  Future<void> _saveVideoFile(String videoPath) async {
    if (_exportingMedia || videoPath.isEmpty) return;
    setState(() => _exportingMedia = true);
    try {
      final saved = await MediaSaveService.saveFile(
        videoPath,
        fileName: p.basename(videoPath),
        mimeType: mimeTypeForSharedPath(videoPath),
        subfolder: 'BITS',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存到 $saved')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _exportingMedia = false);
    }
  }

  Future<void> _openVideoLabeler() async {
    final r = _record;
    if (r.sourcePath.isEmpty || !File(r.sourcePath).existsSync()) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => VideoLabelScreen(
          initialVideoPath: r.sourcePath,
          initialLabeledPath: r.labeledVideoPath,
          initialTitle: r.sourceName,
          regionLat: r.regionLatitude ?? r.latitude,
          regionLng: r.regionLongitude ?? r.longitude,
          priorType: widget.initialPriorType,
          manualWeek: widget.initialWeek,
          onCompleted: (res) async {
            if (widget.onAttachLabeledVideo != null) {
              final updated = await widget.onAttachLabeledVideo!(
                _record,
                labeledVideoPath: res.outputPath,
                style: res.style.name,
                topHits: res.topHits.isNotEmpty ? res.topHits : null,
                detections:
                    res.bestDetections.isNotEmpty ? res.bestDetections : null,
                birdDetected: res.detectedFrames > 0 ? true : null,
              );
              if (mounted) {
                setState(() {
                  _record = updated;
                  _showLabeledVideo = true;
                });
              }
            } else if (mounted) {
              setState(() {
                _record = _record.copyWith(
                  labeledVideoPath: res.outputPath,
                  labeledVideoStyle: res.style.name,
                );
                _showLabeledVideo = true;
              });
            }
          },
        ),
      ),
    );
  }

  Future<void> _saveCurrentFile() async {
    if (_exportingMedia || _record.sourcePath.isEmpty) return;
    setState(() => _exportingMedia = true);
    try {
      final saved = await MediaSaveService.saveFile(
        _record.sourcePath,
        fileName: _record.sourceName,
        mimeType: mimeTypeForSharedPath(_record.sourcePath),
        subfolder: 'BITS',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存到 $saved')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _exportingMedia = false);
    }
  }

  Future<void> _shareAudioAsMp3() async {
    if (_exportingMedia || _record.sourcePath.isEmpty) return;
    setState(() => _exportingMedia = true);
    File? tmpWav;
    try {
      final srcPath = _record.sourcePath;
      final ext = p.extension(srcPath).toLowerCase();
      if (ext == '.mp3') {
        await SharePlus.instance.share(shareParamsForFile(srcPath));
        return;
      }
      final tmp = await getTemporaryDirectory();
      final outDir = Directory(p.join(tmp.path, 'shared_mp3'));
      if (!outDir.existsSync()) outDir.createSync(recursive: true);
      final base = p.basenameWithoutExtension(_record.sourceName);
      final mp3Path = p.join(outDir.path, '$base.mp3');
      var wavPath = srcPath;
      if (ext != '.wav') {
        final decoded = await AudioDecoder.canDecodeDart(srcPath)
            ? await AudioDecoder.decodeFile(srcPath)
            : await NativeAudioDecoder.decodeRange(
                srcPath,
                startSample: 0,
                count: 32000 * 600,
              );
        if (decoded.totalSamples == 0) {
          throw StateError('无法解码音频轨道');
        }
        tmpWav = File(p.join(outDir.path, '${base}_src.wav'));
        await WavWriter.writePcm16File(
          filePath: tmpWav.path,
          samples: decoded.samples,
          sampleRate: decoded.sampleRate,
        );
        wavPath = tmpWav.path;
      }
      final ok = await NativeMp3Encoder.encodeWavToMp3(
        wavPath: wavPath,
        mp3Path: mp3Path,
      );
      if (!ok) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('MP3 编码不可用，已按原格式分享')),
          );
        }
        await SharePlus.instance.share(shareParamsForFile(srcPath));
        return;
      }
      await SharePlus.instance.share(shareParamsForFile(mp3Path));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('导出 MP3 失败：$e')),
      );
    } finally {
      if (tmpWav != null) {
        try {
          if (await tmpWav.exists()) await tmpWav.delete();
        } catch (_) {}
      }
      if (mounted) setState(() => _exportingMedia = false);
    }
  }

  Future<void> _toggleFav() async {
    final cb = widget.onToggleFavorite;
    if (cb == null) return;
    final updated = await cb(_record);
    if (mounted) setState(() => _record = updated);
  }

  Future<void> _toggleRej() async {
    final cb = widget.onToggleRejected;
    if (cb == null) return;
    final updated = await cb(_record);
    if (mounted) setState(() => _record = updated);
  }

  Future<void> _confirmDeleteRecord() async {
    final cb = widget.onDelete;
    if (cb == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除此条识别记录？'),
        content: const Text('只清除本机批量识别存档，不删除手机原文件。'),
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
    final removed = await cb(_record);
    if (removed && mounted) {
      Navigator.of(context).pop();
    }
  }

  void _openFullScreen() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _FullScreenPhotoViewer(
          record: _record,
          onSave: _saveCurrentFile,
          onToggleFavorite:
              widget.onToggleFavorite == null ? null : _toggleFav,
          onToggleRejected:
              widget.onToggleRejected == null ? null : _toggleRej,
        ),
      ),
    );
  }

  void _openCompare() {
    BatchRecord? other;
    for (final c in widget.compareCandidates) {
      if (c.id != _record.id && c.kind == BatchMediaKind.photo) {
        other = c;
        break;
      }
    }
    if (other == null) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => BatchCompareScreen(
          first: _record,
          second: other!,
          onToggleFavorite: widget.onToggleFavorite,
          onToggleRejected: widget.onToggleRejected,
        ),
      ),
    );
  }

  Future<void> _pickLocationAndReanalyze() async {
    final cb = widget.onReanalyzeWithLocation;
    if (cb == null || _reanalyzing) return;
    final action = await showBatchLocationDialog(
      context,
      initialLat:
          (_record.regionLatitude ?? _record.latitude)?.toStringAsFixed(4) ??
          '',
      initialLng:
          (_record.regionLongitude ?? _record.longitude)?.toStringAsFixed(4) ??
          '',
      initialWeek: widget.initialWeek?.toString() ?? '',
      initialPriorType: widget.initialPriorType,
    );
    if (action == null || !mounted) return;

    setState(() => _reanalyzing = true);
    try {
      final updated = await cb(
        _record,
        action.lat,
        action.lng,
        action.week,
        action.type,
        action.clear,
      );
      if (updated != null && mounted) {
        setState(() => _record = updated);
      }
    } finally {
      if (mounted) setState(() => _reanalyzing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = _record;
    final threshold = widget.threshold;
    final reason = r.unidentifiedReason(threshold);
    final hit = r.displayHit(threshold);
    final file = File(r.sourcePath);
    final isPhoto = r.kind == BatchMediaKind.photo;
    final isVideo = r.kind == BatchMediaKind.video;
    final isCandidate = r.hasTimedVideoHits;
    final canReview = isVideo && r.sourcePath.isNotEmpty && file.existsSync();
    final l10n = AppLocalizations.of(context);
    final thrPct = (threshold * 100).toStringAsFixed(0);
    final hitPct = hit == null ? '' : (hit.confidence * 100).toStringAsFixed(1);
    final canPickLocation =
        r.sourcePath.isNotEmpty &&
        file.existsSync() &&
        widget.onReanalyzeWithLocation != null;
    final priorSummary = r.regionFilterApplied
        ? '先验：${r.regionLabel ?? '已启用'}'
        : '先验：无（未加位置先验）';
    final hasOtherCompare = isPhoto &&
        widget.compareCandidates.any(
          (c) => c.id != r.id && c.kind == BatchMediaKind.photo,
        );
    final primaryDet = r.detections.isEmpty ? null : r.detections.first;
    final q = r.effectiveQualityScore;
    return Scaffold(
      appBar: AppBar(
        title: Text(r.sourceName, overflow: TextOverflow.ellipsis),
        actions: [
          if (isPhoto) const DetectionLabelStyleToggleButton(),
          if (r.sourcePath.isNotEmpty && file.existsSync())
            IconButton(
              tooltip: '保存到本地',
              onPressed: _exportingMedia ? null : _saveCurrentFile,
              icon: _exportingMedia
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.download_outlined),
            ),
          if (widget.onToggleFavorite != null ||
              widget.onToggleRejected != null ||
              canPickLocation ||
              widget.onDelete != null)
            PopupMenuButton<String>(
              tooltip: '更多操作',
              icon: const Icon(Icons.more_vert),
              onSelected: (action) async {
                switch (action) {
                  case 'favorite':
                    await _toggleFav();
                    break;
                  case 'rejected':
                    await _toggleRej();
                    break;
                  case 'location':
                    if (!_reanalyzing) await _pickLocationAndReanalyze();
                    break;
                  case 'delete':
                    await _confirmDeleteRecord();
                    break;
                }
              },
              itemBuilder: (_) {
                final errorColor = Theme.of(context).colorScheme.error;
                return [
                  if (widget.onToggleFavorite != null)
                    PopupMenuItem(
                      value: 'favorite',
                      child: ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          r.isFavorite ? Icons.star : Icons.star_border,
                          color: r.isFavorite ? Colors.amber : null,
                        ),
                        title: Text(r.isFavorite ? '取消精选' : '标记精选'),
                      ),
                    ),
                  if (widget.onToggleRejected != null)
                    PopupMenuItem(
                      value: 'rejected',
                      child: ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          r.isRejected
                              ? Icons.thumb_down
                              : Icons.thumb_down_outlined,
                          color: r.isRejected ? Colors.redAccent : null,
                        ),
                        title: Text(r.isRejected ? '恢复' : '标记废片'),
                      ),
                    ),
                  if (canPickLocation)
                    PopupMenuItem(
                      value: 'location',
                      enabled: !_reanalyzing,
                      child: const ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.edit_location_alt_outlined),
                        title: Text('设置地点/周数重识别'),
                      ),
                    ),
                  if (widget.onDelete != null) ...[
                    const PopupMenuDivider(),
                    PopupMenuItem(
                      value: 'delete',
                      child: ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.delete_outline, color: errorColor),
                        title: Text(
                          '删除此记录',
                          style: TextStyle(color: errorColor),
                        ),
                      ),
                    ),
                  ],
                ];
              },
            ),
          if (canExportAnnotatedPhoto(r))
            IconButton(
              tooltip: '保存标注图',
              onPressed: _exporting ? null : _exportAnnotatedPhoto,
              icon: _exporting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save_alt),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          if (isPhoto)
            AspectRatio(
              aspectRatio: 4 / 3,
              child: Container(
                color: Colors.black,
                child: r.sourcePath.isNotEmpty && file.existsSync()
                    ? GestureDetector(
                        key: const Key('batch-detail-annotated-photo'),
                        onTap: () => openAnnotatedPhotoFullscreen(
                          context,
                          record: r,
                          threshold: 0.0,
                        ),
                        onLongPress: canExportAnnotatedPhoto(r)
                            ? () => promptSaveAnnotatedPhoto(
                                context,
                                record: r,
                                style: ref.read(detectionLabelStyleProvider),
                              )
                            : null,
                        child: PhotoWithBoxes(
                          path: r.sourcePath,
                          detections: r.detections,
                          // Photos: no confidence cutoff in the combined pipeline.
                          threshold: 0.0,
                        ),
                      )
                    : const Center(
                        child: Text(
                          '原文件已不在本机',
                          style: TextStyle(color: Colors.white),
                        ),
                      ),
              ),
            ),
          if (isPhoto && widget.reviewController != null && l10n != null)
            Card(
              clipBehavior: Clip.antiAlias,
              child: ListTile(
                leading: const Icon(AppIcons.verifiedRounded),
                title: Text(l10n.reviewTitle),
                subtitle: Text([
                  reviewLabel(l10n, r.reviewStatus),
                  if (r.review?.note.isNotEmpty ?? false) r.review!.note,
                ].join(' · '), maxLines: 3, overflow: TextOverflow.ellipsis),
                onTap: () async {
                  final updated = await openPhotoReview(
                    context, widget.reviewController!, [r],
                  );
                  if (mounted && updated != null) {
                    setState(() => _record = updated);
                  }
                },
              ),
            ),
          if (isPhoto && r.sourcePath.isNotEmpty && file.existsSync())
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                ActionChip(
                  avatar: const Icon(Icons.fullscreen, size: 18),
                  label: const Text('大图 / 鸟体放大'),
                  onPressed: _openFullScreen,
                ),
                if (hasOtherCompare)
                  ActionChip(
                    avatar: const Icon(Icons.compare, size: 18),
                    label: const Text('双图对比'),
                    onPressed: _openCompare,
                  ),
                if (q != null)
                  Chip(
                    label: Text(
                      '画质 ${q.toStringAsFixed(0)}'
                      '${primaryDet?.sharpnessScore == null ? '' : ' · 清晰 ${primaryDet!.sharpnessScore!.toStringAsFixed(0)}'}'
                      '${primaryDet?.exposureScore == null ? '' : ' · 曝光 ${primaryDet!.exposureScore!.toStringAsFixed(0)}'}',
                      ),
                    ),
                ],
              ),
            ),
          if (canReview) ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: InlineVideoPlayer(
                key: _inlinePlayer,
                videoPath:
                    (r.hasLabeledVideo &&
                        File(r.labeledVideoPath!).existsSync() &&
                        _showLabeledVideo)
                    ? r.labeledVideoPath!
                    : r.sourcePath,
                title: (r.hasLabeledVideo && _showLabeledVideo)
                    ? '带标注 · ${r.sourceName}'
                    : r.sourceName,
                maxHeight: 300,
              ),
            ),
            if (r.hasLabeledVideo && File(r.labeledVideoPath!).existsSync())
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Wrap(
                  spacing: 8,
                  children: [
                    ChoiceChip(
                      label: const Text('带标注视频'),
                      selected: _showLabeledVideo,
                      onSelected: (_) =>
                          setState(() => _showLabeledVideo = true),
                    ),
                    ChoiceChip(
                      label: const Text('原视频'),
                      selected: !_showLabeledVideo,
                      onSelected: (_) =>
                          setState(() => _showLabeledVideo = false),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(top: 8, bottom: 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  ActionChip(
                    avatar: const Icon(Icons.movie_filter_outlined, size: 18),
                    label: Text(
                      (r.hasLabeledVideo &&
                              File(r.labeledVideoPath!).existsSync())
                          ? '重新逐帧标注'
                          : '逐帧标注视频',
                    ),
                    onPressed: _exportingMedia ? null : _openVideoLabeler,
                  ),
                  if (r.hasLabeledVideo &&
                      File(r.labeledVideoPath!).existsSync()) ...[
                    ActionChip(
                      avatar: const Icon(Icons.download_outlined, size: 18),
                      label: const Text('保存带标注视频'),
                      onPressed: _exportingMedia
                          ? null
                          : () => _saveVideoFile(r.labeledVideoPath!),
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.share_outlined, size: 18),
                      label: const Text('导出带标注 (.mp4)'),
                      onPressed: _exportingMedia
                          ? null
                          : () => SharePlus.instance.share(
                                shareParamsForFile(r.labeledVideoPath!),
                              ),
                    ),
                  ],
                  ActionChip(
                    avatar: const Icon(Icons.download_for_offline_outlined,
                        size: 18),
                    label: const Text('保存原视频'),
                    onPressed: _exportingMedia ? null : _saveCurrentFile,
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.share_outlined, size: 18),
                    label: const Text('分享原视频'),
                    onPressed: _exportingMedia
                        ? null
                        : () => SharePlus.instance.share(
                              shareParamsForFile(r.sourcePath),
                            ),
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.audiotrack, size: 18),
                    label: const Text('提取音轨 MP3'),
                    onPressed: _exportingMedia ? null : _shareAudioAsMp3,
                  ),
                ],
              ),
            ),
          ],
          if (!isPhoto && !isVideo && r.sourcePath.isNotEmpty && file.existsSync())
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  ActionChip(
                    avatar: const Icon(Icons.audiotrack, size: 18),
                    label: const Text('导出 MP3 分享'),
                    onPressed: _exportingMedia ? null : _shareAudioAsMp3,
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.share_outlined, size: 18),
                    label: const Text('分享原文件'),
                    onPressed: _exportingMedia
                        ? null
                        : () => SharePlus.instance.share(
                              shareParamsForFile(r.sourcePath),
                            ),
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.download_outlined, size: 18),
                    label: const Text('保存到本地'),
                    onPressed: _exportingMedia ? null : _saveCurrentFile,
                  ),
                ],
              ),
            ),
          const SizedBox(height: 12),
          Card(
            color: reason == null ? null : Colors.orange.shade50,
            child: ListTile(
              leading: Icon(
                isCandidate
                    ? (hit?.seenAtMs != null
                          ? AppIcons.visibility
                          : AppIcons.hearing)
                    : reason == null
                    ? Icons.check_circle_outline
                    : Icons.help_outline,
                color: isCandidate
                    ? Theme.of(context).colorScheme.tertiary
                    : reason == null
                    ? Colors.green
                    : Colors.orange,
              ),
              title: Text(
                reason == null
                    ? (hit?.displayName ?? '已识别')
                    : '未识别（${reason.labelZh}）',
              ),
              subtitle: Text(
                [
                  if (reason != null && hit != null)
                    '低置信度候选：${hit.displayName} $hitPct%',
                  if (reason == null && hit != null && hit.isManual)
                    AppLocalizations.of(context)!.detectionSourceManual,
                  if (reason == null && hit != null && !hit.isManual)
                    '${hit.scientificName} · 置信度 $hitPct%',
                  if (isCandidate)
                    hit?.seenAtMs != null
                        ? l10n!.batchVisualCandidate
                        : l10n!.batchAudioCandidate
                  else if (isVideo)
                    '类型：视频声画联合识别',
                  if (isPhoto || isVideo || r.regionFilterApplied) priorSummary,
                  if (!isPhoto && !isVideo) '门槛 $thrPct%',
                  if (r.captureTime != null) '拍摄 ${r.captureTime}',
                  if (hit != null) '点击查看图鉴详情',
                ].join('\n'),
              ),
              trailing: hit == null ? null : const Icon(Icons.menu_book_outlined),
              onTap: hit == null
                  ? null
                  : () => SpeciesInfoOverlay.show(
                        context,
                        ref,
                        scientificName: hit.scientificName,
                        commonName: hit.displayName,
                      ),
            ),
          ),
          if (isPhoto && r.detections.isNotEmpty) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(4, 12, 4, 4),
              child: Text('检测框', style: TextStyle(fontWeight: FontWeight.bold)),
            ),
            for (var i = 0; i < r.detections.length; i++)
              _DetectionTile(
                index: i + 1,
                detection: r.detections[i],
                threshold: 0.0,
              ),
          ],
          if (isPhoto && r.photoConfirmed)
            for (final h in r.topHits.where((h) => h.isManual)) HitTile(hit: h),
          if (isPhoto && r.reanalysisHits.isNotEmpty) ...[
            ListTile(
              leading: const Icon(AppIcons.visibility),
              title: Text(l10n!.batchVisualCandidate),
            ),
            for (final h in r.reanalysisHits) HitTile(hit: h),
          ],
          if (isPhoto && !r.photoConfirmed && r.birdDetected == false) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(4, 12, 4, 4),
              child: Text(
                '未检测到鸟，归入未识别。',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            for (final h in r.topHits.take(3)) HitTile(hit: h),
          ],
          if (r.scan != null)
            Padding(
              padding: const EdgeInsets.all(8),
              child: Text(
                r.scan == BatchScan.quick
                    ? l10n!.batchScanQuick
                    : l10n!.batchScanDetailed,
              ),
            ),
          if (isVideo) ...[
            if (r.videoUnavailable) Text(l10n!.batchVideoUnavailable),
            if (r.audioUnavailable) Text(l10n!.batchAudioUnavailable),
            if (canReview && (r.seen.isNotEmpty || r.heard.isNotEmpty))
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(l10n!.batchEvidenceHint),
              ),
            for (final group in [
              (
                hits: r.seen,
                title: l10n!.detectionEvidenceSeen,
                icon: AppIcons.visibility,
              ),
              (
                hits: r.heard,
                title: l10n.detectionEvidenceHeard,
                icon: AppIcons.hearing,
              ),
            ])
              if (group.hits.isNotEmpty) ...[
                ListTile(
                  leading: Icon(group.icon),
                  title: Text(
                    group.title,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                for (final h in group.hits)
                  HitTile(hit: h, onReview: canReview ? _playEvidence : null),
              ],
            if (r.topHits.any(
              (h) => h.seenAtMs == null && h.heardAtMs == null,
            )) ...[
              Text(l10n.batchVideoResults),
              for (final h in r.topHits)
                if (h.seenAtMs == null && h.heardAtMs == null) HitTile(hit: h),
            ],
          ],
          if (!isPhoto && !isVideo) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(4, 12, 4, 4),
              child: Text(
                '候选（按 BirdNET 置信度）',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            for (final h in r.topHits) HitTile(hit: h),
          ],
        ],
      ),
    );
  }
}

class _DetectionTile extends StatelessWidget {
  const _DetectionTile({
    required this.index,
    required this.detection,
    required this.threshold,
  });

  final int index;
  final BatchDetection detection;
  final double threshold;

  @override
  Widget build(BuildContext context) {
    final d = detection;
    final ok = d.confidence >= threshold;
    final conf = (d.confidence * 100).toStringAsFixed(1);
    final det = (d.detectorScore * 100).toStringAsFixed(0);
    return Card(
      child: ExpansionTile(
        leading: Icon(
          Icons.crop_free,
          color: ok ? Colors.green : Colors.orange,
        ),
        title: Text(
          '框 $index：${d.bestHit?.displayName ?? '鸟'} $conf%${ok ? '' : ' · 未识别'}',
        ),
        subtitle: Text('检测 $det% · 框 [${d.boxString.replaceAll(' ', ', ')}]'),
        children: [for (final h in d.hits.take(3)) HitTile(hit: h)],
      ),
    );
  }
}

class _FullScreenPhotoViewer extends ConsumerStatefulWidget {
  const _FullScreenPhotoViewer({
    required this.record,
    required this.onSave,
    this.onToggleFavorite,
    this.onToggleRejected,
  });

  final BatchRecord record;
  final Future<void> Function() onSave;
  final Future<void> Function()? onToggleFavorite;
  final Future<void> Function()? onToggleRejected;

  @override
  ConsumerState<_FullScreenPhotoViewer> createState() =>
      _FullScreenPhotoViewerState();
}

class _FullScreenPhotoViewerState
    extends ConsumerState<_FullScreenPhotoViewer> {
  bool _zoomToBird = false;
  bool _busy = false;
  late bool _favorite = widget.record.isFavorite;

  Future<File> _renderLabeledPng(DetectionLabelStyle style) async {
    final r = widget.record;
    final bytes = await File(r.sourcePath).readAsBytes();
    final codec = await ui.instantiateImageCodec(bytes);
    ui.Image? src;
    ui.Image? rendered;
    try {
      final frame = await codec.getNextFrame();
      src = frame.image;
      final w = src.width;
      final h = src.height;
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.drawImage(src, Offset.zero, Paint());
      final refSide = math.max(w, h).toDouble();
      final painter = DetectionBoxPainter(
        detections: r.detections,
        threshold: 0.0,
        style: style,
        strokeWidth: (refSide / 400.0).clamp(2.5, 16.0),
        fontSize: (refSide / 55.0).clamp(16.0, 72.0),
      );
      painter.paint(canvas, Size(w.toDouble(), h.toDouble()));
      final picture = recorder.endRecording();
      rendered = await picture.toImage(w, h);
      final data = await rendered.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) {
        throw StateError('无法编码标注图片');
      }
      final tmp = await getTemporaryDirectory();
      final outDir = Directory(p.join(tmp.path, 'labeled_photos'));
      if (!outDir.existsSync()) outDir.createSync(recursive: true);
      final stem = p.basenameWithoutExtension(r.sourceName);
      final out = File(p.join(outDir.path, '${stem}_labeled.png'));
      await out.writeAsBytes(data.buffer.asUint8List(), flush: true);
      return out;
    } finally {
      src?.dispose();
      rendered?.dispose();
    }
  }

  Future<void> _handleSaveAction(String action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      if (action == 'save_original') {
        await widget.onSave();
        return;
      }
      final style = ref.read(detectionLabelStyleProvider);
      final labeled = await _renderLabeledPng(style);
      if (action == 'save_labeled') {
        final saved = await MediaSaveService.saveFile(
          labeled.path,
          fileName: p.basename(labeled.path),
          mimeType: 'image/png',
          subfolder: 'BITS',
        );
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已保存带标注图到 $saved')),
        );
      } else if (action == 'share_labeled') {
        await SharePlus.instance.share(shareParamsForFile(labeled.path));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('操作失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.record;
    final det = r.detections.isEmpty ? null : r.detections.first;
    final file = File(r.sourcePath);
    Widget content;
    if (!file.existsSync()) {
      content = const Center(
        child: Text('原文件已不在本机', style: TextStyle(color: Colors.white)),
      );
    } else if (_zoomToBird && det != null) {
      final cx = ((det.left + det.right) * 0.5) * 2.0 - 1.0;
      final cy = ((det.top + det.bottom) * 0.5) * 2.0 - 1.0;
      final boxMax = math.max(det.right - det.left, det.bottom - det.top);
      final scale = (0.72 / boxMax.clamp(0.12, 0.85)).clamp(1.2, 6.0);
      content = InteractiveViewer(
        maxScale: 8,
        child: Center(
          child: ClipRect(
            child: Transform.scale(
              scale: scale,
              alignment: Alignment(cx.clamp(-1.0, 1.0), cy.clamp(-1.0, 1.0)),
              child: Image.file(file, fit: BoxFit.contain),
            ),
          ),
        ),
      );
    } else {
      content = PhotoWithBoxes(
        path: r.sourcePath,
        detections: r.detections,
        threshold: 0.0,
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          r.top?.displayName ?? r.sourceName,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          const DetectionLabelStyleToggleButton(onDark: true),
          if (det != null)
            IconButton(
              tooltip: _zoomToBird ? '恢复全图' : '鸟体 100% 放大',
              onPressed: () => setState(() => _zoomToBird = !_zoomToBird),
              icon: Icon(
                _zoomToBird ? Icons.zoom_out_map : Icons.center_focus_strong,
              ),
            ),
          if (file.existsSync() || widget.onToggleFavorite != null)
            PopupMenuButton<String>(
              tooltip: '保存 / 更多',
              enabled: !_busy,
              onSelected: (action) async {
                if (action == 'favorite' && widget.onToggleFavorite != null) {
                  await widget.onToggleFavorite!();
                  if (mounted) setState(() => _favorite = !_favorite);
                  return;
                }
                await _handleSaveAction(action);
              },
              icon: _busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.download_outlined),
              itemBuilder: (_) => [
                if (file.existsSync()) ...const [
                  PopupMenuItem(
                    value: 'save_labeled',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.auto_awesome_outlined),
                      title: Text('保存带标注图到相册'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'save_original',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.photo_outlined),
                      title: Text('保存原图到相册'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'share_labeled',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.share_outlined),
                      title: Text('分享带标注图'),
                    ),
                  ),
                ],
                if (widget.onToggleFavorite != null) ...[
                  if (file.existsSync()) const PopupMenuDivider(),
                  PopupMenuItem(
                    value: 'favorite',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        _favorite ? Icons.star : Icons.star_border,
                        color: _favorite ? Colors.amber : null,
                      ),
                      title: Text(_favorite ? '取消精选' : '标记精选'),
                    ),
                  ),
                ],
              ],
            ),
        ],
      ),
      body: content,
    );
  }
}

class HitTile extends ConsumerWidget {
  const HitTile({super.key, required this.hit, this.onReview});
  final BatchSpeciesHit hit;
  final ValueChanged<int>? onReview;

  static String timeLabel(int ms) {
    final duration = Duration(milliseconds: ms);
    final min = duration.inMinutes.toString().padLeft(2, '0');
    final sec = (duration.inSeconds % 60).toString().padLeft(2, '0');
    final tenth = (ms % 1000) ~/ 100;
    return '$min:$sec.$tenth';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ListTile(
      dense: true,
      title: Text(hit.displayName + (hit.isNonBird ? '（非鸟类）' : '')),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(hit.scientificName),
          if ((hit.seenAtMs ?? hit.heardAtMs) case final time?)
            if (onReview == null)
              Text(timeLabel(time))
            else
              TextButton.icon(
                onPressed: () => onReview!(time),
                icon: const Icon(AppIcons.playArrowRounded),
                label: Text(timeLabel(time)),
              ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            hit.isManual
                ? AppLocalizations.of(context)!.detectionSourceManual
                : '${(hit.confidence * 100).toStringAsFixed(1)}%',
          ),
          const SizedBox(width: 4),
          const Icon(Icons.chevron_right, size: 18),
        ],
      ),
      onTap: () => SpeciesInfoOverlay.show(
        context,
        ref,
        scientificName: hit.scientificName,
        commonName: hit.displayName,
      ),
    );
  }
}
