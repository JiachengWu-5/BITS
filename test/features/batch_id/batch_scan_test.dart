import 'dart:io';
import 'dart:typed_data';

import 'package:birdnet_live/features/batch_id/batch_audio_windows.dart';
import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/batch_id/batch_scan.dart';
import 'package:birdnet_live/features/batch_id/batch_store.dart';
import 'package:birdnet_live/features/recording/audio_decoder.dart';
import 'package:birdnet_live/features/recording/flac_encoder.dart';
import 'package:birdnet_live/features/recording/wav_writer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  List<int> positions(BatchScan scan, int ms) =>
      scan.audioStarts(samples: ms, rate: 1000, windowSeconds: 3).toList();

  test(
    'all short clips preserve every original window and trailing anchor',
    () {
      for (final mode in BatchScan.values) {
        expect(positions(mode, 1), [0]);
        expect(positions(mode, 3000), [0]);
        expect(positions(mode, 4321), [0, 1000, 1321]);
        expect(positions(mode, 42000), List.generate(40, (i) => i * 1000));
      }
    },
  );

  test(
    'quick scan reaches the end without increasing the 40-window budget',
    () {
      for (final ms in [42001, 61001, 120000, 600000, 86400000]) {
        final starts = positions(BatchScan.quick, ms);
        expect(starts.first, 0);
        expect(starts.last, ms - 3000);
        expect(starts.toSet(), hasLength(40));
        for (var i = 1; i < starts.length; i++) {
          final gap = starts[i] - starts[i - 1];
          expect(gap, greaterThan(0));
          if (ms <= 120000) expect(gap, lessThanOrEqualTo(3000));
        }
      }
    },
  );

  test(
    'detailed scan covers late audio and pages video in bounded batches',
    () {
      final windows = positions(BatchScan.detailed, 600000);
      expect(windows.length, 598);
      expect(windows.last, 597000);
      final pages = BatchScan.detailed.videoPages(600000).toList();
      expect(pages.length, 40);
      expect(pages.every((p) => p.length <= 15), isTrue);
      expect(pages.expand((p) => p), List.generate(600, (i) => i * 1000));
      final quick = BatchScan.quick.videoPages(600000).single;
      expect(quick.length, 15);
      expect(quick.first, 0);
      expect(quick.last, 599999);
      final clip = BatchScan.quick.videoPages(60022, fps: 8).single;
      expect(clip.last, 59897);
      final pagesWithPadding = BatchScan.detailed.videoPages(60022, fps: 8);
      expect(pagesWithPadding.expand((p) => p).last, 59000);
      expect(BatchScan.quick.videoPages(3200).single, [0, 1000, 2000, 3000]);
      expect(BatchScan.detailed.videoPages(0).single, [0]);
    },
  );

  for (final ext in ['wav', 'flac']) {
    test(
      'long $ext range reads match the whole-file decoder at every sample',
      () async {
        final dir = await Directory.systemTemp.createTemp('bits-scan-test-');
        addTearDown(() => dir.delete(recursive: true));
        final path = '${dir.path}/audio.$ext';
        const rate = 8000;
        final samples = Int16List(rate * 53 + 511);
        for (var i = 0; i < samples.length; ++i) {
          samples[i] = (i * 71) % 28000 - 14000;
        }
        if (ext == 'wav') {
          await WavWriter.writePcm16File(
            filePath: path,
            samples: samples,
            sampleRate: rate,
          );
        } else {
          final writer = FlacEncoder(filePath: path, sampleRate: rate);
          await writer.open();
          await writer.writeSamplesPcm16(samples);
          await writer.close();
        }
        const targetRate = 16000;
        final expected = (await AudioDecoder.decodeFile(path))
            .resampleTo(targetRate);
        for (final scan in BatchScan.values) {
          final reader = BatchAudioWindows(
            rate: targetRate,
            windowSeconds: 3,
            scan: scan,
          );
          var count = 0;
          await for (final window in reader.read(path)) {
            final actual = window.samples;
            final reference = expected.readFloat32(
              window.start,
              targetRate * 3,
            );
            for (var i = 0; i < actual.length; i++) {
              if (actual[i] != reference[i]) {
                fail('Mismatch at sample ${window.start + i} for $scan');
              }
            }
            ++count;
          }
          expect(count, scan == BatchScan.quick ? 40 : 52);
        }
      },
    );
  }

  test('a short WAV is zero-padded and yields exactly one window', () async {
    final dir = await Directory.systemTemp.createTemp('bits-short-test-');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/short.wav';
    await WavWriter.writePcm16File(
      filePath: path,
      samples: Int16List.fromList([16384, -16384]),
      sampleRate: 8000,
    );
    const reader = BatchAudioWindows(
      rate: 8000,
      windowSeconds: 3,
      scan: BatchScan.quick,
    );
    final window = await reader.read(path).single;
    expect(window.samples.first, 0.5);
    expect(window.samples[1], -0.5);
    expect(window.samples.last, 0);
    expect(window.samples.length, 24000);
  });

  test(
    'alternate frames and calls do not multiply video life-list entries',
    () async {
      final dir = await Directory.systemTemp.createTemp('batch_candidates');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/records.json');
      final album = await BatchStore.openFile(file);
      final clip = BatchRecord(
        id: 'clip',
        sourcePath: 'file.mp4',
        sourceName: 'file.mp4',
        kind: BatchMediaKind.video,
        analyzedAt: DateTime.utc(2026),
        topHits: const [
          BatchSpeciesHit(
            scientificName: 'First species',
            commonNameEn: 'A',
            commonNameZh: '',
            confidence: 0.31,
            seenAtMs: 1200,
          ),
          BatchSpeciesHit(
            scientificName: 'Other species',
            commonNameEn: 'B',
            commonNameZh: '',
            confidence: 0.28,
            seenAtMs: 7700,
          ),
          BatchSpeciesHit(
            scientificName: 'Off camera',
            commonNameEn: 'C',
            commonNameZh: '',
            confidence: 0.9,
            heardAtMs: 14000,
          ),
        ],
      );
      await album.addAll([clip]);
      expect(
        album.lifeList(threshold: 0.5).single.scientificName,
        'First species',
      );
      expect(album.groupBySpecies(threshold: 0.5).length, 1);
      expect(clip.seen, hasLength(2));
      expect(clip.heard, hasLength(1));
      expect(album.toCsv(), contains('Other species 7700 0.2800'));
      expect(album.toCsv(), contains('Off camera 14000 0.9000,visual'));
      final heardOnly = clip.copyWith(topHits: clip.heard.toList());
      expect(heardOnly.displayHit(0.5)!.scientificName, 'Off camera');
    },
  );

  test(
    'reanalysis keeps a reviewed selection, capture time and culling flags',
    () {
      const chosen = BatchSpeciesHit(
        scientificName: 'User choice',
        commonNameEn: 'Chosen',
        commonNameZh: '',
        confidence: 1,
        isManual: true,
      );
      const suggested = BatchSpeciesHit(
        scientificName: 'Model suggestion',
        commonNameEn: 'Suggestion',
        commonNameZh: '',
        confidence: 0.65,
      );
      final original = BatchRecord(
        id: 'photo',
        sourcePath: 'photo.jpg',
        sourceName: 'photo.jpg',
        kind: BatchMediaKind.photo,
        analyzedAt: DateTime.utc(2026),
        captureTime: DateTime.utc(2025),
        isFavorite: true,
        photoConfirmed: true,
        topHits: const [chosen],
        birdDetected: false,
      );
      final prediction = BatchRecord(
        id: 'photo',
        sourcePath: 'photo.jpg',
        sourceName: 'photo.jpg',
        kind: BatchMediaKind.photo,
        analyzedAt: DateTime.utc(2026, 2),
        regionFilterApplied: true,
        regionLatitude: 45,
        regionLongitude: 18,
        topHits: const [suggested],
        birdDetected: true,
      );
      final result = BatchRecord.fromJson(
        prediction.copyWith(previousReview: original).toJson(),
      );
      expect(result.captureTime, original.captureTime);
      expect(result.analyzedAt, prediction.analyzedAt);
      expect(result.isFavorite, isTrue);
      expect(result.regionLatitude, 45);
      expect(result.photoConfirmed, isTrue);
      expect(result.birdDetected, isFalse);
      expect(result.displayHit(0.5)!.isManual, isTrue);
      expect(
        result.reanalysisHits.single.scientificName,
        suggested.scientificName,
      );
      expect(result.copyWith(isFavorite: false).reanalysisHits, hasLength(1));
      expect(
        result.speciesForGrouping(0.5).single.scientificName,
        chosen.scientificName,
      );
    },
  );

  test(
    'same species in view and in audio has two independent timestamps',
    () async {
      final dir = await Directory.systemTemp.createTemp('bits-evidence-test-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/records.json');
      final store = await BatchStore.openFile(file);
      const heard = BatchSpeciesHit(
        scientificName: 'Example species',
        commonNameEn: 'Example',
        commonNameZh: '',
        confidence: 0.99,
        heardAtMs: 59000,
        className: 'Aves',
      );
      const image = BatchSpeciesHit(
        scientificName: 'Example species',
        commonNameEn: 'Example',
        commonNameZh: '',
        confidence: 0.64,
      );
      final record = BatchRecord(
        id: 'clip',
        sourcePath: 'clip.mp4',
        sourceName: 'clip.mp4',
        kind: BatchMediaKind.video,
        analyzedAt: DateTime.utc(2026),
        scan: BatchScan.detailed,
        birdDetected: true,
        topHits: [image.seenAt(4000), heard],
      );
      await store.addAll([record]);
      final restored = (await BatchStore.openFile(file)).records.single;
      expect(restored.seen.single.seenAtMs, 4000);
      expect(restored.heard.single.heardAtMs, 59000);
      expect(restored.scan, BatchScan.detailed);
      expect(restored.displayHit(0.5)!.confidence, 0.64);
      expect(restored.speciesForGrouping(0.5), hasLength(1));
      expect(restored.bestBirdAudioHit!.confidence, 0.99);
      final updated = restored.copyWith(
        topHits: restored.relabeledHits([image.seenAt(4200)]),
      );
      expect(updated.heard.single.heardAtMs, 59000);
      expect(updated.seen.single.seenAtMs, 4200);
      final csv = store.toCsv();
      expect(csv, contains('Example species 4000 0.6400'));
      expect(csv, contains('Example species 59000 0.9900'));
      final old = BatchRecord.fromJson(
        {
          ...record.toJson(),
          'topHits': [image.toJson()],
        }..remove('scan'),
      );
      expect(old.scan, isNull);
      expect(old.heard, isEmpty);
      expect(old.seen, isEmpty);
      expect(old.displayHit(0.5)!.displayName, 'Example');
    },
  );
}
