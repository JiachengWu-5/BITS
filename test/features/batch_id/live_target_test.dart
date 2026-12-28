import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/batch_id/live_rewind.dart';
import 'package:birdnet_live/features/batch_id/live_target.dart';
import 'package:birdnet_live/features/batch_id/osea_image_engine.dart';
import 'package:birdnet_live/features/batch_id/rgb_image_ops.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

const bird = BatchDetection(
  left: 0.2,
  top: 0.2,
  right: 0.4,
  bottom: 0.4,
  detectorScore: 0.8,
  hits: [],
);
const moved = (left: 0.23, top: 0.22, right: 0.43, bottom: 0.42, score: 0.76);
const other = (left: 0.6, top: 0.6, right: 0.8, bottom: 0.8, score: 0.98);
RgbBuffer _image([int w = 200, int h = 100]) =>
    RgbBuffer(width: w, height: h, bytes: Uint8List(w * h * 3));

RewindFrame _frame(
  int ms, {
  RgbBuffer? rgb,
  BatchDetection? detection,
  int? selectionId,
}) => RewindFrame(
  rgb: rgb ?? _image(),
  time: Duration(milliseconds: ms),
  capturedAt: DateTime.utc(2026).add(Duration(milliseconds: ms)),
  detection: detection,
  selectionId: selectionId,
);

void main() {
  test(
    'rear and front camera coordinate systems match the rotated preview',
    () {
      for (final (orientation, rear, front) in [
        (DeviceOrientation.portraitUp, 90, 270),
        (DeviceOrientation.landscapeLeft, 0, 0),
        (DeviceOrientation.portraitDown, 270, 90),
        (DeviceOrientation.landscapeRight, 180, 180),
      ]) {
        expect(liveFrameRotation(90, orientation, front: false), rear);
        expect(liveFrameRotation(270, orientation, front: true), front);
      }
      const p = Offset(0.75, 0.3);
      expect(previewPoint(p, mirror: true), const Offset(0.25, 0.3));
      expect(previewPoint(p, mirror: false), p);
    },
  );

  test(
    'smallest tapped box wins, then overlap beats detection confidence',
    () async {
      const outer = BatchDetection(
        left: 0,
        top: 0,
        right: 1,
        bottom: 1,
        detectorScore: 0.99,
        hits: [],
      );
      final target = LiveTarget.tap(const Offset(0.25, 0.3), [outer, bird]);
      expect(target.box!.left, bird.left);
      var calls = 0;
      final match = await target.locate(_image(), (rgb) async {
        calls++;
        return [other, moved];
      }, retry: true);
      expect(match!.box, moved);
      expect(calls, 1);
      expect(match.match([other]), isNull);
      expect(match.missed()!.missed()!.missed(), isNull);
    },
  );

  test(
    'a missed edge bird is searched locally and mapped to original pixels',
    () async {
      final original = _image();
      final tap = LiveTarget.tap(const Offset(0.95, 0.90), [bird]);
      var calls = 0;
      Future<List<DetBox>> local(RgbBuffer frame) async {
        calls++;
        expect((frame.width, frame.height), (50, 50));
        return [(left: 0.6, top: 0.6, right: 0.95, bottom: 0.95, score: 0.7)];
      }

      final first = await tap.locate(original, local, retry: true);
      expect(first!.local, isTrue);
      expect(first.box!.left, closeTo(0.9, 1e-8));
      expect(first.box!.top, closeTo(0.8, 1e-8));
      expect(first.box!.score, 0.7);
      expect((await first.locate(original, local))!.box, first.box);
      expect(calls, 2);
    },
  );

  test('a miss never promotes the other bird, even with fallback', () async {
    final target = LiveTarget.tap(const Offset(0.3, 0.3), [bird]);
    var calls = 0;
    Future<List<DetBox>> detect(RgbBuffer rgb) async {
      calls++;
      return [other];
    }

    expect(await target.locate(_image(), detect), isNull);
    expect(calls, 1);
    expect(await target.locate(_image(), detect, retry: true), isNull);
    expect(calls, 3);
  });

  test('center-cropped stream coordinates transfer to a taller still', () {
    final t = LiveTarget.tap(const Offset(0.25, 0.25), [bird]);
    final still = t.forPhoto(16 / 9, 4 / 3);
    expect(still.point.dx, 0.25);
    expect(still.point.dy, closeTo(0.3125, 1e-6));
    expect(still.box!.top, closeTo(0.275, 1e-6));
    expect(t.forPhoto(1, 1).box, t.box);
  });

  test('rewind evicts by both time and RGB size without copying', () {
    final buffer = LiveRewind();
    final image = _image(960, 540);
    for (var ms = 0; ms <= 6000; ms += 100) {
      buffer.offer(_frame(ms, rgb: image));
      expect(buffer.bytes, lessThanOrEqualTo(LiveRewind.maxBytes));
    }
    final frames = buffer.snapshot(const Duration(seconds: 6));
    expect(frames.length, LiveRewind.maxFrames);
    expect(frames.first.time, greaterThanOrEqualTo(const Duration(seconds: 3)));
    expect(frames.last.rgb, same(image));
    expect(buffer.snapshot(const Duration(seconds: 10)), isEmpty);
    final square = _image(960, 960);
    for (var i = 0; i <= 6; ++i) {
      buffer.offer(_frame(i * 500, rgb: square));
    }
    expect(buffer.bytes, lessThanOrEqualTo(LiveRewind.maxBytes));
    buffer.clear();
    expect(buffer.bytes, 0);
  });

  test('a brief sighting survives later empty frames in the same slot', () {
    final buffer = LiveRewind()
      ..offer(_frame(30, detection: bird))
      ..offer(_frame(320))
      ..offer(_frame(580));
    final saved = buffer.snapshot(const Duration(seconds: 1));
    expect(
      saved.first.capturedAt,
      DateTime.utc(2026).add(const Duration(milliseconds: 30)),
    );
    expect(prepareRewind(saved).recommended, 0);
    expect(prepareRewind([_frame(0)]).recommended, isNull);
  });

  test(
    'rewind prefers the latest selected bird, keeping other frames available',
    () {
      final buffer = LiveRewind()
        ..offer(_frame(10, detection: bird, selectionId: 3))
        ..offer(_frame(510, detection: bird, selectionId: 5))
        ..offer(_frame(760, detection: bird))
        ..offer(_frame(1300, detection: bird));
      final review = prepareRewind(buffer.snapshot(const Duration(seconds: 2)));
      expect(review.previews, hasLength(3));
      expect(review.recommended, 1);
    },
  );

  test('review thumbnails are smaller than the saved source JPEG', () {
    final image = _image(960, 540);
    final review = prepareRewind([_frame(0, rgb: image)]);
    expect(img.decodeJpg(review.previews.single)!.width, 480);
    expect(img.decodeJpg(encodeRewindJpeg(image))!.width, 960);
    expect(img.decodeJpg(targetThumbnail((image, bird)))!.width, 160);
  });
}
