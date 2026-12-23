import 'dart:io';
import 'dart:typed_data';

import 'package:birdnet_live/features/batch_id/batch_detail_screen.dart';
import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/shared/providers/detection_label_style_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _loadFont(String family, List<String> paths) async {
  final loader = FontLoader(family);
  for (final p in paths) {
    final bytes = File(p).readAsBytesSync();
    loader.addFont(Future.value(ByteData.view(Uint8List.fromList(bytes).buffer)));
  }
  await loader.load();
}

BatchDetection det(double l, double t, double r, double b, double score, String zh, double conf) =>
    BatchDetection(
      left: l, top: t, right: r, bottom: b, detectorScore: score,
      hits: [BatchSpeciesHit(commonNameZh: zh, commonNameEn: '', scientificName: '', confidence: conf)],
    );

void main() {
  testWidgets('real label modes', (tester) async {
    await _loadFont('LXGWWenKaiMedium', ['assets/fonts/LXGWWenKai-Medium.ttf']);
    await _loadFont('NotoSansHansBlack', ['assets/fonts/NotoSansHans-Black.otf']);
    await _loadFont('Orbitron', ['assets/fonts/Orbitron-Black.ttf']);

    tester.view.physicalSize = const Size(1600, 1068) * 1.0;
    tester.view.devicePixelRatio = 1.0;

    final photo1 = File('/workspace/bird-id-app/user-samples/gzGood_DSC_9995.jpg');
    final photo2 = File('/workspace/bird-id-app/user-samples/103NZ502_DSC_2575.jpg');
    await tester.runAsync(() async {
      for (final p in [photo1, photo2]) {
        final img = await decodeImageFromList(p.readAsBytesSync());
        img.dispose();
      }
    });

    final det1 = [
      det(0.3257, 0.5820, 0.7313, 0.9467, 0.979, '美洲白鹮', 0.384),
      det(0.3961, 0.0475, 0.8094, 0.2991, 0.957, '白鹭', 0.338),
      det(0.0003, 0.1668, 0.2567, 0.5561, 0.643, '白鹭', 0.503),
    ];
    final det2 = [
      det(0.1739, 0.4871, 0.4544, 0.8961, 0.992, '黑鸢', 0.986),
    ];

    Widget cell(File photo, List<BatchDetection> dets, DetectionLabelStyle style) {
      return Expanded(
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Center(
            child: AspectRatio(
              aspectRatio: 1600 / 1067,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Image.file(photo, fit: BoxFit.fill),
                  CustomPaint(
                    painter: DetectionBoxPainter(detections: dets, threshold: 0.0, style: style),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    Widget row(File photo, List<BatchDetection> dets) => Expanded(
          child: Row(children: [
            cell(photo, dets, DetectionLabelStyle.regular),
            cell(photo, dets, DetectionLabelStyle.endfield),
          ]),
        );

    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        backgroundColor: Colors.black,
        body: Column(children: [row(photo1, det1), row(photo2, det2)]),
      ),
    ));
    await tester.runAsync(() async {
      final ctx = tester.element(find.byType(Scaffold));
      await precacheImage(FileImage(photo1), ctx);
      await precacheImage(FileImage(photo2), ctx);
    });
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(find.byType(Scaffold),
        matchesGoldenFile('/workspace/bird-id-app/screens_guide/label_modes_real.png'));
  });
}
