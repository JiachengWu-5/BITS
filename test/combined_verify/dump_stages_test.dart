import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  test('dump stages', () {
    final out = Directory('/workspace/bird-id-app/bench/app_verify/dart_stages')..createSync(recursive: true);
    for (final name in ['gzGood_DSC_9517', 'gzGood_DSC_0506', '102NZ502_DSC_5648']) {
      final dec = img.decodeImage(File('/workspace/bird-id-app/user-samples/$name.jpg').readAsBytesSync())!;
      final up = img.bakeOrientation(dec);
      final longest = up.width > up.height ? up.width : up.height;
      final scale = 1280 / longest;
      final w = longest > 1280
          ? img.copyResize(up, width: (up.width * scale).round(), height: (up.height * scale).round(), interpolation: img.Interpolation.linear)
          : up;
      final wa = longest > 1280
          ? img.copyResize(up, width: (up.width * scale).round(), height: (up.height * scale).round(), interpolation: img.Interpolation.average)
          : up;
      File('${out.path}/${name}_w1280_avg.png').writeAsBytesSync(img.encodePng(wa));
      File('${out.path}/${name}_w1280.png').writeAsBytesSync(img.encodePng(w));
      final px = (w.width * 0.5).round();
      final py = (w.height * 0.5).round();
      var canvas = img.copyExpandCanvas(w, newWidth: w.width + 2 * px, newHeight: w.height + 2 * py,
          position: img.ExpandCanvasPosition.center, backgroundColor: img.ColorRgb8(128, 128, 128));
      final l2 = canvas.width > canvas.height ? canvas.width : canvas.height;
      if (l2 > 640) {
        final s2 = 640 / l2;
        canvas = img.copyResize(canvas, width: (canvas.width * s2).round(), height: (canvas.height * s2).round(), interpolation: img.Interpolation.average);
      }
      File('${out.path}/${name}_padded_avg.png').writeAsBytesSync(img.encodePng(canvas));
    }
  });
}
