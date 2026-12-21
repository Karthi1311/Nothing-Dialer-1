import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Glassy UI theme mode matching `Karthi1311/glassyui`'s `mode: 'clear' | 'tinted'`
/// plus `'off'` to return to Nothing Dialer's flat OLED/white surfaces.
enum GlassThemeMode {
  off,
  clear,
  tinted;

  static GlassThemeMode fromStorage(String? raw, {bool? legacyEnabled}) {
    switch (raw) {
      case 'off':
        return GlassThemeMode.off;
      case 'tinted':
        return GlassThemeMode.tinted;
      case 'clear':
        return GlassThemeMode.clear;
      default:
        if (legacyEnabled == false) return GlassThemeMode.off;
        return GlassThemeMode.clear;
    }
  }

  String get storageValue => name;
}

class GlassUiPrefs {
  static const String keyEnabled = 'glass_ui_enabled';
  static const String keyMode = 'glass_ui_mode';

  static final ValueNotifier<bool> enabledNotifier = ValueNotifier<bool>(true);
  static final ValueNotifier<GlassThemeMode> modeNotifier =
      ValueNotifier<GlassThemeMode>(GlassThemeMode.clear);

  static Future<void> loadFromPrefs([SharedPreferences? existing]) async {
    final prefs = existing ?? await SharedPreferences.getInstance();
    final legacyEnabled = prefs.getBool(keyEnabled);
    final mode = GlassThemeMode.fromStorage(
      prefs.getString(keyMode),
      legacyEnabled: legacyEnabled,
    );
    modeNotifier.value = mode;
    enabledNotifier.value = mode != GlassThemeMode.off;
  }

  static Future<void> setMode(GlassThemeMode mode) async {
    modeNotifier.value = mode;
    enabledNotifier.value = mode != GlassThemeMode.off;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(keyMode, mode.storageValue);
    await prefs.setBool(keyEnabled, mode != GlassThemeMode.off);
  }

  static Future<void> setEnabled(bool enabled) async {
    await setMode(enabled ? GlassThemeMode.clear : GlassThemeMode.off);
  }
}
