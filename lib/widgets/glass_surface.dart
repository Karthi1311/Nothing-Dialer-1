import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../services/glass_ui_prefs.dart';

/// Lightweight frosted-glass surface for floating overlays only (never list rows).
/// Falls back to a flat solid surface when [GlassUiPrefs.enabledNotifier] is false
/// so users can disable GPU backdrop blur at any time.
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
    this.blurSigma = 18,
    this.tintColor,
    this.borderColor,
    this.borderWidth = 1,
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
        final bg = tintColor ??
            (useGlass
                ? (isDark
                    ? const Color(0xFF18181D).withValues(alpha: 0.58)
                    : Colors.white.withValues(alpha: 0.72))
                : cs.surfaceContainerHigh);
        final border = borderColor ??
            (useGlass
                ? (isDark
                    ? Colors.white.withValues(alpha: 0.18)
                    : Colors.black.withValues(alpha: 0.10))
                : cs.outlineVariant.withValues(alpha: 0.45));

        final box = Container(
          padding: padding,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: borderRadius,
            border: Border.all(color: border, width: borderWidth),
            gradient: useGlass
                ? LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: isDark
                        ? [
                            Colors.white.withValues(alpha: 0.12),
                            Colors.white.withValues(alpha: 0.03),
                          ]
                        : [
                            Colors.white.withValues(alpha: 0.88),
                            Colors.white.withValues(alpha: 0.54),
                          ],
                  )
                : null,
          ),
          child: child,
        );

        final decorated = Container(
          decoration: BoxDecoration(
            borderRadius: borderRadius,
            boxShadow: showShadow
                ? [
                    BoxShadow(
                      color: Colors.black.withValues(
                        alpha: isDark ? 0.42 : 0.12,
                      ),
                      blurRadius: useGlass ? 24 : 12,
                      offset: const Offset(0, 8),
                    ),
                  ]
                : null,
          ),
          child: ClipRRect(
            borderRadius: borderRadius,
            child: useGlass
                ? BackdropFilter(
                    filter: ImageFilter.blur(
                      sigmaX: blurSigma,
                      sigmaY: blurSigma,
                    ),
                    child: box,
                  )
                : box,
          ),
        );

        return decorated;
      },
    );
  }
}
