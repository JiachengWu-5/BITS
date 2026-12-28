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

  // Camera, session photos and batch imports open separate views of the
  // same album. Serialize updates and refresh stale views before writing.
  static Future<void> _pending = Future.value();
  static int _revision = 0;
  int _loadedRevision = -1;

  static Future<BatchStore> openFile(File file) async {
    final store = BatchStore._(file);
    await _pending;
    final revision = _revision;
    try {
      store._records.addAll(await store._read());
      store._loadedRevision = revision;
    } catch (_) {
      // A failed read is never a valid empty snapshot. Retry before writing.
    }
    return store;
  }

  Future<List<BatchRecord>> _read() async {
    if (!await _file.exists()) return [];
    return BatchRecord.decodeList(await _file.readAsString());
  }

  Future<void> _update(bool Function(List<BatchRecord>) change) {
    final write = _pending.then((_) async {
      final next = _loadedRevision == _revision
          ? List<BatchRecord>.of(_records)
          : await _read();
      if (change(next)) {
        // Only replace the album after all bytes have reached the temporary file.
        final temp = File('${_file.path}.writing');
        await temp.writeAsString(BatchRecord.encodeList(next), flush: true);
        await temp.rename(_file.path);
        _revision++;
      }
      _records
        ..clear()
        ..addAll(next);
      _loadedRevision = _revision;
    });
    // Propagate errors to the caller without blocking later writes.
    _pending = write.catchError((Object _) {});
    return write;
  }

  Future<void> addAll(Iterable<BatchRecord> records) {
    final items = records.toList();
    return _update((next) {
      next.addAll(items);
      return items.isNotEmpty;
    });
  }

  Future<void> replaceRecord(BatchRecord updated) => _update((next) {
    final idx = next.indexWhere((r) => r.id == updated.id);
    if (idx >= 0) {
      next[idx] = updated;
    } else {
      next.add(updated);
    }
    return true;
  });

  /// Apply an edit to the latest snapshot and never recreate a deleted photo.
  Future<BatchRecord> updateExisting(
    String id,
    BatchRecord Function(BatchRecord current) edit,
  ) async {
    late BatchRecord updated;
    await _update((next) {
      final i = next.indexWhere((r) => r.id == id);
      if (i == -1) throw StateError('The album record is no longer available');
      updated = edit(next[i]);
      if (updated.id != id) throw StateError('Changed record identity');
      next[i] = updated;
      return true;
    });
    return updated;
  }

  /// Reject a stale review if another editor changed the boxes or decision.
  /// Separate edits to the favorite and reject flags are preserved.
  Future<BatchRecord> reviewPhoto(BatchRecord source, PhotoReview decision) =>
      updateExisting(source.id, (current) {
        if (current.kind != BatchMediaKind.photo ||
            current.analyzedAt != source.analyzedAt ||
            current.sourcePath != source.sourcePath ||
            jsonEncode(current.review) != jsonEncode(source.review)) {
          throw StateError('Photo changed during review');
        }
        final updated = current.copyWith(review: decision);
        if (decision.status == PhotoReviewStatus.confirmed &&
            (!updated.photoConfirmed ||
             decision.names.length != current.sourceDetections.length ||
             updated.detections.length != decision.names.nonNulls.length)) {
          throw StateError('A selected species is no longer available');
        }
        return updated;
      });

  /// Removes only the selected IDs, even when another screen added records.
  Future<int> removeByIds(Iterable<String> ids) async {
    final target = ids.toSet();
    if (target.isEmpty) return 0;
    var removed = 0;
    await _update((next) {
      final before = next.length;
      next.removeWhere((r) => target.contains(r.id));
      removed = before - next.length;
      return removed > 0;
    });
    return removed;
  }

  Future<bool> removeById(String id) async => (await removeByIds([id])) > 0;

  Future<void> clear() => _update((next) {
    next.clear();
    return true;
  });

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
            bestConfidence: top.isManual ? 0 : top.confidence,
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
            firstSeen: when.isBefore(existing.firstSeen)
                ? when
                : existing.firstSeen,
            lastSeen: when.isAfter(existing.lastSeen)
                ? when
                : existing.lastSeen,
            count: existing.count + 1,
            bestConfidence:
                !top.isManual && top.confidence > existing.bestConfidence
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
      'region_filter,region_label,region_lat,region_lng,region_species_count,error,'
      'scan,seen_species_time_ms_confidence,heard_species_time_ms_confidence,'
      'video_candidate_source,photo_review,confirmed_species',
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

      buf.writeln(
        [
          esc(r.id),
          esc(r.kind.name),
          esc(r.sourceName),
          esc(top?.scientificName),
          esc(top?.commonNameZh),
          esc(top?.commonNameEn),
          top == null || top.isManual ? '' : top.confidence.toStringAsFixed(4),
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
          esc(r.scan?.name),
          esc(
            r.seen
                .map(
                  (h) =>
                      '${h.scientificName} ${h.seenAtMs} ${h.confidence.toStringAsFixed(4)}',
                )
                .join(' | '),
          ),
          esc(
            r.heard
                .map(
                  (h) =>
                      '${h.scientificName} ${h.heardAtMs} ${h.confidence.toStringAsFixed(4)}',
                )
                .join(' | '),
          ),
          if (r.hasTimedVideoHits)
            top?.seenAtMs != null ? 'visual' : 'audio'
          else
            '',
          r.kind == BatchMediaKind.photo ? r.reviewStatus.name : '',
          if (r.photoConfirmed)
            esc(r.topHits.map((h) => h.scientificName).join(' | '))
          else
            '',
        ].join(','),
      );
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
