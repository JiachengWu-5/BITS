import 'dart:math' as math;
import 'dart:typed_data';

import 'package:birdnet_live/features/batch_id/osea_image_engine.dart';
import 'package:birdnet_live/features/batch_id/rgb_image_ops.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('rgb_image_ops', () {
    test('resizeRgbBilinear returns src unchanged when dimensions match', () {
      final bytes = Uint8List.fromList([
        10, 20, 30, 40, 50, 60,
        70, 80, 90, 100, 110, 120,
      ]);
      final src = RgbBuffer(bytes: bytes, width: 2, height: 2);
      final out = resizeRgbBilinear(src, 2, 2);
      expect(identical(out, src), isTrue);
    });

    test('resizeRgbBilinear interpolates corners and center smoothly', () {
      final src = RgbBuffer(
        width: 2,
        height: 2,
        bytes: Uint8List.fromList([
          0, 0, 0, 255, 0, 0,
          0, 255, 0, 0, 0, 255,
        ]),
      );
      final out = resizeRgbBilinear(src, 3, 3);
      expect(out.width, 3);
      expect(out.height, 3);
      // Top-left (0,0) = black.
      expect(out.bytes.sublist(0, 3), [0, 0, 0]);
      // Top-right (2,0) = red.
      expect(out.bytes.sublist(6, 9), [255, 0, 0]);
      // Bottom-left (0,2) = green.
      expect(out.bytes.sublist(18, 21), [0, 255, 0]);
      // Bottom-right (2,2) = blue.
      expect(out.bytes.sublist(24, 27), [0, 0, 255]);
      // Center (1,1) ≈ average of all 4 corners (~64, 64, 64).
      final c = 4 * 3;
      expect(out.bytes[c], closeTo(64, 1));
      expect(out.bytes[c + 1], closeTo(64, 1));
      expect(out.bytes[c + 2], closeTo(64, 1));
    });

    test('cropAndResizeRgb extracts the requested quadrant', () {
      // 4x4 image: top-left=red, top-right=green, bottom-left=blue, bottom-right=white.
      final bytes = Uint8List(4 * 4 * 3);
      for (var y = 0; y < 4; y++) {
        for (var x = 0; x < 4; x++) {
          final i = (y * 4 + x) * 3;
          if (y < 2 && x < 2) {
            bytes[i] = 255;
          } else if (y < 2 && x >= 2) {
            bytes[i + 1] = 255;
          } else if (y >= 2 && x < 2) {
            bytes[i + 2] = 255;
          } else {
            bytes[i] = 255;
            bytes[i + 1] = 255;
            bytes[i + 2] = 255;
          }
        }
      }
      final src = RgbBuffer(bytes: bytes, width: 4, height: 4);
      final crop = cropAndResizeRgb(
        src,
        top: 0.0,
        left: 0.5,
        bottom: 0.5,
        right: 1.0,
        dstW: 2,
        dstH: 2,
      );
      for (var i = 0; i < crop.length; i += 3) {
        expect([crop[i], crop[i + 1], crop[i + 2]], [0, 255, 0]);
      }
    });

    test('buildGrayPaddedRgb adds gray borders and exact inverse mapping', () {
      final bytes = Uint8List(10 * 10 * 3);
      bytes.fillRange(0, bytes.length, 250);
      final src = RgbBuffer(bytes: bytes, width: 10, height: 10);
      final padded = buildGrayPaddedRgb(src, borderFrac: 0.5, maxSide: 640);
      // 10 + 2*5 = 20.
      expect(padded.buffer.width, 20);
      expect(padded.buffer.height, 20);
      expect(padded.scaleX, closeTo(2.0, 1e-6));
      expect(padded.scaleY, closeTo(2.0, 1e-6));
      expect(padded.padOffsetX, closeTo(0.5, 1e-6));
      expect(padded.padOffsetY, closeTo(0.5, 1e-6));
      // Top-left border pixel is gray 128.
      expect(padded.buffer.bytes.sublist(0, 3), [128, 128, 128]);
      // Center pixel (10,10) is inside src (250).
      final center = (10 * 20 + 10) * 3;
      expect(padded.buffer.bytes.sublist(center, center + 3), [250, 250, 250]);
    });

    test('normLutsForGamma and fillNormalizedNchwTensor match legacy math', () {
      const mean = OseaImageEngine.mean;
      const std = OseaImageEngine.std;
      for (final g in OseaImageEngine.gammaValues) {
        final luts = OseaImageEngine.normLutsForGamma(g);
        for (var v = 0; v < 256; v++) {
          final q = (math.pow(v / 255.0, g) * 255.0 + 0.5)
              .clamp(0.0, 255.0)
              .floor();
          final nf = q / 255.0;
          expect(luts[0][v], closeTo((nf - mean[0]) / std[0], 1e-5));
          expect(luts[1][v], closeTo((nf - mean[1]) / std[1], 1e-5));
          expect(luts[2][v], closeTo((nf - mean[2]) / std[2], 1e-5));
        }
      }

      const plane = 224 * 224;
      final rgb = Uint8List(plane * 3);
      rgb[0] = 10;
      rgb[1] = 100;
      rgb[2] = 200;
      final out = Float32List(plane * 3);
      final luts = OseaImageEngine.normLutsForGamma(1.0);
      fillNormalizedNchwTensor(rgb, luts[0], luts[1], luts[2], out);
      expect(out[0], closeTo(luts[0][10], 1e-6));
      expect(out[plane], closeTo(luts[1][100], 1e-6));
      expect(out[2 * plane], closeTo(luts[2][200], 1e-6));
    });
  });

  group('OseaImageEngine.topKSoftmax', () {
    test('matches full softmax + sort with and without prior bonus', () {
      final logits = <double>[-1.2, 2.5, 0.3, 4.1, -0.5, 1.8, 3.0, 0.0];

      List<({int index, double prob})> reference(
        List<double> input,
        int k, {
        Set<int>? prior,
        double bonus = 0.0,
      }) {
        final adj = [
          for (var i = 0; i < input.length; i++)
            input[i] + ((prior != null && prior.contains(i)) ? bonus : 0.0),
        ];
        final maxV = adj.reduce(math.max);
        final exps = [for (final v in adj) math.exp(v - maxV)];
        final sum = exps.reduce((a, b) => a + b);
        final probs = [for (final e in exps) e / sum];
        final order = List<int>.generate(input.length, (i) => i)
          ..sort((a, b) => probs[b].compareTo(probs[a]));
        return [for (final i in order.take(k)) (index: i, prob: probs[i])];
      }

      final gotNoPrior = OseaImageEngine.topKSoftmax(logits, 5);
      final expNoPrior = reference(logits, 5);
      expect(gotNoPrior.length, expNoPrior.length);
      for (var i = 0; i < gotNoPrior.length; i++) {
        expect(gotNoPrior[i].index, expNoPrior[i].index);
        expect(gotNoPrior[i].prob, closeTo(expNoPrior[i].prob, 1e-12));
      }

      final prior = {0, 2, 5};
      final gotPrior = OseaImageEngine.topKSoftmax(
        logits,
        5,
        priorClasses: prior,
        priorBonus: 2.5,
      );
      final expPrior = reference(logits, 5, prior: prior, bonus: 2.5);
      expect(gotPrior.length, expPrior.length);
      for (var i = 0; i < gotPrior.length; i++) {
        expect(gotPrior[i].index, expPrior[i].index);
        expect(gotPrior[i].prob, closeTo(expPrior[i].prob, 1e-12));
      }
    });
  });
}
