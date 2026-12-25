// =============================================================================
// OpenStreetMap Tile Layer — Shared safe network tile configuration
// =============================================================================
//
// Centralizes the app's OpenStreetMap tile configuration so every map uses the
// same provider, disk cache and tile error behavior.
//
// Caching is handled by flutter_map's own [BuiltInMapCachingProvider] (added in
// flutter_map 8.0 and enabled by default on [NetworkTileProvider]). It stores
// tiles on disk, revalidates them with `If-None-Match` / `If-Modified-Since`,
// bounds the cache by *bytes* rather than object count, and — crucially —
// pairs with [NetworkTileProvider.abortObsoleteRequests] so tiles that scroll
// out of view mid-flight are cancelled instead of downloaded for nothing. That
// keeps us gentle on the public OSM tile service, which asks for exactly that.
//
// Freshness: OSM serves tiles with a short `Cache-Control: max-age` (hours to
// days). Honoring it literally means a tile older than that forces a network
// round trip before it can be drawn — so a cached-but-stale tile renders blank
// when the signal drops mid-survey, which is the one moment offline tiles
// matter. [kOsmTileFreshAge] overrides the header so a tile on disk is drawn
// immediately, without touching the network, for as long as it is plausibly
// still accurate. OSM raster content changes slowly, and Settings → "clear
// app data" wipes the cache for anyone who wants a hard refresh.
//
// Tile error behavior: failed downloads degrade to blank tiles instead of
// surfacing Flutter error screens to the user.
// =============================================================================

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:http/retry.dart';
import 'package:latlong2/latlong.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants/app_constants.dart';
import '../utils/china_coord_transform.dart';

const String kOpenStreetMapUrlTemplate =
    'https://tile.openstreetmap.org/{z}/{x}/{y}.png';

const String kAmapRoadUrlTemplate =
    'https://webrd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=7&x={x}&y={y}&z={z}';

const String kAmapSatelliteUrlTemplate =
    'https://webst0{s}.is.autonavi.com/appmaptile?style=6&x={x}&y={y}&z={z}';

const String kAmapSatelliteOverlayUrlTemplate =
    'https://webst0{s}.is.autonavi.com/appmaptile?style=8&x={x}&y={y}&z={z}';

const String kEsriSatelliteUrlTemplate =
    'https://server.arcgisonline.com/arcgis/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}';

/// Selectable basemap tile sources.
///
/// Defaults to [amapRoad] so maps load reliably inside Mainland China while
/// keeping stored GPS tracks, detections, and exports pure WGS-84 via
/// [china_coord_transform.dart].
enum MapTileSource {
  amapRoad(
    id: 'amap_road',
    labelZh: '高德地图（中国内地推荐）',
    labelEn: 'AMap Standard (China)',
    shortLabelZh: '高德标准',
    usesGcj02: true,
    maxNativeZoom: 18,
    urlTemplate: kAmapRoadUrlTemplate,
    subdomains: ['1', '2', '3', '4'],
    overlayUrlTemplate: null,
    attributions: ['高德地图 (AMap)'],
  ),
  amapSatellite(
    id: 'amap_satellite',
    labelZh: '高德卫星图（观鸟/野外推荐）',
    labelEn: 'AMap Satellite (China)',
    shortLabelZh: '高德卫星',
    usesGcj02: true,
    maxNativeZoom: 18,
    urlTemplate: kAmapSatelliteUrlTemplate,
    subdomains: ['1', '2', '3', '4'],
    overlayUrlTemplate: kAmapSatelliteOverlayUrlTemplate,
    attributions: ['高德卫星影像 (AMap)'],
  ),
  osm(
    id: 'osm',
    labelZh: 'OpenStreetMap（国际/海外）',
    labelEn: 'OpenStreetMap (Global)',
    shortLabelZh: 'OSM',
    usesGcj02: false,
    maxNativeZoom: 19,
    urlTemplate: kOpenStreetMapUrlTemplate,
    subdomains: [],
    overlayUrlTemplate: null,
    attributions: ['OpenStreetMap (ODbL)', 'OpenStreetMap contributors'],
  ),
  esriSatellite(
    id: 'esri_satellite',
    labelZh: 'Esri 全球卫星图（WGS-84）',
    labelEn: 'Esri World Imagery (WGS-84)',
    shortLabelZh: 'Esri 卫星',
    usesGcj02: false,
    maxNativeZoom: 18,
    urlTemplate: kEsriSatelliteUrlTemplate,
    subdomains: [],
    overlayUrlTemplate: null,
    attributions: ['Esri World Imagery'],
  );

  const MapTileSource({
    required this.id,
    required this.labelZh,
    required this.labelEn,
    required this.shortLabelZh,
    required this.usesGcj02,
    required this.maxNativeZoom,
    required this.urlTemplate,
    required this.subdomains,
    required this.overlayUrlTemplate,
    required this.attributions,
  });

  final String id;
  final String labelZh;
  final String labelEn;
  final String shortLabelZh;
  final bool usesGcj02;
  final int maxNativeZoom;
  final String urlTemplate;
  final List<String> subdomains;
  final String? overlayUrlTemplate;
  final List<String> attributions;

  String labelForLocale(String localeName) =>
      localeName.startsWith('zh') ? labelZh : labelEn;

  static MapTileSource fromId(String? id) {
    for (final s in MapTileSource.values) {
      if (s.id == id) return s;
    }
    return MapTileSource.amapRoad;
  }
}

/// Converts a stored WGS-84 coordinate to the active map source's display CRS.
LatLng mapDisplayPoint(LatLng wgs, MapTileSource source) =>
    toMapDisplayLatLng(wgs, usesGcj02: source.usesGcj02);

/// Converts a displayed coordinate (e.g. map tap) back to stored WGS-84.
LatLng mapWgsPoint(LatLng display, MapTileSource source) =>
    fromMapDisplayLatLng(display, usesGcj02: source.usesGcj02);

/// Converts visible display camera bounds back to stored WGS-84 bounds.
LatLngBounds mapWgsBounds(LatLngBounds displayBounds, MapTileSource source) =>
    fromMapDisplayBounds(displayBounds, usesGcj02: source.usesGcj02);

/// Remaps a displayed camera center seamlessly when toggling between a GCJ-02
/// source and a WGS-84 source.
LatLng remapPointBetweenSources(
  LatLng displayPoint,
  MapTileSource from,
  MapTileSource to,
) {
  if (from.usesGcj02 == to.usesGcj02) return displayPoint;
  final wgs = mapWgsPoint(displayPoint, from);
  return mapDisplayPoint(wgs, to);
}

const String kOpenStreetMapUserAgent = AppConstants.networkUserAgent;

/// How long a cached tile is treated as fresh, overriding the server's
/// `Cache-Control` header. See the freshness note in the file header.
const Duration kOsmTileFreshAge = Duration(days: 180);

/// Byte ceiling for the on-disk tile cache. Enforced by flutter_map's size
/// reducer, which runs in the background when the cache is created. ~200 MB is
/// roughly 6–7k tiles at the ~30 KB average, similar in size to the bundled
/// species image set.
const int kOsmTileCacheMaxBytes = 200 * 1024 * 1024;

/// Lowest zoom level any map in the app may reach. Every [MapOptions] must
/// pass this as `minZoom`.
///
/// flutter_map does not clamp zoom by default, so a pinch-out can drive the
/// camera far below zoom 0. The world then shrinks to a fraction of a pixel
/// and [MarkerLayer] replicates every marker once per world copy that fits
/// the viewport — millions of widgets built in a single frame, which showed
/// up as an Android ANR inside `_MarkerLayerState.build`. Zoom 2 keeps the
/// whole world about 1024 px wide, so a marker repeats at most a few times
/// on even the widest desktop window.
const double kOsmMinZoom = 2;

Map<String, String> _openStreetMapTileHeaders() => {
  'User-Agent': kOpenStreetMapUserAgent,
};

// ---------------------------------------------------------------------------
// Shared, long-lived HTTP client
// ---------------------------------------------------------------------------
//
// [buildOpenStreetMapTileLayer] is called from `build()` on every map screen,
// so a new [NetworkTileProvider] is created on every rebuild. Providers are
// cheap, but the HTTP client they create is not — and `TileLayer` only
// disposes the provider it is holding at unmount, so per-build clients would
// pile up unclosed. We therefore own the client here and pass it in:
// [NetworkTileProvider] only closes clients it created itself, so its
// `dispose()` becomes a safe no-op and the connection pool is shared across
// every map in the app.
//
// [RetryClient] mirrors NetworkTileProvider's own default, so a single blip
// doesn't blank a tile until the user pans away and back.
// ---------------------------------------------------------------------------

http.Client? _sharedHttpClient;

http.Client _osmHttpClient() =>
    _sharedHttpClient ??= RetryClient(http.Client());

// ---------------------------------------------------------------------------
// Caching provider
// ---------------------------------------------------------------------------
//
// `getOrCreateInstance` only honors its configuration when no instance exists
// yet, and [NetworkTileImageProvider] silently creates a default one on the
// first uncached tile. We therefore always route through this accessor so our
// configuration is the one that wins.
// ---------------------------------------------------------------------------

BuiltInMapCachingProvider? _cachingProvider;

/// The app's configured on-disk OSM tile cache.
BuiltInMapCachingProvider osmTileCachingProvider() =>
    _cachingProvider ??= BuiltInMapCachingProvider.getOrCreateInstance(
      maxCacheSize: kOsmTileCacheMaxBytes,
      overrideFreshAge: kOsmTileFreshAge,
    );

/// Builds the active tile layer(s) for [source] using the shared HTTP client
/// and on-disk tile cache. Satellite sources that carry an annotation overlay
/// (e.g. [MapTileSource.amapSatellite]) return two stacked [TileLayer]s.
List<TileLayer> buildMapTileLayers(MapTileSource source) {
  final provider = NetworkTileProvider(
    headers: _openStreetMapTileHeaders(),
    httpClient: _osmHttpClient(),
    cachingProvider: osmTileCachingProvider(),
    silenceExceptions: true,
  );
  final layers = <TileLayer>[
    TileLayer(
      key: ValueKey('map_tile_${source.id}_base'),
      urlTemplate: source.urlTemplate,
      subdomains: source.subdomains,
      maxNativeZoom: source.maxNativeZoom,
      userAgentPackageName: AppConstants.packageName,
      tileProvider: provider,
      evictErrorTileStrategy: EvictErrorTileStrategy.notVisible,
    ),
  ];
  final overlay = source.overlayUrlTemplate;
  if (overlay != null) {
    layers.add(
      TileLayer(
        key: ValueKey('map_tile_${source.id}_overlay'),
        urlTemplate: overlay,
        subdomains: source.subdomains,
        maxNativeZoom: source.maxNativeZoom,
        userAgentPackageName: AppConstants.packageName,
        tileProvider: NetworkTileProvider(
          headers: _openStreetMapTileHeaders(),
          httpClient: _osmHttpClient(),
          cachingProvider: osmTileCachingProvider(),
          silenceExceptions: true,
        ),
        evictErrorTileStrategy: EvictErrorTileStrategy.notVisible,
      ),
    );
  }
  return layers;
}

/// Builds attribution labels matching the active [source].
List<SourceAttribution> buildMapSourceAttributions(MapTileSource source) => [
  for (final label in source.attributions)
    TextSourceAttribution(label, onTap: () {}),
];

/// Kept for backwards compatibility with single-layer callers.
TileLayer buildOpenStreetMapTileLayer({
  MapTileSource source = MapTileSource.amapRoad,
}) => buildMapTileLayers(source).first;

// ---------------------------------------------------------------------------
// Public prefetch helpers
// ---------------------------------------------------------------------------
//
// `prefetchOsmTile(url)` is retained for a future tile source that explicitly
// allows offline prefetching. The public OpenStreetMap tile service does not
// allow bulk, offline, or pre-seeded downloads, so this helper must not be
// exposed in user-visible flows while [kOpenStreetMapUrlTemplate] points at
// `tile.openstreetmap.org`.
//
// Returns the size of the cached tile in bytes (best-effort; 0 on failure).
// Network errors are swallowed because the caller is typically iterating
// thousands of tiles and a few bad ones shouldn't abort the whole batch.
// ---------------------------------------------------------------------------

Future<int> prefetchOsmTile(String url) async {
  final cache = osmTileCachingProvider();
  if (!cache.isSupported) return 0;

  // Already on disk and still fresh — don't spend a request on it.
  try {
    final cached = await cache.getTile(url);
    if (cached != null && !cached.metadata.isStale) return cached.bytes.length;
  } catch (_) {
    // Missing or corrupt; fall through and fetch a fresh copy.
  }

  try {
    final response = await _osmHttpClient().get(
      Uri.parse(url),
      headers: _openStreetMapTileHeaders(),
    );
    if (response.statusCode != HttpStatus.ok) return 0;
    final bytes = response.bodyBytes;
    if (bytes.isEmpty) return 0;
    await cache.putTile(
      url: url,
      metadata: CachedMapTileMetadata.fromHttpHeaders(response.headers),
      bytes: bytes,
    );
    return bytes.length;
  } catch (_) {
    return 0;
  }
}

/// Clears all cached OpenStreetMap tiles from the app's dedicated tile cache.
///
/// Destroying the provider also resets flutter_map's internal singleton, so the
/// next map build recreates it (with our configuration) via
/// [osmTileCachingProvider].
Future<void> clearOpenStreetMapTileCache() async {
  final cache = _cachingProvider;
  _cachingProvider = null;
  if (cache == null) return;
  await cache.destroy(deleteCache: true);
}

// ---------------------------------------------------------------------------
// Legacy cache cleanup
// ---------------------------------------------------------------------------
//
// Up to 0.19.3 tiles were cached via `flutter_cache_manager` under
// `<temp>/osm_tile_cache`. That store is no longer read or written; without an
// explicit purge it would sit on the user's device indefinitely, holding up to
// a few hundred MB. Best-effort and safe to call repeatedly.
// ---------------------------------------------------------------------------

Future<void> purgeLegacyOsmTileCache() async {
  const legacyCacheKey = 'osm_tile_cache';
  try {
    final tempDir = await getTemporaryDirectory();
    final dir = Directory(p.join(tempDir.path, legacyCacheKey));
    if (await dir.exists()) await dir.delete(recursive: true);
  } catch (_) {
    // Nothing to do — the OS reclaims the cache directory eventually.
  }
  try {
    final supportDir = await getApplicationSupportDirectory();
    final index = File(p.join(supportDir.path, '$legacyCacheKey.json'));
    if (await index.exists()) await index.delete();
  } catch (_) {
    // Index file is a few KB; not worth reporting.
  }
}
