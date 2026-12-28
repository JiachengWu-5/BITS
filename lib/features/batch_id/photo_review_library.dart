// =============================================================================
// Photo review — private queue and confirmed species gallery
// =============================================================================

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../../shared/providers/settings_providers.dart';
import '../../shared/utils/app_icons.dart';
import '../../shared/widgets/content_width_constraint.dart';
import '../explore/explore_providers.dart';
import '../explore/widgets/species_info_overlay.dart';
import 'batch_id_controller.dart';
import 'batch_record.dart';
import 'candidate_comparison.dart';

part 'photo_review_editor.dart';

String reviewLabel(AppLocalizations l, PhotoReviewStatus state) =>
    switch (state) {
      PhotoReviewStatus.pending => l.reviewPending,
      PhotoReviewStatus.confirmed => l.reviewConfirmed,
      PhotoReviewStatus.skipped => l.reviewSkipped,
    };

/// The existing results and life list stay available without requiring review.
class ReviewEntry extends StatelessWidget {
  const ReviewEntry({
    super.key,
    required this.controller,
    required this.photos,
  });

  final BatchIdController controller;
  final List<BatchRecord> photos;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final pending = photos
        .where(
          (r) =>
              r.kind == BatchMediaKind.photo &&
              r.reviewStatus == PhotoReviewStatus.pending,
        )
        .length;
    final colors = Theme.of(context).colorScheme;
    return ContentWidthConstraint(
      child: Card(
        color: colors.secondaryContainer,
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          leading: const Icon(AppIcons.verifiedRounded),
          textColor: colors.onSecondaryContainer,
          iconColor: colors.onSecondaryContainer,
          title: Text(
            l.reviewTitle,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          subtitle: Text('${l.reviewPending} · $pending'),
          onTap: () => _open(context, false),
          trailing: IconButton(
            tooltip: l.reviewAlbum,
            onPressed: () => _open(context, true),
            icon: const Icon(AppIcons.menuBook),
          ),
        ),
      ),
    );
  }

  void _open(BuildContext context, bool album) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            ReviewLibrary(controller: controller, startInAlbum: album),
      ),
    );
  }
}

/// Views over the same album, so no duplicate image files or parallel database.
class ReviewLibrary extends ConsumerStatefulWidget {
  const ReviewLibrary({
    super.key,
    required this.controller,
    this.startInAlbum = false,
  });
  final BatchIdController controller;
  final bool startInAlbum;

  @override
  ConsumerState<ReviewLibrary> createState() => _ReviewLibraryState();
}

class _ReviewLibraryState extends ConsumerState<ReviewLibrary> {
  late bool _album = widget.startInAlbum;
  PhotoReviewStatus _filter = PhotoReviewStatus.pending;
  final _search = TextEditingController();
  String _query = '';
  String? _species;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _switch({required bool album, String? species}) {
    _search.clear();
    setState(() {
      _query = '';
      _album = album;
      _species = species;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final taxonomy = ref.watch(taxonomyServiceProvider).asData?.value;
    final speciesName = reviewSpeciesName(
      taxonomy,
      ref.watch(effectiveSpeciesLocaleProvider),
    );
    bool match(BatchSpeciesHit h) =>
        _query.isEmpty ||
        [
          h.scientificName,
          h.commonNameEn,
          h.commonNameZh,
          speciesName(h),
        ].any((name) => name.toLowerCase().contains(_query));
    String canonical(String name) =>
        taxonomy?.canonicalScientificName(name) ?? name;
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, child) {
        final records =
            widget.controller.store?.records ?? const <BatchRecord>[];
        final photos = records.reversed
            .where((r) => r.kind == BatchMediaKind.photo)
            .toList();
        final collection = _album
            ? ConfirmedSpecies.index(photos, canonical)
            : null;
        final species = _species == null
            ? null
            : collection?[canonical(_species!)];
        final gallery = _album && _species == null;
        final groups =
            collection?.entries.where((e) => match(e.value.hit)).toList() ?? [];
        final candidates = _album
            ? species?.photos ?? const <BatchRecord>[]
            : photos.where((r) => r.reviewStatus == _filter);
        final visible = candidates
            .where(
              (r) =>
                  _query.isEmpty ||
                  r.sourceName.toLowerCase().contains(_query) ||
                  (r.review?.note ?? '').toLowerCase().contains(_query) ||
                  r.topHits.any(match) ||
                  r.detections.any(
                    (d) => d.bestHit != null && match(d.bestHit!),
                  ),
            )
            .toList();
        final count = gallery ? groups.length : visible.length;
        return PopScope(
          canPop: _species == null,
          onPopInvokedWithResult: (popped, _) {
            if (!popped && _species != null) _switch(album: true);
          },
          child: Scaffold(
            appBar: AppBar(
              title: Text(
                species != null
                    ? speciesName(species.hit)
                    : (_album ? l.reviewAlbum : l.reviewTitle),
              ),
              actions: [
                if (species != null)
                  IconButton(
                    tooltip: l.fieldGuideTitle,
                    icon: const Icon(AppIcons.menuBook),
                    onPressed: () => SpeciesInfoOverlay.show(
                      context,
                      ref,
                      scientificName: species.hit.scientificName,
                      commonName: speciesName(species.hit),
                    ),
                  )
                else
                  TextButton.icon(
                    onPressed: () => _switch(album: !_album),
                    icon: Icon(
                      _album ? AppIcons.verifiedRounded : AppIcons.menuBook,
                    ),
                    label: Text(_album ? l.reviewTitle : l.reviewAlbum),
                  ),
              ],
            ),
            body: SafeArea(
              child: ContentWidthConstraint(
                child: CustomScrollView(
                  key: ValueKey((_album, _filter, _species)),
                  slivers: [
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (!_album)
                              SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: Row(
                                  children: [
                                    for (final status
                                        in PhotoReviewStatus.values)
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          right: 6,
                                        ),
                                        child: ChoiceChip(
                                          label: Text(
                                            '${reviewLabel(l, status)} · ${photos.where((p) => p.reviewStatus == status).length}',
                                          ),
                                          selected: status == _filter,
                                          showCheckmark: false,
                                          onSelected: (_) =>
                                              setState(() => _filter = status),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            if (gallery)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: Text(l.reviewAlbumHint),
                              ),
                            TextField(
                              controller: _search,
                              decoration: InputDecoration(
                                prefixIcon: const Icon(AppIcons.search),
                                hintText: gallery
                                    ? l.exploreSearchHint
                                    : l.reviewFilter,
                                suffixIcon: _query.isEmpty
                                    ? null
                                    : IconButton(
                                        tooltip: l.tooltipClearSearch,
                                        icon: const Icon(AppIcons.clear),
                                        onPressed: () {
                                          _search.clear();
                                          setState(() => _query = '');
                                        },
                                      ),
                                filled: true,
                                isDense: true,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(22),
                                  borderSide: BorderSide.none,
                                ),
                              ),
                              onChanged: (q) => setState(
                                () => _query = q.trim().toLowerCase(),
                              ),
                            ),
                            if (_album)
                              Padding(
                                padding: const EdgeInsets.only(top: 12),
                                child: Text(
                                  gallery
                                      ? l.exploreSpeciesCount(count)
                                      : l.reviewPhotoCount(count),
                                  style: Theme.of(context).textTheme.titleSmall,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    if (count == 0)
                      SliverFillRemaining(
                        hasScrollBody: false,
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Text(
                              l.reviewEmpty,
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                      )
                    else
                      SliverPadding(
                        padding: const EdgeInsets.fromLTRB(14, 0, 14, 24),
                        sliver: SliverLayoutBuilder(
                          builder: (context, constraints) {
                            final scale =
                                MediaQuery.textScalerOf(context).scale(14) / 14;
                            final columns =
                                scale > 1.4 || constraints.crossAxisExtent < 268
                                ? 1
                                : constraints.crossAxisExtent >= 480
                                ? 3
                                : 2;
                            final imageHeight =
                                ((constraints.crossAxisExtent -
                                            10 * (columns - 1)) /
                                        columns *
                                        .85)
                                    .clamp(112.0, 230.0);
                            return SliverGrid.builder(
                              gridDelegate:
                                  SliverGridDelegateWithFixedCrossAxisCount(
                                    crossAxisCount: columns,
                                    crossAxisSpacing: 10,
                                    mainAxisSpacing: 12,
                                    mainAxisExtent:
                                        imageHeight + 24 + 46 * scale,
                                  ),
                              itemCount: count,
                              itemBuilder: (context, i) {
                                final entry = gallery ? groups[i] : null;
                                final photo = entry?.value.cover ?? visible[i];
                                final h =
                                    entry?.value.hit ??
                                    species?.hit ??
                                    photo.displayHit(0);
                                final focus = entry?.key ?? _species;
                                final box = focus != null
                                    ? photoBoxFor(
                                        photo,
                                        canonical(focus),
                                        canonical,
                                      )
                                    : photo.detections.length == 1
                                    ? photo.detections.single
                                    : null;
                                final caption = entry == null
                                    ? MaterialLocalizations.of(
                                        context,
                                      ).formatShortDate(
                                        photo.captureTime ?? photo.analyzedAt,
                                      )
                                    : l.reviewPhotoCount(
                                        entry.value.photos.length,
                                      );
                                return Card(
                                  margin: EdgeInsets.zero,
                                  clipBehavior: Clip.antiAlias,
                                  child: InkWell(
                                    onTap: () {
                                      if (entry != null) {
                                        _switch(
                                          album: true,
                                          species:
                                              entry.value.hit.scientificName,
                                        );
                                      } else {
                                        openPhotoReview(
                                          context,
                                          widget.controller,
                                          !_album &&
                                                  _filter ==
                                                      PhotoReviewStatus.pending
                                              ? visible.sublist(i)
                                              : [photo],
                                        );
                                      }
                                    },
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        Expanded(
                                          child: Stack(
                                            fit: StackFit.expand,
                                            children: [
                                              AlbumPhoto(
                                                path: photo.sourcePath,
                                                box: box,
                                                showError: false,
                                              ),
                                              if (photo.isFavorite ||
                                                  (photo
                                                          .review
                                                          ?.note
                                                          .isNotEmpty ??
                                                      false))
                                                Positioned(
                                                  right: 6,
                                                  top: 6,
                                                  child: DecoratedBox(
                                                    decoration: BoxDecoration(
                                                      color: Colors.black54,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            8,
                                                          ),
                                                    ),
                                                    child: Padding(
                                                      padding:
                                                          const EdgeInsets.all(
                                                            5,
                                                          ),
                                                      child: Row(
                                                        children: [
                                                          if (photo.isFavorite)
                                                            const Icon(
                                                              AppIcons
                                                                  .bookmarkAdded,
                                                              size: 18,
                                                              color:
                                                                  Colors.amber,
                                                            ),
                                                          if (photo
                                                                  .review
                                                                  ?.note
                                                                  .isNotEmpty ??
                                                              false)
                                                            const Icon(
                                                              AppIcons.editNote,
                                                              size: 18,
                                                              color:
                                                                  Colors.white,
                                                            ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                        Padding(
                                          padding: const EdgeInsets.fromLTRB(
                                            10,
                                            8,
                                            10,
                                            0,
                                          ),
                                          child: Text(
                                            h != null
                                                ? speciesName(h)
                                                : l.sessionUnknownSpecies,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: Theme.of(context)
                                                .textTheme
                                                .titleSmall,
                                          ),
                                        ),
                                        Padding(
                                          padding: const EdgeInsets.fromLTRB(
                                            10,
                                            2,
                                            10,
                                            10,
                                          ),
                                          child: Text(
                                            caption,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: Theme.of(context)
                                                .textTheme
                                                .bodySmall,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
