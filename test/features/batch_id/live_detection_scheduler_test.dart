import 'dart:typed_data';

import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/batch_id/live_detection_scheduler.dart';
import 'package:birdnet_live/features/batch_id/osea_image_engine.dart';
import 'package:flutter_test/flutter_test.dart';

BatchDetection _det(
  double l,
  double t,
  double r,
  double b, {
  double detScore = 0.9,
  double clsConf = 0.85,
  String zh = '白头鹎',
}) {
  return BatchDetection(
    left: l,
    top: t,
    right: r,
    bottom: b,
    detectorScore: detScore,
    hits: [
      BatchSpeciesHit(
        scientificName: 'Pycnonotus sinensis',
        commonNameEn: 'Light-vented Bulbul',
        commonNameZh: zh,
        confidence: clsConf,
      ),
    ],
  );
}

void main() {
  group('computeLumaMad', () {
    test('returns 255 when previous grid is null or mismatched', () {
      final curr = Uint8List.fromList([10, 20, 30]);
      expect(computeLumaMad(null, curr), 255.0);
      expect(computeLumaMad(Uint8List(2), curr), 255.0);
    });

    test('computes exact mean absolute difference', () {
      final prev = Uint8List.fromList([10, 20, 30, 40]);
      final curr = Uint8List.fromList([14, 18, 36, 40]);
      expect(computeLumaMad(prev, curr), closeTo((4 + 2 + 6 + 0) / 4.0, 1e-6));
    });
  });

  group('LiveDetectionScheduler', () {
    test('staggers single extra stages instead of running all at once', () {
      final s = LiveDetectionScheduler();
      final picked = <DetectionCascade?>[];
      for (var i = 0; i < 10; i++) {
        picked.add(s.pickExtraStageAfterFullMiss());
        s.recordOutcome(detected: false, stage: 'none');
      }
      expect(picked[0], isNull);
      expect(picked[1], isNull);
      expect(picked[2], DetectionCascade.paddedOnly); // miss 3
      expect(picked[3], isNull);
      expect(picked[4], isNull);
      expect(picked[5], DetectionCascade.grid2x2Only); // miss 6
      expect(picked[6], isNull);
      expect(picked[7], isNull);
      expect(picked[8], isNull);
      expect(picked[9], DetectionCascade.grid3x3Only); // miss 10
    });

    test('keeps winning fallback stage sticky and clears after 2 misses', () {
      final s = LiveDetectionScheduler();
      s.recordOutcome(detected: true, stage: 'p3_2x2');
      expect(s.stickyStage, DetectionCascade.grid2x2Only);
      expect(s.pickExtraStageAfterFullMiss(), DetectionCascade.grid2x2Only);

      s.recordOutcome(detected: false, stage: 'extras_none');
      expect(s.stickyStage, DetectionCascade.grid2x2Only);

      s.recordOutcome(detected: false, stage: 'extras_none');
      expect(s.stickyStage, isNull);
    });

    test('backs off on static empty scenes and wakes up on motion', () {
      final s = LiveDetectionScheduler();
      for (var i = 0; i < LiveDetectionScheduler.idleAfterMisses; i++) {
        s.recordOutcome(detected: false, stage: 'none');
      }
      expect(
        s.nextMinInterval(lastFrameMs: 100, motionDetected: false),
        const Duration(milliseconds: LiveDetectionScheduler.idleIntervalMs),
      );
      expect(
        s.nextMinInterval(lastFrameMs: 100, motionDetected: true),
        const Duration(milliseconds: LiveDetectionScheduler.baseIntervalMs),
      );
      // Heavy frame applies thermal duty-cycle cooldown.
      expect(
        s.nextMinInterval(lastFrameMs: 1000, motionDetected: true),
        const Duration(milliseconds: 1350),
      );
    });

    test('a heavy frame always gets idle time, even with motion', () {
      final scheduler = LiveDetectionScheduler();
      for (final ms in [160, 220, 500, 1500, 3000]) {
        final interval = scheduler.nextMinInterval(
          lastFrameMs: ms.toDouble(),
          motionDetected: true,
        );
        expect(
          interval.inMilliseconds - ms,
          greaterThanOrEqualTo((ms * 0.35).floor().clamp(0, 600)),
        );
      }
    });

    test('battery saver and heat throttle live inference and skip extras', () {
      final scheduler = LiveDetectionScheduler();
      for (final power in [CameraPowerState.reduced, CameraPowerState.hot]) {
        expect(power.allowExtras, isFalse);
        expect(
          scheduler
              .nextMinInterval(
                lastFrameMs: 100,
                motionDetected: true,
                power: power,
              )
              .inMilliseconds,
          power == CameraPowerState.reduced ? 500 : 1000,
        );
      }
      expect(CameraPowerState.paused.canAnalyze, isFalse);
      expect(CameraPowerState.normal.allowExtras, isTrue);
    });

    test('reuses stationary high-confidence classifications up to maxReuseFrames', () {
      final s = LiveDetectionScheduler();
      final initial = _det(0.20, 0.20, 0.60, 0.60, clsConf: 0.85);
      s.updateClassificationCache(
        reusedDetections: const [],
        freshDetections: [initial],
      );

      // Slightly shifted box (high IoU > reuseIouThreshold) reuses hits up to
      // maxReuseFrames times, then refreshes.
      for (var step = 0; step < LiveDetectionScheduler.maxReuseFrames; step++) {
        final shifted = (
          left: 0.205,
          top: 0.205,
          right: 0.605,
          bottom: 0.605,
          score: 0.92,
        );
        final p = s.partitionForClassification([shifted]);
        expect(p.reused, hasLength(1));
        expect(p.toClassify, isEmpty);
        expect(p.reused.first.left, closeTo(0.205, 1e-6));
        s.updateClassificationCache(
          reusedDetections: p.reused,
          freshDetections: const [],
        );
      }

      // Next frame past maxReuseFrames must re-classify.
      final pNext = s.partitionForClassification([
        (left: 0.205, top: 0.205, right: 0.605, bottom: 0.605, score: 0.92),
      ]);
      expect(pNext.reused, isEmpty);
      expect(pNext.toClassify, hasLength(1));
    });

    test('does not reuse low-confidence or moved boxes', () {
      final s = LiveDetectionScheduler();
      s.updateClassificationCache(
        reusedDetections: const [],
        freshDetections: [
          _det(0.10, 0.10, 0.40, 0.40, clsConf: 0.40),
          _det(0.50, 0.50, 0.80, 0.80, clsConf: 0.90),
        ],
      );

      final p = s.partitionForClassification([
        // Matches low-confidence box -> must re-classify.
        (left: 0.10, top: 0.10, right: 0.40, bottom: 0.40, score: 0.9),
        // Moved far away from high-confidence box -> must re-classify.
        (left: 0.65, top: 0.65, right: 0.95, bottom: 0.95, score: 0.9),
      ]);
      expect(p.reused, isEmpty);
      expect(p.toClassify, hasLength(2));
    });

    test('throttles steady-state locked frames to 320 ms when still and wakes on motion', () {
      final s = LiveDetectionScheduler();
      expect(
        s.nextMinInterval(
          lastFrameMs: 80,
          motionDetected: false,
          stableLocked: true,
        ),
        const Duration(
          milliseconds: LiveDetectionScheduler.stableLockedIntervalMs,
        ),
      );
      expect(
        s.nextMinInterval(
          lastFrameMs: 80,
          motionDetected: true,
          stableLocked: true,
        ),
        const Duration(milliseconds: LiveDetectionScheduler.baseIntervalMs),
      );
    });

    test('smoothDetections applies EMA blending across matched boxes and resets on clear', () {
      final s = LiveDetectionScheduler();
      final f1 = [_det(0.20, 0.20, 0.60, 0.60, clsConf: 0.80)];
      final out1 = s.smoothDetections(f1);
      expect(out1.first.confidence, closeTo(0.80, 1e-6));

      final f2 = [_det(0.21, 0.20, 0.61, 0.60, clsConf: 0.40)];
      final out2 = s.smoothDetections(f2);
      const alpha = LiveDetectionScheduler.temporalSmoothAlpha;
      expect(out2.first.confidence, closeTo(alpha * 0.40 + (1 - alpha) * 0.80, 1e-6));

      s.clearClassificationCache();
      final out3 = s.smoothDetections(f2);
      expect(out3.first.confidence, closeTo(0.40, 1e-6));
    });
  });
}
