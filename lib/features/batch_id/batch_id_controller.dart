import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants/app_constants.dart';
import '../../core/services/asset_pack_service.dart';
import '../../shared/utils/uuid.dart';
import '../inference/classifier_model.dart';
import '../inference/label_parser.dart';
import '../inference/model_config.dart';
import '../inference/models/species.dart';
import '../inference/post_processor.dart';
import '../recording/audio_decoder.dart';
import '../recording/native_audio_decoder.dart';
import 'batch_media_meta.dart';
import 'batch_photo_location.dart';
import 'batch_record.dart';
import 'batch_store.dart';
import 'osea_image_engine.dart';
import 'region_distribution.dart';
import 'shared_region.dart';
import 'video_frame_extractor.dart';
import 'visual_geo_prior.dart';

enum BatchIdPhase { idle, loading, running, done, error }

Map<String, String> _parseZhNamesCsv(String raw) {
  final lines = const LineSplitter().convert(raw);
  if (lines.isEmpty) return {};
  final header = BatchIdController._parseCsvLine(lines.first);
  final sciIdx = header.indexOf('scientific_name');
  final zhIdx = header.indexOf('common_name_zh-CN');
  if (sciIdx < 0 || zhIdx < 0) return {};
  final map = <String, String>{};
  final minLen = math.max(sciIdx, zhIdx);
  for (final line in lines.skip(1)) {
    if (line.isEmpty) continue;
    final cols = BatchIdController._parseCsvLine(line);
    if (cols.length <= minLen) continue;
    final sci = cols[sciIdx];
    final zh = cols[zhIdx];
    if (sci.isNotEmpty && zh.isNotEmpty) map[sci] = zh;
  }
  return map;
}

class BatchIdController extends ChangeNotifier {
  BatchIdController();

  static Map<String, String>? _cachedZhBySci;
  static const int _audioBatchSize = 8;

  BatchStore? store;
  BatchIdPhase phase = BatchIdPhase.idle;
  String? errorMessage;
  int processed = 0;
  int total = 0;
  String? currentName;
  final List<BatchRecord> lastRun = [];

  ClassifierModel? _audioModel;
  List<Species> _labels = const [];
  Map<String, String> _zhBySci = {};
  ModelConfig? _config;
  OseaImageEngine? _osea;
  VisualGeoPrior? _geoPrior;
  bool _modelsReady = false;

  /// Active region filter mode and prior type for batch identification.
  ///
  /// Default prior type is spatiotemporal (location + week). Batch photos
  /// prefer a per-photo assigned location, then EXIF GPS, then shared manual
  /// coordinates. Phone location is used only after the user allows this
  /// run's time-and-location query.
  RegionFilterMode regionMode = RegionFilterMode.followSettings;
  GeoPriorType priorType = GeoPriorType.spatiotemporal;
  double? manualRegionLat;
  double? manualRegionLng;
  /// Optional explicit week-of-year (`1..48`). Null = auto from EXIF/current date.
  int? manualRegionWeek;
  /// Optional override from the app Location setting (followSettings mode).
  double? settingsLat;
  double? settingsLng;
  /// Phone location for this run, set only after the user allows the query.
  double? runLat;
  double? runLng;
  /// Phone time for this run, set only after the user allows the query.
  DateTime? runTime;

  void clearRunPhoneQuery() {
    runLat = null;
    runLng = null;
    runTime = null;
  }

  void applyRunPhoneQuery({
    required DateTime queriedAt,
    double? latitude,
    double? longitude,
  }) {
    runTime = queriedAt;
    runLat = latitude;
    runLng = longitude;
  }

  Future<void> ensureStore() async {
    store ??= await BatchStore.open();
    notifyListeners();
  }

  Future<void> _ensureModels() async {
    if (_modelsReady) return;
    final configJson = await rootBundle.loadString(
      AppConstants.modelConfigAssetPath,
    );
    final fullConfig = json.decode(configJson) as Map<String, dynamic>;
    _config = ModelConfig.fromJson(
      fullConfig['audioModel'] as Map<String, dynamic>,
    );
    final labelsCsv = await rootBundle.loadString(
      AppConstants.modelAssetsDir + '/' + _config!.labels.file,
    );
    _labels = LabelParser.parse(labelsCsv, config: _config!.labels);
    _zhBySci = await _loadZhNames();

    final modelPath = await AssetPackService.resolveModelPath(
      fileName: _config!.onnx.modelFile,
      version: _config!.version,
    );
    final audio = ClassifierModel();
    await audio.loadModelFromFile(
      modelPath,
      inputName: _config!.onnx.inputName,
      predictionsName: _config!.onnx.predictionsName,
      embeddingsName: _config!.onnx.embeddingsName,
      intraOpNumThreads: 2,
    );
    _audioModel = audio;

    final osea = OseaImageEngine();
    await osea.load();
    _osea = osea;
    _geoPrior ??= VisualGeoPrior();
    _modelsReady = true;
  }

  Future<Map<String, String>> _loadZhNames() async {
    final cached = _cachedZhBySci;
    if (cached != null) return cached;
    final raw = await rootBundle.loadString(
      AppConstants.modelAssetsDir + '/taxonomy.csv',
    );
    final parsed = await compute(_parseZhNamesCsv, raw);
    _cachedZhBySci = parsed;
    return parsed;
  }

  static List<String> _parseCsvLine(String line) {
    final out = <String>[];
    final buf = StringBuffer();
    var inQuotes = false;
    for (var i = 0; i < line.length; i++) {
      final ch = line[i];
      if (inQuotes) {
        if (ch == '"') {
          if (i + 1 < line.length && line[i + 1] == '"') {
            buf.write('"');
            i++;
          } else {
            inQuotes = false;
          }
        } else {
          buf.write(ch);
        }
      } else if (ch == '"') {
        inQuotes = true;
      } else if (ch == ',') {
        out.add(buf.toString());
        buf.clear();
      } else {
        buf.write(ch);
      }
    }
    out.add(buf.toString());
    return out;
  }

  Future<void> analyzePaths(List<String> paths) async {
    await ensureStore();
    phase = BatchIdPhase.loading;
    errorMessage = null;
    processed = 0;
    total = paths.length;
    currentName = null;
    lastRun.clear();
    notifyListeners();
    try {
      await _ensureModels();
      phase = BatchIdPhase.running;
      notifyListeners();
      for (final path in paths) {
        currentName = p.basename(path);
        notifyListeners();
        final record = await _analyzeOne(path);
        lastRun.add(record);
        processed++;
        notifyListeners();
      }
      await store!.addAll(lastRun);
      phase = BatchIdPhase.done;
      currentName = null;
      notifyListeners();
    } catch (e, st) {
      debugPrint('[BatchId] failed: $e\n$st');
      phase = BatchIdPhase.error;
      errorMessage = e.toString();
      notifyListeners();
    }
  }


  /// Resolves the location prior for one batch photo:
  /// - [forceNoPrior]: returns null (explicitly cleared by user).
  /// - [overrideLat]/[overrideLng]: per-photo user-selected location.
  /// - [regionMode] == [RegionFilterMode.off]: returns null.
  /// - [exifLat]/[exifLng]: photo EXIF GPS location.
  /// - [regionMode] == [RegionFilterMode.manual] with manual lat/lng: user-entered location.
  /// - [runLat]/[runLng]: phone location after the user allowed this run's query.
  /// - Otherwise (no GPS and no manual/override/run location): returns null.
  Future<
      ({
        double lat,
        double lng,
        String label,
        Map<int, double>? bonuses,
      })?> _resolveRegion({
    double? exifLat,
    double? exifLng,
    DateTime? captureTime,
    bool captureTimeFromExif = false,
    double? overrideLat,
    double? overrideLng,
    int? overrideWeek,
    GeoPriorType? overridePriorType,
    bool forceNoPrior = false,
  }) async {
    if (forceNoPrior) return null;
    final resolved = resolveBatchPhotoLocation(
      regionMode: regionMode,
      overrideLat: overrideLat,
      overrideLng: overrideLng,
      exifLat: exifLat,
      exifLng: exifLng,
      manualLat: manualRegionLat,
      manualLng: manualRegionLng,
      runLat: runLat,
      runLng: runLng,
    );
    if (resolved == null) return null;
    final lat = resolved.latitude;
    final lng = resolved.longitude;
    final sourceLabel = resolved.sourceLabel;
    final effectiveType = overridePriorType ?? priorType;
    // Per-photo week wins; otherwise keep the photo's own capture date
    // instead of letting a shared manual week overwrite it.
    final int? effectiveWeekOverride =
        overrideWeek ?? (captureTime != null ? null : manualRegionWeek);
    final priorDateTime = resolveBatchPriorDateTime(
      captureTime: captureTime,
      captureTimeFromExif: captureTimeFromExif,
      runTime: runTime,
    );

    final bonuses = await _geoPrior?.bonusesFor(
      lat: lat,
      lng: lng,
      dateTime: priorDateTime,
      priorType: effectiveType,
      weekOverride: effectiveWeekOverride,
    );
    final typeLabel =
        effectiveType == GeoPriorType.spatiotemporal ? '时空' : '地区';
    final weekLabel = (effectiveType == GeoPriorType.spatiotemporal &&
            effectiveWeekOverride != null &&
            effectiveWeekOverride >= 1 &&
            effectiveWeekOverride <= 48)
        ? '·第$effectiveWeekOverride周'
        : '';
    return (
      lat: lat,
      lng: lng,
      label: '$sourceLabel（$typeLabel$weekLabel）',
      bonuses: bonuses,
    );
  }

  /// Re-identifies a single existing batch photo or audio item with an optional
  /// user-chosen location, week (`1..48`), and prior type (or clearing it).
  Future<BatchRecord> reanalyzePhoto(
    BatchRecord existing, {
    double? overrideLat,
    double? overrideLng,
    int? overrideWeek,
    GeoPriorType? overridePriorType,
    bool clearLocationPrior = false,
  }) async {
    await ensureStore();
    await _ensureModels();
    final updated = await _analyzeOne(
      existing.sourcePath,
      preserveId: existing.id,
      overrideLat: clearLocationPrior ? null : overrideLat,
      overrideLng: clearLocationPrior ? null : overrideLng,
      overrideWeek: clearLocationPrior ? null : overrideWeek,
      overridePriorType: overridePriorType,
      forceNoPrior: clearLocationPrior,
    );
    await store!.replaceRecord(updated);
    final runIdx = lastRun.indexWhere((r) => r.id == updated.id);
    if (runIdx >= 0) {
      lastRun[runIdx] = updated;
    }
    notifyListeners();
    return updated;
  }

  Future<BatchRecord> _analyzeOne(
    String path, {
    String? preserveId,
    double? overrideLat,
    double? overrideLng,
    int? overrideWeek,
    GeoPriorType? overridePriorType,
    bool forceNoPrior = false,
  }) async {
    final name = p.basename(path);
    final lower = name.toLowerCase();
    final meta = await BatchMediaMeta.fromFile(path);
    final id = preserveId ?? generateUuidV4();
    final now = DateTime.now();
    try {
      if (_isImage(lower)) {
        final bytes = await File(path).readAsBytes();
        final region = await _resolveRegion(
          exifLat: meta.latitude,
          exifLng: meta.longitude,
          captureTime: meta.captureTime,
          captureTimeFromExif: meta.captureTimeFromExif,
          overrideLat: overrideLat,
          overrideLng: overrideLng,
          overrideWeek: overrideWeek,
          overridePriorType: overridePriorType,
          forceNoPrior: forceNoPrior,
        );
        _osea!.allowedClasses = null;
        _osea!.classPriorBonuses = region?.bonuses;
        try {
          final result = await _osea!.identify(bytes);
          return recordFromImageResult(
            result,
            id: id,
            sourcePath: path,
            sourceName: name,
            analyzedAt: now,
            captureTime: meta.captureTime,
            latitude: meta.latitude,
            longitude: meta.longitude,
            regionFilterApplied: region != null && region.bonuses != null,
            regionLatitude: region?.lat,
            regionLongitude: region?.lng,
            regionLabel: region?.label,
            regionSpeciesCount: region?.bonuses?.length,
          );
        } finally {
          _osea!.allowedClasses = null;
          _osea!.classPriorBonuses = null;
        }
      }
      if (_isAudio(lower)) {
        final effectiveType = overridePriorType ?? priorType;
        final effectiveWeek = overrideWeek ?? manualRegionWeek;
        final audioRes = await _analyzeAudio(
          path,
          overrideLat: overrideLat,
          overrideLng: overrideLng,
          overrideWeek: effectiveWeek,
          overridePriorType: effectiveType,
          forceNoPrior: forceNoPrior,
        );
        return BatchRecord(
          id: id,
          sourcePath: path,
          sourceName: name,
          kind: BatchMediaKind.audio,
          analyzedAt: now,
          topHits: audioRes.hits,
          captureTime: meta.captureTime,
          latitude: meta.latitude,
          longitude: meta.longitude,
          regionFilterApplied: audioRes.applied,
          regionLatitude: audioRes.lat,
          regionLongitude: audioRes.lng,
          regionLabel: audioRes.label,
          regionSpeciesCount: audioRes.speciesCount,
        );
      }
      if (_isVideo(lower)) {
        return await _analyzeVideo(
          path,
          id: id,
          name: name,
          now: now,
          meta: meta,
          overrideLat: overrideLat,
          overrideLng: overrideLng,
          overrideWeek: overrideWeek,
          overridePriorType: overridePriorType,
          forceNoPrior: forceNoPrior,
        );
      }
      return BatchRecord(
        id: id,
        sourcePath: path,
        sourceName: name,
        kind: BatchMediaKind.photo,
        analyzedAt: now,
        topHits: const [],
        captureTime: meta.captureTime,
        error: 'Unsupported file type',
      );
    } catch (e) {
      return BatchRecord(
        id: id,
        sourcePath: path,
        sourceName: name,
        kind: _isAudio(lower)
            ? BatchMediaKind.audio
            : (_isVideo(lower) ? BatchMediaKind.video : BatchMediaKind.photo),
        analyzedAt: now,
        topHits: const [],
        captureTime: meta.captureTime,
        latitude: meta.latitude,
        longitude: meta.longitude,
        error: e.toString(),
      );
    }
  }

  Future<
      ({
        List<BatchSpeciesHit> hits,
        bool applied,
        double? lat,
        double? lng,
        String? label,
        int? speciesCount,
      })> _analyzeAudio(
    String path, {
    double? overrideLat,
    double? overrideLng,
    int? overrideWeek,
    GeoPriorType? overridePriorType,
    bool forceNoPrior = false,
  }) async {
    final config = _config!;
    final model = _audioModel!;
    final windowSec = config.inference.defaultWindowSeconds;
    final targetRate = config.audio.sampleRate;
    final windowSamples = windowSec * targetRate;
    final threshold = config.inference.defaultConfidenceThreshold;
    final topK = config.inference.defaultTopK;

    DecodedAudio decoded;
    if (await AudioDecoder.canDecodeDart(path)) {
      decoded = await AudioDecoder.decodeFile(path);
    } else {
      decoded = await NativeAudioDecoder.decodeFile(path);
    }
    decoded = decoded.resampleTo(targetRate);

    final hop = targetRate;
    final best = <int, double>{};
    final end = math.max(0, decoded.totalSamples - windowSamples);
    final pendingWindows = <Float32List>[];
    var start = 0;
    var windows = 0;
    while (true) {
      pendingWindows.add(decoded.readFloat32(start, windowSamples));
      windows++;
      if (pendingWindows.length >= _audioBatchSize || start >= end || windows >= 40) {
        final outputs = await model.predictBatch(
          pendingWindows,
          windowSamples: windowSamples,
        );
        pendingWindows.clear();
        for (final out in outputs) {
          final dets = PostProcessor.process(
            scores: out.predictions,
            labels: _labels,
            sensitivity: 1.0,
            threshold: threshold,
            topK: topK,
          );
          for (final d in dets) {
            final idx = d.species.index;
            final prev = best[idx];
            if (prev == null || d.confidence > prev) {
              best[idx] = d.confidence;
            }
          }
        }
      }
      if (start >= end || windows >= 40) break;
      start += hop;
      if (start > end) start = end;
    }

    // Shared/override region & week prior: soft boost for expected birds.
    final effectiveType = overridePriorType ?? priorType;
    final weekLabel = (effectiveType == GeoPriorType.spatiotemporal &&
            overrideWeek != null &&
            overrideWeek >= 1 &&
            overrideWeek <= 48)
        ? '·第$overrideWeek周'
        : '';
    final typeLabel =
        effectiveType == GeoPriorType.spatiotemporal ? '时空' : '地区';

    Set<String>? regionNames;
    double? usedLat;
    double? usedLng;
    String? usedLabel;
    if (!forceNoPrior) {
      if (overrideLat != null && overrideLng != null) {
        usedLat = overrideLat;
        usedLng = overrideLng;
        usedLabel = '单张指定（$typeLabel$weekLabel）';
        regionNames = await RegionSoundPrior.loadForLocation(
          lat: overrideLat,
          lng: overrideLng,
          week: overrideWeek,
          priorType: effectiveType,
        );
      } else if (regionMode == RegionFilterMode.manual &&
          manualRegionLat != null &&
          manualRegionLng != null) {
        usedLat = manualRegionLat;
        usedLng = manualRegionLng;
        usedLabel = '手动（$typeLabel$weekLabel）';
        regionNames = await RegionSoundPrior.loadForLocation(
          lat: manualRegionLat!,
          lng: manualRegionLng!,
          week: overrideWeek,
          priorType: effectiveType,
        );
      } else if (regionMode != RegionFilterMode.off) {
        if (runLat != null && runLng != null) {
          usedLat = runLat;
          usedLng = runLng;
          usedLabel = '当前位置（$typeLabel$weekLabel）';
          regionNames = await RegionSoundPrior.loadForLocation(
            lat: runLat!,
            lng: runLng!,
            week: overrideWeek,
            priorType: effectiveType,
          );
        } else {
          regionNames = await RegionSoundPrior.loadForSavedRegion();
          if (regionNames != null) {
            usedLabel = '跟随设置（$typeLabel$weekLabel）';
          }
        }
      }
    }
    if (regionNames != null) {
      for (final idx in best.keys.toList()) {
        final sp = _labels[idx];
        if (sp.className == 'Aves') {
          best[idx] = RegionSoundPrior.applyTo(
            sp.scientificName,
            best[idx]!,
            regionNames,
          );
        }
      }
    }

    final ranked = best.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    // Keep the overall ranking (including non-bird classes) but remember each
    // class, so non-bird sounds can be excluded from the species lists later.
    // Make sure the best bird is kept even if five non-bird classes rank above.
    final picked = ranked.take(5).toList();
    final hasBird = picked.any((e) => _labels[e.key].className == 'Aves');
    if (!hasBird) {
      for (final e in ranked.skip(5)) {
        if (_labels[e.key].className == 'Aves') {
          picked.add(e);
          break;
        }
      }
    }
    final hits = picked.map((e) {
      final sp = _labels[e.key];
      return BatchSpeciesHit(
        scientificName: sp.scientificName,
        commonNameEn: sp.commonName,
        commonNameZh: _zhBySci[sp.scientificName] ?? '',
        confidence: e.value,
        modelIndex: e.key,
        className: sp.className,
      );
    }).toList();
    return (
      hits: hits,
      applied: regionNames != null,
      lat: usedLat,
      lng: usedLng,
      label: regionNames != null ? usedLabel : null,
      speciesCount: regionNames?.length,
    );
  }

  /// Analyzes a video jointly: extracts periodic keyframes for OSEA visual
  /// detection + runs BirdNET on the video's audio track (when present), then
  /// merges visual and audio hits into one [BatchMediaKind.video] record.
  Future<BatchRecord> _analyzeVideo(
    String path, {
    required String id,
    required String name,
    required DateTime now,
    required BatchMediaMeta meta,
    double? overrideLat,
    double? overrideLng,
    int? overrideWeek,
    GeoPriorType? overridePriorType,
    bool forceNoPrior = false,
  }) async {
    final tmp = await getTemporaryDirectory();
    final frameDir = Directory(p.join(tmp.path, 'batch_video_frames_$id'));
    final bestBySpecies = <String, BatchSpeciesHit>{};
    List<BatchDetection> bestDetections = const [];
    double? bestDetScore;
    double? bestQuality;
    bool? anyBirdDetected;

    final region = await _resolveRegion(
      exifLat: meta.latitude,
      exifLng: meta.longitude,
      captureTime: meta.captureTime,
      overrideLat: overrideLat,
      overrideLng: overrideLng,
      overrideWeek: overrideWeek,
      overridePriorType: overridePriorType,
      forceNoPrior: forceNoPrior,
    );

    try {
      final framePaths = await VideoFrameExtractor.extractFrames(
        videoPath: path,
        outDir: frameDir.path,
        intervalMs: 1000,
        maxFrames: 15,
      );
      _osea!.allowedClasses = null;
      _osea!.classPriorBonuses = region?.bonuses;
      try {
        for (final fp in framePaths) {
          final bytes = await File(fp).readAsBytes();
          final res = await _osea!.identify(bytes);
          if (res.detected) {
            anyBirdDetected = true;
            for (final d in res.detections) {
              final h = d.bestHit;
              if (h != null) {
                final prev = bestBySpecies[h.scientificName];
                if (prev == null || h.confidence > prev.confidence) {
                  bestBySpecies[h.scientificName] = h;
                }
              }
            }
            final ds = res.bestDetectorScore ?? 0.0;
            if (bestDetScore == null || ds > bestDetScore) {
              bestDetScore = ds;
              bestDetections = res.detections;
              bestQuality = _maxQualityScore(res.detections);
            }
          } else {
            anyBirdDetected ??= false;
          }
        }
      } finally {
        _osea!.allowedClasses = null;
        _osea!.classPriorBonuses = null;
      }

      // Also analyze the video's audio track (best-effort; silent videos pass).
      try {
        final effectiveType = overridePriorType ?? priorType;
        final effectiveWeek = overrideWeek ?? manualRegionWeek;
        final audioRes = await _analyzeAudio(
          path,
          overrideLat: overrideLat,
          overrideLng: overrideLng,
          overrideWeek: effectiveWeek,
          overridePriorType: effectiveType,
          forceNoPrior: forceNoPrior,
        );
        for (final h in audioRes.hits) {
          if (h.isNonBird) continue;
          final prev = bestBySpecies[h.scientificName];
          if (prev == null || h.confidence > prev.confidence) {
            bestBySpecies[h.scientificName] = h;
          }
        }
      } catch (e) {
        debugPrint('[BatchId] video audio track skipped: $e');
      }
    } finally {
      try {
        if (await frameDir.exists()) await frameDir.delete(recursive: true);
      } catch (_) {}
    }

    final mergedHits = bestBySpecies.values.toList()
      ..sort((a, b) => b.confidence.compareTo(a.confidence));
    return BatchRecord(
      id: id,
      sourcePath: path,
      sourceName: name,
      kind: BatchMediaKind.video,
      analyzedAt: now,
      topHits: mergedHits.take(8).toList(),
      captureTime: meta.captureTime,
      latitude: meta.latitude,
      longitude: meta.longitude,
      detectorScore: bestDetScore,
      detections: bestDetections,
      birdDetected: anyBirdDetected,
      qualityScore: bestQuality,
      regionFilterApplied: region != null && region.bonuses != null,
      regionLatitude: region?.lat,
      regionLongitude: region?.lng,
      regionLabel: region?.label,
      regionSpeciesCount: region?.bonuses?.length,
    );
  }

  static double? _maxQualityScore(List<BatchDetection> detections) {
    double? best;
    for (final d in detections) {
      final q = d.qualityScore;
      if (q != null && (best == null || q > best)) best = q;
    }
    return best;
  }

  /// Toggles the user's favorite/keep flag and persists immediately.
  Future<BatchRecord> toggleFavorite(BatchRecord record) async {
    await ensureStore();
    final updated = record.copyWith(
      isFavorite: !record.isFavorite,
      isRejected: !record.isFavorite ? false : record.isRejected,
    );
    await store!.replaceRecord(updated);
    final idx = lastRun.indexWhere((r) => r.id == updated.id);
    if (idx >= 0) lastRun[idx] = updated;
    notifyListeners();
    return updated;
  }

  /// Toggles the user's reject/trash flag and persists immediately.
  Future<BatchRecord> toggleRejected(BatchRecord record) async {
    await ensureStore();
    final updated = record.copyWith(
      isRejected: !record.isRejected,
      isFavorite: !record.isRejected ? false : record.isFavorite,
    );
    await store!.replaceRecord(updated);
    final idx = lastRun.indexWhere((r) => r.id == updated.id);
    if (idx >= 0) lastRun[idx] = updated;
    notifyListeners();
    return updated;
  }

  /// Deletes the records with [ids] from [BatchStore] and [lastRun] without
  /// touching the user's original photos/audio on disk.
  Future<int> deleteRecords(Iterable<String> ids) async {
    final target = ids.toSet();
    if (target.isEmpty) return 0;
    await ensureStore();
    final removed = await store!.removeByIds(target);
    if (removed > 0) {
      lastRun.removeWhere((r) => target.contains(r.id));
      notifyListeners();
    }
    return removed;
  }

  /// Deletes a single record by [id] from [BatchStore] and [lastRun].
  Future<bool> deleteRecord(String id) async =>
      (await deleteRecords([id])) > 0;

  /// Persists the path of a rendered annotated video onto [record] and updates
  /// listeners immediately.
  Future<BatchRecord> attachLabeledVideo(
    BatchRecord record, {
    required String labeledVideoPath,
    required String style,
    List<BatchSpeciesHit>? topHits,
    List<BatchDetection>? detections,
    bool? birdDetected,
  }) async {
    await ensureStore();
    final updated = record.copyWith(
      labeledVideoPath: labeledVideoPath,
      labeledVideoStyle: style,
      topHits: (topHits != null && topHits.isNotEmpty) ? topHits : null,
      detections: (detections != null && detections.isNotEmpty) ? detections : null,
      birdDetected: birdDetected,
    );
    await store!.replaceRecord(updated);
    final idx = lastRun.indexWhere((r) => r.id == updated.id);
    if (idx >= 0) lastRun[idx] = updated;
    notifyListeners();
    return updated;
  }

  /// Builds a photo record from an OSEA result (shared by batch and live camera).
  static BatchRecord recordFromImageResult(
    OseaImageResult result, {
    required String id,
    required String sourcePath,
    required String sourceName,
    required DateTime analyzedAt,
    DateTime? captureTime,
    double? latitude,
    double? longitude,
    bool regionFilterApplied = false,
    double? regionLatitude,
    double? regionLongitude,
    String? regionLabel,
    int? regionSpeciesCount,
  }) {
    List<BatchSpeciesHit> topHits;
    if (result.detected) {
      // Headline = detection with the most confident classification.
      var best = result.detections.first;
      for (final d in result.detections) {
        if (d.confidence > best.confidence) best = d;
      }
      topHits = best.hits;
    } else {
      topHits = result.fullFrameHits;
    }
    return BatchRecord(
      id: id,
      sourcePath: sourcePath,
      sourceName: sourceName,
      kind: BatchMediaKind.photo,
      analyzedAt: analyzedAt,
      topHits: topHits,
      captureTime: captureTime,
      latitude: latitude,
      longitude: longitude,
      detectorScore: result.bestDetectorScore,
      detections: result.detections,
      birdDetected: result.detected,
      qualityScore: _maxQualityScore(result.detections),
      regionFilterApplied: regionFilterApplied,
      regionLatitude: regionLatitude,
      regionLongitude: regionLongitude,
      regionLabel: regionLabel,
      regionSpeciesCount: regionSpeciesCount,
    );
  }

  /// Adds an externally created record (e.g. a confirmed live-camera sighting).
  Future<void> addRecord(BatchRecord record) async {
    await ensureStore();
    await store!.addAll([record]);
    notifyListeners();
  }

  static bool _isImage(String lower) =>
      lower.endsWith('.jpg') ||
      lower.endsWith('.jpeg') ||
      lower.endsWith('.png') ||
      lower.endsWith('.webp') ||
      lower.endsWith('.heic');

  static bool _isAudio(String lower) =>
      lower.endsWith('.wav') ||
      lower.endsWith('.flac') ||
      lower.endsWith('.mp3') ||
      lower.endsWith('.m4a') ||
      lower.endsWith('.ogg') ||
      lower.endsWith('.aac');

  static bool _isVideo(String lower) =>
      lower.endsWith('.mp4') || lower.endsWith('.mov');

  @override
  void dispose() {
    _audioModel?.dispose();
    _osea?.dispose();
    _geoPrior?.dispose();
    super.dispose();
  }
}
