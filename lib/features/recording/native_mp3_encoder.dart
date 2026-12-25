import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Thin bridge to the Android pure-Java LAME MP3 encoder (`jump3r`).
class NativeMp3Encoder {
  NativeMp3Encoder._();

  static const MethodChannel _channel = MethodChannel('com.birdnet/mp3_encoder');

  /// Returns `true` when [wavPath] was successfully encoded to [mp3Path].
  /// Always returns `false` on non-Android platforms or encoding errors so
  /// callers can gracefully fall back to WAV.
  static Future<bool> encodeWavToMp3({
    required String wavPath,
    required String mp3Path,
    int bitrateKbps = 128,
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('encodeWavToMp3', {
        'wavPath': wavPath,
        'mp3Path': mp3Path,
        'bitrate': bitrateKbps,
      });
      return ok == true;
    } catch (e) {
      debugPrint('[NativeMp3Encoder] encode failed: $e');
      return false;
    }
  }
}
