import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../providers/detection_label_style_provider.dart';

/// Compact AppBar action button to toggle between Regular and 雷霆大字 modes.
/// Uses a simple icon/text chip for now so a custom icon asset can be swapped
/// in cleanly later.
class DetectionLabelStyleToggleButton extends ConsumerWidget {
  const DetectionLabelStyleToggleButton({
    super.key,
    this.onDark = false,
    this.compact = false,
  });

  final bool compact;

  final bool onDark;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final style = ref.watch(detectionLabelStyleProvider);
    final l10n = AppLocalizations.of(context);
    final isEndfield = style == DetectionLabelStyle.endfield;
    final label = isEndfield
        ? (l10n?.detectionLabelStyleEndfield ?? '雷霆大字')
        : (l10n?.detectionLabelStyleRegular ?? '常规');
    final tooltip = l10n?.detectionLabelStyleToggleTooltip ?? '切换识别标签样式';

    final isLightBar =
        !onDark && Theme.of(context).brightness == Brightness.light;
    final iconWidget = Container(
      width: 32,
      height: 32,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: isLightBar
            ? const Color.fromRGBO(28, 34, 44, 0.85)
            : (isEndfield
                  ? const Color.fromRGBO(255, 255, 255, 0.22)
                  : const Color.fromRGBO(0, 0, 0, 0.35)),
      ),
      child: Image.asset(
        'assets/images/label_style_switch_icon.png',
        fit: BoxFit.contain,
      ),
    );

    return Tooltip(
      message: compact ? '$tooltip · $label' : tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => ref.read(detectionLabelStyleProvider.notifier).toggle(),
        child: compact
            ? SizedBox(
                width: 54,
                height: 50,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    iconWidget,
                    SizedBox(
                      height: 16,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          label,
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(color: onDark ? Colors.white : null),
                        ),
                      ),
                    ),
                  ],
                ),
              )
            : Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    iconWidget,
                    const SizedBox(width: 6),
                    Text(
                      label,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: onDark ? Colors.white : null,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
      ),
    );
  }
}

/// Settings card allowing the user to pick between Regular and 雷霆大字 modes.
class DetectionLabelStyleSettingsTile extends ConsumerWidget {
  const DetectionLabelStyleSettingsTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final style = ref.watch(detectionLabelStyleProvider);
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.detectionLabelStyleTitle,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            l10n.detectionLabelStyleSubtitle,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          SegmentedButton<DetectionLabelStyle>(
            segments: [
              ButtonSegment<DetectionLabelStyle>(
                value: DetectionLabelStyle.regular,
                icon: const Icon(Icons.label_outline_rounded, size: 18),
                label: Text(l10n.detectionLabelStyleRegular),
              ),
              ButtonSegment<DetectionLabelStyle>(
                value: DetectionLabelStyle.endfield,
                icon: const Icon(Icons.title_rounded, size: 18),
                label: Text(l10n.detectionLabelStyleEndfield),
              ),
            ],
            selected: {style},
            onSelectionChanged: (selection) {
              if (selection.isNotEmpty) {
                ref
                    .read(detectionLabelStyleProvider.notifier)
                    .setStyle(selection.first);
              }
            },
          ),
        ],
      ),
    );
  }
}
