import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:birdnet_live/features/batch_id/batch_detail_screen.dart';
import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/shared/providers/detection_label_style_provider.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _loadFont(String family, String path) async {
  final loader = FontLoader(family);
  final bytes = File(path).readAsBytesSync();
  loader.addFont(Future.value(ByteData.view(Uint8List.fromList(bytes).buffer)));
  await loader.load();
}

BatchDetection det(double l, double t, double r, double b, String zh, double conf) =>
    BatchDetection(left: l, top: t, right: r, bottom: b, detectorScore: 0.9,
      hits: [BatchSpeciesHit(commonNameZh: zh, commonNameEn: '', scientificName: '', confidence: conf)]);

Future<double> bench(DetectionBoxPainter p, ui.Size size, int n) async {
  // warmup
  for (var i = 0; i < 20; i++) {
    final rec = ui.PictureRecorder();
    p.paint(ui.Canvas(rec), size);
    final pic = rec.endRecording();
    final img = await pic.toImage(size.width.toInt(), size.height.toInt());
    img.dispose();
    pic.dispose();
  }
  final sw = Stopwatch()..start();
  for (var i = 0; i < n; i++) {
    final rec = ui.PictureRecorder();
    p.paint(ui.Canvas(rec), size);
    final pic = rec.endRecording();
    final img = await pic.toImage(size.width.toInt(), size.height.toInt());
    img.dispose();
    pic.dispose();
  }
  sw.stop();
  return sw.elapsedMicroseconds / n / 1000.0;
}

void main() {
  test('label paint bench', () async {
    await _loadFont('LXGWWenKaiMedium', 'assets/fonts/LXGWWenKai-Medium.ttf');
    await _loadFont('NotoSansHansBlack', 'assets/fonts/NotoSansHans-Black.otf');
    await _loadFont('Orbitron', 'assets/fonts/Orbitron-Black.ttf');
    final one = [det(0.1739, 0.4871, 0.4544, 0.8961, '黑鸢', 0.986)];
    final three = [
      det(0.3257, 0.5820, 0.7313, 0.9467, '美洲白鹮', 0.384),
      det(0.3961, 0.0475, 0.8094, 0.2991, '白鹭', 0.338),
      det(0.0003, 0.1668, 0.2567, 0.5561, '白鹭', 0.503),
    ];
    for (final size in [const ui.Size(1080, 720), const ui.Size(1920, 1080)]) {
      for (final entry in {'1 box': one, '3 boxes': three}.entries) {
        final reg = await bench(DetectionBoxPainter(detections: entry.value, threshold: 0.0, style: DetectionLabelStyle.regular), size, 100);
        final ef = await bench(DetectionBoxPainter(detections: entry.value, threshold: 0.0, style: DetectionLabelStyle.endfield), size, 100);
        // record only, no raster
        print('RESULT ${size.width.toInt()}x${size.height.toInt()} ${entry.key}: regular ${reg.toStringAsFixed(2)} ms, endfield ${ef.toStringAsFixed(2)} ms');
      }
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
