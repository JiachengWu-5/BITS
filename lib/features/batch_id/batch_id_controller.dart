import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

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
import 'batch_audio_windows.dart';
import 'batch_media_meta.dart';
import 'batch_scan.dart';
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
  Completer<void>? _analysis;
  bool _disposed = false;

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

  Future<bool> _needsScanChoice(List<String> paths) async {
    final seconds = _config!.inference.defaultWindowSeconds;
    for (final path in paths) {
      if (_disposed) break;
      final lower = path.toLowerCase();
      if (_isVideo(lower)) {
        final video = await VideoFrameExtractor.getVideoInfo(path);
        if (video == null || BatchScan.longVideo(video.durationMs)) return true;
      } else if (_isAudio(lower)) {
        try {
          final audio = await AudioDecoder.canDecodeDart(path)
              ? await AudioDecoder.inspectFile(path)
              : await NativeAudioDecoder.inspectFile(path, p.extension(path));
          if (BatchScan.longAudio(
            audio.totalSamples,
            audio.sampleRate,
            seconds,
          )) {
            return true;
          }
        } catch (_) {
          // An unreadable header should not prevent the regular file error.
          return true;
        }
      }
    }
    return false;
  }

  Future<void> analyzePaths(
    List<String> paths, {
    Future<BatchScan?> Function()? chooseScan,
  }) async {
    if (_analysis != null || _disposed) return;
    _analysis = Completer<void>();
    phase = BatchIdPhase.loading;
    errorMessage = null;
    processed = 0;
    total = paths.length;
    currentName = null;
    lastRun.clear();
    notifyListeners();
    try {
      await ensureStore();
      if (_disposed) return;
      await _ensureModels();
      if (_disposed) return;
      var scan = BatchScan.quick;
      if (chooseScan != null && await _needsScanChoice(paths)) {
        if (_disposed) return;
        final choice = await chooseScan();
        if (choice == null) {
          phase = BatchIdPhase.idle;
          notifyListeners();
          return;
        }
        scan = choice;
      }
      if (_disposed) return;
      phase = BatchIdPhase.running;
      notifyListeners();
      for (final path in paths) {
        currentName = p.basename(path);
        notifyListeners();
        final record = await _analyzeOne(path, scan: scan);
        if (_disposed) break;
        lastRun.add(record);
        processed++;
        notifyListeners();
      }
      if (lastRun.isNotEmpty) await store!.addAll(lastRun);
      phase = BatchIdPhase.done;
      currentName = null;
      notifyListeners();
    } catch (e, st) {
      debugPrint('[BatchId] failed: $e\n$st');
      phase = BatchIdPhase.error;
      errorMessage = e.toString();
      notifyListeners();
    } finally {
      _finishAnalysis();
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
  Future<({double lat, double lng, String label, Map<int, double>? bonuses})?>
  _resolveRegion({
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
    final typeLabel = effectiveType == GeoPriorType.spatiotemporal
        ? '时空'
        : '地区';
    final weekLabel =
        (effectiveType == GeoPriorType.spatiotemporal &&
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
    // A location edit can start from an older record during a long import.
    // Serialize native inference and release only after the final call returns.
    while (_analysis != null) {
      await _analysis!.future;
    }
    if (_disposed) return existing;
    _analysis = Completer<void>();
    try {
      await ensureStore();
      if (_disposed) return existing;
      await _ensureModels();
      if (_disposed) return existing;
      final result = await _analyzeOne(
        existing.sourcePath,
        preserveId: existing.id,
        scan: existing.scan ?? BatchScan.quick,
        overrideLat: clearLocationPrior ? null : overrideLat,
        overrideLng: clearLocationPrior ? null : overrideLng,
        overrideWeek: clearLocationPrior ? null : overrideWeek,
        overridePriorType: overridePriorType,
        forceNoPrior: clearLocationPrior,
      );
      if (_disposed) return existing;
      if (result.error case final error?) throw StateError(error);
      final updated = await store!.updateExisting(
        existing.id,
        (latest) => result.copyWith(previousReview: latest),
      );
      final runIdx = lastRun.indexWhere((r) => r.id == updated.id);
      if (runIdx >= 0) lastRun[runIdx] = updated;
      notifyListeners();
      return updated;
    } finally {
      _finishAnalysis();
    }
  }

  Future<BatchRecord> _analyzeOne(
    String path, {
    String? preserveId,
    required BatchScan scan,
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
          scan: scan,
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
          scan: scan,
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
          scan: scan,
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
    })
  >
  _analyzeAudio(
    String path, {
    required BatchScan scan,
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

    final best = <int, double>{};
    final bestStart = <int, int>{};
    final pendingWindows = <Float32List>[];
    final starts = <int>[];
    Future<void> flush() async {
      if (pendingWindows.isEmpty) return;
      final outputs = await model.predictBatch(
        pendingWindows,
        windowSamples: windowSamples,
      );
      if (outputs.length != starts.length) {
        throw StateError('Audio output count does not match the input windows');
      }
      for (var i = 0; i < outputs.length; ++i) {
        final dets = PostProcessor.process(
          scores: outputs[i].predictions,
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
            bestStart[idx] = starts[i];
          }
        }
      }
      pendingWindows.clear();
      starts.clear();
    }

    final source = BatchAudioWindows(
      rate: targetRate,
      windowSeconds: windowSec,
      scan: scan,
    );
    await for (final window in source.read(path)) {
      if (_disposed) break;
      starts.add(window.start);
      pendingWindows.add(window.samples);
      if (pendingWindows.length == _audioBatchSize) await flush();
    }
    if (!_disposed) await flush();
    if (_disposed) {
      return (
        hits: <BatchSpeciesHit>[],
        applied: false,
        lat: null,
        lng: null,
        label: null,
        speciesCount: null,
      );
    }

    // Shared/override region & week prior: soft boost for expected birds.
    final effectiveType = overridePriorType ?? priorType;
    final weekLabel =
        (effectiveType == GeoPriorType.spatiotemporal &&
            overrideWeek != null &&
            overrideWeek >= 1 &&
            overrideWeek <= 48)
        ? '·第$overrideWeek周'
        : '';
    final typeLabel = effectiveType == GeoPriorType.spatiotemporal
        ? '时空'
        : '地区';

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
        heardAtMs: bestStart[e.key]! * 1000 ~/ targetRate,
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

  /// Samples the image track in pages and records BirdNET results separately.
  Future<BatchRecord> _analyzeVideo(
    String path, {
    required BatchScan scan,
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
    final heard = <BatchSpeciesHit>[];
    var audioUnavailable = false;
    var videoUnavailable = true;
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
      final video = await VideoFrameExtractor.getVideoInfo(path);
      _osea!.allowedClasses = null;
      _osea!.classPriorBonuses = region?.bonuses;
      try {
        final pages = scan.videoPages(video?.durationMs ?? 0, fps: video?.fps);
        for (final page in pages) {
          if (_disposed) break;
          final frames = await VideoFrameExtractor.extractFrames(
            videoPath: path,
            outDir: frameDir.path,
            timesMs: page,
          );
          if (frames.isEmpty) break;
          videoUnavailable = false;
          for (final frame in frames) {
            if (_disposed) break;
            final bytes = await File(frame.path).readAsBytes();
            if (_disposed) break;
            final res = await _osea!.identify(bytes);
            if (res.detected) {
              anyBirdDetected = true;
              for (final d in res.detections) {
                final h = d.bestHit;
                if (h != null) {
                  final prev = bestBySpecies[h.scientificName];
                  if (prev == null || h.confidence > prev.confidence) {
                    bestBySpecies[h.scientificName] = h.seenAt(
                      frame.timeUs ~/ 1000,
                    );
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
        }
      } finally {
        _osea!.allowedClasses = null;
        _osea!.classPriorBonuses = null;
      }

      // Keep sound and image scores independent, even for the same species.
      if (!_disposed) {
        try {
          final effectiveType = overridePriorType ?? priorType;
          final effectiveWeek = overrideWeek ?? manualRegionWeek;
          final audioRes = await _analyzeAudio(
            path,
            scan: scan,
            overrideLat: overrideLat,
            overrideLng: overrideLng,
            overrideWeek: effectiveWeek,
            overridePriorType: effectiveType,
            forceNoPrior: forceNoPrior,
          );
          heard.addAll(audioRes.hits.where((h) => !h.isNonBird));
        } catch (e) {
          audioUnavailable = true;
          debugPrint('[BatchId] video audio track skipped: $e');
        }
      }
    } finally {
      try {
        if (await frameDir.exists()) await frameDir.delete(recursive: true);
      } catch (_) {}
    }

    final visual = bestBySpecies.values.toList()
      ..sort((a, b) => b.confidence.compareTo(a.confidence));
    return BatchRecord(
      id: id,
      sourcePath: path,
      sourceName: name,
      kind: BatchMediaKind.video,
      analyzedAt: now,
      topHits: [...visual.take(8), ...heard],
      scan: scan,
      audioUnavailable: audioUnavailable,
      videoUnavailable: videoUnavailable,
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

  BatchRecord _publishPhotoEdit(BatchRecord updated) {
    final idx = lastRun.indexWhere((r) => r.id == updated.id);
    if (idx >= 0) lastRun[idx] = updated;
    notifyListeners();
    return updated;
  }

  /// Commits one album review, independently of any associated Session.
  Future<BatchRecord> reviewPhoto(BatchRecord record, PhotoReview decision) async {
    await ensureStore();
    return _publishPhotoEdit(await store!.reviewPhoto(record, decision));
  }

  /// Toggles the user's favorite/keep flag and persists immediately.
  Future<BatchRecord> toggleFavorite(BatchRecord record) async {
    await ensureStore();
    return _publishPhotoEdit(await store!.updateExisting(
      record.id, (latest) => latest.copyWith(
        isFavorite: !latest.isFavorite,
        isRejected: !latest.isFavorite ? false : latest.isRejected,
      ),
    ));
  }

  /// Toggles the user's reject/trash flag and persists immediately.
  Future<BatchRecord> toggleRejected(BatchRecord record) async {
    await ensureStore();
    return _publishPhotoEdit(await store!.updateExisting(
      record.id, (latest) => latest.copyWith(
        isRejected: !latest.isRejected,
        isFavorite: !latest.isRejected ? false : latest.isFavorite,
      ),
    ));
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
  Future<bool> deleteRecord(String id) async => (await deleteRecords([id])) > 0;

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
      topHits: topHits == null ? null : record.relabeledHits(topHits),
      detections: (detections != null && detections.isNotEmpty)
          ? detections
          : null,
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
    List<BatchSpeciesHit>? confirmedSpecies,
    bool regionFilterApplied = false,
    double? regionLatitude,
    double? regionLongitude,
    String? regionLabel,
    int? regionSpeciesCount,
  }) {
    List<BatchSpeciesHit> topHits;
    if (confirmedSpecies != null) {
      topHits = confirmedSpecies;
    } else if (result.detected) {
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
      photoConfirmed: confirmedSpecies != null,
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

  void _finishAnalysis() {
    _analysis!.complete();
    _analysis = null;
    if (_disposed) _releaseModels();
  }

  void _releaseModels() {
    _audioModel?.dispose();
    _osea?.dispose();
    _geoPrior?.dispose();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    if (_analysis == null) _releaseModels();
    super.dispose();
  }
}
