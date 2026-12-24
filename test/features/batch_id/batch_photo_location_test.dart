import 'package:birdnet_live/features/batch_id/batch_photo_location.dart';
import 'package:birdnet_live/features/batch_id/bundled_places.dart';
import 'package:birdnet_live/features/batch_id/region_distribution.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('resolveBatchPhotoLocation', () {
    test(
      'prefers per-photo, then EXIF, then manual, then allowed run location',
      () {
        expect(
          resolveBatchPhotoLocation(
            regionMode: RegionFilterMode.followSettings,
            overrideLat: 1,
            overrideLng: 2,
            exifLat: 3,
            exifLng: 4,
            runLat: 5,
            runLng: 6,
          )?.sourceLabel,
          '单张指定',
        );
        expect(
          resolveBatchPhotoLocation(
            regionMode: RegionFilterMode.followSettings,
            exifLat: 22.3,
            exifLng: 114.2,
            runLat: 22.5,
            runLng: 114.0,
          )?.sourceLabel,
          '照片GPS',
        );
        expect(
          resolveBatchPhotoLocation(
            regionMode: RegionFilterMode.manual,
            manualLat: 22.4,
            manualLng: 114.1,
            runLat: 22.5,
            runLng: 114.0,
          )?.sourceLabel,
          '手动',
        );
        final run = resolveBatchPhotoLocation(
          regionMode: RegionFilterMode.followSettings,
          runLat: 22.499,
          runLng: 114.0458,
        );
        expect(run?.sourceLabel, '当前位置');
        expect(run?.latitude, 22.499);
      },
    );

    test('declining the query leaves photos without GPS with no location', () {
      expect(
        resolveBatchPhotoLocation(regionMode: RegionFilterMode.followSettings),
        isNull,
      );
      expect(
        resolveBatchPhotoLocation(
          regionMode: RegionFilterMode.off,
          runLat: 22.3,
          runLng: 114.2,
        ),
        isNull,
      );
    });
  });

  group('resolveBatchPriorDateTime', () {
    test('keeps EXIF capture time over the queried phone time', () {
      final exif = DateTime(2026, 3, 2, 8);
      final run = DateTime(2026, 12, 24, 6);
      expect(
        resolveBatchPriorDateTime(
          captureTime: exif,
          captureTimeFromExif: true,
          runTime: run,
        ),
        exif,
      );
    });

    test('uses queried phone time when the photo has no EXIF capture time', () {
      final fileTime = DateTime(2025, 1, 1);
      final run = DateTime(2026, 12, 24, 6);
      expect(
        resolveBatchPriorDateTime(
          captureTime: fileTime,
          captureTimeFromExif: false,
          runTime: run,
        ),
        run,
      );
    });
  });

  test('default prior type stays spatiotemporal', () {
    expect(GeoPriorType.spatiotemporal.name, 'spatiotemporal');
    expect(shouldAskBatchPhoneQuery(RegionFilterMode.followSettings), isTrue);
    expect(shouldAskBatchPhoneQuery(RegionFilterMode.off), isFalse);
  });

  test('bundled places use real coordinates and include Hong Kong sites', () {
    expect(kBundledPlaces.length, greaterThan(80));
    for (final place in kBundledPlaces) {
      expect(place.latitude, inInclusiveRange(-90, 90));
      expect(place.longitude, inInclusiveRange(-180, 180));
      expect(place.nameZh, isNotEmpty);
    }
    final maiPo = kBundledPlaces.firstWhere((p) => p.nameZh == '米埔自然保护区');
    expect(maiPo.latitude, closeTo(22.499, 0.0001));
    expect(maiPo.longitude, closeTo(114.0458, 0.0001));
    expect(searchBundledPlaces('塱原').single.nameZh, '塱原');
    expect(searchBundledPlaces('Mai Po').single.nameEn, 'Mai Po Marshes');
  });
}
