import 'dart:io';
import 'dart:typed_data';

import 'package:birdnet_live/core/theme/app_theme.dart';
import 'package:birdnet_live/features/batch_id/batch_detail_screen.dart';
import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/settings/settings_screen.dart';
import 'package:birdnet_live/l10n/app_localizations.dart';
import 'package:birdnet_live/shared/providers/app_providers.dart';
import 'package:birdnet_live/shared/providers/detection_label_style_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final ch in [
    'flutter.baseflow.com/geolocator',
    'plugins.flutter.io/path_provider',
  ]) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(MethodChannel(ch), (call) async => ch.contains('geolocator') && call.method == 'checkPermission' ? 0 : null);
  }

  testWidgets('thunder no shadow', (tester) async {
    await _loadFont('LXGWWenKaiMedium', ['assets/fonts/LXGWWenKai-Medium.ttf']);
    await _loadFont('NotoSansHansBlack', ['assets/fonts/NotoSansHans-Black.otf']);
    await _loadFont('Orbitron', ['assets/fonts/Orbitron-Black.ttf']);
    const mf = '/workspace/bird-id-app/flutter/bin/cache/artifacts/material_fonts/';
    await _loadFont('Roboto', ['${mf}Roboto-Regular.ttf']);
    await _loadFont('NotoSansCJK', ['/workspace/bird-id-app/screens_simple_home/NotoSansCJKsc.otf']);

    tester.view.physicalSize = const Size(1600, 1120);
    tester.view.devicePixelRatio = 1.0;

    final photo1 = File('/workspace/bird-id-app/user-samples/gzGood_DSC_9995.jpg');
    final photo2 = File('/workspace/bird-id-app/user-samples/103NZ502_DSC_2575.jpg');

    // Real app results from bench/app_verify/dart_batch_results.json.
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
                    painter: DetectionBoxPainter(detections: dets, threshold: 0.5, style: style),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    Widget caption(String s) => Expanded(
          child: Center(
            child: Text(s,
                style: const TextStyle(color: Colors.white, fontSize: 22, fontFamily: 'NotoSansCJK')),
          ),
        );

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
        body: Column(children: [
          SizedBox(height: 44, child: Row(children: [caption('常规模式'), caption('雷霆大字（无阴影）')])),
          row(photo1, det1),
          row(photo2, det2),
        ]),
      ),
    ));
    await tester.runAsync(() async {
      final ctx = tester.element(find.byType(Scaffold));
      await precacheImage(FileImage(photo1), ctx);
      await precacheImage(FileImage(photo2), ctx);
    });
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(find.byType(Scaffold),
        matchesGoldenFile('/workspace/bird-id-app/screens_guide/thunder_no_shadow.png'));
  });

  testWidgets('region setting', (tester) async {
    const mf = '/workspace/bird-id-app/flutter/bin/cache/artifacts/material_fonts/';
    await _loadFont('Roboto', [
      '${mf}Roboto-Regular.ttf',
      '${mf}Roboto-Medium.ttf',
      '${mf}Roboto-Bold.ttf',
    ]);
    await _loadFont('MaterialIcons', ['${mf}MaterialIcons-Regular.otf']);
    const ms = '/home/box/.pub-cache/hosted/pub.dev/material_symbols_icons-4.2960.0/lib/fonts/';
    await _loadFont('MaterialSymbolsRounded', ['${ms}MaterialSymbolsRounded.ttf']);
    await _loadFont('MaterialSymbolsOutlined', ['${ms}MaterialSymbolsOutlined.ttf']);
    await _loadFont('MaterialSymbolsSharp', ['${ms}MaterialSymbolsSharp.ttf']);
    await _loadFont('NotoSansCJK', ['/workspace/bird-id-app/screens_simple_home/NotoSansCJKsc.otf']);

    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    tester.view.physicalSize = const Size(412, 915) * 2;
    tester.view.devicePixelRatio = 2;

    final base = AppTheme.light();
    await tester.pumpWidget(ProviderScope(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: base.copyWith(
          textTheme: base.textTheme.apply(fontFamilyFallback: const ['NotoSansCJK']),
        ),
        home: const SettingsScreen(),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('通用').first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    final tile = find.text('识别地区（照片和声音共用）');
    expect(tile, findsOneWidget);
    await tester.tap(tile);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('预设地区'));
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(find.byType(MaterialApp),
        matchesGoldenFile('/workspace/bird-id-app/screens_guide/region_setting.png'));
  });
}
