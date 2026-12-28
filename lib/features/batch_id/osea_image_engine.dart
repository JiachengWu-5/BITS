import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import '../inference/ort_session_options.dart';
import 'batch_record.dart';
import 'rgb_image_ops.dart';

/// Detector box, normalized to the upright image.
typedef DetBox = ({double top, double left, double bottom, double right, double score});

/// Tile-local detector box mapped to upright image coordinates along with
/// flags indicating which edges touched an interior tile seam (used to merge
/// a single bird sliced across overlapping 2x2 / 3x3 tiles).
typedef TileDetBox = ({
  DetBox box,
  bool touchesLeftSeam,
  bool touchesRightSeam,
  bool touchesTopSeam,
  bool touchesBottomSeam,
});

/// Which detection stages [OseaImageEngine.identifyImage] /
/// [OseaImageEngine.detectRgb] may run.
enum DetectionCascade {
  /// All stages: full image, gray-padded, 2x2 tiles, 3x3 tiles (batch photos).
  full,

  /// Only the full-image stage (live camera, normal frames).
  fullImageOnly,

  /// Only the padded and tiled stages (legacy combined extras fallback).
  extrasOnly,

  /// Only the gray-padded stage (stage 2).
  paddedOnly,

  /// Only the 2x2 tiled stage (stage 3).
  grid2x2Only,

  /// Only the 3x3 tiled stage (stage 4).
  grid3x3Only,
}

class ClassifyCropResult {
  const ClassifyCropResult({required this.hits, required this.rawHits});
  final List<BatchSpeciesHit> hits;
  final List<BatchSpeciesHit> rawHits;
}

class OseaImageResult {
  const OseaImageResult({
    required this.detected,
    required this.detections,
    this.fullFrameHits = const [],
    this.fullFrameRawHits = const [],
    this.usedPaddedPass = false,
    this.detectionStage = 'none',
  });

  /// Whether the detector found at least one bird.
  final bool detected;

  /// Every detected bird (up to [OseaImageEngine.maxBoxesPerImage]), sorted by
  /// detector score, each with its own classification.
  final List<BatchDetection> detections;

  /// Full-frame classification guess when nothing was detected (region-filtered).
  final List<BatchSpeciesHit> fullFrameHits;

  /// Unfiltered full-frame top hits (for debugging / filter-off compare).
  final List<BatchSpeciesHit> fullFrameRawHits;

  /// True when the bird was only found by the padded second pass.
  final bool usedPaddedPass;

  /// Which cascade stage found the bird: p1_full, p2_pad, p3_2x2, p4_3x3,
  /// or none. 'skipped' is never used; live frames that did not run the
  /// extra stages report none.
  final String detectionStage;

  double? get bestDetectorScore =>
      detections.isEmpty ? null : detections.first.detectorScore;
}

class _OseaSpecies {
  const _OseaSpecies(this.zh, this.en, this.sci);
  final String zh;
  final String en;
  final String sci;
}

/// Decodes and EXIF-orients image bytes into a packed [RgbBuffer] in a
/// background isolate.
RgbBuffer _decodeAndOrientBytes(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) {
    throw const FormatException('Unsupported image');
  }
  return rgbBufferFromImage(img.bakeOrientation(decoded));
}

class OseaImageEngine {
  OseaImageEngine();

  final OnnxRuntime _ort = OnnxRuntime();
  OrtSession? _detect;
  OrtSession? _yoloDetect;
  OrtSession? _classify;
  List<_OseaSpecies> _info = const [];
  bool _loaded = false;

  /// Reusable detector input tensor (`[1, 3, 640, 640]`) for YOLOv10n.
  final Float32List _yoloTensorBuf =
      Float32List(3 * yoloInputSize * yoloInputSize);

  /// Reusable classifier input tensor (`[1, 3, 224, 224]`) to avoid per-crop
  /// 600 KB allocations on the live camera hot path.
  final Float32List _clsTensorBuf = Float32List(3 * 224 * 224);

  /// Parsed `bird_info.json` cached across engine instances.
  static List<_OseaSpecies>? _cachedInfo;

  /// Precomputed per-channel `(gamma(v/255) - mean[c]) / std[c]` LUTs keyed by
  /// gamma value.
  static final Map<double, List<Float32List>> _gammaNormLuts = {};

  /// Region species (OSEA indices) that receive the soft prior bonus on their
  /// logits before softmax. Species outside the set are never removed.
  /// Null or empty = no region prior.
  Set<int>? allowedClasses;

  /// Optional continuous per-class logit bonuses (e.g. from
  /// BirdNET+ Geomodel V4.1 spatiotemporal scores). When non-empty, takes
  /// precedence over binary [allowedClasses] + [regionPriorBonus].
  Map<int, double>? classPriorBonuses;

  /// Soft prior bonus added to the logits of [allowedClasses].
  /// Raised to +5.5 so local species (e.g. local Turdus mandarinus)
  /// reliably beat Western-dataset-biased congeners (e.g. Turdus merula)
  /// while still allowing unmistakable vagrants/escapees to surface.
  double regionPriorBonus = softPriorBonus;

  /// COCO `bird` class index for SSD MobileNet (primary detector).
  static const int birdClassIndex = 16;

  /// COCO `bird` class index for YOLOv10n (bounded fallback detector).
  static const int yoloBirdClassIndex = 14;
  static const int yoloInputSize = 640;
  static const double minDetectScore = 0.5;

  /// Tiled SSD stages (2x2 / 3x3) use a lower detector threshold (bench: 0.35).
  static const double tileDetectScore = 0.35;

  /// Gray-padded SSD stage uses 0.35 so whole-bird close-ups win before
  /// falling into 2x2 tiling.
  static const double paddedDetectScore = 0.35;

  /// Threshold for the bounded YOLOv10n fallback (full + gray-padded only).
  static const double yoloMinDetectScore = 0.25;

  /// Context padding fraction added around the expanded square crop passed to
  /// the species classifier.
  static const double cropContextMargin = 0.15;
  static const double softPriorBonus = 5.5;

  /// Brightness variants whose logits are averaged (bench: 1.0, 0.7, 0.5).
  static const List<double> gammaValues = [1.0, 0.7, 0.5];

  /// When the first gamma pass reaches this top-1 confidence (after any active
  /// region/geo prior), skip the remaining TTA gamma passes to save ~66% CNN
  /// compute and heat on clear shots.
  static const double ttaEarlyStopConfidence = 0.85;
  static const int maxBoxesPerImage = 6;

  /// Cross-tile / nested duplicate box suppression thresholds.
  /// A lower-scoring box is dropped when it strongly overlaps an already-kept
  /// box (IoU >= 0.50), or when it is mostly contained inside a kept box
  /// (IoS >= 0.75) while still sharing meaningful overlap (IoU >= 0.25) so a
  /// small foreground bird is not swallowed by a much larger box.
  static const double duplicateIouThreshold = 0.50;
  static const double duplicateIosThreshold = 0.75;
  static const double duplicateIosMinIou = 0.25;

  /// Post-classification duplicate suppression thresholds (close-up birds).
  static const double sameSpeciesIouThreshold = 0.25;
  static const double sameSpeciesIosThreshold = 0.70;
  static const double nestedPartIosThreshold = 0.85;
  static const double nestedPartConfidenceMargin = 0.10;
  static const List<double> mean = [0.485, 0.456, 0.406];
  static const List<double> std = [0.229, 0.224, 0.225];
  static const int _clsInputSize = 224;

  /// Returns 3 precomputed 256-entry LUTs (`[lutR, lutG, lutB]`) fusing gamma
  /// correction and ImageNet normalization for [gamma].
  ///
  /// Matches the original two-step math:
  /// `q = (pow(v / 255.0, gamma) * 255.0 + 0.5).clamp(0.0, 255.0).floor()`
  /// `lut[c][v] = ((q / 255.0) - mean[c]) / std[c]`
  static List<Float32List> normLutsForGamma(double gamma) {
    final existing = _gammaNormLuts[gamma];
    if (existing != null) return existing;
    final luts = List<Float32List>.generate(3, (_) => Float32List(256));
    for (var v = 0; v < 256; v++) {
      final int q;
      if (gamma == 1.0) {
        q = v;
      } else {
        final x = math.pow(v / 255.0, gamma) * 255.0 + 0.5;
        q = x.clamp(0.0, 255.0).floor();
      }
      final nf = q / 255.0;
      luts[0][v] = (nf - mean[0]) / std[0];
      luts[1][v] = (nf - mean[1]) / std[1];
      luts[2][v] = (nf - mean[2]) / std[2];
    }
    _gammaNormLuts[gamma] = luts;
    return luts;
  }

  /// Computes the top-[k] softmax probabilities in O(N) time without allocating
  /// full-size exponent or sort-index lists.
  ///
  /// When [priorBonuses] is non-empty, its per-index bonus is added to
  /// matching logits before both ranking and normalization (taking precedence
  /// over binary [priorClasses] + [priorBonus]). Otherwise, when [priorClasses]
  /// is non-empty, [priorBonus] is added to matching logits.
  static List<({int index, double prob})> topKSoftmax(
    List<double> logits,
    int k, {
    Set<int>? priorClasses,
    double priorBonus = 0.0,
    Map<int, double>? priorBonuses,
  }) {
    final n = logits.length;
    if (n == 0 || k <= 0) return const [];
    final limit = k < n ? k : n;
    final Map<int, double>? bonusMap =
        (priorBonuses != null && priorBonuses.isNotEmpty) ? priorBonuses : null;
    final Set<int>? prior = (bonusMap == null &&
            priorClasses != null &&
            priorClasses.isNotEmpty &&
            priorBonus != 0.0)
        ? priorClasses
        : null;

    final topIdx = List<int>.filled(limit, -1);
    final topVal = List<double>.filled(limit, double.negativeInfinity);
    var filled = 0;
    var maxV = double.negativeInfinity;

    for (var i = 0; i < n; i++) {
      var v = logits[i];
      if (bonusMap != null) {
        final b = bonusMap[i];
        if (b != null) v += b;
      } else if (prior != null && prior.contains(i)) {
        v += priorBonus;
      }
      if (v > maxV) maxV = v;

      if (filled < limit) {
        var pos = filled;
        while (pos > 0 && v > topVal[pos - 1]) {
          topVal[pos] = topVal[pos - 1];
          topIdx[pos] = topIdx[pos - 1];
          pos--;
        }
        topVal[pos] = v;
        topIdx[pos] = i;
        filled++;
      } else if (v > topVal[limit - 1]) {
        var pos = limit - 1;
        while (pos > 0 && v > topVal[pos - 1]) {
          topVal[pos] = topVal[pos - 1];
          topIdx[pos] = topIdx[pos - 1];
          pos--;
        }
        topVal[pos] = v;
        topIdx[pos] = i;
      }
    }

    var sumExp = 0.0;
    for (var i = 0; i < n; i++) {
      var v = logits[i];
      if (bonusMap != null) {
        final b = bonusMap[i];
        if (b != null) v += b;
      } else if (prior != null && prior.contains(i)) {
        v += priorBonus;
      }
      sumExp += math.exp(v - maxV);
    }

    return [
      for (var i = 0; i < filled; i++)
        (
          index: topIdx[i],
          prob: sumExp > 0.0 ? math.exp(topVal[i] - maxV) / sumExp : 0.0,
        ),
    ];
  }

  Future<void> load() async {
    if (_loaded) return;
    final dir = await getApplicationSupportDirectory();
    final modelDir = Directory(dir.path + '/osea_models');
    if (!await modelDir.exists()) {
      await modelDir.create(recursive: true);
    }
    final detPath = await _materializeAsset(
      'assets/models/osea/ssd_mobilenet.onnx',
      modelDir.path + '/ssd_mobilenet.onnx',
    );
    final clsPath = await _materializeAsset(
      'assets/models/osea/bird_model.onnx',
      modelDir.path + '/bird_model.onnx',
    );
    final cached = _cachedInfo;
    if (cached != null) {
      _info = cached;
    } else {
      final infoRaw = await rootBundle.loadString('assets/models/osea/bird_info.json');
      final list = jsonDecode(infoRaw) as List<dynamic>;
      final parsed = list.map((e) {
        final row = e as List<dynamic>;
        return _OseaSpecies(
          row[0] as String? ?? '',
          row[1] as String? ?? '',
          row[2] as String? ?? '',
        );
      }).toList(growable: false);
      _cachedInfo = parsed;
      _info = parsed;
    }

    _detect = await _ort.createSession(
      detPath,
      options: buildOrtSessionOptions(intraOpNumThreads: 2),
    );
    _classify = await _ort.createSession(
      clsPath,
      options: buildOrtSessionOptions(intraOpNumThreads: 2),
    );
    _loaded = true;
  }

  Future<OrtSession> _ensureYoloLoaded() async {
    final existing = _yoloDetect;
    if (existing != null) return existing;
    final dir = await getApplicationSupportDirectory();
    final modelDir = Directory(dir.path + '/osea_models');
    if (!await modelDir.exists()) {
      await modelDir.create(recursive: true);
    }
    final yoloPath = await _materializeAsset(
      'assets/models/osea/yolov10n.onnx',
      modelDir.path + '/yolov10n.onnx',
    );
    final session = await _ort.createSession(
      yoloPath,
      options: buildOrtSessionOptions(intraOpNumThreads: 2),
    );
    _yoloDetect = session;
    return session;
  }

  Future<String> _materializeAsset(String asset, String destPath) async {
    final dest = File(destPath);
    if (await dest.exists() && await dest.length() > 0) {
      return destPath;
    }
    final data = await rootBundle.load(asset);
    await dest.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );
    return destPath;
  }

  /// Detects every bird (cascade) and classifies each crop with the combined
  /// pipeline (3-gamma logit average + soft region prior, no cutoff).
  ///
  /// Boxes are normalized to the upright (EXIF-oriented) image, so they line
  /// up with what Flutter draws. When no bird is detected
  /// [OseaImageResult.detected] is false (未识别: 未检测到鸟).
  Future<OseaImageResult> identify(
    Uint8List bytes, {
    int maxSide = 1280,
    bool classifyFullFrameFallback = false,
    Future<DetBox?> Function(RgbBuffer)? locateSubject,
  }) async {
    await load();
    final upright = await compute(_decodeAndOrientBytes, bytes);
    return _identifyRgb(
      upright,
      maxSide: maxSide,
      classifyFullFrameFallback: classifyFullFrameFallback,
      cascade: DetectionCascade.full,
      locateSubject: locateSubject,
      gammas: gammaValues,
      computeRawHits: true,
    );
  }

  /// Border added on each side, as a fraction of that side's length.
  static const double paddedFallbackBorder = 0.5;

  /// Longest side of the padded canvas fed to the detector.
  static const int paddedFallbackSide = 640;

  /// Second detection pass on a gray-padded, downscaled copy built in a single
  /// packed-RGB buffer. Returned boxes are mapped back to normalized coordinates
  /// of [working] and clamped.
  Future<List<DetBox>> _detectBirdsPaddedRgb(
    RgbBuffer working, {
    int maxSide = paddedFallbackSide,
  }) async {
    final padded = buildGrayPaddedRgb(
      working,
      borderFrac: paddedFallbackBorder,
      maxSide: maxSide,
    );
    final found = await _detectBirdsRgb(
      padded.buffer,
      minScore: paddedDetectScore,
    );
    final sx = padded.scaleX;
    final sy = padded.scaleY;
    final offX = padded.padOffsetX;
    final offY = padded.padOffsetY;
    double cx(double v) => v.clamp(0.0, 1.0).toDouble();
    return found
        .map((d) => (
              top: cx(d.top * sy - offY),
              left: cx(d.left * sx - offX),
              bottom: cx(d.bottom * sy - offY),
              right: cx(d.right * sx - offX),
              score: d.score,
            ))
        .where((d) => d.right > d.left && d.bottom > d.top)
        .toList();
  }

  /// Gray-padded YOLOv10n fallback pass (bounded, never run on tiles).
  Future<List<DetBox>> _detectBirdsYoloPaddedRgb(
    RgbBuffer working, {
    int maxSide = paddedFallbackSide,
  }) async {
    final padded = buildGrayPaddedRgb(
      working,
      borderFrac: paddedFallbackBorder,
      maxSide: maxSide,
    );
    final found = await _detectBirdsYoloRgb(
      padded.buffer,
      minScore: yoloMinDetectScore,
    );
    final sx = padded.scaleX;
    final sy = padded.scaleY;
    final offX = padded.padOffsetX;
    final offY = padded.padOffsetY;
    double cx(double v) => v.clamp(0.0, 1.0).toDouble();
    return found
        .map((d) => (
              top: cx(d.top * sy - offY),
              left: cx(d.left * sx - offX),
              bottom: cx(d.bottom * sy - offY),
              right: cx(d.right * sx - offX),
              score: d.score,
            ))
        .where((d) => d.right > d.left && d.bottom > d.top)
        .toList();
  }

  /// Fast detection-only entry point operating directly on packed RGB buffers
  /// (used by the live camera pipeline).
  ///
  /// When [detectorFrame] is provided it is reused for `fullImageOnly` / `full`
  /// stage 1 instead of downscaling [upright] again.
  Future<({List<DetBox> boxes, String stage})> detectRgb(
    RgbBuffer upright, {
    RgbBuffer? detectorFrame,
    DetectionCascade cascade = DetectionCascade.fullImageOnly,
    int? detectorMaxSide = 320,
    bool paddedFallback = true,
    bool deduplicate = true,
  }) async {
    await load();
    var detections = <DetBox>[];
    var stage = 'none';

    final runFull =
        cascade == DetectionCascade.full || cascade == DetectionCascade.fullImageOnly;
    if (runFull) {
      final frame = detectorFrame ?? _downscaleIfNeeded(upright, detectorMaxSide);
      detections = await _detectBirdsRgb(frame);
      if (detections.isNotEmpty) stage = 'p1_full';
    }

    if (detections.isEmpty) {
      final runPadded = paddedFallback &&
          (cascade == DetectionCascade.full ||
              cascade == DetectionCascade.extrasOnly ||
              cascade == DetectionCascade.paddedOnly);
      if (runPadded) {
        final padSide = detectorMaxSide ?? paddedFallbackSide;
        final padFrame = detectorFrame ?? _downscaleIfNeeded(upright, padSide);
        detections = await _detectBirdsPaddedRgb(
          padFrame,
          maxSide: math.min(paddedFallbackSide, padSide),
        );
        if (detections.isNotEmpty) stage = 'p2_pad';

        // Bounded YOLOv10n fallback (at most 2 calls, never on tiles):
        // rescues close-up birds that SSD misses before falling into tiling.
        if (detections.isEmpty) {
          final yoloFrame = _downscaleIfNeeded(upright, yoloInputSize);
          detections = await _detectBirdsYoloRgb(yoloFrame);
          if (detections.isNotEmpty) stage = 'p2_pad';
        }
        if (detections.isEmpty) {
          detections = await _detectBirdsYoloPaddedRgb(
            detectorFrame ?? _downscaleIfNeeded(upright, paddedFallbackSide),
            maxSide: paddedFallbackSide,
          );
          if (detections.isNotEmpty) stage = 'p2_pad';
        }
      }
    }

    if (detections.isEmpty) {
      final run2x2 = cascade == DetectionCascade.full ||
          cascade == DetectionCascade.extrasOnly ||
          cascade == DetectionCascade.grid2x2Only;
      if (run2x2) {
        detections = await _detectGridRgb(
          upright,
          2,
          0.60,
          tileDetectScore,
          tileMaxSide: detectorMaxSide,
        );
        if (detections.isNotEmpty) stage = 'p3_2x2';
      }
    }

    if (detections.isEmpty) {
      final run3x3 = cascade == DetectionCascade.full ||
          cascade == DetectionCascade.extrasOnly ||
          cascade == DetectionCascade.grid3x3Only;
      if (run3x3) {
        detections = await _detectGridRgb(
          upright,
          3,
          0.42,
          tileDetectScore,
          tileMaxSide: detectorMaxSide,
        );
        if (detections.isNotEmpty) stage = 'p4_3x3';
      }
    }

    if (deduplicate) {
      detections = suppressDuplicateBoxes(detections);
    } else {
      detections.sort((a, b) => b.score.compareTo(a.score));
    }

    return (boxes: detections, stage: stage);
  }

  /// Classifies a single detected [box] cropped from packed RGB [upright].
  Future<BatchDetection> classifyBoxRgb(
    RgbBuffer upright,
    DetBox box, {
    List<double> gammas = const [1.0],
    bool computeRawHits = false,
    // Optional local pixel coordinates. The result stays in the full frame.
    DetBox? sampleBox,
  }) async {
    await load();
    final sample = sampleBox ?? box;
    final rgb224 = cropSquareContextAndResizeRgb(
      upright,
      top: sample.top,
      left: sample.left,
      bottom: sample.bottom,
      right: sample.right,
      dstW: _clsInputSize,
      dstH: _clsInputSize,
      contextMargin: cropContextMargin,
    );
    final classified = await _classifyCropRgb224(
      rgb224,
      gammas: gammas,
      computeRawHits: computeRawHits,
    );
    return BatchDetection(
      left: box.left.clamp(0.0, 1.0),
      top: box.top.clamp(0.0, 1.0),
      right: box.right.clamp(0.0, 1.0),
      bottom: box.bottom.clamp(0.0, 1.0),
      detectorScore: box.score,
      hits: classified.hits,
      rawHits: classified.rawHits,
    );
  }

  /// Combined pipeline for an already decoded, upright image (photos or
  /// camera frames).
  ///
  /// Detection cascade (hybrid SSD primary + bounded YOLOv10n fallback):
  ///  1. full 1280 working image via SSD @0.50
  ///  2. gray-padded SSD @0.35, then bounded YOLOv10n full + gray-padded @0.25
  ///  3. 2x2 tiles (60%) via fast SSD @0.35 (relaxed seam epsilon 0.06)
  ///  4. 3x3 tiles (42%) via fast SSD @0.35 (relaxed seam epsilon 0.06)
  /// [cascade] decides which stages may run: [DetectionCascade.full] runs all
  /// (batch photos); [DetectionCascade.fullImageOnly] stops after stage 1;
  /// [DetectionCascade.extrasOnly] runs stages 2-4 only; and the single-stage
  /// values (`paddedOnly`, `grid2x2Only`, `grid3x3Only`) run one stage each.
  Future<OseaImageResult> identifyImage(
    img.Image upright, {
    int maxSide = 1280,
    bool classifyFullFrameFallback = false,
    bool paddedFallback = true,
    Set<int>? allowedClasses,
    DetectionCascade cascade = DetectionCascade.full,
    bool deduplicate = true,
    List<double> gammas = gammaValues,
    bool computeRawHits = true,
    int? detectorMaxSide,
  }) async {
    if (allowedClasses != null) {
      this.allowedClasses = allowedClasses;
    }
    await load();
    return _identifyRgb(
      rgbBufferFromImage(upright),
      maxSide: maxSide,
      classifyFullFrameFallback: classifyFullFrameFallback,
      paddedFallback: paddedFallback,
      cascade: cascade,
      deduplicate: deduplicate,
      gammas: gammas,
      computeRawHits: computeRawHits,
      detectorMaxSide: detectorMaxSide,
    );
  }

  Future<OseaImageResult> _identifyRgb(
    RgbBuffer upright, {
    required int maxSide,
    required bool classifyFullFrameFallback,
    bool paddedFallback = true,
    required DetectionCascade cascade,
    bool deduplicate = true,
    required List<double> gammas,
    required bool computeRawHits,
    int? detectorMaxSide,
    Future<DetBox?> Function(RgbBuffer)? locateSubject,
  }) async {
    final working = _downscaleIfNeeded(upright, maxSide);
    final List<DetBox> detections;
    final String stage;
    if (locateSubject == null) {
      final result = await detectRgb(
        upright,
        detectorFrame: detectorMaxSide == null
            ? working
            : _downscaleIfNeeded(working, detectorMaxSide),
        cascade: cascade,
        detectorMaxSide: detectorMaxSide,
        paddedFallback: paddedFallback,
        deduplicate: deduplicate,
      );
      detections = result.boxes;
      stage = result.stage;
    } else {
      // Re-detect on the actual photo. Never transfer a preview prediction,
      // or substitute an unrelated bird if the selected subject has gone.
      final subject = await locateSubject(working);
      detections = [if (subject != null) subject];
      stage = subject == null ? 'none' : 'target';
    }

    final out = <BatchDetection>[];
    if (detections.isNotEmpty) {
      for (final d in detections.take(maxBoxesPerImage)) {
        // All boxes are normalized; crops come from the 1280 working image.
        final rgb224 = cropSquareContextAndResizeRgb(
          working,
          top: d.top,
          left: d.left,
          bottom: d.bottom,
          right: d.right,
          dstW: _clsInputSize,
          dstH: _clsInputSize,
          contextMargin: cropContextMargin,
        );
        final classified = await _classifyCropRgb224(
          rgb224,
          gammas: gammas,
          computeRawHits: computeRawHits,
        );
        final quality = computeBirdCropQualityScore(
          working,
          top: d.top,
          left: d.left,
          bottom: d.bottom,
          right: d.right,
        );
        out.add(BatchDetection(
          left: d.left.clamp(0.0, 1.0),
          top: d.top.clamp(0.0, 1.0),
          right: d.right.clamp(0.0, 1.0),
          bottom: d.bottom.clamp(0.0, 1.0),
          detectorScore: d.score,
          hits: classified.hits,
          rawHits: classified.rawHits,
          qualityScore: quality.overall,
          sharpnessScore: quality.sharpness,
          exposureScore: quality.exposure,
          framingScore: quality.framing,
        ));
      }
      final finalOut = deduplicate ? suppressDuplicateDetections(out) : out;
      return OseaImageResult(
        detected: true,
        detections: finalOut,
        usedPaddedPass: stage == 'p2_pad',
        detectionStage: stage,
      );
    }
    if (!classifyFullFrameFallback) {
      return const OseaImageResult(detected: false, detections: []);
    }
    final full224 = resizeRgbBilinear(working, _clsInputSize, _clsInputSize);
    final classified = await _classifyCropRgb224(
      full224.bytes,
      gammas: gammas,
      computeRawHits: computeRawHits,
    );
    return OseaImageResult(
      detected: false,
      detections: const [],
      fullFrameHits: classified.hits,
      fullFrameRawHits: classified.rawHits,
    );
  }

  static RgbBuffer _downscaleIfNeeded(RgbBuffer src, int? maxSide) {
    if (maxSide == null || maxSide <= 0) return src;
    final longest = math.max(src.width, src.height);
    if (longest <= maxSide) return src;
    final scale = maxSide / longest;
    return resizeRgbBilinear(
      src,
      math.max(1, (src.width * scale).round()),
      math.max(1, (src.height * scale).round()),
    );
  }

  /// Greedy duplicate-box suppression sorted by detector score descending.
  /// Drops a lower-scoring box if it largely overlaps a kept box (high IoU)
  /// or is mostly contained inside a kept box (high intersection-over-smaller
  /// with a minimum IoU guard so distinct nearby/smaller birds stay separate).
  static List<DetBox> suppressDuplicateBoxes(
    List<DetBox> boxes, {
    double iouThreshold = duplicateIouThreshold,
    double iosThreshold = duplicateIosThreshold,
    double iosMinIou = duplicateIosMinIou,
  }) {
    if (boxes.length <= 1) return List<DetBox>.of(boxes);
    final sorted = List<DetBox>.of(boxes)
      ..sort((a, b) => b.score.compareTo(a.score));
    final kept = <DetBox>[];
    for (final cand in sorted) {
      var duplicate = false;
      for (final ref in kept) {
        final metrics = boxOverlapMetrics(ref, cand);
        if (metrics.iou >= iouThreshold ||
            (metrics.ios >= iosThreshold && metrics.iou >= iosMinIou)) {
          duplicate = true;
          break;
        }
      }
      if (!duplicate) {
        kept.add(cand);
      }
    }
    return kept;
  }

  /// Post-classification duplicate suppression to eliminate multiple boxes on
  /// a single close-up bird (e.g. body box + head/wing sub-box, or tiled
  /// partial overlaps classified as the same species).
  static List<BatchDetection> suppressDuplicateDetections(
    List<BatchDetection> detections,
  ) {
    if (detections.length <= 1) return List<BatchDetection>.of(detections);
    final sorted = List<BatchDetection>.of(detections)
      ..sort((a, b) {
        final cmp = b.detectorScore.compareTo(a.detectorScore);
        if (cmp != 0) return cmp;
        return b.confidence.compareTo(a.confidence);
      });
    final kept = <BatchDetection>[];
    for (final cand in sorted) {
      final candBox = (
        top: cand.top,
        left: cand.left,
        bottom: cand.bottom,
        right: cand.right,
        score: cand.detectorScore,
      );
      final candArea =
          math.max(0.0, cand.right.clamp(0.0, 1.0) - cand.left.clamp(0.0, 1.0)) *
              math.max(0.0, cand.bottom.clamp(0.0, 1.0) - cand.top.clamp(0.0, 1.0));
      final candModelIdx = cand.bestHit?.modelIndex;
      var duplicate = false;
      for (final ref in kept) {
        final refBox = (
          top: ref.top,
          left: ref.left,
          bottom: ref.bottom,
          right: ref.right,
          score: ref.detectorScore,
        );
        final refArea =
            math.max(0.0, ref.right.clamp(0.0, 1.0) - ref.left.clamp(0.0, 1.0)) *
                math.max(0.0, ref.bottom.clamp(0.0, 1.0) - ref.top.clamp(0.0, 1.0));
        final metrics = boxOverlapMetrics(refBox, candBox);
        final refModelIdx = ref.bestHit?.modelIndex;
        final sameSpecies = refModelIdx != null &&
            candModelIdx != null &&
            refModelIdx == candModelIdx;
        if (sameSpecies &&
            (metrics.iou >= sameSpeciesIouThreshold ||
                metrics.ios >= sameSpeciesIosThreshold)) {
          duplicate = true;
          break;
        }
        if (metrics.ios >= nestedPartIosThreshold &&
            candArea < refArea * 0.75 &&
            cand.confidence < ref.confidence + nestedPartConfidenceMargin) {
          duplicate = true;
          break;
        }
      }
      if (!duplicate) {
        kept.add(cand);
      }
    }
    return kept;
  }

  /// Computes IoU and intersection-over-smaller (IoS) for two normalized boxes.
  static ({double iou, double ios}) boxOverlapMetrics(DetBox a, DetBox b) {
    final ax1 = a.left.clamp(0.0, 1.0);
    final ay1 = a.top.clamp(0.0, 1.0);
    final ax2 = a.right.clamp(0.0, 1.0);
    final ay2 = a.bottom.clamp(0.0, 1.0);
    final bx1 = b.left.clamp(0.0, 1.0);
    final by1 = b.top.clamp(0.0, 1.0);
    final bx2 = b.right.clamp(0.0, 1.0);
    final by2 = b.bottom.clamp(0.0, 1.0);

    final ix1 = math.max(ax1, bx1);
    final iy1 = math.max(ay1, by1);
    final ix2 = math.min(ax2, bx2);
    final iy2 = math.min(ay2, by2);
    final iw = math.max(0.0, ix2 - ix1);
    final ih = math.max(0.0, iy2 - iy1);
    final inter = iw * ih;
    if (inter <= 0.0) return (iou: 0.0, ios: 0.0);

    final areaA = math.max(0.0, ax2 - ax1) * math.max(0.0, ay2 - ay1);
    final areaB = math.max(0.0, bx2 - bx1) * math.max(0.0, by2 - by1);
    final union = areaA + areaB - inter;
    final minArea = math.min(areaA, areaB);
    return (
      iou: union > 0.0 ? inter / union : 0.0,
      ios: minArea > 0.0 ? inter / minArea : 0.0,
    );
  }

  /// Margin within which a tile-local box edge is considered touching an
  /// interior tile seam. Relaxed to 0.06 so boxes stopping slightly short of
  /// a tile edge (e.g. 0.959) still bridge across overlapping tiles.
  static const double _tileSeamEpsilon = 0.06;

  /// Minimum 1D orthogonal overlap ratio required to bridge two half-bird
  /// detections meeting across an interior tile seam.
  static const double _tileSeamMinOrthOverlap = 0.40;

  /// Iteratively merges overlapping boxes from tiled detection that were split
  /// across an interior tile seam (e.g. a close-up bird straddling the 2x2
  /// 0.40/0.60 overlap region).
  static List<DetBox> mergeTileSplitBoxes(List<TileDetBox> tileBoxes) {
    if (tileBoxes.length <= 1) {
      return [for (final t in tileBoxes) t.box];
    }
    final active = List<TileDetBox>.of(tileBoxes);
    var mergedAny = true;
    while (mergedAny) {
      mergedAny = false;
      for (var i = 0; i < active.length; i++) {
        for (var j = i + 1; j < active.length; j++) {
          final a = active[i];
          final b = active[j];
          final ab = a.box;
          final bb = b.box;
          final ix1 = math.max(ab.left, bb.left);
          final iy1 = math.max(ab.top, bb.top);
          final ix2 = math.min(ab.right, bb.right);
          final iy2 = math.min(ab.bottom, bb.bottom);
          final iw = ix2 - ix1;
          final ih = iy2 - iy1;
          if (iw <= 0.0 || ih <= 0.0) continue;

          final wA = math.max(0.0, ab.right - ab.left);
          final wB = math.max(0.0, bb.right - bb.left);
          final hA = math.max(0.0, ab.bottom - ab.top);
          final hB = math.max(0.0, bb.bottom - bb.top);
          final minW = math.min(wA, wB);
          final minH = math.min(hA, hB);

          final horizBridge =
              ((a.touchesRightSeam && b.touchesLeftSeam) ||
                      (a.touchesLeftSeam && b.touchesRightSeam)) &&
                  minH > 0.0 &&
                  (ih / minH) >= _tileSeamMinOrthOverlap;
          final vertBridge =
              ((a.touchesBottomSeam && b.touchesTopSeam) ||
                      (a.touchesTopSeam && b.touchesBottomSeam)) &&
                  minW > 0.0 &&
                  (iw / minW) >= _tileSeamMinOrthOverlap;

          if (!horizBridge && !vertBridge) continue;

          final unionBox = (
            top: math.min(ab.top, bb.top),
            left: math.min(ab.left, bb.left),
            bottom: math.max(ab.bottom, bb.bottom),
            right: math.max(ab.right, bb.right),
            score: math.max(ab.score, bb.score),
          );
          active[i] = (
            box: unionBox,
            touchesLeftSeam: (unionBox.left == ab.left && a.touchesLeftSeam) ||
                (unionBox.left == bb.left && b.touchesLeftSeam),
            touchesRightSeam:
                (unionBox.right == ab.right && a.touchesRightSeam) ||
                    (unionBox.right == bb.right && b.touchesRightSeam),
            touchesTopSeam: (unionBox.top == ab.top && a.touchesTopSeam) ||
                (unionBox.top == bb.top && b.touchesTopSeam),
            touchesBottomSeam:
                (unionBox.bottom == ab.bottom && a.touchesBottomSeam) ||
                    (unionBox.bottom == bb.bottom && b.touchesBottomSeam),
          );
          active.removeAt(j);
          mergedAny = true;
          break;
        }
        if (mergedAny) break;
      }
    }
    final result = [for (final t in active) t.box]
      ..sort((a, b) => b.score.compareTo(a.score));
    return result;
  }

  /// Tiled detection on the full-resolution upright RGB image.
  /// Returned boxes are normalized to the full image.
  Future<List<DetBox>> _detectGridRgb(
    RgbBuffer im,
    int gridN,
    double frac,
    double minScore, {
    int? tileMaxSide,
  }) async {
    final w = im.width;
    final h = im.height;
    final tw = (w * frac).truncate();
    final th = (h * frac).truncate();
    if (tw < 1 || th < 1) return <DetBox>[];
    final xs = [for (var i = 0; i < gridN; i++) (i * (w - tw) / (gridN - 1)).round()];
    final ys = [for (var i = 0; i < gridN; i++) (i * (h - th) / (gridN - 1)).round()];
    final maxSide = tileMaxSide ?? math.max(tw, th);
    final tileDets = <TileDetBox>[];
    for (final y0 in ys) {
      for (final x0 in xs) {
        final hasLeftSeam = x0 > 0;
        final hasRightSeam = x0 + tw < w;
        final hasTopSeam = y0 > 0;
        final hasBottomSeam = y0 + th < h;
        final tile = cropTileAndResize(
          im,
          x0: x0,
          y0: y0,
          tileW: tw,
          tileH: th,
          maxSide: maxSide,
        );
        final found = await _detectBirdsRgb(tile, minScore: minScore);
        for (final d in found) {
          tileDets.add((
            box: (
              top: (y0 + d.top * th) / h,
              left: (x0 + d.left * tw) / w,
              bottom: (y0 + d.bottom * th) / h,
              right: (x0 + d.right * tw) / w,
              score: d.score,
            ),
            touchesLeftSeam: hasLeftSeam && d.left <= _tileSeamEpsilon,
            touchesRightSeam: hasRightSeam && d.right >= 1.0 - _tileSeamEpsilon,
            touchesTopSeam: hasTopSeam && d.top <= _tileSeamEpsilon,
            touchesBottomSeam:
                hasBottomSeam && d.bottom >= 1.0 - _tileSeamEpsilon,
          ));
        }
      }
    }
    return mergeTileSplitBoxes(tileDets);
  }

  /// Parses flat YOLOv10n end-to-end `[1, 300, 6]` output rows
  /// `[x1, y1, x2, y2, score, classId]` back into normalized upright image
  /// coordinates after undoing letterbox padding and scaling.
  static List<DetBox> parseYoloV10Output(
    List<dynamic> raw, {
    required int imgW,
    required int imgH,
    required double scale,
    required double padX,
    required double padY,
    double minScore = yoloMinDetectScore,
  }) {
    if (imgW <= 0 || imgH <= 0 || !scale.isFinite || scale <= 0.0) {
      return const [];
    }
    final results = <DetBox>[];
    for (var i = 0; i + 5 < raw.length; i += 6) {
      final x1 = (raw[i] as num).toDouble();
      final y1 = (raw[i + 1] as num).toDouble();
      final x2 = (raw[i + 2] as num).toDouble();
      final y2 = (raw[i + 3] as num).toDouble();
      final score = (raw[i + 4] as num).toDouble();
      final classId = (raw[i + 5] as num).toDouble();
      if (!(x1.isFinite &&
          y1.isFinite &&
          x2.isFinite &&
          y2.isFinite &&
          score.isFinite &&
          classId.isFinite)) {
        continue;
      }
      if (classId.round() != yoloBirdClassIndex || score < minScore) continue;
      final left = ((x1 - padX) / scale / imgW).clamp(0.0, 1.0).toDouble();
      final top = ((y1 - padY) / scale / imgH).clamp(0.0, 1.0).toDouble();
      final right = ((x2 - padX) / scale / imgW).clamp(0.0, 1.0).toDouble();
      final bottom = ((y2 - padY) / scale / imgH).clamp(0.0, 1.0).toDouble();
      if (right > left && bottom > top) {
        results.add((
          top: top,
          left: left,
          bottom: bottom,
          right: right,
          score: score,
        ));
      }
    }
    return results;
  }

  /// Primary fast SSD MobileNet bird detector (`uint8 [1, H, W, 3]`).
  Future<List<DetBox>> _detectBirdsRgb(
    RgbBuffer image, {
    double minScore = minDetectScore,
  }) async {
    final session = _detect!;
    final input = await OrtValue.fromList(
      image.bytes,
      [1, image.height, image.width, 3],
    );
    Map<String, OrtValue>? outputs;
    try {
      final inName = session.inputNames.first;
      outputs = await session.run({inName: input});
      final outNames = session.outputNames;
      final boxesT = outputs[outNames[0]]!;
      final classesT = outputs[outNames[1]]!;
      final scoresT = outputs[outNames[2]]!;
      final countT = outputs[outNames[3]]!;
      final boxes = await boxesT.asFlattenedList();
      final classes = await classesT.asFlattenedList();
      final scores = await scoresT.asFlattenedList();
      final countRaw = await countT.asFlattenedList();
      final count = (countRaw.first as num).toInt();
      final results = <DetBox>[];
      for (var i = 0; i < count; i++) {
        final cls = (classes[i] as num).toInt();
        final score = (scores[i] as num).toDouble();
        if (cls != birdClassIndex || score < minScore) continue;
        final base = i * 4;
        final t = (boxes[base] as num).toDouble();
        final l = (boxes[base + 1] as num).toDouble();
        final b = (boxes[base + 2] as num).toDouble();
        final rr = (boxes[base + 3] as num).toDouble();
        // Same validity check as the bench script.
        if (!(t.isFinite && l.isFinite && b.isFinite && rr.isFinite)) continue;
        if (!(rr > l && b > t && rr > 0 && b > 0 && l < 1 && t < 1)) continue;
        results.add((
          top: t,
          left: l,
          bottom: b,
          right: rr,
          score: score,
        ));
      }
      return results;
    } finally {
      await input.dispose();
      if (outputs != null) {
        for (final t in outputs.values) {
          await t.dispose();
        }
      }
    }
  }

  /// Lazy-loaded bounded YOLOv10n fallback detector (`float32 [1, 3, 640, 640]`).
  Future<List<DetBox>> _detectBirdsYoloRgb(
    RgbBuffer image, {
    double minScore = yoloMinDetectScore,
  }) async {
    final session = await _ensureYoloLoaded();
    final lb = letterboxRgbToNchw(
      image,
      yoloInputSize,
      outTensor: _yoloTensorBuf,
    );
    final input = await OrtValue.fromList(
      lb.tensor,
      [1, 3, yoloInputSize, yoloInputSize],
    );
    Map<String, OrtValue>? outputs;
    try {
      final inName = session.inputNames.first;
      outputs = await session.run({inName: input});
      final outT = outputs[session.outputNames.first]!;
      final raw = await outT.asFlattenedList();
      return parseYoloV10Output(
        raw,
        imgW: image.width,
        imgH: image.height,
        scale: lb.scale,
        padX: lb.padX,
        padY: lb.padY,
        minScore: minScore,
      );
    } finally {
      await input.dispose();
      if (outputs != null) {
        for (final t in outputs.values) {
          await t.dispose();
        }
      }
    }
  }

  /// Classifies a pre-resized `224×224` packed RGB crop:
  ///  - runs the first gamma pass and exits early when top-1 confidence meets
  ///    [ttaEarlyStopConfidence], otherwise averages logits across all
  ///    [gammas] using precomputed fused LUTs;
  ///  - applies soft spatiotemporal prior (`classPriorBonuses` or binary
  ///    `allowedClasses`);
  ///  - returns top 5 via O(N) [topKSoftmax], skipping `rawHits` when
  ///    [computeRawHits] is false.
  Future<ClassifyCropResult> _classifyCropRgb224(
    Uint8List rgb224, {
    List<double> gammas = gammaValues,
    bool computeRawHits = true,
  }) async {
    final n = _info.length;
    final allowed = allowedClasses;
    final bonusMap = classPriorBonuses;

    BatchSpeciesHit hitFor(int i, double prob) {
      final sp = _info[i];
      return BatchSpeciesHit(
        scientificName: sp.sci,
        commonNameEn: sp.en,
        commonNameZh: sp.zh,
        confidence: prob,
        modelIndex: i,
      );
    }

    final firstLg = await _logitsForRgb224(rgb224, gammas.first);
    final firstTrimmed =
        firstLg.length > n ? firstLg.sublist(0, n) : firstLg;

    if (gammas.length > 1) {
      final firstTop = topKSoftmax(
        firstTrimmed,
        5,
        priorClasses: allowed,
        priorBonus: regionPriorBonus,
        priorBonuses: bonusMap,
      );
      if (firstTop.isNotEmpty &&
          firstTop.first.prob >= ttaEarlyStopConfidence) {
        final rawHits = computeRawHits
            ? [
                for (final w in topKSoftmax(firstTrimmed, 5))
                  hitFor(w.index, w.prob),
              ]
            : const <BatchSpeciesHit>[];
        return ClassifyCropResult(
          hits: [for (final w in firstTop) hitFor(w.index, w.prob)],
          rawHits: rawHits,
        );
      }
    }

    final List<double> avg;
    if (gammas.length == 1) {
      avg = firstTrimmed;
    } else {
      final inv = 1.0 / gammas.length;
      avg = List<double>.filled(n, 0.0);
      final firstLim = n < firstTrimmed.length ? n : firstTrimmed.length;
      for (var i = 0; i < firstLim; i++) {
        avg[i] += firstTrimmed[i] * inv;
      }
      for (var gi = 1; gi < gammas.length; gi++) {
        final lg = await _logitsForRgb224(rgb224, gammas[gi]);
        final lim = n < lg.length ? n : lg.length;
        for (var i = 0; i < lim; i++) {
          avg[i] += lg[i] * inv;
        }
      }
    }

    final rawHits = computeRawHits
        ? [
            for (final w in topKSoftmax(avg, 5)) hitFor(w.index, w.prob),
          ]
        : const <BatchSpeciesHit>[];

    final top = topKSoftmax(
      avg,
      5,
      priorClasses: allowed,
      priorBonus: regionPriorBonus,
      priorBonuses: bonusMap,
    );
    final hits = [
      for (final w in top) hitFor(w.index, w.prob),
    ];

    return ClassifyCropResult(hits: hits, rawHits: rawHits);
  }

  /// Classifier logits for a `224×224` packed RGB buffer using fused
  /// gamma + ImageNet LUTs and a reusable input tensor.
  Future<List<double>> _logitsForRgb224(Uint8List rgb224, double gamma) async {
    final session = _classify!;
    final luts = normLutsForGamma(gamma);
    fillNormalizedNchwTensor(rgb224, luts[0], luts[1], luts[2], _clsTensorBuf);
    final input = await OrtValue.fromList(
      _clsTensorBuf,
      [1, 3, _clsInputSize, _clsInputSize],
    );
    Map<String, OrtValue>? outputs;
    try {
      final inName = session.inputNames.first;
      outputs = await session.run({inName: input});
      final out = outputs[session.outputNames.first]!;
      final raw = await out.asFlattenedList();
      if (raw is Float32List) return raw;
      if (raw is List<double>) return raw;
      return raw.map((e) => (e as num).toDouble()).toList(growable: false);
    } finally {
      await input.dispose();
      if (outputs != null) {
        for (final t in outputs.values) {
          await t.dispose();
        }
      }
    }
  }

  Future<void> dispose() async {
    final d = _detect;
    final y = _yoloDetect;
    final c = _classify;
    _detect = null;
    _yoloDetect = null;
    _classify = null;
    _loaded = false;
    if (d != null) await d.close();
    if (y != null) await y.close();
    if (c != null) await c.close();
  }
}
