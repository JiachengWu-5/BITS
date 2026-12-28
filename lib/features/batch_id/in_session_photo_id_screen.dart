// =============================================================================
// In-Session Photo ID Screen — Mic-safe camera capture + instant OSEA ID
// =============================================================================
//
// Opened directly from an active Survey, Live, or Point Count session so the
// user can snap and identify a bird without leaving or interrupting audio
// recording, BirdNET inference, or GPS track logging.
//
// CRITICAL: The camera is always initialized with `enableAudio: false` so it
// never clashes with the active microphone capture pipeline.
// =============================================================================

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../shared/services/media_save_service.dart';
import '../../shared/utils/app_icons.dart';
import '../../shared/utils/uuid.dart';
import '../explore/widgets/species_info_overlay.dart';
import '../history/session_review_screen.dart';
import '../live/live_session.dart';
import 'batch_detail_screen.dart';
import 'batch_id_controller.dart';
import '../../l10n/app_localizations.dart';
import 'batch_record.dart';
import 'candidate_comparison.dart';
import 'batch_store.dart';
import 'osea_image_engine.dart';
import 'region_distribution.dart';
import 'visual_geo_prior.dart';

/// One confirmed bird species to log into the active session.
class InSessionPhotoHit {
  const InSessionPhotoHit({
    required this.scientificName,
    required this.commonName,
    required this.confidence,
    this.userSpecified = false,
  });

  final String scientificName;
  final String commonName;
  final double confidence;
  final bool userSpecified;
}

/// Result returned when the user confirms an in-session photo observation.
class InSessionPhotoIdResult {
  const InSessionPhotoIdResult({
    required this.hits,
    required this.photoPath,
    this.capturedAt,
    this.latitude,
    this.longitude,
  });

  final List<InSessionPhotoHit> hits;
  final String photoPath;
  final DateTime? capturedAt;
  final double? latitude;
  final double? longitude;
}

/// Pure testable helpers for [InSessionPhotoIdScreen].
abstract final class InSessionPhotoIdHelper {
  static const String thresholdPrefKey = 'batch_id_confidence_threshold';
  static const double defaultThreshold = 0.5;

  static String buildPhotoFileName(DateTime stamp) {
    String two(int v) => v.toString().padLeft(2, '0');
    String three(int v) => v.toString().padLeft(3, '0');
    return 'photo_${stamp.year}${two(stamp.month)}${two(stamp.day)}'
        '_${two(stamp.hour)}${two(stamp.minute)}${two(stamp.second)}'
        '_${three(stamp.millisecond)}.jpg';
  }

  /// Use one selection for the session, album, annotation painter and exports.
  /// Multiple checked boxes of the same species remain visible on the photo.
  static ({
    List<InSessionPhotoHit> hits,
    List<BatchSpeciesHit> species,
    OseaImageResult photo,
  })
  confirmedSelection({
    required List<BatchDetection> detections,
    required Iterable<int> checked,
    required Map<int, int> choices,
    required Iterable<InSessionPhotoHit> manual,
  }) {
    final boxes = <BatchDetection>[];
    final species = <String, BatchSpeciesHit>{};
    final hits = <String, InSessionPhotoHit>{};
    for (final i in checked) {
      if (i < 0 || i >= detections.length) continue;
      final d = detections[i];
      final choice = choices[i] ?? 0;
      if (choice < 0 || choice >= d.hits.length) continue;
      final h = d.hits[choice];
      final key = h.scientificName;
      if (key.isEmpty) continue;
      boxes.add(d.withChoice(choice));
      if (species.containsKey(key) &&
          species[key]!.confidence >= h.confidence) {
        continue;
      }
      species[key] = h;
      hits[key] = InSessionPhotoHit(
        scientificName: key,
        commonName: h.displayName,
        confidence: h.confidence,
      );
    }
    for (final h in manual) {
      final key = h.scientificName.isEmpty ? h.commonName : h.scientificName;
      if (key.isEmpty || hits.containsKey(key)) continue;
      hits[key] = h;
      species[key] = BatchSpeciesHit(
        scientificName: h.scientificName,
        commonNameEn: h.commonName,
        commonNameZh: '',
        confidence: h.confidence,
        isManual: true,
      );
    }
    final names = species.values.toList()
      ..sort((a, b) => b.confidence.compareTo(a.confidence));
    return (
      hits: hits.values.toList(),
      species: names,
      photo: OseaImageResult(detected: boxes.isNotEmpty, detections: boxes),
    );
  }

  /// Returns deduplicated species hits from [result] keeping the highest
  /// confidence detection per scientific name, sorted descending.
  static List<InSessionPhotoHit> defaultSelectedHits(
    OseaImageResult result, {
    double threshold = 0.0,
  }) {
    if (!result.detected || result.detections.isEmpty) return const [];
    final bestBySci = <String, InSessionPhotoHit>{};
    for (final det in result.detections) {
      final hit = det.bestHit;
      if (hit == null || hit.scientificName.isEmpty) continue;
      if (hit.confidence < threshold) continue;
      final existing = bestBySci[hit.scientificName];
      if (existing == null || hit.confidence > existing.confidence) {
        bestBySci[hit.scientificName] = InSessionPhotoHit(
          scientificName: hit.scientificName,
          commonName: hit.displayName,
          confidence: hit.confidence,
        );
      }
    }
    final list = bestBySci.values.toList()
      ..sort((a, b) => b.confidence.compareTo(a.confidence));
    return list;
  }

  /// Default selection for review: all unique detected species meeting
  /// [threshold], or the single highest-confidence bird if all fell below it.
  static List<InSessionPhotoHit> initialReviewSelection(
    OseaImageResult result, {
    required double threshold,
  }) {
    final above = defaultSelectedHits(result, threshold: threshold);
    if (above.isNotEmpty) return above;
    final all = defaultSelectedHits(result);
    if (all.isEmpty) return const [];
    return [all.first];
  }
}

/// Camera capture + offline visual bird ID screen that runs safely alongside
/// an active Survey, Live, or Point Count audio session.
class InSessionPhotoIdScreen extends ConsumerStatefulWidget {
  const InSessionPhotoIdScreen({
    super.key,
    this.sessionId,
    this.latitude,
    this.longitude,
    this.statusBannerText = '录音与轨迹记录正在后台持续运行',
    this.sessionStart,
    this.existingDetections = const [],
  });

  /// Active session ID; when set, confirmed photos are saved inside
  /// `<appDocs>/recordings/<sessionId>/photos/` for portable persistence.
  final String? sessionId;

  /// Active session coordinates used for spatiotemporal prior weighting.
  final double? latitude;
  final double? longitude;

  /// Subtle status banner reassuring the user that recording is uninterrupted.
  final String statusBannerText;

  /// Optional session start time forwarded to [AddSpeciesOverlay] if the user
  /// picks a species manually.
  final DateTime? sessionStart;

  /// Existing session detections forwarded to [AddSpeciesOverlay].
  final List<DetectionRecord> existingDetections;

  @override
  ConsumerState<InSessionPhotoIdScreen> createState() =>
      _InSessionPhotoIdScreenState();
}

class _InSessionPhotoIdScreenState extends ConsumerState<InSessionPhotoIdScreen>
    with WidgetsBindingObserver {
  CameraController? _camera;
  List<CameraDescription> _cameras = const [];
  int _cameraIndex = 0;
  FlashMode _flashMode = FlashMode.off;

  final OseaImageEngine _engine = OseaImageEngine();
  final VisualGeoPrior _geoPrior = VisualGeoPrior();
  bool _engineReady = false;
  bool _geoPriorApplied = false;
  double _threshold = InSessionPhotoIdHelper.defaultThreshold;

  bool _initializing = true;
  bool _capturing = false;
  bool _identifying = false;
  bool _confirming = false;
  bool _savingGallery = false;
  String? _error;

  // Pinch zoom state.
  double _minZoom = 1.0;
  double _maxZoom = 1.0;
  double _zoom = 1.0;
  double _zoomAtScaleStart = 1.0;
  double? _pendingZoom;
  bool _zoomApplying = false;

  // Captured photo & identification review state.
  Uint8List? _capturedBytes;
  String? _capturedTempPath;
  DateTime? _capturedAt;
  OseaImageResult? _result;
  // User-chosen candidate index per detection box (defaults to 0 = top-1).
  final Map<int, int> _chosenCandidateIndex = {};
  // Selected detection box indices to log into the session.
  final Set<int> _selectedBoxIndices = {};
  // Extra manually picked species attached to this photo.
  final List<InSessionPhotoHit> _manualHits = [];
  bool _tempCommitted = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initialize();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final c = _camera;
    if (c == null || !c.value.isInitialized) return;
    if (state == AppLifecycleState.inactive) {
      // Only pause preview rather than disposing on transient inactive states.
      unawaited(c.pausePreview().catchError((_) {}));
    } else if (state == AppLifecycleState.resumed && _capturedBytes == null) {
      unawaited(c.resumePreview().catchError((_) {}));
    }
  }

  Future<void> _initialize() async {
    try {
      await Future.wait([
        _loadThreshold(),
        _setupCamera(),
        _setupEngineAndPrior(),
      ]);
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _initializing = false;
        });
      }
    }
  }

  Future<void> _loadThreshold() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = prefs.getDouble(InSessionPhotoIdHelper.thresholdPrefKey);
      if (v != null && mounted) {
        _threshold = v.clamp(0.0, 1.0).toDouble();
      }
    } catch (_) {}
  }

  Future<void> _setupEngineAndPrior() async {
    await _engine.load();
    _engineReady = true;
    final lat = widget.latitude;
    final lng = widget.longitude;
    if (lat != null && lng != null) {
      try {
        final bonuses = await _geoPrior.bonusesFor(
          lat: lat,
          lng: lng,
          dateTime: DateTime.now(),
          priorType: GeoPriorType.spatiotemporal,
        );
        if (bonuses != null && bonuses.isNotEmpty) {
          _engine.classPriorBonuses = bonuses;
          if (mounted) setState(() => _geoPriorApplied = true);
        }
      } catch (e) {
        debugPrint('[InSessionPhotoId] geo prior unavailable: $e');
      }
    }
  }

  Future<void> _setupCamera() async {
    _cameras = await availableCameras();
    if (_cameras.isEmpty) {
      throw Exception('没有可用的摄像头');
    }
    final back = _cameras.indexWhere(
      (c) => c.lensDirection == CameraLensDirection.back,
    );
    _cameraIndex = back >= 0 ? back : 0;
    await _startCameraAtIndex(_cameraIndex);
  }

  Future<void> _startCameraAtIndex(int index) async {
    final old = _camera;
    _camera = null;
    if (old != null) {
      try {
        await old.dispose();
      } catch (_) {}
    }

    CameraController? initialized;
    Object? lastError;
    for (final preset in const [
      ResolutionPreset.veryHigh,
      ResolutionPreset.high,
      ResolutionPreset.medium,
    ]) {
      // CRITICAL: enableAudio MUST stay false so the active Survey / Live /
      // Point Count microphone capture keeps running completely uninterrupted.
      final candidate = CameraController(
        _cameras[index],
        preset,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.jpeg,
      );
      try {
        await candidate.initialize();
        initialized = candidate;
        break;
      } catch (e) {
        lastError = e;
        try {
          await candidate.dispose();
        } catch (_) {}
      }
    }
    if (initialized == null) {
      throw lastError ?? Exception('无法初始化摄像头');
    }
    try {
      await initialized.setFlashMode(_flashMode);
    } catch (_) {}
    await _loadZoomRange(initialized);
    if (!mounted) {
      await initialized.dispose();
      return;
    }
    setState(() {
      _camera = initialized;
      _initializing = false;
      _error = null;
    });
  }

  Future<void> _loadZoomRange(CameraController controller) async {
    try {
      _minZoom = await controller.getMinZoomLevel();
      _maxZoom = await controller.getMaxZoomLevel();
    } catch (_) {
      _minZoom = 1.0;
      _maxZoom = 1.0;
    }
    if (_maxZoom < _minZoom) _maxZoom = _minZoom;
    _zoom = 1.0.clamp(_minZoom, _maxZoom).toDouble();
  }

  void _onScaleStart(ScaleStartDetails details) {
    _zoomAtScaleStart = _zoom;
  }

  void _onScaleUpdate(ScaleUpdateDetails details) {
    if (details.pointerCount < 2) return;
    final target =
        (_zoomAtScaleStart * details.scale).clamp(_minZoom, _maxZoom).toDouble();
    if ((target - _zoom).abs() < 0.01) return;
    setState(() => _zoom = target);
    _pendingZoom = target;
    _applyPendingZoom();
  }

  Future<void> _applyPendingZoom() async {
    if (_zoomApplying) return;
    _zoomApplying = true;
    try {
      while (_pendingZoom != null) {
        final z = _pendingZoom!;
        _pendingZoom = null;
        final c = _camera;
        if (c == null || !c.value.isInitialized) break;
        try {
          await c.setZoomLevel(z);
        } catch (_) {}
      }
    } finally {
      _zoomApplying = false;
    }
  }

  Future<void> _onTapToFocus(
    TapUpDetails details,
    BoxConstraints constraints,
  ) async {
    final c = _camera;
    if (c == null || !c.value.isInitialized) return;
    if (constraints.maxWidth <= 0 || constraints.maxHeight <= 0) return;
    final point = Offset(
      (details.localPosition.dx / constraints.maxWidth).clamp(0.0, 1.0),
      (details.localPosition.dy / constraints.maxHeight).clamp(0.0, 1.0),
    );
    try {
      await c.setFocusPoint(point);
      await c.setExposurePoint(point);
    } catch (_) {}
  }

  Future<void> _cycleFlash() async {
    final next = switch (_flashMode) {
      FlashMode.off => FlashMode.auto,
      FlashMode.auto => FlashMode.always,
      _ => FlashMode.off,
    };
    setState(() => _flashMode = next);
    final c = _camera;
    if (c != null && c.value.isInitialized) {
      try {
        await c.setFlashMode(next);
      } catch (_) {}
    }
  }

  Future<void> _switchCamera() async {
    if (_cameras.length < 2 || _capturing || _identifying) return;
    final nextIndex = (_cameraIndex + 1) % _cameras.length;
    setState(() {
      _cameraIndex = nextIndex;
      _initializing = true;
    });
    try {
      await _startCameraAtIndex(nextIndex);
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _initializing = false;
        });
      }
    }
  }

  Future<void> _takeAndIdentify() async {
    final c = _camera;
    if (c == null || !c.value.isInitialized || _capturing || _identifying) {
      return;
    }
    setState(() {
      _capturing = true;
      _identifying = true;
      _error = null;
    });
    try {
      final stamp = DateTime.now();
      final shot = await c.takePicture();
      final bytes = await shot.readAsBytes();
      // Pause preview while reviewing/identifying to save battery & heat.
      try {
        await c.pausePreview();
      } catch (_) {}

      final tempDir = await getTemporaryDirectory();
      final tempPath =
          '${tempDir.path}/${InSessionPhotoIdHelper.buildPhotoFileName(stamp)}';
      await File(tempPath).writeAsBytes(bytes, flush: true);

      if (!mounted) return;
      setState(() {
        _capturedBytes = bytes;
        _capturedTempPath = tempPath;
        _capturedAt = stamp;
        _capturing = false;
        _result = null;
        _chosenCandidateIndex.clear();
        _selectedBoxIndices.clear();
        _manualHits.clear();
      });

      if (!_engineReady) {
        await _engine.load();
        _engineReady = true;
      }
      final result = await _engine.identify(bytes);
      if (!mounted) return;

      final selected = <int>{};
      if (result.detected && result.detections.isNotEmpty) {
        final seenSci = <String>{};
        for (var i = 0; i < result.detections.length; i++) {
          final hit = result.detections[i].bestHit;
          if (hit == null || hit.scientificName.isEmpty) continue;
          if (hit.confidence >= _threshold &&
              seenSci.add(hit.scientificName)) {
            selected.add(i);
          }
        }
        if (selected.isEmpty) {
          var bestIdx = 0;
          var bestConf = -1.0;
          for (var i = 0; i < result.detections.length; i++) {
            final conf = result.detections[i].confidence;
            if (conf > bestConf) {
              bestConf = conf;
              bestIdx = i;
            }
          }
          selected.add(bestIdx);
        }
      }

      setState(() {
        _result = result;
        _selectedBoxIndices
          ..clear()
          ..addAll(selected);
        _identifying = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _capturing = false;
          _identifying = false;
          _error = '拍照或识别失败：$e';
        });
      }
    }
  }

  Future<void> _retake() async {
    final oldTemp = _capturedTempPath;
    setState(() {
      _capturedBytes = null;
      _capturedTempPath = null;
      _capturedAt = null;
      _result = null;
      _chosenCandidateIndex.clear();
      _selectedBoxIndices.clear();
      _manualHits.clear();
      _identifying = false;
      _error = null;
    });
    if (oldTemp != null) {
      try {
        final f = File(oldTemp);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    final c = _camera;
    if (c != null && c.value.isInitialized) {
      try {
        await c.resumePreview();
      } catch (_) {}
    }
  }

  Future<void> _saveCurrentToGallery() async {
    final tempPath = _capturedTempPath;
    if (tempPath == null || _savingGallery) return;
    setState(() => _savingGallery = true);
    try {
      final saved = await MediaSaveService.saveFile(
        tempPath,
        mimeType: 'image/jpeg',
        subfolder: 'BITS',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存到相册：$saved')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _savingGallery = false);
    }
  }

  Future<void> _pickManualSpecies() async {
    final start = widget.sessionStart ?? DateTime.now();
    final posSec =
        (_capturedAt ?? DateTime.now()).difference(start).inMilliseconds /
        1000.0;
    final picked = await Navigator.of(context).push<AddSpeciesResult>(
      MaterialPageRoute(
        builder: (_) => AddSpeciesOverlay(
          sessionStart: start,
          positionSec: posSec,
          existingDetections: widget.existingDetections,
          initialMode: AddSpeciesInsertMode.atTimestamp,
          lockMode: true,
          titleOverride: '手动选择物种',
        ),
        fullscreenDialog: true,
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _manualHits.removeWhere(
        (h) =>
            h.scientificName == picked.scientificName &&
            h.commonName == picked.commonName,
      );
      _manualHits.add(
        InSessionPhotoHit(
          scientificName: picked.scientificName,
          commonName: picked.commonName,
          confidence: 1.0,
          userSpecified: picked.userSpecified,
        ),
      );
    });
  }

  ({
    List<InSessionPhotoHit> hits,
    List<BatchSpeciesHit> species,
    OseaImageResult photo,
  })
  _selection() => InSessionPhotoIdHelper.confirmedSelection(
    detections: _result?.detections ?? const [],
    checked: _selectedBoxIndices,
    choices: _chosenCandidateIndex,
    manual: _manualHits,
  );

  Future<void> _confirmAndReturn() async {
    final bytes = _capturedBytes;
    final selection = _selection();
    final hits = selection.hits;
    if (bytes == null || hits.isEmpty || _confirming) return;
    setState(() => _confirming = true);
    try {
      final dir = await getApplicationDocumentsDirectory();
      final stamp = _capturedAt ?? DateTime.now();
      final fileName = InSessionPhotoIdHelper.buildPhotoFileName(stamp);
      final sessionId = widget.sessionId;
      final targetDirPath = (sessionId != null && sessionId.isNotEmpty)
          ? '${dir.path}/recordings/$sessionId/photos'
          : '${dir.path}/live_sightings';
      final targetDir = Directory(targetDirPath);
      await targetDir.create(recursive: true);
      final sessionPhotoPath = '${targetDir.path}/$fileName';
      await File(sessionPhotoPath).writeAsBytes(bytes, flush: true);

      // Best-effort copy into BatchStore so the photo also appears in the
      // user's personal batch album / footprint map without risking the
      // active session record if storage fails.
      try {
        final sightingDir = Directory('${dir.path}/live_sightings');
        await sightingDir.create(recursive: true);
        final batchName = 'session_$fileName';
        final batchPath = '${sightingDir.path}/$batchName';
        await File(batchPath).writeAsBytes(bytes, flush: true);
        final record = BatchIdController.recordFromImageResult(
          selection.photo,
          confirmedSpecies: selection.species,
          id: generateUuidV4(),
          sourcePath: batchPath,
          sourceName: batchName,
          analyzedAt: stamp,
          captureTime: stamp,
          latitude: widget.latitude,
          longitude: widget.longitude,
          regionFilterApplied: _geoPriorApplied,
          regionLatitude: widget.latitude,
          regionLongitude: widget.longitude,
          regionLabel: _geoPriorApplied ? '轨迹时空先验' : null,
        );
        final store = await BatchStore.open();
        await store.addAll([record]);
      } catch (e) {
        debugPrint('[InSessionPhotoId] BatchStore write skipped: $e');
      }

      _tempCommitted = true;
      final tempPath = _capturedTempPath;
      if (tempPath != null) {
        try {
          final f = File(tempPath);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }

      if (!mounted) return;
      Navigator.of(context).pop(
        InSessionPhotoIdResult(
          hits: hits,
          photoPath: sessionPhotoPath,
          capturedAt: stamp,
          latitude: widget.latitude,
          longitude: widget.longitude,
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _confirming = false;
          _error = '写入照片失败：$e';
        });
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final tempPath = _capturedTempPath;
    if (!_tempCommitted && tempPath != null) {
      try {
        final f = File(tempPath);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
    final c = _camera;
    _camera = null;
    if (c != null) {
      unawaited(c.dispose().catchError((_) {}));
    }
    unawaited(_engine.dispose().catchError((_) {}));
    unawaited(_geoPrior.dispose().catchError((_) {}));
    super.dispose();
  }

  IconData get _flashIcon => switch (_flashMode) {
        FlashMode.auto => AppIcons.flashAuto,
        FlashMode.always => AppIcons.flashOn,
        _ => AppIcons.flashOff,
      };

  @override
  Widget build(BuildContext context) {
    if (_capturedTempPath != null) {
      return _buildReviewScaffold(context);
    }
    return _buildCameraScaffold(context);
  }

  Widget _buildCameraScaffold(BuildContext context) {
    final c = _camera;
    final hasPreview = !_initializing && c != null && c.value.isInitialized;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (hasPreview)
              LayoutBuilder(
                builder: (context, constraints) => GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onScaleStart: _onScaleStart,
                  onScaleUpdate: _onScaleUpdate,
                  onTapUp: (d) => _onTapToFocus(d, constraints),
                  child: Center(
                    child: CameraPreview(c),
                  ),
                ),
              )
            else if (_error != null)
              Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        AppIcons.errorOutline,
                        color: Colors.white70,
                        size: 40,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        _error!,
                        style: const TextStyle(color: Colors.white),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('返回'),
                      ),
                    ],
                  ),
                ),
              )
            else
              const Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),

            // Top overlay bar: back | recording status pill | flash | switch
            Positioned(
              top: 8,
              left: 8,
              right: 8,
              child: Row(
                children: [
                  _CircleActionButton(
                    icon: AppIcons.arrowBackRounded,
                    tooltip: '返回',
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.58),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 8,
                              height: 8,
                              decoration: const BoxDecoration(
                                color: Color(0xFF4ADE80),
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                widget.statusBannerText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _CircleActionButton(
                    icon: _flashIcon,
                    tooltip: '闪光灯',
                    onPressed: hasPreview ? _cycleFlash : null,
                  ),
                  if (_cameras.length >= 2) ...[
                    const SizedBox(width: 6),
                    _CircleActionButton(
                      icon: AppIcons.cameraSwitch,
                      tooltip: '切换镜头',
                      onPressed: hasPreview ? _switchCamera : null,
                    ),
                  ],
                ],
              ),
            ),

            // Geo prior & zoom indicator chips.
            Positioned(
              left: 12,
              right: 12,
              bottom: 112,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (_geoPriorApplied)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            AppIcons.locationOn,
                            size: 13,
                            color: Color(0xFF93C5FD),
                          ),
                          SizedBox(width: 4),
                          Text(
                            '时空先验已启用',
                            style: TextStyle(color: Colors.white, fontSize: 11),
                          ),
                        ],
                      ),
                    ),
                  if (_geoPriorApplied && (_zoom - 1.0).abs() > 0.05)
                    const SizedBox(width: 8),
                  if ((_zoom - 1.0).abs() > 0.05)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        '${_zoom.toStringAsFixed(1)}×',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                ],
              ),
            ),

            // Bottom shutter bar.
            Positioned(
              left: 0,
              right: 0,
              bottom: 24,
              child: Center(
                child: GestureDetector(
                  onTap: hasPreview && !_capturing ? _takeAndIdentify : null,
                  child: Container(
                    width: 72,
                    height: 72,
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white, width: 3.5),
                    ),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: hasPreview && !_capturing
                            ? Colors.white
                            : Colors.white54,
                      ),
                      child: _capturing
                          ? const Padding(
                              padding: EdgeInsets.all(18),
                              child: CircularProgressIndicator(
                                strokeWidth: 2.5,
                                color: Colors.black87,
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildReviewScaffold(BuildContext context) {
    final theme = Theme.of(context);
    final result = _result;
    final confirmedHits = _selection().hits;
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    final photoPane = ColoredBox(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          PhotoWithBoxes(
            path: _capturedTempPath!,
            detections: result?.detections ?? const [],
            threshold: _threshold,
          ),
          if (_identifying)
            Container(
              color: Colors.black45,
              child: const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(color: Colors.white),
                    SizedBox(height: 12),
                    Text(
                      '正在离线识鸟...',
                      style: TextStyle(color: Colors.white, fontSize: 14),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );

    final controlPane = SafeArea(
      top: false,
      child: Column(
        children: [
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Text(
                _error!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
          Expanded(
            child: _identifying
                ? const Center(
                    child: Text('正在分析照片中的鸟类...'),
                  )
                : ListView(
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                    children: [
                      if (result != null &&
                          result.detected &&
                          result.detections.isNotEmpty) ...[
                        Text(
                          '识别结果（勾选要记入当前记录的鸟种）',
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 6),
                        for (var i = 0; i < result.detections.length; i++)
                          _buildDetectionCard(theme, i, result.detections[i]),
                      ] else ...[
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                AppIcons.searchOff,
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                              const SizedBox(width: 10),
                              const Expanded(
                                child: Text(
                                  '未自动检测到鸟类，可重拍或手动选择物种附带此照片。',
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      if (_manualHits.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        for (final m in _manualHits)
                          Card(
                            margin: const EdgeInsets.only(bottom: 6),
                            child: ListTile(
                              dense: true,
                              leading: Icon(
                                AppIcons.checkCircle,
                                color: theme.colorScheme.primary,
                              ),
                              title: Text(m.commonName),
                              subtitle: m.scientificName.isEmpty
                                  ? null
                                  : Text(m.scientificName),
                              trailing: IconButton(
                                icon: const Icon(AppIcons.close, size: 18),
                                tooltip: '移除',
                                onPressed: () => setState(
                                  () => _manualHits.remove(m),
                                ),
                              ),
                            ),
                          ),
                      ],
                      const SizedBox(height: 4),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: _pickManualSpecies,
                          icon: const Icon(AppIcons.addCircleOutline, size: 18),
                          label: Text(
                            result != null && result.detected
                                ? '手动选择其他物种'
                                : '手动选择物种',
                          ),
                        ),
                      ),
                    ],
                  ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: _confirming ? null : _retake,
                    child: const Text('重拍'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 2,
                  child: FilledButton.icon(
                    onPressed:
                        (!_identifying && !_confirming && confirmedHits.isNotEmpty)
                            ? _confirmAndReturn
                            : null,
                    icon: _confirming
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(AppIcons.checkRounded),
                    label: Text(
                      confirmedHits.length > 1
                          ? '记入本次记录（${confirmedHits.length}）'
                          : '记入本次记录',
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(AppIcons.arrowBackRounded),
          tooltip: '重拍',
          onPressed: _confirming ? null : _retake,
        ),
        title: Text(
          _geoPriorApplied ? '确认鸟种（时空先验）' : '确认鸟种',
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            icon: _savingGallery
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(AppIcons.download),
            tooltip: '保存到相册',
            onPressed: _savingGallery ? null : _saveCurrentToGallery,
          ),
        ],
      ),
      body: isLandscape
          ? Row(
              children: [
                Expanded(flex: 3, child: photoPane),
                Expanded(flex: 2, child: controlPane),
              ],
            )
          : Column(
              children: [
                Expanded(flex: 3, child: photoPane),
                Expanded(flex: 2, child: controlPane),
              ],
            ),
    );
  }

  Widget _buildDetectionCard(
    ThemeData theme,
    int boxIndex,
    BatchDetection detection,
  ) {
    final hits = detection.hits;
    if (hits.isEmpty) return const SizedBox.shrink();
    final chosenIdx = (_chosenCandidateIndex[boxIndex] ?? 0).clamp(
      0,
      hits.length - 1,
    );
    final chosen = hits[chosenIdx];
    final selected = _selectedBoxIndices.contains(boxIndex);
    final pct = (chosen.confidence * 100).toStringAsFixed(0);
    final belowThreshold = chosen.confidence < _threshold;

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Checkbox(
                  value: selected,
                  onChanged: (v) => setState(() {
                    if (v == true) {
                      _selectedBoxIndices.add(boxIndex);
                    } else {
                      _selectedBoxIndices.remove(boxIndex);
                    }
                  }),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${chosen.displayName}  $pct%'
                        '${belowThreshold ? '（低于门槛）' : ''}',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        chosen.scientificName,
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontStyle: FontStyle.italic,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(AppIcons.infoOutline, size: 20),
                  tooltip: '查看图鉴',
                  onPressed: () => SpeciesInfoOverlay.show(
                    context,
                    ref,
                    scientificName: chosen.scientificName,
                    commonName: chosen.displayName,
                  ),
                ),
              ],
            ),
            if (_capturedTempPath != null)
              TextButton.icon(
                icon: const Icon(AppIcons.menuBook),
                label: Text(AppLocalizations.of(context)!.reviewCompare),
                onPressed: () async {
                  final index = await CandidateComparison(
                    subject: AlbumPhoto(
                      path: _capturedTempPath!,
                      box: detection,
                      maxSide: 1440,
                    ),
                    candidates: hits,
                    sourcePath: _capturedTempPath,
                    initial: chosenIdx,
                    allowChoice: true,
                  ).open(context);
                  if (mounted && index != null) {
                    setState(() {
                      _chosenCandidateIndex[boxIndex] = index;
                      _selectedBoxIndices.add(boxIndex);
                    });
                  }
                },
              ),
            if (hits.length > 1)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 2, 8, 4),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (var hi = 0; hi < hits.length && hi < 5; hi++)
                      ChoiceChip(
                        label: Text(
                          '${hits[hi].displayName} '
                          '${(hits[hi].confidence * 100).toStringAsFixed(0)}%',
                          style: const TextStyle(fontSize: 11),
                        ),
                        selected: hi == chosenIdx,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) => setState(() {
                          _chosenCandidateIndex[boxIndex] = hi;
                          _selectedBoxIndices.add(boxIndex);
                        }),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _CircleActionButton extends StatelessWidget {
  const _CircleActionButton({
    required this.icon,
    required this.tooltip,
    this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.black.withValues(alpha: 0.55),
      shape: const CircleBorder(),
      child: IconButton(
        icon: Icon(icon, color: Colors.white, size: 22),
        tooltip: tooltip,
        onPressed: onPressed,
      ),
    );
  }
}
