import 'package:birdnet_live/features/batch_id/batch_location_dialog.dart';
import 'package:birdnet_live/features/batch_id/phone_query.dart';
import 'package:birdnet_live/features/batch_id/region_distribution.dart';
import 'package:birdnet_live/features/batch_id/region_setting_dialog.dart';
import 'package:birdnet_live/features/batch_id/shared_region.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> setLargeSurface(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets(
    'batch location dialog fills coordinates from current location and place',
    (tester) async {
      await setLargeSurface(tester);
      BatchLocationChoice? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result = await showBatchLocationDialog(
                    context,
                    fetchCurrentLocation: () async =>
                        (latitude: 22.3193, longitude: 114.1694),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('设置地点与周数'), findsOneWidget);
      expect(find.text('使用当前位置'), findsOneWidget);
      expect(find.text('选择地点'), findsOneWidget);
      expect(find.text('在地图上选点'), findsOneWidget);
      expect(find.text('纬度'), findsOneWidget);
      expect(find.text('经度'), findsOneWidget);
      expect(find.text('时空先验（地点 + 季节）'), findsOneWidget);

      await tester.tap(find.text('使用当前位置'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, '22.3193'), findsOneWidget);
      expect(find.widgetWithText(TextField, '114.1694'), findsOneWidget);

      await tester.tap(find.text('选择地点'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '米埔');
      await tester.pumpAndSettle();
      await tester.tap(find.text('米埔自然保护区'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, '22.4990'), findsOneWidget);
      expect(find.widgetWithText(TextField, '114.0458'), findsOneWidget);

      await tester.enterText(find.widgetWithText(TextField, '纬度'), '22.2800');
      await tester.enterText(find.widgetWithText(TextField, '经度'), '114.1600');
      await tester.tap(find.text('重新识别'));
      await tester.pumpAndSettle();
      expect(result?.lat, 22.28);
      expect(result?.lng, 114.16);
      expect(result?.type, GeoPriorType.spatiotemporal);
      expect(result?.clear, isFalse);
    },
  );

  testWidgets('region setting dialog fills manual coordinates from a place', (
    tester,
  ) async {
    await setLargeSurface(tester);
    RegionSetting? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await showRegionSettingDialog(
                  context,
                  const RegionSetting(mode: RegionFilterMode.manual),
                  fetchCurrentLocation: () async =>
                      (latitude: 22.3, longitude: 114.2),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('选择地点'));
    await tester.pumpAndSettle();
    expect(find.text('使用当前位置'), findsOneWidget);
    await tester.tap(find.text('选择地点'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '香港湿地公园');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '香港湿地公园'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(result?.manualLat, closeTo(22.4687, 0.0001));
    expect(result?.manualLng, closeTo(114.0051, 0.0001));
    expect(result?.priorType, GeoPriorType.spatiotemporal);
  });

  testWidgets('phone query confirmation asks about time and location', (
    tester,
  ) async {
    await setLargeSurface(tester);
    bool? allowed;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                allowed = await showPhoneTimeLocationConfirmDialog(
                  context,
                  body: kLivePhoneQueryBody,
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text(kPhoneQueryTitle), findsOneWidget);
    expect(find.textContaining('当前时间和位置'), findsWidgets);
    await tester.tap(find.text('不允许'));
    await tester.pumpAndSettle();
    expect(allowed, isFalse);
  });
}
