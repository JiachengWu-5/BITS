// =============================================================================
// Mainland China Coordinate Transform (WGS-84 <-> GCJ-02)
// =============================================================================
//
// Stored GPS tracks, detections, exports, and Geomodel queries always remain
// pure WGS-84. When rendering on GCJ-02 basemaps (e.g. AMap / AutoNavi), call
// these helpers at the map display / tap / bounds boundary so pins and tracks
// align accurately with zero 300–600 m shift.
// =============================================================================

import 'dart:math' as math;

import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

const double _kAxis = 6378245.0; // Krasovsky 1940 semi-major axis (meters)
const double _kEe = 0.00669342162296594323; // Eccentricity squared

/// Conservative bounding box covering Mainland China (returns `true` outside).
bool isOutsideChina(double lat, double lon) {
  return lon < 72.004 || lon > 137.8347 || lat < 0.8293 || lat > 55.8271;
}

double _transformLat(double x, double y) {
  var ret = -100.0 +
      2.0 * x +
      3.0 * y +
      0.2 * y * y +
      0.1 * x * y +
      0.2 * math.sqrt(x.abs());
  ret += (20.0 * math.sin(6.0 * x * math.pi) +
          20.0 * math.sin(2.0 * x * math.pi)) *
      2.0 /
      3.0;
  ret += (20.0 * math.sin(y * math.pi) + 40.0 * math.sin(y / 3.0 * math.pi)) *
      2.0 /
      3.0;
  ret += (160.0 * math.sin(y / 12.0 * math.pi) +
          320.0 * math.sin(y * math.pi / 30.0)) *
      2.0 /
      3.0;
  return ret;
}

double _transformLon(double x, double y) {
  var ret = 300.0 +
      x +
      2.0 * y +
      0.1 * x * x +
      0.1 * x * y +
      0.1 * math.sqrt(x.abs());
  ret += (20.0 * math.sin(6.0 * x * math.pi) +
          20.0 * math.sin(2.0 * x * math.pi)) *
      2.0 /
      3.0;
  ret += (20.0 * math.sin(x * math.pi) + 40.0 * math.sin(x / 3.0 * math.pi)) *
      2.0 /
      3.0;
  ret += (150.0 * math.sin(x / 12.0 * math.pi) +
          300.0 * math.sin(x / 30.0 * math.pi)) *
      2.0 /
      3.0;
  return ret;
}

/// Converts a WGS-84 coordinate to GCJ-02 (unchanged outside China).
LatLng wgs84ToGcj02(LatLng wgs) {
  final lat = wgs.latitude;
  final lon = wgs.longitude;
  if (isOutsideChina(lat, lon)) return wgs;
  var dLat = _transformLat(lon - 105.0, lat - 35.0);
  var dLon = _transformLon(lon - 105.0, lat - 35.0);
  final radLat = lat / 180.0 * math.pi;
  var magic = math.sin(radLat);
  magic = 1.0 - _kEe * magic * magic;
  final sqrtMagic = math.sqrt(magic);
  dLat = (dLat * 180.0) /
      ((_kAxis * (1.0 - _kEe)) / (magic * sqrtMagic) * math.pi);
  dLon = (dLon * 180.0) / (_kAxis / sqrtMagic * math.cos(radLat) * math.pi);
  return LatLng(lat + dLat, lon + dLon);
}

/// Converts a GCJ-02 coordinate back to WGS-84 via fixed-point iteration
/// (converges to `< 1e-8` degrees, unchanged outside China).
LatLng gcj02ToWgs84(LatLng gcj) {
  final lat = gcj.latitude;
  final lon = gcj.longitude;
  if (isOutsideChina(lat, lon)) return gcj;
  var wgs = gcj;
  for (var i = 0; i < 4; i++) {
    final mapped = wgs84ToGcj02(wgs);
    wgs = LatLng(
      wgs.latitude + (lat - mapped.latitude),
      wgs.longitude + (lon - mapped.longitude),
    );
  }
  return wgs;
}

/// Maps a stored WGS-84 point to the active tile source's display CRS.
LatLng toMapDisplayLatLng(LatLng wgs, {required bool usesGcj02}) =>
    usesGcj02 ? wgs84ToGcj02(wgs) : wgs;

/// Maps a displayed point (e.g. map tap) back to stored WGS-84.
LatLng fromMapDisplayLatLng(LatLng display, {required bool usesGcj02}) =>
    usesGcj02 ? gcj02ToWgs84(display) : display;

/// Maps visible camera bounds from the active tile source's display CRS back
/// to WGS-84 so downstream filtering against WGS-84 detections stays accurate.
LatLngBounds fromMapDisplayBounds(
  LatLngBounds displayBounds, {
  required bool usesGcj02,
}) {
  if (!usesGcj02) return displayBounds;
  final sw = gcj02ToWgs84(displayBounds.southWest);
  final ne = gcj02ToWgs84(displayBounds.northEast);
  return LatLngBounds(
    LatLng(
      sw.latitude.clamp(-90.0, 90.0).toDouble(),
      sw.longitude.clamp(-180.0, 180.0).toDouble(),
    ),
    LatLng(
      ne.latitude.clamp(-90.0, 90.0).toDouble(),
      ne.longitude.clamp(-180.0, 180.0).toDouble(),
    ),
  );
}
