import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart' show compute;
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../shared/providers/detection_label_style_provider.dart';
import 'batch_record.dart';
import 'live_detection_scheduler.dart';
import 'live_recording_labeler.dart';
import 'osea_image_engine.dart';
import 'region_distribution.dart';
import 'rgb_image_ops.dart';
import 'video_frame_extractor.dart';
import 'visual_geo_prior.dart';

enum VideoAnnotateDensity {
  everyFrame,
  smooth10fps,
  fast5fps,
}

extension VideoAnnotateDensityLabel on VideoAnnotateDensity {
  String get labelZh => switch (this) {
        VideoAnnotateDensity.everyFrame => '逐帧 1:1',
        VideoAnnotateDensity.smooth10fps => '流畅 10fps',
        VideoAnnotateDensity.fast5fps => '快速 5fps',
      };
}

enum VideoClassifyQuality {
  tracked,
  perFrame,
}

extension VideoClassifyQualityLabel on VideoClassifyQuality {
  String get labelZh => switch (this) {
        VideoClassifyQuality.tracked => '追踪复用（推荐）',
        VideoClassifyQuality.perFrame => '逐帧精判（慢）',
      };
}

enum VideoAnnotateStage {
  decoding,
  detecting,
  burning,
}

class VideoAnnotateProgress {
  const VideoAnnotateProgress({
    required this.stage,
    required this.progress,
    this.processedFrames = 0,
    this.totalFrames = 0,
    this.latestSpecies,
  });

  final VideoAnnotateStage stage;
  final double progress;
  final int processedFrames;
  final int totalFrames;
  final String? latestSpecies;
}

class VideoAnnotateResult {
  const VideoAnnotateResult({
    required this.inputPath,
    required this.outputPath,
    required this.style,
    required this.density,
    required this.quality,
    required this.annotatedFrames,
    required this.detectedFrames,
    required this.width,
    required this.height,
    required this.durationMs,
    required this.topHits,
    required this.bestDetections,
  });

  final String inputPath;
  final String outputPath;
  final DetectionLabelStyle style;
  final VideoAnnotateDensity density;
  final VideoClassifyQuality quality;
  final int annotatedFrames;
  final int detectedFrames;
  final int width;
  final int height;
  final int durationMs;
  final List<BatchSpeciesHit> topHits;
  final List<BatchDetection> bestDetections;
}

RgbBuffer _decodeFrameRgb(String path) {
  final bytes = File(path).readAsBytesSync();
  final decoded = img.decodeImage(bytes);
  if (decoded == null) {
    throw const FormatException('Failed to decode extracted video frame');
  }
  return rgbBufferFromImage(decoded);
}

/// Pure testable helpers for per-frame video annotation.
abstract final class VideoLabelHelper {
  /// Computes the integer `frameStride` keeping decoded frames `<= maxFrames`.
  static int computeFrameStride({
    required double sourceFps,
    required VideoAnnotateDensity density,
    required int durationMs,
    int maxFrames = 1500,
  }) {
    final safeFps = (sourceFps > 0.5 && sourceFps <= 240.0) ? sourceFps : 30.0;
    var stride = switch (density) {
      VideoAnnotateDensity.everyFrame => 1,
      VideoAnnotateDensity.smooth10fps => math.max(1, (safeFps / 10.0).round()),
      VideoAnnotateDensity.fast5fps => math.max(1, (safeFps / 5.0).round()),
    };
    if (durationMs > 0 && maxFrames > 0) {
      final totalEst = ((durationMs / 1000.0) * safeFps).ceil();
      final minStrideForCap = (totalEst / maxFrames).ceil();
      if (minStrideForCap > stride) stride = minStrideForCap;
    }
    return math.max(1, stride);
  }

  /// Logical canvas size preserving video aspect ratio with shorter side `420`.
  static Size computeLogicalPreviewSize(int width, int height) {
    final w = width > 0 ? width.toDouble() : 1080.0;
    final h = height > 0 ? height.toDouble() : 1920.0;
    final shortest = math.min(w, h);
    final k = 420.0 / shortest;
    return Size(w * k, h * k);
  }

  /// Bridges short empty gaps (`<= maxGapFrames`) between detected frames by
  /// carrying forward the last detection so boxes do not flicker on brief blur.
  static List<LiveOverlaySample> bridgeShortDropouts(
    List<LiveOverlaySample> samples, {
    int maxGapFrames = 2,
  }) {
    if (samples.length < 3 || maxGapFrames <= 0) {
      return List<LiveOverlaySample>.of(samples);
    }
    final out = List<LiveOverlaySample>.of(samples);
    var i = 0;
    while (i < out.length) {
      if (out[i].detections.isNotEmpty) {
        i++;
        continue;
      }
      var j = i;
      while (j < out.length && out[j].detections.isEmpty) {
        j++;
      }
      final gapLen = j - i;
      if (i > 0 && j < out.length && gapLen <= maxGapFrames) {
        final carry = out[i - 1];
        for (var k = i; k < j; k++) {
          out[k] = LiveOverlaySample(
            timeUs: out[k].timeUs,
            detections: carry.detections,
            style: carry.style,
          );
        }
      }
      i = j;
    }
    return out;
  }

  /// Aggregates species hits (max confidence per scientific name) and returns
  /// the strongest frame's detections for thumbnail/preview metadata.
  static ({List<BatchSpeciesHit> topHits, List<BatchDetection> bestDetections})
      aggregateVideoHits(List<LiveOverlaySample> samples) {
    final bestBySci = <String, BatchSpeciesHit>{};
    List<BatchDetection> bestFrame = const [];
    var bestScore = -1.0;

    for (final s in samples) {
      for (final d in s.detections) {
        final h = d.bestHit;
        if (h != null && h.scientificName.isNotEmpty) {
          final prev = bestBySci[h.scientificName];
          if (prev == null || h.confidence > prev.confidence) {
            bestBySci[h.scientificName] = h.seenAt(s.timeUs ~/ 1000);
          }
        }
        final frameScore = d.confidence * 0.7 + d.detectorScore * 0.3;
        if (frameScore > bestScore) {
          bestScore = frameScore;
          bestFrame = s.detections;
        }
      }
    }

    final hits = bestBySci.values.toList()
      ..sort((a, b) => b.confidence.compareTo(a.confidence));
    return (topHits: hits.take(8).toList(), bestDetections: bestFrame);
  }
}

/// Offline per-frame video bird detection, classification, and overlay burning.
class VideoFrameLabeler {
  VideoFrameLabeler._();

  static Future<VideoAnnotateResult> annotateVideo({
    required String inputPath,
    required DetectionLabelStyle style,
    VideoAnnotateDensity density = VideoAnnotateDensity.everyFrame,
    VideoClassifyQuality quality = VideoClassifyQuality.tracked,
    double? regionLat,
    double? regionLng,
    GeoPriorType priorType = GeoPriorType.spatiotemporal,
    int? manualWeek,
    int maxFrames = 1500,
    void Function(VideoAnnotateProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    bool cancelled() => isCancelled?.call() ?? false;

    final info = await VideoFrameExtractor.getVideoInfo(inputPath);
    final stride = VideoLabelHelper.computeFrameStride(
      sourceFps: info?.fps ?? 30.0,
      density: density,
      durationMs: info?.durationMs ?? 0,
      maxFrames: maxFrames,
    );

    final tmp = await getTemporaryDirectory();
    final workDir = await Directory(
      p.join(tmp.path, 'video_annotate_${DateTime.now().millisecondsSinceEpoch}'),
    ).create(recursive: true);

    final engine = OseaImageEngine();
    final geoPrior = VisualGeoPrior();
    final scheduler = LiveDetectionScheduler();

    try {
      // Stage 1: Sequential MediaCodec decode to timed JPEG frames.
      onProgress?.call(
        const VideoAnnotateProgress(
          stage: VideoAnnotateStage.decoding,
          progress: 0.0,
        ),
      );
      final decoded = await VideoFrameExtractor.decodeTimedFrames(
        videoPath: inputPath,
        outDir: workDir.path,
        frameStride: stride,
        maxSide: quality == VideoClassifyQuality.perFrame ? 960 : 640,
        maxFrames: maxFrames,
        onProgress: (pVal) {
          onProgress?.call(
            VideoAnnotateProgress(
              stage: VideoAnnotateStage.decoding,
              progress: 0.25 * pVal.clamp(0.0, 1.0),
            ),
          );
        },
      );
      if (cancelled() || decoded.cancelled) {
        throw StateError('已取消标注');
      }
      if (decoded.frames.isEmpty) {
        throw StateError('未能从视频中解码出任何画面帧');
      }

      // Stage 2: Load OSEA + optional spatiotemporal prior and analyze frames.
      await engine.load();
      if (regionLat != null && regionLng != null) {
        try {
          final bonuses = await geoPrior.bonusesFor(
            lat: regionLat,
            lng: regionLng,
            dateTime: DateTime.now(),
            priorType: priorType,
            weekOverride: manualWeek,
          );
          if (bonuses != null && bonuses.isNotEmpty) {
            engine.classPriorBonuses = bonuses;
          }
        } catch (_) {}
      }

      final rawSamples = <LiveOverlaySample>[];
      final total = decoded.frames.length;
      String? latestSpecies;
      var detectedFrames = 0;

      for (var i = 0; i < total; i++) {
        if (cancelled()) {
          throw StateError('已取消标注');
        }
        final frame = decoded.frames[i];
        List<BatchDetection> frameDets = const [];

        if (quality == VideoClassifyQuality.perFrame) {
          final bytes = await File(frame.path).readAsBytes();
          final res = await engine.identify(bytes);
          frameDets = OseaImageEngine.suppressDuplicateDetections(
            res.detections,
          );
        } else {
          final rgb = await compute(_decodeFrameRgb, frame.path);
          final detRes = await engine.detectRgb(
            rgb,
            detectorFrame: rgb,
            cascade: DetectionCascade.fullImageOnly,
            detectorMaxSide: 320,
            paddedFallback: true,
          );
          if (detRes.boxes.isNotEmpty) {
            scheduler.recordOutcome(detected: true, stage: detRes.stage);
            final limited = detRes.boxes.length > OseaImageEngine.maxBoxesPerImage
                ? detRes.boxes.sublist(0, OseaImageEngine.maxBoxesPerImage)
                : detRes.boxes;
            final part = scheduler.partitionForClassification(limited);
            final fresh = <BatchDetection>[];
            for (final box in part.toClassify) {
              fresh.add(
                await engine.classifyBoxRgb(
                  rgb,
                  box,
                  gammas: const [1.0],
                  computeRawHits: false,
                ),
              );
            }
            scheduler.updateClassificationCache(
              reusedDetections: part.reused,
              freshDetections: fresh,
            );
            final merged = <BatchDetection>[
              ...part.reused,
              ...fresh,
            ]..sort((a, b) => b.detectorScore.compareTo(a.detectorScore));
            frameDets = scheduler.smoothDetections(
              OseaImageEngine.suppressDuplicateDetections(merged),
            );
          } else {
            scheduler.recordOutcome(detected: false, stage: detRes.stage);
            scheduler.clearClassificationCache();
          }
        }

        if (frameDets.isNotEmpty) {
          detectedFrames++;
          latestSpecies = frameDets.first.bestHit?.displayName ?? latestSpecies;
        }
        rawSamples.add(
          LiveOverlaySample(
            timeUs: frame.timeUs,
            detections: frameDets,
            style: style,
          ),
        );

        onProgress?.call(
          VideoAnnotateProgress(
            stage: VideoAnnotateStage.detecting,
            progress: 0.25 + 0.45 * ((i + 1) / total),
            processedFrames: i + 1,
            totalFrames: total,
            latestSpecies: latestSpecies,
          ),
        );
      }

      if (cancelled()) {
        throw StateError('已取消标注');
      }

      final smoothedSamples = VideoLabelHelper.bridgeShortDropouts(
        rawSamples,
        maxGapFrames: density == VideoAnnotateDensity.everyFrame ? 2 : 1,
      );
      final aggregated = VideoLabelHelper.aggregateVideoHits(smoothedSamples);

      // Stage 3: Burn timed overlays into H.264 MP4 preserving original audio.
      final docs = await getApplicationDocumentsDirectory();
      final outDir = Directory(p.join(docs.path, 'labeled_videos'));
      await outDir.create(recursive: true);
      final stem = p.basenameWithoutExtension(inputPath);
      final outPath = p.join(
        outDir.path,
        '${stem}_${style.name}_${DateTime.now().millisecondsSinceEpoch}.mp4',
      );
      final previewSize = VideoLabelHelper.computeLogicalPreviewSize(
        decoded.width > 0 ? decoded.width : (info?.width ?? 1080),
        decoded.height > 0 ? decoded.height : (info?.height ?? 1920),
      );

      await LiveRecordingLabeler.burn(
        inputPath: inputPath,
        outputPath: outPath,
        samples: smoothedSamples,
        previewSize: previewSize,
        onProgress: (burnP) {
          onProgress?.call(
            VideoAnnotateProgress(
              stage: VideoAnnotateStage.burning,
              progress: 0.70 + 0.30 * burnP.clamp(0.0, 1.0),
              processedFrames: total,
              totalFrames: total,
              latestSpecies: latestSpecies,
            ),
          );
        },
      );

      return VideoAnnotateResult(
        inputPath: inputPath,
        outputPath: outPath,
        style: style,
        density: density,
        quality: quality,
        annotatedFrames: total,
        detectedFrames: detectedFrames,
        width: decoded.width > 0 ? decoded.width : (info?.width ?? 0),
        height: decoded.height > 0 ? decoded.height : (info?.height ?? 0),
        durationMs: decoded.durationUs > 0
            ? (decoded.durationUs ~/ 1000)
            : (info?.durationMs ?? 0),
        topHits: aggregated.topHits,
        bestDetections: aggregated.bestDetections,
      );
    } finally {
      await engine.dispose();
      await geoPrior.dispose();
      try {
        if (await workDir.exists()) await workDir.delete(recursive: true);
      } catch (_) {}
    }
  }
}
