import 'package:flutter/material.dart';

import '../theme.dart';

/// One button in the VN-style bottom toolbar (icon + label).
class ToolButton extends StatelessWidget {
  const ToolButton({
    super.key,
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = active
        ? EdivisonTheme.accentDark
        : EdivisonTheme.textMuted;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: 24),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                color: color,
                fontWeight:
                    active ? FontWeight.w700 : FontWeight.normal,
              ),
            ),
            const SizedBox(height: 2),
            Container(
              height: 2,
              width: 18,
              decoration: BoxDecoration(
                color: active ? EdivisonTheme.accent : Colors.transparent,
                borderRadius: BorderRadius.circular(1),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Small heading used at the top of every tool panel.
class PanelTitle extends StatelessWidget {
  const PanelTitle(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w700,
          color: EdivisonTheme.textDark,
        ),
      ),
    );
  }
}

/// A labelled slider row used by the tool panels (volume, fades, filter
/// intensity, adjustments, durations, ...).
class PanelSlider extends StatelessWidget {
  const PanelSlider({
    super.key,
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.onChangeEnd,
    this.valueLabel,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final ValueChanged<double> onChanged;
  final ValueChanged<double>? onChangeEnd;
  final String? valueLabel;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 92,
          child: Text(label, style: const TextStyle(fontSize: 13)),
        ),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            onChanged: onChanged,
            onChangeEnd: onChangeEnd,
          ),
        ),
        SizedBox(
          width: 44,
          child: Text(
            valueLabel ?? value.toStringAsFixed(2),
            style: const TextStyle(
              fontSize: 12,
              color: EdivisonTheme.textMuted,
            ),
            textAlign: TextAlign.right,
          ),
        ),
      ],
    );
  }
}

/// A row of colour swatches (text colour picker). The selected colour gets
/// a dark ring; colours are plain [Color] values stored as ARGB ints.
class ColorSwatchRow extends StatelessWidget {
  const ColorSwatchRow({
    super.key,
    required this.colors,
    required this.selectedValue,
    required this.onSelect,
  });

  final List<Color> colors;
  final int selectedValue;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        for (final color in colors)
          GestureDetector(
            onTap: () => onSelect(color.value),
            child: Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
                border: Border.all(
                  color: color.value == selectedValue
                      ? EdivisonTheme.accentDark
                      : EdivisonTheme.trackDark,
                  width: color.value == selectedValue ? 3 : 1,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class OptionChip extends StatelessWidget {
  const OptionChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.child,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: selected
              ? EdivisonTheme.accent
              : EdivisonTheme.surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: selected
                ? EdivisonTheme.accent
                : EdivisonTheme.trackDark,
          ),
        ),
        child: child ??
            Text(
              label,
              style: TextStyle(
                color: selected
                    ? Colors.white
                    : EdivisonTheme.textDark,
                fontWeight:
                    selected ? FontWeight.w700 : FontWeight.normal,
              ),
            ),
      ),
    );
  }
}
