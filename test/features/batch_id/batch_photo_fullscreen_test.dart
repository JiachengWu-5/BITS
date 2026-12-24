import 'dart:io';
import 'dart:typed_data';

import 'package:birdnet_live/features/batch_id/annotated_photo_fullscreen.dart';
import 'package:birdnet_live/features/batch_id/batch_detail_screen.dart';
import 'package:birdnet_live/features/batch_id/batch_id_screen.dart';
import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/shared/providers/app_providers.dart';
import 'package:birdnet_live/shared/providers/detection_label_style_provider.dart';
import 'package:birdnet_live/shared/widgets/detection_label_style_toggle.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

BatchDetection _box() {
  return const BatchDetection(
    left: 0.15,
    top: 0.20,
    right: 0.70,
    bottom: 0.75,
    detectorScore: 0.91,
    hits: [
      BatchSpeciesHit(
        scientificName: 'Pycnonotus sinensis',
        commonNameEn: 'Light-vented Bulbul',
        commonNameZh: '白头鹎',
        confidence: 0.86,
      ),
    ],
  );
}

Uint8List _solidJpeg({int width = 320, int height = 240}) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: img.ColorRgb8(40, 90, 140));
  return Uint8List.fromList(img.encodeJpg(image, quality: 90));
}

BatchRecord _photoRecord({
  required String path,
  required String name,
  List<BatchDetection>? detections,
}) {
  final boxes = detections ?? [_box()];
  return BatchRecord(
    id: 'photo-1',
    kind: BatchMediaKind.photo,
    sourcePath: path,
    sourceName: name,
    analyzedAt: DateTime.utc(2026, 12, 24),
    topHits: boxes.isEmpty ? const [] : [boxes.first.bestHit!],
    detections: boxes,
    birdDetected: boxes.isNotEmpty,
  );
}

Future<SharedPreferences> _prefs({String? labelStyle}) async {
  SharedPreferences.setMockInitialValues({
    if (labelStyle != null) 'detection_label_style': labelStyle,
  });
  return SharedPreferences.getInstance();
}

Widget _app({required SharedPreferences prefs, required Widget home}) {
  return ProviderScope(
    overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
    child: MaterialApp(home: home),
  );
}

Future<void> _waitForOverlay(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump();
    final painters = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((w) => w.painter)
        .whereType<DetectionBoxPainter>();
    if (painters.isNotEmpty) return;
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
  }
}

Future<void> _pumpDetail(
  WidgetTester tester, {
  required BatchRecord record,
  String? labelStyle,
}) async {
  final prefs = await _prefs(labelStyle: labelStyle);
  await tester.pumpWidget(
    _app(
      prefs: prefs,
      home: BatchDetailScreen(record: record, threshold: 0.0),
    ),
  );
  await tester.pump();
  await tester.runAsync(() async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });
  await tester.pump();
  if (record.sourcePath.isNotEmpty && File(record.sourcePath).existsSync()) {
    await _waitForOverlay(tester);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('tapping the detail photo opens the annotated image fullscreen', (
    tester,
  ) async {
    late Directory dir;
    late File photo;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('bits_fs_open_');
      photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
    });
    addTearDown(() => dir.delete(recursive: true));

    await _pumpDetail(
      tester,
      record: _photoRecord(path: photo.path, name: 'bird.jpg'),
    );

    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsNothing);
    await tester.tap(find.byKey(const Key('batch-detail-annotated-photo')));
    await tester.pumpAndSettle();

    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsOneWidget);
    expect(find.byKey(const Key('annotated-photo-fullscreen')), findsOneWidget);
    expect(find.byType(PhotoWithBoxes), findsWidgets);
    expect(
      find.byKey(const Key('annotated-photo-fullscreen-close')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('annotated-photo-fullscreen-save')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(AnnotatedPhotoFullscreenScreen),
        matching: find.byType(DetectionLabelStyleToggleButton),
      ),
      findsOneWidget,
    );

    final scaffold = tester.widget<Scaffold>(
      find.byKey(const Key('annotated-photo-fullscreen')),
    );
    expect(scaffold.backgroundColor, Colors.black);
  });

  testWidgets('fullscreen keeps the current 雷霆大字 label style', (tester) async {
    late Directory dir;
    late File photo;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('bits_fs_style_');
      photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
    });
    addTearDown(() => dir.delete(recursive: true));

    await _pumpDetail(
      tester,
      record: _photoRecord(path: photo.path, name: 'bird.jpg'),
      labelStyle: DetectionLabelStyle.endfield.name,
    );

    await tester.tap(find.byKey(const Key('batch-detail-annotated-photo')));
    await tester.pumpAndSettle();
    await _waitForOverlay(tester);

    final painters = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((w) => w.painter)
        .whereType<DetectionBoxPainter>();
    expect(painters, isNotEmpty);
    expect(
      painters.every((p) => p.style == DetectionLabelStyle.endfield),
      isTrue,
    );
  });

  testWidgets('close control dismisses the fullscreen photo', (tester) async {
    late Directory dir;
    late File photo;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('bits_fs_close_');
      photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
    });
    addTearDown(() => dir.delete(recursive: true));

    await _pumpDetail(
      tester,
      record: _photoRecord(path: photo.path, name: 'bird.jpg'),
    );
    await tester.tap(find.byKey(const Key('batch-detail-annotated-photo')));
    await tester.pumpAndSettle();
    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsOneWidget);

    await tester.tap(find.byKey(const Key('annotated-photo-fullscreen-close')));
    await tester.pumpAndSettle();

    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsNothing);
    expect(find.byType(BatchDetailScreen), findsOneWidget);
  });

  testWidgets('system back closes the fullscreen photo', (tester) async {
    late Directory dir;
    late File photo;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('bits_fs_back_');
      photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
    });
    addTearDown(() => dir.delete(recursive: true));

    await _pumpDetail(
      tester,
      record: _photoRecord(path: photo.path, name: 'bird.jpg'),
    );
    await tester.tap(find.byKey(const Key('batch-detail-annotated-photo')));
    await tester.pumpAndSettle();
    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsOneWidget);

    final popped = await tester.binding.handlePopRoute();
    expect(popped, isTrue);
    await tester.pumpAndSettle();

    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsNothing);
    expect(find.byType(BatchDetailScreen), findsOneWidget);
  });

  testWidgets('tapping the unzoomed fullscreen photo closes it', (
    tester,
  ) async {
    late Directory dir;
    late File photo;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('bits_fs_tap_');
      photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
    });
    addTearDown(() => dir.delete(recursive: true));

    await _pumpDetail(
      tester,
      record: _photoRecord(path: photo.path, name: 'bird.jpg'),
    );
    await tester.tap(find.byKey(const Key('batch-detail-annotated-photo')));
    await tester.pumpAndSettle();
    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsOneWidget);

    await tester.tap(find.byType(PhotoWithBoxes).last);
    await tester.pumpAndSettle();

    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsNothing);
    expect(find.byType(BatchDetailScreen), findsOneWidget);
  });

  testWidgets('long-pressing the detail photo still offers saving it locally', (
    tester,
  ) async {
    late Directory dir;
    late File photo;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('bits_fs_press_');
      photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
    });
    addTearDown(() => dir.delete(recursive: true));

    await _pumpDetail(
      tester,
      record: _photoRecord(path: photo.path, name: 'bird.jpg'),
    );

    await tester.longPress(
      find.byKey(const Key('batch-detail-annotated-photo')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('保存带标注的图片到本地'), findsOneWidget);
    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsNothing);
  });

  testWidgets('missing source file does not offer fullscreen', (tester) async {
    final record = _photoRecord(
      path: '/tmp/bits-missing-fullscreen-photo.jpg',
      name: 'gone.jpg',
    );
    await _pumpDetail(tester, record: record);

    expect(find.text('原文件已不在本机'), findsOneWidget);
    expect(find.byKey(const Key('batch-detail-annotated-photo')), findsNothing);

    await tester.tap(find.text('原文件已不在本机'));
    await tester.pumpAndSettle();

    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsNothing);
    expect(find.byType(BatchDetailScreen), findsOneWidget);
  });

  testWidgets('tapping a result in the list still opens the detail page', (
    tester,
  ) async {
    late Directory dir;
    late File photo;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('bits_fs_list_');
      photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
    });
    addTearDown(() => dir.delete(recursive: true));

    final prefs = await _prefs();
    final record = _photoRecord(path: photo.path, name: 'bird.jpg');
    await tester.pumpWidget(
      _app(
        prefs: prefs,
        home: Scaffold(body: RecordTile(record: record, threshold: 0.5)),
      ),
    );

    await tester.tap(find.byType(RecordTile));
    await tester.pumpAndSettle();

    expect(find.byType(BatchDetailScreen), findsOneWidget);
    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsNothing);
  });

  testWidgets('long-pressing a list photo result still offers save', (
    tester,
  ) async {
    late Directory dir;
    late File photo;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('bits_fs_list_press_');
      photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
    });
    addTearDown(() => dir.delete(recursive: true));

    final prefs = await _prefs();
    final record = _photoRecord(path: photo.path, name: 'bird.jpg');
    await tester.pumpWidget(
      _app(
        prefs: prefs,
        home: Scaffold(body: RecordTile(record: record, threshold: 0.5)),
      ),
    );

    await tester.longPress(find.byType(RecordTile));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('保存带标注的图片到本地'), findsOneWidget);
    expect(find.byType(BatchDetailScreen), findsNothing);
  });

  testWidgets(
    'long-pressing the fullscreen photo offers save and does not close',
    (tester) async {
      late Directory dir;
      late File photo;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('bits_fs_full_press_');
        photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
      });
      addTearDown(() => dir.delete(recursive: true));

      await _pumpDetail(
        tester,
        record: _photoRecord(path: photo.path, name: 'bird.jpg'),
      );
      await tester.tap(find.byKey(const Key('batch-detail-annotated-photo')));
      await tester.pumpAndSettle();
      expect(find.byType(AnnotatedPhotoFullscreenScreen), findsOneWidget);

      await tester.longPress(
        find.byKey(const Key('annotated-photo-fullscreen-photo')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('保存带标注的图片到本地'), findsOneWidget);
      expect(find.byType(AnnotatedPhotoFullscreenScreen), findsOneWidget);

      await tester.tap(find.text('保存带标注的图片到本地'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('保存标注图'), findsWidgets);
      expect(find.text('隐藏置信度'), findsOneWidget);
      expect(find.byType(AnnotatedPhotoFullscreenScreen), findsOneWidget);
    },
  );

  testWidgets('fullscreen save control opens the hide-confidence dialog', (
    tester,
  ) async {
    late Directory dir;
    late File photo;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('bits_fs_save_btn_');
      photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
    });
    addTearDown(() => dir.delete(recursive: true));

    await _pumpDetail(
      tester,
      record: _photoRecord(path: photo.path, name: 'bird.jpg'),
    );
    await tester.tap(find.byKey(const Key('batch-detail-annotated-photo')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('annotated-photo-fullscreen-save')));
    await tester.pumpAndSettle();

    expect(find.text('保存标注图'), findsOneWidget);
    expect(find.text('隐藏置信度'), findsOneWidget);
    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsOneWidget);
  });

  testWidgets('fullscreen style toggle switches the overlay to 雷霆大字', (
    tester,
  ) async {
    late Directory dir;
    late File photo;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('bits_fs_toggle_');
      photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
    });
    addTearDown(() => dir.delete(recursive: true));

    await _pumpDetail(
      tester,
      record: _photoRecord(path: photo.path, name: 'bird.jpg'),
    );
    await tester.tap(find.byKey(const Key('batch-detail-annotated-photo')));
    await tester.pumpAndSettle();
    await _waitForOverlay(tester);

    final toggle = find.descendant(
      of: find.byType(AnnotatedPhotoFullscreenScreen),
      matching: find.byType(DetectionLabelStyleToggleButton),
    );
    expect(toggle, findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await _waitForOverlay(tester);

    expect(find.byType(AnnotatedPhotoFullscreenScreen), findsOneWidget);
    final painters = tester
        .widgetList<CustomPaint>(
          find.descendant(
            of: find.byType(AnnotatedPhotoFullscreenScreen),
            matching: find.byType(CustomPaint),
          ),
        )
        .map((w) => w.painter)
        .whereType<DetectionBoxPainter>();
    expect(painters, isNotEmpty);
    expect(
      painters.every((p) => p.style == DetectionLabelStyle.endfield),
      isTrue,
    );
  });

  testWidgets(
    'fullscreen does not offer save when the photo has no detection boxes',
    (tester) async {
      late Directory dir;
      late File photo;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('bits_fs_nobox_');
        photo = File('${dir.path}/bird.jpg')..writeAsBytesSync(_solidJpeg());
      });
      addTearDown(() => dir.delete(recursive: true));

      await _pumpDetail(
        tester,
        record: _photoRecord(
          path: photo.path,
          name: 'bird.jpg',
          detections: const [],
        ),
      );
      await tester.tap(find.byKey(const Key('batch-detail-annotated-photo')));
      await tester.pumpAndSettle();
      expect(find.byType(AnnotatedPhotoFullscreenScreen), findsOneWidget);
      expect(
        find.byKey(const Key('annotated-photo-fullscreen-save')),
        findsNothing,
      );

      await tester.longPress(
        find.byKey(const Key('annotated-photo-fullscreen-photo')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('保存带标注的图片到本地'), findsNothing);
      expect(find.byType(AnnotatedPhotoFullscreenScreen), findsOneWidget);
    },
  );
}
