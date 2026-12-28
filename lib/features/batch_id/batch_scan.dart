import 'dart:math' as math;

/// Per-import choice. No change to the model window, scores, or thresholds.
enum BatchScan {
  quick,
  detailed;

  static const maxAudioWindows = 40;
  static const videoPageSize = 15;
  static const videoStepMs = 1000;

  static bool longAudio(int samples, int rate, int windowSeconds) =>
      samples > (maxAudioWindows - 1 + windowSeconds) * rate;

  static bool longVideo(int durationMs) =>
      durationMs > videoPageSize * videoStepMs;

  /// Window positions in samples. Even spacing includes both ends, while short
  /// inputs keep the legacy one-second step and final end-anchored window.
  Iterable<int> audioStarts({
    required int samples,
    required int rate,
    required int windowSeconds,
  }) sync* {
    final end = math.max(0, samples - windowSeconds * rate);
    if (this == quick && longAudio(samples, rate, windowSeconds)) {
      yield* _spread(end, maxAudioWindows);
      return;
    }
    for (var start = 0; start < end; start += rate) {
      yield start;
    }
    yield end;
  }

  /// Page JPEG extraction to bound both temporary storage and cancellation
  /// latency, regardless of how many minutes the recording spans.
  Iterable<List<int>> videoPages(int durationMs, {double? fps}) sync* {
    // Estimate the start of the final video frame. Container duration may
    // also include trailing audio padding or part of a frame.
    final frameMs = fps != null && fps.isFinite && fps > 0
        ? (videoStepMs / fps).round().clamp(1, videoStepMs)
        : 1;
    final end = math.max(1, durationMs - frameMs + 1);
    if (this == quick && longVideo(durationMs)) {
      yield _spread(end - 1, videoPageSize).toList();
      return;
    }
    for (var page = 0; page < end; page += videoPageSize * videoStepMs) {
      yield [
        for (var i = 0; i < videoPageSize && page + i * videoStepMs < end; i++)
          page + i * videoStepMs,
      ];
    }
  }

  static Iterable<int> _spread(int end, int count) sync* {
    for (var i = 0; i < count; i++) {
      yield i * end ~/ (count - 1);
    }
  }
}
