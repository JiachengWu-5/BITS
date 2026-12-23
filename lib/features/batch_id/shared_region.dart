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
import 'package:shared_preferences/shared_preferences.dart';

import 'region_distribution.dart';

class RegionSetting {
  const RegionSetting({
    this.mode = RegionFilterMode.off,
    this.presetId = 'hongkong',
    this.manualLat,
    this.manualLng,
  });

  final RegionFilterMode mode;
  final String presetId;
  final double? manualLat;
  final double? manualLng;

  static const modeKey = 'batch_id_region_mode';
  static const presetKey = 'batch_id_region_preset';
  static const latKey = 'batch_id_region_lat';
  static const lngKey = 'batch_id_region_lng';

  /// Default when nothing is saved: off (no region), so the user picks one.
  static Future<RegionSetting> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final mode = prefs.getString(modeKey);
      return RegionSetting(
        mode: mode == null
            ? RegionFilterMode.off
            : RegionFilterMode.values.firstWhere(
                (e) => e.name == mode,
                orElse: () => RegionFilterMode.off,
              ),
        presetId: prefs.getString(presetKey) ?? 'hongkong',
        manualLat: prefs.getDouble(latKey),
        manualLng: prefs.getDouble(lngKey),
      );
    } catch (_) {
      return const RegionSetting();
    }
  }

  Future<void> save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(modeKey, mode.name);
      await prefs.setString(presetKey, presetId);
      if (manualLat != null) await prefs.setDouble(latKey, manualLat!);
      if (manualLng != null) await prefs.setDouble(lngKey, manualLng!);
    } catch (_) {}
  }

  RegionSetting copyWith({
    RegionFilterMode? mode,
    String? presetId,
    double? manualLat,
    double? manualLng,
  }) =>
      RegionSetting(
        mode: mode ?? this.mode,
        presetId: presetId ?? this.presetId,
        manualLat: manualLat ?? this.manualLat,
        manualLng: manualLng ?? this.manualLng,
      );

  /// Short Chinese label, e.g. "地区：香港".
  String get labelZh {
    switch (mode) {
      case RegionFilterMode.off:
        return '地区筛选：关';
      case RegionFilterMode.preset:
        final p = kRegionPresets.firstWhere(
          (e) => e.id == presetId,
          orElse: () => kRegionPresets.first,
        );
        return '地区：' + p.labelZh;
      case RegionFilterMode.manual:
        if (manualLat == null || manualLng == null) return '地区：手动（未设坐标）';
        return '地区：手动 ' +
            manualLat!.toStringAsFixed(2) +
            ', ' +
            manualLng!.toStringAsFixed(2);
      case RegionFilterMode.followSettings:
        return '地区：跟随设置';
    }
  }

  /// Location chosen by this setting, without photo EXIF.
  ///
  /// followSettings mirrors the batch photo logic: the manual coordinates of
  /// the app Location setting when GPS is off; otherwise nothing (no GPS fix
  /// is requested here).
  Future<({double lat, double lng, String label})?> resolveLocation() async {
    if (mode == RegionFilterMode.off) return null;
    if (mode == RegionFilterMode.preset) {
      final p = kRegionPresets.firstWhere(
        (e) => e.id == presetId,
        orElse: () => kRegionPresets.first,
      );
      return (lat: p.latitude, lng: p.longitude, label: p.labelZh);
    }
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

  static final RegionDistribution _db = RegionDistribution();
  static String? _cacheKey;
  static Set<String>? _cacheNames;

  /// Names for the saved shared region, or null when the region is off or
  /// cannot be resolved.
  static Future<Set<String>?> loadForSavedRegion() async {
    try {
      final setting = await RegionSetting.load();
      final loc = await setting.resolveLocation();
      if (loc == null) return null;
      final key = loc.lat.toString() + ',' + loc.lng.toString();
      if (_cacheKey == key && _cacheNames != null) return _cacheNames;
      final base = await _db.scientificNamesAt(loc.lat, loc.lng);
      final names = await _expandAliases(base);
      if (names.isEmpty) return null;
      _cacheKey = key;
      _cacheNames = names;
      debugPrint(
        '[RegionSoundPrior] ' + loc.label + ' (' + key + '): ' +
            names.length.toString() + ' species boosted',
      );
      return names;
    } catch (e) {
      debugPrint('[RegionSoundPrior] unavailable: ' + e.toString());
      return null;
    }
  }

  static Map<String, Set<String>>? _aliasGroups;

  /// Adds taxonomy synonyms in both directions, because the OSEA distribution
  /// names and the BirdNET audio labels sometimes use different names for the
  /// same species (e.g. Garrulax / Pterorhinus perspicillatus).
  static Future<Set<String>> _expandAliases(Set<String> base) async {
    try {
      if (_aliasGroups == null) {
        final csv = await rootBundle.loadString(
          AppConstants.modelAssetsDir + '/taxonomy.csv',
        );
        _aliasGroups = await compute(_parseAliasGroupsCsv, csv);
      }
      final out = <String>{...base};
      for (final n in base) {
        final g = _aliasGroups![n];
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
