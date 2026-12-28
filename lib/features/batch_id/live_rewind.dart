import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'batch_record.dart';
import 'live_target.dart';
import 'osea_image_engine.dart';
import 'rgb_image_ops.dart';

class RewindFrame {
  const RewindFrame({
    required this.rgb,
    required this.time,
    required this.capturedAt,
    this.detection,
    this.target,
    this.selectionId,
  });

  final RgbBuffer rgb;
  final Duration time;
  final DateTime capturedAt;
  final BatchDetection? detection;
  final LiveTarget? target;

  /// All frames of one uninterrupted tap-to-track selection share this ID.
  final int? selectionId;
}

/// Retains references to completed inference frames. No camera-plane copies,
/// extra model passes, JPEG encoding, or disk writes during live preview.
class LiveRewind {
  static const window = Duration(seconds: 3);
  static const maxBytes = 12 * 1024 * 1024;
  static const maxFrames = 7;

  final List<RewindFrame> _frames = [];
  int get bytes => _frames.fold(0, (sum, f) => sum + f.rgb.bytes.lengthInBytes);

  void clear() => _frames.clear();

  void _expire(Duration now) =>
      _frames.removeWhere((f) => now - f.time > window);

  void offer(RewindFrame frame) {
    _expire(frame.time);
    final size = frame.rgb.bytes.lengthInBytes;
    if (size == 0 || size > maxBytes) return;
    final count = math.min(maxFrames, maxBytes ~/ size);
    final slotMs = window.inMilliseconds ~/ math.max(1, count - 1);
    if (_frames.isNotEmpty &&
        (_frames.last.time.inMilliseconds ~/ slotMs ==
            frame.time.inMilliseconds ~/ slotMs)) {
      // Keep a glimpse of a bird even if it has already flown away.
      final last = _frames.last;
      if (last.detection != null &&
          (frame.detection == null ||
              last.selectionId != null && frame.selectionId == null)) {
        return;
      }
      _frames.removeLast();
    }
    while (_frames.isNotEmpty &&
        (_frames.length >= maxFrames || bytes + size > maxBytes)) {
      _frames.removeAt(0);
    }
    _frames.add(frame);
  }

  List<RewindFrame> snapshot(Duration now) {
    _expire(now);
    return List.unmodifiable(_frames);
  }
}

Uint8List encodeRewindJpeg(RgbBuffer frame, {int quality = 95}) {
  final image = img.Image.fromBytes(
    width: frame.width,
    height: frame.height,
    bytes: frame.bytes.buffer,
    bytesOffset: frame.bytes.offsetInBytes,
    numChannels: 3,
    order: img.ChannelOrder.rgb,
  );
  return img.encodeJpg(image, quality: quality);
}

/// Pixel-aligned context crop for the magnifier. Keep the same rectangle
/// for display and hit testing, including when shifted away from an edge.
class FocusWindow {
  const FocusWindow(this.left, this.top, this.side, this.width, this.height);

  factory FocusWindow.around(RgbBuffer frame, double x, double y) {
    final side = math.max(1, (math.min(frame.width, frame.height) / 2).round());
    return FocusWindow(
      (frame.width * x - side / 2).round().clamp(0, frame.width - side),
      (frame.height * y - side / 2).round().clamp(0, frame.height - side),
      side,
      frame.width,
      frame.height,
    );
  }

  final int left, top, side, width, height;
  double frameX(double x) => (left + x.clamp(0.0, 1.0) * side) / width;
  double frameY(double y) => (top + y.clamp(0.0, 1.0) * side) / height;
}

Uint8List encodeFocusWindow((RgbBuffer, FocusWindow) input) {
  final (frame, rect) = input;
  return encodeRewindJpeg(
    cropTileAndResize(
      frame,
      x0: rect.left,
      y0: rect.top,
      tileW: rect.side,
      tileH: rect.side,
      maxSide: rect.side,
    ),
  );
}

/// A bounded, aspect-correct detail from the frame that produced the scores.
/// Only the inspector uses this crop. Classification keeps its own transform.
RgbBuffer _targetCrop((RgbBuffer, BatchDetection) input) {
  final (frame, d) = input;
  final marginX = (d.right - d.left) * OseaImageEngine.cropContextMargin;
  final marginY = (d.bottom - d.top) * OseaImageEngine.cropContextMargin;
  final x = ((d.left - marginX) * frame.width).floor().clamp(
    0,
    frame.width - 1,
  );
  final y = ((d.top - marginY) * frame.height).floor().clamp(
    0,
    frame.height - 1,
  );
  final right = ((d.right + marginX) * frame.width).ceil().clamp(
    x + 1,
    frame.width,
  );
  final bottom = ((d.bottom + marginY) * frame.height).ceil().clamp(
    y + 1,
    frame.height,
  );
  return cropTileAndResize(
    frame,
    x0: x,
    y0: y,
    tileW: right - x,
    tileH: bottom - y,
    maxSide: 640,
  );
}

Uint8List _smallPreview(RgbBuffer crop) {
  const side = 160;
  if (math.max(crop.width, crop.height) <= side) return encodeRewindJpeg(crop);
  return encodeRewindJpeg(
    cropTileAndResize(
      crop,
      x0: 0,
      y0: 0,
      tileW: crop.width,
      tileH: crop.height,
      maxSide: side,
    ),
  );
}

Uint8List targetThumbnail((RgbBuffer, BatchDetection) input) =>
    _smallPreview(_targetCrop(input));

/// Keep just the pixels needed for inspection, and decode the larger preview
/// only on demand. The displayed scores belong to this exact image.
class TargetSnapshot {
  const TargetSnapshot(this.thumbnail, this.crop, this.detection);

  final Uint8List thumbnail;
  final RgbBuffer crop;
  final BatchDetection detection;
}

TargetSnapshot prepareTarget((RgbBuffer, BatchDetection) input) {
  final crop = _targetCrop(input);
  return TargetSnapshot(_smallPreview(crop), crop, input.$2);
}

class RewindReview {
  const RewindReview(this.previews, this.recommended);
  final List<Uint8List> previews;
  final int? recommended;
}

/// Run only on demand, off the UI isolate. Select by crop quality, never by
/// species confidence. Empty frames are still available for manual review.
RewindReview prepareRewind(List<RewindFrame> frames) {
  final previews = <Uint8List>[];
  int? best;
  double bestQuality = -1;
  final selected = frames.reversed
      .where((f) => f.selectionId != null && f.detection != null)
      .firstOrNull
      ?.selectionId;
  for (final frame in frames) {
    final rgb = frame.rgb;
    final scale = math.min(1.0, 480 / math.max(rgb.width, rgb.height));
    final small = scale == 1
        ? rgb
        : resizeRgbBilinear(
            rgb,
            math.max(1, (rgb.width * scale).round()),
            math.max(1, (rgb.height * scale).round()),
          );
    previews.add(encodeRewindJpeg(small, quality: 85));
    final d = frame.detection;
    if (d == null || frame.selectionId != selected) continue;
    final quality = computeBirdCropQualityScore(
      rgb,
      top: d.top,
      left: d.left,
      bottom: d.bottom,
      right: d.right,
    ).overall;
    if (quality >= bestQuality) {
      best = previews.length - 1;
      bestQuality = quality;
    }
  }
  return RewindReview(previews, best);
}
