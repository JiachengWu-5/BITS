import 'package:birdnet_live/features/batch_id/osea_image_engine.dart';
import 'package:flutter_test/flutter_test.dart';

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
}
