import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/batch_id/live_recording_labeler.dart';
import 'package:birdnet_live/features/batch_id/video_frame_labeler.dart';
import 'package:birdnet_live/shared/providers/detection_label_style_provider.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  BatchDetection makeDet(String sci, String zh, double conf, {double score = 0.9}) {
    return BatchDetection(
      left: 0.2,
      top: 0.2,
      right: 0.6,
      bottom: 0.6,
      detectorScore: score,
      hits: [
        BatchSpeciesHit(
          scientificName: sci,
          commonNameEn: sci,
          commonNameZh: zh,
          confidence: conf,
        ),
      ],
    );
  }

  group('VideoLabelHelper', () {
    test('computeFrameStride honors density and caps total frames', () {
      expect(
        VideoLabelHelper.computeFrameStride(
          sourceFps: 30,
          density: VideoAnnotateDensity.everyFrame,
          durationMs: 10000,
        ),
        1,
      );
      expect(
        VideoLabelHelper.computeFrameStride(
          sourceFps: 30,
          density: VideoAnnotateDensity.smooth10fps,
          durationMs: 10000,
        ),
        3,
      );
      expect(
        VideoLabelHelper.computeFrameStride(
          sourceFps: 30,
          density: VideoAnnotateDensity.fast5fps,
          durationMs: 10000,
        ),
        6,
      );
      // 100s at 30fps = 3000 frames -> capped to maxFrames 1500 => stride 2
      expect(
        VideoLabelHelper.computeFrameStride(
          sourceFps: 30,
          density: VideoAnnotateDensity.everyFrame,
          durationMs: 100000,
          maxFrames: 1500,
        ),
        2,
      );
    });

    test('computeLogicalPreviewSize preserves aspect ratio with short side 420', () {
      final portrait = VideoLabelHelper.computeLogicalPreviewSize(1080, 1920);
      expect(portrait.width, closeTo(420, 0.01));
      expect(portrait.height, closeTo(420 * 1920 / 1080, 0.01));

      final landscape = VideoLabelHelper.computeLogicalPreviewSize(1920, 1080);
      expect(landscape.height, closeTo(420, 0.01));
      expect(landscape.width, closeTo(420 * 1920 / 1080, 0.01));

      final square = VideoLabelHelper.computeLogicalPreviewSize(1080, 1080);
      expect(square.width, closeTo(420, 0.01));
      expect(square.height, closeTo(420, 0.01));
    });

    test('bridgeShortDropouts fills short gaps only', () {
      final d = [makeDet('Pycnonotus jocosus', '红耳鹎', 0.92)];
      final samples = [
        LiveOverlaySample(timeUs: 0, detections: d, style: DetectionLabelStyle.regular),
        LiveOverlaySample(timeUs: 33000, detections: const [], style: DetectionLabelStyle.regular),
        LiveOverlaySample(timeUs: 66000, detections: const [], style: DetectionLabelStyle.regular),
        LiveOverlaySample(timeUs: 99000, detections: d, style: DetectionLabelStyle.regular),
        LiveOverlaySample(timeUs: 132000, detections: const [], style: DetectionLabelStyle.regular),
        LiveOverlaySample(timeUs: 165000, detections: const [], style: DetectionLabelStyle.regular),
        LiveOverlaySample(timeUs: 198000, detections: const [], style: DetectionLabelStyle.regular),
        LiveOverlaySample(timeUs: 231000, detections: d, style: DetectionLabelStyle.regular),
      ];
      final bridged = VideoLabelHelper.bridgeShortDropouts(samples, maxGapFrames: 2);
      expect(bridged[1].detections, isNotEmpty);
      expect(bridged[2].detections, isNotEmpty);
      expect(bridged[4].detections, isEmpty);
      expect(bridged[5].detections, isEmpty);
      expect(bridged[6].detections, isEmpty);
    });

    test('aggregateVideoHits deduplicates species and picks best frame', () {
      final samples = [
        LiveOverlaySample(
          timeUs: 0,
          detections: [makeDet('Pycnonotus jocosus', '红耳鹎', 0.65, score: 0.7)],
          style: DetectionLabelStyle.regular,
        ),
        LiveOverlaySample(
          timeUs: 100000,
          detections: [
            makeDet('Pycnonotus jocosus', '红耳鹎', 0.94, score: 0.95),
            makeDet('Zosterops simplex', '暗绿绣眼鸟', 0.81, score: 0.85),
          ],
          style: DetectionLabelStyle.regular,
        ),
      ];
      final agg = VideoLabelHelper.aggregateVideoHits(samples);
      expect(agg.topHits.length, 2);
      expect(agg.topHits.first.seenAtMs, 100);
      expect(agg.topHits[0].scientificName, 'Pycnonotus jocosus');
      expect(agg.topHits[0].confidence, 0.94);
      expect(agg.topHits[1].scientificName, 'Zosterops simplex');
      expect(agg.bestDetections.length, 2);
    });
  });

  group('BatchRecord.labeledVideoPath', () {
    test('round-trips labeledVideoPath and style through JSON', () {
      final r = BatchRecord(
        id: 'vid-1',
        sourcePath: '/tmp/in.mp4',
        sourceName: 'in.mp4',
        kind: BatchMediaKind.video,
        analyzedAt: DateTime.utc(2026, 12, 25, 19, 30),
        topHits: const [],
        labeledVideoPath: '/docs/labeled_videos/in_regular_123.mp4',
        labeledVideoStyle: 'regular',
      );
      expect(r.hasLabeledVideo, isTrue);
      final json = r.toJson();
      expect(json['labeledVideoPath'], '/docs/labeled_videos/in_regular_123.mp4');
      expect(json['labeledVideoStyle'], 'regular');

      final restored = BatchRecord.fromJson(json);
      expect(restored.hasLabeledVideo, isTrue);
      expect(restored.labeledVideoPath, '/docs/labeled_videos/in_regular_123.mp4');
      expect(restored.labeledVideoStyle, 'regular');
    });

    test('omits labeledVideoPath when absent', () {
      final r = BatchRecord(
        id: 'vid-2',
        sourcePath: '/tmp/in.mp4',
        sourceName: 'in.mp4',
        kind: BatchMediaKind.video,
        analyzedAt: DateTime.utc(2026, 12, 25, 19, 30),
        topHits: const [],
      );
      expect(r.hasLabeledVideo, isFalse);
      final json = r.toJson();
      expect(json.containsKey('labeledVideoPath'), isFalse);
      expect(json.containsKey('labeledVideoStyle'), isFalse);
    });
  });
}
