// Verification harness (not a unit test of app behaviour): runs the app's own
// Dart OseaImageEngine on the box, with the flutter_onnxruntime method channel
// bridged to a local Python onnxruntime server (bench/app_verify/ort_server.py).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:birdnet_live/features/batch_id/osea_image_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

const base = '/workspace/bird-id-app';
final samplesDir = Directory('$base/user-samples');

class _RealHttpOverrides extends HttpOverrides {}

Future<Map<String, dynamic>> _post(String method, Map<String, dynamic> body) =>
    HttpOverrides.runWithHttpOverrides(() => _postReal(method, body), _RealHttpOverrides());

Future<Map<String, dynamic>> _postReal(String method, Map<String, dynamic> body) async {
  final client = HttpClient();
  try {
    final req = await client.postUrl(Uri.parse('http://127.0.0.1:8765/$method'));
    req.headers.contentType = ContentType.json;
    final payload = utf8.encode(jsonEncode(body));
    req.contentLength = payload.length;
    req.add(payload);
    final resp = await req.close();
    final text = await resp.transform(utf8.decoder).join();
    if (resp.statusCode != 200) throw StateError('bridge $method: $text');
    return jsonDecode(text) as Map<String, dynamic>;
  } finally {
    client.close();
  }
}

Uint8List _bytesOf(dynamic data) {
  if (data is Uint8List) return data;
  if (data is Float32List) return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  if (data is Int32List) return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  if (data is Int64List) return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  if (data is ByteData) return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  throw ArgumentError('unsupported tensor data ${data.runtimeType}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('osea_verify_');

  setUpAll(() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => tmp.path,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter_onnxruntime'),
      (call) async {
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
        // ignore: avoid_print
        print('ORTCALL ${call.method} ${args.keys.toList()} ${call.arguments.runtimeType}');
        switch (call.method) {
          case 'createSession':
            return _post('createSession', args);
          case 'createOrtValue':
            final bytes = _bytesOf(args['data']);
            return _post('createOrtValue', {
              'sourceType': args['sourceType'],
              'shape': args['shape'],
              'b64': base64Encode(bytes),
            });
          case 'runInference':
            return _post('runInference', args);
          case 'getOrtValueData':
            final r = await _post('getOrtValueData', args);
            final raw = base64Decode(r['b64'] as String);
            final dt = r['dataType'] as String;
            List<dynamic> list;
            if (dt == 'float32') {
              list = raw.buffer.asFloat32List(raw.offsetInBytes, raw.lengthInBytes ~/ 4);
            } else if (dt == 'uint8') {
              list = raw;
            } else if (dt == 'int64') {
              list = raw.buffer.asInt64List(raw.offsetInBytes, raw.lengthInBytes ~/ 8);
            } else if (dt == 'int32') {
              list = raw.buffer.asInt32List(raw.offsetInBytes, raw.lengthInBytes ~/ 4);
            } else {
              list = raw.buffer.asFloat64List(raw.offsetInBytes, raw.lengthInBytes ~/ 8);
            }
            return {'data': list};
          case 'releaseOrtValue':
            await _post('releaseOrtValue', args);
            return null;
          case 'closeSession':
            return null;
        }
        throw MissingPluginException('unhandled ${call.method}');
      },
    );
  });

  test('region change on samples', () async {
    final hk = (jsonDecode(File('$base/bench/app_verify/hk_wide_classes.json').readAsStringSync()) as List).cast<int>().toSet();
    final london = (jsonDecode(File('/tmp/reg/london_classes.json').readAsStringSync()) as List).cast<int>().toSet();
    final engine = OseaImageEngine();
    await engine.load();
    final out = <String, dynamic>{};
    for (final name in ['gzGood_DSC_9995.jpg', '103NZ502_DSC_2575.jpg', 'gzGood_DSC_8810.jpg', '103NZ502_DSC_2518.jpg']) {
      final bytes = await File('$base/user-samples/$name').readAsBytes();
      final per = <String, dynamic>{};
      for (final e in <String, Set<int>?>{'off': null, 'HK': hk, 'London': london}.entries) {
        engine.allowedClasses = e.value;
        final r = await engine.identify(bytes);
        per[e.key] = [
          for (final d in r.detections)
            {
              'box': [d.left, d.top, d.right, d.bottom].map((v) => (v * 10000).round() / 10000).toList(),
              'top3': [for (final h in d.hits.take(3)) h.commonNameZh + ' ' + (h.confidence * 100).toStringAsFixed(1) + '%'],
            }
        ];
      }
      out[name] = per;
    }
    File('$base/bench/results/region_change_photo_check.json').writeAsStringSync(const JsonEncoder.withIndent(' ').convert(out));
    await engine.dispose();
  }, timeout: const Timeout(Duration(minutes: 10)));
}
