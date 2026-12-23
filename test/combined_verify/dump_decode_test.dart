import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  test('dump decoded', () {
    final out = Directory('/workspace/bird-id-app/bench/app_verify/dart_decoded')..createSync(recursive: true);
    for (final f in Directory('/workspace/bird-id-app/user-samples').listSync().whereType<File>()) {
      if (!f.path.endsWith('.jpg')) continue;
      final dec = img.decodeImage(f.readAsBytesSync())!;
      final up = img.bakeOrientation(dec);
      final name = f.uri.pathSegments.last.replaceAll('.jpg', '');
      File('${out.path}/$name.png').writeAsBytesSync(img.encodePng(up));
    }
  });
}
