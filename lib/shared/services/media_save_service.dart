import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

/// Saves exported videos, photos, posters, and audio clips directly to visible
/// device storage (Android MediaStore `Movies/BITS`, `Pictures/BITS`,
/// `Music/BITS`, or `Download/BITS`).
class MediaSaveService {
  MediaSaveService._();

  static const MethodChannel _channel = MethodChannel('com.birdnet/media_save');

  /// Saves [filePath] to a public media folder and returns a human-readable
  /// destination string. Throws on failure.
  static Future<String> saveFile(
    String filePath, {
    String? fileName,
    String? mimeType,
    String subfolder = 'BITS',
  }) async {
    final name = (fileName != null && fileName.isNotEmpty)
        ? fileName
        : p.basename(filePath);
    if (!Platform.isAndroid) {
      return filePath;
    }
    final saved = await _channel.invokeMethod<String>('saveFile', {
      'path': filePath,
      'fileName': name,
      'mimeType': mimeType ?? _guessMime(name),
      'subfolder': subfolder,
    });
    if (saved == null || saved.isEmpty) {
      throw StateError('Failed to save $name');
    }
    return saved;
  }

  static String _guessMime(String fileName) {
    switch (p.extension(fileName).toLowerCase()) {
      case '.mp4':
        return 'video/mp4';
      case '.mov':
        return 'video/quicktime';
      case '.png':
        return 'image/png';
      case '.jpg':
      case '.jpeg':
        return 'image/jpeg';
      case '.webp':
        return 'image/webp';
      case '.mp3':
        return 'audio/mpeg';
      case '.wav':
        return 'audio/wav';
      case '.flac':
        return 'audio/flac';
      case '.m4a':
        return 'audio/mp4';
      default:
        return 'application/octet-stream';
    }
  }
}
