part of 'live_camera_screen.dart';

/// A frozen local preview. Normalized picks are in unmirrored image space.
class PrecisionPicker extends StatelessWidget {
  const PrecisionPicker({
    super.key,
    required this.bytes,
    required this.window,
    required this.mirror,
  });

  final Uint8List bytes;
  final FocusWindow window;
  final bool mirror;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return Dialog(
      constraints: const BoxConstraints(
        maxWidth: kContentMaxWidth,
        maxHeight: 640,
      ),
      insetPadding: const EdgeInsets.all(12),
      clipBehavior: Clip.antiAlias,
      child: LayoutBuilder(
        builder: (context, bounds) {
          final wide = bounds.maxWidth > bounds.maxHeight * 1.3;
          final instructions = Row(
            children: [
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(l.cameraAimHint),
                ),
              ),
              IconButton(
                tooltip: l.tooltipClose,
                onPressed: () => Navigator.pop(context),
                icon: const Icon(AppIcons.close),
              ),
            ],
          );
          final crop = ColoredBox(
            color: Colors.black,
            child: Center(
              child: AspectRatio(
                aspectRatio: 1,
                child: LayoutBuilder(
                  builder: (context, size) => GestureDetector(
                    key: const ValueKey('precision-tile'),
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (d) {
                      final x = d.localPosition.dx / size.maxWidth;
                      final y = d.localPosition.dy / size.maxHeight;
                      Navigator.pop(
                        context,
                        Offset(
                          window.frameX(mirror ? 1 - x : x),
                          window.frameY(y),
                        ),
                      );
                    },
                    child: Transform.flip(
                      flipX: mirror,
                      child: Image.memory(bytes, fit: BoxFit.contain),
                    ),
                  ),
                ),
              ),
            ),
          );
          if (wide) {
            return Row(
              children: [
                Expanded(flex: 3, child: SizedBox.expand(child: crop)),
                Expanded(
                  flex: 2,
                  child: SingleChildScrollView(child: instructions),
                ),
              ],
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: bounds.maxHeight * .4),
                child: SingleChildScrollView(child: instructions),
              ),
              Flexible(child: AspectRatio(aspectRatio: 1, child: crop)),
            ],
          );
        },
      ),
    );
  }
}

/// Returns the index of the chosen source frame, never the smaller thumbnail.
class RewindPicker extends StatefulWidget {
  const RewindPicker({
    super.key,
    required this.review,
    required this.frames,
    required this.now,
  });

  final RewindReview review;
  final List<RewindFrame> frames;
  final Duration now;

  @override
  State<RewindPicker> createState() => _RewindPickerState();
}

class _RewindPickerState extends State<RewindPicker> {
  late int _index = widget.review.recommended ?? widget.frames.length - 1;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      _scroll.jumpTo(
        (_index * 76.0 - _scroll.position.viewportDimension / 2 + 38).clamp(
          0.0,
          _scroll.position.maxScrollExtent,
        ),
      );
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  String _age(int i) {
    final diff = widget.now - widget.frames[i].time;
    return '−${(diff.inMilliseconds / 1000).toStringAsFixed(1)} s';
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final frame = widget.frames[_index];
    final colors = Theme.of(context).colorScheme;
    final name = frame.detection?.bestHit?.displayName;
    return Dialog(
      clipBehavior: Clip.antiAlias,
      insetPadding: const EdgeInsets.all(12),
      constraints: const BoxConstraints(
        maxWidth: kContentMaxWidth,
        maxHeight: 620,
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxHeight < 430;
          final preview = ColoredBox(
            color: Colors.black,
            child: Stack(
              fit: StackFit.expand,
              children: [
                InteractiveViewer(
                  key: ValueKey(_index),
                  child: Image.memory(
                    widget.review.previews[_index],
                    fit: BoxFit.contain,
                  ),
                ),
                Positioned(
                  left: 8,
                  right: 8,
                  bottom: 6,
                  child: IgnorePointer(
                    child: Text(
                      [
                        _age(_index),
                        if (name != null) name,
                        if (_index == widget.review.recommended)
                          l10n.cameraBestFrame,
                      ].join(' · '),
                      style: const TextStyle(
                        color: Colors.white,
                        backgroundColor: Colors.black54,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
          );

          final options = Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(12),
                child: Text(
                  '${l10n.cameraRewind} · ${frame.rgb.width}×${frame.rgb.height}',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              SizedBox(
                height: 78,
                child: ListView.builder(
                  controller: _scroll,
                  scrollDirection: Axis.horizontal,
                  itemCount: widget.frames.length,
                  itemExtent: 76,
                  itemBuilder: (context, i) => Semantics(
                    selected: i == _index,
                    button: true,
                    child: GestureDetector(
                      onTap: () => setState(() => _index = i),
                      child: Container(
                        margin: const EdgeInsets.symmetric(horizontal: 3),
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          border: Border.all(
                            width: 2,
                            color: i == _index
                                ? colors.primary
                                : Colors.transparent,
                          ),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Column(
                          children: [
                            Expanded(
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: Image.memory(
                                  widget.review.previews[i],
                                  width: 66,
                                  fit: BoxFit.cover,
                                ),
                              ),
                            ),
                            Text(
                              _age(i),
                              maxLines: 1,
                              style: Theme.of(context).textTheme.labelSmall,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(8),
                child: Wrap(
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: Text(l10n.cancel),
                    ),
                    FilledButton.icon(
                      onPressed: () => Navigator.pop(context, _index),
                      icon: const Icon(AppIcons.saveAlt),
                      label: Text(l10n.save),
                    ),
                  ],
                ),
              ),
            ],
          );
          if (compact) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: preview),
                Expanded(
                  child: Center(child: SingleChildScrollView(child: options)),
                ),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: preview),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: constraints.maxHeight * 0.55,
                ),
                child: SingleChildScrollView(child: options),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Keeps the controls and the subject separate when a landscape preview has
/// enough free space on either side. Scroll for large fonts or many birds.
class LiveCameraReadout extends StatelessWidget {
  const LiveCameraReadout({
    super.key,
    required this.sidePanel,
    required this.maxHeight,
    required this.thumbnail,
    required this.tracking,
    required this.status,
    required this.summary,
    required this.stats,
    required this.onAction,
    required this.onDetails,
    this.onCompare,
  });
  final bool sidePanel;
  final double maxHeight;
  final Uint8List? thumbnail;
  final bool tracking;
  final String status;
  final String summary;
  final String? stats;
  final VoidCallback onAction;
  final VoidCallback? onDetails;
  final VoidCallback? onCompare;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final photo = thumbnail;
    final closeUp = photo == null
        ? null
        : Padding(
            padding: const EdgeInsets.only(left: 8),
            child: Tooltip(
              message: l10n.reviewCompare,
              child: Semantics(
                button: onCompare != null,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onCompare,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: SizedBox.square(
                      dimension: 52,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          ColoredBox(
                            color: Colors.black,
                            child: Image.memory(
                              photo,
                              fit: BoxFit.contain,
                              gaplessPlayback: true,
                            ),
                          ),
                          if (onCompare != null)
                            const Positioned(
                              bottom: 0,
                              right: 0,
                              child: ColoredBox(
                                color: Colors.black54,
                                child: Icon(
                                  AppIcons.zoomIn,
                                  size: 19,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
    final action = IconButton(
      tooltip: tracking ? l10n.tooltipClose : l10n.cameraStats,
      icon: Icon(
        tracking ? AppIcons.close : AppIcons.infoOutline,
        color: Colors.white,
      ),
      onPressed: onAction,
    );
    final text = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onDetails,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (status.isNotEmpty)
              Text(
                status,
                style: const TextStyle(
                  color: Colors.amber,
                  fontWeight: FontWeight.w600,
                ),
              ),
            if (summary.isNotEmpty)
              Text(summary, style: const TextStyle(color: Colors.white)),
            if (stats case final timings?)
              Text(
                timings,
                style: const TextStyle(color: Colors.white70, fontSize: 12),
              ),
          ],
        ),
      ),
    );
    return ContentWidthConstraint(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.68),
          borderRadius: BorderRadius.circular(14),
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: sidePanel
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        if (closeUp != null) closeUp,
                        const Spacer(),
                        action,
                      ],
                    ),
                    Flexible(child: SingleChildScrollView(child: text)),
                  ],
                )
              : Row(
                  children: [
                    if (closeUp != null) closeUp,
                    Expanded(child: SingleChildScrollView(child: text)),
                    action,
                  ],
                ),
        ),
      ),
    );
  }
}
