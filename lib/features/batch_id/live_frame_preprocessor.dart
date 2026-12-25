import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:camera/camera.dart';

import 'rgb_image_ops.dart';

/// Fixed dimensions of the subsampled luma grid used for cheap motion checks.
const int kLumaGridW = 16;
const int kLumaGridH = 12;

/// Plain-data snapshot of a [CameraImage] suitable for crossing isolate
/// boundaries.
class YuvFrameInput {
  const YuvFrameInput({
    required this.width,
    required this.height,
    required this.rotation,
    required this.detMaxSide,
    this.uprightMaxSide = 0,
    required this.planes,
    required this.bytesPerRow,
    required this.bytesPerPixel,
  });

  final int width;
  final int height;

  /// Clockwise rotation in degrees (0, 90, 180, 270).
  final int rotation;

  /// Target longest side for the detector frame (e.g. 320).
  final int detMaxSide;

  /// Optional longest-side cap for the upright RGB frame (0 = keep full res).
  /// Allows native 1080p video recording while keeping live AI fast and cool.
  final int uprightMaxSide;

  /// Raw plane bytes (length 1: grayscale, 2: iOS NV12, 3: Android YUV420).
  final List<Uint8List> planes;
  final List<int> bytesPerRow;
  final List<int> bytesPerPixel;
}

/// Output of [preprocessYuvFrame] / [LiveFramePreprocessor.process].
class PreprocessedFrame {
  const PreprocessedFrame({
    required this.upright,
    required this.det,
    required this.lumaGrid,
  });

  /// Full-resolution upright packed RGB frame (for classification crops and
  /// tiled fallback detection).
  final RgbBuffer upright;

  /// Downscaled upright packed RGB frame (longest side `<= detMaxSide`) for
  /// fast full-image SSD detection.
  final RgbBuffer det;

  /// Subsampled 16×12 (192-byte) Y-plane grid for motion detection.
  final Uint8List lumaGrid;
}

/// Single-pass YUV420 → upright packed RGB + detector downscale + luma grid.
///
/// Supports:
/// - 3-plane YUV420 (Android planar I420 and semi-planar NV21/NV12)
/// - 2-plane NV12 (iOS `ImageFormatGroup.yuv420`, interleaved U,V in plane 1)
/// - 1-plane grayscale fallback
PreprocessedFrame preprocessYuvFrame(YuvFrameInput input) {
  final srcW = input.width;
  final srcH = input.height;
  final rot = ((input.rotation % 360) + 360) % 360;
  final swap = rot == 90 || rot == 270;
  final dstW = swap ? srcH : srcW;
  final dstH = swap ? srcW : srcH;

  final uprightBytes = Uint8List(dstW * dstH * 3);
  final dstRowStride = dstW * 3;
  final yBytes = input.planes[0];
  final yRow = input.bytesPerRow[0];
  final yLen = yBytes.length;

  final lumaGrid = _extractLumaGrid(yBytes, srcW, srcH, yRow);

  if (input.planes.length < 2) {
    // Grayscale fallback.
    for (var sy = 0; sy < srcH; sy++) {
      final yRowOff = sy * yRow;
      for (var sx = 0; sx < srcW; sx++) {
        final yi = yRowOff + sx;
        final v = yi < yLen ? yBytes[yi] : 0;
        final dOff = _rotatedOffset(sx, sy, srcW, srcH, rot, dstRowStride);
        uprightBytes[dOff] = v;
        uprightBytes[dOff + 1] = v;
        uprightBytes[dOff + 2] = v;
      }
    }
  } else {
    final bool isTwoPlaneNv12 = input.planes.length == 2;
    final Uint8List uBytes = input.planes[1];
    final Uint8List vBytes = isTwoPlaneNv12 ? input.planes[1] : input.planes[2];
    final int uRow = input.bytesPerRow[1];
    final int uPix = isTwoPlaneNv12 ? (input.bytesPerPixel[1] > 0 ? input.bytesPerPixel[1] : 2) : input.bytesPerPixel[1];
    final int vRow = isTwoPlaneNv12 ? uRow : input.bytesPerRow[2];
    final int vPix = isTwoPlaneNv12 ? uPix : input.bytesPerPixel[2];
    final int uBase = 0;
    final int vBase = isTwoPlaneNv12 ? 1 : 0;
    final int uLen = uBytes.length;
    final int vLen = vBytes.length;

    for (var sy = 0; sy < srcH; sy++) {
      final yRowOff = sy * yRow;
      final uvY = sy >> 1;
      final uRowOff = uvY * uRow + uBase;
      final vRowOff = uvY * vRow + vBase;

      for (var sx = 0; sx < srcW; sx++) {
        final uvX = sx >> 1;
        final yi = yRowOff + sx;
        final ui = uRowOff + uvX * uPix;
        final vi = vRowOff + uvX * vPix;
        final yp = yi < yLen ? yBytes[yi] : 16;
        final up = ui < uLen ? uBytes[ui] : 128;
        final vp = vi < vLen ? vBytes[vi] : 128;

        final c = yp - 16;
        final d = up - 128;
        final e = vp - 128;
        final yTerm = 298 * c + 128;
        var r = (yTerm + 409 * e) >> 8;
        var g = (yTerm - 100 * d - 208 * e) >> 8;
        var b = (yTerm + 516 * d) >> 8;
        if (r < 0) {
          r = 0;
        } else if (r > 255) {
          r = 255;
        }
        if (g < 0) {
          g = 0;
        } else if (g > 255) {
          g = 255;
        }
        if (b < 0) {
          b = 0;
        } else if (b > 255) {
          b = 255;
        }

        final dOff = _rotatedOffset(sx, sy, srcW, srcH, rot, dstRowStride);
        uprightBytes[dOff] = r;
        uprightBytes[dOff + 1] = g;
        uprightBytes[dOff + 2] = b;
      }
    }
  }

  final uprightFull = RgbBuffer(bytes: uprightBytes, width: dstW, height: dstH);
  final fullLongest = math.max(dstW, dstH);
  final RgbBuffer upright;
  if (input.uprightMaxSide > 0 && fullLongest > input.uprightMaxSide) {
    final uScale = input.uprightMaxSide / fullLongest;
    final uW = math.max(1, (dstW * uScale).round());
    final uH = math.max(1, (dstH * uScale).round());
    upright = resizeRgbBilinear(uprightFull, uW, uH);
  } else {
    upright = uprightFull;
  }
  final longest = math.max(upright.width, upright.height);
  final RgbBuffer det;
  if (input.detMaxSide > 0 && longest > input.detMaxSide) {
    final scale = input.detMaxSide / longest;
    final detW = math.max(1, (upright.width * scale).round());
    final detH = math.max(1, (upright.height * scale).round());
    det = resizeRgbBilinear(upright, detW, detH);
  } else {
    det = upright;
  }

  return PreprocessedFrame(
    upright: upright,
    det: det,
    lumaGrid: lumaGrid,
  );
}

int _rotatedOffset(
  int sx,
  int sy,
  int srcW,
  int srcH,
  int rot,
  int dstRowStride,
) {
  final int dx;
  final int dy;
  switch (rot) {
    case 90:
      dx = srcH - 1 - sy;
      dy = sx;
    case 180:
      dx = srcW - 1 - sx;
      dy = srcH - 1 - sy;
    case 270:
      dx = sy;
      dy = srcW - 1 - sx;
    default:
      dx = sx;
      dy = sy;
  }
  return dy * dstRowStride + dx * 3;
}

Uint8List _extractLumaGrid(Uint8List yBytes, int w, int h, int yRow) {
  final grid = Uint8List(kLumaGridW * kLumaGridH);
  if (w <= 0 || h <= 0) return grid;
  final yLen = yBytes.length;
  var gi = 0;
  for (var gy = 0; gy < kLumaGridH; gy++) {
    final sy = ((gy + 0.5) * h / kLumaGridH).floor().clamp(0, h - 1);
    final rowOff = sy * yRow;
    for (var gx = 0; gx < kLumaGridW; gx++) {
      final sx = ((gx + 0.5) * w / kLumaGridW).floor().clamp(0, w - 1);
      final idx = rowOff + sx;
      grid[gi++] = idx < yLen ? yBytes[idx] : 0;
    }
  }
  return grid;
}

// -----------------------------------------------------------------------------
// Persistent background worker isolate
// -----------------------------------------------------------------------------

void _preprocessWorkerEntry(SendPort mainPort) {
  final workerPort = ReceivePort();
  mainPort.send(workerPort.sendPort);

  workerPort.listen((dynamic message) {
    if (message is! Map<String, Object?>) return;
    final id = message['id'] as int;
    try {
      final rawPlanes = message['planes'] as List<Object?>;
      final planes = <Uint8List>[
        for (final t in rawPlanes)
          (t as TransferableTypedData).materialize().asUint8List(),
      ];
      final input = YuvFrameInput(
        width: message['width'] as int,
        height: message['height'] as int,
        rotation: message['rotation'] as int,
        detMaxSide: message['detMaxSide'] as int,
        uprightMaxSide: (message['uprightMaxSide'] as int?) ?? 0,
        planes: planes,
        bytesPerRow: (message['bytesPerRow'] as List<Object?>).cast<int>(),
        bytesPerPixel: (message['bytesPerPixel'] as List<Object?>).cast<int>(),
      );
      final result = preprocessYuvFrame(input);
      final sameDet = identical(result.det.bytes, result.upright.bytes);
      mainPort.send(<String, Object?>{
        'id': id,
        'uprightW': result.upright.width,
        'uprightH': result.upright.height,
        'upright': TransferableTypedData.fromList([result.upright.bytes]),
        'detW': result.det.width,
        'detH': result.det.height,
        'detSame': sameDet,
        'det': sameDet
            ? null
            : TransferableTypedData.fromList([result.det.bytes]),
        'lumaGrid': TransferableTypedData.fromList([result.lumaGrid]),
      });
    } catch (e) {
      mainPort.send(<String, Object?>{
        'id': id,
        'error': e.toString(),
      });
    }
  });
}

/// Runs YUV→upright RGB conversion, detector downscaling, and luma motion-grid
/// extraction on a single persistent background [Isolate] so the UI thread stays
/// responsive and battery/thermal overhead stays low.
class LiveFramePreprocessor {
  Isolate? _isolate;
  ReceivePort? _receivePort;
  SendPort? _workerPort;
  Future<void>? _spawning;
  bool _disposed = false;
  int _nextId = 0;
  final Map<int, Completer<PreprocessedFrame?>> _pending = {};

  Future<void> _ensureStarted() async {
    if (_disposed || _workerPort != null) return;
    if (_spawning != null) {
      await _spawning;
      return;
    }
    final completer = Completer<void>();
    _spawning = completer.future;
    final port = ReceivePort();
    _receivePort = port;
    final ready = Completer<SendPort>();

    port.listen((dynamic message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is! Map<String, Object?>) return;
      final id = message['id'] as int?;
      if (id == null) return;
      final pending = _pending.remove(id);
      if (pending == null || pending.isCompleted) return;
      if (message.containsKey('error')) {
        pending.completeError(StateError(message['error'] as String));
        return;
      }
      final uprightBytes =
          (message['upright'] as TransferableTypedData).materialize().asUint8List();
      final upright = RgbBuffer(
        bytes: uprightBytes,
        width: message['uprightW'] as int,
        height: message['uprightH'] as int,
      );
      final detSame = message['detSame'] as bool;
      final det = detSame
          ? upright
          : RgbBuffer(
              bytes: (message['det'] as TransferableTypedData)
                  .materialize()
                  .asUint8List(),
              width: message['detW'] as int,
              height: message['detH'] as int,
            );
      final lumaGrid =
          (message['lumaGrid'] as TransferableTypedData).materialize().asUint8List();
      pending.complete(
        PreprocessedFrame(upright: upright, det: det, lumaGrid: lumaGrid),
      );
    });

    try {
      final isolate = await Isolate.spawn(_preprocessWorkerEntry, port.sendPort);
      if (_disposed) {
        isolate.kill(priority: Isolate.immediate);
        port.close();
        completer.complete();
        return;
      }
      _isolate = isolate;
      _workerPort = await ready.future;
      completer.complete();
    } catch (e, st) {
      port.close();
      _receivePort = null;
      _spawning = null;
      completer.completeError(e, st);
      rethrow;
    }
  }

  /// Processes a live [CameraImage] on the worker isolate.
  ///
  /// Returns `null` if the preprocessor was disposed before or during the call.
  Future<PreprocessedFrame?> process(
    CameraImage frame, {
    required int rotation,
    int detMaxSide = 320,
    int uprightMaxSide = 960,
  }) async {
    if (_disposed || frame.planes.isEmpty) return null;
    await _ensureStarted();
    final worker = _workerPort;
    if (_disposed || worker == null) return null;

    final id = _nextId++;
    final completer = Completer<PreprocessedFrame?>();
    _pending[id] = completer;

    final transferablePlanes = <TransferableTypedData>[
      for (final p in frame.planes) TransferableTypedData.fromList([p.bytes]),
    ];
    final rowStrides = <int>[for (final p in frame.planes) p.bytesPerRow];
    final pixelStrides = <int>[for (final p in frame.planes) p.bytesPerPixel ?? 1];

    worker.send(<String, Object?>{
      'id': id,
      'width': frame.width,
      'height': frame.height,
      'rotation': rotation,
      'detMaxSide': detMaxSide,
      'uprightMaxSide': uprightMaxSide,
      'planes': transferablePlanes,
      'bytesPerRow': rowStrides,
      'bytesPerPixel': pixelStrides,
    });

    return completer.future;
  }

  /// Stops the worker isolate and resolves any in-flight calls with `null`.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final isolate = _isolate;
    _isolate = null;
    _workerPort = null;
    final port = _receivePort;
    _receivePort = null;
    for (final c in _pending.values) {
      if (!c.isCompleted) c.complete(null);
    }
    _pending.clear();
    isolate?.kill(priority: Isolate.immediate);
    port?.close();
  }
}
