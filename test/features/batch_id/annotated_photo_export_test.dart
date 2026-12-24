import 'dart:io';
import 'dart:ui' as ui;

import 'package:birdnet_live/features/batch_id/annotated_photo_export.dart';
import 'package:birdnet_live/features/batch_id/batch_id_screen.dart';
import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/batch_id/detection_box_painter.dart';
import 'package:birdnet_live/shared/providers/app_providers.dart';
import 'package:birdnet_live/shared/providers/detection_label_style_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

BatchDetection _box({
  double left = 0.15,
  double top = 0.20,
  double right = 0.70,
  double bottom = 0.75,
  String zh = '白头鹎',
  double conf = 0.86,
}) {
  return BatchDetection(
    left: left,
    top: top,
    right: right,
    bottom: bottom,
    detectorScore: 0.91,
    hits: [
      BatchSpeciesHit(
        scientificName: 'Pycnonotus sinensis',
        commonNameEn: 'Light-vented Bulbul',
        commonNameZh: zh,
        confidence: conf,
      ),
    ],
  );
}

Uint8List _solidJpeg({int width = 320, int height = 240, int? orientation}) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: img.ColorRgb8(40, 90, 140));
  if (orientation != null) {
    image.exif.imageIfd.orientation = orientation;
  }
  return Uint8List.fromList(img.encodeJpg(image, quality: 90));
}

Future<void> _loadFonts() async {
  Future<void> load(String family, String path) async {
    final loader = FontLoader(family);
    final bytes = File(path).readAsBytesSync();
    loader.addFont(
      Future.value(ByteData.view(Uint8List.fromList(bytes).buffer)),
    );
    await loader.load();
  }

  await load('LXGWWenKaiMedium', 'assets/fonts/LXGWWenKai-Medium.ttf');
  await load('NotoSansHansBlack', 'assets/fonts/NotoSansHans-Black.otf');
  await load('Orbitron', 'assets/fonts/Orbitron-Black.ttf');
}

Future<ui.Image> _decode(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  return frame.image;
}

Future<ByteData> _rgba(ui.Image image) async {
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return data!;
}

int _diffPixels(ByteData a, ByteData b) {
  final n = a.lengthInBytes < b.lengthInBytes
      ? a.lengthInBytes
      : b.lengthInBytes;
  var diff = 0;
  for (var i = 0; i < n; i += 4) {
    if (a.getUint8(i) != b.getUint8(i) ||
        a.getUint8(i + 1) != b.getUint8(i + 1) ||
        a.getUint8(i + 2) != b.getUint8(i + 2)) {
      diff++;
    }
  }
  return diff;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(_loadFonts);

  group('DetectionBoxPainter labels', () {
    test('regular label includes confidence unless it is hidden', () {
      final detection = _box(conf: 0.864);
      expect(
        DetectionBoxPainter.regularLabel(
          detection,
          threshold: 0.0,
          showConfidence: true,
        ),
        '白头鹎 86%',
      );
      expect(
        DetectionBoxPainter.regularLabel(
          detection,
          threshold: 0.0,
          showConfidence: false,
        ),
        '白头鹎',
      );
    });

    test('regular label keeps 未识别 when confidence is hidden', () {
      final detection = _box(conf: 0.20);
      expect(
        DetectionBoxPainter.regularLabel(
          detection,
          threshold: 0.5,
          showConfidence: false,
        ),
        '白头鹎 未识别',
      );
    });
  });

  group('renderAnnotatedPhoto', () {
    test('paints boxes onto the upright photo at source resolution', () async {
      final source = _solidJpeg(width: 320, height: 240);
      final annotated = await renderAnnotatedPhoto(
        sourceBytes: source,
        detections: [_box()],
        style: DetectionLabelStyle.regular,
        showConfidence: true,
      );
      final image = await _decode(annotated);
      expect(image.width, 320);
      expect(image.height, 240);

      final original = await renderAnnotatedPhoto(
        sourceBytes: source,
        detections: const [],
        style: DetectionLabelStyle.regular,
        showConfidence: true,
      );
      final originalImage = await _decode(original);
      expect(
        _diffPixels(await _rgba(image), await _rgba(originalImage)),
        greaterThan(50),
      );
      image.dispose();
      originalImage.dispose();
    });

    test('hiding confidence changes the exported annotation', () async {
      final source = _solidJpeg();
      final withConf = await renderAnnotatedPhoto(
        sourceBytes: source,
        detections: [_box()],
        style: DetectionLabelStyle.regular,
        showConfidence: true,
      );
      final withoutConf = await renderAnnotatedPhoto(
        sourceBytes: source,
        detections: [_box()],
        style: DetectionLabelStyle.regular,
        showConfidence: false,
      );
      final a = await _decode(withConf);
      final b = await _decode(withoutConf);
      expect(_diffPixels(await _rgba(a), await _rgba(b)), greaterThan(10));
      a.dispose();
      b.dispose();
    });

    test('雷霆大字 export also changes when confidence is hidden', () async {
      final source = _solidJpeg();
      final withConf = await renderAnnotatedPhoto(
        sourceBytes: source,
        detections: [_box()],
        style: DetectionLabelStyle.endfield,
        showConfidence: true,
      );
      final withoutConf = await renderAnnotatedPhoto(
        sourceBytes: source,
        detections: [_box()],
        style: DetectionLabelStyle.endfield,
        showConfidence: false,
      );
      final a = await _decode(withConf);
      final b = await _decode(withoutConf);
      expect(_diffPixels(await _rgba(a), await _rgba(b)), greaterThan(10));
      a.dispose();
      b.dispose();
    });

    test('bakes EXIF orientation so boxes match the upright result', () async {
      // Orientation 6 means the stored pixels are rotated 90° CW; after bake
      // a 240x320 stored image becomes 320x240 upright.
      final source = _solidJpeg(width: 240, height: 320, orientation: 6);
      final annotated = await renderAnnotatedPhoto(
        sourceBytes: source,
        detections: [_box()],
        style: DetectionLabelStyle.regular,
        showConfidence: true,
      );
      final image = await _decode(annotated);
      expect(image.width, 320);
      expect(image.height, 240);
      image.dispose();
    });
  });

  group('annotated photo selection and save', () {
    test(
      'only photos with detections and an existing file can be exported',
      () async {
        final dir = await Directory.systemTemp.createTemp('bits_export_sel_');
        addTearDown(() => dir.delete(recursive: true));
        final photo = File('${dir.path}/bird.jpg')
          ..writeAsBytesSync(_solidJpeg());
        final missing = '${dir.path}/gone.jpg';

        final hit = _box().bestHit!;
        final exportable = BatchRecord(
          id: '1',
          kind: BatchMediaKind.photo,
          sourcePath: photo.path,
          sourceName: 'bird.jpg',
          analyzedAt: DateTime.utc(2026, 12, 24),
          topHits: [hit],
          detections: [_box()],
        );
        final audio = BatchRecord(
          id: '2',
          kind: BatchMediaKind.audio,
          sourcePath: photo.path,
          sourceName: 'song.wav',
          analyzedAt: DateTime.utc(2026, 12, 24),
          topHits: [hit],
          detections: [_box()],
        );
        final noBird = BatchRecord(
          id: '3',
          kind: BatchMediaKind.photo,
          sourcePath: photo.path,
          sourceName: 'empty.jpg',
          analyzedAt: DateTime.utc(2026, 12, 24),
          topHits: const [],
        );
        final gone = BatchRecord(
          id: '4',
          kind: BatchMediaKind.photo,
          sourcePath: missing,
          sourceName: 'gone.jpg',
          analyzedAt: DateTime.utc(2026, 12, 24),
          topHits: [hit],
          detections: [_box()],
        );

        expect(canExportAnnotatedPhoto(exportable), isTrue);
        expect(canExportAnnotatedPhoto(audio), isFalse);
        expect(canExportAnnotatedPhoto(noBird), isFalse);
        expect(canExportAnnotatedPhoto(gone), isFalse);
        expect(
          annotatedPhotosForExport([exportable, audio, noBird, gone])
              .map((r) => r.id),
          ['1'],
        );
      },
    );

    test(
      'save writes the annotated bytes through the injected gallery saver',
      () async {
        final dir = await Directory.systemTemp.createTemp('bits_export_save_');
        addTearDown(() => dir.delete(recursive: true));
        final photo = File('${dir.path}/bird.jpg')
          ..writeAsBytesSync(_solidJpeg());
        final record = BatchRecord(
          id: 'abc',
          kind: BatchMediaKind.photo,
          sourcePath: photo.path,
          sourceName: 'bird.jpg',
          analyzedAt: DateTime.utc(2026, 12, 24),
          topHits: [_box().bestHit!],
          detections: [_box()],
        );

        late Uint8List savedBytes;
        late String savedName;
        final saved = await exportAnnotatedPhoto(
          record: record,
          style: DetectionLabelStyle.regular,
          showConfidence: false,
          saveBytes: (bytes, fileName) async {
            savedBytes = bytes;
            savedName = fileName;
            return 'Pictures/BITS/$fileName';
          },
        );

        expect(saved.location, startsWith('Pictures/BITS/'));
        expect(savedName, contains('bird'));
        expect(savedName, endsWith('.jpg'));
        final image = await _decode(savedBytes);
        expect(image.width, 320);
        expect(image.height, 240);
        image.dispose();
      },
    );
  });

  testWidgets('export dialog lets the user hide confidence before saving', (
    tester,
  ) async {
    AnnotatedPhotoExportChoice? choice;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                choice = await showAnnotatedPhotoExportDialog(context);
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('保存标注图'), findsOneWidget);
    expect(find.text('隐藏置信度'), findsOneWidget);
    expect(find.text('保存到本机'), findsOneWidget);

    await tester.tap(find.text('隐藏置信度'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存到本机'));
    await tester.pumpAndSettle();

    expect(choice, isNotNull);
    expect(choice!.showConfidence, isFalse);
  });

  testWidgets('long-pressing an annotated result offers saving it locally', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    late Directory dir;
    late File photo;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('bits_export_press_');
      photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
    });
    addTearDown(() => dir.delete(recursive: true));
    final record = BatchRecord(
      id: 'press',
      kind: BatchMediaKind.photo,
      sourcePath: photo.path,
      sourceName: 'bird.jpg',
      analyzedAt: DateTime.utc(2026, 12, 24),
      topHits: [_box().bestHit!],
      detections: [_box()],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
        child: MaterialApp(
          home: Scaffold(
            body: RecordTile(record: record, threshold: 0.5),
          ),
        ),
      ),
    );

    await tester.longPress(find.byType(RecordTile));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('保存带标注的图片到本地'), findsOneWidget);
    await tester.tap(find.text('保存带标注的图片到本地'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('保存标注图'), findsOneWidget);
    expect(find.text('隐藏置信度'), findsOneWidget);
  });
}
