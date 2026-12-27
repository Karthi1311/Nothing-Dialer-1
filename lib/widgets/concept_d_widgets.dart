import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../extensions/dialer_text_style.dart';
import '../services/app_font_config.dart';

/// Shared solid Nothing OS 3.0 Concept D tokens (zero glass, zero blur).
/// Automatically adapts between pure AMOLED dark and crisp light mode.
class ConceptDColors {
  final bool isDark;
  final Color canvas;
  final Color surface;
  final Color surfaceRaised;
  final Color borderSubtle;
  final Color borderStrong;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color nothingRed;
  final Color missed;
  final Color incoming;
  final Color outgoing;
  final Color activePillBg;
  final Color activePillFg;

  const ConceptDColors._({
    required this.isDark,
    required this.canvas,
    required this.surface,
    required this.surfaceRaised,
    required this.borderSubtle,
    required this.borderStrong,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.nothingRed,
    required this.missed,
    required this.incoming,
    required this.outgoing,
    required this.activePillBg,
    required this.activePillFg,
  });

  static const Color kNothingRed = Color(0xFFD71921);
  static const Color kMissedRed = Color(0xFFFF453A);
  static const Color kIncomingGreen = Color(0xFF30D158);
  static const Color kOutgoingGrey = Color(0xFF8E8E93);

  static ConceptDColors of(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    if (isDark) {
      return const ConceptDColors._(
        isDark: true,
        canvas: Color(0xFF000000),
        surface: Color(0xFF141414),
        surfaceRaised: Color(0xFF1E1E1E),
        borderSubtle: Color(0xFF262626),
        borderStrong: Color(0xFF383838),
        textPrimary: Color(0xFFFFFFFF),
        textSecondary: Color(0xFFA1A1AA),
        textMuted: Color(0xFF71717A),
        nothingRed: kNothingRed,
        missed: kMissedRed,
        incoming: kIncomingGreen,
        outgoing: kOutgoingGrey,
        activePillBg: Color(0xFFFFFFFF),
        activePillFg: Color(0xFF000000),
      );
    }
    return const ConceptDColors._(
      isDark: false,
      canvas: Color(0xFFF5F5F7),
      surface: Color(0xFFFFFFFF),
      surfaceRaised: Color(0xFFEFEFF2),
      borderSubtle: Color(0xFFE4E4E7),
      borderStrong: Color(0xFFD4D4D8),
      textPrimary: Color(0xFF09090B),
      textSecondary: Color(0xFF52525B),
      textMuted: Color(0xFF71717A),
      nothingRed: kNothingRed,
      missed: Color(0xFFDC2626),
      incoming: Color(0xFF16A34A),
      outgoing: Color(0xFF71717A),
      activePillBg: Color(0xFF09090B),
      activePillFg: Color(0xFFFFFFFF),
    );
  }
}

/// Unified pill filter chip used across Recents and Contacts.
class ConceptDFilterPill extends StatelessWidget {
  final String label;
  final bool selected;
  final bool showRedDot;
  final VoidCallback onTap;

  const ConceptDFilterPill({
    super.key,
    required this.label,
    required this.selected,
    this.showRedDot = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = ConceptDColors.of(context);
    return Material(
      color: selected ? c.activePillBg : c.surface,
      shape: StadiumBorder(
        side: selected
            ? BorderSide.none
            : BorderSide(color: c.borderSubtle, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showRedDot) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: const BoxDecoration(
                    color: ConceptDColors.kNothingRed,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Text(
                label,
                style: context.dialerTextStyle(
                  DialerFontRole.button,
                  TextStyle(
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? c.activePillFg : c.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Unified inline action pill used in Recents expanded cards and View Contact.
class ConceptDActionPill extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool primary;
  final VoidCallback? onTap;

  const ConceptDActionPill({
    super.key,
    required this.icon,
    required this.label,
    this.primary = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = ConceptDColors.of(context);
    final enabled = onTap != null;
    final bg = primary ? c.activePillBg : c.surfaceRaised;
    final fg = primary ? c.activePillFg : c.textPrimary;
    return Opacity(
      opacity: enabled ? 1.0 : 0.45,
      child: Material(
        color: bg,
        shape: StadiumBorder(
          side: primary
              ? BorderSide.none
              : BorderSide(color: c.borderStrong, width: 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 13.5, color: fg),
                const SizedBox(width: 3.5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.dialerTextStyle(
                      DialerFontRole.button,
                      TextStyle(
                        fontSize: 11.5,
                        fontWeight: primary ? FontWeight.w600 : FontWeight.w500,
                        color: fg,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Outlined circular icon button matching Concept D rows.
class ConceptDIconCircle extends StatelessWidget {
  final IconData icon;
  final Color? iconColor;
  final double size;
  final double iconSize;
  final String? tooltip;
  final VoidCallback? onTap;

  const ConceptDIconCircle({
    super.key,
    required this.icon,
    this.iconColor,
    this.size = 34,
    this.iconSize = 16,
    this.tooltip,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = ConceptDColors.of(context);
    final btn = Material(
      color: c.surface,
      shape: CircleBorder(side: BorderSide(color: c.borderSubtle, width: 1)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          width: size,
          height: size,
          child: Icon(icon, size: iconSize, color: iconColor ?? c.textPrimary),
        ),
      ),
    );
    if (tooltip != null && tooltip!.isNotEmpty) {
      return Tooltip(message: tooltip!, child: btn);
    }
    return btn;
  }
}

/// Dot-matrix uppercase section label with trailing crisp hairline.
class ConceptDSectionHeader extends StatelessWidget {
  final String label;
  final String? trailing;
  final Color? labelColor;
  final EdgeInsetsGeometry padding;

  const ConceptDSectionHeader({
    super.key,
    required this.label,
    this.trailing,
    this.labelColor,
    this.padding = const EdgeInsets.fromLTRB(16, 14, 16, 6),
  });

  @override
  Widget build(BuildContext context) {
    final c = ConceptDColors.of(context);
    return Padding(
      padding: padding,
      child: Row(
        children: [
          Text(
            label.toUpperCase(),
            style: context.dialerTextStyle(
              DialerFontRole.sectionHeader,
              TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.1,
                color: labelColor ?? c.textMuted,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(child: Container(height: 1, color: c.borderSubtle)),
          if (trailing != null && trailing!.isNotEmpty) ...[
            const SizedBox(width: 10),
            Text(
              trailing!,
              style: context.dialerTextStyle(
                DialerFontRole.secondary,
                TextStyle(fontSize: 11, color: c.textMuted),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Subtle dashed-border rounded container used for inline call note chips.
class ConceptDNoteChip extends StatelessWidget {
  final String text;
  final VoidCallback? onTap;

  const ConceptDNoteChip({super.key, required this.text, this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = ConceptDColors.of(context);
    return CustomPaint(
      painter: _DashedRRectPainter(
        color: c.borderStrong,
        radius: 10,
        dashWidth: 3.5,
        dashGap: 3,
        strokeWidth: 1,
      ),
      child: Material(
        color: c.surfaceRaised,
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.edit_note_rounded,
                  size: 14,
                  color: c.textSecondary,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    text,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: context.dialerTextStyle(
                      DialerFontRole.secondary,
                      TextStyle(fontSize: 11.5, color: c.textSecondary),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact reminder badge pill (`6:00 PM`).
class ConceptDReminderBadge extends StatelessWidget {
  final String label;
  final VoidCallback? onTap;

  const ConceptDReminderBadge({super.key, required this.label, this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = ConceptDColors.of(context);
    return Material(
      color: c.surfaceRaised,
      shape: StadiumBorder(side: BorderSide(color: c.borderStrong, width: 1)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.alarm_rounded, size: 11, color: c.textPrimary),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w500,
                  color: c.textPrimary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Dotted circular ring wrapper used for Speed Dial slots and View Contact hero.
class ConceptDDottedRing extends StatelessWidget {
  final double size;
  final Color? color;
  final Widget child;
  final double strokeWidth;

  const ConceptDDottedRing({
    super.key,
    required this.size,
    this.color,
    this.strokeWidth = 1.4,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final c = ConceptDColors.of(context);
    return CustomPaint(
      painter: _DottedCirclePainter(
        color: color ?? c.borderStrong,
        strokeWidth: strokeWidth,
      ),
      child: SizedBox(
        width: size,
        height: size,
        child: Center(child: child),
      ),
    );
  }
}

class _DottedCirclePainter extends CustomPainter {
  final Color color;
  final double strokeWidth;

  const _DottedCirclePainter({required this.color, required this.strokeWidth});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    final radius = (math.min(size.width, size.height) - strokeWidth) / 2;
    final center = Offset(size.width / 2, size.height / 2);
    final circumference = 2 * math.pi * radius;
    const targetStep = 6.0;
    final count = math.max(12, (circumference / targetStep).round());
    final step = (2 * math.pi) / count;
    for (int i = 0; i < count; i++) {
      final start = i * step;
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: radius),
        start,
        step * 0.28,
        false,
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _DottedCirclePainter old) =>
      old.color != color || old.strokeWidth != strokeWidth;
}

class _DashedRRectPainter extends CustomPainter {
  final Color color;
  final double radius;
  final double dashWidth;
  final double dashGap;
  final double strokeWidth;

  const _DashedRRectPainter({
    required this.color,
    required this.radius,
    required this.dashWidth,
    required this.dashGap,
    required this.strokeWidth,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    final rrect = RRect.fromRectAndRadius(
      Offset.zero & size,
      Radius.circular(radius),
    );
    final path = Path()..addRRect(rrect);
    for (final metric in path.computeMetrics()) {
      double distance = 0;
      while (distance < metric.length) {
        final end = math.min(distance + dashWidth, metric.length);
        canvas.drawPath(metric.extractPath(distance, end), paint);
        distance += dashWidth + dashGap;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedRRectPainter old) =>
      old.color != color || old.radius != radius;
}
