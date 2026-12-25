import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/field_guide_provider.dart';
import '../services/field_guide_service.dart';

/// Displays a species thumbnail, preferring the user-downloaded offline
/// field-guide image when installed and falling back cleanly to the bundled
/// asset or `assets/images/dummy_species.png`.
class SpeciesThumbnailImage extends ConsumerWidget {
  const SpeciesThumbnailImage({
    super.key,
    required this.assetImagePath,
    this.networkFallbackUrl,
    this.fit = BoxFit.cover,
    this.width,
    this.height,
    this.cacheWidth,
    this.cacheHeight,
    this.filterQuality = FilterQuality.low,
    this.fallbackBuilder,
  });

  static const String dummyAsset = 'assets/images/dummy_species.png';

  final String? assetImagePath;
  /// Optional remote thumbnail URL (from `taxonomy.csv`) used only when the
  /// offline field guide is not installed and the bundled asset is absent.
  final String? networkFallbackUrl;
  final BoxFit fit;
  final double? width;
  final double? height;
  final int? cacheWidth;
  final int? cacheHeight;
  final FilterQuality filterQuality;
  final WidgetBuilder? fallbackBuilder;

  Widget _buildFallback(BuildContext context) {
    if (fallbackBuilder != null) return fallbackBuilder!(context);
    return Image.asset(
      dummyAsset,
      fit: fit,
      width: width,
      height: height,
      cacheWidth: cacheWidth,
      cacheHeight: cacheHeight,
      filterQuality: filterQuality,
    );
  }

  Widget _buildMissingAssetFallback(BuildContext context) {
    final url = networkFallbackUrl;
    if (url != null && url.isNotEmpty) {
      return Image.network(
        url,
        fit: fit,
        width: width,
        height: height,
        cacheWidth: cacheWidth,
        cacheHeight: cacheHeight,
        filterQuality: filterQuality,
        errorBuilder: (ctx, _, _) => _buildFallback(ctx),
      );
    }
    return _buildFallback(context);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Rebuild immediately when the field guide is downloaded or deleted.
    ref.watch(fieldGuideProvider.select((s) => s.revision));

    final localFile = FieldGuideService.instance.resolveLocalImageFile(
      assetImagePath,
    );
    if (localFile != null) {
      return Image.file(
        localFile,
        fit: fit,
        width: width,
        height: height,
        cacheWidth: cacheWidth,
        cacheHeight: cacheHeight,
        filterQuality: filterQuality,
        errorBuilder: (ctx, _, _) => _buildMissingAssetFallback(ctx),
      );
    }

    final path = assetImagePath ?? dummyAsset;
    return Image.asset(
      path,
      fit: fit,
      width: width,
      height: height,
      cacheWidth: cacheWidth,
      cacheHeight: cacheHeight,
      filterQuality: filterQuality,
      errorBuilder: (ctx, _, _) => _buildMissingAssetFallback(ctx),
    );
  }
}
