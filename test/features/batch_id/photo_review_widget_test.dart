import 'dart:typed_data';

import 'package:birdnet_live/features/batch_id/batch_id_controller.dart';
import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/batch_id/batch_store.dart';
import 'package:birdnet_live/features/batch_id/candidate_comparison.dart';
import 'package:birdnet_live/features/batch_id/live_camera_screen.dart';
import 'package:birdnet_live/features/batch_id/live_rewind.dart';
import 'package:birdnet_live/features/batch_id/photo_review_library.dart';
import 'package:birdnet_live/features/batch_id/rgb_image_ops.dart';
import 'package:birdnet_live/features/explore/explore_providers.dart';
import 'package:birdnet_live/l10n/app_localizations.dart';
import 'package:birdnet_live/shared/providers/field_guide_provider.dart';
import 'package:birdnet_live/shared/providers/settings_providers.dart';
import 'package:birdnet_live/shared/services/taxonomy_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'review_fixtures.dart';

class _Guide extends FieldGuideNotifier {
  @override
  FieldGuideState build() => const FieldGuideState();
}

class _Store implements BatchStore {
  _Store(this.records);
  @override
  final List<BatchRecord> records;
  bool fail = false;
  @override
  Future<BatchRecord> reviewPhoto(
    BatchRecord record,
    PhotoReview review,
  ) async {
    if (fail) throw StateError('Test write failed');
    final i = records.indexWhere((r) => r.id == record.id);
    return records[i] = records[i].copyWith(review: review);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _taxonomy = TaxonomyService()
  ..loadFromCsv(
    'scientific_name,common_name,common_name_zh-CN,taxon_group,in_model\n'
    'Fringilla coelebs,Chaffinch,苍头燕雀,Aves,1\n'
    'Parus major,Great Tit,大山雀,Aves,1\n'
    'Periparus ater,Coal Tit,煤山雀,Aves,1\n'
    'Rana temporaria,Common Frog,林蛙,Amphibia,1\n',
  );

Widget _app(Widget home, {double scale = 1, String language = 'en'}) =>
    ProviderScope(
      overrides: [
        effectiveSpeciesLocaleProvider.overrideWithValue(language),
        taxonomyServiceProvider.overrideWith((_) async => _taxonomy),
        fieldGuideProvider.overrideWith(_Guide.new),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: Locale(language),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: home,
      ),
    );

BatchIdController _controller(List<BatchRecord> photos) {
  final c = BatchIdController()..store = _Store(photos);
  addTearDown(c.dispose);
  return c;
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder.first);
  await tester.pumpAndSettle();
  await tester.tap(finder.first);
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

Future<void> _size(WidgetTester tester, Size size) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
}

void main() {
  for (final (size, mirror) in [
    (const Size(320, 600), false),
    (const Size(720, 320), true),
  ]) {
    testWidgets(
      'magnifier maps the tapped pixel to the source frame at $size',
      (tester) async {
        await _size(tester, size);
        final frame = RgbBuffer(
          width: 320,
          height: 240,
          bytes: Uint8List(320 * 240 * 3),
        );
        final window = FocusWindow.around(frame, .96, .12);
        final bytes = encodeFocusWindow((frame, window));
        Offset? selection;
        await tester.pumpWidget(
          _app(
            Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () async {
                    selection = await showDialog<Offset>(
                      context: context,
                      builder: (_) => PrecisionPicker(
                        bytes: bytes,
                        window: window,
                        mirror: mirror,
                      ),
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
            scale: 1.65,
            language: 'zh',
          ),
        );
        await _tap(tester, find.text('Open'));
        final rect = tester.getRect(
          find.byKey(const ValueKey('precision-tile')),
        );
        expect(rect.width, rect.height);
        await tester.tapAt(
          rect.topLeft + Offset(rect.width * .25, rect.height * .6),
        );
        await tester.pumpAndSettle();
        expect(selection!.dx, closeTo(window.frameX(mirror ? .75 : .25), 1e-5));
        expect(selection!.dy, closeTo(window.frameY(.6), 1e-5));
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'review corrects one box, drops another, advances and skips without rejecting',
    (tester) async {
      await _size(tester, const Size(390, 820));
      final controller = _controller([photo('next'), photo('now')]);
      await tester.pumpWidget(_app(ReviewLibrary(controller: controller)));
      await tester.pumpAndSettle();
      expect(find.text('Pending · 2'), findsOneWidget);
      await _tap(tester, find.byType(AlbumPhoto));
      expect(find.text('Pending  1 / 2'), findsOneWidget);
      await _tap(tester, find.textContaining('Great Tit ·'));
      await _tap(tester, find.text('Bird 2'));
      await _tap(tester, find.text('Include this bird'));
      await tester.ensureVisible(find.byType(TextField));
      await tester.enterText(find.byType(TextField), 'willow');
      await tester.pumpAndSettle();
      await _tap(tester, find.text('Confirm & next'));
      final saved = controller.store!.records.last;
      expect(saved.detections.single.bestHit, tit);
      expect(saved.review!.note, 'willow');
      expect(find.text('next.jpg'), findsOneWidget);
      await _tap(tester, find.text('Skip'));
      expect(
        controller.store!.records.first.reviewStatus,
        PhotoReviewStatus.skipped,
      );
      expect(controller.store!.records.first.isRejected, isFalse);
      expect(find.text('Pending · 0'), findsOneWidget);
      await _tap(tester, find.text('Confirmed · 1'));
      await tester.enterText(find.byType(TextField), 'WILLOW');
      await tester.pumpAndSettle();
      expect(find.byType(AlbumPhoto), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'other');
      await tester.pumpAndSettle();
      expect(find.byType(AlbumPhoto), findsNothing);
      await _tap(tester, find.text('My species'));
      await _tap(tester, find.text('Great Tit'));
      expect(find.byType(AlbumPhoto), findsOneWidget);
      await _tap(tester, find.byType(AlbumPhoto));
      await _tap(tester, find.text('Return to pending'));
      expect(
        controller.store!.records.last.reviewStatus,
        PhotoReviewStatus.pending,
      );
      expect(controller.store!.records.last.top, finch);
      expect(controller.store!.records.last.review?.note, 'willow');
    },
  );

  testWidgets(
    'manual search excludes other animals and preserves a draft on failed save',
    (tester) async {
      final controller = _controller([photo('blank', hits: [], boxes: [])]);
      final store = controller.store! as _Store;
      await tester.pumpWidget(_app(ReviewLibrary(controller: controller)));
      await tester.pumpAndSettle();
      await _tap(tester, find.byType(AlbumPhoto));
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
      await _tap(tester, find.text('Add Species'));
      final search = find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(search, 'Frog');
      await tester.pumpAndSettle();
      expect(find.text('Common Frog'), findsNothing);
      await tester.enterText(search, 'Coal');
      await tester.pumpAndSettle();
      await _tap(tester, find.text('Coal Tit'));
      expect(find.textContaining('0.0%'), findsNothing);
      store.fail = true;
      await _tap(tester, find.text('Confirm'));
      expect(find.byType(PhotoReviewEditor), findsOneWidget);
      expect(store.records.single.photoConfirmed, isFalse);
      expect(find.text('Coal Tit'), findsOneWidget);
      store.fail = false;
      await _tap(tester, find.text('Confirm'));
      expect(store.records.single.top!.isManual, isTrue);
      expect(store.records.single.top!.scientificName, manual.scientificName);
    },
  );

  testWidgets(
    'canceling an edit keeps the original decision and the original note',
    (tester) async {
      final controller = _controller([photo('draft')]);
      await tester.pumpWidget(_app(ReviewLibrary(controller: controller)));
      await tester.pumpAndSettle();
      await _tap(tester, find.byType(AlbumPhoto));
      await _tap(tester, find.text('Include this bird'));
      await tester.pageBack();
      await tester.pumpAndSettle();
      await _tap(tester, find.text('Cancel'));
      expect(find.byType(PhotoReviewEditor), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await _tap(tester, find.text('Discard'));
      expect(find.byType(PhotoReviewEditor), findsNothing);
      expect(controller.store!.records.single.review, isNull);
    },
  );
  testWidgets(
    'comparison prefers another file, skips rejects and missing files, and returns a choice',
    (tester) async {
      // Use bundled fixtures so file-backed decodes can finish asynchronously
      // on Windows without holding an exclusive handle during test teardown.
      const dir = 'assets/images/home_icons';
      const source = '$dir/1_live.png';
      const reference = '$dir/2_live_camera.png';
      const excluded = '$dir/3_file_analysis.png';
      final photos = [
        photo(
          'dup',
          path: source,
          hits: [finch],
          session: true,
        ).copyWith(isFavorite: true),
        photo(
          'missing',
          path: '$dir/lost',
          hits: [finch],
          session: true,
        ).copyWith(isFavorite: true),
        photo('good', path: reference, hits: [finch], session: true),
        photo(
          'rejected',
          path: excluded,
          hits: [tit],
          session: true,
        ).copyWith(isRejected: true),
        photo('pending', path: excluded, hits: [tit]),
      ];
      int? choice;
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  choice = await CandidateComparison(
                    subject: AlbumPhoto(path: source),
                    candidates: const [finch, tit],
                    allowChoice: true,
                    photos: photos,
                    sourcePath: source,
                  ).open(context);
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await _tap(tester, find.text('Open'));
      for (var pass = 0; pass < 10; pass++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();
        if (find.byType(AlbumPhoto).evaluate().length == 2) break;
      }
      final images = tester
          .widgetList<AlbumPhoto>(find.byType(AlbumPhoto))
          .toList();
      expect(images.map((w) => w.path), [source, reference]);
      expect(images.last.box?.bestHit, finch);
      await _tap(tester, find.text('Great Tit'));
      expect(find.byType(AlbumPhoto), findsOneWidget);
      await _tap(tester, find.text('Confirm'));
      expect(choice, 1);
    },
  );

  test(
    'a Chinese camera name survives a taxonomy with only an English label',
    () {
      final taxonomy = TaxonomyService()
        ..loadFromCsv(
          'scientific_name,common_name,taxon_group\nParus major,Great Tit,Aves\n',
        );
      expect(reviewSpeciesName(taxonomy, 'zh-CN')(tit), tit.commonNameZh);
      expect(reviewSpeciesName(taxonomy, 'en')(tit), tit.commonNameEn);
    },
  );

  testWidgets(
    'scrolling long candidate lists keeps the frame and action in reach',
    (tester) async {
      await _size(tester, const Size(360, 685));
      const target = ValueKey('target-photo');
      await tester.pumpWidget(
        _app(
          CandidateComparison(
            subject: const SizedBox(key: target),
            candidates: List.generate(14, (i) => i.isEven ? finch : tit),
            photos: const [],
            allowChoice: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final rect = tester.getRect(find.byKey(target));
      await tester.drag(find.byType(ListView), const Offset(0, -1000));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byKey(target)), rect);
      expect(find.text('14'), findsOneWidget);
      expect(find.text('Confirm').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (size, language, scale) in [
    (const Size(320, 600), 'de', 1.7),
    (const Size(640, 320), 'zh', 1.5),
    (const Size(592, 320), 'es', 1.0),
    (const Size(900, 750), 'fr', 1.0),
  ]) {
    testWidgets('gallery and editor adapt to $size with $language labels', (
      tester,
    ) async {
      await _size(tester, size);
      final controller = _controller([
        photo('album', hits: [finch], session: true),
      ]);
      await tester.pumpWidget(
        _app(
          ReviewLibrary(controller: controller, startInAlbum: true),
          scale: scale,
          language: language,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await _tap(tester, find.byType(AlbumPhoto));
      await _tap(tester, find.byType(AlbumPhoto));
      expect(find.byType(PhotoReviewEditor), findsOneWidget);
      if (language == 'zh') {
        expect(find.text('已确认'), findsOneWidget);
      }
      final l = AppLocalizations.of(
        tester.element(find.byType(PhotoReviewEditor)),
      )!;
      await _tap(tester, find.text(l.reviewCompare));
      expect(find.byType(CandidateComparison), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
