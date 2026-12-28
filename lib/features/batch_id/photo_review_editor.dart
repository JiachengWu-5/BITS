// =============================================================================
// Per-photo decisions, manual additions and local observation notes
// =============================================================================

part of 'photo_review_library.dart';

Future<BatchRecord?> openPhotoReview(
  BuildContext context,
  BatchIdController controller,
  List<BatchRecord> photos,
) => Navigator.of(context).push<BatchRecord>(
  MaterialPageRoute(
    builder: (_) => PhotoReviewEditor(controller: controller, photos: photos),
  ),
);

class PhotoReviewEditor extends ConsumerStatefulWidget {
  const PhotoReviewEditor({
    super.key,
    required this.controller,
    required this.photos,
  }) : assert(photos.length > 0);

  final BatchIdController controller;
  final List<BatchRecord> photos;

  @override
  ConsumerState<PhotoReviewEditor> createState() => _PhotoReviewEditorState();
}

class _PhotoReviewEditorState extends ConsumerState<PhotoReviewEditor> {
  int _cursor = 0;
  int _active = 0;
  bool _whole = false;
  bool _busy = false;
  bool _dirty = false;
  late PhotoReviewDraft _draft = PhotoReviewDraft(widget.photos.first);
  late final _note = TextEditingController(text: _record.review?.note);
  BatchRecord get _record => _draft.record;
  BatchDetection? get _box => _record.sourceDetections.elementAtOrNull(_active);
  List<BatchSpeciesHit> get _hits => _box?.hits ?? _record.sourceHits;

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  Future<void> _leave() async {
    if (_busy) return;
    final l = AppLocalizations.of(context)!;
    final discard = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text(l.sessionUnsavedChanges),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.cancel),
          ),
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.sessionDiscard),
          ),
        ],
      ),
    );
    if (mounted && discard == true) Navigator.pop(context);
  }

  Future<void> _commit(PhotoReviewStatus status) async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    final l = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);
    final service = ref.read(taxonomyServiceProvider).asData?.value;
    String canonical(String name) =>
        service?.canonicalScientificName(name) ?? name;
    final locale = ref.read(effectiveSpeciesLocaleProvider);
    final decision = _draft.decision(status, _note.text);
    final prior = <String>{};
    if (status == PhotoReviewStatus.confirmed) {
      for (final r
          in widget.controller.store?.records ?? const <BatchRecord>[]) {
        if (r.photoConfirmed) {
          prior.addAll(r.topHits.map((h) => canonical(h.scientificName)));
        }
      }
    }
    setState(() => _busy = true);
    late final BatchRecord updated;
    try {
      updated = await widget.controller.reviewPhoto(_record, decision);
    } catch (_) {
      if (!mounted) return;
      setState(() => _busy = false);
      messenger.showSnackBar(SnackBar(content: Text(l.reviewSaveFailed)));
      return;
    }
    if (!mounted) return;
    if (updated.photoConfirmed) {
      final names = updated.topHits
          .where((h) => prior.add(canonical(h.scientificName)))
          .map(reviewSpeciesName(service, locale))
          .join(' · ');
      if (names.isNotEmpty) {
        messenger
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(
                l.reviewNewSpecies(names),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          );
      }
    }
    if (_cursor + 1 >= widget.photos.length ||
        status == PhotoReviewStatus.pending) {
      Navigator.pop(context, updated);
      return;
    }
    setState(() {
      _draft = PhotoReviewDraft(widget.photos[++_cursor]);
      _active = 0;
      _note.text = _record.review?.note ?? '';
      _whole = _dirty = _busy = false;
    });
  }

  bool _chosen(BatchSpeciesHit h) => _box == null
      ? _draft.additions.any((e) => e.scientificName == h.scientificName)
      : _draft.names[_active] == h.scientificName;

  void _choose(BatchSpeciesHit h, {bool toggle = false}) {
    setState(() {
      _dirty = true;
      if (_box == null) {
        if (toggle || !_chosen(h)) _draft.toggleAddition(h);
      } else {
        _draft.names[_active] = toggle && _chosen(h) ? null : h.scientificName;
      }
    });
  }

  Future<void> _compare() async {
    final i = _hits.indexWhere(_chosen);
    final result = await CandidateComparison(
      subject: AlbumPhoto(path: _record.sourcePath, box: _box, maxSide: 1440),
      candidates: _hits,
      recordId: _record.id,
      sourcePath: _record.sourcePath,
      photos: widget.controller.store?.records,
      initial: i < 0 ? 0 : i,
      allowChoice: true,
    ).open(context);
    if (mounted && result != null) _choose(_hits[result]);
  }

  Future<void> _add() async {
    final hit = await showDialog<BatchSpeciesHit>(
      context: context,
      builder: (_) => const _BirdPicker(),
    );
    if (hit == null ||
        !mounted ||
        _draft.additions.any((a) => a.scientificName == hit.scientificName)) {
      return;
    }
    setState(() {
      _dirty = true;
      _draft.toggleAddition(hit);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final name = reviewSpeciesName(
      ref.watch(taxonomyServiceProvider).asData?.value,
      ref.watch(effectiveSpeciesLocaleProvider),
    );
    final pending = _record.reviewStatus == PhotoReviewStatus.pending;
    final total = widget.photos.length;
    final multi = total > 1;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final box = _box;
    final enabled = !_busy && _draft.canConfirm;
    final position = multi ? '  ${_cursor + 1} / $total' : '';
    return PopScope<BatchRecord>(
      canPop: !_busy && !_dirty,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _leave();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text('${reviewLabel(l, _record.reviewStatus)}$position'),
        ),
        body: SafeArea(
          child: ContentWidthConstraint(
            child: AbsorbPointer(
              absorbing: _busy,
              child: LayoutBuilder(
                builder: (context, c) => ListView(
                  key: ValueKey(_cursor),
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 20),
                  children: [
                    Text(
                      _record.sourceName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(14),
                      child: SizedBox(
                        height: (c.maxHeight * .41).clamp(158.0, 335.0),
                        child: InteractiveViewer(
                          key: ValueKey((_cursor, _active, _whole)),
                          maxScale: 8,
                          child: SizedBox.expand(
                            child: AlbumPhoto(
                              path: _record.sourcePath,
                              box: _whole ? null : box,
                              maxSide: 1440,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      children: [
                        if (box != null)
                          TextButton.icon(
                            onPressed: () => setState(() => _whole = !_whole),
                            icon: Icon(
                              _whole ? AppIcons.zoomIn : AppIcons.fullscreen,
                            ),
                            label: Text(_whole ? l.reviewCrop : l.reviewWhole),
                          ),
                        if (_hits.isNotEmpty)
                          TextButton.icon(
                            onPressed: _compare,
                            icon: const Icon(AppIcons.menuBook),
                            label: Text(l.reviewCompare),
                          ),
                      ],
                    ),
                    if (_draft.names.length > 1)
                      Wrap(
                        spacing: 6,
                        children: [
                          for (var i = 0; i < _draft.names.length; i++)
                            ChoiceChip(
                              avatar: Icon(
                                _draft.names[i] == null
                                    ? AppIcons.radioButtonUnchecked
                                    : AppIcons.checkCircle,
                                size: 18,
                              ),
                              showCheckmark: false,
                              selected: i == _active,
                              label: Text(l.reviewBox(i + 1)),
                              onSelected: (_) => setState(() {
                                _active = i;
                                _whole = false;
                              }),
                            ),
                        ],
                      ),
                    if (box != null && _hits.isNotEmpty)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: Text(l.reviewInclude),
                        value: _draft.names[_active] != null,
                        onChanged: (value) => setState(() {
                          _dirty = true;
                          _draft.names[_active] = value == true
                              ? _hits.first.scientificName
                              : null;
                        }),
                      ),
                    Wrap(
                      spacing: 6,
                      children: [
                        for (final h in _hits)
                          FilterChip(
                            selected: _chosen(h),
                            label: Text(
                              h.isManual
                                  ? name(h)
                                  : '${name(h)} · ${(h.confidence * 100).toStringAsFixed(1)}%',
                            ),
                            onSelected: (_) => _choose(h, toggle: true),
                          ),
                      ],
                    ),
                    const Divider(),
                    Wrap(
                      spacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        for (final hit in _draft.additions)
                          if (box != null ||
                              !_hits.any(
                                (h) => h.scientificName == hit.scientificName,
                              ))
                            InputChip(
                              label: Text(name(hit)),
                              onDeleted: () => setState(() {
                                _dirty = true;
                                _draft.toggleAddition(hit);
                              }),
                            ),
                        OutlinedButton.icon(
                          onPressed: _add,
                          icon: const Icon(AppIcons.add),
                          label: Text(l.sessionAddSpecies),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _note,
                      minLines: 1,
                      maxLines: 4,
                      textCapitalization: TextCapitalization.sentences,
                      onChanged: (_) {
                        if (!_dirty) setState(() => _dirty = true);
                      },
                      decoration: InputDecoration(
                        labelText: l.reviewNote,
                        prefixIcon: const Icon(AppIcons.editNote),
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      l.reviewHint,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        bottomNavigationBar: ReviewActionBar(
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: 6,
            children: [
              TextButton.icon(
                onPressed: _busy
                    ? null
                    : () => _commit(
                        pending
                            ? PhotoReviewStatus.skipped
                            : PhotoReviewStatus.pending,
                      ),
                icon: Icon(pending ? AppIcons.skipNextRounded : AppIcons.undo),
                label: Text(pending ? l.skip : l.reviewReturn),
              ),
              FilledButton.icon(
                onPressed: enabled
                    ? () => _commit(PhotoReviewStatus.confirmed)
                    : null,
                icon: const Icon(AppIcons.check),
                label: Text(
                  multi && _cursor + 1 < total
                      ? l.reviewConfirmNext
                      : l.confirm,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Keep the search local and leave location, dates, and Session data untouched.
class _BirdPicker extends ConsumerStatefulWidget {
  const _BirdPicker();

  @override
  ConsumerState<_BirdPicker> createState() => _BirdPickerState();
}

class _BirdPickerState extends ConsumerState<_BirdPicker> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final locale = ref.watch(effectiveSpeciesLocaleProvider);
    final service = ref.watch(taxonomyServiceProvider);
    return Dialog.fullscreen(
      child: Scaffold(
        appBar: AppBar(title: Text(l.sessionAddSpecies)),
        body: SafeArea(
          child: ContentWidthConstraint(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: TextField(
                    autofocus: true,
                    onChanged: (q) => setState(() => _query = q.trim()),
                    decoration: InputDecoration(
                      prefixIcon: const Icon(AppIcons.search),
                      border: const OutlineInputBorder(),
                      hintText: l.exploreSearchHint,
                    ),
                  ),
                ),
                Expanded(
                  child: service.when(
                    loading: () =>
                        const Center(child: CircularProgressIndicator()),
                    error: (_, _) =>
                        Center(child: Text(l.exploreNoResultsFor(_query))),
                    data: (taxonomy) {
                      if (_query.isEmpty) return const SizedBox.shrink();
                      final matches = taxonomy
                          .search(_query, locale: locale)
                          .where((s) => s.taxonGroup == 'Aves')
                          .toList();
                      if (matches.isEmpty) {
                        return Center(
                          child: Text(l.exploreNoResultsFor(_query)),
                        );
                      }
                      return ListView.builder(
                        itemCount: matches.length,
                        itemBuilder: (context, i) {
                          final s = matches[i];
                          return ListTile(
                            title: Text(s.commonNameForLocale(locale)),
                            subtitle: Text(s.displayScientificName),
                            onTap: () => Navigator.pop(
                              context,
                              BatchSpeciesHit(
                                scientificName: s.scientificName,
                                commonNameEn: s.commonName,
                                commonNameZh: s.commonNameForLocale('zh'),
                                confidence: 0,
                                isManual: true,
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
  }
}
