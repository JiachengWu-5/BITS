import 'dart:io';

import 'package:birdnet_live/shared/models/taxonomy_species.dart';
import 'package:birdnet_live/shared/services/field_guide_service.dart';
import 'package:birdnet_live/shared/services/species_description_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('downloads real descriptions & images, reads offline, cancels cleanly, and deletes', () async {
    final tempRoot = await Directory.systemTemp.createTemp('bits_fg_test_');
    // Serve the already-downloaded official BirdNET+ taxonomy ZIP locally if present
    // to avoid re-downloading 74 MB during unit test; otherwise hit the live URL.
    HttpServer? localServer;
    String zipUrl = FieldGuideService.taxonomyZipUrl;
    final cachedZip = File('/tmp/birdnet_tax_test/tax.zip');
    if (await cachedZip.exists()) {
      localServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      localServer.listen((req) async {
        final len = await cachedZip.length();
        req.response.headers.contentLength = len;
        req.response.headers.contentType = ContentType('application', 'zip');
        await req.response.addStream(cachedZip.openRead());
        await req.response.close();
      });
      zipUrl = 'http://127.0.0.1:${localServer.port}/tax.zip';
    }

    try {
      final service = FieldGuideService(baseDirectoryOverride: tempRoot);
      FieldGuideService.instance = service;

      // 1. Initially not installed.
      expect(await service.loadStatus(), isNull);
      expect(service.isInstalled, isFalse);

      // 5 real species (including Black-crowned Night Heron & common HK birds)
      const testSpecies = [
        TaxonomySpecies(
          birdnetId: 'BN00001',
          scientificName: 'Abeillia abeillei',
          commonName: 'Emerald-chinned Hummingbird',
          imageUrl: 'https://birdnet.cornell.edu/taxonomy/api/image/Abeillia%20abeillei?size=medium',
        ),
        TaxonomySpecies(
          birdnetId: 'BN06081',
          scientificName: 'Nycticorax nycticorax',
          commonName: 'Black-crowned Night Heron',
          imageUrl: 'https://birdnet.cornell.edu/taxonomy/api/image/Nycticorax%20nycticorax?size=medium',
        ),
        TaxonomySpecies(
          birdnetId: 'BN00643',
          scientificName: 'Ardea cinerea',
          commonName: 'Grey Heron',
          imageUrl: 'https://birdnet.cornell.edu/taxonomy/api/image/Ardea%20cinerea?size=medium',
        ),
        TaxonomySpecies(
          birdnetId: 'BN07577',
          scientificName: 'Pycnonotus jocosus',
          commonName: 'Red-whiskered Bulbul',
          imageUrl: 'https://birdnet.cornell.edu/taxonomy/api/image/Pycnonotus%20jocosus?size=medium',
        ),
        TaxonomySpecies(
          birdnetId: 'BN06558',
          scientificName: 'Passer montanus',
          commonName: 'Eurasian Tree Sparrow',
          imageUrl: 'https://birdnet.cornell.edu/taxonomy/api/image/Passer%20montanus?size=medium',
        ),
      ];

      // 2. Test cancellation cleanly leaves no half-installed state.
      final cancelToken = FieldGuideCancelToken();
      cancelToken.cancel();
      await expectLater(
        () => service.downloadFieldGuide(
          species: testSpecies,
          activeLocale: 'zh',
          onProgress: (_) {},
          cancelToken: cancelToken,
          taxonomyZipUrlOverride: zipUrl,
        ),
        throwsA(isA<FieldGuideCancelledException>()),
      );
      expect(service.isInstalled, isFalse);
      expect(await service.loadStatus(), isNull);

      // 3. Real full download (stream-extract descriptions + live Cornell WebP images).
      final phases = <FieldGuideDownloadPhase>{};
      final manifest = await service.downloadFieldGuide(
        species: testSpecies,
        activeLocale: 'zh',
        onProgress: (p) => phases.add(p.phase),
        cancelToken: FieldGuideCancelToken(),
        taxonomyZipUrlOverride: zipUrl,
      );

      expect(service.isInstalled, isTrue);
      expect(manifest.imageCount, 5);
      expect(manifest.skippedImageCount, 0);
      expect(manifest.descriptionLocales, containsAll(['en', 'zh']));
      expect(manifest.installedBytes, greaterThan(4 * 1024 * 1024));
      expect(phases, containsAll([
        FieldGuideDownloadPhase.descriptionsDownload,
        FieldGuideDownloadPhase.descriptionsExtract,
        FieldGuideDownloadPhase.imagesDownload,
        FieldGuideDownloadPhase.finalizing,
      ]));

      // 4. Verify offline image lookup and offline Chinese/English descriptions.
      final imgFile = service.resolveLocalImageFile('assets/species_images/BN06081.webp');
      expect(imgFile, isNotNull);
      expect(await imgFile!.length(), greaterThan(1000));

      final descService = SpeciesDescriptionService();
      final zhDesc = await descService.getDescription('Nycticorax nycticorax', 'zh');
      final enDesc = await descService.getDescription('Nycticorax nycticorax', 'en');
      expect(zhDesc, isNotNull);
      expect(zhDesc!.isNotEmpty, isTrue);
      expect(enDesc, isNotNull);
      expect(enDesc!.isNotEmpty, isTrue);
      // ignore: avoid_print
      print('Verified offline zh description for Nycticorax nycticorax: ${zhDesc.substring(0, zhDesc.length > 60 ? 60 : zhDesc.length)}...');

      // 5. Verify deleteFieldGuide removes everything cleanly.
      await service.deleteFieldGuide();
      expect(service.isInstalled, isFalse);
      expect(await service.loadStatus(), isNull);
      expect(service.resolveLocalImageFile('assets/species_images/BN06081.webp'), isNull);
    } finally {
      await localServer?.close(force: true);
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
