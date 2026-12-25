import 'package:birdnet_live/shared/utils/china_coord_transform.dart';
import 'package:birdnet_live/shared/widgets/open_street_map_tile_layer.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

void main() {
  group('china_coord_transform', () {
    test('detects points inside vs outside Mainland China', () {
      expect(isOutsideChina(39.9087, 116.3975), isFalse); // Beijing
      expect(isOutsideChina(31.2304, 121.4737), isFalse); // Shanghai
      expect(isOutsideChina(30.2741, 120.1551), isFalse); // Hangzhou
      expect(isOutsideChina(52.5200, 13.4050), isTrue); // Berlin
      expect(isOutsideChina(40.7128, -74.0060), isTrue); // New York
      expect(isOutsideChina(-33.8688, 151.2093), isTrue); // Sydney
    });

    test('leaves overseas coordinates unchanged', () {
      const berlin = LatLng(52.5200, 13.4050);
      expect(wgs84ToGcj02(berlin), equals(berlin));
      expect(gcj02ToWgs84(berlin), equals(berlin));
    });

    test('applies realistic offset inside China and round-trips accurately', () {
      const samples = [
        LatLng(39.9087, 116.3975), // Beijing
        LatLng(31.2304, 121.4737), // Shanghai
        LatLng(30.2741, 120.1551), // Hangzhou
        LatLng(30.5728, 104.0668), // Chengdu
      ];
      for (final wgs in samples) {
        final gcj = wgs84ToGcj02(wgs);
        final dLat = gcj.latitude - wgs.latitude;
        final dLon = gcj.longitude - wgs.longitude;
        expect(dLat.abs() + dLon.abs(), greaterThan(0.002));

        final back = gcj02ToWgs84(gcj);
        expect(back.latitude, closeTo(wgs.latitude, 1e-6));
        expect(back.longitude, closeTo(wgs.longitude, 1e-6));
      }
    });

    test('fromMapDisplayBounds maps GCJ-02 bounds back to WGS-84', () {
      final wgsSw = const LatLng(39.9000, 116.3800);
      final wgsNe = const LatLng(39.9200, 116.4100);
      final gcjBounds = LatLngBounds(wgs84ToGcj02(wgsSw), wgs84ToGcj02(wgsNe));
      final restored = fromMapDisplayBounds(gcjBounds, usesGcj02: true);
      expect(restored.southWest.latitude, closeTo(wgsSw.latitude, 1e-6));
      expect(restored.southWest.longitude, closeTo(wgsSw.longitude, 1e-6));
      expect(restored.northEast.latitude, closeTo(wgsNe.latitude, 1e-6));
      expect(restored.northEast.longitude, closeTo(wgsNe.longitude, 1e-6));
    });
  });

  group('MapTileSource', () {
    test('defaults to amapRoad and resolves every supported id', () {
      expect(MapTileSource.fromId(null), MapTileSource.amapRoad);
      expect(MapTileSource.fromId('unknown'), MapTileSource.amapRoad);
      expect(MapTileSource.fromId('amap_road'), MapTileSource.amapRoad);
      expect(
        MapTileSource.fromId('amap_satellite'),
        MapTileSource.amapSatellite,
      );
      expect(MapTileSource.fromId('osm'), MapTileSource.osm);
      expect(
        MapTileSource.fromId('esri_satellite'),
        MapTileSource.esriSatellite,
      );
    });

    test('sets usesGcj02 accurately and remaps camera center between CRS', () {
      expect(MapTileSource.amapRoad.usesGcj02, isTrue);
      expect(MapTileSource.amapSatellite.usesGcj02, isTrue);
      expect(MapTileSource.osm.usesGcj02, isFalse);
      expect(MapTileSource.esriSatellite.usesGcj02, isFalse);

      const wgs = LatLng(31.2304, 121.4737);
      final onAmap = mapDisplayPoint(wgs, MapTileSource.amapRoad);
      final onOsm = remapPointBetweenSources(
        onAmap,
        MapTileSource.amapRoad,
        MapTileSource.osm,
      );
      expect(onOsm.latitude, closeTo(wgs.latitude, 1e-6));
      expect(onOsm.longitude, closeTo(wgs.longitude, 1e-6));
    });
  });
}
