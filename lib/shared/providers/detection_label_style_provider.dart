import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_providers.dart';

/// Display mode for photo / live-camera bird detection overlays.
enum DetectionLabelStyle {
  /// Default: yellow rounded box + LXGW WenKai Medium white text on 54% black label.
  regular,

  /// Centered Endfield-style big text (雷霆大字).
  endfield,
}

const String _kDetectionLabelStyleKey = 'detection_label_style';

class DetectionLabelStyleNotifier extends Notifier<DetectionLabelStyle> {
  @override
  DetectionLabelStyle build() {
    final prefs = ref.watch(sharedPreferencesProvider);
    final raw = prefs.getString(_kDetectionLabelStyleKey);
    if (raw == DetectionLabelStyle.endfield.name) {
      return DetectionLabelStyle.endfield;
    }
    return DetectionLabelStyle.regular;
  }

  Future<void> setStyle(DetectionLabelStyle style) async {
    state = style;
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.setString(_kDetectionLabelStyleKey, style.name);
  }

  Future<void> toggle() async {
    final next = state == DetectionLabelStyle.regular
        ? DetectionLabelStyle.endfield
        : DetectionLabelStyle.regular;
    await setStyle(next);
  }
}

final detectionLabelStyleProvider =
    NotifierProvider<DetectionLabelStyleNotifier, DetectionLabelStyle>(
      DetectionLabelStyleNotifier.new,
    );
