import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../shared/providers/detection_label_style_provider.dart';
import '../../shared/widgets/detection_label_style_toggle.dart';
import 'annotated_photo_export.dart';
import 'batch_record.dart';
import 'photo_with_boxes.dart';

/// True when the source photo is still on disk and can be shown fullscreen.
bool canOpenAnnotatedPhotoFullscreen(String path) {
  return path.isNotEmpty && File(path).existsSync();
}

/// Opens the annotated identification photo fullscreen. Does nothing when the
/// source file is missing.
Future<void> openAnnotatedPhotoFullscreen(
  BuildContext context, {
  required BatchRecord record,
  double threshold = 0.0,
}) {
  if (!canOpenAnnotatedPhotoFullscreen(record.sourcePath)) {
    return Future<void>.value();
  }
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) =>
          AnnotatedPhotoFullscreenScreen(record: record, threshold: threshold),
    ),
  );
}

/// Black fullscreen viewer for a batch photo with the current overlay style.
class AnnotatedPhotoFullscreenScreen extends ConsumerStatefulWidget {
  const AnnotatedPhotoFullscreenScreen({
    super.key,
    required this.record,
    this.threshold = 0.0,
  });

  final BatchRecord record;
  final double threshold;

  @override
  ConsumerState<AnnotatedPhotoFullscreenScreen> createState() =>
      _AnnotatedPhotoFullscreenScreenState();
}

class _AnnotatedPhotoFullscreenScreenState
    extends ConsumerState<AnnotatedPhotoFullscreenScreen> {
  final TransformationController _transform = TransformationController();

  /// Set when a long-press starts so the following pointer-up cannot close
  /// the viewer as if it were a tap.
  bool _suppressTapClose = false;
  bool _exporting = false;

  static const _zoomedScale = 1.05;

  bool get _isZoomed => _transform.value.getMaxScaleOnAxis() > _zoomedScale;

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  void _close() {
    Navigator.of(context).maybePop();
  }

  /// Close on tap only while the photo is not zoomed, so a tap after pinch
  /// zoom does not dismiss the viewer.
  void _onTap() {
    if (_suppressTapClose) {
      _suppressTapClose = false;
      return;
    }
    if (_isZoomed) return;
    _close();
  }

  Future<void> _onLongPress() async {
    _suppressTapClose = true;
    final record = widget.record;
    if (!canExportAnnotatedPhoto(record)) return;
    await promptSaveAnnotatedPhoto(
      context,
      record: record,
      style: ref.read(detectionLabelStyleProvider),
    );
  }

  /// Same save dialog as the detail-page 「保存标注图」 action.
  Future<void> _exportAnnotatedPhoto() async {
    final record = widget.record;
    if (_exporting || !canExportAnnotatedPhoto(record)) return;
    final choice = await showAnnotatedPhotoExportDialog(context);
    if (choice == null || !mounted) return;
    setState(() => _exporting = true);
    try {
      final saved = await exportAnnotatedPhoto(
        record: record,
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

  @override
  Widget build(BuildContext context) {
    final record = widget.record;
    final exists = canOpenAnnotatedPhotoFullscreen(record.sourcePath);
    final canSave = canExportAnnotatedPhoto(record);
    return Scaffold(
      key: const Key('annotated-photo-fullscreen'),
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (exists)
            GestureDetector(
              key: const Key('annotated-photo-fullscreen-photo'),
              behavior: HitTestBehavior.opaque,
              onTap: _onTap,
              onLongPress: _onLongPress,
              child: PhotoWithBoxes(
                path: record.sourcePath,
                detections: record.detections,
                threshold: widget.threshold,
                maxScale: 8,
                transformationController: _transform,
              ),
            )
          else
            const Center(
              child: Text('原文件已不在本机', style: TextStyle(color: Colors.white)),
            ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Row(
                children: [
                  IconButton(
                    key: const Key('annotated-photo-fullscreen-close'),
                    tooltip: '关闭',
                    onPressed: _close,
                    icon: const Icon(Icons.close, color: Colors.white),
                  ),
                  const Spacer(),
                  if (canSave)
                    IconButton(
                      key: const Key('annotated-photo-fullscreen-save'),
                      tooltip: '保存标注图',
                      onPressed: _exporting ? null : _exportAnnotatedPhoto,
                      icon: _exporting
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.save_alt, color: Colors.white),
                    ),
                  const DetectionLabelStyleToggleButton(onDark: true),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
