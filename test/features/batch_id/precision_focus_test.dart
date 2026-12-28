import 'dart:typed_data';

import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/batch_id/live_frame_preprocessor.dart';
import 'package:birdnet_live/features/batch_id/live_rewind.dart';
import 'package:birdnet_live/features/batch_id/live_target.dart';
import 'package:birdnet_live/features/batch_id/rgb_image_ops.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'review_fixtures.dart' show finch, tit;

RgbBuffer _rgb(int w, int h) =>
    RgbBuffer(width: w, height: h, bytes: Uint8List(w * h * 3));

const _large = BatchDetection(
  left: 0,
  top: 0,
  right: 1,
  bottom: 1,
  detectorScore: .99,
  hits: [finch, tit],
);

void main() {
  test('native patch equals an upright full decode for every chroma layout and rotation', () {
    Uint8List values(int n, int seed) =>
        Uint8List.fromList(List.generate(n, (i) => (seed + 71 * i) % 255));
    for (final (nv12, step) in [(false, 1), (false, 2), (true, 2)]) {
      final planes = [
        values(70 * 36, 0),
        values(68 * 18, 44),
        if (!nv12) values(68 * 18, 81),
      ];
      for (final rotation in [0, 90, 180, 270]) {
        YuvFrameInput input(int cap) => YuvFrameInput(
          width: 64,
          height: 36,
          rotation: rotation,
          detMaxSide: 18,
          uprightMaxSide: cap,
          planes: planes,
          bytesPerPixel: [1, step, if (!nv12) step],
          bytesPerRow: [70, 68, if (!nv12) 68],
        );
        final full = preprocessYuvFrame(input(0)).upright;
        for (final cap in [32, 48]) {
          final base = preprocessYuvFrame(input(cap));
          for (final tile in [
            (x: 3, y: 5, side: 13),
            (x: full.width - 15, y: full.height - 15, side: 15),
          ]) {
            final result = preprocessYuvFrame(
              input(cap),
              keepDetail: true,
              region: tile,
            );
            final patch = result.detail!;
            expect((patch.width, patch.height), (tile.side, tile.side));
            for (var row = 0; row < tile.side; row++) {
              final length = 3 * tile.side;
              final at = ((tile.y + row) * full.width + tile.x) * 3;
              expect(
                patch.bytes.sublist(row * length, (row + 1) * length),
                orderedEquals(full.bytes.sublist(at, at + length)),
              );
            }
            expect(result.upright.bytes, base.upright.bytes);
            expect(result.det.bytes, base.det.bytes);
            expect(result.lumaGrid, base.lumaGrid);
          }
        }
      }
    }
  });

  test('native detector sees only the selected patch and labels stay in the full frame', () async {
    final target = LiveTarget.tap(const Offset(.5, .5), [], precise: true);
    final window = target.window(1080, 1920);
    final patch = _rgb(window.tile.side, window.tile.side);
    expect(patch.bytes.length, lessThanOrEqualTo(320 * 320 * 3));
    const local = (left: .3, top: .35, right: .7, bottom: .65, score: .81);
    var passes = 0;
    final result = await target.locate(
      _rgb(540, 960),
      (rgb) async {
        passes++;
        expect(rgb, same(patch));
        return [local];
      },
      nativePatch: (window: window, image: patch),
      retry: true,
    );
    expect(passes, 1);
    expect(result!.box, window.toFrame(local));
    expect(window.sampleBox(result.box!)!.left, closeTo(local.left, .00001));
    expect(
      window.sampleBox(
        window.toFrame((left: 0.0, right: .7, top: .0, bottom: .8, score: .78)),
      ),
      isNull,
    );
  });

  test('magnifier coordinates remain within both sensor orientations at every edge', () {
    for (final (w, h) in [(640, 360), (359, 641), (1, 1)]) {
      final frame = _rgb(w, h);
      final edge = FocusWindow.around(frame, 1, 1);
      final origin = FocusWindow.around(frame, 0, 0);
      expect(edge.frameX(2), 1);
      expect(edge.frameY(1), 1);
      expect(origin.frameX(-1), 0);
      expect(origin.frameY(0), 0);
      for (final point in [const Offset(.07, .85), const Offset(.5, .41)]) {
        final rect = FocusWindow.around(frame, point.dx, point.dy);
        final x = (point.dx * w - rect.left) / rect.side;
        final y = (point.dy * h - rect.top) / rect.side;
        expect(rect.frameX(x), closeTo(point.dx, 1e-6));
        expect(rect.frameY(y), closeTo(point.dy, 1e-6));
        final tile = img.decodeJpg(encodeFocusWindow((frame, rect)))!;
        expect((tile.width, tile.height), (rect.side, rect.side));
      }
    }
  });

  test(
    'precise pick inside a large box only searches the intended small area',
    () async {
      final target = LiveTarget.tap(const Offset(.5, .5), [
        _large,
      ], precise: true);
      expect(target.box, isNull);
      final sizes = <int>[];
      final hit = await target.locate(_rgb(800, 400), (tile) async {
        sizes.add(tile.width);
        return [(left: .35, top: .35, right: .65, bottom: .65, score: .81)];
      }, retry: true);
      expect(sizes, [100]);
      expect(hit!.box!.left, closeTo(.48125, .00001));
      expect(hit.box!.bottom, closeTo(.5375, .00001));
      expect(hit.precise, isTrue);
      expect(hit.forPhoto(16 / 9, 4 / 3).precise, isTrue);
      expect(hit.missed()?.precise, isTrue);
    },
  );

  test(
    'a wider second look stays local and requires an explicit retry budget',
    () async {
      final target = LiveTarget.tap(const Offset(.98, .98), [
        _large,
      ], precise: true);
      final frame = _rgb(800, 400);
      final sizes = <int>[];
      final result = await target.locate(frame, (rgb) async {
        sizes.add(rgb.width);
        return [];
      }, retry: true);
      expect(result, isNull);
      expect(sizes, [100, 200]);
      sizes.clear();
      await target.locate(frame, (rgb) async {
        sizes.add(rgb.width);
        return [];
      });
      expect(sizes, [100]);
    },
  );

  test(
    'one higher resolution crop leaves fast preview and rewind bytes unchanged',
    () {
      for (final rotation in [0, 90, 180, 270]) {
        final input = YuvFrameInput(
          width: 64,
          height: 32,
          rotation: rotation,
          detMaxSide: 16,
          uprightMaxSide: 32,
          bytesPerPixel: const [1, 2],
          bytesPerRow: const [64, 64],
          planes: [
            Uint8List.fromList(List.generate(64 * 32, (i) => 7 * i % 253)),
            Uint8List.fromList(List.generate(64 * 16, (i) => 11 * i % 249)),
          ],
        );
        final normal = preprocessYuvFrame(input);
        final detailed = preprocessYuvFrame(input, keepDetail: true);
        expect(normal.detail, isNull);
        expect(detailed.detail!.bytes, hasLength(64 * 32 * 3));
        expect(detailed.detail!.width, rotation % 180 == 0 ? 64 : 32);
        expect(normal.upright.bytes, detailed.upright.bytes);
        expect(normal.det.bytes, detailed.det.bytes);
        expect(normal.lumaGrid, detailed.lumaGrid);
        final rewind = LiveRewind();
        rewind.offer(
          RewindFrame(
            rgb: detailed.upright,
            time: Duration.zero,
            capturedAt: DateTime.utc(2026),
          ),
        );
        expect(rewind.bytes, 32 * 16 * 3);
      }
    },
  );

  test(
    'the two preview sizes share one frame and preserve the aspect ratio',
    () {
      final snap = prepareTarget((_rgb(1280, 720), _large));
      expect(snap.detection.hits, [finch, tit]);
      final small = img.decodeJpg(snap.thumbnail)!;
      expect((small.width, small.height), (160, 90));
      expect((snap.crop.width, snap.crop.height), (640, 360));
    },
  );
}
