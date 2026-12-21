import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../services/glass_ui_prefs.dart';

/// Presets matching `Karthi1311/glassyui`'s `glass-surface.tsx` / `glassy-ui.css`.
enum GlassPreset { subtle, control, standard, prominent, overlay }

/// Exact design tokens copied from `Karthi1311/glassyui`
/// (`registry/glassyui-native/lib/tokens.ts` and `glassy-ui.css`).
class GlassyTokens {
  static const Color vermilion = Color(0xFFF04A28);
  static const Color accentBlue = Color(0xFF0067D9);
  static const Color darkStageBase = Color(0xFF1C1C1E);
  static const Color lightStageBase = Color(0xFFFAF9F7);

  static const Color dispersionBlue = Color(0xFF50A0FF);
  static const Color dispersionPink = Color(0xFFFF5A96);

  static double blurRadius(GlassPreset preset) {
    switch (preset) {
      case GlassPreset.subtle:
        return 8;
      case GlassPreset.control:
        return 12;
      case GlassPreset.standard:
        return 16;
      case GlassPreset.prominent:
        return 22;
      case GlassPreset.overlay:
        return 24;
    }
  }

  static Color glassFill({
    required bool isDark,
    required GlassThemeMode mode,
    required GlassPreset preset,
  }) {
    if (preset == GlassPreset.overlay) {
      return isDark
          ? const Color.fromRGBO(44, 44, 46, 0.78)
          : const Color.fromRGBO(255, 255, 255, 0.82);
    }
    if (mode == GlassThemeMode.tinted) {
      return isDark
          ? const Color.fromRGBO(28, 28, 30, 0.45)
          : const Color.fromRGBO(255, 255, 255, 0.55);
    }
    return isDark
        ? const Color.fromRGBO(255, 255, 255, 0.04)
        : const Color.fromRGBO(255, 255, 255, 0.18);
  }

  static Color rim(bool isDark) => isDark
      ? const Color.fromRGBO(255, 255, 255, 0.16)
      : const Color.fromRGBO(255, 255, 255, 0.55);

  static Color rimHighlight(bool isDark) => isDark
      ? const Color.fromRGBO(255, 255, 255, 0.34)
      : const Color.fromRGBO(255, 255, 255, 0.90);

  /// 4x5 color matrix approximating CSS `brightness(b) contrast(c) saturate(s)`.
  static List<double> backdropColorMatrix({
    required double saturation,
    required double brightness,
    required double contrast,
  }) {
    const rw = 0.2126;
    const gw = 0.7152;
    const bw = 0.0722;
    final invSat = 1.0 - saturation;

    final m00 = invSat * rw + saturation;
    final m01 = invSat * gw;
    final m02 = invSat * bw;
    final m10 = invSat * rw;
    final m11 = invSat * gw + saturation;
    final m12 = invSat * bw;
    final m20 = invSat * rw;
    final m21 = invSat * gw;
    final m22 = invSat * bw;

    final scale = brightness * contrast;
    final offset = (1.0 - contrast) * 0.5 * 255.0 * brightness;

    return <double>[
      m00 * scale, m01 * scale, m02 * scale, 0, offset,
      m10 * scale, m11 * scale, m12 * scale, 0, offset,
      m20 * scale, m21 * scale, m22 * scale, 0, offset,
      0, 0, 0, 1, 0,
    ];
  }
}

/// Atmospheric background stage directly inspired by `Karthi1311/glassyui`'s
/// `DESIGN.md` ("Pages sit on charcoal, not black, and glass sits over
/// wallpaper or content"): charcoal/ivory base with soft Vermilion and cobalt
/// sculptural glow ribbons so every glass overlay actually bends color & light.
class GlassyBackdropStage extends StatelessWidget {
  final Widget child;

  const GlassyBackdropStage({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return ValueListenableBuilder<GlassThemeMode>(
      valueListenable: GlassUiPrefs.modeNotifier,
      builder: (context, mode, _) {
        if (mode == GlassThemeMode.off) {
          return ColoredBox(
            color: Theme.of(context).scaffoldBackgroundColor,
            child: child,
          );
        }
        return Stack(
          fit: StackFit.expand,
          children: [
            RepaintBoundary(
              child: CustomPaint(
                painter: _GlassyStagePainter(isDark: isDark),
              ),
            ),
            child,
          ],
        );
      },
    );
  }
}

class _GlassyStagePainter extends CustomPainter {
  final bool isDark;

  _GlassyStagePainter({required this.isDark});

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final base = isDark
        ? GlassyTokens.darkStageBase
        : GlassyTokens.lightStageBase;
    canvas.drawRect(rect, Paint()..color = base);

    void drawGlow(Offset center, double radius, Color color, double alpha) {
      final paint = Paint()
        ..shader = RadialGradient(
          colors: [
            color.withValues(alpha: alpha),
            color.withValues(alpha: alpha * 0.35),
            Colors.transparent,
          ],
          stops: const [0.0, 0.45, 1.0],
        ).createShader(Rect.fromCircle(center: center, radius: radius));
      canvas.drawCircle(center, radius, paint);
    }

    final w = size.width;
    final h = size.height;
    // Top-right Vermilion ribbon glow & bottom-left cobalt depth so both top
    // header controls and bottom floating glass dock refract real color.
    drawGlow(
      Offset(w * 0.88, h * 0.14),
      w * 0.78,
      GlassyTokens.vermilion,
      isDark ? 0.24 : 0.18,
    );
    drawGlow(
      Offset(w * 0.10, h * 0.88),
      w * 0.86,
      GlassyTokens.accentBlue,
      isDark ? 0.30 : 0.20,
    );
    drawGlow(
      Offset(w * 0.86, h * 0.92),
      w * 0.72,
      GlassyTokens.vermilion,
      isDark ? 0.26 : 0.18,
    );
    drawGlow(
      Offset(w * 0.22, h * 0.46),
      w * 0.65,
      isDark ? const Color(0xFF8E8EA0) : const Color(0xFFD6DCE8),
      isDark ? 0.12 : 0.26,
    );
  }

  @override
  bool shouldRepaint(covariant _GlassyStagePainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

/// Faithful Flutter port of `Karthi1311/glassyui`'s glass surface:
/// 1. GPU backdrop blur composed with `saturate(1.8)` + `brightness` + `contrast`
/// 2. Exact `clear` / `tinted` / `overlay` fill token
/// 3. `--glassy-gloss` top sheen + `--glassy-bevel` inset light & shadows
/// 4. Subtle chromatic edge dispersion (cool blue left, warm pink right)
/// 5. 1px diagonal `--glassy-specular` ring + top `rimHighlight`
class GlassSurface extends StatelessWidget {
  final Widget child;
  final BorderRadius borderRadius;
  final EdgeInsetsGeometry? padding;
  final GlassPreset preset;
  final double? blurSigma;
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
    this.preset = GlassPreset.standard,
    this.blurSigma,
    this.tintColor,
    this.borderColor,
    this.borderWidth = 1.0,
    this.showShadow = true,
    this.forceFlat = false,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;

    return ValueListenableBuilder<GlassThemeMode>(
      valueListenable: GlassUiPrefs.modeNotifier,
      builder: (context, mode, _) {
        final useGlass = mode != GlassThemeMode.off && !forceFlat;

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

        final sigma = blurSigma ?? GlassyTokens.blurRadius(preset);
        final fill = tintColor ??
            GlassyTokens.glassFill(
              isDark: isDark,
              mode: mode,
              preset: preset,
            );

        final filter = ImageFilter.compose(
          outer: ColorFilter.matrix(
            GlassyTokens.backdropColorMatrix(
              saturation: 1.8,
              brightness: isDark ? 1.0 : 1.06,
              contrast: isDark ? 0.90 : 1.02,
            ),
          ),
          inner: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
        );

        final shadows = showShadow
            ? (preset == GlassPreset.overlay || preset == GlassPreset.prominent
                ? [
                    BoxShadow(
                      color: Colors.black.withValues(
                        alpha: isDark ? 0.20 : 0.06,
                      ),
                      blurRadius: 6,
                      offset: const Offset(0, 2),
                    ),
                    BoxShadow(
                      color: Colors.black.withValues(
                        alpha: isDark ? 0.55 : 0.26,
                      ),
                      blurRadius: 56,
                      spreadRadius: -16,
                      offset: const Offset(0, 24),
                    ),
                  ]
                : [
                    BoxShadow(
                      color: Colors.black.withValues(
                        alpha: isDark ? 0.18 : 0.06,
                      ),
                      blurRadius: 2,
                      offset: const Offset(0, 1),
                    ),
                    BoxShadow(
                      color: Colors.black.withValues(
                        alpha: isDark ? 0.28 : 0.14,
                      ),
                      blurRadius: 24,
                      spreadRadius: -4,
                      offset: const Offset(0, 8),
                    ),
                  ])
            : null;

        return Container(
          decoration: BoxDecoration(
            borderRadius: borderRadius,
            boxShadow: shadows,
          ),
          child: ClipRRect(
            borderRadius: borderRadius,
            child: BackdropFilter(
              filter: filter,
              child: CustomPaint(
                painter: _GlassyBevelPainter(
                  borderRadius: borderRadius,
                  fillColor: fill,
                  isDark: isDark,
                  preset: preset,
                ),
                foregroundPainter: _GlassySpecularRingPainter(
                  borderRadius: borderRadius,
                  strokeWidth: borderWidth,
                  isDark: isDark,
                  overrideColor: borderColor,
                ),
                child: Padding(
                  padding: padding ?? EdgeInsets.zero,
                  child: child,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _GlassyBevelPainter extends CustomPainter {
  final BorderRadius borderRadius;
  final Color fillColor;
  final bool isDark;
  final GlassPreset preset;

  _GlassyBevelPainter({
    required this.borderRadius,
    required this.fillColor,
    required this.isDark,
    required this.preset,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = borderRadius.toRRect(rect);

    // 1. Base clear/tinted fill token.
    canvas.drawRRect(rrect, Paint()..color = fillColor);

    // 2. --glassy-gloss: faint upper sheen down to 45%.
    canvas.drawRRect(
      rrect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          stops: const [0.0, 0.45, 1.0],
          colors: [
            Colors.white.withValues(alpha: isDark ? 0.06 : 0.14),
            Colors.transparent,
            Colors.white.withValues(alpha: isDark ? 0.02 : 0.05),
          ],
        ).createShader(rect),
    );

    // 3. Soft radial center catchlight (light mode / glossy glass).
    if (!isDark) {
      canvas.drawRRect(
        rrect,
        Paint()
          ..shader = RadialGradient(
            center: const Alignment(0, -0.4),
            radius: 0.9,
            colors: [
              Colors.white.withValues(alpha: 0.10),
              Colors.transparent,
            ],
          ).createShader(rect),
      );
    }

    // 4. Chromatic edge dispersion: cool blue left, warm pink right
    // (exact match to --glassy-bevel rgb(80 160 255) & rgb(255 90 150)).
    canvas.save();
    canvas.clipRRect(rrect);
    final edgeAlpha = preset == GlassPreset.overlay
        ? (isDark ? 0.04 : 0.03)
        : (isDark ? 0.11 : 0.08);
    final leftDispersion = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5)
      ..shader = LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        stops: const [0.0, 0.35, 1.0],
        colors: [
          GlassyTokens.dispersionBlue.withValues(alpha: edgeAlpha),
          Colors.transparent,
          Colors.transparent,
        ],
      ).createShader(rect);
    canvas.drawRRect(rrect.deflate(0.8), leftDispersion);

    final rightDispersion = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5)
      ..shader = LinearGradient(
        begin: Alignment.centerRight,
        end: Alignment.centerLeft,
        stops: const [0.0, 0.35, 1.0],
        colors: [
          GlassyTokens.dispersionPink.withValues(alpha: edgeAlpha),
          Colors.transparent,
          Colors.transparent,
        ],
      ).createShader(rect);
    canvas.drawRRect(rrect.deflate(0.8), rightDispersion);

    // 5. Inset inner glow & top-left / bottom-right specular bevels.
    final bevelPath = Path()..addRRect(rrect.deflate(0.6));
    canvas.drawPath(
      bevelPath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4.0
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3.0)
        ..color = Colors.white.withValues(alpha: isDark ? 0.06 : 0.14),
    );

    // Top-left bright specular bevel.
    canvas.drawRRect(
      rrect.deflate(1.2),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.0)
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          stops: const [0.0, 0.32, 0.68, 1.0],
          colors: [
            Colors.white.withValues(alpha: isDark ? 0.30 : 0.72),
            Colors.transparent,
            Colors.transparent,
            Colors.white.withValues(alpha: isDark ? 0.23 : 0.55),
          ],
        ).createShader(rect),
    );

    // Top-center crisp 1px rimHighlight.
    final rimY = rect.top + 0.9;
    canvas.drawLine(
      Offset(rect.left + borderRadius.topLeft.x * 0.55, rimY),
      Offset(rect.right - borderRadius.topRight.x * 0.55, rimY),
      Paint()
        ..strokeWidth = 1.0
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          stops: const [0.0, 0.5, 1.0],
          colors: [
            Colors.transparent,
            GlassyTokens.rimHighlight(isDark),
            Colors.transparent,
          ],
        ).createShader(rect),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _GlassyBevelPainter oldDelegate) =>
      oldDelegate.borderRadius != borderRadius ||
      oldDelegate.fillColor != fillColor ||
      oldDelegate.isDark != isDark ||
      oldDelegate.preset != preset;
}

class _GlassySpecularRingPainter extends CustomPainter {
  final BorderRadius borderRadius;
  final double strokeWidth;
  final bool isDark;
  final Color? overrideColor;

  _GlassySpecularRingPainter({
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
      // Exact --glassy-specular stops from glassy-ui.css.
      paint.shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        stops: const [0.0, 0.32, 0.68, 1.0],
        colors: isDark
            ? const [
                Color.fromRGBO(255, 255, 255, 0.45),
                Color.fromRGBO(255, 255, 255, 0.07),
                Color.fromRGBO(255, 255, 255, 0.07),
                Color.fromRGBO(255, 255, 255, 0.22),
              ]
            : const [
                Color.fromRGBO(255, 255, 255, 0.70),
                Color.fromRGBO(255, 255, 255, 0.35),
                Color.fromRGBO(255, 255, 255, 0.35),
                Color.fromRGBO(255, 255, 255, 0.55),
              ],
      ).createShader(Offset.zero & size);
    }

    canvas.drawRRect(rrect, paint);
  }

  @override
  bool shouldRepaint(covariant _GlassySpecularRingPainter oldDelegate) =>
      oldDelegate.borderRadius != borderRadius ||
      oldDelegate.strokeWidth != strokeWidth ||
      oldDelegate.isDark != isDark ||
      oldDelegate.overrideColor != overrideColor;
}
