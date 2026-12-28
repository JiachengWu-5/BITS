import 'package:birdnet_live/features/batch_id/batch_id_controller.dart';
import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/batch_id/in_session_photo_id_screen.dart';
import 'package:birdnet_live/features/batch_id/osea_image_engine.dart';
import 'package:birdnet_live/features/history/session_path_codec.dart';
import 'package:birdnet_live/features/live/live_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DetectionRecord.photoPath', () {
    test('round-trips non-empty photoPath through JSON', () {
      final ts = DateTime.utc(2026, 12, 25, 10, 30, 0);
      final record = DetectionRecord(
        scientificName: 'Pycnonotus jocosus',
        commonName: 'Red-whiskered Bulbul',
        confidence: 0.94,
        timestamp: ts,
        source: DetectionSource.manual,
        evidence: DetectionEvidence.seen,
        photoPath: '/docs/recordings/sess-1/photos/photo_1.jpg',
      );
      expect(record.hasPhoto, isTrue);

      final json = record.toJson();
      expect(json['photoPath'], '/docs/recordings/sess-1/photos/photo_1.jpg');

      final restored = DetectionRecord.fromJson(json);
      expect(restored.photoPath, '/docs/recordings/sess-1/photos/photo_1.jpg');
      expect(restored.hasPhoto, isTrue);
      expect(restored.evidence, DetectionEvidence.seen);
    });

    test('omits photoPath when null or empty and tolerates legacy JSON', () {
      final ts = DateTime.utc(2026, 12, 25, 10, 30, 0);
      final record = DetectionRecord(
        scientificName: 'Turdus mandarinus',
        commonName: 'Chinese Blackbird',
        confidence: 0.87,
        timestamp: ts,
      );
      expect(record.hasPhoto, isFalse);
      final json = record.toJson();
      expect(json.containsKey('photoPath'), isFalse);

      final legacy = DetectionRecord.fromJson(json);
      expect(legacy.photoPath, isNull);
      expect(legacy.hasPhoto, isFalse);
    });
  });

  group('session_path_codec photoPath portability', () {
    test('Windows photo paths round-trip with native separators', () {
      const docs = r'C:\Field\Documents';
      const file = r'C:\Field\Documents\recordings\session\photos\one.jpg';
      final relative = toPortableAppFilePath(file, documentsPath: docs);
      expect(relative, 'recordings/session/photos/one.jpg');
      expect(resolveAppFilePath(relative, documentsPath: docs), file);
    });

    test('rewrites photoPath to relative on save and resolves on load', () {
      const docs = '/var/mobile/Containers/Data/Application/NEW/Documents';
      final ts = DateTime.utc(2026, 12, 25, 10, 30, 0);
      final session = LiveSession(
        id: 'survey-42',
        type: SessionType.survey,
        startTime: ts,
        settings: const SessionSettings(
          windowDuration: 3,
          confidenceThreshold: 25,
          inferenceRate: 1.0,
          speciesFilterMode: 'off',
        ),
        detections: [
          DetectionRecord(
            scientificName: 'Nycticorax nycticorax',
            commonName: 'Black-crowned Night Heron',
            confidence: 0.91,
            timestamp: ts,
            source: DetectionSource.manual,
            evidence: DetectionEvidence.seen,
            photoPath: '$docs/recordings/survey-42/photos/photo_1.jpg',
          ),
        ],
      );

      final stored = sessionJsonForStorage(session, documentsPath: docs);
      final detList = stored['detections'] as List<dynamic>;
      final detMap = detList.first as Map<String, dynamic>;
      expect(detMap['photoPath'], 'recordings/survey-42/photos/photo_1.jpg');

      final loaded = sessionFromStorageJson(stored, documentsPath: docs);
      expect(
        loaded.detections.first.photoPath,
        '$docs/recordings/survey-42/photos/photo_1.jpg',
      );
    });
  });

  group('InSessionPhotoIdHelper', () {
    test(
      'a checked alternate and manual addition survive the album round trip',
      () {
        const first = BatchSpeciesHit(
          scientificName: 'A',
          commonNameEn: 'A',
          commonNameZh: '',
          confidence: .9,
        );
        const chosen = BatchSpeciesHit(
          scientificName: 'B',
          commonNameEn: 'B',
          commonNameZh: '',
          confidence: .1,
        );
        const manual = InSessionPhotoHit(
          scientificName: 'C',
          commonName: 'C',
          confidence: 1,
          userSpecified: true,
        );
        const box = BatchDetection(
          left: .2,
          top: .2,
          right: .4,
          bottom: .4,
          detectorScore: .9,
          hits: [first, chosen],
          rawHits: [first],
          qualityScore: 82,
        );
        final review = InSessionPhotoIdHelper.confirmedSelection(
          detections: [box, box, box],
          checked: {0, 2},
          choices: {0: 1, 2: 1},
          manual: [manual, manual],
        );
        expect(review.hits.map((h) => h.scientificName), ['B', 'C']);
        expect(box.bestHit, first);
        expect(review.photo.detections, hasLength(2));
        expect(review.photo.detections.first.qualityScore, 82);
        expect(review.photo.detections.first.hits, [chosen, first]);
        expect(review.photo.detections.first.rawHits, [first]);
        final record = BatchIdController.recordFromImageResult(
          review.photo,
          confirmedSpecies: review.species,
          id: '1',
          sourceName: 'p.jpg',
          sourcePath: 'p.jpg',
          analyzedAt: DateTime.utc(2026, 12, 25),
        );
        final stored = BatchRecord.fromJson(
          record.copyWith(isFavorite: true).toJson(),
        );
        expect(stored.isFavorite, isTrue);
        expect(
          stored.speciesForGrouping(.99).map((h) => h.scientificName),
          unorderedEquals(['B', 'C']),
        );
        expect(
          stored.topHits.singleWhere((h) => h.scientificName == 'C').isManual,
          isTrue,
        );
        expect(stored.detections.first.bestHit!.scientificName, 'B');
        expect(stored.detections.first.bestHit!.confidence, .1);
      },
    );

    test('manual-only additions have no fake detector box or threshold', () {
      final review = InSessionPhotoIdHelper.confirmedSelection(
        detections: [],
        checked: {4},
        choices: const {},
        manual: const [
          InSessionPhotoHit(
            scientificName: 'C',
            commonName: 'C',
            confidence: 1,
          ),
        ],
      );
      final record = BatchIdController.recordFromImageResult(
        review.photo,
        confirmedSpecies: review.species,
        id: '2',
        sourceName: 'p.jpg',
        sourcePath: 'p.jpg',
        analyzedAt: DateTime.utc(2026, 12, 25),
      );
      expect(record.detections, isEmpty);
      expect(record.birdDetected, isFalse);
      expect(record.isIdentified(1), isTrue);
      expect(record.displayHit(1)!.scientificName, 'C');
      expect(record.displayHit(1)!.isManual, isTrue);
    });

    test('buildPhotoFileName produces sortable jpg filename', () {
      final stamp = DateTime(2026, 12, 25, 8, 5, 9, 42);
      expect(
        InSessionPhotoIdHelper.buildPhotoFileName(stamp),
        'photo_20261225_080509_042.jpg',
      );
    });

    test('defaultSelectedHits deduplicates by scientific name and sorts', () {
      final result = OseaImageResult(
        detected: true,
        detections: [
          const BatchDetection(
            left: 0.1,
            top: 0.1,
            right: 0.4,
            bottom: 0.5,
            detectorScore: 0.9,
            hits: [
              BatchSpeciesHit(
                scientificName: 'Pycnonotus jocosus',
                commonNameEn: 'Red-whiskered Bulbul',
                commonNameZh: '红耳鹎',
                confidence: 0.62,
              ),
            ],
          ),
          const BatchDetection(
            left: 0.5,
            top: 0.1,
            right: 0.9,
            bottom: 0.6,
            detectorScore: 0.95,
            hits: [
              BatchSpeciesHit(
                scientificName: 'Pycnonotus jocosus',
                commonNameEn: 'Red-whiskered Bulbul',
                commonNameZh: '红耳鹎',
                confidence: 0.94,
              ),
            ],
          ),
          const BatchDetection(
            left: 0.2,
            top: 0.5,
            right: 0.5,
            bottom: 0.9,
            detectorScore: 0.88,
            hits: [
              BatchSpeciesHit(
                scientificName: 'Zosterops simplex',
                commonNameEn: 'Swinhoe\'s White-eye',
                commonNameZh: '暗绿绣眼鸟',
                confidence: 0.82,
              ),
            ],
          ),
        ],
      );

      final hits = InSessionPhotoIdHelper.defaultSelectedHits(result);
      expect(hits.length, 2);
      expect(hits[0].scientificName, 'Pycnonotus jocosus');
      expect(hits[0].confidence, 0.94);
      expect(hits[1].scientificName, 'Zosterops simplex');
      expect(hits[1].confidence, 0.82);

      final above = InSessionPhotoIdHelper.initialReviewSelection(
        result,
        threshold: 0.9,
      );
      expect(above.length, 1);
      expect(above.first.scientificName, 'Pycnonotus jocosus');

      final fallback = InSessionPhotoIdHelper.initialReviewSelection(
        result,
        threshold: 0.99,
      );
      expect(fallback.length, 1);
      expect(fallback.first.scientificName, 'Pycnonotus jocosus');
    });

    test('defaultSelectedHits returns empty list when undetected', () {
      const empty = OseaImageResult(detected: false, detections: []);
      expect(InSessionPhotoIdHelper.defaultSelectedHits(empty), isEmpty);
      expect(
        InSessionPhotoIdHelper.initialReviewSelection(empty, threshold: 0.5),
        isEmpty,
      );
    });
  });
}
