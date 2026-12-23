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

  test('combined pipeline on 25 user samples', () async {
    final hk = (jsonDecode(File('$base/bench/app_verify/hk_wide_classes.json').readAsStringSync()) as List)
        .cast<int>()
        .toSet();
    final engine = OseaImageEngine();
    await engine.load();
    engine.allowedClasses = hk;

    final files = samplesDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.toLowerCase().endsWith('.jpg'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    final out = <Map<String, dynamic>>[];
    for (final f in files) {
      final bytes = await f.readAsBytes();
      final sw = Stopwatch()..start();
      final r = await engine.identify(bytes);
      sw.stop();
      final name = f.uri.pathSegments.last;
      List<Map<String, dynamic>> hitsOf(List hits) => [
            for (final h in hits.take(3))
              {'zh': h.commonNameZh, 'prob': h.confidence, 'cls': h.modelIndex}
          ];
      final rec = <String, dynamic>{
        'file': name,
        'detected': r.detected,
        'stage': r.detectionStage,
        'n_boxes': r.detections.length,
        'ms_batch_box_cpu': sw.elapsedMicroseconds / 1000.0,
        'boxes': [
          for (final d in r.detections)
            {
              'box': [d.left, d.top, d.right, d.bottom],
              'score': d.detectorScore,
              'top3': hitsOf(d.hits),
              'raw_top3': hitsOf(d.rawHits),
            }
        ],
      };
      out.add(rec);
      // ignore: avoid_print
      // ignore: avoid_print
      print('${name} det=${r.detected} stage=${r.detectionStage} boxes=${r.detections.length} '
          '${r.detections.isEmpty ? '' : hitsOf(r.detections.first.hits).map((h) => '${h['zh']}${((h['prob'] as double) * 100).toStringAsFixed(0)}%').join(',')} '
          '${(sw.elapsedMicroseconds / 1000).toStringAsFixed(0)}ms');
    }
    File('$base/bench/app_verify/dart_batch_results.json')
        .writeAsStringSync(const JsonEncoder.withIndent(' ').convert(out));
    await engine.dispose();
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('live scheduling simulation on 25 samples', () async {
    final hk = (jsonDecode(File('$base/bench/app_verify/hk_wide_classes.json').readAsStringSync()) as List)
        .cast<int>()
        .toSet();
    final engine = OseaImageEngine();
    await engine.load();
    engine.allowedClasses = hk;
    final files = samplesDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.toLowerCase().endsWith('.jpg'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    final out = <Map<String, dynamic>>[];
    for (final f in files) {
      final name = f.uri.pathSegments.last;
      final up = img.bakeOrientation(img.decodeImage(await f.readAsBytes())!);
      // Medium camera preset frame: long side ~640 (linear), as in live_stream_sim.py.
      final longest = up.width > up.height ? up.width : up.height;
      final sc = 640 / longest;
      final frame = img.copyResize(up,
          width: (up.width * sc).round(),
          height: (up.height * sc).round(),
          interpolation: img.Interpolation.linear);
      // Same scheduling as LiveCameraScreen._processFrame.
      var misses = 0;
      final framesOut = <Map<String, dynamic>>[];
      for (var k = 0; k < 5; k++) {
        final sw = Stopwatch()..start();
        var result = await engine.identifyImage(frame,
            maxSide: 1280,
            classifyFullFrameFallback: false,
            cascade: DetectionCascade.fullImageOnly);
        var stage = result.detectionStage;
        if (!result.detected) {
          misses++;
          if (misses >= 3) {
            final extra = await engine.identifyImage(frame,
                maxSide: 1280,
                classifyFullFrameFallback: false,
                cascade: DetectionCascade.extrasOnly);
            if (extra.detected) {
              result = extra;
              stage = extra.detectionStage;
            } else {
              stage = 'extras_none';
            }
          }
        } else {
          misses = 0;
        }
        sw.stop();
        framesOut.add({
          'frame': k + 1,
          'detected': result.detected,
          'stage': stage,
          'n_boxes': result.detections.length,
          'top3': result.detections.isEmpty
              ? []
              : [
                  for (final h in result.detections.first.hits.take(3))
                    {'zh': h.commonNameZh, 'prob': h.confidence}
                ],
          'ms_with_bridge_overhead': sw.elapsedMicroseconds / 1000.0,
        });
      }
      out.add({'file': name, 'frames': framesOut});
      // ignore: avoid_print
      print('$name live: ${framesOut.map((x) => '${x['stage']}${x['detected'] ? ':' + ((x['top3'] as List).map((h) => h['zh']).join('/')) : ''}').join(' | ')}');
    }
    File('$base/bench/app_verify/dart_live_results.json')
        .writeAsStringSync(const JsonEncoder.withIndent(' ').convert(out));
    await engine.dispose();
  }, timeout: const Timeout(Duration(minutes: 20)));
}
