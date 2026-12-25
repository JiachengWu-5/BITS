import 'package:birdnet_live/features/batch_id/batch_culling_helper.dart';
import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/history/services/audio_share_extension.dart';
import 'package:birdnet_live/features/history/services/share_export_config.dart';
import 'package:birdnet_live/features/history/services/share_file_params.dart';
import 'package:flutter_test/flutter_test.dart';

BatchRecord _photo(
  String id,
  String sci,
  DateTime at, {
  required double quality,
  double conf = 0.8,
}) {
  return BatchRecord(
    id: id,
    sourcePath: '/tmp/$id.jpg',
    sourceName: '$id.jpg',
    kind: BatchMediaKind.photo,
    analyzedAt: at,
    captureTime: at,
    qualityScore: quality,
    topHits: [
      BatchSpeciesHit(
        scientificName: sci,
        commonNameEn: sci,
        commonNameZh: sci,
        confidence: conf,
      ),
    ],
  );
}

void main() {
  group('groupBurstPhotos', () {
    test('groups same-species photos within maxGap and recommends highest quality', () {
      final t0 = DateTime(2026, 12, 25, 9, 0, 0);
      final groups = groupBurstPhotos([
        _photo('p1', 'Phylloscopus inornatus', t0, quality: 55.0),
        _photo('p2', 'Phylloscopus inornatus', t0.add(const Duration(seconds: 2)), quality: 88.5),
        _photo('p3', 'Phylloscopus inornatus', t0.add(const Duration(seconds: 4)), quality: 71.0),
        // Different species -> excluded from group.
        _photo('p4', 'Turdus mandarinus', t0.add(const Duration(seconds: 5)), quality: 92.0),
        // Same species but 30 seconds later -> singleton, not a burst.
        _photo('p5', 'Phylloscopus inornatus', t0.add(const Duration(seconds: 35)), quality: 95.0),
      ]);

      expect(groups, hasLength(1));
      expect(groups.first.records, hasLength(3));
      expect(groups.first.recommendedId, 'p2');
    });
  });

  group('Media MIME types and MP3 export config', () {
    test('returns proper MIME types for mp4, mov, png, and mp3', () {
      expect(mimeTypeForSharedPath('/a/rec_labeled.mp4'), 'video/mp4');
      expect(mimeTypeForSharedPath('/a/clip.MOV'), 'video/quicktime');
      expect(mimeTypeForSharedPath('/a/poster.png'), 'image/png');
      expect(mimeTypeForSharedPath('/a/bird.mp3'), 'audio/mpeg');
    });

    test('ShareExportConfig supports mutually exclusive shareAudioAsMp3 option', () {
      const base = ShareExportConfig(
        formats: {'raven'},
        includeAudio: true,
        shareAudioAsWav: true,
      );
      final mp3 = base.withChoices(
        audio: true,
        metadata: false,
        shareAudioAsMp3: true,
      );
      expect(mp3.shareAudioAsMp3, isTrue);
      expect(mp3.shareAudioAsWav, isFalse);
      expect(ShareExportConfig.fromJson(mp3.toJson()).shareAudioAsMp3, isTrue);
      expect(
        sharedAudioExtensionForSource('.flac', shareAudioAsMp3: true),
        '.mp3',
      );
      expect(
        sharedAudioExtensionForSource('.wav', shareAudioAsMp3: true),
        '.mp3',
      );
    });
  });
}
