import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'batch_record.dart';

/// Persistent JSON store for batch identification records + CSV/life-list helpers.
class BatchStore {
  BatchStore._(this._file);

  final File _file;
  final List<BatchRecord> _records = [];

  /// Confidence threshold used for CSV export (set by the UI).
  double threshold = 0.5;

  List<BatchRecord> get records => List.unmodifiable(_records);

  static Future<BatchStore> open() async {
    final dir = await getApplicationDocumentsDirectory();
    return openFile(File('${dir.path}/batch_id_records.json'));
  }

  /// Opens a [BatchStore] backed by an explicit [file] (used by tests).
  static Future<BatchStore> openFile(File file) async {
    final store = BatchStore._(file);
    if (await file.exists()) {
      try {
        store._records.addAll(BatchRecord.decodeList(await file.readAsString()));
      } catch (_) {}
    }
    return store;
  }

  Future<void> _persist() async {
    await _file.writeAsString(BatchRecord.encodeList(_records));
  }

  Future<void> addAll(Iterable<BatchRecord> records) async {
    _records.addAll(records);
    await _persist();
  }

  Future<void> replaceRecord(BatchRecord updated) async {
    final idx = _records.indexWhere((r) => r.id == updated.id);
    if (idx >= 0) {
      _records[idx] = updated;
    } else {
      _records.add(updated);
    }
    await _persist();
  }

  /// Removes every record whose [BatchRecord.id] is in [ids] and persists if
  /// anything changed. Returns the number of removed records.
  Future<int> removeByIds(Iterable<String> ids) async {
    final target = ids.toSet();
    if (target.isEmpty) return 0;
    final before = _records.length;
    _records.removeWhere((r) => target.contains(r.id));
    final removed = before - _records.length;
    if (removed > 0) {
      await _persist();
    }
    return removed;
  }

  /// Removes a single record by [id]. Returns `true` if a record was removed.
  Future<bool> removeById(String id) async => (await removeByIds([id])) > 0;

  Future<void> clear() async {
    _records.clear();
    await _persist();
  }

  /// Species groups at [threshold]; 未识别 records are excluded.
  /// A photo with several confident birds appears under each species.
  Map<String, List<BatchRecord>> groupBySpecies({double threshold = 0}) {
    final map = <String, List<BatchRecord>>{};
    for (final r in _records) {
      for (final h in r.speciesForGrouping(threshold)) {
        map.putIfAbsent(h.scientificName, () => []).add(r);
      }
    }
    return map;
  }

  /// Records in the 未识别 bucket at [threshold].
  List<BatchRecord> unidentified(double threshold) =>
      _records.where((r) => !r.isIdentified(threshold)).toList();

  Map<String, List<BatchRecord>> groupByDate() {
    final map = <String, List<BatchRecord>>{};
    for (final r in _records) {
      final key = r.dateKey ?? 'unknown';
      map.putIfAbsent(key, () => []).add(r);
    }
    return map;
  }

  Map<String, List<BatchRecord>> groupByLocation() {
    final map = <String, List<BatchRecord>>{};
    for (final r in _records) {
      final key = r.locationKey ?? 'unknown';
      map.putIfAbsent(key, () => []).add(r);
    }
    return map;
  }

  List<LifeListEntry> lifeList({double threshold = 0}) {
    final map = <String, LifeListEntry>{};
    for (final r in _records) {
      final when = r.captureTime ?? r.analyzedAt;
      for (final top in r.speciesForGrouping(threshold)) {
        final existing = map[top.scientificName];
        if (existing == null) {
          map[top.scientificName] = LifeListEntry(
            scientificName: top.scientificName,
            commonNameZh: top.commonNameZh,
            commonNameEn: top.commonNameEn,
            firstSeen: when,
            lastSeen: when,
            count: 1,
            bestConfidence: top.confidence,
          );
        } else {
          map[top.scientificName] = LifeListEntry(
            scientificName: existing.scientificName,
            commonNameZh: existing.commonNameZh.isNotEmpty
                ? existing.commonNameZh
                : top.commonNameZh,
            commonNameEn: existing.commonNameEn.isNotEmpty
                ? existing.commonNameEn
                : top.commonNameEn,
            firstSeen:
                when.isBefore(existing.firstSeen) ? when : existing.firstSeen,
            lastSeen: when.isAfter(existing.lastSeen) ? when : existing.lastSeen,
            count: existing.count + 1,
            bestConfidence: top.confidence > existing.bestConfidence
                ? top.confidence
                : existing.bestConfidence,
          );
        }
      }
    }
    final list = map.values.toList()
      ..sort((a, b) => b.count.compareTo(a.count));
    return list;
  }

  String toCsv({double threshold = 0}) {
    final buf = StringBuffer();
    buf.writeln(
      'id,kind,source_name,scientific_name,common_name_zh,common_name_en,'
      'confidence,status,unidentified_reason,boxes,detector_score,'
      'capture_time,analyzed_at,latitude,longitude,'
      'region_filter,region_label,region_lat,region_lng,region_species_count,error',
    );
    for (final r in _records) {
      final identified = r.isIdentified(threshold);
      final top = r.displayHit(threshold);
      final reason = r.unidentifiedReason(threshold);
      final boxes = r.detections
          .map((d) =>
              '${d.boxString} ${d.bestHit?.commonNameZh ?? ''} ${d.confidence.toStringAsFixed(3)}')
          .join(' | ');
      String esc(String? s) {
        final v = s ?? '';
        if (v.contains(',') || v.contains('"') || v.contains('\n')) {
          return '"' + v.replaceAll('"', '""') + '"';
        }
        return v;
      }

      buf.writeln([
        esc(r.id),
        esc(r.kind.name),
        esc(r.sourceName),
        esc(top?.scientificName),
        esc(top?.commonNameZh),
        esc(top?.commonNameEn),
        top?.confidence.toStringAsFixed(4) ?? '',
        identified ? '已识别' : '未识别',
        esc(reason?.labelZh),
        esc(boxes),
        r.detectorScore?.toStringAsFixed(4) ?? '',
        esc(r.captureTime?.toIso8601String()),
        esc(r.analyzedAt.toIso8601String()),
        r.latitude?.toString() ?? '',
        r.longitude?.toString() ?? '',
        r.regionFilterApplied ? 'on' : 'off',
        esc(r.regionLabel),
        r.regionLatitude?.toString() ?? '',
        r.regionLongitude?.toString() ?? '',
        r.regionSpeciesCount?.toString() ?? '',
        esc(r.error),
      ].join(','));
    }
    return buf.toString();
  }

  Future<File> exportCsvFile() async {
    final dir = await getTemporaryDirectory();
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final file = File('${dir.path}/batch_id_export_' + stamp.toString() + '.csv');
    await file.writeAsString(toCsv(threshold: threshold), encoding: utf8);
    return file;
  }
}
