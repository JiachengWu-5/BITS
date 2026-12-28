// Batch identification records for multi-file photo/audio analysis.
import 'dart:convert';

import 'batch_scan.dart';

part 'photo_review.dart';

enum BatchMediaKind { photo, audio, video }

class BatchSpeciesHit {
  const BatchSpeciesHit({
    required this.scientificName,
    required this.commonNameEn,
    required this.commonNameZh,
    required this.confidence,
    this.modelIndex,
    this.className,
    this.isManual = false,
    this.seenAtMs,
    this.heardAtMs,
  });

  final String scientificName;
  final String commonNameEn;
  final String commonNameZh;
  final double confidence;
  final int? modelIndex;

  /// A species supplied by the observer, with no classifier score.
  final bool isManual;

  /// Time of a visual sample or the start of a BirdNET window. A hit belongs
  /// to just one source, even when both models report the same species.
  final int? seenAtMs;
  final int? heardAtMs;

  BatchSpeciesHit seenAt(int ms) => BatchSpeciesHit(
    scientificName: scientificName,
    commonNameEn: commonNameEn,
    commonNameZh: commonNameZh,
    confidence: confidence,
    seenAtMs: ms,
  );

  /// BirdNET label class (Aves, Amphibia, Mammalia, Anthropogenic, ...).
  /// Null for photo (OSEA) hits, which are always birds.
  final String? className;

  /// Audio hits whose class is known and is not Aves (frogs, engines, voices).
  bool get isNonBird => className != null && className != 'Aves';

  String get displayName {
    if (commonNameZh.isNotEmpty) return commonNameZh;
    if (commonNameEn.isNotEmpty) return commonNameEn;
    return scientificName;
  }

  Map<String, dynamic> toJson() => {
    'scientificName': scientificName,
    'commonNameEn': commonNameEn,
    'commonNameZh': commonNameZh,
    'confidence': confidence,
    if (modelIndex != null) 'modelIndex': modelIndex,
    if (className != null) 'className': className,
    if (isManual) 'isManual': true,
    if (seenAtMs != null) 'seenAtMs': seenAtMs,
    if (heardAtMs != null) 'heardAtMs': heardAtMs,
  };

  factory BatchSpeciesHit.fromJson(Map<String, dynamic> json) =>
      BatchSpeciesHit(
        scientificName: json['scientificName'] as String? ?? '',
        commonNameEn: json['commonNameEn'] as String? ?? '',
        commonNameZh: json['commonNameZh'] as String? ?? '',
        confidence: (json['confidence'] as num?)?.toDouble() ?? 0,
        modelIndex: json['modelIndex'] as int?,
        className: json['className'] as String?,
        isManual: json['isManual'] == true,
        seenAtMs: (json['seenAtMs'] as num?)?.toInt(),
        heardAtMs: (json['heardAtMs'] as num?)?.toInt(),
      );
}

/// One detected bird in a photo, with a box normalized to the upright image.
class BatchDetection {
  const BatchDetection({
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
    required this.detectorScore,
    required this.hits,
    this.rawHits = const [],
    this.qualityScore,
    this.sharpnessScore,
    this.exposureScore,
    this.framingScore,
  });

  final double left;
  final double top;
  final double right;
  final double bottom;
  final double detectorScore;
  final List<BatchSpeciesHit> hits;

  /// Unfiltered classifier top hits (before region filter).
  final List<BatchSpeciesHit> rawHits;

  /// Optional crop quality metrics (`0..100`) for burst culling & compare.
  final double? qualityScore;
  final double? sharpnessScore;
  final double? exposureScore;
  final double? framingScore;

  BatchSpeciesHit? get bestHit => hits.isEmpty ? null : hits.first;
  double get confidence => bestHit?.confidence ?? 0;

  /// Keep alternatives and quality metadata while labeling this box with
  /// the observer's choice. Never mutate the detector's original candidate list.
  BatchDetection withChoice(int index) {
    if (index == 0) return this;
    return BatchDetection(
      left: left,
      top: top,
      right: right,
      bottom: bottom,
      detectorScore: detectorScore,
      hits: [hits[index], ...hits.take(index), ...hits.skip(index + 1)],
      rawHits: rawHits,
      qualityScore: qualityScore,
      sharpnessScore: sharpnessScore,
      exposureScore: exposureScore,
      framingScore: framingScore,
    );
  }

  String get boxString =>
      [left, top, right, bottom].map((v) => v.toStringAsFixed(4)).join(' ');

  Map<String, dynamic> toJson() => {
        'left': left,
        'top': top,
        'right': right,
        'bottom': bottom,
        'detectorScore': detectorScore,
        'hits': hits.map((h) => h.toJson()).toList(),
        if (rawHits.isNotEmpty)
          'rawHits': rawHits.map((h) => h.toJson()).toList(),
        if (qualityScore != null) 'qualityScore': qualityScore,
        if (sharpnessScore != null) 'sharpnessScore': sharpnessScore,
        if (exposureScore != null) 'exposureScore': exposureScore,
        if (framingScore != null) 'framingScore': framingScore,
      };

  factory BatchDetection.fromJson(Map<String, dynamic> json) => BatchDetection(
        left: (json['left'] as num?)?.toDouble() ?? 0,
        top: (json['top'] as num?)?.toDouble() ?? 0,
        right: (json['right'] as num?)?.toDouble() ?? 1,
        bottom: (json['bottom'] as num?)?.toDouble() ?? 1,
        detectorScore: (json['detectorScore'] as num?)?.toDouble() ?? 0,
        hits: ((json['hits'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => BatchSpeciesHit.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
        rawHits: ((json['rawHits'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => BatchSpeciesHit.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
        qualityScore: (json['qualityScore'] as num?)?.toDouble(),
        sharpnessScore: (json['sharpnessScore'] as num?)?.toDouble(),
        exposureScore: (json['exposureScore'] as num?)?.toDouble(),
        framingScore: (json['framingScore'] as num?)?.toDouble(),
      );
}

/// Why a record is in the 未识别 bucket (null when identified).
enum UnidentifiedReason { noBirdDetected, belowThreshold, nonBirdSound, noResult }

extension UnidentifiedReasonLabel on UnidentifiedReason {
  String get labelZh => switch (this) {
        UnidentifiedReason.noBirdDetected => '未检测到鸟',
        UnidentifiedReason.belowThreshold => '低于置信度门槛',
        UnidentifiedReason.nonBirdSound => '非鸟类声音',
        UnidentifiedReason.noResult => '无结果',
      };
}

class BatchRecord {
  BatchRecord({
    required this.id,
    required this.sourcePath,
    required this.sourceName,
    required this.kind,
    required this.analyzedAt,
    required List<BatchSpeciesHit> topHits,
    this.captureTime,
    this.latitude,
    this.longitude,
    this.error,
    this.detectorScore,
    List<BatchDetection> detections = const [],
    this.birdDetected,
    bool photoConfirmed = false,
    this.review,
    this.reanalysisHits = const [],
    this.scan,
    this.audioUnavailable = false,
    this.videoUnavailable = false,
    this.regionFilterApplied = false,
    this.regionLatitude,
    this.regionLongitude,
    this.regionLabel,
    this.regionSpeciesCount,
    this.qualityScore,
    this.isRejected = false,
    this.isFavorite = false,
    this.labeledVideoPath,
    this.labeledVideoStyle,
  }) : sourceHits = topHits,
       sourceDetections = detections,
       _sessionConfirmed = photoConfirmed;

  final String id;
  final String sourcePath;
  final String sourceName;
  final BatchMediaKind kind;
  final DateTime analyzedAt;
  /// Original suggestions, or the photo selection returned from a Session.
  final List<BatchSpeciesHit> sourceHits;
  final List<BatchDetection> sourceDetections;
  final bool _sessionConfirmed;
  final PhotoReview? review;

  /// Apply the album decision without modifying the underlying suggestions.
  late final List<BatchSpeciesHit> topHits = _hasSelection
      ? review!.selectedSpecies(detections)
      : sourceHits;
  bool get _hasSelection =>
      kind == BatchMediaKind.photo && review?.status == PhotoReviewStatus.confirmed;
  PhotoReviewStatus get reviewStatus => review?.status ??
      (_sessionConfirmed ? PhotoReviewStatus.confirmed : PhotoReviewStatus.pending);

  final DateTime? captureTime;
  final double? latitude;
  final double? longitude;
  final String? error;
  final double? detectorScore;

  /// All detected birds with normalized boxes (photos only).
  late final List<BatchDetection> detections = _hasSelection
      ? review!.selectedBoxes(sourceDetections)
      : sourceDetections;

  /// Whether the bird detector found a bird. Null for records created before
  /// boxes were stored, or for audio.
  final bool? birdDetected;

  /// For reviewed session photos, topHits contains exactly the confirmed
  /// species, including manual additions that have no bounding box.
  bool get photoConfirmed =>
      kind == BatchMediaKind.photo &&
      reviewStatus == PhotoReviewStatus.confirmed &&
      topHits.isNotEmpty;

  /// An advisory only. Preserve every suggestion and the observer's decision.
  /// In a flock, one high-scoring headliner must not hide another uncertain bird.
  bool hasUncertainPhotoCandidate(double threshold) {
    if (kind != BatchMediaKind.photo || reviewStatus != PhotoReviewStatus.pending) {
      return false;
    }
    bool low(BatchSpeciesHit? hit) =>
        hit != null && !hit.isManual && hit.confidence < threshold;
    return detections.isEmpty
        ? low(top)
        : detections.any((box) => low(box.bestHit));
  }

  /// Location re-analysis can suggest alternatives to a reviewed photo.
  /// The observer's chosen names and boxes still own the album and export.
  final List<BatchSpeciesHit> reanalysisHits;
  final BatchScan? scan;
  final bool audioUnavailable;
  final bool videoUnavailable;

  Iterable<BatchSpeciesHit> get seen =>
      topHits.where((h) => h.seenAtMs != null);
  Iterable<BatchSpeciesHit> get heard =>
      topHits.where((h) => h.heardAtMs != null);

  /// Only new clips have enough information to distinguish the source.
  bool get hasTimedVideoHits =>
      kind == BatchMediaKind.video && (seen.isNotEmpty || heard.isNotEmpty);

  /// Updating labels must not discard independent audio evidence.
  List<BatchSpeciesHit> relabeledHits(List<BatchSpeciesHit> labels) =>
      labels.isEmpty ? topHits : [...labels, ...heard];

  /// True when photo classification was restricted to the regional species list.
  final bool regionFilterApplied;
  final double? regionLatitude;
  final double? regionLongitude;
  final String? regionLabel;
  final int? regionSpeciesCount;

  /// Overall best-crop quality score (`0..100`) for burst culling.
  final double? qualityScore;

  /// User culling marks (persisted in `batch_id_records.json`).
  final bool isRejected;
  final bool isFavorite;

  /// Optional path to an exported video with burned-in per-frame annotations.
  final String? labeledVideoPath;

  /// Label style used when [labeledVideoPath] was rendered (`regular`/`endfield`).
  final String? labeledVideoStyle;

  bool get hasLabeledVideo =>
      labeledVideoPath != null && labeledVideoPath!.isNotEmpty;

  /// Best available quality score (record-level or max across detections).
  double? get effectiveQualityScore {
    if (qualityScore != null) return qualityScore;
    double? best;
    for (final d in detections) {
      final q = d.qualityScore;
      if (q != null && (best == null || q > best)) best = q;
    }
    return best;
  }

  BatchRecord copyWith({
    bool? isRejected,
    bool? isFavorite,
    double? qualityScore,
    String? labeledVideoPath,
    String? labeledVideoStyle,
    List<BatchSpeciesHit>? topHits,
    List<BatchDetection>? detections,
    bool? birdDetected,
    BatchRecord? previousReview,
    PhotoReview? review,
  }) {
    final confirmed = previousReview?.photoConfirmed == true
        ? previousReview
        : null;
    return BatchRecord(
      id: id,
      sourcePath: sourcePath,
      sourceName: sourceName,
      kind: kind,
      analyzedAt: analyzedAt,
      topHits: confirmed?.sourceHits ?? topHits ?? sourceHits,
      captureTime: previousReview?.captureTime ?? captureTime,
      latitude: previousReview?.latitude ?? latitude,
      longitude: previousReview?.longitude ?? longitude,
      error: error,
      detectorScore: confirmed != null
          ? confirmed.detectorScore
          : detectorScore,
      detections: confirmed?.sourceDetections ?? detections ?? sourceDetections,
      birdDetected: confirmed != null
          ? confirmed.birdDetected
          : birdDetected ?? this.birdDetected,
      photoConfirmed: confirmed?._sessionConfirmed ?? _sessionConfirmed,
      // Only confirmed reviews keep the original box geometry across a
      // rerun. Drop positional draft choices when new boxes replace them.
      review: previousReview?.review != null && confirmed == null
          ? PhotoReview(
              previousReview!.review!.status,
              additions: previousReview.review!.additions,
              note: previousReview.review!.note,
            )
          : previousReview?.review ?? review ?? this.review,
      reanalysisHits: confirmed != null ? this.topHits : reanalysisHits,
      scan: scan,
      audioUnavailable: audioUnavailable,
      videoUnavailable: videoUnavailable,
      regionFilterApplied: regionFilterApplied,
      regionLatitude: regionLatitude,
      regionLongitude: regionLongitude,
      regionLabel: regionLabel,
      regionSpeciesCount: regionSpeciesCount,
      qualityScore: confirmed != null
          ? confirmed.qualityScore
          : qualityScore ?? this.qualityScore,
      isRejected: previousReview?.isRejected ?? isRejected ?? this.isRejected,
      isFavorite: previousReview?.isFavorite ?? isFavorite ?? this.isFavorite,
      labeledVideoPath:
          previousReview?.labeledVideoPath ??
          labeledVideoPath ??
          this.labeledVideoPath,
      labeledVideoStyle:
          previousReview?.labeledVideoStyle ??
          labeledVideoStyle ??
          this.labeledVideoStyle,
    );
  }

  /// Raw top candidate regardless of identification status.
  BatchSpeciesHit? get top => topHits.isEmpty ? null : topHits.first;

  /// Detections whose classification reaches [threshold].
  List<BatchDetection> confidentDetections(double threshold) =>
      detections.where((d) => d.confidence >= threshold).toList();

  /// Best bird candidate for audio: highest-scoring Aves hit.
  BatchSpeciesHit? get bestBirdAudioHit {
    for (final h in topHits) {
      if (!h.isNonBird && h.seenAtMs == null) return h;
    }
    return null;
  }

  /// Reason this record belongs to 未识别 at [threshold], or null if identified.
  UnidentifiedReason? unidentifiedReason(double threshold) {
    if (error != null && topHits.isEmpty && detections.isEmpty) {
      return UnidentifiedReason.noResult;
    }
    if (kind == BatchMediaKind.photo) {
      if (photoConfirmed && topHits.isNotEmpty) return null;
      if (birdDetected == false) return UnidentifiedReason.noBirdDetected;
      if (birdDetected == true) {
        // Combined photo pipeline: no confidence cutoff. A detected bird is
        // always reported with its top-3, however low the confidence.
        return null;
      }
      // Legacy photo record without detector info.
      final t = top;
      if (t == null) return UnidentifiedReason.noResult;
      return t.confidence >= threshold
          ? null
          : UnidentifiedReason.belowThreshold;
    }
    if (kind == BatchMediaKind.video) {
      if (birdDetected == true || seen.isNotEmpty) return null;
      if (bestBirdAudioHit != null) return null;
      if (topHits.isEmpty && detections.isEmpty) {
        return UnidentifiedReason.noBirdDetected;
      }
      return UnidentifiedReason.noResult;
    }
    // Audio
    if (topHits.isEmpty) return UnidentifiedReason.noResult;
    final bird = bestBirdAudioHit;
    if (bird == null) return UnidentifiedReason.nonBirdSound;
    final first = topHits.first;
    if (first.isNonBird && first.confidence >= bird.confidence) {
      return UnidentifiedReason.nonBirdSound;
    }
    return bird.confidence >= threshold ? null : UnidentifiedReason.belowThreshold;
  }

  bool isIdentified(double threshold) => unidentifiedReason(threshold) == null;

  /// Species this record contributes to 按物种 / 名录 at [threshold].
  /// Photos: every confident detection. Audio: the best bird hit.
  List<BatchSpeciesHit> speciesForGrouping(double threshold) {
    if (!isIdentified(threshold)) return const [];
    if (kind == BatchMediaKind.photo && photoConfirmed) return topHits;
    if (kind == BatchMediaKind.photo && detections.isNotEmpty) {
      final seen = <String>{};
      final out = <BatchSpeciesHit>[];
      for (final d in detections) {
        final t = d.bestHit;
        if (t == null) continue;
        if (seen.add(t.scientificName)) out.add(t);
      }
      return out;
    }
    // Keep one headline per video, as in the original album. Alternating
    // predictions on a single bird must not add species to the life list.
    // Timed alternatives remain in the detail view and CSV.
    if (hasTimedVideoHits) {
      final primary = seen.firstOrNull ?? bestBirdAudioHit ?? top;
      return primary == null ? const [] : [primary];
    }
    if (kind == BatchMediaKind.audio) {
      final b = bestBirdAudioHit;
      return b == null ? const [] : [b];
    }
    final t = top;
    return t == null ? const [] : [t];
  }

  /// The headline hit shown for this record (best confident detection for photos).
  BatchSpeciesHit? displayHit(double threshold) {
    final list = speciesForGrouping(threshold);
    if (list.isNotEmpty) {
      if (kind == BatchMediaKind.video) return list.first;
      var best = list.first;
      for (final h in list) {
        if (h.confidence > best.confidence) best = h;
      }
      return best;
    }
    if (kind == BatchMediaKind.audio) return bestBirdAudioHit ?? top;
    if (detections.isNotEmpty) {
      var best = detections.first;
      for (final d in detections) {
        if (d.confidence > best.confidence) best = d;
      }
      return best.bestHit;
    }
    return top;
  }

  String? get locationKey {
    if (latitude == null || longitude == null) return null;
    // ~1 km grid for grouping
    final lat = (latitude! * 100).round() / 100.0;
    final lon = (longitude! * 100).round() / 100.0;
    return '$lat,$lon';
  }

  String? get dateKey {
    final t = captureTime ?? analyzedAt;
    final y = t.year.toString().padLeft(4, '0');
    final m = t.month.toString().padLeft(2, '0');
    final d = t.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'sourcePath': sourcePath,
    'sourceName': sourceName,
    'kind': kind.name,
    'analyzedAt': analyzedAt.toIso8601String(),
    'topHits': sourceHits.map((h) => h.toJson()).toList(),
    if (captureTime != null) 'captureTime': captureTime!.toIso8601String(),
    if (latitude != null) 'latitude': latitude,
    if (longitude != null) 'longitude': longitude,
    if (error != null) 'error': error,
    if (detectorScore != null) 'detectorScore': detectorScore,
    if (sourceDetections.isNotEmpty)
      'detections': sourceDetections.map((d) => d.toJson()).toList(),
    if (birdDetected != null) 'birdDetected': birdDetected,
    if (_sessionConfirmed) 'photoConfirmed': true,
    if (review != null) 'photoReview': review!.toJson(),
    if (reanalysisHits.isNotEmpty)
      'reanalysisHits': reanalysisHits.map((h) => h.toJson()).toList(),
    if (scan != null) 'scan': scan!.name,
    if (audioUnavailable) 'audioUnavailable': true,
    if (videoUnavailable) 'videoUnavailable': true,
    'regionFilterApplied': regionFilterApplied,
    if (regionLatitude != null) 'regionLatitude': regionLatitude,
    if (regionLongitude != null) 'regionLongitude': regionLongitude,
    if (regionLabel != null) 'regionLabel': regionLabel,
    if (regionSpeciesCount != null) 'regionSpeciesCount': regionSpeciesCount,
    if (qualityScore != null) 'qualityScore': qualityScore,
    if (isRejected) 'isRejected': isRejected,
    if (isFavorite) 'isFavorite': isFavorite,
    if (hasLabeledVideo) 'labeledVideoPath': labeledVideoPath,
    if (labeledVideoStyle != null) 'labeledVideoStyle': labeledVideoStyle,
  };

  factory BatchRecord.fromJson(Map<String, dynamic> json) => BatchRecord(
    id: json['id'] as String,
    sourcePath: json['sourcePath'] as String? ?? '',
    sourceName: json['sourceName'] as String? ?? '',
    kind: BatchMediaKind.values.firstWhere(
      (k) => k.name == json['kind'],
      orElse: () => BatchMediaKind.photo,
    ),
    analyzedAt:
        DateTime.tryParse(json['analyzedAt'] as String? ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0),
    topHits: ((json['topHits'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => BatchSpeciesHit.fromJson(Map<String, dynamic>.from(e)))
        .toList(),
    captureTime: json['captureTime'] != null
        ? DateTime.tryParse(json['captureTime'] as String)
        : null,
    latitude: (json['latitude'] as num?)?.toDouble(),
    longitude: (json['longitude'] as num?)?.toDouble(),
    error: json['error'] as String?,
    detectorScore: (json['detectorScore'] as num?)?.toDouble(),
    detections: ((json['detections'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => BatchDetection.fromJson(Map<String, dynamic>.from(e)))
        .toList(),
    birdDetected: json['birdDetected'] as bool?,
    photoConfirmed: json['photoConfirmed'] == true,
    review: json['photoReview'] is Map && json['kind'] == 'photo'
        ? PhotoReview.fromJson(Map<String, dynamic>.from(json['photoReview'] as Map))
        : null,
    reanalysisHits: ((json['reanalysisHits'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => BatchSpeciesHit.fromJson(Map<String, dynamic>.from(e)))
        .toList(),
    scan: BatchScan.values.where((s) => s.name == json['scan']).firstOrNull,
    audioUnavailable: json['audioUnavailable'] == true,
    videoUnavailable: json['videoUnavailable'] == true,
    regionFilterApplied: json['regionFilterApplied'] as bool? ?? false,
    regionLatitude: (json['regionLatitude'] as num?)?.toDouble(),
    regionLongitude: (json['regionLongitude'] as num?)?.toDouble(),
    regionLabel: json['regionLabel'] as String?,
    regionSpeciesCount: json['regionSpeciesCount'] as int?,
    qualityScore: (json['qualityScore'] as num?)?.toDouble(),
    isRejected: json['isRejected'] as bool? ?? false,
    isFavorite: json['isFavorite'] as bool? ?? false,
    labeledVideoPath: json['labeledVideoPath'] as String?,
    labeledVideoStyle: json['labeledVideoStyle'] as String?,
  );

  static String encodeList(List<BatchRecord> records) =>
      jsonEncode(records.map((r) => r.toJson()).toList());

  static List<BatchRecord> decodeList(String raw) {
    final list = jsonDecode(raw);
    if (list is! List || list.any((e) => e is! Map)) {
      throw const FormatException('Invalid album data');
    }
    return list
        .whereType<Map>()
        .map((e) => BatchRecord.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }
}

class LifeListEntry {
  LifeListEntry({
    required this.scientificName,
    required this.commonNameZh,
    required this.commonNameEn,
    required this.firstSeen,
    required this.lastSeen,
    required this.count,
    this.bestConfidence = 0,
  });

  final String scientificName;
  final String commonNameZh;
  final String commonNameEn;
  final DateTime firstSeen;
  final DateTime lastSeen;
  final int count;
  final double bestConfidence;

  String get displayName {
    if (commonNameZh.isNotEmpty) return commonNameZh;
    if (commonNameEn.isNotEmpty) return commonNameEn;
    return scientificName;
  }
}
