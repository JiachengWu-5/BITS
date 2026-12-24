import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../shared/providers/detection_label_style_provider.dart';
import 'batch_record.dart';

class DetectionBoxPainter extends CustomPainter {
  DetectionBoxPainter({
    required this.detections,
    required this.threshold,
    this.style = DetectionLabelStyle.regular,
    this.strokeWidth = 3.0,
    this.fontSize = 18.0,
    this.showConfidence = true,
  });

  final List<BatchDetection> detections;
  final double threshold;
  final DetectionLabelStyle style;
  final double strokeWidth;
  final double fontSize;
  final bool showConfidence;

  /// Regular-style overlay caption: species name, optional confidence, and
  /// 未识别 when the score is below [threshold].
  static String regularLabel(
    BatchDetection detection, {
    required double threshold,
    required bool showConfidence,
  }) {
    final top = detection.bestHit;
    final name = top == null ? '鸟' : top.displayName;
    final ok = detection.confidence >= threshold;
    final unidentified = ok ? '' : ' 未识别';
    if (!showConfidence) return '$name$unidentified';
    final pct = (detection.confidence * 100).toStringAsFixed(0);
    return '$name $pct%$unidentified';
  }

  static const Color okColor = Color.fromRGBO(255, 214, 0, 0.88);
  static const Color lowColor = Color.fromRGBO(255, 214, 0, 0.68);
  static const Color outerOutlineColor = Color.fromRGBO(0, 0, 0, 0.35);
  static const Color labelBgColor = Color.fromRGBO(0, 0, 0, 0.54);
  static const String regularFontFamily = 'LXGWWenKaiMedium';
  static const String endfieldCjkFontFamily = 'NotoSansHansBlack';
  static const String endfieldLatinFontFamily = 'Orbitron';

  @override
  void paint(Canvas canvas, Size size) {
    if (detections.isEmpty) return;
    if (style == DetectionLabelStyle.endfield) {
      _paintEndfield(canvas, size);
    } else {
      _paintRegular(canvas, size);
    }
  }

  void _paintRegular(Canvas canvas, Size size) {
    for (final d in detections) {
      final ok = d.confidence >= threshold;
      final color = ok ? okColor : lowColor;
      final rect = Rect.fromLTRB(
        d.left * size.width,
        d.top * size.height,
        d.right * size.width,
        d.bottom * size.height,
      );
      final shorter = math.min(rect.width, rect.height);
      final cornerRadius = math.min(14.0, shorter / 6.0).clamp(0.0, 14.0);
      final rrect = RRect.fromRectAndRadius(
        rect,
        Radius.circular(cornerRadius),
      );

      // Subtle dark outline just outside the yellow stroke for light backgrounds.
      final outerRect = rect.inflate(strokeWidth * 0.5 + 0.5);
      final outerRRect = RRect.fromRectAndRadius(
        outerRect,
        Radius.circular(cornerRadius + strokeWidth * 0.5 + 0.5),
      );
      canvas.drawRRect(
        outerRRect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0
          ..color = outerOutlineColor
          ..isAntiAlias = true,
      );

      // Rounded translucent yellow box outline.
      canvas.drawRRect(
        rrect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeWidth
          ..color = color
          ..isAntiAlias = true,
      );

      final label = regularLabel(
        d,
        threshold: threshold,
        showConfidence: showConfidence,
      );
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: TextStyle(
            color: Colors.white,
            fontSize: fontSize,
            fontFamily: regularFontFamily,
            height: 1.15,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();

      const hPad = 8.0;
      const vPad = 4.0;
      final lw = tp.width + hPad * 2;
      final lh = tp.height + vPad * 2;
      const gap = 4.0;
      var ly = rect.top - lh - gap;
      if (ly < 2.0) {
        ly = rect.top + gap;
      }
      var lx = rect.left;
      if (lx + lw > size.width - 2.0) {
        lx = (size.width - lw - 2.0).clamp(2.0, math.max(2.0, size.width));
      }
      final labelRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(lx, ly, lw, lh),
        const Radius.circular(6.0),
      );
      canvas.drawRRect(
        labelRect,
        Paint()
          ..color = labelBgColor
          ..isAntiAlias = true,
      );
      tp.paint(canvas, Offset(lx + hPad, ly + vPad));
    }
  }

  /// Centered Endfield-style big text (雷霆大字):
  /// - Shows the highest-confidence detection once in the center.
  /// - Big species name in NotoSansHansBlack (Latin/digits in Orbitron),
  ///   font size ~0.2472 of image height with dynamic letter spacing.
  /// - Below it (gap ~0.040 of image height): confidence percentage in
  ///   Orbitron at 0.088 of image height.
  /// - No shadow behind the text (removed at the user's request).
  /// - No detection boxes or corner labels.
  void _paintEndfield(Canvas canvas, Size size) {
    BatchDetection best = detections.first;
    for (final d in detections.skip(1)) {
      if (d.confidence > best.confidence) {
        best = d;
      }
    }

    final name = best.bestHit?.displayName ?? '鸟';
    final pctText = '${(best.confidence * 100).toStringAsFixed(0)}%';

    final imgH = size.height;
    final imgW = size.width;
    var mainFontSize = imgH * 0.2472;
    // Dynamic letter spacing: decays as character count grows (matches generator).
    final charCount = math.max(1, name.runes.length);
    final spacingRatio = math.max(
      0.002,
      0.021875 / math.max(1.0, charCount - 1.0),
    );
    var letterSpacing = imgW * spacingRatio;

    TextPainter buildMainPainter(double fs, double sp) {
      final spans = <InlineSpan>[];
      final chars = name.runes.map(String.fromCharCode).toList();
      for (var i = 0; i < chars.length; i++) {
        final ch = chars[i];
        final isCjk = ch.codeUnitAt(0) >= 0x4E00 && ch.codeUnitAt(0) <= 0x9FFF;
        spans.add(
          TextSpan(
            text: ch,
            style: TextStyle(
              color: Colors.white,
              fontSize: fs,
              fontFamily: isCjk
                  ? endfieldCjkFontFamily
                  : endfieldLatinFontFamily,
              letterSpacing: i < chars.length - 1 ? sp : 0.0,
              height: 1.0,
            ),
          ),
        );
      }
      return TextPainter(
        text: TextSpan(children: spans),
        textDirection: TextDirection.ltr,
      )..layout();
    }

    var mainTp = buildMainPainter(mainFontSize, letterSpacing);
    final maxWidth = imgW * 0.90;
    if (mainTp.width > maxWidth && mainTp.width > 0) {
      final scale = maxWidth / mainTp.width;
      mainFontSize *= scale;
      letterSpacing *= scale;
      mainTp = buildMainPainter(mainFontSize, letterSpacing);
    }

    final confFontSize = imgH * 0.088;
    TextPainter? confTp;
    if (showConfidence) {
      confTp = TextPainter(
        text: TextSpan(
          text: pctText,
          style: TextStyle(
            color: Colors.white,
            fontSize: confFontSize,
            fontFamily: endfieldLatinFontFamily,
            letterSpacing: confFontSize * 0.04,
            height: 1.0,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
    }

    final gap = imgH * 0.040;
    final blockH = mainTp.height + (confTp == null ? 0.0 : gap + confTp.height);

    final centerX = imgW / 2.0;
    final centerY = imgH / 2.0;
    final blockTop = centerY - blockH / 2.0;

    mainTp.paint(canvas, Offset(centerX - mainTp.width / 2.0, blockTop));
    if (confTp != null) {
      confTp.paint(
        canvas,
        Offset(centerX - confTp.width / 2.0, blockTop + mainTp.height + gap),
      );
    }
  }

  @override
  bool shouldRepaint(covariant DetectionBoxPainter oldDelegate) =>
      oldDelegate.detections != detections ||
      oldDelegate.threshold != threshold ||
      oldDelegate.style != style ||
      oldDelegate.strokeWidth != strokeWidth ||
      oldDelegate.fontSize != fontSize ||
      oldDelegate.showConfidence != showConfidence;
}
