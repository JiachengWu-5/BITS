import 'dart:io';
import 'dart:typed_data';

class BatchMediaMeta {
  const BatchMediaMeta({
    this.captureTime,
    this.latitude,
    this.longitude,
    this.captureTimeFromExif = false,
  });

  final DateTime? captureTime;
  final double? latitude;
  final double? longitude;
  /// True when [captureTime] came from EXIF DateTimeOriginal / DateTime.
  final bool captureTimeFromExif;

  static Future<BatchMediaMeta> fromFile(String path) async {
    final lower = path.toLowerCase();
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
      final bytes = await File(path).readAsBytes();
      return fromJpegBytes(bytes) ??
          BatchMediaMeta(captureTime: await File(path).lastModified());
    }
    try {
      return BatchMediaMeta(captureTime: await File(path).lastModified());
    } catch (_) {
      return const BatchMediaMeta();
    }
  }

  static BatchMediaMeta? fromJpegBytes(Uint8List bytes) {
    // Minimal EXIF reader for DateTimeOriginal + GPS when present.
    if (bytes.length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) {
      return null;
    }
    var offset = 2;
    Uint8List? exifPayload;
    while (offset + 4 < bytes.length) {
      if (bytes[offset] != 0xFF) break;
      final marker = bytes[offset + 1];
      if (marker == 0xDA) break; // SOS
      final len = (bytes[offset + 2] << 8) | bytes[offset + 3];
      if (len < 2 || offset + 2 + len > bytes.length) break;
      if (marker == 0xE1) {
        final start = offset + 4;
        final end = offset + 2 + len;
        if (end - start >= 6 &&
            bytes[start] == 0x45 &&
            bytes[start + 1] == 0x78 &&
            bytes[start + 2] == 0x69 &&
            bytes[start + 3] == 0x66 &&
            bytes[start + 4] == 0x00 &&
            bytes[start + 5] == 0x00) {
          exifPayload = bytes.sublist(start + 6, end);
          break;
        }
      }
      offset += 2 + len;
    }
    if (exifPayload == null) return null;
    return _parseExif(exifPayload);
  }

  static BatchMediaMeta? _parseExif(Uint8List tiff) {
    if (tiff.length < 8) return null;
    final endian = tiff[0] == 0x49 && tiff[1] == 0x49
        ? Endian.little
        : (tiff[0] == 0x4D && tiff[1] == 0x4D ? Endian.big : null);
    if (endian == null) return null;
    final bd = ByteData.sublistView(tiff);
    final ifd0 = bd.getUint32(4, endian);
    DateTime? capture;
    double? lat;
    double? lon;

    void walkIfd(int ifdOffset, {required bool isGps}) {
      if (ifdOffset <= 0 || ifdOffset + 2 > tiff.length) return;
      final count = bd.getUint16(ifdOffset, endian);
      for (var i = 0; i < count; i++) {
        final entry = ifdOffset + 2 + i * 12;
        if (entry + 12 > tiff.length) break;
        final tag = bd.getUint16(entry, endian);
        final type = bd.getUint16(entry + 2, endian);
        final num = bd.getUint32(entry + 4, endian);
        final valueOffset = entry + 8;
        int dataPos = valueOffset;
        final unit = _exifUnitSize(type);
        final nbytes = unit * num;
        if (nbytes > 4) {
          dataPos = bd.getUint32(valueOffset, endian);
        }
        if (!isGps) {
          if (tag == 0x8769 && type == 4 && num == 1) {
            // Exif IFD pointer
            walkIfd(bd.getUint32(valueOffset, endian), isGps: false);
          } else if (tag == 0x8825 && type == 4 && num == 1) {
            walkIfd(bd.getUint32(valueOffset, endian), isGps: true);
          } else if ((tag == 0x9003 || tag == 0x9004 || tag == 0x0132) &&
              type == 2) {
            final s = _readAscii(tiff, dataPos, num);
            capture ??= _parseExifDate(s);
          }
        } else {
          // GPS tags
          if (tag == 1 && type == 2) {
            // lat ref handled with tag 2
          } else if (tag == 2 && type == 5 && num == 3) {
            final ref = _findGpsRef(bd, tiff, ifdOffset, endian, 1);
            lat = _readGpsCoord(bd, tiff, dataPos, endian, ref);
          } else if (tag == 4 && type == 5 && num == 3) {
            final ref = _findGpsRef(bd, tiff, ifdOffset, endian, 3);
            lon = _readGpsCoord(bd, tiff, dataPos, endian, ref);
          }
        }
      }
    }

    walkIfd(ifd0, isGps: false);
    return BatchMediaMeta(
      captureTime: capture,
      latitude: lat,
      longitude: lon,
      captureTimeFromExif: capture != null,
    );
  }

  static int _exifUnitSize(int type) {
    switch (type) {
      case 1:
      case 2:
      case 7:
        return 1;
      case 3:
        return 2;
      case 4:
      case 9:
        return 4;
      case 5:
      case 10:
        return 8;
      default:
        return 1;
    }
  }

  static String _readAscii(Uint8List data, int pos, int num) {
    if (pos < 0 || pos >= data.length) return '';
    final end = (pos + num).clamp(0, data.length);
    final slice = data.sublist(pos, end);
    final zero = slice.indexOf(0);
    final bytes = zero >= 0 ? slice.sublist(0, zero) : slice;
    return String.fromCharCodes(bytes).trim();
  }

  static DateTime? _parseExifDate(String s) {
    // YYYY:MM:DD HH:MM:SS
    if (s.length < 19) return null;
    final norm = s.replaceFirst(':', '-').replaceFirst(':', '-');
    return DateTime.tryParse(norm.replaceFirst(' ', 'T'));
  }

  static String? _findGpsRef(
    ByteData bd,
    Uint8List tiff,
    int ifdOffset,
    Endian endian,
    int tag,
  ) {
    final count = bd.getUint16(ifdOffset, endian);
    for (var i = 0; i < count; i++) {
      final entry = ifdOffset + 2 + i * 12;
      if (bd.getUint16(entry, endian) != tag) continue;
      final type = bd.getUint16(entry + 2, endian);
      final num = bd.getUint32(entry + 4, endian);
      if (type != 2) return null;
      var dataPos = entry + 8;
      if (num > 4) dataPos = bd.getUint32(entry + 8, endian);
      return _readAscii(tiff, dataPos, num);
    }
    return null;
  }

  static double? _readGpsCoord(
    ByteData bd,
    Uint8List tiff,
    int dataPos,
    Endian endian,
    String? ref,
  ) {
    if (dataPos + 24 > tiff.length) return null;
    double rational(int off) {
      final num = bd.getUint32(off, endian);
      final den = bd.getUint32(off + 4, endian);
      if (den == 0) return 0;
      return num / den;
    }

    final d = rational(dataPos);
    final m = rational(dataPos + 8);
    final s = rational(dataPos + 16);
    var dec = d + m / 60.0 + s / 3600.0;
    if (ref == 'S' || ref == 'W') dec = -dec;
    return dec;
  }
}
