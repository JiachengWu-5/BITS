import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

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
import 'batch_record.dart';
import 'batch_store.dart';
import 'osea_image_engine.dart';
import 'region_distribution.dart';
import 'shared_region.dart';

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
  RegionDistribution? _regionDb;
  bool _modelsReady = false;

  /// Active region filter for the next / current batch run.
  RegionFilterMode regionMode = RegionFilterMode.off;
  String regionPresetId = 'hongkong';
  double? manualRegionLat;
  double? manualRegionLng;
  /// Optional override from the app Location setting (followSettings mode).
  double? settingsLat;
  double? settingsLng;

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
    final regionDb = RegionDistribution();
    await regionDb.ensureOpen();
    _regionDb = regionDb;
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


  /// Resolves the filter location for one file: EXIF GPS > configured region.
  /// Returns null when the region filter is off.
  Future<({double lat, double lng, String label, Set<int> classes})?> _resolveRegion({
    double? exifLat,
    double? exifLng,
  }) async {
    if (regionMode == RegionFilterMode.off) return null;
    double? lat;
    double? lng;
    String label;
    if (exifLat != null && exifLng != null) {
      lat = exifLat;
      lng = exifLng;
      label = '照片GPS';
    } else if (regionMode == RegionFilterMode.preset) {
      final preset = kRegionPresets.firstWhere(
        (e) => e.id == regionPresetId,
        orElse: () => kRegionPresets.first,
      );
      lat = preset.latitude;
      lng = preset.longitude;
      label = preset.labelZh;
    } else if (regionMode == RegionFilterMode.manual) {
      lat = manualRegionLat;
      lng = manualRegionLng;
      label = '手动';
    } else {
      if (settingsLat != null && settingsLng != null) {
        lat = settingsLat;
        lng = settingsLng;
      } else {
        final prefs = await SharedPreferences.getInstance();
        final useGps = prefs.getBool('use_gps') ?? true;
        if (!useGps) {
          lat = prefs.getDouble('manual_latitude');
          lng = prefs.getDouble('manual_longitude');
        } else {
          lat = settingsLat;
          lng = settingsLng;
        }
      }
      label = '跟随设置';
    }
    if (lat == null || lng == null) return null;
    final classes = await _regionDb!.classesAt(lat, lng);
    return (lat: lat, lng: lng, label: label, classes: classes);
  }

  Future<BatchRecord> _analyzeOne(String path) async {
    final name = p.basename(path);
    final lower = name.toLowerCase();
    final meta = await BatchMediaMeta.fromFile(path);
    final id = generateUuidV4();
    final now = DateTime.now();
    try {
      if (_isImage(lower)) {
        final bytes = await File(path).readAsBytes();
        final region = await _resolveRegion(
          exifLat: meta.latitude,
          exifLng: meta.longitude,
        );
        _osea!.allowedClasses = region?.classes;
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
            regionFilterApplied: region != null,
            regionLatitude: region?.lat,
            regionLongitude: region?.lng,
            regionLabel: region?.label,
            regionSpeciesCount: region?.classes.length,
          );
        } finally {
          _osea!.allowedClasses = null;
        }
      }
      if (_isAudio(lower)) {
        final hits = await _analyzeAudio(path);
        return BatchRecord(
          id: id,
          sourcePath: path,
          sourceName: name,
          kind: BatchMediaKind.audio,
          analyzedAt: now,
          topHits: hits,
          captureTime: meta.captureTime,
          latitude: meta.latitude,
          longitude: meta.longitude,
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
        kind: _isAudio(lower) ? BatchMediaKind.audio : BatchMediaKind.photo,
        analyzedAt: now,
        topHits: const [],
        captureTime: meta.captureTime,
        latitude: meta.latitude,
        longitude: meta.longitude,
        error: e.toString(),
      );
    }
  }

  Future<List<BatchSpeciesHit>> _analyzeAudio(String path) async {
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

    // Shared region setting: soft boost for regional bird species.
    final regionNames = regionMode == RegionFilterMode.off
        ? null
        : await RegionSoundPrior.loadForSavedRegion();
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
    return picked.map((e) {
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

  @override
  void dispose() {
    _audioModel?.dispose();
    _osea?.dispose();
    _regionDb?.close();
    super.dispose();
  }
}
