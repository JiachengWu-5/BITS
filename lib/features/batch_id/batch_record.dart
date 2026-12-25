// Batch identification records for multi-file photo/audio analysis.
import 'dart:convert';

enum BatchMediaKind { photo, audio, video }

class BatchSpeciesHit {
  const BatchSpeciesHit({
    required this.scientificName,
    required this.commonNameEn,
    required this.commonNameZh,
    required this.confidence,
    this.modelIndex,
    this.className,
  });

  final String scientificName;
  final String commonNameEn;
  final String commonNameZh;
  final double confidence;
  final int? modelIndex;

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
      };

  factory BatchSpeciesHit.fromJson(Map<String, dynamic> json) =>
      BatchSpeciesHit(
        scientificName: json['scientificName'] as String? ?? '',
        commonNameEn: json['commonNameEn'] as String? ?? '',
        commonNameZh: json['commonNameZh'] as String? ?? '',
        confidence: (json['confidence'] as num?)?.toDouble() ?? 0,
        modelIndex: json['modelIndex'] as int?,
        className: json['className'] as String?,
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

  String get boxString => [left, top, right, bottom]
      .map((v) => v.toStringAsFixed(4))
      .join(' ');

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
    required this.topHits,
    this.captureTime,
    this.latitude,
    this.longitude,
    this.error,
    this.detectorScore,
    this.detections = const [],
    this.birdDetected,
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
  });

  final String id;
  final String sourcePath;
  final String sourceName;
  final BatchMediaKind kind;
  final DateTime analyzedAt;
  final List<BatchSpeciesHit> topHits;
  final DateTime? captureTime;
  final double? latitude;
  final double? longitude;
  final String? error;
  final double? detectorScore;

  /// All detected birds with normalized boxes (photos only).
  final List<BatchDetection> detections;

  /// Whether the bird detector found a bird. Null for records created before
  /// boxes were stored, or for audio.
  final bool? birdDetected;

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
  }) =>
      BatchRecord(
        id: id,
        sourcePath: sourcePath,
        sourceName: sourceName,
        kind: kind,
        analyzedAt: analyzedAt,
        topHits: topHits ?? this.topHits,
        captureTime: captureTime,
        latitude: latitude,
        longitude: longitude,
        error: error,
        detectorScore: detectorScore,
        detections: detections ?? this.detections,
        birdDetected: birdDetected ?? this.birdDetected,
        regionFilterApplied: regionFilterApplied,
        regionLatitude: regionLatitude,
        regionLongitude: regionLongitude,
        regionLabel: regionLabel,
        regionSpeciesCount: regionSpeciesCount,
        qualityScore: qualityScore ?? this.qualityScore,
        isRejected: isRejected ?? this.isRejected,
        isFavorite: isFavorite ?? this.isFavorite,
        labeledVideoPath: labeledVideoPath ?? this.labeledVideoPath,
        labeledVideoStyle: labeledVideoStyle ?? this.labeledVideoStyle,
      );

  /// Raw top candidate regardless of identification status.
  BatchSpeciesHit? get top => topHits.isEmpty ? null : topHits.first;

  /// Detections whose classification reaches [threshold].
  List<BatchDetection> confidentDetections(double threshold) =>
      detections.where((d) => d.confidence >= threshold).toList();

  /// Best bird candidate for audio: highest-scoring Aves hit.
  BatchSpeciesHit? get bestBirdAudioHit {
    for (final h in topHits) {
      if (!h.isNonBird) return h;
    }
    return null;
  }

  /// Reason this record belongs to 未识别 at [threshold], or null if identified.
  UnidentifiedReason? unidentifiedReason(double threshold) {
    if (error != null && topHits.isEmpty && detections.isEmpty) {
      return UnidentifiedReason.noResult;
    }
    if (kind == BatchMediaKind.photo) {
      if (birdDetected == false) return UnidentifiedReason.noBirdDetected;
      if (birdDetected == true) {
        // Combined photo pipeline: no confidence cutoff. A detected bird is
        // always reported with its top-3, however low the confidence.
        return null;
      }
      // Legacy photo record without detector info.
      final t = top;
      if (t == null) return UnidentifiedReason.noResult;
      return t.confidence >= threshold ? null : UnidentifiedReason.belowThreshold;
    }
    if (kind == BatchMediaKind.video) {
      if (birdDetected == true || bestBirdAudioHit != null) return null;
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
        'topHits': topHits.map((h) => h.toJson()).toList(),
        if (captureTime != null) 'captureTime': captureTime!.toIso8601String(),
        if (latitude != null) 'latitude': latitude,
        if (longitude != null) 'longitude': longitude,
        if (error != null) 'error': error,
        if (detectorScore != null) 'detectorScore': detectorScore,
        if (detections.isNotEmpty)
          'detections': detections.map((d) => d.toJson()).toList(),
        if (birdDetected != null) 'birdDetected': birdDetected,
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
        analyzedAt: DateTime.tryParse(json['analyzedAt'] as String? ?? '') ??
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
    if (list is! List) return [];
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
