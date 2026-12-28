// =============================================================================
// On-device comparison of a sighting with confirmed photos and the field guide
// =============================================================================

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../../shared/providers/field_guide_provider.dart';
import '../../shared/providers/settings_providers.dart';
import '../../shared/services/field_guide_service.dart';
import '../../shared/services/taxonomy_service.dart';
import '../../shared/utils/app_icons.dart';
import '../../shared/widgets/content_width_constraint.dart';
import '../explore/explore_providers.dart';
import '../explore/widgets/species_info_overlay.dart';
import 'batch_record.dart';
import 'batch_store.dart';
import 'osea_image_engine.dart';

/// Honor the species language separately from the interface language.
/// Photo-only species can be absent from the audio taxonomy.
String Function(BatchSpeciesHit) reviewSpeciesName(
  TaxonomyService? taxonomy,
  String locale,
) => (hit) {
  final entry = taxonomy?.lookup(hit.scientificName);
  final translated = entry?.commonNameForLocale(locale);
  // Some photo labels still have a Chinese name when the current taxonomy
  // only has its English fallback for the corresponding entry.
  if (locale.startsWith('zh') &&
      hit.commonNameZh.isNotEmpty &&
      (translated == null || translated == entry?.commonName)) {
    return hit.commonNameZh;
  }
  if (translated != null && translated.isNotEmpty) return translated;
  return hit.commonNameEn.isEmpty ? hit.displayName : hit.commonNameEn;
};

/// Keep controls reachable while the candidate list or a note scrolls.
class ReviewActionBar extends StatelessWidget {
  const ReviewActionBar({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    child: Align(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: kContentMaxWidth),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: SizedBox(width: double.infinity, child: child),
        ),
      ),
    ),
  );
}

/// A bounded decode shared by the review grid, editor, and reference viewer.
/// Clip in normalized coordinates so both tall and wide photos keep their shape.
class AlbumPhoto extends StatelessWidget {
  const AlbumPhoto({
    super.key,
    required this.path,
    this.box,
    this.maxSide = 360,
    this.fit = BoxFit.contain,
    this.showError = true,
  });

  final String path;
  final BatchDetection? box;
  final int maxSide;
  final BoxFit fit;
  final bool showError;

  static Rect crop(BatchDetection? box) {
    if (box == null) return const Rect.fromLTWH(0, 0, 1, 1);
    final rect = Rect.fromLTRB(box.left, box.top, box.right, box.bottom);
    if (!rect.isFinite || rect.isEmpty) return const Rect.fromLTWH(0, 0, 1, 1);
    final margin = OseaImageEngine.cropContextMargin;
    final expanded = Rect.fromCenter(
      center: rect.center,
      width: rect.width * (1 + 2 * margin),
      height: rect.height * (1 + 2 * margin),
    ).intersect(const Rect.fromLTWH(0, 0, 1, 1));
    return expanded.isEmpty ? const Rect.fromLTWH(0, 0, 1, 1) : expanded;
  }

  @override
  Widget build(BuildContext context) {
    final rect = crop(box);
    double align(double start, double length) =>
        length >= 1 ? 0 : (2 * start / (1 - length) - 1).clamp(-1.0, 1.0);
    final missing = Center(
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: showError
            ? Text(
                AppLocalizations.of(context)!.reviewFileMissing,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70),
              )
            : const Icon(AppIcons.imageNotSupported, color: Colors.white70),
      ),
    );
    return ColoredBox(
      color: Colors.black,
      child: path.isEmpty
          ? missing
          : Image(
              image: ResizeImage(
                FileImage(File(path)),
                width: maxSide,
                height: maxSide,
                policy: ResizeImagePolicy.fit,
              ),
              errorBuilder: (_, _, _) => missing,
              frameBuilder: (_, child, frame, _) => frame == null
                  ? const SizedBox.expand()
                  : FittedBox(
                      fit: fit,
                      clipBehavior: Clip.hardEdge,
                      child: ClipRect(
                        child: Align(
                          alignment: Alignment(
                            align(rect.left, rect.width),
                            align(rect.top, rect.height),
                          ),
                          widthFactor: rect.width,
                          heightFactor: rect.height,
                          child: child,
                        ),
                      ),
                    ),
            ),
    );
  }
}

/// Never use a different species from the same multi-bird photo as a reference.
BatchDetection? photoBoxFor(
  BatchRecord photo,
  String key,
  String Function(String) canonical,
) => photo.detections
    .where(
      (d) => d.bestHit != null && canonical(d.bestHit!.scientificName) == key,
    )
    .firstOrNull;

/// Reference images are local. Loading the album is deferred until a comparison
/// is requested, including when the request comes from a live session.
class CandidateComparison extends ConsumerStatefulWidget {
  const CandidateComparison({
    super.key,
    required this.subject,
    required this.candidates,
    this.recordId,
    this.sourcePath,
    this.photos,
    this.initial = 0,
    this.atLock = false,
    this.allowChoice = false,
  }) : assert(candidates.length > 0);

  final Widget subject;
  final List<BatchSpeciesHit> candidates;
  final String? recordId;
  final String? sourcePath;
  final List<BatchRecord>? photos;
  final int initial;
  final bool atLock;
  final bool allowChoice;

  Future<int?> open(BuildContext context) => Navigator.of(
    context,
  ).push<int>(MaterialPageRoute(builder: (_) => this, fullscreenDialog: true));

  @override
  ConsumerState<CandidateComparison> createState() =>
      _CandidateComparisonState();
}

class _CandidateComparisonState extends ConsumerState<CandidateComparison> {
  late int _index = widget.initial;
  bool _preferGuide = false;
  late final _photos = widget.photos != null
      ? Future.value(widget.photos!)
      : BatchStore.open().then((store) => store.records);
  late final _references = _loadReferences();

  Future<Map<String, BatchRecord>> _loadReferences() async {
    final service = await ref.read(taxonomyServiceProvider.future);
    final records = await _photos;
    final keys = widget.candidates
        .map((h) => service.canonicalScientificName(h.scientificName))
        .toSet();
    final collection = ConfirmedSpecies.index(
      records.where(
        (e) =>
            e.id != widget.recordId &&
            e.sourcePath.isNotEmpty &&
            e.sourcePath != widget.sourcePath &&
            !e.isRejected &&
            e.photoConfirmed &&
            e.topHits.any(
              (h) => keys.contains(
                service.canonicalScientificName(h.scientificName),
              ),
            ),
      ),
      service.canonicalScientificName,
    );
    final found = <String, BatchRecord>{};
    for (final key in keys) {
      for (final photo in collection[key]?.photos ?? const <BatchRecord>[]) {
        if (!mounted) return found;
        if (await File(photo.sourcePath).exists()) {
          found[key] = photo;
          break;
        }
      }
    }
    return found;
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final colors = Theme.of(context).colorScheme;
    final taxonomy = ref.watch(taxonomyServiceProvider).asData?.value;
    final name = reviewSpeciesName(
      taxonomy,
      ref.watch(effectiveSpeciesLocaleProvider),
    );
    ref.watch(fieldGuideProvider.select((s) => s.revision));
    final hit = widget.candidates[_index];
    final species = taxonomy?.lookup(hit.scientificName);
    final guide = FieldGuideService.instance.resolveLocalImageFile(
      species?.assetImagePath,
    );
    String canonical(String name) =>
        taxonomy?.canonicalScientificName(name) ?? name;
    final key = canonical(hit.scientificName);
    void details() => SpeciesInfoOverlay.show(
      context,
      ref,
      scientificName: hit.scientificName,
      commonName: name(hit),
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(l.reviewCompare),
        actions: [
          IconButton(
            tooltip: l.fieldGuideTitle,
            icon: const Icon(AppIcons.menuBook),
            onPressed: details,
          ),
        ],
      ),
      bottomNavigationBar: widget.allowChoice
          ? ReviewActionBar(
              child: FilledButton.icon(
                onPressed: () => Navigator.pop(context, _index),
                icon: const Icon(AppIcons.check),
                label: Text(l.confirm),
              ),
            )
          : null,
      body: SafeArea(
        child: ContentWidthConstraint(
          child: FutureBuilder(
            future: _references,
            builder: (context, refs) {
              final personal = refs.data?[key];
              final useGuide =
                  guide != null && (personal == null || _preferGuide);
              final hasReference = useGuide || personal != null;
              final title = widget.atLock
                  ? l.cameraSelectionFrame
                  : l.reviewCrop;
              Widget pane(Widget child, String caption, Key key) => Expanded(
                child: Column(
                  children: [
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: ColoredBox(
                          color: Colors.black,
                          child: InteractiveViewer(
                            key: key,
                            maxScale: 8,
                            child: SizedBox.expand(child: child),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      caption,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                  ],
                ),
              );
              final pictures = Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  pane(
                    widget.subject,
                    title,
                    const ValueKey('compare-subject'),
                  ),
                  if (hasReference) ...[
                    const SizedBox(width: 8),
                    pane(
                      useGuide
                          ? AlbumPhoto(path: guide.path, maxSide: 720)
                          : AlbumPhoto(
                              path: personal!.sourcePath,
                              maxSide: 1280,
                              box: photoBoxFor(personal, key, canonical),
                            ),
                      useGuide ? l.fieldGuideTitle : l.reviewReference,
                      ValueKey((key, useGuide)),
                    ),
                  ],
                ],
              );
              final choices = <Widget>[
                if (guide != null && personal != null)
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 8,
                    children: [
                      ChoiceChip(
                        label: Text(l.reviewReference),
                        selected: !useGuide,
                        onSelected: (_) => setState(() => _preferGuide = false),
                      ),
                      ChoiceChip(
                        label: Text(l.fieldGuideTitle),
                        selected: useGuide,
                        onSelected: (_) => setState(() => _preferGuide = true),
                      ),
                    ],
                  ),
                if (useGuide && species?.imageAuthor != null)
                  Text(
                    [
                      species!.imageAuthor,
                      species.imageLicense,
                    ].nonNulls.join(' · '),
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                if (!hasReference &&
                    refs.connectionState == ConnectionState.done)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(
                      l.reviewNoReference,
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                  ),
                const SizedBox(height: 10),
                for (final (i, h) in widget.candidates.indexed)
                  Card(
                    clipBehavior: Clip.antiAlias,
                    color: i == _index
                        ? colors.secondaryContainer
                        : colors.surfaceContainerLow,
                    child: ListTile(
                      leading: Text(
                        '${i + 1}',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      title: Text(name(h)),
                      subtitle: Text(
                        h.scientificName,
                        style: const TextStyle(fontStyle: FontStyle.italic),
                      ),
                      trailing: Text(
                        h.isManual
                            ? l.detectionSourceManual
                            : '${(h.confidence * 100).toStringAsFixed(1)}%',
                      ),
                      onTap: () => setState(() => _index = i),
                    ),
                  ),
              ];
              return LayoutBuilder(
                builder: (context, bounds) {
                  const padding = EdgeInsets.fromLTRB(12, 6, 12, 12);
                  final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
                  final list = ListView(padding: padding, children: choices);
                  // Keep both images visible when scrolling to the last candidate.
                  if (bounds.maxWidth >= 535 &&
                      bounds.maxHeight < 405 &&
                      bounds.maxHeight >= 148 * scale &&
                      scale < 1.45) {
                    return Row(
                      children: [
                        Expanded(
                          child: Padding(padding: padding, child: pictures),
                        ),
                        Expanded(child: list),
                      ],
                    );
                  }
                  if (bounds.maxHeight < 365 ||
                      bounds.maxHeight < 215 * scale) {
                    return ListView(
                      padding: padding,
                      children: [
                        SizedBox(height: 240, child: pictures),
                        ...choices,
                      ],
                    );
                  }
                  return Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
                        child: SizedBox(
                          height: (bounds.maxHeight * .46).clamp(170.0, 380.0),
                          child: pictures,
                        ),
                      ),
                      Expanded(child: list),
                    ],
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }
}
