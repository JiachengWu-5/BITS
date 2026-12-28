import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show DeviceOrientation, MethodChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../l10n/app_localizations.dart';
import '../../shared/utils/app_icons.dart';
import '../../shared/utils/uuid.dart';
import '../../shared/widgets/content_width_constraint.dart';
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
import 'candidate_comparison.dart';
import 'live_detection_scheduler.dart';
import 'live_frame_preprocessor.dart';
import 'live_recording_labeler.dart';
import 'live_rewind.dart';
import 'live_target.dart';
import 'rgb_image_ops.dart';
import 'osea_image_engine.dart';
import 'phone_query.dart';
import 'region_distribution.dart';
import 'visual_geo_prior.dart';

part 'live_camera_overlays.dart';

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

  final _clock = Stopwatch()..start();
  final _rewind = LiveRewind();
  static const _device = MethodChannel('com.birdnet/device_description');
  static const _powerCheckInterval = Duration(seconds: 5);
  Duration _nextPowerCheck = Duration.zero;
  CameraPowerState _power = CameraPowerState.normal;
  bool _powerCheckPending = false;
  bool _paused = false;
  bool _reviewing = false;
  bool _routeVisible = true;
  Future<void>? _activeFrame;
  Future<void>? _activeSave;
  late final Future<void> _startup;
  Future<void>? _regionLoad;
  int _generation = 0;
  LiveTarget? _target;
  TargetSnapshot? _targetCrop;
  bool _newTarget = false;
  int? _lastRotation;
  Duration? _lastStart;
  static const minInterval = Duration(
    milliseconds: LiveDetectionScheduler.baseIntervalMs,
  );
  Duration _currentMinInterval = minInterval;
  Uint8List? _prevLumaGrid;

  /// Target longest side passed to the primary SSD detector on live frames.
  static const int _liveDetectorMaxSide = LiveTarget.detectorSide;
  String _lastStage = '-';
  int _lastBoxes = 0;

  List<BatchDetection> _detections = const [];
  Size? _analyzedSize; // upright frame size the boxes refer to
  double _lastMs = 0;
  double _avgMs = 0;
  int _frames = 0;
  double _avgIntervalMs = 0;
  bool _showStats = true;
  Timer? _messageTimer;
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
      if (mounted) _regionLoad = _initRegion();
    });
    WidgetsBinding.instance.addObserver(this);
    _loadRecordChoice();
    _startup = _setup();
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
      if (!mounted) return;
      _cameras = await availableCameras();
      if (!mounted) return;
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
    try {
      await controller.startImageStream(_onFrame);
      await _loadZoomRange(controller);
    } catch (_) {
      await controller.dispose();
      rethrow;
    }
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
    if (details.pointerCount < 2 || _saving || _reviewing) return;
    final target = (_zoomAtScaleStart * details.scale)
        .clamp(_minZoom, _maxZoom)
        .toDouble();
    if ((target - _zoom).abs() < 0.01) return;
    if (!_zoomApplying) _clearTracking(clearHistory: true);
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
    if (c == null || !c.value.isInitialized || _saving || _reviewing) return;
    _rewind.clear();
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
                                if (!mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text('已保存到 $saved')),
                                );
                              } catch (e) {
                                if (!mounted) return;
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
    if (_cameras.length < 2 ||
        _recording ||
        _recordBusy ||
        _saving ||
        _reviewing ||
        _labeling) {
      return;
    }
    await _replaceLens((_cameraIndex + 1) % _cameras.length);
  }

  /// Used both for explicit lens changes and for a failed stream restart.
  Future<void> _replaceLens(int index, {double? restoreZoom}) async {
    _clearTracking(clearHistory: true, resetLens: false);
    _lastRotation = null;
    _lastStart = null;
    final old = _camera;
    setState(() {
      _camera = null;
      _initializing = true;
      _analyzedSize = null;
    });
    try {
      if (old != null) {
        if (old.value.isStreamingImages) {
          try {
            await old.stopImageStream();
          } catch (_) {}
        }
        await old.dispose();
      }
      if (!mounted) return;
      _cameraIndex = index;
      await _startCamera();
      if (mounted && restoreZoom != null && restoreZoom != _zoom) {
        final zoom = restoreZoom.clamp(_minZoom, _maxZoom).toDouble();
        _pendingZoom = zoom;
        setState(() => _zoom = zoom);
        await _applyPendingZoom();
      }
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
    if (state != AppLifecycleState.resumed) {
      if (_paused) return;
      _paused = true;
      _clearTracking(clearHistory: true);
      if (_recording && !_recordBusy) {
        unawaited(_stopRecording());
      }
    } else if (state == AppLifecycleState.resumed) {
      _paused = false;
      _nextPowerCheck = Duration.zero;
      if (mounted) setState(() {});
    }
  }

  bool get _mirrored =>
      _camera?.description.lensDirection == CameraLensDirection.front;

  DeviceOrientation _orientation(CameraValue value) =>
      (value.isRecordingVideo ? value.recordingOrientation : null) ??
      value.previewPauseOrientation ??
      value.lockedCaptureOrientation ??
      value.deviceOrientation;

  void _clearTracking({bool clearHistory = false, bool resetLens = true}) {
    _generation++;
    if (_target != null && resetLens) unawaited(_setMetering(null));
    _target = null;
    _targetCrop = null;
    _newTarget = false;
    _detections = const [];
    _scheduler.reset();
    _prevLumaGrid = null;
    _currentMinInterval = minInterval;
    if (clearHistory) _rewind.clear();
    if (_recordingLabeled && _recording && mounted) {
      _logOverlay(const [], ref.read(detectionLabelStyleProvider));
    }
  }

  Future<void> _setMetering(Offset? point) async {
    final c = _camera;
    if (c == null || !c.value.isInitialized) return;
    final generation = _generation;
    try {
      if (c.value.focusPointSupported) await c.setFocusPoint(point);
    } catch (e) {
      debugPrint('[LiveCamera] focus unavailable: $e');
    }
    if (!mounted || generation != _generation) return;
    try {
      if (c.value.exposurePointSupported) await c.setExposurePoint(point);
    } catch (e) {
      debugPrint('[LiveCamera] exposure unavailable: $e');
    }
  }

  Offset? _previewFraction(Offset local) {
    final size = _previewKey.currentContext?.size;
    if (size == null || size.isEmpty) return null;
    return Offset(
      (local.dx / size.width).clamp(0.0, 1.0),
      (local.dy / size.height).clamp(0.0, 1.0),
    );
  }

  void _selectTarget(TapUpDetails details) {
    final tap = _previewFraction(details.localPosition);
    if (tap != null) _track(tap);
  }

  void _track(Offset tap, {bool precise = false}) {
    if (_paused || _saving || _reviewing || _zoomApplying || !_power.canAnalyze) return;
    final target = LiveTarget.tap(
      previewPoint(tap, mirror: _mirrored),
      _detections,
      precise: precise,
    );
    setState(() {
      _clearTracking(resetLens: false);
      _target = target;
      _newTarget = true;
      _savedMessage = null;
    });
    unawaited(_setMetering(tap));
  }

  /// Stop Android's native image analyzer while looking at a still. Merely
  /// dropping frames in Dart leaves CameraX copying every YUV plane. Only
  /// suspend the preview if a full-screen page will completely cover it.
  Future<T?> _showStill<T>(
    Future<T?> Function() show, {
    bool fullScreen = false,
  }) async {
    final c = _camera;
    if (c == null || !_canSave) return null;
    final l = AppLocalizations.of(context)!;
    final suspend = Platform.isAndroid && c.value.isStreamingImages &&
        !c.value.isRecordingVideo;
    var suspendedPreview = false;
    bool current() => mounted && identical(_camera, c) && c.value.isInitialized;
    setState(() => _reviewing = true);
    try {
      if (suspend) {
        try {
          await c.stopImageStream();
          if (fullScreen && current() && !c.value.isPreviewPaused) {
            await c.pausePreview();
            suspendedPreview = c.value.isPreviewPaused;
          }
        } catch (e) {
          // Keep the Dart guard in place on devices that cannot suspend.
          debugPrint('[LiveCamera] cannot suspend image stream: $e');
        }
      }
      if (!current() || _paused) return null;
      return await show();
    } catch (e) {
      _notify(l.cameraActionFailed(e.toString()));
      return null;
    } finally {
      if (suspend && current() && !c.value.isStreamingImages &&
          !c.value.isRecordingVideo) {
        try {
          if (suspendedPreview) await c.resumePreview();
          if (current()) await c.startImageStream(_onFrame);
        } catch (e) {
          if (current()) {
            debugPrint('[LiveCamera] reopening after a stream error: $e');
            await _replaceLens(_cameraIndex, restoreZoom: _zoom);
          }
        }
      }
      if (mounted) {
        _scheduler.clearClassificationCache();
        _prevLumaGrid = null;
        // Time spent reading a still is not an interval between live frames.
        _lastStart = null;
        _nextPowerCheck = Duration.zero;
        setState(() => _reviewing = false);
      }
    }
  }

  Future<void> _aim(Offset? tap) async {
    if (tap == null || !_canSave || _zoomApplying) return;
    final l = AppLocalizations.of(context)!;
    final frame = _rewind.snapshot(_clock.elapsed).lastOrNull;
    if (frame == null) {
      _notify(l.cameraNoFrames);
      return;
    }
    final generation = _generation;
    final mirror = _mirrored;
    final point = previewPoint(tap, mirror: mirror);
    final window = FocusWindow.around(frame.rgb, point.dx, point.dy);
    final selected = await _showStill<Offset>(() async {
      final bytes = await compute(encodeFocusWindow, (frame.rgb, window));
      if (!mounted || _paused || _generation != generation) return null;
      return showDialog<Offset>(
        context: context,
        builder: (_) => PrecisionPicker(bytes: bytes, window: window, mirror: mirror),
      );
    });
    if (mounted && selected != null && generation == _generation && !_paused) {
      _track(previewPoint(selected, mirror: mirror), precise: true);
    }
  }

  Future<void> _inspectTarget() async {
    final snapshot = _targetCrop;
    if (snapshot == null || !_canSave || snapshot.detection.hits.isEmpty) return;
    final generation = _generation;
    await _showStill<int>(() async {
      final image = await compute(encodeRewindJpeg, snapshot.crop);
      if (!mounted || _paused || _generation != generation) return null;
      return CandidateComparison(
        subject: Image.memory(image, fit: BoxFit.contain),
        candidates: snapshot.detection.hits,
        atLock: true,
      ).open(context);
    }, fullScreen: true);
  }

  Future<void> _checkPower() async {
    _powerCheckPending = true;
    try {
      final state = await _device
          .invokeMethod<String>('cameraPowerState')
          .timeout(const Duration(milliseconds: 500));
      final power = CameraPowerState.values.firstWhere(
        (p) => p.name == state,
        orElse: () => CameraPowerState.normal,
      );
      if (!mounted || _power == power) return;
      setState(() {
        _power = power;
        if (!power.canAnalyze) _clearTracking(clearHistory: true);
      });
    } catch (e) {
      debugPrint('[LiveCamera] power state unavailable: $e');
    } finally {
      _powerCheckPending = false;
    }
  }

  Future<List<DetBox>> _detectTarget(RgbBuffer image) async {
    final result = await _engine.detectRgb(
      image,
      detectorMaxSide: _liveDetectorMaxSide,
    );
    return result.boxes;
  }

  void _onFrame(CameraImage frame) {
    final c = _camera;
    if (!mounted ||
        c == null ||
        _paused ||
        _saving ||
        _labeling ||
        _reviewing ||
        _recordBusy ||
        _zoomApplying ||
        (!_routeVisible && !_recording)) {
      return;
    }
    final now = _clock.elapsed;
    if (Platform.isAndroid && !_powerCheckPending && now >= _nextPowerCheck) {
      _nextPowerCheck = now + _powerCheckInterval;
      unawaited(_checkPower());
    }
    // Avoid starting an expensive pass on stale thermal data after a dialog.
    if (_activeFrame != null || _powerCheckPending || !_power.canAnalyze) {
      return;
    }
    final last = _lastStart;
    if (last != null &&
        (now - last < _currentMinInterval ||
            (now - last).inMilliseconds < _power.minStartIntervalMs)) {
      return;
    }
    final rotation = Platform.isAndroid
        ? liveFrameRotation(
            c.description.sensorOrientation,
            _orientation(c.value),
            front: _mirrored,
          )
        : c.description.sensorOrientation;
    if (_lastRotation != null && rotation != _lastRotation) {
      setState(() => _clearTracking(clearHistory: true));
    }
    _lastRotation = rotation;
    if (last != null) {
      final intervalMs = (now - last).inMicroseconds / 1000;
      _avgIntervalMs = _avgIntervalMs == 0
          ? intervalMs
          : 0.8 * _avgIntervalMs + 0.2 * intervalMs;
    }
    _lastStart = now;
    _activeFrame = _processFrame(
      frame,
      rotation,
      now,
      DateTime.now(),
      _generation,
    ).whenComplete(() => _activeFrame = null);
  }

  Future<void> _processFrame(
    CameraImage frame,
    int rotation,
    Duration time,
    DateTime capturedAt,
    int generation,
  ) async {
    final sw = Stopwatch()..start();
    bool stale() => !mounted || generation != _generation || (_reviewing && !_recording);
    try {
      // Single-pass YUV -> upright RGB (capped at 960px for fast AI even when
      // video records at 1080p) + detector downscale + luma motion grid.
      final target = _target;
      final initialLock = _newTarget;
      // Small birds can disappear when a full sensor frame is downsampled.
      // Retain only the precise search tile on subsequent frames, subject to
      // the existing thermal policy and the detector input size limit.
      TargetWindow? patchWindow;
      if (target != null && target.precise && target.local &&
          !initialLock && _power.allowExtras) {
        final swap = rotation == 90 || rotation == 270;
        final area = target.window(
          swap ? frame.height : frame.width,
          swap ? frame.width : frame.height,
        );
        if (area.tile.side <= LiveTarget.detectorSide) patchWindow = area;
      }
      final pre = await _preprocessor.process(
        frame,
        rotation: rotation,
        detMaxSide: _liveDetectorMaxSide,
        uprightMaxSide: 960,
        keepDetail: patchWindow != null ||
            (initialLock && target?.misses == 0 && _power.allowExtras),
        region: patchWindow?.tile,
      );
      if (pre == null || stale()) return;

      final mad = computeLumaMad(_prevLumaGrid, pre.lumaGrid);
      _prevLumaGrid = pre.lumaGrid;
      final motion = mad >= LiveDetectionScheduler.motionThresholdMad;

      final detail = _power.allowExtras ? pre.detail : null;
      final patch = patchWindow != null && detail != null
          ? (window: patchWindow, image: detail)
          : null;
      final subjectFrame = patch == null ? detail ?? pre.upright : pre.upright;
      LiveTarget? located;
      List<DetBox> boxes;
      String stage;
      if (target != null) {
        located = await target.locate(
          subjectFrame,
          _detectTarget,
          fullPreview: pre.det,
          nativePatch: patch,
          retry:
              _power.allowExtras &&
              ((initialLock && target.misses == 0) ||
                  (!initialLock && target.misses == 1)),
        );
        if (stale()) return;
        boxes = [if (located?.box case final box?) box];
        stage = located == null ? 'none' : 'p1_full';
      } else {
        final result = await _engine.detectRgb(
          pre.upright,
          detectorFrame: pre.det,
          cascade: DetectionCascade.fullImageOnly,
          detectorMaxSide: _liveDetectorMaxSide,
        );
        if (stale()) return;
        boxes = result.boxes;
        stage = result.stage;
      }

      if (target == null && boxes.isEmpty && _power.allowExtras) {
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
          if (stale()) return;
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
          // Spend the extra classification work once, on a deliberate tap.
          final refine = initialLock && _power.allowExtras;
          final sampleBox = patch?.window.sampleBox(box);
          final classified = await _engine.classifyBoxRgb(
            sampleBox == null ? subjectFrame : patch!.image,
            box,
            sampleBox: sampleBox,
            gammas: refine ? OseaImageEngine.gammaValues : const [1.0],
          );
          if (stale()) return;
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
        power: _power,
      );
      if (stale()) return;
      if (!_recording && !_recordBusy && !_reviewing) {
        _rewind.offer(
          RewindFrame(
            rgb: pre.upright,
            time: time,
            capturedAt: capturedAt,
            detection: finalDetections.firstOrNull,
            target: located ?? target,
            selectionId: target == null ? null : generation,
          ),
        );
      }
      if (_power.allowExtras &&
          initialLock &&
          located != null &&
          finalDetections.isNotEmpty) {
        unawaited(
          _prepareCloseUp(subjectFrame, finalDetections.first, generation),
        );
      }
      setState(() {
        if (target != null) {
          _target = located ?? target.missed();
          if (located != null) _newTarget = false;
          if (_target == null) {
            _clearTracking(resetLens: false);
            unawaited(_setMetering(null));
          }
        }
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
      if (!stale()) {
        _currentMinInterval = _scheduler.nextMinInterval(
          lastFrameMs: sw.elapsedMicroseconds / 1000,
          motionDetected: false,
          power: _power,
        );
      }
    }
  }

  Future<void> _prepareCloseUp(
    RgbBuffer image,
    BatchDetection detection,
    int generation,
  ) async {
    try {
      final crop = await compute(prepareTarget, (image, detection));
      if (mounted && generation == _generation) {
        setState(() => _targetCrop = crop);
      }
    } catch (e) {
      debugPrint('[LiveCamera] thumbnail unavailable: $e');
    }
  }

  bool get _canSave =>
      _camera != null &&
      !_saving &&
      !_recording &&
      !_recordBusy &&
      !_reviewing &&
      !_labeling &&
      !_paused &&
      _power.canAnalyze;

  void _notify(String message) {
    if (!mounted) return;
    _messageTimer?.cancel();
    setState(() => _savedMessage = message);
    _messageTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _savedMessage == message) {
        setState(() => _savedMessage = null);
      }
    });
  }

  Future<void> _reviewFrames() async {
    if (!_canSave) return;
    final l10n = AppLocalizations.of(context)!;
    final now = _clock.elapsed;
    final frames = _rewind.snapshot(now);
    if (frames.isEmpty) {
      _notify(l10n.cameraNoFrames);
      return;
    }
    final generation = _generation;
    final index = await _showStill<int>(() async {
      final review = await compute(prepareRewind, frames);
      if (!mounted || _paused || generation != _generation) return null;
      return showDialog<int>(
        context: context,
        builder: (_) => RewindPicker(review: review, frames: frames, now: now),
      );
    });
    if (mounted && index != null && !_paused && generation == _generation) {
      _saveSighting(replay: frames[index]);
    }
  }

  void _saveSighting({RewindFrame? replay}) {
    if (!_canSave) return;
    _activeSave = _writeSighting(
      _camera!,
      replay,
    ).whenComplete(() => _activeSave = null);
  }

  Future<void> _writeSighting(CameraController c, RewindFrame? replay) async {
    final l10n = AppLocalizations.of(context)!;
    final threshold = widget.threshold;
    final target = replay == null ? _target : replay.target;
    final aspect = replay == null
        ? _analyzedSize?.aspectRatio
        : replay.rgb.width / replay.rgb.height;
    setState(() {
      _saving = true;
      _savedMessage = null;
    });
    try {
      final stamp = replay?.capturedAt ?? DateTime.now();
      final bytes = replay == null
          ? await (await c.takePicture()).readAsBytes()
          : await compute(encodeRewindJpeg, replay.rgb);
      // Capture immediately, then serialize access to the native model.
      await _activeFrame;
      final result = await _engine.identify(
        bytes,
        locateSubject: target == null
            ? null
            : (image) async {
                final selection = aspect == null
                    ? target
                    : target.forPhoto(aspect, image.width / image.height);
                final confirmed = await selection.locate(
                  image,
                  _detectTarget,
                  retry: true,
                );
                return confirmed?.box;
              },
      );
      final dir = await getApplicationDocumentsDirectory();
      final outDir = Directory('${dir.path}/live_sightings');
      await outDir.create(recursive: true);
      final id = generateUuidV4();
      final name =
          'live_${stamp.year}${_two(stamp.month)}${_two(stamp.day)}_${_two(stamp.hour)}${_two(stamp.minute)}${_two(stamp.second)}_$id.jpg';
      final path = '${outDir.path}/$name';
      await File(path).writeAsBytes(bytes, flush: true);
      final record = BatchIdController.recordFromImageResult(
        result,
        id: id,
        sourcePath: path,
        sourceName: name,
        analyzedAt: DateTime.now(),
        captureTime: stamp,
      );
      final store = await BatchStore.open();
      await store.addAll([record]);
      final hit = record.displayHit(threshold);
      final label = hit?.displayName ?? l10n.sessionUnknownSpecies;
      _notify([
        l10n.cameraSaved(label),
        if (record.hasUncertainPhotoCandidate(threshold)) l10n.reviewPending,
      ].join(' · '));
    } catch (e) {
      _notify(l10n.cameraActionFailed(e.toString()));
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
      _clearTracking(clearHistory: true);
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
      if (!mounted) return;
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
          if (!mounted) return;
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
      _clearTracking(clearHistory: true);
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
      if (!mounted) return;
      _clearTracking(clearHistory: true);
      final count = bonuses?.length ?? 0;
      if (mounted) {
        setState(() {
          _regionLabel = count > 0 ? '时空：$label（$count种）' : '时空：$label';
        });
      }
    } catch (e) {
      debugPrint('[LiveCamera] region load failed: $e');
      _engine.allowedClasses = null;
      _engine.classPriorBonuses = null;
    }
  }

  Future<void> _disposeAnalysis() async {
    // Never release native sessions while a frame or a saved still uses them.
    await _startup;
    await _regionLoad;
    await _activeFrame;
    await _activeSave;
    await _preprocessor.dispose();
    await _geoPrior.dispose();
    await _engine.dispose();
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
    _messageTimer?.cancel();
    _generation++;
    _rewind.clear();
    unawaited(_disposeAnalysis());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _routeVisible = ModalRoute.isCurrentOf(context) ?? true;
    ref.listen<DetectionLabelStyle>(detectionLabelStyleProvider, (prev, next) {
      if (prev != next) _logOverlay(_detections, next);
    });
    final c = _camera;
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        leadingWidth: 48,
        titleSpacing: 0,
        title: Tooltip(
          message: '${l10n.liveCameraMode} · $_regionLabel',
          child: MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1.25,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.liveCameraMode,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 16),
                ),
                Text(
                  _regionLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11, color: Colors.white70),
                ),
              ],
            ),
          ),
        ),
        actions: [
          IconButton(
            tooltip: l10n.cameraSaveHint,
            onPressed: _canSave ? () => _saveSighting() : null,
            onLongPress: _canSave ? _reviewFrames : null,
            icon: _saving || _reviewing
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(AppIcons.saveAlt),
          ),
          IconButton(
            tooltip: '录制的视频',
            onPressed: _recording || _labeling ? null : _showRecordings,
            icon: const Icon(AppIcons.videoLibrary),
          ),
          DetectionLabelStyleToggleButton(
            onDark: true,
            compact: MediaQuery.sizeOf(context).width < 460,
          ),
          if (_cameras.length > 1)
            IconButton(
              tooltip: '切换摄像头',
              onPressed: _canSave ? _switchCamera : null,
              icon: const Icon(AppIcons.cameraSwitch),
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
          : SafeArea(
              top: false,
              child: LayoutBuilder(
                builder: (_, bounds) => _buildPreview(c, bounds),
              ),
            ),
    );
  }

  Widget _buildPreview(CameraController c, BoxConstraints bounds) {
    final l10n = AppLocalizations.of(context)!;
    final orientation = _orientation(c.value);
    final landscape =
        orientation == DeviceOrientation.landscapeLeft ||
        orientation == DeviceOrientation.landscapeRight;
    final aspect = landscape ? c.value.aspectRatio : 1 / c.value.aspectRatio;
    final sideSpace = (bounds.maxWidth - bounds.maxHeight * aspect) / 2;
    final sidePanel = landscape && sideSpace >= 148 && bounds.maxHeight >= 190;
    final selected = _target;
    final marker = selected == null
        ? null
        : previewPoint(selected.point, mirror: _mirrored);
    final fps = _avgIntervalMs > 0 ? 1000 / _avgIntervalMs : 0.0;
    final hit = _detections.firstOrNull?.bestHit;
    final summary = _detections
        .map(
          (d) => d.hits
              .take(3)
              .map((h) => '${h.displayName} ${(h.confidence * 100).round()}%')
              .join(' / '),
        )
        .join('\n');
    final display = _mirrored
        ? _detections
              .map(
                (d) => BatchDetection(
                  left: 1 - d.right,
                  top: d.top,
                  right: 1 - d.left,
                  bottom: d.bottom,
                  detectorScore: d.detectorScore,
                  hits: d.hits,
                ),
              )
              .toList()
        : _detections;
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
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: _selectTarget,
                onLongPressStart: _canSave
                    ? (d) => _aim(_previewFraction(d.localPosition))
                    : null,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    CameraPreview(c),
                    CustomPaint(
                      key: _previewKey,
                      painter: DetectionBoxPainter(
                        detections: display,
                        threshold: 0.0,
                        style: ref.watch(detectionLabelStyleProvider),
                        strokeWidth: 3.0,
                        fontSize: 21.0,
                      ),
                    ),
                    if (marker != null && _detections.isEmpty)
                      IgnorePointer(
                        child: Align(
                          alignment: Alignment(
                            marker.dx * 2 - 1,
                            marker.dy * 2 - 1,
                          ),
                          child: Container(
                            width: 42,
                            height: 42,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.amber, width: 2),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          Positioned(
            left: 10,
            right: sidePanel ? null : 10,
            width: sidePanel ? sideSpace - 20 : null,
            top: 8,
            child: LiveCameraReadout(
              sidePanel: sidePanel,
              maxHeight: sidePanel
                  ? bounds.maxHeight - 110
                  : bounds.maxHeight * 0.42,
              thumbnail: selected != null && hit != null ? _targetCrop?.thumbnail : null,
              onCompare: _canSave ? _inspectTarget : null,
              tracking: selected != null,
              status: [
                if (selected != null)
                  hit == null ? l10n.cameraSearching : l10n.cameraTarget,
                if (selected != null && hit != null && hit.confidence < widget.threshold)
                  l10n.reviewPending,
                if (!_power.canAnalyze)
                  l10n.cameraCooling
                else if (!_power.allowExtras)
                  l10n.cameraReduced,
              ].join(' · '),
              summary: summary.isEmpty && selected == null && _power.canAnalyze
                  ? [l10n.cameraTapHint, if (_canSave) l10n.cameraAimHold].join(' ')
                  : summary,
              stats: _showStats && _power.canAnalyze
                  ? '${_lastMs.round()} ms · Ø ${_avgMs.round()} ms · '
                        '${fps.toStringAsFixed(1)} fps\n'
                        '${selected?.local == true && hit != null ? l10n.cameraLocalSearch : _stageLabel(_lastStage)} × $_lastBoxes'
                        '${_analyzedSize == null ? '' : ' · ${_analyzedSize!.width.toInt()}×${_analyzedSize!.height.toInt()}'}'
                  : null,
              onDetails: hit == null
                  ? null
                  : () => SpeciesInfoOverlay.show(
                      context,
                      ref,
                      scientificName: hit.scientificName,
                      commonName: hit.displayName,
                    ),
              onAction: () => setState(() {
                if (selected != null) {
                  _clearTracking();
                } else {
                  _showStats = !_showStats;
                }
              }),
            ),
          ),
          // The zoom control opens a local magnifier without changing the lens.
          Positioned(
            left: sidePanel ? null : 0,
            right: sidePanel ? 12 : 0,
            width: sidePanel ? 88 : null,
            bottom: 104,
            child: Center(
              child: Tooltip(
                message: l10n.cameraAim,
                child: TextButton(
                  onPressed: _canSave
                      ? () => _aim(selected == null ? const Offset(.5, .5) : marker)
                      : null,
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.white,
                    disabledForegroundColor: Colors.white70,
                    backgroundColor: Colors.black54,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(60, 40),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    if (_canSave) ...[
                      const Icon(AppIcons.zoomIn, size: 18),
                      const SizedBox(width: 4),
                    ],
                    Flexible(child: Text('${_zoom.toStringAsFixed(1)}×',
                        maxLines: 1, overflow: TextOverflow.ellipsis)),
                  ]),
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
              bottom: sidePanel ? 6 : 150,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.red.shade700,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.fiber_manual_record,
                        color: Colors.white,
                        size: 16,
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          '录制中 ${_recordElapsed()}${_recordingLabeled ? ' · 带框和标签' : ''}  再按方块按钮停止',
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          // Use the free right margin on wide screens.
          // ("保存到批量记录" was moved to the top-right AppBar so it never covers the preview.)
          Positioned(
            left: sidePanel ? null : 0,
            right: sidePanel ? 12 : 0,
            width: sidePanel ? 88 : null,
            bottom: 20,
            child: Center(
              child: Semantics(
                button: true,
                label: _recording ? '停止录制' : '开始录制',
                child: GestureDetector(
                  onTap: _recordBusy || _saving || _reviewing
                      ? null
                      : _toggleRecording,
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
                                strokeWidth: 3,
                                color: Colors.white,
                              ),
                            )
                          : AnimatedContainer(
                              duration: const Duration(milliseconds: 200),
                              width: _recording ? 32 : 60,
                              height: _recording ? 32 : 60,
                              decoration: BoxDecoration(
                                color: Colors.red,
                                borderRadius: BorderRadius.circular(
                                  _recording ? 6 : 30,
                                ),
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
                        const Text(
                          '正在把框和标签写入视频…',
                          style: TextStyle(color: Colors.white, fontSize: 16),
                        ),
                        const SizedBox(height: 14),
                        LinearProgressIndicator(value: _labelProgress),
                        const SizedBox(height: 8),
                        Text(
                          '${(_labelProgress * 100).toStringAsFixed(0)}%',
                          style: const TextStyle(color: Colors.white),
                        ),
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
              bottom: sidePanel ? 52 : 190,
              child: Container(
                padding: const EdgeInsets.all(10),
                color: Colors.black54,
                child: Text(
                  _savedMessage!,
                  style: const TextStyle(color: Colors.white),
                  textAlign: TextAlign.center,
                ),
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
