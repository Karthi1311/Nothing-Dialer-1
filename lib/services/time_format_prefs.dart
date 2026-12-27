import 'package:intl/intl.dart';

const kTimeFormatPrefKey = 'time_format_mode';
const kTimeFormatSystem = 'system';
const kTimeFormat12h = '12h';
const kTimeFormat24h = '24h';

String normalizeTimeFormatPref(String? raw) {
  switch (raw) {
    case kTimeFormat12h:
      return kTimeFormat12h;
    case kTimeFormat24h:
      return kTimeFormat24h;
    case kTimeFormatSystem:
    default:
      return kTimeFormatSystem;
  }
}

bool resolveUse24HourFormat({
  required String mode,
  required bool systemUse24Hour,
}) {
  switch (mode) {
    case kTimeFormat12h:
      return false;
    case kTimeFormat24h:
      return true;
    case kTimeFormatSystem:
    default:
      return systemUse24Hour;
  }
}

String timeFormatModeLabel(String mode) {
  switch (mode) {
    case kTimeFormat12h:
      return '12-hour (AM/PM)';
    case kTimeFormat24h:
      return '24-hour';
    case kTimeFormatSystem:
    default:
      return 'System default';
  }
}

DateFormat buildClockFormat(String localeName, {required bool use24Hour}) =>
    use24Hour
        ? DateFormat('HH:mm', localeName)
        : DateFormat('h:mm a', localeName);

DateFormat buildDateTimeFormat(
  String localeName, {
  required bool use24Hour,
  bool includeYear = true,
}) {
  final base = includeYear
      ? DateFormat.yMMMd(localeName)
      : DateFormat.MMMd(localeName);
  return base.addPattern(use24Hour ? 'HH:mm' : 'h:mm a');
}
