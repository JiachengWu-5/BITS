import 'dart:io';
import 'dart:typed_data';

import 'package:birdnet_live/core/theme/app_theme.dart';
import 'package:birdnet_live/features/home/help_screen.dart';
import 'package:birdnet_live/features/home/home_screen.dart';
import 'package:birdnet_live/l10n/app_localizations.dart';
import 'package:birdnet_live/shared/providers/app_providers.dart';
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

Future<void> _fonts() async {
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
}

Widget _app(Widget home, {List<dynamic> overrides = const [], Locale locale = const Locale('zh')}) {
  final base = AppTheme.light();
  return ProviderScope(
    overrides: overrides.cast(),
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: base.copyWith(
        textTheme: base.textTheme.apply(fontFamilyFallback: const ['NotoSansCJK']),
      ),
      home: home,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final ch in [
    'flutter.baseflow.com/geolocator',
    'plugins.flutter.io/path_provider',
  ]) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(MethodChannel(ch), (call) async => ch.contains('geolocator') && call.method == 'checkPermission' ? 0 : null);
  }

  testWidgets('simple home screenshot', (tester) async {
    await tester.runAsync(_fonts);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    for (final locale in [const Locale('zh'), const Locale('en')]) {
    for (final (name, size) in [
      ('portrait', const Size(412, 915)),
      ('landscape', const Size(915, 412)),
    ]) {
      tester.view.physicalSize = size * 2;
      tester.view.devicePixelRatio = 2;
      await tester.pumpWidget(_app(const HomeScreen(),
          locale: locale,
          overrides: [sharedPreferencesProvider.overrideWithValue(prefs)]));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 800)));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await expectLater(
        find.byType(HomeScreen),
        matchesGoldenFile('/workspace/bird-id-app/screens_bits/home_${locale.languageCode}_$name.png'),
      );
    }
    }
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

}
