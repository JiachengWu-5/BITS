import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import '../inference/ort_session_options.dart';
import 'batch_record.dart';

/// Detector box, normalized to the upright image.
typedef DetBox = ({double top, double left, double bottom, double right, double score});

/// Which detection stages [OseaImageEngine.identifyImage] may run.
enum DetectionCascade {
  /// All stages: full image, gray-padded, 2x2 tiles, 3x3 tiles (batch photos).
  full,

  /// Only the full-image stage (live camera, normal frames).
  fullImageOnly,

  /// Only the padded and tiled stages (live camera, after consecutive misses).
  extrasOnly,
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

class OseaImageEngine {
  OseaImageEngine();

  final OnnxRuntime _ort = OnnxRuntime();
  OrtSession? _detect;
  OrtSession? _classify;
  List<_OseaSpecies> _info = const [];
  bool _loaded = false;

  /// Region species (OSEA indices) that receive the soft prior bonus on their
  /// logits before softmax. Species outside the set are never removed.
  /// Null or empty = no region prior.
  Set<int>? allowedClasses;

  /// Soft prior bonus added to the logits of [allowedClasses] (bench: +2.5).
  double regionPriorBonus = softPriorBonus;

  static const int birdClassIndex = 16;
  static const double minDetectScore = 0.5;

  /// Tiled stages (2x2 / 3x3) use a lower detector threshold (bench: 0.35).
  static const double tileDetectScore = 0.35;
  static const double softPriorBonus = 2.5;

  /// Brightness variants whose logits are averaged (bench: 1.0, 0.7, 0.5).
  static const List<double> gammaValues = [1.0, 0.7, 0.5];
  static const int maxBoxesPerImage = 6;

  /// Cross-tile / nested duplicate box suppression thresholds.
  /// A lower-scoring box is dropped when it strongly overlaps an already-kept
  /// box (IoU >= 0.50), or when it is mostly contained inside a kept box
  /// (IoS >= 0.75) while still sharing meaningful overlap (IoU >= 0.25) so a
  /// small foreground bird is not swallowed by a much larger box.
  static const double duplicateIouThreshold = 0.50;
  static const double duplicateIosThreshold = 0.75;
  static const double duplicateIosMinIou = 0.25;
  static const List<double> mean = [0.485, 0.456, 0.406];
  static const List<double> std = [0.229, 0.224, 0.225];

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
    final infoRaw = await rootBundle.loadString('assets/models/osea/bird_info.json');
    final list = jsonDecode(infoRaw) as List<dynamic>;
    _info = list.map((e) {
      final row = e as List<dynamic>;
      return _OseaSpecies(
        row[0] as String? ?? '',
        row[1] as String? ?? '',
        row[2] as String? ?? '',
      );
    }).toList(growable: false);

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
  }) async {
    await load();
    final decoded = img.decodeImage(bytes);
    if (decoded == null) {
      throw const FormatException('Unsupported image');
    }
    return identifyImage(
      img.bakeOrientation(decoded),
      maxSide: maxSide,
      classifyFullFrameFallback: classifyFullFrameFallback,
      cascade: DetectionCascade.full,
    );
  }

  /// Border added on each side, as a fraction of that side's length.
  static const double paddedFallbackBorder = 0.5;

  /// Longest side of the padded canvas fed to the detector.
  static const int paddedFallbackSide = 640;

  /// Second detection pass on a gray-padded, downscaled copy. Returned boxes
  /// are mapped back to normalized coordinates of [working] and clamped.
  Future<List<DetBox>>
      _detectBirdsPadded(img.Image working) async {
    final w = working.width;
    final h = working.height;
    final px = (w * paddedFallbackBorder).round();
    final py = (h * paddedFallbackBorder).round();
    var canvas = img.copyExpandCanvas(
      working,
      newWidth: w + 2 * px,
      newHeight: h + 2 * py,
      position: img.ExpandCanvasPosition.center,
      backgroundColor: img.ColorRgb8(128, 128, 128),
    );
    final longest = math.max(canvas.width, canvas.height);
    if (longest > paddedFallbackSide) {
      final scale = paddedFallbackSide / longest;
      canvas = img.copyResize(
        canvas,
        width: (canvas.width * scale).round(),
        height: (canvas.height * scale).round(),
        interpolation: img.Interpolation.linear,
      );
    }
    final found = await _detectBirds(canvas);
    final sx = (w + 2 * px) / w;
    final sy = (h + 2 * py) / h;
    double cx(double v) => v.clamp(0.0, 1.0).toDouble();
    return found
        .map((d) => (
              top: cx(d.top * sy - py / h),
              left: cx(d.left * sx - px / w),
              bottom: cx(d.bottom * sy - py / h),
              right: cx(d.right * sx - px / w),
              score: d.score,
            ))
        .where((d) => d.right > d.left && d.bottom > d.top)
        .toList();
  }

  /// Combined pipeline for an already decoded, upright image (photos or
  /// camera frames).
  ///
  /// Detection cascade (same as bench/combined_fix_bench.py):
  ///  1. full 1280 working image @0.50
  ///  2. gray-padded copy @0.50
  ///  3. 2x2 tiles (60%) of the full-resolution upright image @0.35
  ///  4. 3x3 tiles (42%) of the full-resolution upright image @0.35
  /// [cascade] decides which stages may run: [DetectionCascade.full] runs all
  /// (batch photos); [DetectionCascade.fullImageOnly] stops after stage 1;
  /// [DetectionCascade.extrasOnly] runs stages 2-4 only (live camera, after
  /// several frames without a bird).
  Future<OseaImageResult> identifyImage(
    img.Image upright, {
    int maxSide = 1280,
    bool classifyFullFrameFallback = false,
    bool paddedFallback = true,
    Set<int>? allowedClasses,
    DetectionCascade cascade = DetectionCascade.full,
    bool deduplicate = true,
  }) async {
    if (allowedClasses != null) {
      this.allowedClasses = allowedClasses;
    }
    await load();
    var working = upright;
    final longest = math.max(working.width, working.height);
    if (longest > maxSide) {
      final scale = maxSide / longest;
      working = img.copyResize(
        working,
        width: (working.width * scale).round(),
        height: (working.height * scale).round(),
        interpolation: img.Interpolation.linear,
      );
    }

    var detections = <DetBox>[];
    var stage = 'none';
    if (cascade != DetectionCascade.extrasOnly) {
      detections = await _detectBirds(working);
      if (detections.isNotEmpty) stage = 'p1_full';
    }
    final runExtras = cascade != DetectionCascade.fullImageOnly;
    if (detections.isEmpty && runExtras && paddedFallback) {
      detections = await _detectBirdsPadded(working);
      if (detections.isNotEmpty) stage = 'p2_pad';
      if (detections.isEmpty) {
        detections = await _detectGrid(upright, 2, 0.60, tileDetectScore);
        if (detections.isNotEmpty) stage = 'p3_2x2';
      }
      if (detections.isEmpty) {
        detections = await _detectGrid(upright, 3, 0.42, tileDetectScore);
        if (detections.isNotEmpty) stage = 'p4_3x3';
      }
    }
    if (deduplicate) {
      detections = suppressDuplicateBoxes(detections);
    } else {
      detections.sort((a, b) => b.score.compareTo(a.score));
    }
    final out = <BatchDetection>[];
    if (detections.isNotEmpty) {
      for (final d in detections.take(maxBoxesPerImage)) {
        // All boxes are normalized; crops come from the 1280 working image.
        final crop = _cropNormalized(working, d.top, d.left, d.bottom, d.right);
        final classified = await _classifyCropCombined(crop);
        out.add(BatchDetection(
          left: d.left.clamp(0.0, 1.0),
          top: d.top.clamp(0.0, 1.0),
          right: d.right.clamp(0.0, 1.0),
          bottom: d.bottom.clamp(0.0, 1.0),
          detectorScore: d.score,
          hits: classified.hits,
          rawHits: classified.rawHits,
        ));
      }
      return OseaImageResult(
        detected: true,
        detections: out,
        usedPaddedPass: stage == 'p2_pad',
        detectionStage: stage,
      );
    }
    if (!classifyFullFrameFallback) {
      return const OseaImageResult(detected: false, detections: []);
    }
    final classified = await _classifyCropCombined(working);
    return OseaImageResult(
      detected: false,
      detections: const [],
      fullFrameHits: classified.hits,
      fullFrameRawHits: classified.rawHits,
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

  /// Tiled detection on the full-resolution upright image (bench detect_grid).
  /// Returned boxes are normalized to the full image.
  Future<List<DetBox>> _detectGrid(
    img.Image im,
    int gridN,
    double frac,
    double minScore,
  ) async {
    final w = im.width;
    final h = im.height;
    final tw = (w * frac).truncate();
    final th = (h * frac).truncate();
    if (tw < 1 || th < 1) return <DetBox>[];
    final xs = [for (var i = 0; i < gridN; i++) (i * (w - tw) / (gridN - 1)).round()];
    final ys = [for (var i = 0; i < gridN; i++) (i * (h - th) / (gridN - 1)).round()];
    final dets = <DetBox>[];
    for (final y0 in ys) {
      for (final x0 in xs) {
        final tile = img.copyCrop(im, x: x0, y: y0, width: tw, height: th);
        final found = await _detectBirds(tile, minScore: minScore);
        for (final d in found) {
          dets.add((
            top: (y0 + d.top * th) / h,
            left: (x0 + d.left * tw) / w,
            bottom: (y0 + d.bottom * th) / h,
            right: (x0 + d.right * tw) / w,
            score: d.score,
          ));
        }
      }
    }
    dets.sort((a, b) => b.score.compareTo(a.score));
    return dets;
  }

  Future<List<DetBox>>
      _detectBirds(img.Image image, {double minScore = minDetectScore}) async {
    final session = _detect!;
    final rgb = image.getBytes(order: img.ChannelOrder.rgb);
    final input = await OrtValue.fromList(
      Uint8List.fromList(rgb),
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
      final results = <({double top, double left, double bottom, double right, double score})>[];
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

  img.Image _cropNormalized(
    img.Image image,
    double top,
    double left,
    double bottom,
    double right,
  ) {
    final x0 = (image.width * left).floor().clamp(0, image.width - 1);
    final y0 = (image.height * top).floor().clamp(0, image.height - 1);
    final x1 = (image.width * right).ceil().clamp(x0 + 1, image.width);
    final y1 = (image.height * bottom).ceil().clamp(y0 + 1, image.height);
    return img.copyCrop(image, x: x0, y: y0, width: x1 - x0, height: y1 - y0);
  }

  /// Combined classification of one crop:
  ///  - gamma 1.0 / 0.7 / 0.5 on the crop (pixel = (p/255)^gamma), classifier
  ///    logits of the three averaged;
  ///  - soft region prior: +[regionPriorBonus] on logits of [allowedClasses];
  ///  - softmax over all species (nothing removed), top 5 returned, no cutoff.
  /// [ClassifyCropResult.rawHits] is the same average without the prior.
  Future<ClassifyCropResult> _classifyCropCombined(img.Image crop) async {
    final n = _info.length;
    final avg = List<double>.filled(n, 0.0);
    for (final g in gammaValues) {
      final lg = await _logitsFor(g == 1.0 ? crop : _applyGamma(crop, g));
      for (var i = 0; i < n && i < lg.length; i++) {
        avg[i] += lg[i] / gammaValues.length;
      }
    }
    final rawProbs = _softmax(avg);
    final rawOrder = List<int>.generate(n, (i) => i)
      ..sort((a, b) => rawProbs[b].compareTo(rawProbs[a]));

    final adj = List<double>.of(avg);
    final allowed = allowedClasses;
    if (allowed != null && allowed.isNotEmpty) {
      for (final i in allowed) {
        if (i >= 0 && i < n) adj[i] += regionPriorBonus;
      }
    }
    final probs = _softmax(adj);
    final order = List<int>.generate(n, (i) => i)
      ..sort((a, b) => probs[b].compareTo(probs[a]));

    BatchSpeciesHit hitFor(int i, List<double> p) {
      final sp = _info[i];
      return BatchSpeciesHit(
        scientificName: sp.sci,
        commonNameEn: sp.en,
        commonNameZh: sp.zh,
        confidence: p[i],
        modelIndex: i,
      );
    }

    return ClassifyCropResult(
      hits: [for (final i in order.take(5)) hitFor(i, probs)],
      rawHits: [for (final i in rawOrder.take(5)) hitFor(i, rawProbs)],
    );
  }

  /// Bench gamma_img: clip((p/255)^gamma * 255 + 0.5) as uint8, all channels.
  img.Image _applyGamma(img.Image src, double gamma) {
    final lut = Uint8List(256);
    for (var v = 0; v < 256; v++) {
      final x = math.pow(v / 255.0, gamma) * 255.0 + 0.5;
      lut[v] = x.clamp(0.0, 255.0).floor();
    }
    final out = img.Image.from(src);
    for (final p in out) {
      p.r = lut[p.r.toInt().clamp(0, 255)];
      p.g = lut[p.g.toInt().clamp(0, 255)];
      p.b = lut[p.b.toInt().clamp(0, 255)];
    }
    return out;
  }

  /// Classifier logits for [image] (linear resize to 224x224, ImageNet norm).
  Future<List<double>> _logitsFor(img.Image image) async {
    final session = _classify!;
    final resized = img.copyResize(image,
        width: 224, height: 224, interpolation: img.Interpolation.linear);
    final rgba = resized.getBytes(order: img.ChannelOrder.rgba);
    final tensor = Float32List(3 * 224 * 224);
    var pi = 0;
    for (var c = 0; c < 3; c++) {
      for (var i = c; i < rgba.length; i += 4) {
        final v = rgba[i].toDouble() / 255.0;
        tensor[pi++] = ((v - mean[c]) / std[c]).toDouble();
      }
    }
    final input = await OrtValue.fromList(tensor, [1, 3, 224, 224]);
    Map<String, OrtValue>? outputs;
    try {
      final inName = session.inputNames.first;
      outputs = await session.run({inName: input});
      final out = outputs[session.outputNames.first]!;
      final raw = await out.asFlattenedList();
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

  List<double> _softmax(List<double> logits) {
    var maxV = logits.first;
    for (final v in logits) {
      if (v > maxV) maxV = v;
    }
    var sum = 0.0;
    final exps = List<double>.filled(logits.length, 0);
    for (var i = 0; i < logits.length; i++) {
      final e = math.exp(logits[i] - maxV);
      exps[i] = e;
      sum += e;
    }
    for (var i = 0; i < exps.length; i++) {
      exps[i] = exps[i] / sum;
    }
    return exps;
  }

  Future<void> dispose() async {
    final d = _detect;
    final c = _classify;
    _detect = null;
    _classify = null;
    _loaded = false;
    if (d != null) await d.close();
    if (c != null) await c.close();
  }
}
