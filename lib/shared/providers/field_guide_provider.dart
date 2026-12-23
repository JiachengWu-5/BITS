import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/explore/explore_providers.dart';
import '../models/taxonomy_species.dart';
import '../services/field_guide_service.dart';

enum FieldGuideStatus { notInstalled, downloading, installed, error }

class FieldGuideState {
  const FieldGuideState({
    this.status = FieldGuideStatus.notInstalled,
    this.progress,
    this.manifest,
    this.errorMessage,
    this.revision = 0,
  });

  final FieldGuideStatus status;
  final FieldGuideProgress? progress;
  final FieldGuideManifest? manifest;
  final String? errorMessage;

  /// Incremented whenever install/delete completes so thumbnails and
  /// descriptions rebuild immediately.
  final int revision;

  FieldGuideState copyWith({
    FieldGuideStatus? status,
    FieldGuideProgress? progress,
    bool clearProgress = false,
    FieldGuideManifest? manifest,
    bool clearManifest = false,
    String? errorMessage,
    bool clearError = false,
    int? revision,
  }) {
    return FieldGuideState(
      status: status ?? this.status,
      progress: clearProgress ? null : (progress ?? this.progress),
      manifest: clearManifest ? null : (manifest ?? this.manifest),
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      revision: revision ?? this.revision,
    );
  }
}

class FieldGuideNotifier extends Notifier<FieldGuideState> {
  FieldGuideCancelToken? _cancelToken;

  @override
  FieldGuideState build() {
    // Kick off local-only status inspection (no network access).
    Future.microtask(_loadInitialStatus);
    final existing = FieldGuideService.instance.manifest;
    if (existing != null) {
      return FieldGuideState(
        status: FieldGuideStatus.installed,
        manifest: existing,
      );
    }
    return const FieldGuideState();
  }

  Future<void> _loadInitialStatus() async {
    final m = await FieldGuideService.instance.loadStatus();
    if (!ref.mounted) return;
    if (state.status == FieldGuideStatus.downloading) return;
    if (m != null) {
      state = state.copyWith(
        status: FieldGuideStatus.installed,
        manifest: m,
        clearError: true,
        revision: state.revision + 1,
      );
    } else {
      state = state.copyWith(
        status: FieldGuideStatus.notInstalled,
        clearManifest: true,
      );
    }
  }

  Future<void> startDownload({
    required List<TaxonomySpecies> species,
    required String activeLocale,
  }) async {
    if (state.status == FieldGuideStatus.downloading) return;
    final token = FieldGuideCancelToken();
    _cancelToken = token;

    state = state.copyWith(
      status: FieldGuideStatus.downloading,
      progress: const FieldGuideProgress(
        phase: FieldGuideDownloadPhase.descriptionsDownload,
        fraction: 0.0,
      ),
      clearError: true,
    );

    try {
      final manifest = await FieldGuideService.instance.downloadFieldGuide(
        species: species,
        activeLocale: activeLocale,
        cancelToken: token,
        onProgress: (p) {
          if (!ref.mounted || token.isCancelled) return;
          state = state.copyWith(progress: p);
        },
      );
      if (!ref.mounted) return;
      _cancelToken = null;
      ref.read(speciesDescriptionServiceProvider).clearCache();
      PaintingBinding.instance.imageCache.clear();
      state = FieldGuideState(
        status: FieldGuideStatus.installed,
        manifest: manifest,
        revision: state.revision + 1,
      );
    } on FieldGuideCancelledException {
      if (!ref.mounted) return;
      _cancelToken = null;
      final existing = await FieldGuideService.instance.loadStatus();
      state = FieldGuideState(
        status: existing != null
            ? FieldGuideStatus.installed
            : FieldGuideStatus.notInstalled,
        manifest: existing,
        revision: state.revision + 1,
      );
    } catch (e) {
      if (!ref.mounted) return;
      _cancelToken = null;
      state = state.copyWith(
        status: FieldGuideStatus.error,
        clearProgress: true,
        errorMessage: e.toString(),
      );
    }
  }

  void cancelDownload() {
    _cancelToken?.cancel();
  }

  Future<void> deleteData() async {
    _cancelToken?.cancel();
    _cancelToken = null;
    await FieldGuideService.instance.deleteFieldGuide();
    if (!ref.mounted) return;
    ref.read(speciesDescriptionServiceProvider).clearCache();
    PaintingBinding.instance.imageCache.clear();
    state = FieldGuideState(
      status: FieldGuideStatus.notInstalled,
      revision: state.revision + 1,
    );
  }
}

final fieldGuideProvider =
    NotifierProvider<FieldGuideNotifier, FieldGuideState>(
      FieldGuideNotifier.new,
    );
