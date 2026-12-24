import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../shared/providers/detection_label_style_provider.dart';
import '../../shared/widgets/detection_label_style_toggle.dart';
import 'annotated_photo_export.dart';
import 'batch_location_dialog.dart';
import 'batch_record.dart';
import 'detection_box_painter.dart';
import 'region_distribution.dart';

export 'detection_box_painter.dart';

class BatchDetailScreen extends ConsumerStatefulWidget {
  const BatchDetailScreen({
    super.key,
    required this.record,
    required this.threshold,
    this.initialPriorType = GeoPriorType.spatiotemporal,
    this.initialWeek,
    this.onReanalyzeWithLocation,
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

  @override
  ConsumerState<BatchDetailScreen> createState() => _BatchDetailScreenState();
}

class _BatchDetailScreenState extends ConsumerState<BatchDetailScreen> {
  late BatchRecord _record = widget.record;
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
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存到本机：${saved.location}')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _pickLocationAndReanalyze() async {
    final cb = widget.onReanalyzeWithLocation;
    if (cb == null || _reanalyzing) return;
    final action = await showBatchLocationDialog(
      context,
      initialLat:
          (_record.regionLatitude ?? _record.latitude)?.toStringAsFixed(4) ?? '',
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
    final thrPct = (threshold * 100).toStringAsFixed(0);
    final hitPct =
        hit == null ? '' : (hit.confidence * 100).toStringAsFixed(1);
    final canPickLocation = r.sourcePath.isNotEmpty &&
        file.existsSync() &&
        widget.onReanalyzeWithLocation != null;
    final priorSummary = r.regionFilterApplied
        ? '先验：${r.regionLabel ?? '已启用'}'
        : '先验：无（未加位置先验）';
    return Scaffold(
      appBar: AppBar(
        title: Text(r.sourceName),
        actions: [
          if (canPickLocation)
            IconButton(
              tooltip: '设置地点/周数重识别',
              onPressed: _reanalyzing ? null : _pickLocationAndReanalyze,
              icon: _reanalyzing
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.edit_location_alt_outlined),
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
          if (isPhoto) const DetectionLabelStyleToggleButton(),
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
                        child: Text('原文件已不在本机',
                            style: TextStyle(color: Colors.white)),
                      ),
              ),
            ),
          const SizedBox(height: 12),
          Card(
            color: reason == null ? null : Colors.orange.shade50,
            child: ListTile(
              leading: Icon(
                reason == null
                    ? Icons.check_circle_outline
                    : Icons.help_outline,
                color: reason == null ? Colors.green : Colors.orange,
              ),
              title: Text(reason == null
                  ? (hit?.displayName ?? '已识别')
                  : '未识别（${reason.labelZh}）'),
              subtitle: Text([
                if (reason != null && hit != null) '低置信度候选：${hit.displayName} $hitPct%',
                if (reason == null && hit != null)
                  '${hit.scientificName} · 置信度 $hitPct%',
                if (isPhoto || r.regionFilterApplied) priorSummary,
                if (!isPhoto) '门槛 $thrPct%',
                if (r.captureTime != null) '拍摄 ${r.captureTime}',
              ].join('\n')),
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
          if (isPhoto && r.birdDetected == false) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(4, 12, 4, 4),
              child: Text('未检测到鸟，归入未识别。',
                  style: TextStyle(fontWeight: FontWeight.bold)),
            ),
            for (final h in r.topHits.take(3)) HitTile(hit: h),
          ],
          if (!isPhoto) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(4, 12, 4, 4),
              child: Text('候选（按 BirdNET 置信度）',
                  style: TextStyle(fontWeight: FontWeight.bold)),
            ),
            for (final h in r.topHits) HitTile(hit: h),
          ],
        ],
      ),
    );
  }
}

class PhotoWithBoxes extends ConsumerStatefulWidget {
  const PhotoWithBoxes({
    super.key,
    required this.path,
    required this.detections,
    required this.threshold,
  });

  final String path;
  final List<BatchDetection> detections;
  final double threshold;

  @override
  ConsumerState<PhotoWithBoxes> createState() => _PhotoWithBoxesState();
}

class _PhotoWithBoxesState extends ConsumerState<PhotoWithBoxes> {
  late ImageProvider _provider = FileImage(File(widget.path));
  Size? _size;
  ImageStream? _stream;
  late final ImageStreamListener _listener = ImageStreamListener((info, _) {
    if (!mounted) return;
    setState(() {
      _size = Size(
        info.image.width.toDouble(),
        info.image.height.toDouble(),
      );
    });
  });

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _stream?.removeListener(_listener);
    _stream = _provider.resolve(createLocalImageConfiguration(context));
    _stream!.addListener(_listener);
  }

  @override
  void didUpdateWidget(covariant PhotoWithBoxes oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) {
      _provider = FileImage(File(widget.path));
      _size = null;
      _stream?.removeListener(_listener);
      _stream = _provider.resolve(createLocalImageConfiguration(context));
      _stream!.addListener(_listener);
    }
  }

  @override
  void dispose() {
    _stream?.removeListener(_listener);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = _size;
    final labelStyle = ref.watch(detectionLabelStyleProvider);
    return InteractiveViewer(
      maxScale: 6,
      child: Center(
        child: size == null
            ? Image(image: _provider, fit: BoxFit.contain)
            : AspectRatio(
                aspectRatio: size.width / size.height,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Image(image: _provider, fit: BoxFit.fill),
                    CustomPaint(
                      painter: DetectionBoxPainter(
                        detections: widget.detections,
                        threshold: widget.threshold,
                        style: labelStyle,
                      ),
                    ),
                  ],
                ),
              ),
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
        leading: Icon(Icons.crop_free, color: ok ? Colors.green : Colors.orange),
        title: Text(
            '框 $index：${d.bestHit?.displayName ?? '鸟'} $conf%${ok ? '' : ' · 未识别'}'),
        subtitle: Text(
          '检测 $det% · 框 [${d.boxString.replaceAll(' ', ', ')}]',
        ),
        children: [for (final h in d.hits.take(3)) HitTile(hit: h)],
      ),
    );
  }
}

class HitTile extends StatelessWidget {
  const HitTile({super.key, required this.hit});
  final BatchSpeciesHit hit;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      dense: true,
      title: Text(hit.displayName + (hit.isNonBird ? '（非鸟类）' : '')),
      subtitle: Text(hit.scientificName),
      trailing: Text('${(hit.confidence * 100).toStringAsFixed(1)}%'),
    );
  }
}
