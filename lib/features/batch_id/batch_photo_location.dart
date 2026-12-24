import 'region_distribution.dart';

/// Location chosen for one batch photo, with a short Chinese source label.
class ResolvedBatchLocation {
  const ResolvedBatchLocation({
    required this.latitude,
    required this.longitude,
    required this.sourceLabel,
  });

  final double latitude;
  final double longitude;
  final String sourceLabel;
}

/// Resolves the location prior for one batch photo.
///
/// Precedence:
/// 1. Per-photo location assigned by the user.
/// 2. Region mode off → no location.
/// 3. Photo EXIF GPS.
/// 4. Shared manual coordinates, when that mode is selected.
/// 5. Phone location queried for this run, only after the user allowed it.
/// 6. Otherwise none. Declining the query keeps the previous no-prior
///    behaviour for photos without their own GPS.
ResolvedBatchLocation? resolveBatchPhotoLocation({
  required RegionFilterMode regionMode,
  double? overrideLat,
  double? overrideLng,
  double? exifLat,
  double? exifLng,
  double? manualLat,
  double? manualLng,
  double? runLat,
  double? runLng,
}) {
  if (overrideLat != null && overrideLng != null) {
    return ResolvedBatchLocation(
      latitude: overrideLat,
      longitude: overrideLng,
      sourceLabel: '单张指定',
    );
  }
  if (regionMode == RegionFilterMode.off) return null;
  if (exifLat != null && exifLng != null) {
    return ResolvedBatchLocation(
      latitude: exifLat,
      longitude: exifLng,
      sourceLabel: '照片GPS',
    );
  }
  if (regionMode == RegionFilterMode.manual &&
      manualLat != null &&
      manualLng != null) {
    return ResolvedBatchLocation(
      latitude: manualLat,
      longitude: manualLng,
      sourceLabel: '手动',
    );
  }
  if (runLat != null && runLng != null) {
    return ResolvedBatchLocation(
      latitude: runLat,
      longitude: runLng,
      sourceLabel: '当前位置',
    );
  }
  return null;
}

/// Date used to compute the spatiotemporal week for one batch photo.
///
/// Precedence:
/// 1. Photo EXIF capture time.
/// 2. Shared manual week is applied by the caller as [weekOverride], so this
///    function is only used when that override is absent.
/// 3. Phone time queried for this run, only after the user allowed it.
/// 4. File modification time, then [fallbackNow].
DateTime resolveBatchPriorDateTime({
  DateTime? captureTime,
  bool captureTimeFromExif = false,
  DateTime? runTime,
  DateTime? fallbackNow,
}) {
  if (captureTimeFromExif && captureTime != null) return captureTime;
  if (runTime != null) return runTime;
  return captureTime ?? fallbackNow ?? DateTime.now();
}

/// Whether this batch run should ask before querying the phone.
bool shouldAskBatchPhoneQuery(RegionFilterMode regionMode) =>
    regionMode != RegionFilterMode.off;
