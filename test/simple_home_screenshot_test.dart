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

Widget _app(Widget home, {List<dynamic> overrides = const []}) {
  final base = AppTheme.light();
  return ProviderScope(
    overrides: overrides.cast(),
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      locale: const Locale('zh'),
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
  testWidgets('simple home screenshot', (tester) async {
    await tester.runAsync(_fonts);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    for (final (name, size) in [
      ('portrait', const Size(412, 915)),
      ('landscape', const Size(915, 412)),
    ]) {
      tester.view.physicalSize = size * 2;
      tester.view.devicePixelRatio = 2;
      await tester.pumpWidget(_app(const HomeScreen(),
          overrides: [sharedPreferencesProvider.overrideWithValue(prefs)]));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 800)));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await expectLater(
        find.byType(HomeScreen),
        matchesGoldenFile('/workspace/bird-id-app/screens_simple_home/home_$name.png'),
      );
    }
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  testWidgets('help with about entry screenshot', (tester) async {
    await tester.runAsync(_fonts);
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(412, 915) * 2;
    tester.view.devicePixelRatio = 2;
    await tester.pumpWidget(_app(const HelpScreen()));
    await tester.pump(const Duration(seconds: 1));
    final about = find.text('关于');
    await tester.scrollUntilVisible(about, 400,
        scrollable: find.byType(Scrollable).first);
    await tester.pump(const Duration(seconds: 1));
    await expectLater(
      find.byType(HelpScreen),
      matchesGoldenFile('/workspace/bird-id-app/screens_simple_home/help_about.png'),
    );
    await tester.tap(about);
    await tester.pumpAndSettle();
    expect(find.text('关于'), findsWidgets);
  });
}
