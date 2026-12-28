import 'dart:convert';
import 'dart:io';

import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/batch_id/batch_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'review_fixtures.dart';

void main() {
  test(
    'review cues include a weaker second bird but never hide detections',
    () {
      final record = photo('flock', boxes: [first, first.withChoice(1)]);
      expect(record.hasUncertainPhotoCandidate(.5), isTrue);
      expect(record.hasUncertainPhotoCandidate(tit.confidence), isFalse);
      expect(record.speciesForGrouping(.5), [finch, tit]);
      expect(
        record.copyWith(review: accept(record)).hasUncertainPhotoCandidate(.5),
        isFalse,
      );
      expect(
        photo('legacy', boxes: [], hits: [tit]).hasUncertainPhotoCandidate(.5),
        isTrue,
      );
      expect(
        photo(
          'a',
          hits: [tit],
          kind: BatchMediaKind.audio,
        ).hasUncertainPhotoCandidate(.5),
        isFalse,
      );
      expect(
        photo('blank', boxes: [], hits: []).hasUncertainPhotoCandidate(.5),
        isFalse,
      );
    },
  );

  test(
    'old records retain the exact suggestions and JSON when never reviewed',
    () {
      final r = photo('old');
      final json = r.toJson();
      expect(json, isNot(contains('photoReview')));
      final copy = BatchRecord.fromJson(json);
      expect(copy.reviewStatus, PhotoReviewStatus.pending);
      expect(copy.toJson(), json);
      expect(copy.detections, hasLength(2));
      expect(copy.photoConfirmed, isFalse);
      expect(PhotoReviewDraft(copy).names, [
        finch.scientificName,
        finch.scientificName,
      ]);
      expect(
        () => PhotoReviewDraft(photo('audio', kind: BatchMediaKind.audio)),
        throwsArgumentError,
      );
    },
  );

  test(
    'each box can be corrected or excluded without mutating model output',
    () {
      final r = photo('two');
      final draft = PhotoReviewDraft(r);
      draft.names[0] = tit.scientificName;
      draft.names[1] = null;
      draft.toggleAddition(manual);
      draft.toggleAddition(animal);
      expect(draft.additions, [manual]);
      final selected = draft.decision(
        PhotoReviewStatus.confirmed,
        '  under a willow  ',
      );
      draft.names[0] = null;
      draft.toggleAddition(manual);
      expect(draft.canConfirm, isFalse);
      final reviewed = r.copyWith(review: selected);
      expect(reviewed.photoConfirmed, isTrue);
      expect(reviewed.detections.single.hits, [tit, finch]);
      expect(reviewed.detections.single.qualityScore, 75);
      expect(reviewed.detections.single.rawHits, [tit, finch]);
      expect(reviewed.speciesForGrouping(1), [tit, manual]);
      expect(reviewed.top, tit);
      expect(reviewed.review?.note, 'under a willow');
      expect(reviewed.sourceDetections, [first, second]);
      expect(r.top, finch);
      final saved = BatchRecord.decodeList(BatchRecord.encodeList([reviewed]))
          .single;
      expect(saved.toJson(), reviewed.toJson());
      expect(saved.topHits.last.isManual, isTrue);
      expect(saved.topHits.last.confidence, 0);
      expect(saved.detections.single.bestHit?.confidence, tit.confidence);
      expect(PhotoReviewDraft(saved).names, [tit.scientificName, null]);
      expect(
        saved.sourceDetections.first.bestHit?.scientificName,
        finch.scientificName,
      );
    },
  );

  test('a postponed choice is a draft and can be resumed without changing grouping', () {
    final r = photo('later');
    final draft = PhotoReviewDraft(r);
    draft.names[0] = tit.scientificName;
    draft.names[1] = null;
    draft.toggleAddition(manual);
    for (final state in [
      PhotoReviewStatus.pending,
      PhotoReviewStatus.skipped,
    ]) {
      final postponed = r.copyWith(review: draft.decision(state, 'wait'));
      expect(postponed.photoConfirmed, isFalse);
      expect(postponed.isRejected, isFalse);
      expect(postponed.speciesForGrouping(0), r.speciesForGrouping(0));
      expect(ConfirmedSpecies.index([postponed], (s) => s), isEmpty);
      expect(PhotoReviewDraft(postponed).names, draft.names);
      expect(PhotoReviewDraft(postponed).additions, [manual]);
      final rerun = photo(
        'later',
        boxes: [second, first],
      ).copyWith(previousReview: postponed);
      expect(PhotoReviewDraft(rerun).names, [
        finch.scientificName,
        finch.scientificName,
      ]);
      expect(PhotoReviewDraft(rerun).additions, [manual]);
      expect(rerun.review?.note, 'wait');
    }
  });

  test('manual-only record and session choice keep a score-free result', () {
    final source = photo('blank', boxes: [], hits: []);
    final draft = PhotoReviewDraft(source);
    expect(draft.canConfirm, isFalse);
    draft.toggleAddition(manual);
    expect(draft.canConfirm, isTrue);
    final saved = source.copyWith(
      review: draft.decision(PhotoReviewStatus.confirmed, ''),
    );
    expect(saved.isIdentified(1), isTrue);
    expect(saved.displayHit(1)?.isManual, isTrue);
    expect(saved.detections, isEmpty);
    final session = photo('survey', session: true, hits: [finch, manual]);
    expect(session.reviewStatus, PhotoReviewStatus.confirmed);
    expect(PhotoReviewDraft(session).additions, [manual]);
    final pending = session.copyWith(
      review: PhotoReviewDraft(session)
          .decision(PhotoReviewStatus.pending, 'check'),
    );
    expect(pending.photoConfirmed, isFalse);
    expect(session.photoConfirmed, isTrue);
    expect(pending.sourceHits, session.topHits);
    expect(pending.toJson()['photoConfirmed'], isTrue);
  });

  test(
    'two boxes and a manual synonym add one photo to the canonical species',
    () {
      const old = BatchSpeciesHit(
        scientificName: 'Old name',
        commonNameEn: 'Old',
        commonNameZh: '',
        confidence: 0,
        isManual: true,
      );
      final base = photo('one');
      final draft = PhotoReviewDraft(base)..toggleAddition(old);
      final r = base.copyWith(
        review: draft.decision(PhotoReviewStatus.confirmed, ''),
      );
      expect(r.detections, hasLength(2));
      expect(r.topHits, [finch, old]);
      final secondPhoto = photo(
        'best',
        hits: [finch],
        session: true,
      ).copyWith(qualityScore: 95);
      final favorite = photo(
        'star',
        hits: [finch],
        session: true,
      ).copyWith(isFavorite: true);
      final rejected = photo(
        'reject',
        hits: [finch],
        session: true,
      ).copyWith(isRejected: true, qualityScore: 99);
      final map = ConfirmedSpecies.index([
        r,
        photo('pending'),
        photo('sound', kind: BatchMediaKind.audio),
        secondPhoto,
        rejected,
        favorite,
      ], (s) => s == old.scientificName ? finch.scientificName : s);
      expect(map.keys, [finch.scientificName]);
      expect(map.values.single.photos, [favorite, secondPhoto, r, rejected]);
      expect(map.values.single.cover, favorite);
    },
  );

  test(
    'location reanalysis preserves a confirmed correction and alternate list',
    () {
      final source = photo('a');
      final draft = PhotoReviewDraft(source);
      draft.names[0] = tit.scientificName;
      draft.names[1] = null;
      final old = source.copyWith(
        review: draft.decision(PhotoReviewStatus.confirmed, 'willow'),
        isFavorite: true,
      );
      final fresh = photo('a', boxes: [], hits: [finch], day: 20);
      final saved = fresh.copyWith(previousReview: old);
      expect(saved.topHits, [tit]);
      expect(saved.detections.single.hits, [tit, finch]);
      expect(saved.reanalysisHits, [finch]);
      expect(saved.captureTime, old.captureTime);
      expect(saved.analyzedAt, fresh.analyzedAt);
      expect(saved.review?.note, 'willow');
      expect(saved.isFavorite, isTrue);
      expect(saved.copyWith(isFavorite: false).sourceDetections, [
        first,
        second,
      ]);
    },
  );

  test('label indices are not copied to new decisions', () {
    const legacy = BatchSpeciesHit(
      scientificName: 'Parus major',
      commonNameEn: 'Great Tit',
      commonNameZh: '',
      confidence: .45,
      modelIndex: 17,
    );
    const review = PhotoReview(
      PhotoReviewStatus.confirmed,
      additions: [legacy],
    );
    expect(jsonEncode(review), isNot(contains('modelIndex')));
    expect(legacy.toJson()['modelIndex'], 17);
  });

  group('local store', () {
    late Directory tmp;
    late File file;
    late BatchStore store;
    late BatchRecord r;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('bird_review_');
      file = File('${tmp.path}/photo.json');
      store = await BatchStore.openFile(file);
      r = photo('wren');
      await store.addAll([r]);
    });
    tearDown(() => tmp.delete(recursive: true));

    test(
      'reopening preserves original photo bytes, private note and CSV columns',
      () async {
        final image = File('${tmp.path}/bird.jpg');
        await image.writeAsBytes([3, 2, 1]);
        final src = photo('none', hits: [], boxes: [], path: image.path);
        await store.addAll([src]);
        final draft = PhotoReviewDraft(src)..toggleAddition(manual);
        await store.reviewPhoto(
          src,
          draft.decision(PhotoReviewStatus.confirmed, 'private spot'),
        );
        final reopened = await BatchStore.openFile(file);
        expect(reopened.records.last.review?.note, 'private spot');
        expect(await image.readAsBytes(), [3, 2, 1]);
        final csv = reopened.toCsv(threshold: .99);
        expect(csv, contains('photo_review,confirmed_species'));
        expect(csv, contains('confirmed'));
        expect(csv, contains(manual.scientificName));
        expect(csv, isNot(contains('private spot')));
        expect(
          csv.split('\n').where((line) => line.contains('none.jpg')).single,
          isNot(contains('0.0000')),
        );
      },
    );

    test('concurrent culling edits survive, stale edits and deleted photos stay out', () async {
      final other = await BatchStore.openFile(file);
      await other.updateExisting(r.id, (r) => r.copyWith(isFavorite: true));
      final accepted = await store.reviewPhoto(r, accept(r));
      expect(accepted.isFavorite, isTrue);
      await expectLater(
        other.reviewPhoto(r, const PhotoReview(PhotoReviewStatus.skipped)),
        throwsStateError,
      );
      final saved = (await BatchStore.openFile(file)).records.single;
      expect(saved.photoConfirmed, isTrue);
      await other.removeById(r.id);
      await expectLater(
        store.reviewPhoto(accepted, accept(accepted)),
        throwsStateError,
      );
      expect((await BatchStore.openFile(file)).records, isEmpty);
    });

    test(
      'rejects empty or invalid confirmations without changing data',
      () async {
        final original = await file.readAsString();
        for (final selection in [
          const PhotoReview(PhotoReviewStatus.confirmed),
          const PhotoReview(PhotoReviewStatus.confirmed, names: [null, null]),
          const PhotoReview(
            PhotoReviewStatus.confirmed,
            names: ['Nonexistent', null],
            additions: [manual],
          ),
          PhotoReview(
            PhotoReviewStatus.confirmed,
            names: [finch.scientificName],
          ),
        ]) {
          await expectLater(store.reviewPhoto(r, selection), throwsStateError);
          expect(await file.readAsString(), original);
        }
      },
    );
  });
}
