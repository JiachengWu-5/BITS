import 'dart:io';
import 'dart:typed_data';

import 'package:birdnet_live/core/theme/app_theme.dart';
import 'package:birdnet_live/features/batch_id/batch_detail_screen.dart';
import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/explore/explore_providers.dart';
import 'package:birdnet_live/shared/providers/detection_label_style_provider.dart';
import 'package:birdnet_live/features/explore/explore_screen.dart';
import 'package:birdnet_live/features/explore/explore_tier.dart';
import 'package:birdnet_live/features/explore/widgets/species_info_overlay.dart';
import 'package:birdnet_live/features/history/global_species_history.dart';
import 'package:birdnet_live/l10n/app_localizations.dart';
import 'package:birdnet_live/shared/models/taxonomy_species.dart';
import 'package:birdnet_live/shared/providers/app_providers.dart';
import 'package:birdnet_live/shared/providers/settings_providers.dart';
import 'package:birdnet_live/shared/services/field_guide_service.dart';
import 'package:birdnet_live/shared/services/species_description_service.dart';
import 'package:birdnet_live/shared/services/taxonomy_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _loadFont(String family, List<String> paths) async {
  final loader = FontLoader(family);
  for (final p in paths) {
    final bytes = File(p).readAsBytesSync();
    loader.addFont(
      Future.value(ByteData.view(Uint8List.fromList(bytes).buffer)),
    );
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
  const ms =
      '/home/box/.pub-cache/hosted/pub.dev/material_symbols_icons-4.2960.0/lib/fonts/';
  await _loadFont('MaterialSymbolsRounded', [
    '${ms}MaterialSymbolsRounded.ttf',
  ]);
  await _loadFont('MaterialSymbolsOutlined', [
    '${ms}MaterialSymbolsOutlined.ttf',
  ]);
  await _loadFont('MaterialSymbolsSharp', ['${ms}MaterialSymbolsSharp.ttf']);
  await _loadFont('NotoSansCJK', [
    '/workspace/bird-id-app/screens_simple_home/NotoSansCJKsc.otf',
  ]);
  await _loadFont('LXGWWenKaiMedium', [
    '/workspace/bird-id-app/birdnet-live-app/assets/fonts/LXGWWenKai-Medium.ttf',
  ]);
  await _loadFont('NotoSansHansBlack', [
    '/workspace/bird-id-app/birdnet-live-app/assets/fonts/NotoSansHans-Black.otf',
  ]);
  await _loadFont('Orbitron', [
    '/workspace/bird-id-app/birdnet-live-app/assets/fonts/Orbitron-Black.ttf',
  ]);
}

Future<void> _precacheAllImages(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 200));
  await tester.runAsync(() async {
    final elements = find.byType(Image).evaluate().toList();
    for (final element in elements) {
      final widget = element.widget as Image;
      try {
        await precacheImage(
          widget.image,
          element,
          onError: (_, _) {},
        ).timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });
  await tester.pump(const Duration(milliseconds: 200));
  await tester.pump(const Duration(milliseconds: 200));
}

Widget _app(
  Widget home, {
  List<dynamic> overrides = const [],
  Locale locale = const Locale('zh'),
}) {
  final base = AppTheme.light();
  return ProviderScope(
    key: UniqueKey(),
    overrides: overrides.cast(),
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: base.copyWith(
        textTheme: base.textTheme.apply(
          fontFamilyFallback: const ['NotoSansCJK'],
        ),
      ),
      home: home,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  for (final ch in [
    'flutter.baseflow.com/geolocator',
    'plugins.flutter.io/path_provider',
  ]) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          MethodChannel(ch),
          (call) async =>
              ch.contains('geolocator') && call.method == 'checkPermission'
                  ? 0
                  : null,
        );
  }

  testWidgets('render Explore before/after download and SpeciesInfoOverlay', (
    tester,
  ) async {
    await tester.runAsync(_fonts);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    final outDir = Directory('/workspace/bird-id-app/screens_guide');
    if (!outDir.existsSync()) outDir.createSync(recursive: true);

    final tempGuideDir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('bits_guide_screen_'),
    );

    const sampleSpecies = [
      TaxonomySpecies(
        birdnetId: 'BN06674',
        scientificName: 'Nycticorax nycticorax',
        commonName: 'Black-crowned Night Heron',
        taxonGroup: 'Aves',
        commonNames: {'zh-CN': '夜鹭', 'en': 'Black-crowned Night Heron'},
        imageUrl:
            'https://birdnet.cornell.edu/taxonomy/api/image/Nycticorax%20nycticorax?size=medium',
        imageAuthor: 'Macaulay Library',
        imageLicense: 'CC BY-NC',
      ),
      TaxonomySpecies(
        birdnetId: 'BN00812',
        scientificName: 'Ardea cinerea',
        commonName: 'Grey Heron',
        taxonGroup: 'Aves',
        commonNames: {'zh-CN': '苍鹭', 'en': 'Grey Heron'},
        imageUrl:
            'https://birdnet.cornell.edu/taxonomy/api/image/Ardea%20cinerea?size=medium',
      ),
      TaxonomySpecies(
        birdnetId: 'BN08620',
        scientificName: 'Pycnonotus jocosus',
        commonName: 'Red-whiskered Bulbul',
        taxonGroup: 'Aves',
        commonNames: {'zh-CN': '红耳鹎', 'en': 'Red-whiskered Bulbul'},
        imageUrl:
            'https://birdnet.cornell.edu/taxonomy/api/image/Pycnonotus%20jocosus?size=medium',
      ),
      TaxonomySpecies(
        birdnetId: 'BN07169',
        scientificName: 'Passer montanus',
        commonName: 'Eurasian Tree Sparrow',
        taxonGroup: 'Aves',
        commonNames: {'zh-CN': '麻雀', 'en': 'Eurasian Tree Sparrow'},
        imageUrl:
            'https://birdnet.cornell.edu/taxonomy/api/image/Passer%20montanus?size=medium',
      ),
      TaxonomySpecies(
        birdnetId: 'BN03432',
        scientificName: 'Egretta garzetta',
        commonName: 'Little Egret',
        taxonGroup: 'Aves',
        commonNames: {'zh-CN': '白鹭', 'en': 'Little Egret'},
        imageUrl:
            'https://birdnet.cornell.edu/taxonomy/api/image/Egretta%20garzetta?size=medium',
      ),
      TaxonomySpecies(
        birdnetId: 'BN02556',
        scientificName: 'Copsychus saularis',
        commonName: 'Oriental Magpie-Robin',
        taxonGroup: 'Aves',
        commonNames: {'zh-CN': '鹊鸲', 'en': 'Oriental Magpie-Robin'},
        imageUrl:
            'https://birdnet.cornell.edu/taxonomy/api/image/Copsychus%20saularis?size=medium',
      ),
    ];

    final localSpeciesList = [
      for (var i = 0; i < sampleSpecies.length; i++)
        ExploreSpecies(
          scientificName: sampleSpecies[i].scientificName,
          commonName: sampleSpecies[i].commonNameForLocale('zh'),
          geoScore: 100.0 - i * 10.0,
          rawGeoScore: 0.92 - i * 0.08,
          tier: i < 2 ? ExploreTier.common : ExploreTier.uncommon,
          weeklyScores: List<double>.filled(48, 80.0 - i * 8.0),
          taxonomy: sampleSpecies[i],
        ),
    ];

    final fgService = FieldGuideService(baseDirectoryOverride: tempGuideDir);
    FieldGuideService.instance = fgService;

    tester.view.physicalSize = const Size(412, 915) * 2;
    tester.view.devicePixelRatio = 2.0;

    // 1. Explore BEFORE download
    await tester.pumpWidget(
      _app(
        const ExploreScreen(),
        locale: const Locale('zh'),
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          effectiveSpeciesLocaleProvider.overrideWith((ref) => 'zh'),
          exploreSpeciesProvider.overrideWith((ref) async => localSpeciesList),
          currentLocationProvider.overrideWith((ref) async => null),
          detectedSpeciesSetProvider.overrideWith(
            (ref) => {'Nycticorax nycticorax'},
          ),
        ],
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await _precacheAllImages(tester);
    await expectLater(
      find.byType(ExploreScreen),
      matchesGoldenFile(
        '/workspace/bird-id-app/screens_guide/explore_before_download.png',
      ),
    );

    // 2. Download real WebP images + descriptions into tempGuideDir
    await tester.runAsync(() async {
      HttpServer? localServer;
      String zipUrl = FieldGuideService.taxonomyZipUrl;
      final cachedZip = File('/tmp/birdnet_tax_test/tax.zip');
      if (await cachedZip.exists()) {
        localServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        localServer.listen((req) async {
          req.response.headers.contentLength = await cachedZip.length();
          await req.response.addStream(cachedZip.openRead());
          await req.response.close();
        });
        zipUrl = 'http://127.0.0.1:${localServer.port}/tax.zip';
      }
      try {
        await fgService.downloadFieldGuide(
          species: sampleSpecies,
          activeLocale: 'zh',
          onProgress: (_) {},
          cancelToken: FieldGuideCancelToken(),
          taxonomyZipUrlOverride: zipUrl,
        );
      } finally {
        await localServer?.close(force: true);
      }
    });

    // Pre-decode downloaded FileImages in real async zone BEFORE pumping widgets
    // so FakeAsync never traps their ImageStreamCompleter in _pendingImages.
    await tester.runAsync(() async {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      final ctx = tester.element(find.byType(ExploreScreen));
      for (final sp in sampleSpecies) {
        final f = fgService.resolveLocalImageFile(sp.assetImagePath);
        if (f != null) {
          await precacheImage(FileImage(f), ctx);
          await precacheImage(
            ResizeImage(FileImage(f), width: 360, height: 240),
            ctx,
          );
        }
      }
    });

    // 3. Explore AFTER download (with real WebP photos rendered!)
    await tester.pumpWidget(
      _app(
        const ExploreScreen(),
        locale: const Locale('zh'),
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          effectiveSpeciesLocaleProvider.overrideWith((ref) => 'zh'),
          exploreSpeciesProvider.overrideWith((ref) async => localSpeciesList),
          currentLocationProvider.overrideWith((ref) async => null),
          detectedSpeciesSetProvider.overrideWith(
            (ref) => {'Nycticorax nycticorax'},
          ),
        ],
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await _precacheAllImages(tester);
    await expectLater(
      find.byType(ExploreScreen),
      matchesGoldenFile(
        '/workspace/bird-id-app/screens_guide/explore_after_download.png',
      ),
    );

    // 4. SpeciesInfoOverlay AFTER download (real Night Heron photo + offline Chinese description!)
    final fakeTax = TaxonomyService();
    await tester.runAsync(() async {
      final bytes = File(
        '/workspace/bird-id-app/birdnet-live-app/assets/models/taxonomy.csv',
      ).readAsBytesSync();
      await fakeTax.loadFromCsvBytes(bytes);
    });
    final descSvc = SpeciesDescriptionService();
    await tester.runAsync(
      () => descSvc.getDescription('Nycticorax nycticorax', 'zh'),
    );

    await tester.pumpWidget(
      _app(
        Consumer(
          builder: (context, ref, _) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () => SpeciesInfoOverlay.show(
                  context,
                  ref,
                  scientificName: 'Nycticorax nycticorax',
                  commonName: '夜鹭',
                ),
                child: const Text('OPEN'),
              ),
            ),
          ),
        ),
        locale: const Locale('zh'),
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          effectiveSpeciesLocaleProvider.overrideWith((ref) => 'zh'),
          taxonomyServiceProvider.overrideWith((ref) async => fakeTax),
          speciesDescriptionServiceProvider.overrideWithValue(descSvc),
          detectedSpeciesSetProvider.overrideWith(
            (ref) => {'Nycticorax nycticorax'},
          ),
        ],
      ),
    );
    await tester.tap(find.text('OPEN'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 400)),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await _precacheAllImages(tester);

    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile(
        '/workspace/bird-id-app/screens_guide/species_detail_after_download.png',
      ),
    );

    // 5. Render BOTH label modes (left = Regular, right = 雷霆大字) using app's DetectionBoxPainter
    tester.view.physicalSize = const Size(960, 720) * 2;
    tester.view.devicePixelRatio = 2.0;

    final photo1 = File('/workspace/bird-id-app/user-samples/gzGood_DSC_9995.jpg');
    final photo2 = File('/workspace/bird-id-app/user-samples/103NZ502_DSC_2575.jpg');
    await tester.runAsync(() async {
      final ctx = tester.element(find.byType(MaterialApp));
      await precacheImage(FileImage(photo1), ctx);
      await precacheImage(FileImage(photo2), ctx);
    });

    const det1 = [
      BatchDetection(
        left: 0.14,
        top: 0.14,
        right: 0.86,
        bottom: 0.90,
        detectorScore: 0.97,
        hits: [
          BatchSpeciesHit(
            commonNameZh: '苍鹭',
            commonNameEn: 'Grey Heron',
            scientificName: 'Ardea cinerea',
            confidence: 0.99,
          ),
        ],
      ),
    ];
    const det2 = [
      BatchDetection(
        left: 0.28,
        top: 0.18,
        right: 0.72,
        bottom: 0.84,
        detectorScore: 0.92,
        hits: [
          BatchSpeciesHit(
            commonNameZh: '鹊鸲',
            commonNameEn: 'Oriental Magpie-Robin',
            scientificName: 'Copsychus saularis',
            confidence: 0.61,
          ),
        ],
      ),
    ];

    Widget pairRow(File photo, List<BatchDetection> dets) {
      return Expanded(
        child: Row(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Image.file(photo, fit: BoxFit.cover),
                    CustomPaint(
                      painter: DetectionBoxPainter(
                        detections: dets,
                        threshold: 0.0,
                        style: DetectionLabelStyle.regular,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Image.file(photo, fit: BoxFit.cover),
                    CustomPaint(
                      painter: DetectionBoxPainter(
                        detections: dets,
                        threshold: 0.0,
                        style: DetectionLabelStyle.endfield,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    }

    await tester.pumpWidget(
      _app(
        Scaffold(
          backgroundColor: Colors.black,
          body: Column(
            children: [
              pairRow(photo1, det1),
              pairRow(photo2, det2),
            ],
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(
      find.byType(Scaffold),
      matchesGoldenFile(
        '/workspace/bird-id-app/screens_guide/label_modes_comparison.png',
      ),
    );

    // 6. BatchDetailScreen showing the custom switch icon in the AppBar
    tester.view.physicalSize = const Size(412, 915) * 2;
    tester.view.devicePixelRatio = 2.0;

    final sampleRecord = BatchRecord(
      id: 'sample-1',
      kind: BatchMediaKind.photo,
      sourcePath: photo1.path,
      sourceName: 'gzGood_DSC_9995.jpg',
      analyzedAt: DateTime(2026, 12, 23, 14, 10),
      birdDetected: true,
      detections: det1,
      topHits: det1.first.hits,
    );

    await tester.pumpWidget(
      _app(
        BatchDetailScreen(record: sampleRecord, threshold: 0.0),
        locale: const Locale('zh'),
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
        ],
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await _precacheAllImages(tester);
    await expectLater(
      find.byType(BatchDetailScreen),
      matchesGoldenFile(
        '/workspace/bird-id-app/screens_guide/batch_detail_with_switch_icon.png',
      ),
    );

    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    if (tempGuideDir != null && tempGuideDir.existsSync()) {
      tempGuideDir.deleteSync(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
