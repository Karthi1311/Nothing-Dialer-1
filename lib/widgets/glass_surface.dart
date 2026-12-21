import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../services/glass_ui_prefs.dart';

/// True translucent liquid/frosted-glass overlay surface for floating bars,
/// buttons, and sheets (never applied per-row in scrolling lists).
///
/// Uses a low-opacity directional sheen, stronger backdrop blur, and a
/// directional specular rim border (bright top-left highlight fading to a soft
/// edge) so glass clearly reads as glass on both dark AMOLED and light themes.
/// Falls back to a flat solid surface when [GlassUiPrefs.enabledNotifier] is false.
class GlassSurface extends StatelessWidget {
  final Widget child;
  final BorderRadius borderRadius;
  final EdgeInsetsGeometry? padding;
  final double blurSigma;
  final Color? tintColor;
  final Color? borderColor;
  final double borderWidth;
  final bool showShadow;
  final bool forceFlat;

  const GlassSurface({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(28)),
    this.padding,
    this.blurSigma = 28,
    this.tintColor,
    this.borderColor,
    this.borderWidth = 1.25,
    this.showShadow = true,
    this.forceFlat = false,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;

    return ValueListenableBuilder<bool>(
      valueListenable: GlassUiPrefs.enabledNotifier,
      builder: (context, glassEnabled, _) {
        final useGlass = glassEnabled && !forceFlat;

        if (!useGlass) {
          return Container(
            padding: padding,
            decoration: BoxDecoration(
              color: tintColor ?? cs.surfaceContainerHigh,
              borderRadius: borderRadius,
              border: Border.all(
                color: borderColor ?? cs.outlineVariant.withValues(alpha: 0.45),
                width: borderWidth,
              ),
              boxShadow: showShadow
                  ? [
                      BoxShadow(
                        color: Colors.black.withValues(
                          alpha: isDark ? 0.35 : 0.10,
                        ),
                        blurRadius: 12,
                        offset: const Offset(0, 6),
                      ),
                    ]
                  : null,
            ),
            child: child,
          );
        }

        final glassFill = Container(
          padding: padding,
          decoration: BoxDecoration(
            borderRadius: borderRadius,
            color: tintColor,
            gradient: tintColor != null
                ? null
                : LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    stops: const [0.0, 0.45, 1.0],
                    colors: isDark
                        ? [
                            Colors.white.withValues(alpha: 0.18),
                            Colors.white.withValues(alpha: 0.05),
                            Colors.white.withValues(alpha: 0.11),
                          ]
                        : [
                            Colors.white.withValues(alpha: 0.78),
                            Colors.white.withValues(alpha: 0.42),
                            Colors.white.withValues(alpha: 0.62),
                          ],
                  ),
          ),
          child: child,
        );

        return Container(
          decoration: BoxDecoration(
            borderRadius: borderRadius,
            boxShadow: showShadow
                ? [
                    BoxShadow(
                      color: Colors.black.withValues(
                        alpha: isDark ? 0.50 : 0.14,
                      ),
                      blurRadius: 28,
                      spreadRadius: -2,
                      offset: const Offset(0, 10),
                    ),
                  ]
                : null,
          ),
          child: ClipRRect(
            borderRadius: borderRadius,
            child: BackdropFilter(
              filter: ImageFilter.blur(
                sigmaX: blurSigma,
                sigmaY: blurSigma,
              ),
              child: CustomPaint(
                foregroundPainter: _SpecularGlassBorderPainter(
                  borderRadius: borderRadius,
                  strokeWidth: borderWidth,
                  isDark: isDark,
                  overrideColor: borderColor,
                ),
                child: glassFill,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SpecularGlassBorderPainter extends CustomPainter {
  final BorderRadius borderRadius;
  final double strokeWidth;
  final bool isDark;
  final Color? overrideColor;

  _SpecularGlassBorderPainter({
    required this.borderRadius,
    required this.strokeWidth,
    required this.isDark,
    this.overrideColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final inset = strokeWidth / 2;
    final rrect = borderRadius.toRRect(
      Rect.fromLTWH(
        inset,
        inset,
        size.width - strokeWidth,
        size.height - strokeWidth,
      ),
    );

    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;

    if (overrideColor != null) {
      paint.color = overrideColor!;
    } else {
      paint.shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        stops: const [0.0, 0.35, 0.65, 1.0],
        colors: isDark
            ? [
                Colors.white.withValues(alpha: 0.58),
                Colors.white.withValues(alpha: 0.14),
                Colors.white.withValues(alpha: 0.08),
                Colors.white.withValues(alpha: 0.34),
              ]
            : [
                Colors.white.withValues(alpha: 0.96),
                Colors.black.withValues(alpha: 0.08),
                Colors.black.withValues(alpha: 0.06),
                Colors.white.withValues(alpha: 0.80),
              ],
      ).createShader(Offset.zero & size);
    }

    canvas.drawRRect(rrect, paint);
  }

  @override
  bool shouldRepaint(covariant _SpecularGlassBorderPainter oldDelegate) {
    return oldDelegate.borderRadius != borderRadius ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.isDark != isDark ||
        oldDelegate.overrideColor != overrideColor;
  }
}
