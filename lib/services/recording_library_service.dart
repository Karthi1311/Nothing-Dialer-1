import 'package:call_log/call_log.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:nothing_dialer/l10n/app_localizations.dart';
import 'package:permission_handler/permission_handler.dart';

enum RecordingLibraryFilter { all, active, deletedLogs }

class CallLogDeleteResult {
  final int deletedCount;
  final int archivedCount;

  const CallLogDeleteResult({
    required this.deletedCount,
    required this.archivedCount,
  });
}

class ClearDeletedRecordingsOutcome {
  final int deletedCount;
  final int failedCount;

  const ClearDeletedRecordingsOutcome({
    required this.deletedCount,
    required this.failedCount,
  });
}

/// Metadata for a saved call recording returned by the native bridge.
class CallRecordingItem {
  final String fileName;
  final String filePath;
  final String number;
  final int timestampMs;
  final int fileSizeBytes;
  final int durationMs;
  final bool isDeletedLog;
  final int deletedAtMs;

  const CallRecordingItem({
    required this.fileName,
    required this.filePath,
    required this.number,
    required this.timestampMs,
    required this.fileSizeBytes,
    required this.durationMs,
    this.isDeletedLog = false,
    this.deletedAtMs = 0,
  });

  factory CallRecordingItem.fromMap(Map<dynamic, dynamic> raw) {
    final name = raw['fileName']?.toString() ?? '';
    return CallRecordingItem(
      fileName: name,
      filePath: raw['filePath']?.toString() ?? '',
      number: raw['number']?.toString() ?? '',
      timestampMs: resolveRecordingTimestampMs(
        fileName: name,
        fallbackTimestampMs: (raw['timestamp'] as num?)?.toInt() ?? 0,
      ),
      fileSizeBytes: (raw['fileSize'] as num?)?.toInt() ?? 0,
      durationMs: (raw['durationMs'] as num?)?.toInt() ?? 0,
      isDeletedLog: raw['isDeletedLog'] == true,
      deletedAtMs: (raw['deletedAt'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Shared interface to `nothing_dialer/recording`, phone matching, and date grouping.
class RecordingLibraryService {
  static const MethodChannel channel = MethodChannel('nothing_dialer/recording');
  static final RegExp _nonDigitsRegex = RegExp(r'[^0-9]');
  static final RegExp _filenameTsRegex = RegExp(r'_(\d{8})_(\d{6})\.');

  static Future<bool> hasAudioLibraryPermission() async {
    try {
      return await channel.invokeMethod<bool>('hasAudioLibraryPermission') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> requestAudioLibraryPermission() async {
    try {
      return await channel.invokeMethod<bool>(
            'requestAudioLibraryPermission',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> requestAudioPermissionOrOpenSettings() async {
    final granted = await requestAudioLibraryPermission();
    if (granted) return true;
    try {
      if (await Permission.audio.isPermanentlyDenied ||
          await Permission.storage.isPermanentlyDenied) {
        await openAppSettings();
      }
    } catch (_) {}
    return false;
  }

  static Future<List<CallRecordingItem>> fetchRecordings({
    String? number,
  }) async {
    final res = await channel.invokeMethod<List<dynamic>>(
      'getRecordings',
      number == null ? null : {'number': number},
    );
    if (res == null) return const [];
    return res
        .whereType<Map<dynamic, dynamic>>()
        .map(CallRecordingItem.fromMap)
        .toList();
  }

  static Future<List<String>> fetchRecordedNumbers() async {
    final res = await channel.invokeMethod<List<dynamic>>('getRecordedNumbers');
    if (res == null) return const [];
    return res.map((e) => e.toString()).toList();
  }

  static Future<bool> deleteRecording(String path) async {
    try {
      return await channel.invokeMethod<bool>('deleteRecording', {
            'path': path,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Archives matching audio recordings into deleted-log storage, then deletes
  /// ONLY the selected call log entries by exact `_ID` without touching audio.
  static Future<CallLogDeleteResult> deleteCallLogEntries(
    List<CallLogEntry> entries,
  ) async {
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
    if (payload.isEmpty) {
      return const CallLogDeleteResult(deletedCount: 0, archivedCount: 0);
    }
    try {
      final res = await channel.invokeMapMethod<String, dynamic>(
        'deleteCallLogs',
        {'entries': payload},
      );
      return CallLogDeleteResult(
        deletedCount: (res?['deletedCount'] as num?)?.toInt() ?? 0,
        archivedCount: (res?['archivedCount'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return const CallLogDeleteResult(deletedCount: 0, archivedCount: 0);
    }
  }

  static Future<ClearDeletedRecordingsOutcome>
  clearDeletedLogRecordings() async {
    try {
      final res = await channel.invokeMapMethod<String, dynamic>(
        'clearDeletedLogRecordings',
      );
      return ClearDeletedRecordingsOutcome(
        deletedCount: (res?['deletedCount'] as num?)?.toInt() ?? 0,
        failedCount: (res?['failedCount'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return const ClearDeletedRecordingsOutcome(
        deletedCount: 0,
        failedCount: 0,
      );
    }
  }

  /// Extracts call-start local epoch ms encoded in `REC_<number>_YYYYMMDD_HHMMSS.m4a`.
  static int parseFilenameTimestampMs(String fileName) {
    final m = _filenameTsRegex.firstMatch(fileName);
    if (m == null) return 0;
    final d = m.group(1)!;
    final t = m.group(2)!;
    final dt = DateTime.tryParse(
      '${d.substring(0, 4)}-${d.substring(4, 6)}-${d.substring(6, 8)} '
      '${t.substring(0, 2)}:${t.substring(2, 4)}:${t.substring(4, 6)}',
    );
    return dt?.millisecondsSinceEpoch ?? 0;
  }

  static String formatDeletedCallLogsMessage(
    AppLocalizations l10n,
    CallLogDeleteResult result,
  ) {
    if (result.archivedCount > 0) {
      return l10n.historyDeletedWithAudioResult(
        result.deletedCount,
        result.archivedCount,
      );
    }
    return l10n.historyDeletedResult(result.deletedCount);
  }

  static String digitsOnly(String? number) =>
      (number ?? '').replaceAll(_nonDigitsRegex, '');

  static bool phoneNumbersMatch(String? a, String? b) {
    final da = digitsOnly(a);
    final db = digitsOnly(b);
    if (da.isEmpty || db.isEmpty) return false;
    if (da == db) return true;
    if (da.length >= 7 && db.length >= 7) {
      if (da.length >= 10 && db.length >= 10) {
        return da.substring(da.length - 10) == db.substring(db.length - 10);
      }
      return da.endsWith(db) || db.endsWith(da);
    }
    return false;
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

  static String formatFileSize(int bytes) {
    if (bytes <= 0) return '';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).round()} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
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

int resolveRecordingTimestampMs({
  required String fileName,
  required int fallbackTimestampMs,
}) {
  final parsed = RecordingLibraryService.parseFilenameTimestampMs(fileName);
  return parsed > 0 ? parsed : fallbackTimestampMs;
}
