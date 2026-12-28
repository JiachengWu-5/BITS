// =============================================================================
// Local photo review — reversible decisions over the original suggestions
// =============================================================================

part of 'batch_record.dart';

/// Skipping a review has no effect on culling, files or automatic grouping.
enum PhotoReviewStatus { pending, confirmed, skipped }

/// The order corresponds to the original boxes, not a model label index.
/// An unchecked box has a null entry and can be brought back on the next edit.
class PhotoReview {
  const PhotoReview(
    this.status, {
    this.names = const [],
    this.additions = const [],
    this.note = '',
  });

  final PhotoReviewStatus status;
  final List<String?> names;
  final List<BatchSpeciesHit> additions;
  final String note;

  Map<String, dynamic> toJson() => {
    'status': status.name,
    if (names.isNotEmpty) 'names': names,
    if (additions.isNotEmpty)
      'additions': additions
          .map((h) => h.toJson()..remove('modelIndex'))
          .toList(),
    if (note.isNotEmpty) 'note': note,
  };

  factory PhotoReview.fromJson(Map<String, dynamic> json) => PhotoReview(
    PhotoReviewStatus.values
            .where((s) => s.name == json['status'])
            .firstOrNull ??
        PhotoReviewStatus.pending,
    names: (json['names'] as List?)?.cast<String?>() ?? const [],
    additions: ((json['additions'] as List?) ?? const [])
        .whereType<Map>()
        .map((h) => BatchSpeciesHit.fromJson(Map<String, dynamic>.from(h)))
        .toList(),
    note: json['note'] as String? ?? '',
  );

  List<BatchDetection> selectedBoxes(List<BatchDetection> boxes) {
    final selected = <BatchDetection>[];
    for (var i = 0; i < names.length && i < boxes.length; i++) {
      if (names[i] == null) continue;
      final box = boxes[i];
      final index = box.hits.indexWhere((h) => h.scientificName == names[i]);
      if (index != -1) selected.add(box.withChoice(index));
    }
    return List.unmodifiable(selected);
  }

  List<BatchSpeciesHit> selectedSpecies(List<BatchDetection> selected) {
    final distinct = <String, BatchSpeciesHit>{};
    for (final h in [
      ...selected.map((d) => d.bestHit).nonNulls,
      ...additions,
    ]) {
      final name = h.scientificName;
      if (name.isEmpty || h.isNonBird) continue;
      final old = distinct[name];
      if (old == null ||
          !h.isManual && (old.isManual || old.confidence < h.confidence)) {
        distinct[name] = h;
      }
    }
    final hits = distinct.values.toList()
      ..sort(
        (a, b) => a.isManual == b.isManual
            ? b.confidence.compareTo(a.confidence)
            : a.isManual
            ? 1
            : -1,
      );
    return List.unmodifiable(hits);
  }
}

/// The editor owns the draft until the observer explicitly commits it.
class PhotoReviewDraft {
  PhotoReviewDraft(this.record) {
    if (record.kind != BatchMediaKind.photo) {
      throw ArgumentError('Expected an album photo');
    }
    final prior = record.review;
    final boxes = record.sourceDetections;
    final resume =
        prior != null &&
        prior.names.length == boxes.length &&
        prior.selectedBoxes(boxes).length == prior.names.nonNulls.length;
    if (resume) {
      names.addAll(prior.names);
    } else {
      names.addAll(boxes.map((b) => b.bestHit?.scientificName));
    }
    if (prior != null && (resume || prior.additions.isNotEmpty)) {
      additions.addAll(prior.additions);
    } else if (record._sessionConfirmed) {
      additions.addAll(
        record.sourceHits.where((h) => !names.contains(h.scientificName)),
      );
    }
  }

  final BatchRecord record;
  final names = <String?>[];
  final additions = <BatchSpeciesHit>[];

  void toggleAddition(BatchSpeciesHit hit) {
    if (hit.isNonBird || hit.scientificName.isEmpty) return;
    final i = additions.indexWhere(
      (h) => h.scientificName == hit.scientificName,
    );
    if (i < 0) {
      additions.add(hit);
    } else {
      additions.removeAt(i);
    }
  }

  PhotoReview decision(PhotoReviewStatus status, String note) => PhotoReview(
    status,
    // Pending and skipped choices remain drafts, excluded from the album.
    names: List.unmodifiable(names),
    additions: List.unmodifiable(additions),
    note: note.trim(),
  );

  bool get canConfirm {
    final review = decision(PhotoReviewStatus.confirmed, '');
    return review
        .selectedSpecies(review.selectedBoxes(record.sourceDetections))
        .isNotEmpty;
  }
}

/// One personal album entry per canonical species, with one count per photo.
/// A favorite is preferred as the cover, then image quality, then recency.
class ConfirmedSpecies {
  ConfirmedSpecies(this.hit);

  final BatchSpeciesHit hit;
  final photos = <BatchRecord>[];
  BatchRecord get cover => photos.first;

  static Map<String, ConfirmedSpecies> index(
    Iterable<BatchRecord> records,
    String Function(String) canonical,
  ) {
    final index = <String, ConfirmedSpecies>{};
    for (final photo in records) {
      if (photo.kind != BatchMediaKind.photo || !photo.photoConfirmed) continue;
      final seen = <String>{};
      for (final h in photo.topHits) {
        final key = canonical(h.scientificName);
        if (key.isEmpty || h.isNonBird || !seen.add(key)) continue;
        index.putIfAbsent(key, () => ConfirmedSpecies(h)).photos.add(photo);
      }
    }
    for (final species in index.values) {
      species.photos.sort((a, b) {
        if (a.isRejected != b.isRejected) return a.isRejected ? 1 : -1;
        if (a.isFavorite != b.isFavorite) return a.isFavorite ? -1 : 1;
        final score = (b.effectiveQualityScore ?? 0).compareTo(
          a.effectiveQualityScore ?? 0,
        );
        return score != 0
            ? score
            : (b.captureTime ?? b.analyzedAt).compareTo(
                a.captureTime ?? a.analyzedAt,
              );
      });
    }
    return index;
  }
}
