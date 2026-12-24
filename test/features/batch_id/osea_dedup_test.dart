import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/batch_id/osea_image_engine.dart';
import 'package:birdnet_live/features/batch_id/region_distribution.dart';
import 'package:birdnet_live/features/batch_id/shared_region.dart';
import 'package:flutter_test/flutter_test.dart';

BatchDetection _makeDet(
  double left,
  double top,
  double right,
  double bottom, {
  required double detScore,
  required int modelIndex,
  required double conf,
  String zh = '乌鸫',
}) {
  return BatchDetection(
    left: left,
    top: top,
    right: right,
    bottom: bottom,
    detectorScore: detScore,
    hits: [
      BatchSpeciesHit(
        scientificName: 'Species $modelIndex',
        commonNameEn: 'Species $modelIndex',
        commonNameZh: zh,
        confidence: conf,
        modelIndex: modelIndex,
      ),
    ],
  );
}

void main() {
  group('OseaImageEngine.suppressDuplicateBoxes', () {
    test('suppresses bulbul 3-box tiled duplicate to single highest-scoring box', () {
      const boxes = <DetBox>[
        (left: 0.4542, top: 0.4251, right: 0.5754, bottom: 0.8166, score: 0.975),
        (left: 0.4523, top: 0.4056, right: 0.5766, bottom: 0.7876, score: 0.854),
        (left: 0.4537, top: 0.3821, right: 0.5807, bottom: 0.5999, score: 0.500),
      ];
      final kept = OseaImageEngine.suppressDuplicateBoxes(boxes);
      expect(kept, hasLength(1));
      expect(kept.first.score, closeTo(0.975, 1e-6));
    });

    test('keeps nearby slightly-overlapping distinct birds (gzGood_DSC_0090 cranes)', () {
      const boxes = <DetBox>[
        (left: 0.8089, top: 0.2868, right: 0.9280, bottom: 0.5863, score: 0.966),
        (left: 0.3447, top: 0.2369, right: 0.6807, bottom: 0.4975, score: 0.957),
        (left: 0.3801, top: 0.4605, right: 0.5578, bottom: 0.6771, score: 0.927),
        (left: 0.0063, top: 0.5408, right: 0.2838, bottom: 0.7291, score: 0.617),
      ];
      final kept = OseaImageEngine.suppressDuplicateBoxes(boxes);
      expect(kept, hasLength(4));
    });

    test('keeps small foreground bird inside a much larger box (low IoU guard)', () {
      const boxes = <DetBox>[
        (left: 0.10, top: 0.10, right: 0.90, bottom: 0.90, score: 0.80),
        (left: 0.40, top: 0.40, right: 0.48, bottom: 0.48, score: 0.60),
      ];
      final kept = OseaImageEngine.suppressDuplicateBoxes(boxes);
      expect(kept, hasLength(2));
    });

    test('keeps two adjacent birds with modest overlap', () {
      const boxes = <DetBox>[
        (left: 0.10, top: 0.20, right: 0.45, bottom: 0.70, score: 0.90),
        (left: 0.35, top: 0.20, right: 0.70, bottom: 0.70, score: 0.85),
      ];
      final kept = OseaImageEngine.suppressDuplicateBoxes(boxes);
      expect(kept, hasLength(2));
    });
  });

  group('OseaImageEngine.suppressDuplicateDetections', () {
    test('drops partial overlap when classified as the same species', () {
      final dets = [
        _makeDet(0.10, 0.20, 0.70, 0.85, detScore: 0.92, modelIndex: 8758, conf: 0.88),
        _makeDet(0.25, 0.15, 0.90, 0.75, detScore: 0.78, modelIndex: 8758, conf: 0.65),
      ];
      final kept = OseaImageEngine.suppressDuplicateDetections(dets);
      expect(kept, hasLength(1));
      expect(kept.first.detectorScore, closeTo(0.92, 1e-6));
    });

    test('drops nested head/wing sub-box even when classified differently', () {
      final dets = [
        _makeDet(0.15, 0.15, 0.85, 0.85, detScore: 0.91, modelIndex: 8758, conf: 0.82),
        _makeDet(0.30, 0.20, 0.50, 0.42, detScore: 0.64, modelIndex: 8757, conf: 0.76, zh: '欧乌鸫'),
      ];
      final kept = OseaImageEngine.suppressDuplicateDetections(dets);
      expect(kept, hasLength(1));
      expect(kept.first.bestHit?.modelIndex, 8758);
    });

    test('keeps distinct nearby birds with different species', () {
      final dets = [
        _makeDet(0.10, 0.20, 0.45, 0.70, detScore: 0.90, modelIndex: 101, conf: 0.92),
        _makeDet(0.35, 0.20, 0.70, 0.70, detScore: 0.85, modelIndex: 202, conf: 0.89),
      ];
      final kept = OseaImageEngine.suppressDuplicateDetections(dets);
      expect(kept, hasLength(2));
    });

    test('keeps nested smaller bird when its confidence clearly exceeds outer box', () {
      final dets = [
        _makeDet(0.10, 0.10, 0.90, 0.90, detScore: 0.80, modelIndex: 101, conf: 0.55),
        _makeDet(0.38, 0.38, 0.52, 0.52, detScore: 0.68, modelIndex: 202, conf: 0.92),
      ];
      final kept = OseaImageEngine.suppressDuplicateDetections(dets);
      expect(kept, hasLength(2));
    });
  });

  group('OseaImageEngine.mergeTileSplitBoxes', () {
    test('merges close-up bird split across 2x2 horizontal seam (0.40/0.60)', () {
      const tiles = <TileDetBox>[
        (
          box: (left: 0.24, top: 0.30, right: 0.60, bottom: 0.56, score: 0.42),
          touchesLeftSeam: false,
          touchesRightSeam: true,
          touchesTopSeam: false,
          touchesBottomSeam: false,
        ),
        (
          box: (left: 0.40, top: 0.40, right: 0.84, bottom: 0.55, score: 0.39),
          touchesLeftSeam: true,
          touchesRightSeam: false,
          touchesTopSeam: false,
          touchesBottomSeam: false,
        ),
      ];
      final merged = OseaImageEngine.mergeTileSplitBoxes(tiles);
      expect(merged, hasLength(1));
      expect(merged.first.left, closeTo(0.24, 1e-6));
      expect(merged.first.right, closeTo(0.84, 1e-6));
      expect(merged.first.top, closeTo(0.30, 1e-6));
      expect(merged.first.bottom, closeTo(0.56, 1e-6));
      expect(merged.first.score, closeTo(0.42, 1e-6));
    });

    test('merges bird split across vertical tile seam', () {
      const tiles = <TileDetBox>[
        (
          box: (left: 0.30, top: 0.20, right: 0.65, bottom: 0.60, score: 0.50),
          touchesLeftSeam: false,
          touchesRightSeam: false,
          touchesTopSeam: false,
          touchesBottomSeam: true,
        ),
        (
          box: (left: 0.32, top: 0.40, right: 0.64, bottom: 0.82, score: 0.45),
          touchesLeftSeam: false,
          touchesRightSeam: false,
          touchesTopSeam: true,
          touchesBottomSeam: false,
        ),
      ];
      final merged = OseaImageEngine.mergeTileSplitBoxes(tiles);
      expect(merged, hasLength(1));
      expect(merged.first.top, closeTo(0.20, 1e-6));
      expect(merged.first.bottom, closeTo(0.82, 1e-6));
    });

    test('does not merge two distinct overlapping birds not meeting opposite seams', () {
      const tiles = <TileDetBox>[
        (
          box: (left: 0.10, top: 0.20, right: 0.45, bottom: 0.70, score: 0.90),
          touchesLeftSeam: false,
          touchesRightSeam: false,
          touchesTopSeam: false,
          touchesBottomSeam: false,
        ),
        (
          box: (left: 0.35, top: 0.20, right: 0.70, bottom: 0.70, score: 0.85),
          touchesLeftSeam: false,
          touchesRightSeam: false,
          touchesTopSeam: false,
          touchesBottomSeam: false,
        ),
      ];
      final merged = OseaImageEngine.mergeTileSplitBoxes(tiles);
      expect(merged, hasLength(2));
    });
  });

  group('OseaImageEngine.parseYoloV10Output', () {
    test('filters to COCO bird class 14, undoes letterbox padding, and drops invalid rows', () {
      // Simulate 1000x500 image letterboxed into 640x640 -> scale=0.64, padX=0, padY=160.
      final raw = <double>[
        // Valid bird: x=[128, 384] -> [0.2, 0.6]; y=[224, 352] -> [0.2, 0.6].
        128.0, 224.0, 384.0, 352.0, 0.88, 14.0,
        // Non-bird (COCO class 54 = donut): must be ignored.
        100.0, 200.0, 300.0, 400.0, 0.95, 54.0,
        // Low-score bird below minScore=0.25: must be ignored.
        128.0, 224.0, 384.0, 352.0, 0.19, 14.0,
        // Non-finite row: must be ignored.
        double.nan, 200.0, 300.0, 350.0, 0.90, 14.0,
        // Degenerate box (x2 <= x1): must be ignored.
        300.0, 224.0, 300.0, 352.0, 0.80, 14.0,
      ];
      final boxes = OseaImageEngine.parseYoloV10Output(
        raw,
        imgW: 1000,
        imgH: 500,
        scale: 0.64,
        padX: 0.0,
        padY: 160.0,
      );
      expect(boxes, hasLength(1));
      expect(boxes.first.left, closeTo(0.2, 1e-6));
      expect(boxes.first.right, closeTo(0.6, 1e-6));
      expect(boxes.first.top, closeTo(0.2, 1e-6));
      expect(boxes.first.bottom, closeTo(0.6, 1e-6));
      expect(boxes.first.score, closeTo(0.88, 1e-6));
    });
  });

  group('Detector and region filter defaults', () {
    test('Hybrid SSD+YOLOv10n constants are set, softPriorBonus is 5.5, and presets are removed', () {
      expect(OseaImageEngine.birdClassIndex, 16);
      expect(OseaImageEngine.yoloBirdClassIndex, 14);
      expect(OseaImageEngine.yoloInputSize, 640);
      expect(OseaImageEngine.minDetectScore, closeTo(0.5, 1e-6));
      expect(OseaImageEngine.paddedDetectScore, closeTo(0.35, 1e-6));
      expect(OseaImageEngine.tileDetectScore, closeTo(0.35, 1e-6));
      expect(OseaImageEngine.yoloMinDetectScore, closeTo(0.25, 1e-6));
      expect(OseaImageEngine.ttaEarlyStopConfidence, closeTo(0.85, 1e-6));
      expect(OseaImageEngine.softPriorBonus, closeTo(5.5, 1e-6));
      expect(const RegionSetting().mode, RegionFilterMode.followSettings);
      expect(RegionFilterMode.values, const [
        RegionFilterMode.off,
        RegionFilterMode.manual,
        RegionFilterMode.followSettings,
      ]);
    });
  });
}
