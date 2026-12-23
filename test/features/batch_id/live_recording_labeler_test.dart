import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/batch_id/live_recording_labeler.dart';
import 'package:birdnet_live/shared/providers/detection_label_style_provider.dart';
import 'package:flutter_test/flutter_test.dart';

BatchDetection _box(double l, double t, double r, double b, String zh, double conf) {
  return BatchDetection(
    left: l,
    top: t,
    right: r,
    bottom: b,
    detectorScore: 0.9,
    hits: [
      BatchSpeciesHit(
        scientificName: 'Pycnonotus sinensis',
        commonNameEn: 'Light-vented Bulbul',
        commonNameZh: zh,
        confidence: conf,
      ),
    ],
  );
}

void main() {
  group('LiveRecordingLabeler.deduplicateSamples', () {
    test('collapses consecutive identical regular and empty overlays', () {
      final samples = [
        LiveOverlaySample(
          timeUs: 0,
          detections: const [],
          style: DetectionLabelStyle.regular,
        ),
        LiveOverlaySample(
          timeUs: 200000,
          detections: const [],
          style: DetectionLabelStyle.regular,
        ),
        LiveOverlaySample(
          timeUs: 400000,
          detections: [_box(0.1001, 0.2001, 0.5001, 0.6001, '白头鹎', 0.851)],
          style: DetectionLabelStyle.regular,
        ),
        LiveOverlaySample(
          timeUs: 600000,
          detections: [_box(0.1002, 0.2002, 0.5002, 0.6002, '白头鹎', 0.852)],
          style: DetectionLabelStyle.regular,
        ),
        LiveOverlaySample(
          timeUs: 800000,
          detections: [_box(0.2000, 0.2000, 0.6000, 0.6000, '白头鹎', 0.852)],
          style: DetectionLabelStyle.regular,
        ),
      ];
      final deduped = LiveRecordingLabeler.deduplicateSamples(samples);
      expect(deduped.map((e) => e.timeUs).toList(), [0, 400000, 800000]);
    });

    test('endfield style ignores box jitter when label and percent match', () {
      final samples = [
        LiveOverlaySample(
          timeUs: 100000,
          detections: [_box(0.10, 0.10, 0.40, 0.40, '白头鹎', 0.851)],
          style: DetectionLabelStyle.endfield,
        ),
        LiveOverlaySample(
          timeUs: 300000,
          detections: [_box(0.25, 0.30, 0.65, 0.70, '白头鹎', 0.854)],
          style: DetectionLabelStyle.endfield,
        ),
        LiveOverlaySample(
          timeUs: 500000,
          detections: [_box(0.25, 0.30, 0.65, 0.70, '白头鹎', 0.862)],
          style: DetectionLabelStyle.endfield,
        ),
      ];
      final deduped = LiveRecordingLabeler.deduplicateSamples(samples);
      expect(deduped.map((e) => e.timeUs).toList(), [100000, 500000]);
    });
  });
}
