import 'batch_record.dart';

/// A cluster of sequential burst photos of the same species.
class BurstGroup {
  const BurstGroup({
    required this.speciesKey,
    required this.displayName,
    required this.records,
    required this.recommendedId,
  });

  final String speciesKey;
  final String displayName;
  final List<BatchRecord> records;

  /// ID of the highest-quality (or highest-confidence tie-break) shot in this
  /// burst group.
  final String recommendedId;
}

/// Groups same-species photo records captured within [maxGap] of the previous
/// photo in the group. Records without `captureTime` fall back to `analyzedAt`.
///
/// Only groups with at least 2 photos are returned as burst groups.
List<BurstGroup> groupBurstPhotos(
  List<BatchRecord> records, {
  Duration maxGap = const Duration(seconds: 5),
}) {
  final photos = records
      .where((r) => r.kind == BatchMediaKind.photo && r.topHits.isNotEmpty)
      .toList()
    ..sort((a, b) {
      final ta = a.captureTime ?? a.analyzedAt;
      final tb = b.captureTime ?? b.analyzedAt;
      return ta.compareTo(tb);
    });

  final groups = <BurstGroup>[];
  var current = <BatchRecord>[];
  String? currentSpecies;

  void flush() {
    if (current.length < 2 || currentSpecies == null) {
      current = <BatchRecord>[];
      currentSpecies = null;
      return;
    }
    var best = current.first;
    for (final r in current.skip(1)) {
      final bestScore = best.effectiveQualityScore ?? 0.0;
      final score = r.effectiveQualityScore ?? 0.0;
      if (score > bestScore + 1e-6 ||
          ((score - bestScore).abs() <= 1e-6 &&
              (r.topHits.first.confidence > best.topHits.first.confidence))) {
        best = r;
      }
    }
    groups.add(
      BurstGroup(
        speciesKey: currentSpecies!,
        displayName: best.topHits.first.displayName,
        records: List<BatchRecord>.unmodifiable(current),
        recommendedId: best.id,
      ),
    );
    current = <BatchRecord>[];
    currentSpecies = null;
  }

  for (final r in photos) {
    final sci = r.topHits.first.scientificName;
    final t = r.captureTime ?? r.analyzedAt;
    if (current.isEmpty) {
      current.add(r);
      currentSpecies = sci;
      continue;
    }
    final prevT = current.last.captureTime ?? current.last.analyzedAt;
    final gap = t.difference(prevT).abs();
    if (sci == currentSpecies && gap <= maxGap) {
      current.add(r);
    } else {
      flush();
      current.add(r);
      currentSpecies = sci;
    }
  }
  flush();

  return groups;
}
