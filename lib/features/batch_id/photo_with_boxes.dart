import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../shared/providers/detection_label_style_provider.dart';
import 'batch_record.dart';
import 'detection_box_painter.dart';

/// Photo with detection boxes and the current label style, pinch-zoomable.
class PhotoWithBoxes extends ConsumerStatefulWidget {
  const PhotoWithBoxes({
    super.key,
    required this.path,
    required this.detections,
    required this.threshold,
    this.maxScale = 6,
    this.transformationController,
  });

  final String path;
  final List<BatchDetection> detections;
  final double threshold;
  final double maxScale;
  final TransformationController? transformationController;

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
      _size = Size(info.image.width.toDouble(), info.image.height.toDouble());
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
      maxScale: widget.maxScale,
      transformationController: widget.transformationController,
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
