import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/services.dart';

import '../../shared/providers/detection_label_style_provider.dart';
import 'batch_detail_screen.dart';
import 'batch_record.dart';

/// One identification result as it was shown on the live preview, with the
/// time (microseconds since the recording started) at which it appeared and
/// the label style in use at that moment.
class LiveOverlaySample {
  LiveOverlaySample({
    required this.timeUs,
    required this.detections,
    required this.style,
  });

  final int timeUs;
  final List<BatchDetection> detections;
  final DetectionLabelStyle style;
}

/// Renders the live-preview overlay (boxes and labels, or 雷霆大字) for each
/// logged result into transparent PNGs and asks the Android side to burn them
/// into the recording. The overlay is painted with [DetectionBoxPainter], the
/// same painter the live preview uses, at the preview's logical size and then
/// scaled to the video, so stroke widths and font sizes keep the same
/// proportion to the picture as on screen.
class LiveRecordingLabeler {
  static const MethodChannel channel = MethodChannel('com.birdnet/video_overlay');

  /// [previewSize] is the logical size of the preview widget the boxes were
  /// drawn on. Progress is reported from 0 to 1 (overlay rendering is the
  /// first 15 %, encoding the rest).
  static Future<Map<String, dynamic>> burn({
    required String inputPath,
    required String outputPath,
    required List<LiveOverlaySample> samples,
    required Size previewSize,
    void Function(double progress)? onProgress,
  }) async {
    final dir = await Directory.systemTemp.createTemp('live_overlay_');
    try {
      final paths = <String>[];
      final starts = <int>[];
      final pw = previewSize.width > 0 ? previewSize.width : 480.0;
      final ph = previewSize.height > 0 ? previewSize.height : 720.0;
      // Render at about 2x the logical preview size so the overlay stays
      // sharp when the native side scales it to the video resolution.
      final k = math.max(1.0, math.min(3.0, 1440.0 / math.max(pw, ph)));
      final ow = (pw * k).round();
      final oh = (ph * k).round();
      // Empty overlay before the first result, if recording started earlier.
      final entries = <LiveOverlaySample>[
        if (samples.isEmpty || samples.first.timeUs > 0)
          LiveOverlaySample(
            timeUs: 0,
            detections: const [],
            style: samples.isEmpty ? DetectionLabelStyle.regular : samples.first.style,
          ),
        ...samples,
      ];
      for (var i = 0; i < entries.length; i++) {
        final e = entries[i];
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder);
        canvas.scale(ow / pw, oh / ph);
        DetectionBoxPainter(
          detections: e.detections,
          threshold: 0.0,
          style: e.style,
          strokeWidth: 3.0,
          fontSize: 21.0,
        ).paint(canvas, ui.Size(pw, ph));
        final pic = recorder.endRecording();
        final image = await pic.toImage(ow, oh);
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        pic.dispose();
        final path = '${dir.path}/ov_${i.toString().padLeft(5, '0')}.png';
        await File(path).writeAsBytes(png!.buffer.asUint8List(), flush: true);
        paths.add(path);
        starts.add(e.timeUs < 0 ? 0 : e.timeUs);
        onProgress?.call(0.15 * (i + 1) / entries.length);
      }
      channel.setMethodCallHandler((call) async {
        if (call.method == 'progress' && call.arguments is num) {
          onProgress?.call(0.15 + 0.85 * (call.arguments as num).toDouble());
        }
        return null;
      });
      final res = await channel.invokeMapMethod<String, dynamic>('burnOverlays', {
        'input': inputPath,
        'output': outputPath,
        'overlays': paths,
        'startsUs': starts,
      });
      return res ?? <String, dynamic>{};
    } finally {
      channel.setMethodCallHandler(null);
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  }
}
