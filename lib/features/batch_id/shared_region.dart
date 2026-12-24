import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;

import '../../core/constants/app_constants.dart';
// Shared region setting for photo AND sound identification.
//
// One setting (the existing batch_id_region_* preferences) decides a region for
// both. The region is always a *soft* preference: species recorded within
// ±[regionMarginDeg] of the chosen location get a higher score, and species
// outside it are never removed.
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'region_distribution.dart';
import 'visual_geo_prior.dart';

class RegionSetting {
  const RegionSetting({
    this.mode = RegionFilterMode.followSettings,
    this.manualLat,
    this.manualLng,
    this.manualWeek,
    this.priorType = GeoPriorType.spatiotemporal,
  });

  final RegionFilterMode mode;
  final double? manualLat;
  final double? manualLng;
  /// Optional explicit week-of-year (`1..48`). Null = auto from EXIF/current date.
  final int? manualWeek;
  final GeoPriorType priorType;

  static const modeKey = 'batch_id_region_mode';
  static const latKey = 'batch_id_region_lat';
  static const lngKey = 'batch_id_region_lng';
  static const weekKey = 'batch_id_region_week';
  static const priorTypeKey = 'batch_id_prior_type';

  /// Default when nothing is saved: follow the phone/app location setting
  /// with spatiotemporal prior.
  static Future<RegionSetting> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final mode = prefs.getString(modeKey);
      final prior = prefs.getString(priorTypeKey);
      final rawWeek = prefs.getInt(weekKey);
      final week =
          (rawWeek != null && rawWeek >= 1 && rawWeek <= 48) ? rawWeek : null;
      return RegionSetting(
        mode: mode == null
            ? RegionFilterMode.followSettings
            : RegionFilterMode.values.firstWhere(
                (e) => e.name == mode,
                orElse: () => RegionFilterMode.followSettings,
              ),
        manualLat: prefs.getDouble(latKey),
        manualLng: prefs.getDouble(lngKey),
        manualWeek: week,
        priorType: prior == null
            ? GeoPriorType.spatiotemporal
            : GeoPriorType.values.firstWhere(
                (e) => e.name == prior,
                orElse: () => GeoPriorType.spatiotemporal,
              ),
      );
    } catch (_) {
      return const RegionSetting();
    }
  }

  Future<void> save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(modeKey, mode.name);
      await prefs.setString(priorTypeKey, priorType.name);
      if (manualLat != null) await prefs.setDouble(latKey, manualLat!);
      if (manualLng != null) await prefs.setDouble(lngKey, manualLng!);
      if (manualWeek != null && manualWeek! >= 1 && manualWeek! <= 48) {
        await prefs.setInt(weekKey, manualWeek!);
      } else {
        await prefs.remove(weekKey);
      }
    } catch (_) {}
  }

  RegionSetting copyWith({
    RegionFilterMode? mode,
    double? manualLat,
    double? manualLng,
    int? manualWeek,
    bool clearManualWeek = false,
    GeoPriorType? priorType,
  }) =>
      RegionSetting(
        mode: mode ?? this.mode,
        manualLat: manualLat ?? this.manualLat,
        manualLng: manualLng ?? this.manualLng,
        manualWeek: clearManualWeek ? null : (manualWeek ?? this.manualWeek),
        priorType: priorType ?? this.priorType,
      );

  /// Short Chinese label, e.g. "地区：跟随设置 · 时空".
  String get labelZh {
    final weekSuffix =
        (priorType == GeoPriorType.spatiotemporal && manualWeek != null)
            ? ' · 第$manualWeek周'
            : '';
    final typeSuffix =
        (priorType == GeoPriorType.spatiotemporal ? ' · 时空' : ' · 地区') +
            weekSuffix;
    switch (mode) {
      case RegionFilterMode.off:
        return '地区筛选：关';
      case RegionFilterMode.manual:
        if (manualLat == null || manualLng == null) {
          return '地区：手动（未设坐标）$typeSuffix';
        }
        return '地区：手动 ' +
            manualLat!.toStringAsFixed(2) +
            ', ' +
            manualLng!.toStringAsFixed(2) +
            typeSuffix;
      case RegionFilterMode.followSettings:
        return '地区：跟随设置$typeSuffix';
    }
  }

  /// Location chosen by this setting, without photo EXIF.
  Future<({double lat, double lng, String label})?> resolveLocation() async {
    if (mode == RegionFilterMode.off) return null;
    if (mode == RegionFilterMode.manual) {
      if (manualLat == null || manualLng == null) return null;
      return (lat: manualLat!, lng: manualLng!, label: '手动');
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final useGps = prefs.getBool('use_gps') ?? true;
      if (!useGps) {
        final lat = prefs.getDouble('manual_latitude');
        final lng = prefs.getDouble('manual_longitude');
        if (lat != null && lng != null) {
          return (lat: lat, lng: lng, label: '跟随设置');
        }
      } else {
        try {
          final pos = await Geolocator.getLastKnownPosition();
          if (pos != null) {
            return (lat: pos.latitude, lng: pos.longitude, label: '跟随设置');
          }
        } catch (_) {}
        final lat = prefs.getDouble('manual_latitude');
        final lng = prefs.getDouble('manual_longitude');
        if (lat != null && lng != null) {
          return (lat: lat, lng: lng, label: '跟随设置');
        }
      }
    } catch (_) {}
    return null;
  }
}

/// Region data shared by sound identification: scientific names of species
/// recorded around the chosen location, loaded once per location.
class RegionSoundPrior {
  RegionSoundPrior._();

  /// Logit bonus for species recorded in the region. Same as the photo prior
  /// (+2.5 on logits before softmax).
  static const double bonus = 2.5;

  static final VisualGeoPrior _geoPrior = VisualGeoPrior();
  static String? _cacheKey;
  static Set<String>? _cacheNames;

  /// Names for an explicit location and optional week (`1..48`), cached by
  /// prior type, location cell, and week.
  static Future<Set<String>?> loadForLocation({
    required double lat,
    required double lng,
    int? week,
    GeoPriorType priorType = GeoPriorType.spatiotemporal,
  }) async {
    try {
      final now = DateTime.now();
      final effectiveWeek =
          VisualGeoPrior.resolveWeek(now, weekOverride: week);
      final key = priorType == GeoPriorType.spatiotemporal
          ? '${priorType.name}:${lat.toStringAsFixed(2)},${lng.toStringAsFixed(2)},$effectiveWeek'
          : '${priorType.name}:${lat.toStringAsFixed(2)},${lng.toStringAsFixed(2)}';
      if (_cacheKey == key && _cacheNames != null) return _cacheNames;
      final base = await _geoPrior.expectedScientificNamesFor(
        lat: lat,
        lng: lng,
        dateTime: now,
        priorType: priorType,
        weekOverride: week,
      );
      if (base == null || base.isEmpty) return null;
      final names = await _expandAliases(base);
      if (names.isEmpty) return null;
      _cacheKey = key;
      _cacheNames = names;
      debugPrint(
        '[RegionSoundPrior] ($key): ' + names.length.toString() + ' species boosted',
      );
      return names;
    } catch (e) {
      debugPrint('[RegionSoundPrior] unavailable: ' + e.toString());
      return null;
    }
  }

  /// Names for the saved shared region, or null when the region is off or
  /// cannot be resolved.
  static Future<Set<String>?> loadForSavedRegion() async {
    try {
      final setting = await RegionSetting.load();
      final loc = await setting.resolveLocation();
      if (loc == null) return null;
      return loadForLocation(
        lat: loc.lat,
        lng: loc.lng,
        week: setting.manualWeek,
        priorType: setting.priorType,
      );
    } catch (e) {
      debugPrint('[RegionSoundPrior] unavailable: ' + e.toString());
      return null;
    }
  }

  static Map<String, Set<String>>? _aliasGroups;

  /// Loads bidirectional scientific-name alias groups from `taxonomy.csv`
  /// (cached after the first load).
  static Future<Map<String, Set<String>>> loadAliasGroups() async {
    final cached = _aliasGroups;
    if (cached != null) return cached;
    final csv = await rootBundle.loadString(
      AppConstants.modelAssetsDir + '/taxonomy.csv',
    );
    final parsed = await compute(_parseAliasGroupsCsv, csv);
    _aliasGroups = parsed;
    return parsed;
  }

  /// Adds taxonomy synonyms in both directions, because the OSEA distribution
  /// names and the BirdNET audio labels sometimes use different names for the
  /// same species (e.g. Garrulax / Pterorhinus perspicillatus).
  static Future<Set<String>> _expandAliases(Set<String> base) async {
    try {
      final groups = await loadAliasGroups();
      final out = <String>{...base};
      for (final n in base) {
        final g = groups[n];
        if (g != null) out.addAll(g);
      }
      return out;
    } catch (e) {
      debugPrint('[RegionSoundPrior] alias expansion failed: ' + e.toString());
      return base;
    }
  }

  static Map<String, Set<String>> _parseAliasGroupsCsv(String csv) {
    final groups = <String, Set<String>>{};
    final lines = const LineSplitter().convert(csv);
    if (lines.isNotEmpty) {
      final header = _splitCsv(lines.first);
      final sciIdx = header.indexOf('scientific_name');
      final aliasIdx = header.indexOf('scientific_name_aliases');
      for (final line in lines.skip(1)) {
        final f = _splitCsv(line);
        if (sciIdx < 0 || sciIdx >= f.length) continue;
        final sci = f[sciIdx].trim();
        if (sci.isEmpty) continue;
        final group = <String>{sci};
        if (aliasIdx >= 0 && aliasIdx < f.length) {
          for (final a in f[aliasIdx].split('|')) {
            if (a.trim().isNotEmpty) group.add(a.trim());
          }
        }
        if (group.length < 2) continue;
        for (final n in group) {
          groups.putIfAbsent(n, () => <String>{}).addAll(group);
        }
      }
    }
    return groups;
  }

  static List<String> _splitCsv(String line) {
    final out = <String>[];
    final buf = StringBuffer();
    var inQuotes = false;
    for (var i = 0; i < line.length; i++) {
      final ch = line[i];
      if (ch == '"') {
        if (inQuotes && i + 1 < line.length && line[i + 1] == '"') {
          buf.write('"');
          i++;
        } else {
          inQuotes = !inQuotes;
        }
      } else if (ch == ',' && !inQuotes) {
        out.add(buf.toString());
        buf.clear();
      } else {
        buf.write(ch);
      }
    }
    out.add(buf.toString());
    return out;
  }

  /// Soft boost of one audio confidence: sigmoid(logit(p) + [bonus]).
  static double boost(double p) {
    if (p <= 0.0 || p >= 1.0) return p;
    final z = math.log(p / (1.0 - p)) + bonus;
    return 1.0 / (1.0 + math.exp(-z));
  }

  static double applyTo(String scientificName, double confidence, Set<String>? names) {
    if (names == null || !names.contains(scientificName)) return confidence;
    return boost(confidence);
  }
}
