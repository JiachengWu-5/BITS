import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../../features/history/services/share_file_params.dart';
import '../services/media_save_service.dart';

/// Zero-dependency controller backed by Android's `NativeVideoPlayerChannel`
/// (`MediaPlayer` + `TextureRegistry`).
class NativeVideoPlayerController {
  NativeVideoPlayerController();

  static const MethodChannel _channel = MethodChannel('com.birdnet/video_player');

  int? _playerId;
  int? _textureId;
  int _width = 16;
  int _height = 9;
  Duration _duration = Duration.zero;
  Duration _position = Duration.zero;
  bool _isPlaying = false;
  bool _isCompleted = false;
  bool _isMuted = false;
  bool _disposed = false;

  int? get textureId => _textureId;
  int get width => _width;
  int get height => _height;
  double get aspectRatio => _height > 0 ? (_width / _height) : (16 / 9);
  Duration get duration => _duration;
  Duration get position => _position;
  bool get isPlaying => _isPlaying;
  bool get isCompleted => _isCompleted;
  bool get isMuted => _isMuted;
  bool get isInitialized => _playerId != null && _textureId != null && !_disposed;

  Future<void> initialize(String path, {bool looping = false}) async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('当前平台暂不支持应用内视频放映');
    }
    final res = await _channel.invokeMapMethod<String, dynamic>('create', {
      'path': path,
      'looping': looping,
    });
    if (res == null) {
      throw StateError('无法初始化视频播放器');
    }
    if (_disposed) {
      final pid = (res['playerId'] as num?)?.toInt();
      if (pid != null) {
        try {
          await _channel.invokeMethod<void>('dispose', {'playerId': pid});
        } catch (_) {}
      }
      return;
    }
    _playerId = (res['playerId'] as num?)?.toInt();
    _textureId = (res['textureId'] as num?)?.toInt();
    _width = ((res['width'] as num?)?.toInt() ?? 16).clamp(1, 16384);
    _height = ((res['height'] as num?)?.toInt() ?? 9).clamp(1, 16384);
    _duration = Duration(
      milliseconds: ((res['durationMs'] as num?)?.toInt() ?? 0).clamp(0, 1 << 30),
    );
    _position = Duration.zero;
    _isPlaying = false;
    _isCompleted = false;
  }

  Future<void> play() async {
    final pid = _playerId;
    if (pid == null || _disposed) return;
    if (_isCompleted) {
      await seekTo(Duration.zero);
    }
    await _channel.invokeMethod<void>('play', {'playerId': pid});
    _isPlaying = true;
    _isCompleted = false;
  }

  Future<void> pause() async {
    final pid = _playerId;
    if (pid == null || _disposed) return;
    await _channel.invokeMethod<void>('pause', {'playerId': pid});
    _isPlaying = false;
  }

  Future<void> togglePlay() async {
    if (_isPlaying) {
      await pause();
    } else {
      await play();
    }
  }

  /// Leave one second to see a last-frame sighting before playback stops.
  static Duration reviewStart(Duration requested, Duration duration) {
    final lastStart = duration - const Duration(seconds: 1);
    if (requested.isNegative || lastStart.isNegative) return Duration.zero;
    return requested > lastStart ? lastStart : requested;
  }

  Future<void> seekTo(Duration pos, {bool review = false}) async {
    final pid = _playerId;
    if (pid == null || _disposed) return;
    final ms = pos.inMilliseconds.clamp(0, _duration.inMilliseconds);
    await _channel.invokeMethod<void>('seekTo', {
      'playerId': pid,
      'positionMs': ms,
      if (review) 'review': true,
    });
    _position = Duration(milliseconds: ms);
    _isCompleted = false;
  }

  Future<void> setMuted(bool muted) async {
    final pid = _playerId;
    if (pid == null || _disposed) return;
    final vol = muted ? 0.0 : 1.0;
    await _channel.invokeMethod<void>('setVolume', {
      'playerId': pid,
      'volume': vol,
    });
    _isMuted = muted;
  }

  Future<void> pollState() async {
    final pid = _playerId;
    if (pid == null || _disposed) return;
    final state = await _channel.invokeMapMethod<String, dynamic>('getState', {
      'playerId': pid,
    });
    if (state == null || _disposed) return;
    _position = Duration(
      milliseconds: ((state['positionMs'] as num?)?.toInt() ?? 0).clamp(0, 1 << 30),
    );
    _duration = Duration(
      milliseconds: ((state['durationMs'] as num?)?.toInt() ?? _duration.inMilliseconds)
          .clamp(0, 1 << 30),
    );
    _isPlaying = state['isPlaying'] as bool? ?? false;
    _isCompleted = state['isCompleted'] as bool? ?? false;
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final pid = _playerId;
    _playerId = null;
    _textureId = null;
    if (pid != null) {
      try {
        await _channel.invokeMethod<void>('dispose', {'playerId': pid});
      } catch (_) {}
    }
  }
}

String _formatDur(Duration d) {
  final totalSec = d.inSeconds.clamp(0, 99 * 3600);
  final m = (totalSec ~/ 60).toString().padLeft(2, '0');
  final s = (totalSec % 60).toString().padLeft(2, '0');
  return '$m:$s';
}

/// Reusable inline video player supporting play/pause, scrubbing, mute, and
/// opening a full-screen player with save/share actions.
class InlineVideoPlayer extends StatefulWidget {
  const InlineVideoPlayer({
    super.key,
    required this.videoPath,
    this.title,
    this.autoPlay = false,
    this.initialPosition,
    this.looping = false,
    this.showFullscreenButton = true,
    this.maxHeight = 360,
  });

  final String videoPath;
  final String? title;
  final bool autoPlay;
  final Duration? initialPosition;
  final bool looping;
  final bool showFullscreenButton;
  final double? maxHeight;

  @override
  State<InlineVideoPlayer> createState() => InlineVideoPlayerState();
}

class InlineVideoPlayerState extends State<InlineVideoPlayer> {
  NativeVideoPlayerController? _controller;
  Timer? _ticker;
  String? _error;
  bool _loading = true;
  bool _dragging = false;
  double _dragMs = 0;

  @override
  void initState() {
    super.initState();
    _initPlayer();
  }

  @override
  void didUpdateWidget(covariant InlineVideoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.videoPath != widget.videoPath) {
      _disposePlayer();
      _initPlayer();
    }
  }

  Future<void> _initPlayer() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    if (!File(widget.videoPath).existsSync()) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '视频文件已不在本机';
        });
      }
      return;
    }
    final ctrl = NativeVideoPlayerController();
    _controller = ctrl;
    try {
      await ctrl.initialize(widget.videoPath, looping: widget.looping);
      if (!mounted || _controller != ctrl) {
        await ctrl.dispose();
        return;
      }
      if (widget.initialPosition case final pos?) {
        await ctrl.seekTo(
          NativeVideoPlayerController.reviewStart(pos, ctrl.duration),
          review: true,
        );
        if (!mounted || _controller != ctrl) return;
      }
      if (widget.autoPlay) {
        await ctrl.play();
      }
      if (!mounted || _controller != ctrl) return;
      _startTicker();
      setState(() => _loading = false);
    } catch (e) {
      await ctrl.dispose();
      if (_controller == ctrl) _controller = null;
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '$e';
        });
      }
    }
  }

  void _startTicker() {
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(milliseconds: 200), (_) async {
      final ctrl = _controller;
      if (ctrl == null || !ctrl.isInitialized || _dragging) return;
      try {
        await ctrl.pollState();
        if (mounted) setState(() {});
      } catch (_) {}
    });
  }

  void _disposePlayer() {
    _ticker?.cancel();
    _ticker = null;
    final old = _controller;
    _controller = null;
    if (old != null) unawaited(old.dispose());
  }

  @override
  void dispose() {
    _disposePlayer();
    super.dispose();
  }

  Future<void> _togglePlay() async {
    final ctrl = _controller;
    if (ctrl == null || !ctrl.isInitialized) return;
    await ctrl.togglePlay();
    if (mounted) setState(() {});
  }

  Future<void> pauseForReview() async {
    final ctrl = _controller;
    if (ctrl != null && ctrl.isPlaying) {
      await ctrl.pause();
      if (mounted) setState(() {});
    }
  }

  Future<void> _openFullscreen() async {
    await pauseForReview();
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => FullScreenVideoPlayerScreen(
          videoPath: widget.videoPath,
          title: widget.title ?? '视频播放',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = _controller;
    Widget surface;
    if (_loading) {
      surface = const Center(
        child: CircularProgressIndicator(color: Colors.white),
      );
    } else if (_error != null || ctrl == null || !ctrl.isInitialized) {
      surface = Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            _error ?? '无法播放视频',
            style: const TextStyle(color: Colors.white70),
            textAlign: TextAlign.center,
          ),
        ),
      );
    } else {
      final texId = ctrl.textureId!;
      surface = GestureDetector(
        onTap: _togglePlay,
        behavior: HitTestBehavior.opaque,
        child: Stack(
          alignment: Alignment.center,
          children: [
            AspectRatio(
              aspectRatio: ctrl.aspectRatio.clamp(0.35, 3.0),
              child: Texture(textureId: texId),
            ),
            if (!ctrl.isPlaying)
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.52),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.play_arrow_rounded,
                  color: Colors.white,
                  size: 40,
                ),
              ),
          ],
        ),
      );
    }

    final durMs = (ctrl?.duration.inMilliseconds ?? 0).toDouble();
    final curMs = _dragging
        ? _dragMs
        : (ctrl?.position.inMilliseconds ?? 0).toDouble().clamp(0.0, durMs > 0 ? durMs : 1.0);

    final playerBox = Container(
      color: Colors.black,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Center(child: surface),
          ),
          if (ctrl != null && ctrl.isInitialized)
            Container(
              color: Colors.black.withValues(alpha: 0.85),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Row(
                children: [
                  IconButton(
                    iconSize: 22,
                    color: Colors.white,
                    onPressed: _togglePlay,
                    icon: Icon(
                      ctrl.isPlaying
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                    ),
                  ),
                  Expanded(
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 2.5,
                        thumbShape: const RoundSliderThumbShape(
                          enabledThumbRadius: 6,
                        ),
                      ),
                      child: Slider(
                        min: 0,
                        max: durMs > 0 ? durMs : 1.0,
                        value: curMs.clamp(0.0, durMs > 0 ? durMs : 1.0),
                        activeColor: Colors.amberAccent,
                        inactiveColor: Colors.white24,
                        onChangeStart: (v) => setState(() {
                          _dragging = true;
                          _dragMs = v;
                        }),
                        onChanged: (v) => setState(() => _dragMs = v),
                        onChangeEnd: (v) async {
                          await ctrl.seekTo(Duration(milliseconds: v.round()));
                          if (mounted) setState(() => _dragging = false);
                        },
                      ),
                    ),
                  ),
                  Text(
                    '${_formatDur(Duration(milliseconds: curMs.round()))} / ${_formatDur(ctrl.duration)}',
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
                  IconButton(
                    iconSize: 20,
                    color: Colors.white,
                    onPressed: () async {
                      await ctrl.setMuted(!ctrl.isMuted);
                      if (mounted) setState(() {});
                    },
                    icon: Icon(
                      ctrl.isMuted ? Icons.volume_off : Icons.volume_up,
                    ),
                  ),
                  if (widget.showFullscreenButton)
                    IconButton(
                      iconSize: 20,
                      color: Colors.white,
                      tooltip: '全屏播放',
                      onPressed: _openFullscreen,
                      icon: const Icon(Icons.fullscreen),
                    ),
                ],
              ),
            ),
        ],
      ),
    );

    if (widget.maxHeight != null) {
      return ConstrainedBox(
        constraints: BoxConstraints(maxHeight: widget.maxHeight!, minHeight: 180),
        child: playerBox,
      );
    }
    return playerBox;
  }
}

/// Full-screen video player with top-right Save to Gallery and Share (.mp4).
class FullScreenVideoPlayerScreen extends StatefulWidget {
  const FullScreenVideoPlayerScreen({
    super.key,
    required this.videoPath,
    required this.title,
    this.initialPosition,
  });

  final String videoPath;
  final String title;
  final Duration? initialPosition;

  @override
  State<FullScreenVideoPlayerScreen> createState() =>
      _FullScreenVideoPlayerScreenState();
}

class _FullScreenVideoPlayerScreenState
    extends State<FullScreenVideoPlayerScreen> {
  bool _saving = false;

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final saved = await MediaSaveService.saveFile(
        widget.videoPath,
        mimeType: mimeTypeForSharedPath(widget.videoPath),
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
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _share() async {
    try {
      await SharePlus.instance.share(shareParamsForFile(widget.videoPath));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('分享失败：$e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(widget.title, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: '保存到相册',
            onPressed: _saving ? null : _save,
            icon: _saving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.download_outlined),
          ),
          IconButton(
            tooltip: '导出 / 分享 (.mp4)',
            onPressed: _share,
            icon: const Icon(Icons.share_outlined),
          ),
        ],
      ),
      body: SafeArea(
        child: InlineVideoPlayer(
          videoPath: widget.videoPath,
          title: widget.title,
          autoPlay: true,
          initialPosition: widget.initialPosition,
          showFullscreenButton: false,
          maxHeight: null,
        ),
      ),
    );
  }
}
