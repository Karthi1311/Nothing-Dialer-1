import 'package:call_log/call_log.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class CallRingDurationEntry {
  final String numKey;
  final int timestampMs;
  final int durationSec;
  final String direction; // 'incoming' | 'outgoing'

  const CallRingDurationEntry({
    required this.numKey,
    required this.timestampMs,
    required this.durationSec,
    required this.direction,
  });

  static CallRingDurationEntry? fromMap(Map<dynamic, dynamic> m) {
    final numKey = (m['numKey'] as String?)?.trim() ?? '';
    final ts = (m['timestampMs'] as num?)?.toInt() ?? 0;
    final sec = (m['durationSec'] as num?)?.toInt() ?? -1;
    final dir = (m['direction'] as String?)?.trim().toLowerCase() ?? '';
    if (numKey.isEmpty || ts <= 0 || sec < 0 || sec > 600) return null;
    if (dir != 'incoming' && dir != 'outgoing') return null;
    return CallRingDurationEntry(
      numKey: numKey,
      timestampMs: ts,
      durationSec: sec,
      direction: dir,
    );
  }
}

/// Reads locally captured ring durations for unanswered incoming/outgoing calls.
class CallRingDurationService {
  static const _channel = MethodChannel('nothing_dialer/control');
  static const int defaultMatchWindowMs = 30000;

  static String normalizeNumberKey(String? raw) {
    final digits = (raw ?? '').replaceAll(RegExp(r'\D'), '');
    if (digits.isEmpty) return '';
    return digits.length > 10 ? digits.substring(digits.length - 10) : digits;
  }

  static String entryKey(CallLogEntry e) =>
      '${e.id ?? ""}_${e.timestamp ?? 0}_${e.callType?.name ?? ""}';

  static String? expectedDirectionForCall(CallLogEntry e) {
    switch (e.callType) {
      case CallType.missed:
      case CallType.rejected:
        return 'incoming';
      case CallType.outgoing:
      case CallType.wifiOutgoing:
        return (e.duration ?? 0) == 0 ? 'outgoing' : null;
      default:
        return null;
    }
  }

  /// Matches recorded ring durations to call-log entries without double-using
  /// the same ring-duration record.
  static Map<String, int> matchRingDurationsToEntries(
    List<CallLogEntry> callEntries,
    List<CallRingDurationEntry> ringEntries, {
    int maxDiffMs = defaultMatchWindowMs,
  }) {
    if (callEntries.isEmpty || ringEntries.isEmpty) return const {};

    final byNumDir = <String, List<CallRingDurationEntry>>{};
    for (final r in ringEntries) {
      if (r.durationSec <= 0) continue;
      byNumDir.putIfAbsent('${r.numKey}|${r.direction}', () => []).add(r);
    }
    if (byNumDir.isEmpty) return const {};

    final used = <CallRingDurationEntry>{};
    final matched = <String, int>{};

    for (final e in callEntries) {
      final dir = expectedDirectionForCall(e);
      if (dir == null) continue;
      final startMs = e.timestamp ?? 0;
      if (startMs <= 0) continue;
      final numKey = normalizeNumberKey(e.number ?? e.cachedMatchedNumber);
      if (numKey.isEmpty) continue;
      final candidates = byNumDir['$numKey|$dir'];
      if (candidates == null || candidates.isEmpty) continue;

      CallRingDurationEntry? best;
      int bestDiff = maxDiffMs + 1;
      for (final c in candidates) {
        if (used.contains(c)) continue;
        final diff = (c.timestampMs - startMs).abs();
        if (diff <= maxDiffMs && diff < bestDiff) {
          bestDiff = diff;
          best = c;
        }
      }
      if (best != null) {
        used.add(best);
        matched[entryKey(e)] = best.durationSec;
      }
    }
    return matched;
  }

  static String? formatRingDuration(int? seconds) {
    if (seconds == null || seconds <= 0) return null;
    if (seconds >= 60) {
      final mins = seconds ~/ 60;
      final rem = seconds % 60;
      return rem > 0 ? 'Rang ${mins}m ${rem}s' : 'Rang ${mins}m';
    }
    return 'Rang ${seconds}s';
  }

  static Future<List<CallRingDurationEntry>> getAll() async {
    try {
      final raw = await _channel.invokeListMethod<dynamic>(
        'getAllCallRingDurations',
      );
      if (raw == null) return const [];
      return raw
          .whereType<Map<dynamic, dynamic>>()
          .map(CallRingDurationEntry.fromMap)
          .whereType<CallRingDurationEntry>()
          .toList();
    } on MissingPluginException {
      return const [];
    } catch (e) {
      debugPrint('CallRingDurationService.getAll failed: $e');
      return const [];
    }
  }

  static Future<List<CallRingDurationEntry>> getForNumber(String number) async {
    final trimmed = number.trim();
    if (trimmed.isEmpty) return const [];
    try {
      final raw = await _channel.invokeListMethod<dynamic>(
        'getCallRingDurationsForNumber',
        {'number': trimmed.length > 64 ? trimmed.substring(0, 64) : trimmed},
      );
      if (raw == null) return const [];
      return raw
          .whereType<Map<dynamic, dynamic>>()
          .map(CallRingDurationEntry.fromMap)
          .whereType<CallRingDurationEntry>()
          .toList();
    } on MissingPluginException {
      return const [];
    } catch (e) {
      debugPrint('CallRingDurationService.getForNumber failed: $e');
      return const [];
    }
  }
}
