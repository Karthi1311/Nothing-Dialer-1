import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Controls optional translucent frosted-glass overlays (bottom nav pill, dialpad
/// FAB, in-call control dock, and reminder bottom sheet). Scrolling lists always
/// stay flat for smooth frame rates and low battery draw.
class GlassUiPrefs {
  static const String keyEnabled = 'glass_ui_enabled';

  static final ValueNotifier<bool> enabledNotifier = ValueNotifier<bool>(true);

  static Future<void> loadFromPrefs([SharedPreferences? existing]) async {
    final prefs = existing ?? await SharedPreferences.getInstance();
    enabledNotifier.value = prefs.getBool(keyEnabled) ?? true;
  }

  static Future<void> setEnabled(bool enabled) async {
    enabledNotifier.value = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(keyEnabled, enabled);
  }
}
