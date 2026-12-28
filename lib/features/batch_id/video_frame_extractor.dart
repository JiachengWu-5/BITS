import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class VideoMetadataInfo {
  const VideoMetadataInfo({
    required this.width,
    required this.height,
    required this.rotation,
    required this.durationMs,
    required this.fps,
  });

  final int width;
  final int height;
  final int rotation;
  final int durationMs;
  final double fps;

  int get estimatedFrameCount {
    if (durationMs <= 0 || fps <= 0) return 0;
    return ((durationMs / 1000.0) * fps).round();
  }
}

class TimedVideoFrame {
  const TimedVideoFrame({required this.path, required this.timeUs});

  final String path;
  final int timeUs;
}

class DecodedVideoFramesResult {
  const DecodedVideoFramesResult({
    required this.width,
    required this.height,
    required this.durationUs,
    required this.fps,
    required this.totalFrames,
    required this.cancelled,
    required this.frames,
  });

  final int width;
  final int height;
  final int durationUs;
  final double fps;
  final int totalFrames;
  final bool cancelled;
  final List<TimedVideoFrame> frames;
}

/// Extracts periodic keyframes and sequential timed frames from a local video
/// via Android's `MediaMetadataRetriever` / `MediaCodec`.
class VideoFrameExtractor {
  VideoFrameExtractor._();

  static const MethodChannel _channel = MethodChannel(
    'com.birdnet/video_frames',
  );

  static Future<List<TimedVideoFrame>> extractFrames({
    required String videoPath,
    required String outDir,
    required List<int> timesMs,
  }) async {
    if (!Platform.isAndroid) return const [];
    try {
      final raw = await _channel.invokeListMethod<dynamic>('extractFrames', {
        'videoPath': videoPath,
        'outDir': outDir,
        'timesMs': timesMs,
      });
      return [
        for (final frame in raw ?? const [])
          if (frame case {
            'path': final String path,
            'timeUs': final int timeUs,
          })
            TimedVideoFrame(path: path, timeUs: timeUs),
      ];
    } catch (e) {
      debugPrint('[VideoFrameExtractor] extract failed: $e');
      return const [];
    }
  }

  static Future<VideoMetadataInfo?> getVideoInfo(String videoPath) async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'getVideoInfo',
        {'videoPath': videoPath},
      );
      if (raw == null) return null;
      return VideoMetadataInfo(
        width: (raw['width'] as num?)?.toInt() ?? 0,
        height: (raw['height'] as num?)?.toInt() ?? 0,
        rotation: (raw['rotation'] as num?)?.toInt() ?? 0,
        durationMs: (raw['durationMs'] as num?)?.toInt() ?? 0,
        fps: (raw['fps'] as num?)?.toDouble() ?? 30.0,
      );
    } catch (e) {
      debugPrint('[VideoFrameExtractor] getVideoInfo failed: $e');
      return null;
    }
  }

  static Future<DecodedVideoFramesResult> decodeTimedFrames({
    required String videoPath,
    required String outDir,
    int frameStride = 1,
    int maxSide = 640,
    int maxFrames = 1500,
    void Function(double progress)? onProgress,
  }) async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('当前平台暂不支持视频逐帧解码');
    }
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'decodeProgress' && call.arguments is num) {
        onProgress?.call((call.arguments as num).toDouble());
      }
      return null;
    });
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'decodeTimedFrames',
        {
          'videoPath': videoPath,
          'outDir': outDir,
          'frameStride': frameStride,
          'maxSide': maxSide,
          'maxFrames': maxFrames,
        },
      );
      if (raw == null) {
        throw StateError('视频逐帧解码无返回');
      }
      final framesRaw = (raw['frames'] as List?) ?? const [];
      final frames = <TimedVideoFrame>[];
      for (final item in framesRaw) {
        if (item is Map) {
          final p = item['path'] as String?;
          final t = (item['timeUs'] as num?)?.toInt() ?? 0;
          if (p != null && p.isNotEmpty) {
            frames.add(TimedVideoFrame(path: p, timeUs: t));
          }
        }
      }
      return DecodedVideoFramesResult(
        width: (raw['width'] as num?)?.toInt() ?? 0,
        height: (raw['height'] as num?)?.toInt() ?? 0,
        durationUs: (raw['durationUs'] as num?)?.toInt() ?? 0,
        fps: (raw['fps'] as num?)?.toDouble() ?? 30.0,
        totalFrames: (raw['totalFrames'] as num?)?.toInt() ?? 0,
        cancelled: raw['cancelled'] as bool? ?? false,
        frames: frames,
      );
    } finally {
      _channel.setMethodCallHandler(null);
    }
  }

  static Future<void> cancelDecode() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('cancelDecode');
    } catch (_) {}
  }
}
