import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../shared/providers/detection_label_style_provider.dart';
import '../../shared/widgets/detection_label_style_toggle.dart';
import 'batch_record.dart';
import 'region_distribution.dart';

class DetectionBoxPainter extends CustomPainter {
  DetectionBoxPainter({
    required this.detections,
    required this.threshold,
    this.style = DetectionLabelStyle.regular,
    this.strokeWidth = 3.0,
    this.fontSize = 18.0,
  });

  final List<BatchDetection> detections;
  final double threshold;
  final DetectionLabelStyle style;
  final double strokeWidth;
  final double fontSize;

  static const Color okColor = Color.fromRGBO(255, 214, 0, 0.88);
  static const Color lowColor = Color.fromRGBO(255, 214, 0, 0.68);
  static const Color outerOutlineColor = Color.fromRGBO(0, 0, 0, 0.35);
  static const Color labelBgColor = Color.fromRGBO(0, 0, 0, 0.54);
  static const String regularFontFamily = 'LXGWWenKaiMedium';
  static const String endfieldCjkFontFamily = 'NotoSansHansBlack';
  static const String endfieldLatinFontFamily = 'Orbitron';

  @override
  void paint(Canvas canvas, Size size) {
    if (detections.isEmpty) return;
    if (style == DetectionLabelStyle.endfield) {
      _paintEndfield(canvas, size);
    } else {
      _paintRegular(canvas, size);
    }
  }

  void _paintRegular(Canvas canvas, Size size) {
    for (final d in detections) {
      final ok = d.confidence >= threshold;
      final color = ok ? okColor : lowColor;
      final rect = Rect.fromLTRB(
        d.left * size.width,
        d.top * size.height,
        d.right * size.width,
        d.bottom * size.height,
      );
      final shorter = math.min(rect.width, rect.height);
      final cornerRadius = math.min(14.0, shorter / 6.0).clamp(0.0, 14.0);
      final rrect = RRect.fromRectAndRadius(rect, Radius.circular(cornerRadius));

      // Subtle dark outline just outside the yellow stroke for light backgrounds.
      final outerRect = rect.inflate(strokeWidth * 0.5 + 0.5);
      final outerRRect = RRect.fromRectAndRadius(
        outerRect,
        Radius.circular(cornerRadius + strokeWidth * 0.5 + 0.5),
      );
      canvas.drawRRect(
        outerRRect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0
          ..color = outerOutlineColor
          ..isAntiAlias = true,
      );

      // Rounded translucent yellow box outline.
      canvas.drawRRect(
        rrect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeWidth
          ..color = color
          ..isAntiAlias = true,
      );

      final top = d.bestHit;
      final name = top == null ? '鸟' : top.displayName;
      final pct = (d.confidence * 100).toStringAsFixed(0);
      final label = '$name $pct%${ok ? '' : ' 未识别'}';
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: TextStyle(
            color: Colors.white,
            fontSize: fontSize,
            fontFamily: regularFontFamily,
            height: 1.15,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();

      const hPad = 8.0;
      const vPad = 4.0;
      final lw = tp.width + hPad * 2;
      final lh = tp.height + vPad * 2;
      const gap = 4.0;
      var ly = rect.top - lh - gap;
      if (ly < 2.0) {
        ly = rect.top + gap;
      }
      var lx = rect.left;
      if (lx + lw > size.width - 2.0) {
        lx = (size.width - lw - 2.0).clamp(2.0, math.max(2.0, size.width));
      }
      final labelRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(lx, ly, lw, lh),
        const Radius.circular(6.0),
      );
      canvas.drawRRect(
        labelRect,
        Paint()
          ..color = labelBgColor
          ..isAntiAlias = true,
      );
      tp.paint(canvas, Offset(lx + hPad, ly + vPad));
    }
  }

  /// Centered Endfield-style big text (雷霆大字):
  /// - Shows the highest-confidence detection once in the center.
  /// - Big species name in NotoSansHansBlack (Latin/digits in Orbitron),
  ///   font size ~0.2472 of image height with dynamic letter spacing.
  /// - Below it (gap ~0.040 of image height): confidence percentage in
  ///   Orbitron at 0.088 of image height.
  /// - No shadow behind the text (removed at the user's request).
  /// - No detection boxes or corner labels.
  void _paintEndfield(Canvas canvas, Size size) {
    BatchDetection best = detections.first;
    for (final d in detections.skip(1)) {
      if (d.confidence > best.confidence) {
        best = d;
      }
    }

    final name = best.bestHit?.displayName ?? '鸟';
    final pctText = '${(best.confidence * 100).toStringAsFixed(0)}%';

    final imgH = size.height;
    final imgW = size.width;
    var mainFontSize = imgH * 0.2472;
    // Dynamic letter spacing: decays as character count grows (matches generator).
    final charCount = math.max(1, name.runes.length);
    final spacingRatio = math.max(
      0.002,
      0.021875 / math.max(1.0, charCount - 1.0),
    );
    var letterSpacing = imgW * spacingRatio;

    TextPainter buildMainPainter(double fs, double sp) {
      final spans = <InlineSpan>[];
      final chars = name.runes.map(String.fromCharCode).toList();
      for (var i = 0; i < chars.length; i++) {
        final ch = chars[i];
        final isCjk =
            ch.codeUnitAt(0) >= 0x4E00 && ch.codeUnitAt(0) <= 0x9FFF;
        spans.add(
          TextSpan(
            text: ch,
            style: TextStyle(
              color: Colors.white,
              fontSize: fs,
              fontFamily: isCjk
                  ? endfieldCjkFontFamily
                  : endfieldLatinFontFamily,
              letterSpacing: i < chars.length - 1 ? sp : 0.0,
              height: 1.0,
            ),
          ),
        );
      }
      return TextPainter(
        text: TextSpan(children: spans),
        textDirection: TextDirection.ltr,
      )..layout();
    }

    var mainTp = buildMainPainter(mainFontSize, letterSpacing);
    final maxWidth = imgW * 0.90;
    if (mainTp.width > maxWidth && mainTp.width > 0) {
      final scale = maxWidth / mainTp.width;
      mainFontSize *= scale;
      letterSpacing *= scale;
      mainTp = buildMainPainter(mainFontSize, letterSpacing);
    }

    final confFontSize = imgH * 0.088;
    final confTp = TextPainter(
      text: TextSpan(
        text: pctText,
        style: TextStyle(
          color: Colors.white,
          fontSize: confFontSize,
          fontFamily: endfieldLatinFontFamily,
          letterSpacing: confFontSize * 0.04,
          height: 1.0,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();

    final gap = imgH * 0.040;
    final blockH = mainTp.height + gap + confTp.height;

    final centerX = imgW / 2.0;
    final centerY = imgH / 2.0;
    final blockTop = centerY - blockH / 2.0;

    mainTp.paint(
      canvas,
      Offset(centerX - mainTp.width / 2.0, blockTop),
    );
    confTp.paint(
      canvas,
      Offset(centerX - confTp.width / 2.0, blockTop + mainTp.height + gap),
    );
  }

  @override
  bool shouldRepaint(covariant DetectionBoxPainter oldDelegate) =>
      oldDelegate.detections != detections ||
      oldDelegate.threshold != threshold ||
      oldDelegate.style != style ||
      oldDelegate.strokeWidth != strokeWidth ||
      oldDelegate.fontSize != fontSize;
}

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

  Future<void> _pickLocationAndReanalyze() async {
    final cb = widget.onReanalyzeWithLocation;
    if (cb == null || _reanalyzing) return;
    final latCtrl = TextEditingController(
      text: (_record.regionLatitude ?? _record.latitude)?.toStringAsFixed(4) ??
          '',
    );
    final lngCtrl = TextEditingController(
      text:
          (_record.regionLongitude ?? _record.longitude)?.toStringAsFixed(4) ??
              '',
    );
    final weekCtrl = TextEditingController(
      text: widget.initialWeek?.toString() ?? '',
    );
    var selectedType = widget.initialPriorType;

    final action = await showDialog<
        ({double? lat, double? lng, int? week, GeoPriorType type, bool clear})>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('设置地点与周数'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: latCtrl,
                  decoration: const InputDecoration(labelText: '纬度'),
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                    signed: true,
                  ),
                ),
                TextField(
                  controller: lngCtrl,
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
                  groupValue: selectedType,
                  onChanged: (v) => setLocal(() => selectedType = v!),
                ),
                if (selectedType == GeoPriorType.spatiotemporal)
                  TextField(
                    controller: weekCtrl,
                    decoration: const InputDecoration(
                      labelText: '周数（1–48，留空自动）',
                    ),
                    keyboardType: TextInputType.number,
                  ),
                RadioListTile<GeoPriorType>(
                  title: const Text('地区先验（全年分布）'),
                  value: GeoPriorType.regionOnly,
                  groupValue: selectedType,
                  onChanged: (v) => setLocal(() => selectedType = v!),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(
                ctx,
                (
                  lat: null,
                  lng: null,
                  week: null,
                  type: selectedType,
                  clear: true,
                ),
              ),
              child: const Text('不加位置先验'),
            ),
            FilledButton(
              onPressed: () {
                final lat = double.tryParse(latCtrl.text.trim());
                final lng = double.tryParse(lngCtrl.text.trim());
                final rawWeek = int.tryParse(weekCtrl.text.trim());
                final week =
                    (rawWeek != null && rawWeek >= 1 && rawWeek <= 48)
                        ? rawWeek
                        : null;
                if (lat == null || lng == null) {
                  Navigator.pop(
                    ctx,
                    (
                      lat: null,
                      lng: null,
                      week: null,
                      type: selectedType,
                      clear: true,
                    ),
                  );
                  return;
                }
                Navigator.pop(
                  ctx,
                  (
                    lat: lat,
                    lng: lng,
                    week: week,
                    type: selectedType,
                    clear: false,
                  ),
                );
              },
              child: const Text('重新识别'),
            ),
          ],
        ),
      ),
    );
    latCtrl.dispose();
    lngCtrl.dispose();
    weekCtrl.dispose();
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
                    ? PhotoWithBoxes(
                        path: r.sourcePath,
                        detections: r.detections,
                        // Photos: no confidence cutoff in the combined pipeline.
                        threshold: 0.0,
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
