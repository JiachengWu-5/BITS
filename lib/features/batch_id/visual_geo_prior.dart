// Spatiotemporal prior for visual bird identification backed by the bundled
// BirdNET+ Geomodel V4.1 ONNX model (latitude, longitude, week-of-year).
//
// Runs once per (lat, lng, week) cell and caches the resulting per-class logit
// bonuses so live camera frames pay zero per-frame geo-inference overhead.
// Species absent from the geo-model's label set fall back cleanly to the
// AVONET distribution set (when provided).
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../../core/constants/app_constants.dart';
import '../../core/services/asset_pack_service.dart';
import '../inference/geo_model.dart';
import 'region_distribution.dart';
import 'shared_region.dart';

class VisualGeoPrior {
  VisualGeoPrior();

  static const double defaultMaxGeoBonus = 6.0;
  static const double defaultGeoScoreScale = 0.005;
  static const double defaultMinGeoScore = 0.003;
  static const double defaultAvonetFallbackBonus = 4.0;
  static const double defaultSoundMinGeoScore = 0.03;

  /// Representative weeks sampled when building a year-round region-only prior
  /// (mid-winter, mid-spring, mid-summer, mid-autumn on the 48-week scale).
  static const List<int> regionOnlySampleWeeks = [6, 18, 30, 42];

  /// Returns [weekOverride] when valid (`1..48`), otherwise converts [dateTime]
  /// to the 48-week geo-model scale.
  static int resolveWeek(DateTime dateTime, {int? weekOverride}) {
    if (weekOverride != null && weekOverride >= 1 && weekOverride <= 48) {
      return weekOverride;
    }
    return GeoModel.dateTimeToWeek(dateTime);
  }

  /// Merges multiple seasonal geo-model score maps by taking each species'
  /// maximum score across all sampled seasons.
  static Map<String, double> mergeMaxScores(
    Iterable<Map<String, double>> seasonalScores,
  ) {
    final merged = <String, double>{};
    for (final scores in seasonalScores) {
      for (final entry in scores.entries) {
        final v = entry.value;
        if (!v.isFinite) continue;
        final prev = merged[entry.key];
        if (prev == null || v > prev) {
          merged[entry.key] = v;
        }
      }
    }
    return merged;
  }

  static Map<String, int>? _cachedOseaIndexBySci;

  GeoModel? _geoModel;
  bool _loadAttempted = false;
  final Map<String, Map<int, double>> _cache = {};
  final Map<String, Set<String>> _soundNameCache = {};

  /// Converts per-species geo-model encounter scores (scientific name -> score)
  /// into per-OSEA-class logit bonuses using a continuous log curve:
  /// `maxGeoBonus * ln(1 + score / geoScoreScale) / ln(1 + 1 / geoScoreScale)`.
  ///
  /// Any [avonetClasses] entry not covered by any geo-model label (directly or
  /// via [aliasGroups]) receives [avonetFallbackBonus].
  static Map<int, double> computeVisualPriorBonuses({
    required Map<String, double> geoScores,
    required Map<String, int> oseaIndexBySci,
    required Map<String, Set<String>> aliasGroups,
    Set<int>? avonetClasses,
    double maxGeoBonus = defaultMaxGeoBonus,
    double geoScoreScale = defaultGeoScoreScale,
    double minGeoScore = defaultMinGeoScore,
    double avonetFallbackBonus = defaultAvonetFallbackBonus,
  }) {
    final denom = math.log(1.0 + 1.0 / geoScoreScale);
    final coveredByGeo = <int>{};
    final bonuses = <int, double>{};

    for (final entry in geoScores.entries) {
      final sci = entry.key;
      final score = entry.value;

      final matched = <int>{};
      final direct = oseaIndexBySci[sci];
      if (direct != null) matched.add(direct);
      final aliases = aliasGroups[sci];
      if (aliases != null) {
        for (final alt in aliases) {
          final idx = oseaIndexBySci[alt];
          if (idx != null) matched.add(idx);
        }
      }
      if (matched.isEmpty) continue;
      coveredByGeo.addAll(matched);

      if (!score.isFinite || score < minGeoScore) continue;
      final bonus =
          maxGeoBonus * math.log(1.0 + score / geoScoreScale) / denom;
      if (!bonus.isFinite || bonus <= 0.0) continue;

      for (final idx in matched) {
        final prev = bonuses[idx];
        if (prev == null || bonus > prev) {
          bonuses[idx] = bonus;
        }
      }
    }

    if (avonetClasses != null) {
      for (final cls in avonetClasses) {
        if (!coveredByGeo.contains(cls)) {
          bonuses.putIfAbsent(cls, () => avonetFallbackBonus);
        }
      }
    }

    return bonuses;
  }

  Future<void> _ensureReady() async {
    if (_loadAttempted) return;
    _loadAttempted = true;
    try {
      final configJson = await rootBundle.loadString(
        AppConstants.modelConfigAssetPath,
      );
      final fullConfig = json.decode(configJson) as Map<String, dynamic>;
      final geoCfg = fullConfig['geoModel'] as Map<String, dynamic>?;
      if (geoCfg == null) return;

      final modelFile = geoCfg['modelFile'] as String;
      final version = geoCfg['version'] as String;
      final labelsFile = geoCfg['labelsFile'] as String;
      final inputName = geoCfg['inputName'] as String;
      final outputName = geoCfg['outputName'] as String;

      final modelPath = await AssetPackService.resolveModelPath(
        fileName: modelFile,
        version: version,
      );
      final labelsText = await rootBundle.loadString(
        '${AppConstants.modelAssetsDir}/$labelsFile',
      );

      final model = GeoModel();
      model.loadLabels(labelsText);
      await model.loadModel(
        modelPath,
        inputName: inputName,
        outputName: outputName,
      );

      _cachedOseaIndexBySci ??= await _loadOseaIndexBySci();
      _geoModel = model;
    } catch (e) {
      debugPrint('[VisualGeoPrior] unavailable, falling back to AVONET: $e');
      _geoModel = null;
    }
  }

  static Future<Map<String, int>> _loadOseaIndexBySci() async {
    final raw = await rootBundle.loadString('assets/models/osea/bird_info.json');
    final list = json.decode(raw) as List<dynamic>;
    final map = <String, int>{};
    for (var i = 0; i < list.length; i++) {
      final row = list[i];
      if (row is List && row.length > 2 && row[2] is String) {
        final sci = (row[2] as String).trim();
        if (sci.isNotEmpty) {
          map[sci] = i;
        }
      }
    }
    return map;
  }

  Future<Map<String, double>> _predictScores(
    GeoModel model, {
    required double lat,
    required double lng,
    required DateTime dateTime,
    required GeoPriorType priorType,
    int? weekOverride,
  }) async {
    if (priorType == GeoPriorType.spatiotemporal) {
      return model.predict(
        latitude: lat,
        longitude: lng,
        week: resolveWeek(dateTime, weekOverride: weekOverride),
      );
    }
    final seasonal = <Map<String, double>>[];
    for (final w in regionOnlySampleWeeks) {
      seasonal.add(
        await model.predict(latitude: lat, longitude: lng, week: w),
      );
    }
    return mergeMaxScores(seasonal);
  }

  String _cacheKeyFor(
    double lat,
    double lng,
    DateTime dateTime,
    GeoPriorType priorType, {
    int? weekOverride,
  }) {
    final latS = lat.toStringAsFixed(2);
    final lngS = lng.toStringAsFixed(2);
    if (priorType == GeoPriorType.spatiotemporal) {
      return 'st:$latS,$lngS,${resolveWeek(dateTime, weekOverride: weekOverride)}';
    }
    return 'reg:$latS,$lngS';
  }

  /// Returns cached per-OSEA-class logit bonuses for `(lat, lng, dateTime)`.
  ///
  /// Returns `null` when the geo-model is unavailable or produces no bonuses so
  /// callers fall back cleanly to the binary AVONET prior.
  Future<Map<int, double>?> bonusesFor({
    required double lat,
    required double lng,
    required DateTime dateTime,
    Set<int>? avonetClasses,
    GeoPriorType priorType = GeoPriorType.spatiotemporal,
    int? weekOverride,
  }) async {
    await _ensureReady();
    final model = _geoModel;
    final oseaIndexBySci = _cachedOseaIndexBySci;
    if (model == null || oseaIndexBySci == null) return null;

    final cacheKey = _cacheKeyFor(
      lat,
      lng,
      dateTime,
      priorType,
      weekOverride: weekOverride,
    );
    final cached = _cache[cacheKey];
    if (cached != null) return cached;

    try {
      final geoScores = await _predictScores(
        model,
        lat: lat,
        lng: lng,
        dateTime: dateTime,
        priorType: priorType,
        weekOverride: weekOverride,
      );
      Map<String, Set<String>> aliasGroups = const {};
      try {
        aliasGroups = await RegionSoundPrior.loadAliasGroups();
      } catch (e) {
        debugPrint('[VisualGeoPrior] alias load failed: $e');
      }
      final bonuses = computeVisualPriorBonuses(
        geoScores: geoScores,
        oseaIndexBySci: oseaIndexBySci,
        aliasGroups: aliasGroups,
        avonetClasses: avonetClasses,
      );
      if (bonuses.isEmpty) return null;
      _cache[cacheKey] = bonuses;
      return bonuses;
    } catch (e) {
      debugPrint('[VisualGeoPrior] predict failed: $e');
      return null;
    }
  }

  /// Returns scientific names whose geo-model score meets [minScore] for
  /// `(lat, lng, dateTime)`, cached per prior type and location cell.
  Future<Set<String>?> expectedScientificNamesFor({
    required double lat,
    required double lng,
    required DateTime dateTime,
    double minScore = defaultSoundMinGeoScore,
    GeoPriorType priorType = GeoPriorType.spatiotemporal,
    int? weekOverride,
  }) async {
    await _ensureReady();
    final model = _geoModel;
    if (model == null) return null;

    final cacheKey =
        '${_cacheKeyFor(lat, lng, dateTime, priorType, weekOverride: weekOverride)},$minScore';
    final cached = _soundNameCache[cacheKey];
    if (cached != null) return cached;

    try {
      final geoScores = await _predictScores(
        model,
        lat: lat,
        lng: lng,
        dateTime: dateTime,
        priorType: priorType,
        weekOverride: weekOverride,
      );
      final names = <String>{
        for (final e in geoScores.entries)
          if (e.value.isFinite && e.value >= minScore) e.key,
      };
      if (names.isEmpty) return null;
      _soundNameCache[cacheKey] = names;
      return names;
    } catch (e) {
      debugPrint('[VisualGeoPrior] sound names predict failed: $e');
      return null;
    }
  }

  Future<void> dispose() async {
    final model = _geoModel;
    _geoModel = null;
    _cache.clear();
    _soundNameCache.clear();
    if (model != null) {
      await model.dispose();
    }
  }
}
