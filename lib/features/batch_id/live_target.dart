import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/services.dart' show DeviceOrientation;

import 'batch_record.dart';
import 'live_detection_scheduler.dart';
import 'osea_image_engine.dart';
import 'rgb_image_ops.dart';

/// Rotation for sensor-space Android frames. The front preview is mirrored
/// separately, so labels and saved pixels stay in the upright image space.
int liveFrameRotation(
  int sensor,
  DeviceOrientation orientation, {
  required bool front,
}) {
  final degrees = switch (orientation) {
    DeviceOrientation.portraitUp => 0,
    DeviceOrientation.landscapeLeft => 90,
    DeviceOrientation.portraitDown => 180,
    DeviceOrientation.landscapeRight => 270,
  };
  return (sensor + (front ? degrees : -degrees)) % 360;
}

Offset previewPoint(Offset point, {required bool mirror}) =>
    mirror ? Offset(1 - point.dx, point.dy) : point;

DetBox _box(BatchDetection d) => (
  left: d.left,
  top: d.top,
  right: d.right,
  bottom: d.bottom,
  score: d.detectorScore,
);

Rect _rect(DetBox b) => Rect.fromLTRB(b.left, b.top, b.right, b.bottom);

typedef TargetDetector = Future<List<DetBox>> Function(RgbBuffer frame);

/// Maps a native patch back onto the full frame used for tracking and labels.
class TargetWindow {
  const TargetWindow(this.width, this.height, this.tile);
  final int width, height;
  final RgbTile tile;

  DetBox toFrame(DetBox b) => (
    left: (tile.x + b.left * tile.side) / width,
    top: (tile.y + b.top * tile.side) / height,
    right: (tile.x + b.right * tile.side) / width,
    bottom: (tile.y + b.bottom * tile.side) / height,
    score: b.score,
  );

  /// Only classify on the patch if the entire context square fits in it.
  /// Otherwise the ordinary preview is the better source of context.
  DetBox? sampleBox(DetBox b) {
    final local = (
      left: (b.left * width - tile.x) / tile.side,
      top: (b.top * height - tile.y) / tile.side,
      right: (b.right * width - tile.x) / tile.side,
      bottom: (b.bottom * height - tile.y) / tile.side,
      score: b.score,
    );
    final r = _rect(local);
    final half =
        math.max(r.width, r.height) * (.5 + OseaImageEngine.cropContextMargin);
    if (r.center.dx - half < 0 ||
        r.center.dy - half < 0 ||
        r.center.dx + half > 1 ||
        r.center.dy + half > 1) {
      return null;
    }
    return local;
  }
}

/// An immutable spatial selection, never a species label. A target is only
/// displayed on frames in which a detector found it again.
class LiveTarget {
  const LiveTarget._(
    this.point,
    this.box,
    this.local,
    this.misses,
    this.precise,
  );

  factory LiveTarget.tap(
    Offset point,
    List<BatchDetection> current, {
    bool precise = false,
  }) {
    final found = _underPoint(point, current.map(_box));
    // A precise tap must be able to look inside a larger overlapping box.
    return LiveTarget._(
      point,
      precise ? null : found,
      precise || found == null,
      0,
      precise,
    );
  }

  final Offset point;
  final DetBox? box;
  final bool local;
  final bool precise;
  final int misses;
  static const maxMisses = 3;
  static const detectorSide = 320;

  static DetBox? _underPoint(Offset point, Iterable<DetBox> boxes) {
    DetBox? best;
    var area = double.infinity;
    for (final candidate in boxes) {
      final bounds = _rect(candidate);
      final size = bounds.width * bounds.height;
      if (bounds.contains(point) && size < area) {
        best = candidate;
        area = size;
      }
    }
    return best;
  }

  DetBox? match(Iterable<DetBox> boxes) {
    final previous = box;
    if (previous == null) return _underPoint(point, boxes);
    DetBox? best;
    var highest = LiveDetectionScheduler.temporalMatchIou;
    for (final candidate in boxes) {
      final overlap = OseaImageEngine.boxOverlapMetrics(
        previous,
        candidate,
      ).iou;
      if (overlap >= highest) {
        best = candidate;
        highest = overlap;
      }
    }
    return best;
  }

  LiveTarget? missed() => misses + 1 >= maxMisses
      ? null
      : LiveTarget._(point, box, local, misses + 1, precise);

  /// A still and its stream can have different center crops (e.g. 4:3 vs 16:9).
  LiveTarget forPhoto(double previewAspect, double photoAspect) {
    final scaleX = math.min(1.0, previewAspect / photoAspect);
    final scaleY = math.min(1.0, photoAspect / previewAspect);
    double x(double v) => 0.5 + (v - 0.5) * scaleX;
    double y(double v) => 0.5 + (v - 0.5) * scaleY;
    final b = box;
    return LiveTarget._(
      Offset(x(point.dx), y(point.dy)),
      b == null
          ? null
          : (
              left: x(b.left),
              top: y(b.top),
              right: x(b.right),
              bottom: y(b.bottom),
              score: b.score,
            ),
      local,
      misses,
      precise,
    );
  }

  /// Prefer the last successful scale. Retry the other scale only on a miss
  /// when requested. Both passes use the ordinary full-frame SSD cutoff.
  Future<LiveTarget?> locate(
    RgbBuffer frame,
    TargetDetector detect, {
    RgbBuffer? fullPreview,
    ({TargetWindow window, RgbBuffer image})? nativePatch,
    bool retry = false,
  }) async {
    for (final crop in [local, if (retry) !local]) {
      // An empty precision tile may be inside a larger, unrelated bird.
      // Widen once without falling back to that same full-frame box.
      final widen = precise && box == null && !crop;
      final DetBox? candidate;
      if (crop && nativePatch != null) {
        final boxes = await detect(nativePatch.image);
        candidate = match(boxes.map(nativePatch.window.toFrame));
      } else if (crop || widen) {
        final area = window(frame.width, frame.height, widen: widen);
        final tile = area.tile;
        final input = cropTileAndResize(
          frame,
          x0: tile.x,
          y0: tile.y,
          tileW: tile.side,
          tileH: tile.side,
          maxSide: detectorSide,
        );
        candidate = match((await detect(input)).map(area.toFrame));
      } else {
        candidate = match(await detect(fullPreview ?? frame));
      }
      if (candidate != null) {
        return LiveTarget._(
          _rect(candidate).center,
          candidate,
          crop || widen,
          0,
          precise,
        );
      }
    }
    return null;
  }

  TargetWindow window(int w, int h, {bool widen = false}) {
    final shortSide = math.min(w, h);
    final previous = box;
    final extent = previous == null
        ? 0.0
        : math.max(
            (previous.right - previous.left) * w,
            (previous.bottom - previous.top) * h,
          );
    final side = math
        .max(shortSide / (precise && !widen ? 4 : 2), extent * 2)
        .round()
        .clamp(1, shortSide);
    final x = (point.dx * w - side / 2).round().clamp(0, w - side);
    final y = (point.dy * h - side / 2).round().clamp(0, h - side);
    return TargetWindow(w, h, (x: x, y: y, side: side));
  }
}
