import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/taxonomy_species.dart';
import 'species_description_service.dart';

/// Phases of the optional offline field-guide download.
enum FieldGuideDownloadPhase {
  descriptionsDownload,
  descriptionsExtract,
  imagesDownload,
  finalizing,
}

/// Live progress snapshot emitted during [FieldGuideService.downloadFieldGuide].
class FieldGuideProgress {
  const FieldGuideProgress({
    required this.phase,
    required this.fraction,
    this.completedItems = 0,
    this.totalItems = 0,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
  });

  final FieldGuideDownloadPhase phase;

  /// Overall progress from 0.0 to 1.0 across both descriptions and images.
  final double fraction;

  final int completedItems;
  final int totalItems;
  final int downloadedBytes;
  final int totalBytes;
}

/// Metadata persisted in `manifest.json` once an install completes cleanly.
class FieldGuideManifest {
  const FieldGuideManifest({
    required this.version,
    required this.installedAt,
    required this.imageCount,
    required this.skippedImageCount,
    required this.descriptionLocales,
    required this.installedBytes,
  });

  final int version;
  final DateTime installedAt;
  final int imageCount;
  final int skippedImageCount;
  final List<String> descriptionLocales;
  final int installedBytes;

  Map<String, dynamic> toJson() => {
    'version': version,
    'installedAt': installedAt.toUtc().toIso8601String(),
    'imageCount': imageCount,
    'skippedImageCount': skippedImageCount,
    'descriptionLocales': descriptionLocales,
    'installedBytes': installedBytes,
  };

  factory FieldGuideManifest.fromJson(Map<String, dynamic> json) {
    return FieldGuideManifest(
      version: (json['version'] as num?)?.toInt() ?? 1,
      installedAt:
          DateTime.tryParse(json['installedAt'] as String? ?? '') ??
          DateTime.now().toUtc(),
      imageCount: (json['imageCount'] as num?)?.toInt() ?? 0,
      skippedImageCount: (json['skippedImageCount'] as num?)?.toInt() ?? 0,
      descriptionLocales:
          (json['descriptionLocales'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .toList() ??
          const [],
      installedBytes: (json['installedBytes'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Cancellation handle passed to [FieldGuideService.downloadFieldGuide].
class FieldGuideCancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

/// Thrown when the user cancels an in-progress download.
class FieldGuideCancelledException implements Exception {
  const FieldGuideCancelledException();
  @override
  String toString() => 'FieldGuideCancelledException';
}

/// Manages optional on-demand offline field-guide data (species thumbnails +
/// offline descriptions) stored in the app's support directory.
///
/// Nothing is ever downloaded automatically or on first launch. Only when a
/// download finishes cleanly is `manifest.json` written; partial/cancelled
/// downloads stay inside `staging/` and are cleaned up so a half-installed
/// state is never treated as complete.
class FieldGuideService {
  FieldGuideService({Directory? baseDirectoryOverride})
    : _baseDirectoryOverride = baseDirectoryOverride;

  /// Process-wide singleton used by widgets and [SpeciesDescriptionService].
  static FieldGuideService instance = FieldGuideService();

  /// Public BirdNET+ taxonomy ZIP archive containing multilingual descriptions.
  static const String taxonomyZipUrl =
      'https://birdnet.tu-chemnitz.de/taxonomy/api/download/zip';

  /// Approximate total download size shown to the user before downloading.
  /// (~74 MB taxonomy ZIP + ~140 MB for 10,406 480x320 WebP thumbnails).
  static const int estimatedDownloadMb = 215;

  /// Approximate installed disk usage after removing the temporary ZIP.
  /// (~5 MB gzipped descriptions + ~140 MB WebP thumbnails).
  static const int estimatedInstalledMb = 145;

  static const int _manifestVersion = 1;
  static const int _imageConcurrency = 8;
  static const double _maxImageFailureRatio = 0.05;
  static const String _userAgent = 'BITS-FieldGuide/1.0';

  final Directory? _baseDirectoryOverride;

  FieldGuideManifest? _manifest;
  String? _installedImagesDir;
  String? _installedDescriptionsDir;
  Set<String>? _installedImageNames;

  bool get isInstalled => _manifest != null && _installedImagesDir != null;
  FieldGuideManifest? get manifest => _manifest;

  Future<Directory> _rootDir() async {
    final base =
        _baseDirectoryOverride ?? await getApplicationSupportDirectory();
    return Directory(p.join(base.path, 'field_guide'));
  }

  Future<Directory> _installedDir() async =>
      Directory(p.join((await _rootDir()).path, 'installed'));

  Future<Directory> _stagingDir() async =>
      Directory(p.join((await _rootDir()).path, 'staging'));

  /// Inspect local storage and populate the in-memory lookup table.
  /// Performs zero network I/O.
  Future<FieldGuideManifest?> loadStatus() async {
    try {
      final installed = await _installedDir();
      final manifestFile = File(p.join(installed.path, 'manifest.json'));
      if (!await manifestFile.exists()) {
        _clearMemoryState();
        return null;
      }
      final raw = await manifestFile.readAsString();
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final m = FieldGuideManifest.fromJson(decoded);
      final imagesDir = Directory(p.join(installed.path, 'images'));
      final descDir = Directory(p.join(installed.path, 'descriptions'));

      final names = <String>{};
      if (await imagesDir.exists()) {
        await for (final entity in imagesDir.list(followLinks: false)) {
          if (entity is File) {
            final name = p.basename(entity.path);
            if (name.endsWith('.webp')) {
              names.add(name);
            }
          }
        }
      }

      _manifest = m;
      _installedImagesDir = imagesDir.path;
      _installedDescriptionsDir = descDir.path;
      _installedImageNames = names;
      return m;
    } catch (e) {
      debugPrint('[FieldGuideService] loadStatus failed: $e');
      _clearMemoryState();
      return null;
    }
  }

  void _clearMemoryState() {
    _manifest = null;
    _installedImagesDir = null;
    _installedDescriptionsDir = null;
    _installedImageNames = null;
  }

  /// Synchronously resolve a bundled-style asset path such as
  /// `assets/species_images/BN00001.webp` to the downloaded offline [File],
  /// or `null` if the field guide is not installed or the image is absent.
  File? resolveLocalImageFile(String? assetImagePath) {
    final dir = _installedImagesDir;
    final names = _installedImageNames;
    if (dir == null || names == null || assetImagePath == null) return null;
    const prefix = 'assets/species_images/';
    if (!assetImagePath.startsWith(prefix)) return null;
    final fileName = assetImagePath.substring(prefix.length);
    if (!names.contains(fileName)) return null;
    return File(p.join(dir, fileName));
  }

  /// Resolve the downloaded offline descriptions archive for [locale]
  /// (e.g. `zh`, `en`), or `null` if not installed.
  File? resolveLocalDescriptionFile(String locale) {
    final dir = _installedDescriptionsDir;
    if (dir == null || _manifest == null) return null;
    final f = File(p.join(dir, 'descriptions_$locale.json.gz'));
    return f.existsSync() ? f : null;
  }

  /// Download offline descriptions + species thumbnails into `staging/`,
  /// then atomically commit to `installed/`.
  Future<FieldGuideManifest> downloadFieldGuide({
    required List<TaxonomySpecies> species,
    required String activeLocale,
    required void Function(FieldGuideProgress progress) onProgress,
    required FieldGuideCancelToken cancelToken,
    http.Client? clientOverride,
    String? taxonomyZipUrlOverride,
  }) async {
    final root = await _rootDir();
    final staging = await _stagingDir();
    final installed = await _installedDir();
    final client = clientOverride ?? http.Client();
    final ownsClient = clientOverride == null;

    try {
      // Start clean in staging so no stale partial files survive.
      if (await staging.exists()) {
        await staging.delete(recursive: true);
      }
      final stagingImages = Directory(p.join(staging.path, 'images'));
      final stagingDescs = Directory(p.join(staging.path, 'descriptions'));
      await stagingImages.create(recursive: true);
      await stagingDescs.create(recursive: true);

      // Weighting for overall progress bar:
      // 0.00 - 0.30: download taxonomy ZIP (~74 MB)
      // 0.30 - 0.35: extract & build gzipped descriptions
      // 0.35 - 0.98: download species thumbnails (~140 MB)
      // 0.98 - 1.00: finalize & write manifest
      final zipFile = File(p.join(staging.path, 'taxonomy.zip'));
      final zipUrl = taxonomyZipUrlOverride ?? taxonomyZipUrl;

      // ── Phase 1a: Stream-download taxonomy ZIP ──────────────────────────
      onProgress(
        const FieldGuideProgress(
          phase: FieldGuideDownloadPhase.descriptionsDownload,
          fraction: 0.0,
        ),
      );

      await _downloadFileStreaming(
        client: client,
        url: zipUrl,
        destination: zipFile,
        cancelToken: cancelToken,
        onBytes: (received, total) {
          final ratio = total > 0
              ? (received / total).clamp(0.0, 1.0)
              : 0.0;
          onProgress(
            FieldGuideProgress(
              phase: FieldGuideDownloadPhase.descriptionsDownload,
              fraction: ratio * 0.30,
              downloadedBytes: received,
              totalBytes: total,
            ),
          );
        },
      );

      if (cancelToken.isCancelled) {
        throw const FieldGuideCancelledException();
      }

      // ── Phase 1b: Stream-extract JSON & write locale description files ──
      onProgress(
        const FieldGuideProgress(
          phase: FieldGuideDownloadPhase.descriptionsExtract,
          fraction: 0.31,
        ),
      );

      final resolvedLocale = SpeciesDescriptionService.resolveBundleLocale(
        activeLocale,
      );
      final targetLocales = <String>{'en', 'zh', resolvedLocale}.toList();

      final extractedLocales = await _runExtractDescriptionsInIsolate(
        zipFile.path,
        staging.path,
        stagingDescs.path,
        targetLocales,
      );

      // Remove temporary ZIP immediately to reclaim ~74 MB before image download.
      if (await zipFile.exists()) {
        await zipFile.delete();
      }

      if (cancelToken.isCancelled) {
        throw const FieldGuideCancelledException();
      }

      // ── Phase 2: Concurrent per-species thumbnail download ──────────────
      final targets = <({String birdnetId, String imageUrl})>[];
      final seenIds = <String>{};
      for (final s in species) {
        final id = s.birdnetId;
        final url = s.imageUrl;
        if (id == null || id.isEmpty || url == null || url.isEmpty) continue;
        if (seenIds.add(id)) {
          targets.add((birdnetId: id, imageUrl: url));
        }
      }

      final totalImages = targets.length;
      var completed = 0;
      var downloaded = 0;
      var failed = 0;
      var nextIndex = 0;
      var lastEmitMs = 0;

      void emitImageProgress({bool force = false}) {
        final now = DateTime.now().millisecondsSinceEpoch;
        if (!force && now - lastEmitMs < 200) return;
        lastEmitMs = now;
        final ratio = totalImages > 0 ? completed / totalImages : 1.0;
        onProgress(
          FieldGuideProgress(
            phase: FieldGuideDownloadPhase.imagesDownload,
            fraction: 0.35 + ratio * 0.63,
            completedItems: completed,
            totalItems: totalImages,
          ),
        );
      }

      emitImageProgress(force: true);

      Future<void> worker() async {
        while (!cancelToken.isCancelled) {
          final idx = nextIndex++;
          if (idx >= targets.length) break;
          final item = targets[idx];
          final ok = await _downloadSpeciesImage(
            client: client,
            url: item.imageUrl,
            destination: File(
              p.join(stagingImages.path, '${item.birdnetId}.webp'),
            ),
            cancelToken: cancelToken,
          );
          if (cancelToken.isCancelled) break;
          completed++;
          if (ok) {
            downloaded++;
          } else {
            failed++;
          }
          emitImageProgress();
        }
      }

      final workerCount = math.min(_imageConcurrency, math.max(1, totalImages));
      await Future.wait(List.generate(workerCount, (_) => worker()));

      if (cancelToken.isCancelled) {
        throw const FieldGuideCancelledException();
      }

      if (totalImages > 0 && failed / totalImages > _maxImageFailureRatio) {
        throw HttpException(
          'Too many species images failed to download ($failed / $totalImages)',
        );
      }

      // ── Phase 3: Compute size & atomically commit install ───────────────
      onProgress(
        FieldGuideProgress(
          phase: FieldGuideDownloadPhase.finalizing,
          fraction: 0.99,
          completedItems: totalImages,
          totalItems: totalImages,
        ),
      );

      final installedBytes = await _directorySizeBytes(staging);
      final manifest = FieldGuideManifest(
        version: _manifestVersion,
        installedAt: DateTime.now().toUtc(),
        imageCount: downloaded,
        skippedImageCount: failed,
        descriptionLocales: extractedLocales,
        installedBytes: installedBytes,
      );

      if (await installed.exists()) {
        await installed.delete(recursive: true);
      }
      await root.create(recursive: true);
      await staging.rename(installed.path);

      // Write manifest.json LAST via atomic rename so interrupted installs
      // are never mistaken for complete.
      final manifestTmp = File(p.join(installed.path, 'manifest.json.tmp'));
      final manifestFinal = File(p.join(installed.path, 'manifest.json'));
      await manifestTmp.writeAsString(jsonEncode(manifest.toJson()));
      await manifestTmp.rename(manifestFinal.path);

      await loadStatus();

      onProgress(
        FieldGuideProgress(
          phase: FieldGuideDownloadPhase.finalizing,
          fraction: 1.0,
          completedItems: totalImages,
          totalItems: totalImages,
        ),
      );

      return manifest;
    } catch (e) {
      // Clean up staging on any failure or cancellation.
      try {
        if (await staging.exists()) {
          await staging.delete(recursive: true);
        }
      } catch (_) {}
      rethrow;
    } finally {
      if (ownsClient) {
        client.close();
      }
    }
  }

  /// Remove all downloaded offline field-guide data and temporary files.
  Future<void> deleteFieldGuide() async {
    _clearMemoryState();
    final root = await _rootDir();
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
  }

  static Future<void> _downloadFileStreaming({
    required http.Client client,
    required String url,
    required File destination,
    required FieldGuideCancelToken cancelToken,
    required void Function(int received, int total) onBytes,
  }) async {
    if (cancelToken.isCancelled) {
      throw const FieldGuideCancelledException();
    }
    final request = http.Request('GET', Uri.parse(url))
      ..headers['User-Agent'] = _userAgent;
    final response = await client.send(request);
    if (response.statusCode != 200) {
      throw HttpException(
        'Failed to download taxonomy archive (HTTP ${response.statusCode})',
        uri: Uri.parse(url),
      );
    }
    final total = response.contentLength ?? 0;
    var received = 0;
    var lastEmitMs = 0;
    final sink = destination.openWrite();
    try {
      await for (final chunk in response.stream) {
        if (cancelToken.isCancelled) {
          throw const FieldGuideCancelledException();
        }
        sink.add(chunk);
        received += chunk.length;
        final now = DateTime.now().millisecondsSinceEpoch;
        if (now - lastEmitMs >= 150) {
          lastEmitMs = now;
          onBytes(received, total);
        }
      }
      await sink.flush();
      onBytes(received, total);
    } finally {
      await sink.close();
    }
  }

  static Future<bool> _downloadSpeciesImage({
    required http.Client client,
    required String url,
    required File destination,
    required FieldGuideCancelToken cancelToken,
  }) async {
    final partFile = File('${destination.path}.part');
    for (var attempt = 0; attempt < 3; attempt++) {
      if (cancelToken.isCancelled) return false;
      try {
        final response = await client
            .get(Uri.parse(url), headers: const {'User-Agent': _userAgent})
            .timeout(const Duration(seconds: 20));
        if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
          await partFile.writeAsBytes(response.bodyBytes, flush: false);
          await partFile.rename(destination.path);
          return true;
        }
        if (response.statusCode == 404 || response.statusCode == 410) {
          return false;
        }
      } catch (_) {
        // Retry transient network errors.
      }
      if (attempt < 2 && !cancelToken.isCancelled) {
        await Future<void>.delayed(Duration(milliseconds: 300 * (attempt + 1)));
      }
    }
    try {
      if (await partFile.exists()) await partFile.delete();
    } catch (_) {}
    return false;
  }

  static Future<int> _directorySizeBytes(Directory dir) async {
    var total = 0;
    if (!await dir.exists()) return 0;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        total += await entity.length();
      }
    }
    return total;
  }
}

/// Runs inside a background isolate: extracts the taxonomy JSON from [zipPath]
/// to disk using streaming I/O, scans each top-level species JSON object one
/// at a time (keeping peak RAM low), and writes gzipped description maps for
/// [locales] into [descriptionsDirPath].
Future<List<String>> _runExtractDescriptionsInIsolate(
  String zipPath,
  String stagingDirPath,
  String descriptionsDirPath,
  List<String> locales,
) {
  return Isolate.run(
    () => _extractDescriptionsFromZip(
      zipPath: zipPath,
      stagingDirPath: stagingDirPath,
      descriptionsDirPath: descriptionsDirPath,
      locales: locales,
    ),
  );
}

Future<List<String>> _extractDescriptionsFromZip({
  required String zipPath,
  required String stagingDirPath,
  required String descriptionsDirPath,
  required List<String> locales,
}) async {
  final jsonOutPath = p.join(stagingDirPath, 'taxonomy.json');
  final inputStream = InputFileStream(zipPath);
  try {
    final archive = ZipDecoder().decodeStream(inputStream);
    ArchiveFile? jsonEntry;
    for (final entry in archive.files) {
      if (entry.isFile && entry.name.toLowerCase().endsWith('.json')) {
        jsonEntry = entry;
        break;
      }
    }
    if (jsonEntry == null) {
      throw const FormatException('Taxonomy ZIP does not contain a JSON file');
    }
    final outStream = OutputFileStream(jsonOutPath);
    try {
      jsonEntry.writeContent(outStream);
    } finally {
      await outStream.close();
    }
  } finally {
    await inputStream.close();
  }

  final maps = <String, Map<String, String>>{
    for (final l in locales) l: <String, String>{},
  };

  final jsonFile = File(jsonOutPath);
  try {
    // Stream-parse top-level JSON objects inside the root array: [ {...}, {...} ]
    var inString = false;
    var escaped = false;
    var braceDepth = 0;
    final objectBuffer = StringBuffer();

    await for (final chunk in jsonFile.openRead().transform(utf8.decoder)) {
      for (var i = 0; i < chunk.length; i++) {
        final cu = chunk.codeUnitAt(i);
        if (braceDepth > 0) {
          objectBuffer.writeCharCode(cu);
        }
        if (inString) {
          if (escaped) {
            escaped = false;
          } else if (cu == 0x5C /* \ */) {
            escaped = true;
          } else if (cu == 0x22 /* " */) {
            inString = false;
          }
          continue;
        }
        if (cu == 0x22 /* " */) {
          inString = true;
        } else if (cu == 0x7B /* { */) {
          if (braceDepth == 0) {
            objectBuffer.clear();
            objectBuffer.writeCharCode(cu);
          }
          braceDepth++;
        } else if (cu == 0x7D /* } */) {
          braceDepth--;
          if (braceDepth == 0) {
            _collectDescriptionsFromObject(objectBuffer.toString(), locales, maps);
            objectBuffer.clear();
          }
        }
      }
    }
  } finally {
    if (await jsonFile.exists()) {
      await jsonFile.delete();
    }
  }

  final written = <String>[];
  for (final l in locales) {
    final map = maps[l]!;
    if (map.isEmpty) continue;
    final raw = utf8.encode(jsonEncode(map));
    final gz = gzip.encode(raw);
    final outFile = File(p.join(descriptionsDirPath, 'descriptions_$l.json.gz'));
    await outFile.writeAsBytes(gz, flush: true);
    written.add(l);
  }
  return written;
}

void _collectDescriptionsFromObject(
  String rawObject,
  List<String> locales,
  Map<String, Map<String, String>> out,
) {
  try {
    final decoded = jsonDecode(rawObject);
    if (decoded is! Map<String, dynamic>) return;
    final sci = decoded['scientific_name'];
    if (sci is! String || sci.isEmpty) return;
    final descs = decoded['descriptions'];
    if (descs is! Map) return;
    for (final l in locales) {
      var val = descs[l];
      if ((val == null || (val is String && val.trim().isEmpty)) && l == 'zh') {
        val = descs['zh-CN'];
      }
      if (val is String) {
        final trimmed = val.trim();
        if (trimmed.isNotEmpty) {
          out[l]![sci] = trimmed;
        }
      }
    }
  } catch (_) {
    // Skip any malformed record rather than aborting the whole archive.
  }
}
