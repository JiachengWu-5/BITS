import 'dart:math' as math;
import 'dart:typed_data';

import 'batch_record.dart';
import 'osea_image_engine.dart';

/// Mean absolute difference in `[0.0, 255.0]` between two subsampled luma grids.
///
/// Returns `255.0` when [prev] is missing or shapes differ so the first frame
/// is always treated as containing motion.
double computeLumaMad(Uint8List? prev, Uint8List curr) {
  if (prev == null || prev.length != curr.length || curr.isEmpty) {
    return 255.0;
  }
  var sum = 0;
  for (var i = 0; i < curr.length; i++) {
    final diff = curr[i] - prev[i];
    sum += diff < 0 ? -diff : diff;
  }
  return sum / curr.length;
}

class _CachedBox {
  _CachedBox({
    required this.box,
    required this.hits,
    required this.rawHits,
    required this.reuseCount,
  });

  final DetBox box;
  final List<BatchSpeciesHit> hits;
  final List<BatchSpeciesHit> rawHits;
  final int reuseCount;
}

/// The preview stays active even when automatic analysis is suspended.
enum CameraPowerState {
  normal(0),
  reduced(500),
  hot(1000),
  paused(0);

  const CameraPowerState(this.minStartIntervalMs);
  final int minStartIntervalMs;

  bool get allowExtras => this == normal;
  bool get canAnalyze => this != paused;
}

/// Adaptive thermal/power scheduler for live camera bird marking.
///
/// Combines three mechanisms to keep CPU usage, heat, and battery drain low
/// without sacrificing responsiveness when a bird is in view:
/// 1. **Adaptive frame interval**: slows down on static empty scenes and
///    enforces a short duty-cycle cooldown after heavy frames.
/// 2. **Incremental extra-stage cascade**: replaces running all 14 padded +
///    tiled SSD passes on every empty frame with one staggered fallback pass
///    at a time (while keeping a winning fallback stage sticky).
/// 3. **Stationary classification cache**: skips re-running the 27 MB species
///    classifier on high-confidence boxes that barely moved.
class LiveDetectionScheduler {
  /// Target active interval (~5 FPS) when a bird is present or scene changes.
  static const int baseIntervalMs = 200;

  /// Relaxed interval (~3.1 FPS) when a stationary bird is locked on cached
  /// classification with minimal scene motion.
  static const int stableLockedIntervalMs = 320;

  /// Relaxed interval (~2.2 FPS) for static scenes with no recent detections.
  static const int idleIntervalMs = 450;

  /// Upper cap on additional idle time after a very slow frame.
  static const int maxCooldownMs = 600;

  /// Consecutive full-image misses before entering relaxed idle polling.
  static const int idleAfterMisses = 6;

  /// Luma-grid MAD above this threshold wakes the scheduler back to active FPS.
  static const double motionThresholdMad = 6.0;

  /// Minimum idle gap relative to the previous frame's compute time to prevent
  /// sustained 100% SoC duty cycle.
  static const double cooldownDutyFactor = 0.35;

  /// Minimum IoU with a cached box to reuse its classification.
  static const double reuseIouThreshold = 0.72;

  /// Minimum top-1 confidence required to cache/reuse a box's classification.
  static const double reuseMinConfidence = 0.65;

  /// Maximum consecutive frames a box may reuse cached hits before refreshing.
  static const int maxReuseFrames = 5;

  /// Weight of the current frame in temporal EMA confidence smoothing.
  static const double temporalSmoothAlpha = 0.65;

  /// Minimum IoU to associate a box with the previous frame's smoothed hit.
  static const double temporalMatchIou = 0.45;

  static const int _stickyClearAfterMisses = 2;
  static const List<DetectionCascade> _longMissCycle = [
    DetectionCascade.paddedOnly,
    DetectionCascade.grid2x2Only,
    DetectionCascade.paddedOnly,
    DetectionCascade.grid3x3Only,
  ];

  int _consecutiveMisses = 0;
  DetectionCascade? _stickyStage;
  int _stickyMisses = 0;
  final List<_CachedBox> _cache = [];
  List<BatchDetection> _prevSmoothed = const [];

  int get consecutiveMisses => _consecutiveMisses;
  DetectionCascade? get stickyStage => _stickyStage;

  /// Start-to-start interval. A frame that took longer than the target
  /// interval still needs a recovery period after its last inference.
  Duration nextMinInterval({
    required double lastFrameMs,
    required bool motionDetected,
    bool stableLocked = false,
    CameraPowerState power = CameraPowerState.normal,
  }) {
    final isIdle =
        !motionDetected &&
        _consecutiveMisses >= idleAfterMisses &&
        _stickyStage == null;
    final isStableLocked =
        !motionDetected && stableLocked && _stickyStage == null;
    final targetMs = isIdle
        ? idleIntervalMs
        : (isStableLocked ? stableLockedIntervalMs : baseIntervalMs);
    final cooldownMs = math.min(
      (lastFrameMs * cooldownDutyFactor).ceil(),
      maxCooldownMs,
    );
    final effectiveMs = math.max(
      math.max(targetMs, power.minStartIntervalMs),
      lastFrameMs.ceil() + cooldownMs,
    );
    return Duration(milliseconds: effectiveMs);
  }

  /// Picks at most ONE extra detection stage to try after a full-image miss,
  /// or `null` to skip extras on this frame.
  DetectionCascade? pickExtraStageAfterFullMiss() {
    final sticky = _stickyStage;
    if (sticky != null) return sticky;

    final miss = _consecutiveMisses + 1;
    if (miss == 3) return DetectionCascade.paddedOnly;
    if (miss == 6) return DetectionCascade.grid2x2Only;
    if (miss == 10) return DetectionCascade.grid3x3Only;
    if (miss > 10 && (miss - 10) % 4 == 0) {
      final idx = ((miss - 10) ~/ 4) % _longMissCycle.length;
      return _longMissCycle[idx];
    }
    return null;
  }

  /// Updates miss/sticky-stage state after a frame's detection pass finishes.
  void recordOutcome({required bool detected, required String stage}) {
    if (detected) {
      if (stage == 'p1_full') {
        _consecutiveMisses = 0;
        _stickyStage = null;
        _stickyMisses = 0;
      } else {
        _consecutiveMisses++;
        _stickyStage = _cascadeForStage(stage);
        _stickyMisses = 0;
      }
      return;
    }

    _consecutiveMisses++;
    if (_stickyStage != null) {
      _stickyMisses++;
      if (_stickyMisses >= _stickyClearAfterMisses) {
        _stickyStage = null;
        _stickyMisses = 0;
      }
    }
  }

  static DetectionCascade? _cascadeForStage(String stage) {
    switch (stage) {
      case 'p2_pad':
        return DetectionCascade.paddedOnly;
      case 'p3_2x2':
        return DetectionCascade.grid2x2Only;
      case 'p4_3x3':
        return DetectionCascade.grid3x3Only;
      default:
        return null;
    }
  }

  /// Splits [boxes] into detections whose cached species hits can be reused
  /// (with their fresh box coordinates) and boxes that need fresh CNN
  /// classification.
  ({List<BatchDetection> reused, List<DetBox> toClassify})
  partitionForClassification(List<DetBox> boxes) {
    final reused = <BatchDetection>[];
    final toClassify = <DetBox>[];
    final usedCache = List<bool>.filled(_cache.length, false);

    for (final box in boxes) {
      var bestIdx = -1;
      var bestIou = 0.0;
      for (var i = 0; i < _cache.length; i++) {
        if (usedCache[i]) continue;
        final cached = _cache[i];
        if (cached.reuseCount >= maxReuseFrames) continue;
        final conf = cached.hits.isEmpty ? 0.0 : cached.hits.first.confidence;
        if (conf < reuseMinConfidence) continue;
        final iou = OseaImageEngine.boxOverlapMetrics(cached.box, box).iou;
        if (iou >= reuseIouThreshold && iou > bestIou) {
          bestIou = iou;
          bestIdx = i;
        }
      }

      if (bestIdx >= 0) {
        usedCache[bestIdx] = true;
        final cached = _cache[bestIdx];
        reused.add(
          BatchDetection(
            left: box.left.clamp(0.0, 1.0),
            top: box.top.clamp(0.0, 1.0),
            right: box.right.clamp(0.0, 1.0),
            bottom: box.bottom.clamp(0.0, 1.0),
            detectorScore: box.score,
            hits: cached.hits,
            rawHits: cached.rawHits,
          ),
        );
        // Update stored reuseCount in place for updateClassificationCache.
        _cache[bestIdx] = _CachedBox(
          box: box,
          hits: cached.hits,
          rawHits: cached.rawHits,
          reuseCount: cached.reuseCount + 1,
        );
      } else {
        toClassify.add(box);
      }
    }

    return (reused: reused, toClassify: toClassify);
  }

  /// Replaces the classification cache with the current frame's final
  /// detections.
  ///
  /// [reusedDetections] entries retain their incremented `reuseCount` from
  /// [partitionForClassification]; [freshDetections] start at `reuseCount = 0`.
  void updateClassificationCache({
    required List<BatchDetection> reusedDetections,
    required List<BatchDetection> freshDetections,
  }) {
    final prev = List<_CachedBox>.of(_cache);
    _cache.clear();

    for (final d in reusedDetections) {
      final box = (
        top: d.top,
        left: d.left,
        bottom: d.bottom,
        right: d.right,
        score: d.detectorScore,
      );
      var count = 1;
      for (final p in prev) {
        if (identical(p.hits, d.hits)) {
          count = p.reuseCount;
          break;
        }
      }
      _cache.add(
        _CachedBox(
          box: box,
          hits: d.hits,
          rawHits: d.rawHits,
          reuseCount: count,
        ),
      );
    }

    for (final d in freshDetections) {
      if (d.confidence < reuseMinConfidence) continue;
      _cache.add(
        _CachedBox(
          box: (
            top: d.top,
            left: d.left,
            bottom: d.bottom,
            right: d.right,
            score: d.detectorScore,
          ),
          hits: d.hits,
          rawHits: d.rawHits,
          reuseCount: 0,
        ),
      );
    }
  }

  /// Applies lightweight temporal EMA smoothing across consecutive frames for
  /// matched boxes (`IoU >= temporalMatchIou`) to reduce single-frame label
  /// flicker on live video.
  List<BatchDetection> smoothDetections(List<BatchDetection> current) {
    if (current.isEmpty) {
      _prevSmoothed = const [];
      return const [];
    }
    final prev = _prevSmoothed;
    final usedPrev = List<bool>.filled(prev.length, false);
    final out = <BatchDetection>[];
    const alpha = temporalSmoothAlpha;
    const invAlpha = 1.0 - alpha;

    for (final det in current) {
      final currBox = (
        top: det.top,
        left: det.left,
        bottom: det.bottom,
        right: det.right,
        score: det.detectorScore,
      );
      var bestIdx = -1;
      var bestIou = 0.0;
      for (var i = 0; i < prev.length; i++) {
        if (usedPrev[i]) continue;
        final p = prev[i];
        final prevBox = (
          top: p.top,
          left: p.left,
          bottom: p.bottom,
          right: p.right,
          score: p.detectorScore,
        );
        final iou = OseaImageEngine.boxOverlapMetrics(prevBox, currBox).iou;
        if (iou >= temporalMatchIou && iou > bestIou) {
          bestIou = iou;
          bestIdx = i;
        }
      }

      if (bestIdx < 0 || det.hits.isEmpty) {
        out.add(det);
        continue;
      }

      usedPrev[bestIdx] = true;
      final matchedPrev = prev[bestIdx];
      final bySpecies = <String, ({BatchSpeciesHit hit, double conf})>{};

      for (final h in det.hits) {
        bySpecies[h.scientificName] = (hit: h, conf: h.confidence * alpha);
      }
      for (final h in matchedPrev.hits) {
        final existing = bySpecies[h.scientificName];
        if (existing != null) {
          bySpecies[h.scientificName] = (
            hit: existing.hit,
            conf: existing.conf + h.confidence * invAlpha,
          );
        } else {
          bySpecies[h.scientificName] = (hit: h, conf: h.confidence * invAlpha);
        }
      }

      final blended = bySpecies.values.toList()
        ..sort((a, b) => b.conf.compareTo(a.conf));
      final topHits = [
        for (final entry in blended.take(5))
          BatchSpeciesHit(
            scientificName: entry.hit.scientificName,
            commonNameEn: entry.hit.commonNameEn,
            commonNameZh: entry.hit.commonNameZh,
            confidence: entry.conf,
            modelIndex: entry.hit.modelIndex,
          ),
      ];
      out.add(
        BatchDetection(
          left: det.left,
          top: det.top,
          right: det.right,
          bottom: det.bottom,
          detectorScore: det.detectorScore,
          hits: topHits,
          rawHits: det.rawHits,
        ),
      );
    }

    _prevSmoothed = out;
    return out;
  }

  /// Clears only the box classification cache and temporal smoothing history
  /// (e.g. when the region filter changes or the frame is empty).
  void clearClassificationCache() {
    _cache.clear();
    _prevSmoothed = const [];
  }

  /// Resets all scheduler state (e.g. on camera switch).
  void reset() {
    _consecutiveMisses = 0;
    _stickyStage = null;
    _stickyMisses = 0;
    _cache.clear();
    _prevSmoothed = const [];
  }
}
