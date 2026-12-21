import 'package:shared_preferences/shared_preferences.dart';

/// Per-contact / per-number outgoing SIM preference shared with native
/// `DefaultSimResolver.kt`.
class ContactSimPref {
  /// `'system'` (global default), `'ask'` (always ask), or `'fixed'`.
  final String mode;

  /// 0-based SIM index when [mode] is `'fixed'`.
  final int? simIndex;

  const ContactSimPref({required this.mode, this.simIndex});

  static const system = ContactSimPref(mode: 'system');
}

class ContactSimPrefs {
  static final RegExp _nonDigits = RegExp(r'\D');

  /// Canonical phone key matching Kotlin `DefaultSimResolver.normalizeNumberKey`.
  /// Uses the last 10 digits when longer (matching country-code variations).
  static String normalizeNumberKey(String? raw) {
    final digits = (raw ?? '').replaceAll(_nonDigits, '');
    if (digits.isEmpty) return '';
    return digits.length > 10 ? digits.substring(digits.length - 10) : digits;
  }

  static Future<ContactSimPref> load({
    String? contactId,
    String? number,
    SharedPreferences? existingPrefs,
  }) async {
    final prefs = existingPrefs ?? await SharedPreferences.getInstance();

    if (contactId != null && contactId.isNotEmpty) {
      final mode = prefs.getString('pref_sim_mode_$contactId');
      final idx = prefs.getInt('pref_sim_$contactId');
      if (mode == 'fixed' && idx != null && idx >= 0) {
        return ContactSimPref(mode: 'fixed', simIndex: idx);
      }
      if (mode == 'ask') {
        return const ContactSimPref(mode: 'ask');
      }
      if (mode == null && idx != null) {
        if (idx >= 0) return ContactSimPref(mode: 'fixed', simIndex: idx);
        if (idx == -1) return const ContactSimPref(mode: 'ask');
      }
    }

    final numKey = normalizeNumberKey(number);
    if (numKey.isNotEmpty) {
      final mode = prefs.getString('pref_sim_num_mode_$numKey');
      final idx = prefs.getInt('pref_sim_num_$numKey');
      if (mode == 'fixed' && idx != null && idx >= 0) {
        return ContactSimPref(mode: 'fixed', simIndex: idx);
      }
      if (mode == 'ask') {
        return const ContactSimPref(mode: 'ask');
      }
    }

    return ContactSimPref.system;
  }

  static Future<void> save({
    String? contactId,
    Iterable<String> numbers = const [],
    required String mode,
    int? simIndex,
  }) async {
    final prefs = await SharedPreferences.getInstance();

    if (contactId != null && contactId.isNotEmpty) {
      await prefs.setString('pref_sim_mode_$contactId', mode);
      if (mode == 'fixed' && simIndex != null && simIndex >= 0) {
        await prefs.setInt('pref_sim_$contactId', simIndex);
      } else {
        await prefs.remove('pref_sim_$contactId');
      }
    }

    for (final raw in numbers) {
      final numKey = normalizeNumberKey(raw);
      if (numKey.isEmpty) continue;
      await prefs.setString('pref_sim_num_mode_$numKey', mode);
      if (mode == 'fixed' && simIndex != null && simIndex >= 0) {
        await prefs.setInt('pref_sim_num_$numKey', simIndex);
      } else {
        await prefs.remove('pref_sim_num_$numKey');
      }
    }
  }
}
