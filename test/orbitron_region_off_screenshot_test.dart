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
    for (final e in tester.widgetList<RadioListTile<dynamic>>(find.byType(RadioListTile))) {
      // ignore: avoid_print
      print('RADIO ${e.value} group=${e.groupValue} selected=${e.value == e.groupValue}');
    }
    await expectLater(find.byType(MaterialApp),
        matchesGoldenFile('/workspace/bird-id-app/screens_guide/region_default_off.png'));
  });
}
