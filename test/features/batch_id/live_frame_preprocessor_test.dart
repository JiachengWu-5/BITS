import 'dart:math';
import 'dart:typed_data';

import 'package:birdnet_live/features/batch_id/live_frame_preprocessor.dart';
import 'package:birdnet_live/features/batch_id/rgb_image_ops.dart';
import 'package:flutter_test/flutter_test.dart';

/// Builds a 4x4 synthetic YUV420 frame with distinct quadrants:
/// top-left=red, top-right=green, bottom-left=blue, bottom-right=white.
(Uint8List y, Uint8List u, Uint8List v) _buildQuadrantYuv4x4() {
  // BT.601 limited-range Y, U, V values:
  // Red (255,0,0): Y=81, U=90, V=240
  // Green (0,255,0): Y=145, U=54, V=34
  // Blue (0,0,255): Y=41, U=240, V=110
  // White (255,255,255): Y=235, U=128, V=128
  final y = Uint8List.fromList([
    81, 81, 145, 145,
    81, 81, 145, 145,
    41, 41, 235, 235,
    41, 41, 235, 235,
  ]);
  final u = Uint8List.fromList([90, 54, 240, 128]);
  final v = Uint8List.fromList([240, 34, 110, 128]);
  return (y, u, v);
}

List<int> _pixelAt(PreprocessedFrame f, int x, int y) {
  final i = (y * f.upright.width + x) * 3;
  return [f.upright.bytes[i], f.upright.bytes[i + 1], f.upright.bytes[i + 2]];
}

bool _isRed(List<int> p) => p[0] > 200 && p[1] < 50 && p[2] < 50;
bool _isGreen(List<int> p) => p[1] > 200 && p[0] < 50 && p[2] < 50;
bool _isBlue(List<int> p) => p[2] > 200 && p[0] < 50 && p[1] < 50;
bool _isWhite(List<int> p) => p[0] > 200 && p[1] > 200 && p[2] > 200;

void main() {
  group('preprocessYuvFrame', () {
    test('fused 2:1 conversion preserves RGB, detector input and luma', () {
      final random = Random(88);
      Uint8List bytes(int n) =>
          Uint8List.fromList(List.generate(n, (_) => random.nextInt(256)));
      for (final (width, height) in [(4, 4), (14, 10), (64, 36), (130, 98)]) {
        final yStride = width + 6;
        final uvStride = width + 4;
        for (final (nv12, step) in [(false, 1), (false, 2), (true, 2)]) {
          final planes = [
            bytes(yStride * height),
            bytes(uvStride * height ~/ 2),
            if (!nv12) bytes(uvStride * height ~/ 2),
          ];
          for (final rotation in [0, 90, 180, 270]) {
            YuvFrameInput input(int cap) => YuvFrameInput(
              width: width,
              height: height,
              rotation: rotation,
              detMaxSide: width ~/ 4,
              uprightMaxSide: cap,
              planes: planes,
              bytesPerRow: [yStride, uvStride, if (!nv12) uvStride],
              bytesPerPixel: [1, step, if (!nv12) step],
            );
            final before = preprocessYuvFrame(input(0));
            final half = resizeRgbBilinear(
              before.upright,
              before.upright.width ~/ 2,
              before.upright.height ~/ 2,
            );
            final actual = preprocessYuvFrame(input(width ~/ 2));
            expect(actual.upright.bytes, orderedEquals(half.bytes));
            expect(
              actual.det.bytes,
              orderedEquals(
                resizeRgbBilinear(
                  half,
                  actual.det.width,
                  actual.det.height,
                ).bytes,
              ),
            );
            expect(actual.lumaGrid, orderedEquals(before.lumaGrid));
          }
        }
      }
    });

    test('handles 3-plane planar YUV420 across all 4 rotations', () {
      final (y, u, v) = _buildQuadrantYuv4x4();
      YuvFrameInput make(int rot) => YuvFrameInput(
            width: 4,
            height: 4,
            rotation: rot,
            detMaxSide: 320,
            planes: [y, u, v],
            bytesPerRow: const [4, 2, 2],
            bytesPerPixel: const [1, 1, 1],
          );

      final r0 = preprocessYuvFrame(make(0));
      expect(_isRed(_pixelAt(r0, 0, 0)), isTrue);
      expect(_isGreen(_pixelAt(r0, 3, 0)), isTrue);
      expect(_isBlue(_pixelAt(r0, 0, 3)), isTrue);
      expect(_isWhite(_pixelAt(r0, 3, 3)), isTrue);
      expect(r0.lumaGrid.length, kLumaGridW * kLumaGridH);

      final r90 = preprocessYuvFrame(make(90));
      expect(_isBlue(_pixelAt(r90, 0, 0)), isTrue);
      expect(_isRed(_pixelAt(r90, 3, 0)), isTrue);
      expect(_isWhite(_pixelAt(r90, 0, 3)), isTrue);
      expect(_isGreen(_pixelAt(r90, 3, 3)), isTrue);

      final r180 = preprocessYuvFrame(make(180));
      expect(_isWhite(_pixelAt(r180, 0, 0)), isTrue);
      expect(_isBlue(_pixelAt(r180, 3, 0)), isTrue);
      expect(_isGreen(_pixelAt(r180, 0, 3)), isTrue);
      expect(_isRed(_pixelAt(r180, 3, 3)), isTrue);

      final r270 = preprocessYuvFrame(make(270));
      expect(_isGreen(_pixelAt(r270, 0, 0)), isTrue);
      expect(_isWhite(_pixelAt(r270, 3, 0)), isTrue);
      expect(_isRed(_pixelAt(r270, 0, 3)), isTrue);
      expect(_isBlue(_pixelAt(r270, 3, 3)), isTrue);
    });

    test('handles 3-plane semi-planar YUV420 (pixelStride == 2)', () {
      final (y, u, v) = _buildQuadrantYuv4x4();
      final uv = Uint8List(u.length * 2);
      for (var i = 0; i < u.length; i++) {
        uv[i * 2] = u[i];
        uv[i * 2 + 1] = v[i];
      }
      final vView = Uint8List.sublistView(uv, 1);
      final out = preprocessYuvFrame(
        YuvFrameInput(
          width: 4,
          height: 4,
          rotation: 0,
          detMaxSide: 320,
          planes: [y, uv, vView],
          bytesPerRow: const [4, 4, 4],
          bytesPerPixel: const [1, 2, 2],
        ),
      );
      expect(_isRed(_pixelAt(out, 0, 0)), isTrue);
      expect(_isGreen(_pixelAt(out, 3, 0)), isTrue);
      expect(_isBlue(_pixelAt(out, 0, 3)), isTrue);
      expect(_isWhite(_pixelAt(out, 3, 3)), isTrue);
    });

    test('handles 2-plane iOS NV12 layout', () {
      final (y, u, v) = _buildQuadrantYuv4x4();
      final uv = Uint8List(u.length * 2);
      for (var i = 0; i < u.length; i++) {
        uv[i * 2] = u[i];
        uv[i * 2 + 1] = v[i];
      }
      final out = preprocessYuvFrame(
        YuvFrameInput(
          width: 4,
          height: 4,
          rotation: 0,
          detMaxSide: 320,
          planes: [y, uv],
          bytesPerRow: const [4, 4],
          bytesPerPixel: const [1, 2],
        ),
      );
      expect(_isRed(_pixelAt(out, 0, 0)), isTrue);
      expect(_isGreen(_pixelAt(out, 3, 0)), isTrue);
      expect(_isBlue(_pixelAt(out, 0, 3)), isTrue);
      expect(_isWhite(_pixelAt(out, 3, 3)), isTrue);
    });

    test('handles 1-plane grayscale fallback and downscales det buffer', () {
      final y = Uint8List(640 * 480);
      y.fillRange(0, y.length, 100);
      final out = preprocessYuvFrame(
        YuvFrameInput(
          width: 640,
          height: 480,
          rotation: 90,
          detMaxSide: 320,
          planes: [y],
          bytesPerRow: const [640],
          bytesPerPixel: const [1],
        ),
      );
      expect(out.upright.width, 480);
      expect(out.upright.height, 640);
      expect(out.det.width, 240);
      expect(out.det.height, 320);
      expect(out.lumaGrid.length, kLumaGridW * kLumaGridH);
      expect(out.upright.bytes[0], 100);
      expect(out.upright.bytes[1], 100);
      expect(out.upright.bytes[2], 100);
    });

    test('caps upright RGB frame to uprightMaxSide while keeping det downscaled', () {
      final y = Uint8List(1920 * 1080)..fillRange(0, 1920 * 1080, 128);
      final out = preprocessYuvFrame(
        YuvFrameInput(
          width: 1920,
          height: 1080,
          rotation: 90,
          detMaxSide: 320,
          uprightMaxSide: 960,
          planes: [y],
          bytesPerRow: const [1920],
          bytesPerPixel: const [1],
        ),
      );
      expect(out.upright.width, 540);
      expect(out.upright.height, 960);
      expect(out.det.width, 180);
      expect(out.det.height, 320);
    });
  });
}
