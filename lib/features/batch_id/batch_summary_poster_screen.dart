import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../shared/services/media_save_service.dart';
import '../history/services/share_file_params.dart';
import 'batch_record.dart';

/// Generates a shareable birding summary poster (species count, record stats,
/// photo collage, and top species list) directly on-device.
class BatchSummaryPosterScreen extends StatefulWidget {
  const BatchSummaryPosterScreen({
    super.key,
    required this.records,
    required this.lifeList,
    required this.threshold,
  });

  final List<BatchRecord> records;
  final List<LifeListEntry> lifeList;
  final double threshold;

  @override
  State<BatchSummaryPosterScreen> createState() =>
      _BatchSummaryPosterScreenState();
}

class _BatchSummaryPosterScreenState extends State<BatchSummaryPosterScreen> {
  final GlobalKey _posterKey = GlobalKey();
  bool _exporting = false;

  Future<File?> _renderPosterPng() async {
    final ro = _posterKey.currentContext?.findRenderObject();
    if (ro is! RenderRepaintBoundary) return null;
    final image = await ro.toImage(pixelRatio: 2.5);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    if (byteData == null) return null;
    final tmp = await getTemporaryDirectory();
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final file = File(p.join(tmp.path, 'BITS_birding_summary_$stamp.png'));
    await file.writeAsBytes(byteData.buffer.asUint8List(), flush: true);
    return file;
  }

  Future<void> _savePoster() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final file = await _renderPosterPng();
      if (file == null) return;
      final saved = await MediaSaveService.saveFile(
        file.path,
        mimeType: 'image/png',
        subfolder: 'BITS',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('海报已保存到 $saved')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _sharePoster() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final file = await _renderPosterPng();
      if (file == null) return;
      await SharePlus.instance.share(
        shareParamsForFile(file.path, subject: 'BITS 观鸟总结'),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('分享失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final photoRecords = widget.records
        .where((r) =>
            r.kind == BatchMediaKind.photo &&
            !r.isRejected &&
            r.sourcePath.isNotEmpty &&
            File(r.sourcePath).existsSync())
        .toList()
      ..sort((a, b) =>
          (b.effectiveQualityScore ?? 0).compareTo(a.effectiveQualityScore ?? 0));
    final thumbs = photoRecords.take(6).toList();
    final topSpecies = widget.lifeList.take(8).toList();
    final audioCount =
        widget.records.where((r) => r.kind == BatchMediaKind.audio).length;
    final videoCount =
        widget.records.where((r) => r.kind == BatchMediaKind.video).length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('观鸟总结海报'),
        actions: [
          IconButton(
            tooltip: '保存到相册',
            onPressed: _exporting ? null : _savePoster,
            icon: _exporting
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.download_outlined),
          ),
          IconButton(
            tooltip: '分享海报',
            onPressed: _exporting ? null : _sharePoster,
            icon: const Icon(Icons.share_outlined),
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: RepaintBoundary(
              key: _posterKey,
              child: Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [Color(0xFF0E1B1E), Color(0xFF1A2F2A), Color(0xFF0B1416)],
                  ),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: Colors.white12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.eco_outlined, color: Color(0xFFFFD600)),
                        const SizedBox(width: 8),
                        const Text(
                          'BITS 观鸟档案',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 20,
                            fontWeight: FontWeight.bold,
                            letterSpacing: 1.2,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '${DateTime.now().year}',
                          style: const TextStyle(
                            color: Color(0xFFFFD600),
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        _StatBlock('观察鸟种', '${widget.lifeList.length}'),
                        _StatBlock('总记录', '${widget.records.length}'),
                        _StatBlock('照片', '${photoRecords.length}'),
                        _StatBlock('音/视频', '${audioCount + videoCount}'),
                      ],
                    ),
                    if (thumbs.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      GridView.count(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        crossAxisCount: thumbs.length == 1 ? 1 : 3,
                        crossAxisSpacing: 6,
                        mainAxisSpacing: 6,
                        children: [
                          for (final r in thumbs)
                            ClipRRect(
                              borderRadius: BorderRadius.circular(10),
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  Image.file(
                                    File(r.sourcePath),
                                    fit: BoxFit.cover,
                                  ),
                                  Positioned(
                                    left: 0,
                                    right: 0,
                                    bottom: 0,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 4, vertical: 2),
                                      color: Colors.black54,
                                      child: Text(
                                        r.displayHit(widget.threshold)?.displayName ??
                                            '',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 10,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ],
                    if (topSpecies.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      const Text(
                        '高频记录鸟种',
                        style: TextStyle(
                          color: Colors.white70,
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final s in topSpecies)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 5),
                              decoration: BoxDecoration(
                                color: Colors.white10,
                                borderRadius: BorderRadius.circular(16),
                              ),
                              child: Text(
                                '${s.displayName} ×${s.count}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 16),
                    const Text(
                      '100% 离线端侧 AI 识别 · BITS',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white38, fontSize: 11),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _StatBlock extends StatelessWidget {
  const _StatBlock(this.label, this.value);
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        children: [
          Text(
            value,
            style: const TextStyle(
              color: Color(0xFFFFD600),
              fontSize: 22,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            label,
            style: const TextStyle(color: Colors.white70, fontSize: 11),
          ),
        ],
      ),
    );
  }
}
