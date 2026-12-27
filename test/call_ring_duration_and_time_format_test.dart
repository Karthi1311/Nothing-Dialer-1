import 'package:call_log/call_log.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nothing_dialer/services/call_ring_duration_service.dart';
import 'package:nothing_dialer/services/recents_compute.dart';
import 'package:nothing_dialer/services/time_format_prefs.dart';

void main() {
  setUpAll(() async {
    await initializeDateFormatting('en');
  });

  group('CallRingDurationService', () {
    test('normalizes phone numbers to last 10 digits', () {
      expect(
        CallRingDurationService.normalizeNumberKey('+91 90037-57391'),
        '9003757391',
      );
      expect(CallRingDurationService.normalizeNumberKey('198'), '198');
      expect(CallRingDurationService.normalizeNumberKey(''), '');
    });

    test('matches incoming missed and unanswered outgoing without double-use', () {
      final base = DateTime(2026, 12, 27, 10, 0).millisecondsSinceEpoch;
      final calls = [
        CallLogEntry(
          id: '1',
          number: '+919003757391',
          callType: CallType.missed,
          duration: 0,
          timestamp: base + 10000,
        ),
        CallLogEntry(
          id: '2',
          number: '+919003757391',
          callType: CallType.missed,
          duration: 0,
          timestamp: base + 12000,
        ),
        CallLogEntry(
          id: '3',
          number: '+919003757391',
          callType: CallType.outgoing,
          duration: 0,
          timestamp: base + 20000,
        ),
        CallLogEntry(
          id: '4',
          number: '+919003757391',
          callType: CallType.outgoing,
          duration: 45,
          timestamp: base + 30000,
        ),
        CallLogEntry(
          id: '5',
          number: '+919003757391',
          callType: CallType.incoming,
          duration: 20,
          timestamp: base + 120000,
        ),
      ];
      final rings = [
        const CallRingDurationEntry(
          numKey: '9003757391',
          timestampMs: 0,
          durationSec: 18,
          direction: 'incoming',
        ),
        CallRingDurationEntry(
          numKey: '9003757391',
          timestampMs: base + 10500,
          durationSec: 18,
          direction: 'incoming',
        ),
        CallRingDurationEntry(
          numKey: '9003757391',
          timestampMs: base + 20500,
          durationSec: 21,
          direction: 'outgoing',
        ),
        CallRingDurationEntry(
          numKey: '9003757391',
          timestampMs: base + 30500,
          durationSec: 9,
          direction: 'outgoing',
        ),
        CallRingDurationEntry(
          numKey: '9003757391',
          timestampMs: base + 120500,
          durationSec: 11,
          direction: 'incoming',
        ),
      ];

      final matched = CallRingDurationService.matchRingDurationsToEntries(
        calls,
        rings,
      );
      expect(matched[CallRingDurationService.entryKey(calls[0])], 18);
      expect(matched.containsKey(CallRingDurationService.entryKey(calls[1])), isFalse);
      expect(matched[CallRingDurationService.entryKey(calls[2])], 21);
      expect(matched.containsKey(CallRingDurationService.entryKey(calls[3])), isFalse);
      expect(matched.containsKey(CallRingDurationService.entryKey(calls[4])), isFalse);
    });

    test('formats ring duration labels cleanly', () {
      expect(CallRingDurationService.formatRingDuration(null), isNull);
      expect(CallRingDurationService.formatRingDuration(0), isNull);
      expect(CallRingDurationService.formatRingDuration(18), 'Rang 18s');
      expect(CallRingDurationService.formatRingDuration(60), 'Rang 1m');
      expect(CallRingDurationService.formatRingDuration(75), 'Rang 1m 15s');
    });

    test('rejects invalid ring duration maps', () {
      expect(
        CallRingDurationEntry.fromMap({
          'numKey': '9003757391',
          'timestampMs': 1000,
          'durationSec': 9999,
          'direction': 'incoming',
        }),
        isNull,
      );
      expect(
        CallRingDurationEntry.fromMap({
          'numKey': '9003757391',
          'timestampMs': 1000,
          'durationSec': 12,
          'direction': 'sideways',
        }),
        isNull,
      );
    });
  });

  group('TimeFormatPrefs', () {
    test('resolves system/12h/24h modes safely', () {
      expect(normalizeTimeFormatPref('bogus'), kTimeFormatSystem);
      expect(
        resolveUse24HourFormat(mode: kTimeFormatSystem, systemUse24Hour: true),
        isTrue,
      );
      expect(
        resolveUse24HourFormat(mode: kTimeFormat12h, systemUse24Hour: true),
        isFalse,
      );
      expect(
        resolveUse24HourFormat(mode: kTimeFormat24h, systemUse24Hour: false),
        isTrue,
      );
    });

    test('formats clock times in 12h AM/PM and 24h', () {
      final dt = DateTime(2026, 12, 27, 18, 15);
      expect(buildClockFormat('en', use24Hour: false).format(dt), '6:15 PM');
      expect(buildClockFormat('en', use24Hour: true).format(dt), '18:15');
    });

    test('recentsComputeMain respects use24Hour flag', () {
      final now = DateTime(2026, 12, 27, 20, 0).millisecondsSinceEpoch;
      final twoHoursAgo =
          DateTime(2026, 12, 27, 18, 15).millisecondsSinceEpoch;
      final entries = [
        serializeCallLogEntry(
          CallLogEntry(
            name: 'Amma',
            number: '+919003757391',
            callType: CallType.missed,
            duration: 0,
            timestamp: twoHoursAgo,
          ),
        ),
      ];
      const labels = RecentsTimeLabels(
        today: 'Today',
        yesterday: 'Yesterday',
        justNow: 'Just now',
        localeName: 'en',
        minutesAgoTemplate: '{count}m ago',
        hoursAgoTemplate: '{count}h ago',
      );

      final out12 = recentsComputeMain(
        RecentsComputeArgs(
          allEntries: entries,
          recentsFilter: 'all',
          searchQuery: '',
          frequentMax: 0,
          frequentPeriod: 'week',
          showFavouritesStrip: false,
          showFrequentSection: false,
          nowMs: now,
          timeLabels: labels,
          frequentPeriodLabel: 'This week',
          use24Hour: false,
        ),
      );
      final out24 = recentsComputeMain(
        RecentsComputeArgs(
          allEntries: entries,
          recentsFilter: 'all',
          searchQuery: '',
          frequentMax: 0,
          frequentPeriod: 'week',
          showFavouritesStrip: false,
          showFrequentSection: false,
          nowMs: now,
          timeLabels: labels,
          frequentPeriodLabel: 'This week',
          use24Hour: true,
        ),
      );

      final group12 = out12.flatItems.firstWhere((e) => e['kind'] == 'group');
      final group24 = out24.flatItems.firstWhere((e) => e['kind'] == 'group');
      expect(group12['relativeTime'], '6:15 PM');
      expect(group24['relativeTime'], '18:15');
    });
  });
}
