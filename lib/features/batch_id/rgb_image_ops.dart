import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// A square patch in the rotated, unmirrored source frame.
typedef RgbTile = ({int x, int y, int side});

/// Tightly packed 8-bit RGB image buffer (`bytes.length == width * height * 3`).
///
/// Avoids per-pixel `package:image` wrapper overhead on hot camera/inference
/// paths while staying pure Dart (usable in worker isolates).
class RgbBuffer {
  const RgbBuffer({
    required this.bytes,
    required this.width,
    required this.height,
  });

  final Uint8List bytes;
  final int width;
  final int height;
}

/// Converts a `package:image` [img.Image] into a packed [RgbBuffer].
RgbBuffer rgbBufferFromImage(img.Image image) {
  return RgbBuffer(
    bytes: image.getBytes(order: img.ChannelOrder.rgb),
    width: image.width,
    height: image.height,
  );
}

/// Bilinear resize directly on a packed RGB [RgbBuffer].
///
/// Returns [src] unchanged when the dimensions already match.
RgbBuffer resizeRgbBilinear(RgbBuffer src, int dstW, int dstH) {
  if (src.width == dstW && src.height == dstH) {
    return src;
  }
  final out = Uint8List(dstW * dstH * 3);
  _blitCropResizeRgb(
    srcBytes: src.bytes,
    srcW: src.width,
    srcH: src.height,
    cropX0: 0,
    cropY0: 0,
    cropW: src.width,
    cropH: src.height,
    dstBytes: out,
    dstStrideW: dstW,
    dstX0: 0,
    dstY0: 0,
    dstW: dstW,
    dstH: dstH,
  );
  return RgbBuffer(bytes: out, width: dstW, height: dstH);
}

/// Fused normalized-box crop + bilinear resize directly into a packed RGB
/// buffer of size `dstW * dstH * 3` with zero intermediate crop allocation.
///
/// Clamping matches `OseaImageEngine._cropNormalized`.
Uint8List cropAndResizeRgb(
  RgbBuffer src, {
  required double top,
  required double left,
  required double bottom,
  required double right,
  required int dstW,
  required int dstH,
}) {
  final x0 = (src.width * left).floor().clamp(0, src.width - 1);
  final y0 = (src.height * top).floor().clamp(0, src.height - 1);
  final x1 = (src.width * right).ceil().clamp(x0 + 1, src.width);
  final y1 = (src.height * bottom).ceil().clamp(y0 + 1, src.height);
  final out = Uint8List(dstW * dstH * 3);
  _blitCropResizeRgb(
    srcBytes: src.bytes,
    srcW: src.width,
    srcH: src.height,
    cropX0: x0,
    cropY0: y0,
    cropW: x1 - x0,
    cropH: y1 - y0,
    dstBytes: out,
    dstStrideW: dstW,
    dstX0: 0,
    dstY0: 0,
    dstW: dstW,
    dstH: dstH,
  );
  return out;
}

/// Expands a normalized detection box into a square crop with [contextMargin]
/// padding on each side, clamped to [src], and bilinear-resizes directly into
/// a packed RGB buffer of size `dstW * dstH * 3`.
///
/// Preserves the bird's aspect ratio and adds surrounding context (e.g. tail
/// tips and beak silhouette) before classification.
Uint8List cropSquareContextAndResizeRgb(
  RgbBuffer src, {
  required double top,
  required double left,
  required double bottom,
  required double right,
  required int dstW,
  required int dstH,
  double contextMargin = 0.15,
}) {
  final w = src.width;
  final h = src.height;
  final bw = (right - left) * w;
  final bh = (bottom - top) * h;
  final cx = (left + right) * 0.5 * w;
  final cy = (top + bottom) * 0.5 * h;
  final side = math.max(bw, bh) * (1.0 + 2.0 * contextMargin);
  final x0 = (cx - side * 0.5).floor().clamp(0, w - 1);
  final y0 = (cy - side * 0.5).floor().clamp(0, h - 1);
  final x1 = (cx + side * 0.5).ceil().clamp(x0 + 1, w);
  final y1 = (cy + side * 0.5).ceil().clamp(y0 + 1, h);
  final out = Uint8List(dstW * dstH * 3);
  _blitCropResizeRgb(
    srcBytes: src.bytes,
    srcW: w,
    srcH: h,
    cropX0: x0,
    cropY0: y0,
    cropW: x1 - x0,
    cropH: y1 - y0,
    dstBytes: out,
    dstStrideW: dstW,
    dstX0: 0,
    dstY0: 0,
    dstW: dstW,
    dstH: dstH,
  );
  return out;
}

/// Computes a lightweight bird-crop photo quality score (`0..100`) on a
/// `160x160` crop for burst culling and side-by-side comparison.
///
/// Combines:
/// - **sharpness**: Tenengrad Sobel gradient energy (rewards crisp eyes/feathers)
/// - **exposure**: penalizes clipped highlights/shadows and flat dark crops
/// - **framing**: rewards moderate subject coverage and centered composition
({double overall, double sharpness, double exposure, double framing})
    computeBirdCropQualityScore(
  RgbBuffer src, {
  required double top,
  required double left,
  required double bottom,
  required double right,
}) {
  const int size = 160;
  final rgb = cropAndResizeRgb(
    src,
    top: top,
    left: left,
    bottom: bottom,
    right: right,
    dstW: size,
    dstH: size,
  );
  const int n = size * size;
  final luma = Float32List(n);
  var sum = 0.0;
  var clippedLow = 0;
  var clippedHigh = 0;
  var si = 0;
  for (var i = 0; i < n; i++) {
    final y = 0.299 * rgb[si] + 0.587 * rgb[si + 1] + 0.114 * rgb[si + 2];
    luma[i] = y;
    sum += y;
    if (y <= 12.0) clippedLow++;
    if (y >= 245.0) clippedHigh++;
    si += 3;
  }

  // Sobel gradient magnitude energy (Tenengrad) for sharpness.
  var gradSum = 0.0;
  var gradCount = 0;
  for (var y = 1; y < size - 1; y++) {
    final rowM = (y - 1) * size;
    final row = y * size;
    final rowP = (y + 1) * size;
    for (var x = 1; x < size - 1; x++) {
      final gx = -luma[rowM + x - 1] +
          luma[rowM + x + 1] -
          2.0 * luma[row + x - 1] +
          2.0 * luma[row + x + 1] -
          luma[rowP + x - 1] +
          luma[rowP + x + 1];
      final gy = -luma[rowM + x - 1] -
          2.0 * luma[rowM + x] -
          luma[rowM + x + 1] +
          luma[rowP + x - 1] +
          2.0 * luma[rowP + x] +
          luma[rowP + x + 1];
      gradSum += gx * gx + gy * gy;
      gradCount++;
    }
  }
  final meanGradEnergy = gradCount > 0 ? gradSum / gradCount : 0.0;
  // Normalize with a soft log curve tuned so crisp feathers score ~75-95 and
  // blurry/flat crops score ~10-40.
  final sharpness = (math.log(1.0 + meanGradEnergy / 800.0) /
          math.log(1.0 + 18.0) *
          100.0)
      .clamp(0.0, 100.0)
      .toDouble();

  final meanLuma = sum / n;
  final clipFrac = (clippedLow + clippedHigh) / n;
  final brightnessPenalty = ((meanLuma - 122.0).abs() / 122.0) * 55.0;
  final exposure =
      (100.0 - brightnessPenalty - clipFrac * 110.0).clamp(0.0, 100.0).toDouble();

  final bw = (right - left).clamp(0.0, 1.0);
  final bh = (bottom - top).clamp(0.0, 1.0);
  final area = bw * bh;
  final areaScore = area < 0.04
      ? (area / 0.04) * 60.0
      : (area <= 0.65 ? 60.0 + ((area - 0.04) / 0.61) * 40.0 : (100.0 - (area - 0.65) * 80.0));
  final edgeTouch = (left < 0.01 || top < 0.01 || right > 0.99 || bottom > 0.99)
      ? 12.0
      : 0.0;
  final framing = (areaScore - edgeTouch).clamp(0.0, 100.0).toDouble();

  final overall = (sharpness * 0.55 + exposure * 0.25 + framing * 0.20)
      .clamp(0.0, 100.0)
      .toDouble();
  return (
    overall: overall,
    sharpness: sharpness,
    exposure: exposure,
    framing: framing,
  );
}

/// Letterboxes [src] into a `[targetSize, targetSize]` square canvas padded
/// with [padValue] (default `114` per YOLO conventions) and writes normalized
/// `[0, 1]` NCHW float32 values (`[1, 3, targetSize, targetSize]`).
///
/// Reuses [outTensor] when provided with the exact required length.
({Float32List tensor, double scale, double padX, double padY})
    letterboxRgbToNchw(
  RgbBuffer src,
  int targetSize, {
  Float32List? outTensor,
  int padValue = 114,
}) {
  final scale = math.min(targetSize / src.width, targetSize / src.height);
  final newW = math.max(1, (src.width * scale).round());
  final newH = math.max(1, (src.height * scale).round());
  final padXi = ((targetSize - newW) / 2.0).round();
  final padYi = ((targetSize - newH) / 2.0).round();

  final planeSize = targetSize * targetSize;
  final canvas = Uint8List(planeSize * 3);
  canvas.fillRange(0, canvas.length, padValue);

  _blitCropResizeRgb(
    srcBytes: src.bytes,
    srcW: src.width,
    srcH: src.height,
    cropX0: 0,
    cropY0: 0,
    cropW: src.width,
    cropH: src.height,
    dstBytes: canvas,
    dstStrideW: targetSize,
    dstX0: padXi,
    dstY0: padYi,
    dstW: newW,
    dstH: newH,
  );

  final needed = 3 * planeSize;
  final tensor = (outTensor != null && outTensor.length == needed)
      ? outTensor
      : Float32List(needed);
  const inv255 = 1.0 / 255.0;
  var si = 0;
  for (var i = 0; i < planeSize; i++) {
    tensor[i] = canvas[si] * inv255;
    tensor[planeSize + i] = canvas[si + 1] * inv255;
    tensor[2 * planeSize + i] = canvas[si + 2] * inv255;
    si += 3;
  }

  return (
    tensor: tensor,
    scale: scale,
    padX: padXi.toDouble(),
    padY: padYi.toDouble(),
  );
}

/// Builds a gray-padded, downscaled copy of [src] in a single output buffer
/// allocation (resizing [src] directly into the centered inner rectangle).
///
/// Returns inverse-mapping parameters (`scaleX`, `scaleY`, `padOffsetX`,
/// `padOffsetY`) matching the original `padded * scale - pad / dim` transform.
({
  RgbBuffer buffer,
  double scaleX,
  double scaleY,
  double padOffsetX,
  double padOffsetY,
}) buildGrayPaddedRgb(
  RgbBuffer src, {
  required double borderFrac,
  required int maxSide,
}) {
  final w = src.width;
  final h = src.height;
  final px = (w * borderFrac).round();
  final py = (h * borderFrac).round();
  final pw = w + 2 * px;
  final ph = h + 2 * py;

  final longest = math.max(pw, ph);
  final scale = longest > maxSide ? maxSide / longest : 1.0;
  final outW = math.max(1, (pw * scale).round());
  final outH = math.max(1, (ph * scale).round());

  final out = Uint8List(outW * outH * 3);
  out.fillRange(0, out.length, 128);

  final innerX = (px * scale).round().clamp(0, outW - 1);
  final innerY = (py * scale).round().clamp(0, outH - 1);
  final innerW = (w * scale).round().clamp(1, outW - innerX);
  final innerH = (h * scale).round().clamp(1, outH - innerY);

  _blitCropResizeRgb(
    srcBytes: src.bytes,
    srcW: w,
    srcH: h,
    cropX0: 0,
    cropY0: 0,
    cropW: w,
    cropH: h,
    dstBytes: out,
    dstStrideW: outW,
    dstX0: innerX,
    dstY0: innerY,
    dstW: innerW,
    dstH: innerH,
  );

  return (
    buffer: RgbBuffer(bytes: out, width: outW, height: outH),
    scaleX: pw / w,
    scaleY: ph / h,
    padOffsetX: px / w,
    padOffsetY: py / h,
  );
}

/// Fused tile crop + aspect-preserving downscale (longest side `<= maxSide`).
RgbBuffer cropTileAndResize(
  RgbBuffer src, {
  required int x0,
  required int y0,
  required int tileW,
  required int tileH,
  required int maxSide,
}) {
  final cx0 = x0.clamp(0, src.width - 1);
  final cy0 = y0.clamp(0, src.height - 1);
  final cw = tileW.clamp(1, src.width - cx0);
  final ch = tileH.clamp(1, src.height - cy0);

  final longest = math.max(cw, ch);
  final scale = longest > maxSide ? maxSide / longest : 1.0;
  final outW = math.max(1, (cw * scale).round());
  final outH = math.max(1, (ch * scale).round());

  final out = Uint8List(outW * outH * 3);
  _blitCropResizeRgb(
    srcBytes: src.bytes,
    srcW: src.width,
    srcH: src.height,
    cropX0: cx0,
    cropY0: cy0,
    cropW: cw,
    cropH: ch,
    dstBytes: out,
    dstStrideW: outW,
    dstX0: 0,
    dstY0: 0,
    dstW: outW,
    dstH: outH,
  );
  return RgbBuffer(bytes: out, width: outW, height: outH);
}

/// Fills an NCHW `[1, 3, 224, 224]` float32 tensor directly from packed RGB
/// `224×224` bytes using precomputed 256-entry per-channel LUTs.
void fillNormalizedNchwTensor(
  Uint8List rgb224,
  Float32List lutR,
  Float32List lutG,
  Float32List lutB,
  Float32List outTensor,
) {
  const int planeSize = 224 * 224;
  var si = 0;
  for (var i = 0; i < planeSize; i++) {
    outTensor[i] = lutR[rgb224[si]];
    outTensor[planeSize + i] = lutG[rgb224[si + 1]];
    outTensor[2 * planeSize + i] = lutB[rgb224[si + 2]];
    si += 3;
  }
}

/// Core fused crop + bilinear resize kernel operating on packed RGB bytes.
void _blitCropResizeRgb({
  required Uint8List srcBytes,
  required int srcW,
  required int srcH,
  required int cropX0,
  required int cropY0,
  required int cropW,
  required int cropH,
  required Uint8List dstBytes,
  required int dstStrideW,
  required int dstX0,
  required int dstY0,
  required int dstW,
  required int dstH,
}) {
  if (dstW <= 0 || dstH <= 0 || cropW <= 0 || cropH <= 0) return;

  final maxX = cropX0 + cropW - 1;
  final maxY = cropY0 + cropH - 1;
  final rowStrideSrc = srcW * 3;
  final rowStrideDst = dstStrideW * 3;

  // Fast 1:1 copy path when crop and destination dimensions match.
  if (cropW == dstW && cropH == dstH) {
    final copyBytes = dstW * 3;
    for (var y = 0; y < dstH; y++) {
      final sOff = (cropY0 + y) * rowStrideSrc + cropX0 * 3;
      final dOff = (dstY0 + y) * rowStrideDst + dstX0 * 3;
      dstBytes.setRange(dOff, dOff + copyBytes, srcBytes, sOff);
    }
    return;
  }

  // Precompute horizontal source indices and fixed-point interpolation weights.
  final x0s = Int32List(dstW);
  final x1s = Int32List(dstW);
  final xWeights = Int32List(dstW); // 0..256
  final scaleX = dstW > 1 ? (cropW - 1) / (dstW - 1) : 0.0;
  for (var x = 0; x < dstW; x++) {
    final sx = cropX0 + x * scaleX;
    final xi = sx.floor().clamp(cropX0, maxX);
    final xi1 = xi < maxX ? xi + 1 : xi;
    final wx = ((sx - xi) * 256.0 + 0.5).floor().clamp(0, 256);
    x0s[x] = xi * 3;
    x1s[x] = xi1 * 3;
    xWeights[x] = wx;
  }

  final scaleY = dstH > 1 ? (cropH - 1) / (dstH - 1) : 0.0;
  for (var y = 0; y < dstH; y++) {
    final sy = cropY0 + y * scaleY;
    final yi = sy.floor().clamp(cropY0, maxY);
    final yi1 = yi < maxY ? yi + 1 : yi;
    final wy = ((sy - yi) * 256.0 + 0.5).floor().clamp(0, 256);
    final iwy = 256 - wy;

    final sRow0 = yi * rowStrideSrc;
    final sRow1 = yi1 * rowStrideSrc;
    var dOff = (dstY0 + y) * rowStrideDst + dstX0 * 3;

    for (var x = 0; x < dstW; x++) {
      final wx = xWeights[x];
      final iwx = 256 - wx;
      final ox0 = x0s[x];
      final ox1 = x1s[x];

      final i00 = sRow0 + ox0;
      final i01 = sRow0 + ox1;
      final i10 = sRow1 + ox0;
      final i11 = sRow1 + ox1;

      final topR = srcBytes[i00] * iwx + srcBytes[i01] * wx;
      final botR = srcBytes[i10] * iwx + srcBytes[i11] * wx;
      final r = (topR * iwy + botR * wy + 32768) >> 16;

      final topG = srcBytes[i00 + 1] * iwx + srcBytes[i01 + 1] * wx;
      final botG = srcBytes[i10 + 1] * iwx + srcBytes[i11 + 1] * wx;
      final g = (topG * iwy + botG * wy + 32768) >> 16;

      final topB = srcBytes[i00 + 2] * iwx + srcBytes[i01 + 2] * wx;
      final botB = srcBytes[i10 + 2] * iwx + srcBytes[i11 + 2] * wx;
      final b = (topB * iwy + botB * wy + 32768) >> 16;

      dstBytes[dOff] = r < 0 ? 0 : (r > 255 ? 255 : r);
      dstBytes[dOff + 1] = g < 0 ? 0 : (g > 255 ? 255 : g);
      dstBytes[dOff + 2] = b < 0 ? 0 : (b > 255 ? 255 : b);
      dOff += 3;
    }
  }
}
