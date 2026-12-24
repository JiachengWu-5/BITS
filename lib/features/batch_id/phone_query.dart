import 'package:flutter/material.dart';

import '../../core/services/location_service.dart';

/// Result of an allowed phone time-and-location query.
class PhoneTimeLocation {
  const PhoneTimeLocation({
    required this.queriedAt,
    this.latitude,
    this.longitude,
  });

  final DateTime queriedAt;
  final double? latitude;
  final double? longitude;

  bool get hasLocation => latitude != null && longitude != null;
}

const String kPhoneQueryTitle = '是否允许查询手机当前时间和位置？';

const String kBatchPhoneQueryBody =
    '批量识别默认使用手机当前时间和当前位置，并采用时空先验（地点 + 季节）。'
    '照片自带的拍摄时间或 GPS、为这张照片指定的地点或周数，以及已设置的手动坐标仍优先。'
    '不允许时，不查询手机位置；没有 GPS 的照片不加位置先验。';

const String kLivePhoneQueryBody =
    '实时取景默认识别使用时空先验（地点 + 季节），并根据手机当前时间和当前位置计算。'
    '不允许时，本次不查询手机位置，也不加当前位置先验。';

/// Asks whether this run may query the phone's current time and location.
///
/// Returns `true` to allow, `false` to decline, or `null` if dismissed.
Future<bool?> showPhoneTimeLocationConfirmDialog(
  BuildContext context, {
  required String body,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      title: const Text(kPhoneQueryTitle),
      content: Text(body),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('不允许'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('允许'),
        ),
      ],
    ),
  );
}

/// Reads the phone clock and, when possible, the current GPS fix.
///
/// Call only after the user has allowed this run's query.
Future<PhoneTimeLocation> queryPhoneTimeAndLocation({
  LocationService? locationService,
  DateTime Function()? now,
}) async {
  final queriedAt = (now ?? DateTime.now)();
  try {
    final service = locationService ?? LocationService();
    final loc = await service.getCurrentLocation();
    if (loc == null) {
      return PhoneTimeLocation(queriedAt: queriedAt);
    }
    return PhoneTimeLocation(
      queriedAt: queriedAt,
      latitude: loc.latitude,
      longitude: loc.longitude,
    );
  } catch (_) {
    return PhoneTimeLocation(queriedAt: queriedAt);
  }
}
