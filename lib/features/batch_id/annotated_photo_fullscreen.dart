import 'dart:io';

import 'package:flutter/material.dart';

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
  required String path,
  required List<BatchDetection> detections,
  double threshold = 0.0,
}) {
  if (!canOpenAnnotatedPhotoFullscreen(path)) return Future<void>.value();
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => AnnotatedPhotoFullscreenScreen(
        path: path,
        detections: detections,
        threshold: threshold,
      ),
    ),
  );
}

/// Black fullscreen viewer for a batch photo with the current overlay style.
class AnnotatedPhotoFullscreenScreen extends StatefulWidget {
  const AnnotatedPhotoFullscreenScreen({
    super.key,
    required this.path,
    required this.detections,
    this.threshold = 0.0,
  });

  final String path;
  final List<BatchDetection> detections;
  final double threshold;

  @override
  State<AnnotatedPhotoFullscreenScreen> createState() =>
      _AnnotatedPhotoFullscreenScreenState();
}

class _AnnotatedPhotoFullscreenScreenState
    extends State<AnnotatedPhotoFullscreenScreen> {
  final TransformationController _transform = TransformationController();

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
    if (_isZoomed) return;
    _close();
  }

  @override
  Widget build(BuildContext context) {
    final exists = canOpenAnnotatedPhotoFullscreen(widget.path);
    return Scaffold(
      key: const Key('annotated-photo-fullscreen'),
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (exists)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _onTap,
              child: PhotoWithBoxes(
                path: widget.path,
                detections: widget.detections,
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
            child: Align(
              alignment: Alignment.topRight,
              child: IconButton(
                key: const Key('annotated-photo-fullscreen-close'),
                tooltip: '关闭',
                onPressed: _close,
                icon: const Icon(Icons.close, color: Colors.white),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
