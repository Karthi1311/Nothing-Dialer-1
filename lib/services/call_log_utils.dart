import 'package:call_log/call_log.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:nothing_dialer/l10n/app_localizations.dart';

/// Shared Play Store-safe call-log delete, duration formatting, and date
/// grouping helpers routed through `nothing_dialer/control`.
class CallLogUtils {
  static const MethodChannel _controlChannel = MethodChannel(
    'nothing_dialer/control',
  );

  static Future<int> deleteCallLogEntries(List<CallLogEntry> entries) async {
    final payload = <Map<String, dynamic>>[];
    for (final e in entries) {
      final id = e.id?.trim() ?? '';
      if (id.isEmpty) continue;
      payload.add({
        'id': id,
        'number': e.number ?? '',
        'timestampMs': e.timestamp ?? 0,
        'durationSec': e.duration ?? 0,
      });
    }
    if (payload.isEmpty) return 0;
    try {
      final res = await _controlChannel.invokeMapMethod<String, dynamic>(
        'deleteCallLogs',
        {'entries': payload},
      );
      return (res?['deletedCount'] as num?)?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static String formatDurationLabel(AppLocalizations l10n, int seconds) {
    if (seconds <= 0) return l10n.durationSeconds(0);
    final h = seconds ~/ 3600;
    final m = (seconds % 3600) ~/ 60;
    final s = seconds % 60;
    if (h > 0) return l10n.durationHoursMinutesSeconds(h, m, s);
    if (m > 0) return l10n.durationMinutesSeconds(m, s);
    return l10n.durationSeconds(s);
  }

  static Map<String, List<T>> groupByDateLabel<T>({
    required List<T> items,
    required int Function(T item) timestampMsOf,
    required AppLocalizations l10n,
    required String locale,
  }) {
    final map = <String, List<T>>{};
    final now = DateTime.now();
    final ymdFmt = DateFormat('yyyy-MM-dd');
    final fullDateFmt = DateFormat.yMMMMd(locale);
    final today = ymdFmt.format(now);
    final yesterday = ymdFmt.format(now.subtract(const Duration(days: 1)));

    for (final item in items) {
      final dt = DateTime.fromMillisecondsSinceEpoch(timestampMsOf(item));
      final date = ymdFmt.format(dt);
      final String label;
      if (date == today) {
        label = l10n.today;
      } else if (date == yesterday) {
        label = l10n.yesterday;
      } else {
        label = fullDateFmt.format(dt);
      }
      map.putIfAbsent(label, () => []).add(item);
    }
    return map;
  }
}
