import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';

import '../../shared/providers/detection_label_style_provider.dart';
import 'batch_record.dart';
import 'detection_box_painter.dart';

/// Result of saving one annotated identification photo onto the device.
class AnnotatedPhotoSaveResult {
  const AnnotatedPhotoSaveResult({
    required this.fileName,
    required this.location,
  });

  final String fileName;
  final String location;
}

/// User choice from the export dialog.
class AnnotatedPhotoExportChoice {
  const AnnotatedPhotoExportChoice({required this.showConfidence});

  final bool showConfidence;
}

typedef AnnotatedPhotoSaver = Future<String> Function(
  Uint8List bytes,
  String fileName,
);

const MethodChannel _galleryChannel = MethodChannel('com.birdnet/gallery_save');

/// Photos that still have a source file and at least one detection box.
bool canExportAnnotatedPhoto(BatchRecord record) {
  if (record.kind != BatchMediaKind.photo) return false;
  if (record.detections.isEmpty) return false;
  if (record.sourcePath.isEmpty) return false;
  return File(record.sourcePath).existsSync();
}

List<BatchRecord> annotatedPhotosForExport(Iterable<BatchRecord> records) {
  return [
    for (final r in records)
      if (canExportAnnotatedPhoto(r)) r,
  ];
}

String annotatedExportFileName(BatchRecord record, {DateTime? now}) {
  final stamp = now ?? DateTime.now();
  final raw = p.basenameWithoutExtension(record.sourceName);
  final safe = raw.replaceAll(RegExp(r'[^\w\u4e00-\u9fff\-]+'), '_');
  final base = safe.isEmpty ? 'photo' : safe;
  final ts =
      '${stamp.year}${_two(stamp.month)}${_two(stamp.day)}_${_two(stamp.hour)}${_two(stamp.minute)}${_two(stamp.second)}';
  return 'BITS_${base}_$ts.jpg';
}

String _two(int n) => n.toString().padLeft(2, '0');

/// Decode, bake EXIF orientation, and paint the same overlay the result
/// screen uses. [showConfidence] false omits the percentage on both the
/// regular labels and the 雷霆大字 caption.
Future<Uint8List> renderAnnotatedPhoto({
  required Uint8List sourceBytes,
  required List<BatchDetection> detections,
  required DetectionLabelStyle style,
  required bool showConfidence,
  double threshold = 0.0,
}) async {
  final decoded = img.decodeImage(sourceBytes);
  if (decoded == null) {
    throw const FormatException('无法读取照片');
  }
  final upright = img.bakeOrientation(decoded);
  // Re-encode so Flutter's codec sees already-upright pixels.
  final uprightJpg = Uint8List.fromList(img.encodeJpg(upright, quality: 95));
  final codec = await ui.instantiateImageCodec(uprightJpg);
  final frame = await codec.getNextFrame();
  final src = frame.image;
  try {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImage(src, ui.Offset.zero, ui.Paint());

    if (detections.isNotEmpty) {
      // Paint at a logical size close to the on-screen preview, then scale
      // so stroke widths and fonts keep the same proportion as on screen.
      const logicalW = 480.0;
      final logicalH = logicalW * src.height / src.width;
      canvas.save();
      canvas.scale(src.width / logicalW, src.height / logicalH);
      DetectionBoxPainter(
        detections: detections,
        threshold: threshold,
        style: style,
        strokeWidth: 3.0,
        fontSize: 18.0,
        showConfidence: showConfidence,
      ).paint(canvas, ui.Size(logicalW, logicalH));
      canvas.restore();
    }

    final picture = recorder.endRecording();
    final out = await picture.toImage(src.width, src.height);
    picture.dispose();
    try {
      final rgba = await out.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (rgba == null) {
        throw StateError('无法编码标注图');
      }
      final encoded = img.Image.fromBytes(
        width: out.width,
        height: out.height,
        bytes: rgba.buffer,
        bytesOffset: rgba.offsetInBytes,
        numChannels: 4,
        order: img.ChannelOrder.rgba,
      );
      return Uint8List.fromList(img.encodeJpg(encoded, quality: 92));
    } finally {
      out.dispose();
    }
  } finally {
    src.dispose();
  }
}

Future<AnnotatedPhotoSaveResult> exportAnnotatedPhoto({
  required BatchRecord record,
  required DetectionLabelStyle style,
  required bool showConfidence,
  AnnotatedPhotoSaver? saveBytes,
  DateTime? now,
}) async {
  if (!canExportAnnotatedPhoto(record)) {
    throw StateError('这张照片没有可导出的标注');
  }
  final sourceBytes = await File(record.sourcePath).readAsBytes();
  final annotated = await renderAnnotatedPhoto(
    sourceBytes: sourceBytes,
    detections: record.detections,
    style: style,
    showConfidence: showConfidence,
  );
  final fileName = annotatedExportFileName(record, now: now);
  final saver = saveBytes ?? saveAnnotatedImageToDevice;
  final location = await saver(annotated, fileName);
  return AnnotatedPhotoSaveResult(fileName: fileName, location: location);
}

/// Writes [bytes] into the phone gallery under Pictures/BITS.
Future<String> saveAnnotatedImageToDevice(
  Uint8List bytes,
  String fileName,
) async {
  if (Platform.isAndroid) {
    try {
      return await _invokeGallerySave(bytes, fileName);
    } on PlatformException catch (e) {
      if (e.code != 'NEED_PERMISSION') rethrow;
      final status = await Permission.storage.request();
      if (!status.isGranted) {
        throw StateError('需要存储权限才能保存到相册');
      }
      return _invokeGallerySave(bytes, fileName);
    }
  }
  final dir = Directory('${Directory.systemTemp.path}/BITS');
  await dir.create(recursive: true);
  final file = File('${dir.path}/$fileName');
  await file.writeAsBytes(bytes, flush: true);
  return file.path;
}

Future<String> _invokeGallerySave(Uint8List bytes, String fileName) async {
  final location = await _galleryChannel.invokeMethod<String>('saveImage', {
    'bytes': bytes,
    'fileName': fileName,
    'mimeType': 'image/jpeg',
  });
  if (location == null || location.isEmpty) {
    throw StateError('保存到相册失败');
  }
  return location;
}

/// Long-press menu: one action that allows saving the annotated photo locally.
Future<bool> showAnnotatedPhotoSaveSheet(BuildContext context) async {
  final chosen = await showModalBottomSheet<bool>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.save_alt),
            title: const Text('保存带标注的图片到本地'),
            onTap: () => Navigator.pop(ctx, true),
          ),
        ],
      ),
    ),
  );
  return chosen == true;
}

/// Shows the long-press save action, then the hide-confidence dialog, then
/// writes the annotated photo to the gallery.
Future<void> promptSaveAnnotatedPhoto(
  BuildContext context, {
  required BatchRecord record,
  required DetectionLabelStyle style,
  AnnotatedPhotoSaver? saveBytes,
}) async {
  if (!canExportAnnotatedPhoto(record)) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('这张照片没有可保存的标注')),
    );
    return;
  }
  final allow = await showAnnotatedPhotoSaveSheet(context);
  if (!allow || !context.mounted) return;
  final choice = await showAnnotatedPhotoExportDialog(context);
  if (choice == null || !context.mounted) return;
  try {
    final saved = await exportAnnotatedPhoto(
      record: record,
      style: style,
      showConfidence: choice.showConfidence,
      saveBytes: saveBytes,
    );
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已保存到本机：${saved.location}')),
    );
  } catch (e) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('保存失败：$e')),
    );
  }
}

Future<AnnotatedPhotoExportChoice?> showAnnotatedPhotoExportDialog(
  BuildContext context, {
  int photoCount = 1,
}) {
  var hideConfidence = false;
  return showDialog<AnnotatedPhotoExportChoice>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) => AlertDialog(
        title: const Text('保存标注图'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              photoCount > 1
                  ? '将 $photoCount 张带标注的识别照片保存到本机相册的 Pictures/BITS 文件夹。'
                  : '将带标注的识别照片保存到本机相册的 Pictures/BITS 文件夹。',
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('隐藏置信度'),
              subtitle: const Text('标注上只保留物种名，不显示百分比。'),
              value: hideConfidence,
              onChanged: (v) => setLocal(() => hideConfidence = v),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(
              ctx,
              AnnotatedPhotoExportChoice(showConfidence: !hideConfidence),
            ),
            child: const Text('保存到本机'),
          ),
        ],
      ),
    ),
  );
}
