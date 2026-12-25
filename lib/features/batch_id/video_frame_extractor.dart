import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Extracts periodic JPEG frames from a local video via Android's built-in
/// `MediaMetadataRetriever` for offline batch video bird identification.
class VideoFrameExtractor {
  VideoFrameExtractor._();

  static const MethodChannel _channel = MethodChannel('com.birdnet/video_frames');

  static Future<List<String>> extractFrames({
    required String videoPath,
    required String outDir,
    int intervalMs = 1000,
    int maxFrames = 15,
  }) async {
    if (!Platform.isAndroid) return const [];
    try {
      final raw = await _channel.invokeListMethod<String>('extractFrames', {
        'videoPath': videoPath,
        'outDir': outDir,
        'intervalMs': intervalMs,
        'maxFrames': maxFrames,
      });
      return raw ?? const [];
    } catch (e) {
      debugPrint('[VideoFrameExtractor] extract failed: $e');
      return const [];
    }
  }
}
