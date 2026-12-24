// Region filter mode constants shared by batch, live, and sound identification.
//
// Spatial/temporal species priors are now provided directly by the bundled
// BirdNET+ Geomodel V4.1 ONNX model (`visual_geo_prior.dart`), eliminating the
// legacy 21 MB `avonet.db.gz` SQLite asset.

/// How the batch / live screens choose a region for the photo filter.
enum RegionFilterMode {
  /// Do not filter — show global classifier ranking.
  off,

  /// Use the coordinates the user typed.
  manual,

  /// Use the app Location and Species Filter setting (GPS or manual).
  followSettings,
}

/// Whether the location prior conditions on season/week (`spatiotemporal`) or
/// aggregates all seasons at that location (`regionOnly`).
enum GeoPriorType {
  /// Location + week-of-year (full BirdNET+ Geomodel V4.1 spatiotemporal prior).
  spatiotemporal,

  /// Location only (max encounter score across 4 representative seasons).
  regionOnly,
}

/// Legacy margin constant retained for settings/documentation compatibility.
const double regionMarginDeg = 1.0;
