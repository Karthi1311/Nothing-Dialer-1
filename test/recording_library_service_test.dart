import 'package:flutter_test/flutter_test.dart';
import 'package:nothing_dialer/services/recording_library_service.dart';

void main() {
  test('parseFilenameTimestampMs extracts local call start timestamp', () {
    final ts = RecordingLibraryService.parseFilenameTimestampMs(
      'REC_+919976935736_20261214_122614.m4a',
    );
    expect(ts, DateTime(2026, 12, 14, 12, 26, 14).millisecondsSinceEpoch);
  });

  test('resolveRecordingTimestampMs falls back when filename has no stamp', () {
    final ts = resolveRecordingTimestampMs(
      fileName: 'opaque_recording_id.m4a',
      fallbackTimestampMs: 1700000000000,
    );
    expect(ts, 1700000000000);
  });

  test('phoneNumbersMatch handles formatting and country-code prefixes', () {
    expect(
      RecordingLibraryService.phoneNumbersMatch(
        '+91 99769 35736',
        '9976935736',
      ),
      isTrue,
    );
    expect(
      RecordingLibraryService.phoneNumbersMatch('09843216937', '+919843216937'),
      isTrue,
    );
    expect(
      RecordingLibraryService.phoneNumbersMatch('9976935736', '8888888888'),
      isFalse,
    );
    expect(
      RecordingLibraryService.phoneNumbersMatch('198', '198'),
      isTrue,
    );
    expect(
      RecordingLibraryService.phoneNumbersMatch('198', '199'),
      isFalse,
    );
  });

  test('CallRecordingItem.fromMap resolves duration and filename timestamp', () {
    final item = CallRecordingItem.fromMap({
      'fileName': 'REC_9003757391_20261127_162619.m4a',
      'filePath': 'content://media/external/audio/media/5201',
      'number': '9003757391',
      'timestamp': 123456,
      'fileSize': 443800,
      'durationMs': 42000,
    });
    expect(
      item.timestampMs,
      DateTime(2026, 11, 27, 16, 26, 19).millisecondsSinceEpoch,
    );
    expect(item.durationMs, 42000);
    expect(RecordingLibraryService.formatFileSize(item.fileSizeBytes), '433 KB');
  });
}
