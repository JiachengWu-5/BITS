import 'dart:io';

import 'package:flutter/material.dart';

import 'batch_detail_screen.dart';
import 'batch_record.dart';

/// Side-by-side (landscape) / stacked (portrait) comparison of two bird photos
/// with optional synchronized zoom onto each photo's detected bird box.
class BatchCompareScreen extends StatefulWidget {
  const BatchCompareScreen({
    super.key,
    required this.first,
    required this.second,
    this.onToggleFavorite,
    this.onToggleRejected,
  });

  final BatchRecord first;
  final BatchRecord second;
  final Future<BatchRecord> Function(BatchRecord record)? onToggleFavorite;
  final Future<BatchRecord> Function(BatchRecord record)? onToggleRejected;

  @override
  State<BatchCompareScreen> createState() => _BatchCompareScreenState();
}

class _BatchCompareScreenState extends State<BatchCompareScreen> {
  late BatchRecord _a = widget.first;
  late BatchRecord _b = widget.second;
  bool _zoomToBird = true;

  Future<void> _toggleFav(bool isFirst) async {
    final cb = widget.onToggleFavorite;
    if (cb == null) return;
    final updated = await cb(isFirst ? _a : _b);
    if (!mounted) return;
    setState(() {
      if (isFirst) {
        _a = updated;
      } else {
        _b = updated;
      }
    });
  }

  Future<void> _toggleRej(bool isFirst) async {
    final cb = widget.onToggleRejected;
    if (cb == null) return;
    final updated = await cb(isFirst ? _a : _b);
    if (!mounted) return;
    setState(() {
      if (isFirst) {
        _a = updated;
      } else {
        _b = updated;
      }
    });
  }

  Widget _pane(BatchRecord r, bool isFirst) {
    final det = r.detections.isEmpty ? null : r.detections.first;
    final q = r.effectiveQualityScore;
    final sharp = det?.sharpnessScore;
    final exp = det?.exposureScore;
    final file = File(r.sourcePath);

    // Center-crop preview onto the bird box when _zoomToBird is active.
    Widget imageWidget;
    if (!file.existsSync()) {
      imageWidget = const Center(
        child: Text('原文件不存在', style: TextStyle(color: Colors.white70)),
      );
    } else if (_zoomToBird && det != null) {
      final cx = ((det.left + det.right) * 0.5) * 2.0 - 1.0;
      final cy = ((det.top + det.bottom) * 0.5) * 2.0 - 1.0;
      final boxMax = (det.right - det.left) > (det.bottom - det.top)
          ? (det.right - det.left)
          : (det.bottom - det.top);
      final scale = (0.72 / boxMax.clamp(0.12, 0.85)).clamp(1.2, 5.0);
      imageWidget = ClipRect(
        child: Transform.scale(
          scale: scale,
          alignment: Alignment(cx.clamp(-1.0, 1.0), cy.clamp(-1.0, 1.0)),
          child: Image.file(file, fit: BoxFit.contain),
        ),
      );
    } else {
      imageWidget = PhotoWithBoxes(
        path: r.sourcePath,
        detections: r.detections,
        threshold: 0.0,
      );
    }

    return Container(
      color: Colors.black,
      child: Column(
        children: [
          Expanded(child: Center(child: imageWidget)),
          Container(
            width: double.infinity,
            color: Colors.black87,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  r.sourceName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 12),
                ),
                const SizedBox(height: 2),
                Text(
                  [
                    r.top?.displayName ?? '未识别',
                    if (q != null) '画质 ${q.toStringAsFixed(0)}',
                    if (sharp != null) '清晰 ${sharp.toStringAsFixed(0)}',
                    if (exp != null) '曝光 ${exp.toStringAsFixed(0)}',
                  ].join(' · '),
                  style: const TextStyle(color: Colors.amberAccent, fontSize: 12),
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    TextButton.icon(
                      onPressed: widget.onToggleFavorite == null
                          ? null
                          : () => _toggleFav(isFirst),
                      icon: Icon(
                        r.isFavorite ? Icons.star : Icons.star_border,
                        color: r.isFavorite ? Colors.amber : Colors.white70,
                        size: 18,
                      ),
                      label: Text(
                        r.isFavorite ? '已精选' : '精选',
                        style: const TextStyle(color: Colors.white, fontSize: 12),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: widget.onToggleRejected == null
                          ? null
                          : () => _toggleRej(isFirst),
                      icon: Icon(
                        r.isRejected
                            ? Icons.thumb_down
                            : Icons.thumb_down_outlined,
                        color: r.isRejected ? Colors.redAccent : Colors.white70,
                        size: 18,
                      ),
                      label: Text(
                        r.isRejected ? '已标废' : '标废',
                        style: const TextStyle(color: Colors.white, fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final landscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text('双图对比选片'),
        actions: [
          IconButton(
            tooltip: _zoomToBird ? '切换全图' : '鸟体 100% 放大',
            onPressed: () => setState(() => _zoomToBird = !_zoomToBird),
            icon: Icon(_zoomToBird ? Icons.zoom_out_map : Icons.center_focus_strong),
          ),
        ],
      ),
      body: landscape
          ? Row(
              children: [
                Expanded(child: _pane(_a, true)),
                const VerticalDivider(width: 2, color: Colors.white24),
                Expanded(child: _pane(_b, false)),
              ],
            )
          : Column(
              children: [
                Expanded(child: _pane(_a, true)),
                const Divider(height: 2, color: Colors.white24),
                Expanded(child: _pane(_b, false)),
              ],
            ),
    );
  }
}
