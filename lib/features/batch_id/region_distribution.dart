// Region species filter backed by OSEA avonet.db (gzipped in assets).
import "dart:convert";
import "dart:io";

import "package:archive/archive.dart";
import "package:flutter/foundation.dart";
import "package:flutter/services.dart" show rootBundle;
import "package:path/path.dart" as p;
import "package:path_provider/path_provider.dart";
import "package:sqflite/sqflite.dart";

/// Named region presets shown on the batch and live-camera screens.
class RegionPreset {
  const RegionPreset({
    required this.id,
    required this.labelZh,
    required this.latitude,
    required this.longitude,
  });

  final String id;
  final String labelZh;
  final double latitude;
  final double longitude;
}

const kRegionPresets = <RegionPreset>[
  RegionPreset(
    id: "hongkong",
    labelZh: "香港",
    latitude: 22.3,
    longitude: 114.2,
  ),
  RegionPreset(
    id: "guangzhou",
    labelZh: "广州",
    latitude: 23.1,
    longitude: 113.3,
  ),
];

/// How the batch / live screens choose a region for the photo filter.
enum RegionFilterMode {
  /// Do not filter — show global classifier ranking.
  off,

  /// Use a named preset (Hong Kong / Guangzhou).
  preset,

  /// Use the coordinates the user typed.
  manual,

  /// Use the app Location and Species Filter setting (GPS or manual).
  followSettings,
}

/// Loads avonet.db (from avonet.db.gz) and returns classifier indices present
/// at a lat/lng, matching OSEA Distribution.queryDatabase.
/// Degrees added around the chosen location for the region species set.
const double regionMarginDeg = 1.0;

class RegionDistribution {
  RegionDistribution();

  Database? _db;
  Future<void>? _opening;

  bool get isReady => _db != null;

  Future<void> ensureOpen() {
    return _opening ??= _open().catchError((Object e, StackTrace st) {
      _opening = null;
      Error.throwWithStackTrace(e, st);
    });
  }

  Future<void> _open() async {
    final support = await getApplicationSupportDirectory();
    final dbPath = p.join(support.path, "osea_models", "avonet.db");
    final file = File(dbPath);
    if (!await file.exists() || await file.length() < 1000) {
      await file.parent.create(recursive: true);
      debugPrint("[RegionDistribution] unpacking avonet.db.gz ...");
      final packed = await rootBundle.load("assets/models/osea/avonet.db.gz");
      final gzBytes = packed.buffer.asUint8List(
        packed.offsetInBytes,
        packed.lengthInBytes,
      );
      final raw = GZipDecoder().decodeBytes(gzBytes, verify: false);
      await file.writeAsBytes(raw, flush: true);
      debugPrint(
        "[RegionDistribution] unpacked " + raw.length.toString() + " bytes to " + dbPath,
      );
    }
    _db = await openDatabase(dbPath, readOnly: true);
  }

  /// Classifier indices (bird_info.json rows) whose range covers [lat]/[lng],
  /// optionally widened by [marginDeg] degrees on every side (the combined
  /// pipeline uses Hong Kong ±1°, 234 species).
  Future<Set<int>> classesAt(
    double lat,
    double lng, {
    double marginDeg = regionMarginDeg,
  }) async {
    await ensureOpen();
    final rows = await _db!.rawQuery(
      """
SELECT m.cls
FROM distributions AS d
LEFT OUTER JOIN places AS p
  ON p.worldid = d.worldid
INNER JOIN sp_cls_map AS m
  ON d.species = m.species
WHERE m.cls IS NOT NULL
  AND p.south <= ?
  AND p.north >= ?
  AND p.east >= ?
  AND p.west <= ?
GROUP BY d.species, m.cls;
""",
      [lat + marginDeg, lat - marginDeg, lng - marginDeg, lng + marginDeg],
    );
    return rows.map((r) => r["cls"]).whereType<int>().toSet();
  }

  /// Scientific names of species whose range covers [lat]/[lng] ± [marginDeg].
  /// Used by sound identification to boost regional species (matched by name).
  Future<Set<String>> scientificNamesAt(
    double lat,
    double lng, {
    double marginDeg = regionMarginDeg,
  }) async {
    final classes = await classesAt(lat, lng, marginDeg: marginDeg);
    if (classes.isEmpty) return <String>{};
    final rows = await _db!.rawQuery("SELECT species, cls FROM sp_cls_map");
    final names = <String>{};
    final classes2 = <int>{};
    for (final r in rows) {
      final cls = r["cls"];
      if (cls is int && classes.contains(cls) && r["species"] is String) {
        names.add(r["species"] as String);
        classes2.add(cls);
      }
    }
    // bird_info.json may use a newer scientific name for the same class.
    try {
      final info = jsonDecode(
        await rootBundle.loadString("assets/models/osea/bird_info.json"),
      ) as List<dynamic>;
      for (final cls in classes2) {
        if (cls >= 0 && cls < info.length) {
          final row = info[cls];
          if (row is List && row.length > 2 && row[2] is String) {
            names.add(row[2] as String);
          }
        }
      }
    } catch (e) {
      debugPrint("[RegionDistribution] bird_info names unavailable: " + e.toString());
    }
    return names;
  }

  Future<void> close() async {
    final pending = _opening;
    if (pending != null) {
      try {
        await pending;
      } catch (_) {}
    }
    await _db?.close();
    _db = null;
    _opening = null;
  }
}
