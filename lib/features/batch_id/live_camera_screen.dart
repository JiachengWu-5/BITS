import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../shared/utils/uuid.dart';
import '../history/services/share_file_params.dart';
import '../../shared/providers/detection_label_style_provider.dart';
import '../../shared/services/media_save_service.dart';
import '../../shared/widgets/detection_label_style_toggle.dart';
import '../../shared/widgets/in_app_video_player.dart';
import '../explore/widgets/species_info_overlay.dart';
import 'batch_detail_screen.dart';
import 'batch_id_controller.dart';
import 'batch_record.dart';
import 'batch_store.dart';
import 'live_detection_scheduler.dart';
import 'live_frame_preprocessor.dart';
import 'live_recording_labeler.dart';
import 'osea_image_engine.dart';
import 'phone_query.dart';
import 'region_distribution.dart';
import 'visual_geo_prior.dart';

/// Real-time camera identification: SSD primary + YOLOv10n fallback bird detection + OSEA classification on
/// preview frames, throttled to a few inferences per second. Frames arriving
/// while an inference is running are dropped.
class LiveCameraScreen extends ConsumerStatefulWidget {
  const LiveCameraScreen({
    super.key,
    required this.threshold,
    this.regionMode = RegionFilterMode.followSettings,
    this.manualLat,
    this.manualLng,
  });

  final double threshold;
  final RegionFilterMode regionMode;
  final double? manualLat;
  final double? manualLng;

  @override
  ConsumerState<LiveCameraScreen> createState() => _LiveCameraScreenState();
}

class _LiveCameraScreenState extends ConsumerState<LiveCameraScreen>
    with WidgetsBindingObserver {
  CameraController? _camera;
  List<CameraDescription> _cameras = const [];
  int _cameraIndex = 0;
  final OseaImageEngine _engine = OseaImageEngine();
  final LiveFramePreprocessor _preprocessor = LiveFramePreprocessor();
  final LiveDetectionScheduler _scheduler = LiveDetectionScheduler();
  final VisualGeoPrior _geoPrior = VisualGeoPrior();
  String _regionLabel = '地区筛选：关';
  String? _error;
  bool _initializing = true;

  bool _busy = false;
  bool _paused = false;
  DateTime _lastStart = DateTime.fromMillisecondsSinceEpoch(0);
  /// Target about 5 fps: start a new frame at most every 200 ms (frames that
  /// arrive while one is being processed are dropped).
  static const Duration minInterval = Duration(milliseconds: 200);
  /// Adaptive minimum interval managed by [_scheduler] (slows on static empty
  /// scenes and enforces a short thermal cooldown after heavy frames).
  Duration _currentMinInterval = minInterval;
  Uint8List? _prevLumaGrid;

  /// Target longest side passed to the primary SSD detector on live frames.
  static const int _liveDetectorMaxSide = 320;
  String _lastStage = '-';
  int _lastBoxes = 0;

  List<BatchDetection> _detections = const [];
  Size? _analyzedSize; // upright frame size the boxes refer to
  double _lastMs = 0;
  double _avgMs = 0;
  int _frames = 0;
  bool _saving = false;
  String? _savedMessage;

  // Pinch zoom, like the phone camera.
  double _minZoom = 1.0;
  double _maxZoom = 1.0;
  double _zoom = 1.0;
  double _zoomAtScaleStart = 1.0;
  double? _pendingZoom;
  bool _zoomApplying = false;

  // Video recording.
  bool _recording = false;
  bool _recordBusy = false;
  DateTime? _recordStartedAt;
  Timer? _recordTicker;

  /// Recording choice: false = raw camera video (default, previous
  /// behaviour), true = burn the boxes and labels shown on the preview into
  /// the saved video. Remembered between sessions.
  static const String _kRecordLabeledKey = 'live_record_with_labels';
  bool _recordLabeled = false;
  /// Choice locked in when the current recording started.
  bool _recordingLabeled = false;
  final List<LiveOverlaySample> _overlayLog = [];
  final Stopwatch _recordClock = Stopwatch();
  final GlobalKey _previewKey = GlobalKey();
  Size _previewLogicalSize = Size.zero;
  bool _labeling = false;
  double _labelProgress = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_initRegion());
    });
    WidgetsBinding.instance.addObserver(this);
    _loadRecordChoice();
    _setup();
  }

  Future<void> _loadRecordChoice() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = prefs.getBool(_kRecordLabeledKey) ?? false;
      if (mounted) setState(() => _recordLabeled = v);
    } catch (_) {}
  }

  Future<void> _setRecordChoice(bool labeled) async {
    if (_recording || _recordBusy || _labeling) return;
    setState(() => _recordLabeled = labeled);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kRecordLabeledKey, labeled);
    } catch (_) {}
  }

  void _logOverlay(List<BatchDetection> detections, DetectionLabelStyle style) {
    if (!_recording || !_recordingLabeled) return;
    _overlayLog.add(LiveOverlaySample(
      timeUs: _recordClock.elapsedMicroseconds,
      detections: List<BatchDetection>.of(detections),
      style: style,
    ));
  }

  Future<void> _setup() async {
    try {
      await _engine.load();
      _cameras = await availableCameras();
      if (_cameras.isEmpty) {
        throw Exception('没有可用的摄像头');
      }
      final back = _cameras.indexWhere(
          (c) => c.lensDirection == CameraLensDirection.back);
      _cameraIndex = back >= 0 ? back : 0;
      await _startCamera();
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _initializing = false;
        });
      }
    }
  }

  Future<void> _startCamera() async {
    // Prefer 1080p (veryHigh) so recorded videos match native camera sharpness;
    // live frame preprocessing caps AI input to uprightMaxSide=960 to stay cool.
    CameraController? initialized;
    Object? lastError;
    for (final preset in const [
      ResolutionPreset.veryHigh,
      ResolutionPreset.high,
      ResolutionPreset.medium,
    ]) {
      final candidate = CameraController(
        _cameras[_cameraIndex],
        preset,
        enableAudio: true,
        imageFormatGroup: ImageFormatGroup.yuv420,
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
    final controller = initialized;
    await controller.startImageStream(_onFrame);
    await _loadZoomRange(controller);
    if (!mounted) {
      await controller.dispose();
      return;
    }
    setState(() {
      _camera = controller;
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

  /// Applies the newest requested zoom; requests arriving while one is in
  /// flight are coalesced so the camera is not flooded.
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
        } catch (e) {
          debugPrint('[LiveCamera] zoom failed: $e');
        }
      }
    } finally {
      _zoomApplying = false;
    }
  }

  Future<Directory> _recordingsDir() async {
    final dir = await getApplicationDocumentsDirectory();
    final out = Directory('${dir.path}/live_recordings');
    await out.create(recursive: true);
    return out;
  }

  String _recordingName(DateTime stamp) {
    return 'rec_${stamp.year}${_two(stamp.month)}${_two(stamp.day)}_'
        '${_two(stamp.hour)}${_two(stamp.minute)}${_two(stamp.second)}.mp4';
  }

  Future<void> _toggleRecording() async {
    if (_recordBusy) return;
    if (_recording) {
      await _stopRecording();
    } else {
      await _startRecording();
    }
  }

  Future<void> _startRecording() async {
    final c = _camera;
    if (c == null || !c.value.isInitialized || _saving) return;
    setState(() {
      _recordBusy = true;
      _savedMessage = null;
    });
    try {
      // The image stream used for identification cannot be started while a
      // recording is running, so stop it and ask the recorder to keep
      // delivering frames (startVideoRecording onAvailable).
      if (c.value.isStreamingImages) {
        await c.stopImageStream();
      }
      try {
        await c.startVideoRecording(onAvailable: _onFrame);
      } catch (e) {
        debugPrint('[LiveCamera] recording with frames failed: $e');
        // Keep identification running rather than recording without it.
        if (!c.value.isStreamingImages) {
          await c.startImageStream(_onFrame);
        }
        if (mounted) {
          setState(() => _savedMessage = '无法在保持实时识别的同时录制：$e');
        }
        return;
      }
      _recordStartedAt = DateTime.now();
      _recordingLabeled = _recordLabeled;
      _overlayLog.clear();
      _recordClock
        ..reset()
        ..start();
      if (_recordingLabeled) {
        _overlayLog.add(LiveOverlaySample(
          timeUs: 0,
          detections: List<BatchDetection>.of(_detections),
          style: ref.read(detectionLabelStyleProvider),
        ));
      }
      _recordTicker?.cancel();
      _recordTicker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
      if (mounted) setState(() => _recording = true);
    } catch (e) {
      if (mounted) setState(() => _savedMessage = '无法开始录制：$e');
    } finally {
      if (mounted) setState(() => _recordBusy = false);
    }
  }

  Future<void> _stopRecording({bool showResult = true}) async {
    final c = _camera;
    if (c == null || !_recording) return;
    _recordBusy = true;
    _recordTicker?.cancel();
    _recordTicker = null;
    _recordClock.stop();
    final wantLabeled = _recordingLabeled;
    final samples = List<LiveOverlaySample>.of(_overlayLog);
    final ro = _previewKey.currentContext?.findRenderObject();
    if (ro is RenderBox && ro.hasSize) _previewLogicalSize = ro.size;
    final previewSize = _previewLogicalSize;
    String? rawDest;
    String? rawName;
    try {
      final file = await c.stopVideoRecording();
      final dir = await _recordingsDir();
      final name = _recordingName(_recordStartedAt ?? DateTime.now());
      final dest = '${dir.path}/$name';
      rawDest = dest;
      rawName = name;
      try {
        await File(file.path).rename(dest);
      } catch (_) {
        await File(file.path).copy(dest);
        try {
          await File(file.path).delete();
        } catch (_) {}
      }
    } catch (e) {
      if (mounted && showResult) setState(() => _savedMessage = '停止录制失败：$e');
    } finally {
      _recording = false;
      _recordStartedAt = null;
      if (wantLabeled) {
        // Keep detection & preview paused until overlay burning finishes so
        // the phone doesn't shoot/infer while transcoding the labeled video.
        if (mounted) {
          setState(() {
            _labeling = true;
            _labelProgress = 0;
            _recordBusy = true;
            _savedMessage = null;
          });
        }
        try {
          if (c.value.isInitialized) await c.pausePreview();
        } catch (_) {}
      } else {
        try {
          if (c.value.isInitialized && !c.value.isStreamingImages) {
            await c.startImageStream(_onFrame);
          }
        } catch (e) {
          debugPrint('[LiveCamera] resume stream failed: $e');
        }
        _recordBusy = false;
        if (mounted) setState(() {});
      }
    }
    final dest = rawDest;
    final name = rawName;
    if (dest == null || name == null) {
      if (wantLabeled) {
        try {
          if (c.value.isInitialized) await c.resumePreview();
          if (c.value.isInitialized && !c.value.isStreamingImages) {
            await c.startImageStream(_onFrame);
          }
        } catch (_) {}
        if (mounted) {
          setState(() {
            _labeling = false;
            _recordBusy = false;
          });
        }
      }
      return;
    }
    if (!wantLabeled) {
      if (mounted && showResult) {
        setState(() =>
            _savedMessage = '录制已保存（不带框）：$name\n可点右上角“录制的视频”查看或分享');
      }
      return;
    }
    // Labeled choice: burn the logged overlays into the recording.
    final labeledName = name.replaceFirst(RegExp(r'\.mp4$'), '_labeled.mp4');
    final labeledPath = '${File(dest).parent.path}/$labeledName';
    try {
      await LiveRecordingLabeler.burn(
        inputPath: dest,
        outputPath: labeledPath,
        samples: samples,
        previewSize: previewSize,
        onProgress: (p) {
          if (mounted) setState(() => _labelProgress = p.clamp(0.0, 1.0));
        },
      );
      try {
        await File(dest).delete();
      } catch (_) {}
      if (mounted && showResult) {
        setState(() => _savedMessage =
            '录制已保存（带框和标签）：$labeledName\n可点右上角“录制的视频”查看、保存或分享');
      }
    } catch (e) {
      debugPrint('[LiveCamera] labeling failed: $e');
      try {
        await File(labeledPath).delete();
      } catch (_) {}
      if (mounted && showResult) {
        setState(() => _savedMessage =
            '写入框和标签失败，已保存不带框的原视频：$name\n$e');
      }
    } finally {
      _overlayLog.clear();
      try {
        if (mounted && c.value.isInitialized) {
          await c.resumePreview();
          if (!c.value.isStreamingImages) {
            await c.startImageStream(_onFrame);
          }
        }
      } catch (e) {
        debugPrint('[LiveCamera] resume after burn failed: $e');
      }
      if (mounted) {
        setState(() {
          _labeling = false;
          _recordBusy = false;
        });
      }
    }
  }

  String _recordElapsed() {
    final start = _recordStartedAt;
    if (start == null) return '00:00';
    final d = DateTime.now().difference(start);
    return '${_two(d.inMinutes)}:${_two(d.inSeconds % 60)}';
  }

  Future<void> _showRecordings() async {
    final dir = await _recordingsDir();
    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.mp4'))
        .toList()
      ..sort((a, b) => b.path.compareTo(a.path));
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: files.isEmpty
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Text('还没有录制的视频。点取景画面下方的红色按钮开始录制。'),
              )
            : ListView(
                shrinkWrap: true,
                children: [
                  const ListTile(
                    title: Text('录制的视频'),
                    subtitle:
                        Text('可点下载图标保存到手机相册/Movies/BITS，或点分享发送（.mp4 格式）。'),
                  ),
                  for (final f in files)
                    ListTile(
                      leading: const Icon(Icons.movie_outlined),
                      title: Text(f.uri.pathSegments.last),
                      subtitle: Text(
                          '${f.uri.pathSegments.last.endsWith('_labeled.mp4') ? '带框和标签' : '不带框'} · '
                          '${(f.lengthSync() / 1024 / 1024).toStringAsFixed(1)} MB'),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => FullScreenVideoPlayerScreen(
                            videoPath: f.path,
                            title: f.uri.pathSegments.last,
                          ),
                        ),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: '保存到本地',
                            icon: const Icon(Icons.download_outlined),
                            onPressed: () async {
                              try {
                                final saved = await MediaSaveService.saveFile(
                                  f.path,
                                  mimeType: 'video/mp4',
                                  subfolder: 'BITS',
                                );
                                if (!context.mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text('已保存到 $saved')),
                                );
                              } catch (e) {
                                if (!context.mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text('保存失败：$e')),
                                );
                              }
                            },
                          ),
                          IconButton(
                            tooltip: '分享',
                            icon: const Icon(Icons.share_outlined),
                            onPressed: () => SharePlus.instance.share(
                              shareParamsForFile(f.path),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
      ),
    );
  }

  Future<void> _switchCamera() async {
    if (_cameras.length < 2 || _recording || _recordBusy) return;
    final old = _camera;
    setState(() {
      _camera = null;
      _initializing = true;
      _detections = const [];
      _scheduler.reset();
      _prevLumaGrid = null;
      _currentMinInterval = minInterval;
    });
    if (old != null) {
      try {
        await old.stopImageStream();
      } catch (_) {}
      await old.dispose();
    }
    _cameraIndex = (_cameraIndex + 1) % _cameras.length;
    try {
      await _startCamera();
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _initializing = false;
        });
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final c = _camera;
    if (c == null || !c.value.isInitialized) return;
    if (state == AppLifecycleState.inactive) {
      _paused = true;
      if (_recording && !_recordBusy) {
        unawaited(_stopRecording());
      }
    } else if (state == AppLifecycleState.resumed) {
      _paused = false;
    }
  }

  void _onFrame(CameraImage frame) {
    if (_busy || _paused || _saving || _labeling) return;
    final now = DateTime.now();
    if (now.difference(_lastStart) < _currentMinInterval) return;
    _busy = true;
    _lastStart = now;
    _processFrame(frame).whenComplete(() => _busy = false);
  }

  Future<void> _processFrame(CameraImage frame) async {
    final sw = Stopwatch()..start();
    try {
      final rotation = _cameras[_cameraIndex].sensorOrientation;
      // Single-pass YUV -> upright RGB (capped at 960px for fast AI even when
      // video records at 1080p) + detector downscale + luma motion grid.
      final pre = await _preprocessor.process(
        frame,
        rotation: rotation,
        detMaxSide: _liveDetectorMaxSide,
        uprightMaxSide: 960,
      );
      if (pre == null || !mounted) return;

      final mad = computeLumaMad(_prevLumaGrid, pre.lumaGrid);
      _prevLumaGrid = pre.lumaGrid;
      final motion = mad >= LiveDetectionScheduler.motionThresholdMad;

      // Every frame: fast full-image SSD pass on the downscaled RGB frame (with bounded YOLOv10n fallback only when extra stages run).
      var detResult = await _engine.detectRgb(
        pre.upright,
        detectorFrame: pre.det,
        cascade: DetectionCascade.fullImageOnly,
        detectorMaxSide: _liveDetectorMaxSide,
      );
      var boxes = detResult.boxes;
      var stage = detResult.stage;

      if (boxes.isEmpty) {
        // Stagger at most ONE extra stage (padded / 2x2 / 3x3) instead of
        // running all 14 fallback passes on every empty frame.
        final extraStage = _scheduler.pickExtraStageAfterFullMiss();
        if (extraStage != null) {
          final extra = await _engine.detectRgb(
            pre.upright,
            detectorFrame: extraStage == DetectionCascade.paddedOnly
                ? pre.det
                : null,
            cascade: extraStage,
            detectorMaxSide: _liveDetectorMaxSide,
          );
          if (extra.boxes.isNotEmpty) {
            boxes = extra.boxes;
            stage = extra.stage;
          } else {
            stage = 'extras_none';
          }
        }
      }

      _scheduler.recordOutcome(detected: boxes.isNotEmpty, stage: stage);

      final detections = <BatchDetection>[];
      var allReused = false;
      if (boxes.isNotEmpty) {
        final limited = boxes.length > OseaImageEngine.maxBoxesPerImage
            ? boxes.sublist(0, OseaImageEngine.maxBoxesPerImage)
            : boxes;
        final part = _scheduler.partitionForClassification(limited);
        allReused = part.toClassify.isEmpty && part.reused.isNotEmpty;
        final fresh = <BatchDetection>[];
        for (final box in part.toClassify) {
          // Live mode runs single-gamma (1.0) classification without rawHits
          // for ~3x lower CPU/heat; saving to batch still uses full 3-gamma.
          final classified = await _engine.classifyBoxRgb(
            pre.upright,
            box,
            gammas: const [1.0],
            computeRawHits: false,
          );
          fresh.add(classified);
        }
        _scheduler.updateClassificationCache(
          reusedDetections: part.reused,
          freshDetections: fresh,
        );
        detections
          ..addAll(part.reused)
          ..addAll(fresh)
          ..sort((a, b) => b.detectorScore.compareTo(a.detectorScore));
      } else {
        _scheduler.clearClassificationCache();
      }

      final dedupedDetections =
          OseaImageEngine.suppressDuplicateDetections(detections);
      final finalDetections =
          _scheduler.smoothDetections(dedupedDetections);

      sw.stop();
      final elapsedMs = sw.elapsedMicroseconds / 1000.0;
      _currentMinInterval = _scheduler.nextMinInterval(
        lastFrameMs: elapsedMs,
        motionDetected: motion,
        stableLocked: allReused,
      );
      if (!mounted) return;
      setState(() {
        _detections = finalDetections;
        _analyzedSize = Size(
          pre.upright.width.toDouble(),
          pre.upright.height.toDouble(),
        );
        _lastMs = elapsedMs;
        _lastStage = stage;
        _lastBoxes = finalDetections.length;
        _frames++;
        _avgMs = _avgMs + (_lastMs - _avgMs) / _frames;
      });
      _logOverlay(finalDetections, ref.read(detectionLabelStyleProvider));
    } catch (e) {
      debugPrint('[LiveCamera] frame failed: $e');
    }
  }

  Future<void> _saveSighting() async {
    final c = _camera;
    if (c == null || _saving) return;
    setState(() {
      _saving = true;
      _savedMessage = null;
    });
    try {
      final shot = await c.takePicture();
      final bytes = await shot.readAsBytes();
      final result = await _engine.identify(bytes);
      final dir = await getApplicationDocumentsDirectory();
      final outDir = Directory('${dir.path}/live_sightings');
      await outDir.create(recursive: true);
      final stamp = DateTime.now();
      final name =
          'live_${stamp.year}${_two(stamp.month)}${_two(stamp.day)}_${_two(stamp.hour)}${_two(stamp.minute)}${_two(stamp.second)}.jpg';
      final path = '${outDir.path}/$name';
      await File(path).writeAsBytes(bytes, flush: true);
      final record = BatchIdController.recordFromImageResult(
        result,
        id: generateUuidV4(),
        sourcePath: path,
        sourceName: name,
        analyzedAt: stamp,
        captureTime: stamp,
      );
      final store = await BatchStore.open();
      await store.addAll([record]);
      final reason = record.unidentifiedReason(widget.threshold);
      final hit = record.displayHit(widget.threshold);
      final msg = reason == null
          ? '已保存：${hit?.displayName ?? ''}'
          : '已保存到未识别（${reason.labelZh}）';
      if (mounted) setState(() => _savedMessage = msg);
    } catch (e) {
      if (mounted) setState(() => _savedMessage = '保存失败：$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  static String _stageLabel(String stage) {
    switch (stage) {
      case 'p1_full':
        return '全图';
      case 'p2_pad':
        return '灰边兜底';
      case 'p3_2x2':
        return '2×2 分块';
      case 'p4_3x3':
        return '3×3 分块';
      case 'extras_none':
        return '全图+兜底+分块均未检出';
      case 'none':
        return '全图未检出';
      default:
        return stage;
    }
  }

  static String _two(int v) => v.toString().padLeft(2, '0');

  Future<void> _initRegion() async {
    final mode = widget.regionMode;
    if (mode == RegionFilterMode.off) {
      if (mounted) {
        setState(() {
          _regionLabel = '地区筛选：关';
        });
      }
      _engine.allowedClasses = null;
      _engine.classPriorBonuses = null;
      _scheduler.clearClassificationCache();
      return;
    }
    double? lat;
    double? lng;
    var label = '';
    var priorTime = DateTime.now();
    if (!mounted) return;
    final allow = await showPhoneTimeLocationConfirmDialog(
      context,
      body: kLivePhoneQueryBody,
    );
    if (!mounted) return;
    if (allow == true) {
      final queried = await queryPhoneTimeAndLocation();
      priorTime = queried.queriedAt;
      if (mode == RegionFilterMode.manual) {
        lat = widget.manualLat;
        lng = widget.manualLng;
        label = '手动';
      } else {
        lat = queried.latitude;
        lng = queried.longitude;
        label = '当前位置';
        if (lat == null || lng == null) {
          final prefs = await SharedPreferences.getInstance();
          final useGps = prefs.getBool('use_gps') ?? true;
          if (!useGps) {
            lat = prefs.getDouble('manual_latitude');
            lng = prefs.getDouble('manual_longitude');
            label = '跟随设置';
          }
        }
      }
    } else if (mode == RegionFilterMode.manual) {
      lat = widget.manualLat;
      lng = widget.manualLng;
      label = '手动';
    } else {
      setState(() {
        _regionLabel = '时空：未查询位置';
      });
      _engine.allowedClasses = null;
      _engine.classPriorBonuses = null;
      _scheduler.clearClassificationCache();
      return;
    }
    if (lat == null || lng == null) {
      if (mounted) {
        setState(() {
          _regionLabel = '地区：未设坐标';
        });
      }
      _engine.allowedClasses = null;
      _engine.classPriorBonuses = null;
      return;
    }
    try {
      // Live camera is fixed to the full spatiotemporal prior (location + week).
      final bonuses = await _geoPrior.bonusesFor(
        lat: lat,
        lng: lng,
        dateTime: priorTime,
        priorType: GeoPriorType.spatiotemporal,
      );
      _engine.allowedClasses = null;
      _engine.classPriorBonuses = bonuses;
      _scheduler.clearClassificationCache();
      final count = bonuses?.length ?? 0;
      if (mounted) {
        setState(() {
          _regionLabel = count > 0
              ? '时空：' + label + '（' + count.toString() + '种）'
              : '时空：' + label;
        });
      }
    } catch (e) {
      debugPrint('[LiveCamera] region load failed: ' + e.toString());
      _engine.allowedClasses = null;
      _engine.classPriorBonuses = null;
    }
  }
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _recordTicker?.cancel();
    final c = _camera;
    _camera = null;
    if (c != null) {
      if (c.value.isRecordingVideo) {
        // Finalize the recording, then keep the file.
        c.stopVideoRecording().then((file) async {
          try {
            final dir = await _recordingsDir();
            final name = _recordingName(DateTime.now());
            await File(file.path).copy('${dir.path}/$name');
          } catch (_) {}
        }).catchError((_) {}).whenComplete(c.dispose);
      } else {
        c.stopImageStream().catchError((_) {}).whenComplete(c.dispose);
      }
    }
    unawaited(_preprocessor.dispose());
    unawaited(_geoPrior.dispose());
    _engine.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<DetectionLabelStyle>(detectionLabelStyleProvider, (prev, next) {
      if (prev != next) _logOverlay(_detections, next);
    });
    final c = _camera;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text('实时取景 · ' + _regionLabel),
        actions: [
          IconButton(
            tooltip: '保存到批量记录',
            onPressed: (_saving || _recording || _recordBusy || _labeling)
                ? null
                : _saveSighting,
            icon: _saving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.save_alt),
          ),
          IconButton(
            tooltip: '录制的视频',
            onPressed: _recording || _labeling ? null : _showRecordings,
            icon: const Icon(Icons.video_library_outlined),
          ),
          const DetectionLabelStyleToggleButton(onDark: true),
          if (_cameras.length > 1)
            IconButton(
              tooltip: '切换摄像头',
              onPressed: _switchCamera,
              icon: const Icon(Icons.cameraswitch_outlined),
            ),
        ],
      ),
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  '无法打开摄像头：$_error\n请在系统设置中允许相机权限。',
                  style: const TextStyle(color: Colors.white),
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : (_initializing || c == null || !c.value.isInitialized)
              ? const Center(child: CircularProgressIndicator())
              : _buildPreview(c),
    );
  }

  Widget _buildPreview(CameraController c) {
    // Preview size is in landscape sensor coordinates.
    final preview = c.value.previewSize;
    final portrait = MediaQuery.of(context).orientation == Orientation.portrait;
    final aspect = preview == null
        ? c.value.aspectRatio
        : (portrait
            ? preview.height / preview.width
            : preview.width / preview.height);
    // No confidence cutoff: every detected box is shown with its top-3.
    final summary = _detections.isEmpty
        ? '未检测到鸟'
        : _detections.map((d) {
            final top3 = d.hits
                .take(3)
                .map((h) =>
                    '${h.displayName} ${(h.confidence * 100).toStringAsFixed(0)}%')
                .join(' / ');
            return top3.isEmpty ? '鸟' : top3;
          }).join('\n');
    final fps = _avgMs > 0 ? 1000.0 / _avgMs : 0.0;
    // The compact "保存到批量记录" button sits to the right of the centred
    // record button, vertically centred on it, in both portrait and landscape.
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onScaleStart: _onScaleStart,
      onScaleUpdate: _onScaleUpdate,
      child: Stack(
      fit: StackFit.expand,
      children: [
        Center(
          child: AspectRatio(
            aspectRatio: aspect,
            child: Stack(
              fit: StackFit.expand,
              children: [
                CameraPreview(c),
                CustomPaint(
                  key: _previewKey,
                  painter: DetectionBoxPainter(
                    detections: _detections,
                    threshold: 0.0,
                    style: ref.watch(detectionLabelStyleProvider),
                    strokeWidth: 3.0,
                    fontSize: 21.0,
                  ),
                ),
              ],
            ),
          ),
        ),
        Positioned(
          left: 12,
          right: 12,
          top: 12,
          child: GestureDetector(
            onTap: _detections.isEmpty || _detections.first.bestHit == null
                ? null
                : () {
                    final hit = _detections.first.bestHit!;
                    SpeciesInfoOverlay.show(
                      context,
                      ref,
                      scientificName: hit.scientificName,
                      commonName: hit.displayName,
                    );
                  },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                '$summary\n'
                '本帧 ${_lastMs.toStringAsFixed(0)} ms · 平均 ${_avgMs.toStringAsFixed(0)} ms'
                ' · 约 ${fps.toStringAsFixed(1)} 帧/秒\n'
                '检测阶段：${_stageLabel(_lastStage)} · 框 $_lastBoxes'
                '${_analyzedSize == null ? '' : ' · ${_analyzedSize!.width.toInt()}×${_analyzedSize!.height.toInt()}'}'
                '${_detections.isEmpty ? '' : '\n点击查看图鉴详情'}',
                style: const TextStyle(color: Colors.white),
              ),
            ),
          ),
        ),
        // Zoom indicator.
        Positioned(
          left: 0,
          right: 0,
          bottom: 112,
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Text(
                '${_zoom.toStringAsFixed(1)}×',
                style: const TextStyle(color: Colors.white, fontSize: 16),
              ),
            ),
          ),
        ),
        // Recording indicator.
        if (_recording)
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            child: IgnorePointer(
              child: Container(
                decoration: BoxDecoration(
                  border: Border.all(color: Colors.redAccent, width: 4),
                ),
              ),
            ),
          ),
        if (_recording)
          Positioned(
            left: 0,
            right: 0,
            bottom: 150,
            child: Center(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.red.shade700,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.fiber_manual_record,
                        color: Colors.white, size: 16),
                    const SizedBox(width: 6),
                    Text(
                      '录制中 ${_recordElapsed()}${_recordingLabeled ? ' · 带框和标签' : ''}  再按方块按钮停止',
                      style: const TextStyle(
                          color: Colors.white, fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
              ),
            ),
          ),
        // Record / stop button, bottom centre like the phone camera.
        // ("保存到批量记录" was moved to the top-right AppBar so it never covers the preview.)
        Positioned(
          left: 0,
          right: 0,
          bottom: 20,
          child: Center(
            child: Semantics(
              button: true,
              label: _recording ? '停止录制' : '开始录制',
              child: GestureDetector(
                onTap: _recordBusy ? null : _toggleRecording,
                child: Container(
                  width: 76,
                  height: 76,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 4),
                    color: Colors.black26,
                  ),
                  child: Center(
                    child: _recordBusy
                        ? const SizedBox(
                            width: 28,
                            height: 28,
                            child: CircularProgressIndicator(
                                strokeWidth: 3, color: Colors.white),
                          )
                        : AnimatedContainer(
                            duration: const Duration(milliseconds: 200),
                            width: _recording ? 32 : 60,
                            height: _recording ? 32 : 60,
                            decoration: BoxDecoration(
                              color: Colors.red,
                              borderRadius:
                                  BorderRadius.circular(_recording ? 6 : 30),
                            ),
                          ),
                  ),
                ),
              ),
            ),
          ),
        ),
        // Recording choice, bottom left, level with the record button.
        Positioned(
          left: 8,
          bottom: 30,
          child: _RecordChoiceSelector(
            labeled: _recording ? _recordingLabeled : _recordLabeled,
            enabled: !_recording && !_recordBusy && !_labeling,
            onChanged: _setRecordChoice,
          ),
        ),
        if (_labeling)
          Positioned.fill(
            child: ColoredBox(
              color: Colors.black54,
              child: Center(
                child: Container(
                  margin: const EdgeInsets.symmetric(horizontal: 32),
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: Colors.black87,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('正在把框和标签写入视频…',
                          style: TextStyle(color: Colors.white, fontSize: 16)),
                      const SizedBox(height: 14),
                      LinearProgressIndicator(value: _labelProgress),
                      const SizedBox(height: 8),
                      Text('${(_labelProgress * 100).toStringAsFixed(0)}%',
                          style: const TextStyle(color: Colors.white)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        if (_savedMessage != null)
          Positioned(
            left: 12,
            right: 12,
            bottom: 190,
            child: Container(
              padding: const EdgeInsets.all(10),
              color: Colors.black54,
              child: Text(_savedMessage!,
                  style: const TextStyle(color: Colors.white),
                  textAlign: TextAlign.center),
            ),
          ),
      ],
      ),
    );
  }
}

/// Opens [LiveCameraScreen] directly from the home screen, using the same
/// confidence threshold and region settings saved by batch analysis.
class LiveCameraFromSettingsScreen extends StatefulWidget {
  const LiveCameraFromSettingsScreen({super.key});

  @override
  State<LiveCameraFromSettingsScreen> createState() =>
      _LiveCameraFromSettingsScreenState();
}

class _LiveCameraFromSettingsScreenState
    extends State<LiveCameraFromSettingsScreen> {
  late final Future<Widget> _screen = _load();

  Future<Widget> _load() async {
    var threshold = 0.5;
    var mode = RegionFilterMode.followSettings;
    double? lat;
    double? lng;
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = prefs.getDouble('batch_id_confidence_threshold');
      if (v != null) threshold = v.clamp(0.0, 1.0).toDouble();
      final m = prefs.getString('batch_id_region_mode');
      if (m != null) {
        mode = RegionFilterMode.values.firstWhere(
          (e) => e.name == m,
          orElse: () => RegionFilterMode.followSettings,
        );
      }
      lat = prefs.getDouble('batch_id_region_lat');
      lng = prefs.getDouble('batch_id_region_lng');
    } catch (_) {}
    return LiveCameraScreen(
      threshold: threshold,
      regionMode: mode,
      manualLat: lat,
      manualLng: lng,
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Widget>(
      future: _screen,
      builder: (context, snap) {
        final w = snap.data;
        if (w != null) return w;
        return const Scaffold(
          backgroundColor: Colors.black,
          body: Center(child: CircularProgressIndicator()),
        );
      },
    );
  }
}

/// Converts a YUV_420_888 camera frame to an RGB image (handles row and pixel
/// strides of planar and semi-planar layouts).
img.Image? yuv420ToImage(CameraImage frame) {
  if (frame.planes.isEmpty) return null;
  final w = frame.width;
  final h = frame.height;
  final out = img.Image(width: w, height: h);
  final yPlane = frame.planes[0];
  final Uint8List yBytes = yPlane.bytes;
  final int yRow = yPlane.bytesPerRow;
  if (frame.planes.length < 3) {
    // Grayscale fallback.
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final v = yBytes[y * yRow + x];
        out.setPixelRgb(x, y, v, v, v);
      }
    }
    return out;
  }
  final uPlane = frame.planes[1];
  final vPlane = frame.planes[2];
  final Uint8List uBytes = uPlane.bytes;
  final Uint8List vBytes = vPlane.bytes;
  final int uvRow = uPlane.bytesPerRow;
  final int uvPix = uPlane.bytesPerPixel ?? 1;
  final int vRow = vPlane.bytesPerRow;
  final int vPix = vPlane.bytesPerPixel ?? 1;
  for (var y = 0; y < h; y++) {
    final uvY = y >> 1;
    for (var x = 0; x < w; x++) {
      final uvX = x >> 1;
      final yp = yBytes[y * yRow + x];
      final ui = uvY * uvRow + uvX * uvPix;
      final vi = uvY * vRow + uvX * vPix;
      final up = ui < uBytes.length ? uBytes[ui] : 128;
      final vp = vi < vBytes.length ? vBytes[vi] : 128;
      final c = yp - 16;
      final d = up - 128;
      final e = vp - 128;
      final yTerm = 298 * c + 128;
      var r = (yTerm + 409 * e) >> 8;
      var g = (yTerm - 100 * d - 208 * e) >> 8;
      var b = (yTerm + 516 * d) >> 8;
      if (r < 0) {
        r = 0;
      } else if (r > 255) {
        r = 255;
      }
      if (g < 0) {
        g = 0;
      } else if (g > 255) {
        g = 255;
      }
      if (b < 0) {
        b = 0;
      } else if (b > 255) {
        b = 255;
      }
      out.setPixelRgb(x, y, r, g, b);
    }
  }
  return out;
}

/// Small two-option selector for what a recording saves: the raw camera
/// video (不带框) or the video with the boxes and labels burned in
/// (带框和标签). One recording saves one file of the chosen kind.
class _RecordChoiceSelector extends StatelessWidget {
  const _RecordChoiceSelector({
    required this.labeled,
    required this.enabled,
    required this.onChanged,
  });

  final bool labeled;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  Widget _option(String text, bool value) {
    final selected = labeled == value;
    return Semantics(
      button: true,
      selected: selected,
      label: '录制 $text',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? () => onChanged(value) : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: selected ? Colors.white : Colors.transparent,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Text(
            text,
            style: TextStyle(
              color: selected
                  ? Colors.black
                  : Colors.white.withValues(alpha: enabled ? 0.9 : 0.6),
              fontSize: 13,
              fontWeight: selected ? FontWeight.bold : FontWeight.normal,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: enabled ? 1.0 : 0.7,
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: Colors.black54,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: Colors.white38),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _option('不带框', false),
            const SizedBox(height: 2),
            _option('带框和标签', true),
          ],
        ),
      ),
    );
  }
}
