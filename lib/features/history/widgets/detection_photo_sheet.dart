// =============================================================================
// Detection Photo Sheet — Modal viewer for photo-bearing detections
// =============================================================================
//
// Visually mirrors [showClipPlayerSheet] so audio-clip and photo detections
// share one coherent review experience across Survey live map, Live/Point
// Count detection lists, and post-session Session Review.
// =============================================================================

import 'dart:async';
import 'dart:io';

import 'package:birdnet_live/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../../../core/theme/app_semantic_colors.dart';
import '../../../core/theme/score_colors.dart';
import '../../../shared/providers/settings_providers.dart';
import '../../../shared/services/media_save_service.dart';
import '../../../shared/utils/app_icons.dart';
import '../../../shared/utils/locale_time_format.dart';
import '../../../shared/widgets/detection_evidence_badge.dart';
import '../../../shared/widgets/species_thumbnail_image.dart';
import '../../explore/explore_providers.dart';
import '../../explore/widgets/species_info_overlay.dart';
import '../../live/live_session.dart';
import '../services/share_file_params.dart';
import 'detection_actions.dart';

/// Show the modal photo viewer for a [detection] that has a local photo file.
///
/// No-op if [DetectionRecord.photoPath] is missing or does not exist on disk.
Future<void> showDetectionPhotoSheet(
  BuildContext context, {
  required DetectionRecord detection,
  VoidCallback? onConfirmChanged,
  VoidCallback? onDelete,
  VoidCallback? onNoteChanged,
  VoidCallback? onPrevious,
  VoidCallback? onNext,
  LiveSession? session,
}) {
  final path = detection.photoPath;
  if (path == null || path.isEmpty || !File(path).existsSync()) {
    return Future.value();
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    builder: (_) => _DetectionPhotoSheet(
      detection: detection,
      photoPath: path,
      onConfirmChanged: onConfirmChanged,
      onDelete: onDelete,
      onNoteChanged: onNoteChanged,
      onPrevious: onPrevious,
      onNext: onNext,
      session: session,
    ),
  );
}

class _DetectionPhotoSheet extends ConsumerStatefulWidget {
  const _DetectionPhotoSheet({
    required this.detection,
    required this.photoPath,
    this.onConfirmChanged,
    this.onDelete,
    this.onNoteChanged,
    this.onPrevious,
    this.onNext,
    this.session,
  });

  final DetectionRecord detection;
  final String photoPath;
  final VoidCallback? onConfirmChanged;
  final VoidCallback? onDelete;
  final VoidCallback? onNoteChanged;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
  final LiveSession? session;

  @override
  ConsumerState<_DetectionPhotoSheet> createState() =>
      _DetectionPhotoSheetState();
}

class _DetectionPhotoSheetState extends ConsumerState<_DetectionPhotoSheet> {
  void _toggleConfirm() {
    setState(() {
      if (widget.detection.isConfirmed) {
        widget.detection.clearReview();
      } else {
        widget.detection.markConfirmed();
      }
    });
    widget.onConfirmChanged?.call();
  }

  Future<void> _sharePhoto(Rect origin) async {
    try {
      await SharePlus.instance.share(
        shareParamsForFile(
          widget.photoPath,
          text:
              '${widget.detection.commonName} (${widget.detection.confidencePercent})',
          sharePositionOrigin: origin,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('分享失败：$e')),
      );
    }
  }

  Future<void> _editNote() async {
    final l10n = AppLocalizations.of(context)!;
    final controller = TextEditingController(text: widget.detection.note ?? '');
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          widget.detection.hasNote
              ? l10n.detectionEditNote
              : l10n.detectionAddNote,
        ),
        content: TextField(
          controller: controller,
          maxLines: 4,
          minLines: 2,
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(l10n.sessionSave),
          ),
        ],
      ),
    );
    final text = controller.text.trim();
    controller.dispose();
    if (saved != true || !mounted) return;
    setState(() {
      widget.detection.note = text.isEmpty ? null : text;
    });
    widget.onNoteChanged?.call();
  }

  void _openFullScreen(String displayName) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _SessionPhotoFullScreenPage(
          photoPath: widget.photoPath,
          title: displayName,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context)!;
    final taxonomyAsync = ref.watch(taxonomyServiceProvider);
    final speciesLocale = ref.watch(effectiveSpeciesLocaleProvider);
    final showSciNames = ref.watch(showSciNamesProvider);
    final det = widget.detection;

    final displayName =
        taxonomyAsync.value
            ?.lookup(det.scientificName)
            ?.commonNameForLocale(speciesLocale) ??
        det.commonName;
    final scoreColor = ScoreColors.of(context).forScore(det.confidence);
    final timeStr = formatLocaleTime(
      det.timestamp,
      l10n.localeName,
      showSeconds: true,
      alwaysUse24HourFormat: MediaQuery.of(context).alwaysUse24HourFormat,
    );

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                SizedBox(
                  width: 56,
                  height: 38,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: SpeciesThumbnailImage(
                      assetImagePath: taxonomyAsync.value?.assetImagePath(
                        det.scientificName,
                      ),
                      fit: BoxFit.cover,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: InkWell(
                    onTap: () => SpeciesInfoOverlay.show(
                      context,
                      ref,
                      scientificName: det.scientificName,
                      commonName: displayName,
                    ),
                    borderRadius: BorderRadius.circular(6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          displayName,
                          style: theme.textTheme.titleMedium,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (showSciNames && det.scientificName.isNotEmpty)
                          Text(
                            taxonomyAsync.value?.displayScientificName(
                                  det.scientificName,
                                ) ??
                                det.scientificName,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontStyle: FontStyle.italic,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        const SizedBox(height: 2),
                        Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: scoreColor.withAlpha(40),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                det.confidencePercent,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scoreColor,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            if (det.evidence != null) ...[
                              const SizedBox(width: 8),
                              DetectionEvidenceBadge(
                                evidence: det.evidence,
                                size: 16,
                              ),
                            ],
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                timeStr,
                                style: theme.textTheme.labelSmall,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                if (widget.onConfirmChanged != null)
                  Tooltip(
                    message: det.isConfirmed
                        ? l10n.detectionUnconfirmTooltip
                        : l10n.detectionConfirmTooltip,
                    child: InkWell(
                      onTap: _toggleConfirm,
                      borderRadius: BorderRadius.circular(24),
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: Icon(
                          det.isConfirmed
                              ? AppIcons.checkCircle
                              : AppIcons.checkCircleOutline,
                          size: 28,
                          color: det.isConfirmed
                              ? AppSemanticColors.of(context).success
                              : theme.colorScheme.onSurface.withAlpha(120),
                        ),
                      ),
                    ),
                  ),
                DetectionActionsOverflow(
                  actions: DetectionActions(
                    onShare: (origin) => unawaited(_sharePhoto(origin)),
                    onDelete: widget.onDelete == null
                        ? null
                        : () {
                            Navigator.of(context).pop();
                            widget.onDelete!();
                          },
                    onEditNote: widget.onNoteChanged == null ? null : _editNote,
                    hasNote: det.hasNote,
                  ),
                  iconColor: theme.colorScheme.onSurface.withAlpha(140),
                ),
              ],
            ),
            const SizedBox(height: 12),
            GestureDetector(
              onTap: () => _openFullScreen(displayName),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: Stack(
                    fit: StackFit.passthrough,
                    children: [
                      Image.file(
                        File(widget.photoPath),
                        fit: BoxFit.cover,
                      ),
                      Positioned(
                        right: 8,
                        bottom: 8,
                        child: Container(
                          padding: const EdgeInsets.all(6),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.55),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            AppIcons.fullscreen,
                            size: 18,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (det.hasNote) ...[
              const SizedBox(height: 10),
              Text(
                det.note!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            if (widget.onPrevious != null || widget.onNext != null) ...[
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  IconButton(
                    iconSize: 28,
                    tooltip: l10n.playerPreviousDetection,
                    onPressed: widget.onPrevious == null
                        ? null
                        : () {
                            final cb = widget.onPrevious!;
                            Navigator.of(context).pop();
                            WidgetsBinding.instance.addPostFrameCallback(
                              (_) => cb(),
                            );
                          },
                    icon: const Icon(AppIcons.skipPreviousRounded),
                  ),
                  const SizedBox(width: 24),
                  IconButton(
                    iconSize: 28,
                    tooltip: l10n.playerNextDetection,
                    onPressed: widget.onNext == null
                        ? null
                        : () {
                            final cb = widget.onNext!;
                            Navigator.of(context).pop();
                            WidgetsBinding.instance.addPostFrameCallback(
                              (_) => cb(),
                            );
                          },
                    icon: const Icon(AppIcons.skipNextRounded),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _SessionPhotoFullScreenPage extends StatefulWidget {
  const _SessionPhotoFullScreenPage({
    required this.photoPath,
    required this.title,
  });

  final String photoPath;
  final String title;

  @override
  State<_SessionPhotoFullScreenPage> createState() =>
      _SessionPhotoFullScreenPageState();
}

class _SessionPhotoFullScreenPageState
    extends State<_SessionPhotoFullScreenPage> {
  bool _saving = false;

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final saved = await MediaSaveService.saveFile(
        widget.photoPath,
        mimeType: mimeTypeForSharedPath(widget.photoPath),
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
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _share(BuildContext buttonContext) async {
    final box = buttonContext.findRenderObject() as RenderBox?;
    final origin = box != null ? box.localToGlobal(Offset.zero) & box.size : null;
    try {
      await SharePlus.instance.share(
        shareParamsForFile(
          widget.photoPath,
          text: widget.title,
          sharePositionOrigin: origin,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('分享失败：$e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final file = File(widget.photoPath);
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(widget.title, overflow: TextOverflow.ellipsis),
        actions: [
          Builder(
            builder: (btnCtx) => IconButton(
              tooltip: '分享',
              onPressed: () => unawaited(_share(btnCtx)),
              icon: const Icon(AppIcons.share),
            ),
          ),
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
                : const Icon(AppIcons.download),
          ),
        ],
      ),
      body: file.existsSync()
          ? InteractiveViewer(
              maxScale: 8,
              child: Center(
                child: Image.file(file, fit: BoxFit.contain),
              ),
            )
          : const Center(
              child: Text(
                '照片文件已不在本机',
                style: TextStyle(color: Colors.white),
              ),
            ),
    );
  }
}
