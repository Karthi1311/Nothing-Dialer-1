import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:call_log/call_log.dart';
import 'package:nothing_dialer/l10n/app_localizations.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../extensions/dialer_text_style.dart';
import '../main.dart' as main_app;
import '../services/app_font_config.dart';
import '../services/call_notes_service.dart';
import '../services/call_reminder_service.dart';
import '../services/call_ring_duration_service.dart';
import '../services/contact_sim_prefs.dart';
import '../services/l10n_format.dart';
import '../services/native_call_log.dart';
import '../services/recording_library_service.dart';
import '../services/sim_icon_colors.dart';
import '../services/time_format_prefs.dart';
import '../widgets/dialer_font_scope.dart';
import '../widgets/inline_call_player.dart';
import '../widgets/sim_badge.dart';
import 'sim_picker_sheet.dart';

/// Shows detailed call history for a single phone number, grouped by date,
/// with summary stats, type filters, call time ranges, SIM badges, and
/// expandable inline playback for calls that have a matching recording.
class CallHistoryScreen extends StatefulWidget {
  final String number;
  final String? contactName;
  final String? contactId;
  final bool initialSelectionMode;

  const CallHistoryScreen({
    super.key,
    required this.number,
    this.contactName,
    this.contactId,
    this.initialSelectionMode = false,
  });

  @override
  State<CallHistoryScreen> createState() => _CallHistoryScreenState();
}

enum _HistoryFilter { all, incoming, outgoing, missed }

class _CallHistoryScreenState extends State<CallHistoryScreen>
    with WidgetsBindingObserver {
  static const _controlChannel = MethodChannel('nothing_dialer/control');

  List<CallLogEntry> _entries = [];
  Map<String, CallRecordingItem> _matchedRecordings = {};
  Map<String, CallNoteEntry> _matchedNotes = {};
  Map<String, int> _ringDurations = {};
  List<CallNoteEntry> _unmatchedNotes = [];
  List<CallReminderItem> _reminders = [];
  List<Map<dynamic, dynamic>> _sims = [];
  ContactSimPref _simPref = ContactSimPref.system;
  String? _expandedEntryKey;
  _HistoryFilter _filter = _HistoryFilter.all;
  bool _loading = true;
  bool _hasAudioPermission = true;
  bool _selectionMode = false;
  bool _deleting = false;
  bool _modifiedCallLogs = false;
  final Set<String> _selectedKeys = <String>{};

  @override
  void initState() {
    super.initState();
    _selectionMode = widget.initialSelectionMode;
    WidgetsBinding.instance.addObserver(this);
    _loadHistory(allowPermissionPrompt: true);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _loadHistory(allowPermissionPrompt: false);
    }
  }

  String _entryKey(CallLogEntry e) =>
      '${e.id ?? ""}_${e.timestamp ?? 0}_${e.callType?.name ?? ""}';

  Map<String, CallRecordingItem> _matchRecordingsToEntries(
    List<CallLogEntry> entries,
    List<CallRecordingItem> recs,
  ) {
    final matched = <String, CallRecordingItem>{};
    for (final rec in recs.where((r) => !r.isDeletedLog)) {
      final recTs = rec.timestampMs;
      if (recTs <= 0) continue;

      CallLogEntry? bestEntry;
      int bestDiff = 1 << 60;
      for (final e in entries) {
        final key = _entryKey(e);
        if (matched.containsKey(key)) continue;
        final start = e.timestamp ?? 0;
        final end = start + ((e.duration ?? 0) * 1000);
        if (recTs >= start - 10000 && recTs <= end + 180000) {
          final diff = (recTs - start).abs();
          if (diff < bestDiff) {
            bestDiff = diff;
            bestEntry = e;
          }
        }
      }
      if (bestEntry != null) {
        matched[_entryKey(bestEntry)] = rec;
      }
    }
    return matched;
  }

  Future<void> _loadHistory({bool allowPermissionPrompt = false}) async {
    try {
      var status = await Permission.phone.status;
      if (!status.isGranted) {
        status = await Permission.phone.request();
      }
      if (!mounted) return;
      if (!status.isGranted) {
        setState(() {
          _entries = [];
          _matchedRecordings = {};
          _loading = false;
        });
        return;
      }

      var hasAudioPerm =
          await RecordingLibraryService.hasAudioLibraryPermission();
      if (!hasAudioPerm && allowPermissionPrompt) {
        final prefs = await SharedPreferences.getInstance();
        if (prefs.getBool('asked_audio_recordings_perm_v1') != true) {
          await prefs.setBool('asked_audio_recordings_perm_v1', true);
          hasAudioPerm =
              await RecordingLibraryService.requestAudioLibraryPermission();
          if (hasAudioPerm) {
            main_app.recordingsRefreshTickNotifier.value++;
          }
        }
      }
      final filtered =
          (await NativeCallLog.query(number: widget.number)).toList()
            ..sort((a, b) => (b.timestamp ?? 0).compareTo(a.timestamp ?? 0));
      if (!mounted) return;

      List<CallRecordingItem> recs = const [];
      try {
        recs = await RecordingLibraryService.fetchRecordings(
          number: widget.number,
        );
      } catch (_) {}

      final matched = _matchRecordingsToEntries(filtered, recs);
      final notes = await CallNotesService.getForNumber(widget.number);
      final matchedNotes = _matchNotesToEntries(filtered, notes);
      final matchedKeys = matchedNotes.values.map((n) => n.key).toSet();
      final unmatchedNotes = [
        for (final n in notes)
          if (!matchedKeys.contains(n.key)) n,
      ];
      final reminders = await CallReminderService.listForNumber(widget.number);
      final ringEntries = await CallRingDurationService.getForNumber(
        widget.number,
      );
      final ringDurations = CallRingDurationService.matchRingDurationsToEntries(
        filtered,
        ringEntries,
      );
      final simPref = await ContactSimPrefs.load(
        contactId: widget.contactId,
        number: widget.number,
      );
      List<Map<dynamic, dynamic>> sims = const [];
      try {
        final rawSims = await _controlChannel.invokeMethod<List<dynamic>>(
          'getSimCards',
        );
        if (rawSims != null) {
          sims = [for (final s in rawSims) if (s is Map) s];
        }
      } catch (_) {}

      if (mounted) {
        final validKeys = filtered.map(_entryKey).toSet();
        setState(() {
          _entries = filtered;
          _matchedRecordings = matched;
          _matchedNotes = matchedNotes;
          _ringDurations = ringDurations;
          _unmatchedNotes = unmatchedNotes;
          _reminders = reminders;
          _simPref = simPref;
          _sims = sims;
          _hasAudioPermission = hasAudioPerm;
          _selectedKeys.removeWhere((k) => !validKeys.contains(k));
          if (_expandedEntryKey != null &&
              !_matchedRecordings.containsKey(_expandedEntryKey)) {
            _expandedEntryKey = null;
          }
          _loading = false;
        });
      }
    } catch (e) {
      debugPrint('CallHistoryScreen: _loadHistory failed: $e');
      if (mounted) {
        setState(() {
          _entries = [];
          _matchedRecordings = {};
          _loading = false;
        });
      }
    }
  }

  Future<void> _requestAudioPermission() async {
    final granted =
        await RecordingLibraryService.requestAudioPermissionOrOpenSettings();
    if (!mounted) return;
    if (granted) {
      main_app.recordingsRefreshTickNotifier.value++;
      await _loadHistory();
    }
  }

  static bool _matchesFilter(CallLogEntry e, _HistoryFilter filter) {
    switch (filter) {
      case _HistoryFilter.all:
        return true;
      case _HistoryFilter.incoming:
        return e.callType == CallType.incoming ||
            e.callType == CallType.wifiIncoming;
      case _HistoryFilter.outgoing:
        return e.callType == CallType.outgoing ||
            e.callType == CallType.wifiOutgoing;
      case _HistoryFilter.missed:
        return e.callType == CallType.missed ||
            e.callType == CallType.rejected;
    }
  }

  Map<String, CallNoteEntry> _matchNotesToEntries(
    List<CallLogEntry> entries,
    List<CallNoteEntry> notes,
  ) {
    final matched = <String, CallNoteEntry>{};
    for (final note in notes) {
      if (note.key.startsWith('id:')) {
        final id = note.key.substring(3);
        for (final e in entries) {
          if (e.id == id) {
            matched[_entryKey(e)] = note;
            break;
          }
        }
        continue;
      }
      final noteTs = note.timestampMs;
      if (noteTs <= 0) continue;
      CallLogEntry? best;
      int bestDiff = 1 << 60;
      for (final e in entries) {
        final key = _entryKey(e);
        if (matched.containsKey(key)) continue;
        final start = e.timestamp ?? 0;
        final diff = (noteTs - start).abs();
        if (diff <= 600000 && diff < bestDiff) {
          bestDiff = diff;
          best = e;
        }
      }
      if (best != null) matched[_entryKey(best)] = note;
    }
    return matched;
  }

  String _defaultSimPillLabel(AppLocalizations l10n) {
    if (_simPref.mode == 'ask') return l10n.historyDefaultSimAsk;
    if (_simPref.mode == 'fixed' && _simPref.simIndex != null) {
      final idx = _simPref.simIndex!;
      if (idx >= 0 && idx < _sims.length) {
        final rawLabel = (_sims[idx]['label'] as String?)?.trim();
        if (rawLabel != null && rawLabel.isNotEmpty) return rawLabel;
      }
      return l10n.simSlot(idx + 1);
    }
    return l10n.historyDefaultSimGlobal;
  }

  Future<void> _pickDefaultSim() async {
    final l10n = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final choice = await showModalBottomSheet<({String mode, int? index})>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 12),
            decoration: BoxDecoration(
              color: Theme.of(ctx).colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(24),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                  child: Text(
                    l10n.historyDefaultSimPickerTitle,
                    style: TextStyle(
                      color: cs.onSurface,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                ListTile(
                  leading: Icon(Icons.settings_rounded, color: cs.onSurfaceVariant),
                  title: Text(l10n.historyDefaultSimGlobal),
                  trailing: _simPref.mode == 'system'
                      ? Icon(Icons.check_rounded, color: cs.primary)
                      : null,
                  onTap: () => Navigator.pop(ctx, (mode: 'system', index: null)),
                ),
                ListTile(
                  leading: Icon(Icons.help_outline_rounded, color: cs.onSurfaceVariant),
                  title: Text(l10n.historyDefaultSimAsk),
                  trailing: _simPref.mode == 'ask'
                      ? Icon(Icons.check_rounded, color: cs.primary)
                      : null,
                  onTap: () => Navigator.pop(ctx, (mode: 'ask', index: null)),
                ),
                for (int i = 0; i < _sims.length; i++)
                  ListTile(
                    leading: Icon(Icons.sim_card_outlined, color: cs.primary),
                    title: Text(
                      (_sims[i]['label'] as String?)?.trim().isNotEmpty == true
                          ? (_sims[i]['label'] as String).trim()
                          : l10n.simSlot(i + 1),
                    ),
                    trailing: _simPref.mode == 'fixed' && _simPref.simIndex == i
                        ? Icon(Icons.check_rounded, color: cs.primary)
                        : null,
                    onTap: () => Navigator.pop(ctx, (mode: 'fixed', index: i)),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (choice == null || !mounted) return;
    await ContactSimPrefs.save(
      contactId: widget.contactId,
      numbers: [widget.number],
      mode: choice.mode,
      simIndex: choice.index,
    );
    setState(() {
      _simPref = ContactSimPref(mode: choice.mode, simIndex: choice.index);
    });
  }

  Future<void> _placeCallFromHistory() async {
    final simIndex = await showSimPicker(
      context,
      number: widget.number,
      contactId: widget.contactId,
    );
    if (simIndex == null || !mounted) return;
    try {
      await _controlChannel.invokeMethod('placeCallWithSim', {
        'number': widget.number,
        'simIndex': simIndex,
      });
    } catch (_) {}
  }

  Future<void> _openSmsFromHistory() async {
    try {
      await _controlChannel.invokeMethod('openSmsApp', {
        'number': widget.number,
      });
    } catch (_) {}
  }

  Future<void> _openReminderSheet() async {
    final l10n = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final noteCtrl = TextEditingController();
    final now = DateTime.now();
    final tonight = DateTime(now.year, now.month, now.day, 20, 0).isAfter(now)
        ? DateTime(now.year, now.month, now.day, 20, 0)
        : DateTime(now.year, now.month, now.day + 1, 9, 0);

    final picked = await showModalBottomSheet<DateTime>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            child: Container(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
              decoration: BoxDecoration(
                color: Theme.of(ctx).colorScheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(26),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.historyRemindTitle,
                    style: TextStyle(
                      color: cs.onSurface,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: _ReminderQuickChip(
                          label: '2 min',
                          onTap: () => Navigator.pop(
                            ctx,
                            DateTime.now().add(const Duration(minutes: 2)),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _ReminderQuickChip(
                          label: '5 min',
                          onTap: () => Navigator.pop(
                            ctx,
                            DateTime.now().add(const Duration(minutes: 5)),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _ReminderQuickChip(
                          label: '15 min',
                          onTap: () => Navigator.pop(
                            ctx,
                            DateTime.now().add(const Duration(minutes: 15)),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: _ReminderQuickChip(
                          label: l10n.historyRemind30Min,
                          onTap: () => Navigator.pop(
                            ctx,
                            DateTime.now().add(const Duration(minutes: 30)),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _ReminderQuickChip(
                          label: l10n.historyRemind1Hr,
                          onTap: () => Navigator.pop(
                            ctx,
                            DateTime.now().add(const Duration(hours: 1)),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _ReminderQuickChip(
                          label: l10n.historyRemindTonight,
                          onTap: () => Navigator.pop(ctx, tonight),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: _ReminderQuickChip(
                          icon: Icons.timer_outlined,
                          label: 'Custom mins',
                          onTap: () async {
                            final minsCtrl = TextEditingController();
                            final mins = await showDialog<int>(
                              context: ctx,
                              builder: (dCtx) => AlertDialog(
                                title: const Text('Remind in minutes'),
                                content: TextField(
                                  controller: minsCtrl,
                                  autofocus: true,
                                  keyboardType: TextInputType.number,
                                  inputFormatters: [
                                    FilteringTextInputFormatter.digitsOnly,
                                  ],
                                  decoration: const InputDecoration(
                                    hintText: 'e.g. 2, 5, 10, 45',
                                    suffixText: 'min',
                                    border: OutlineInputBorder(),
                                  ),
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(dCtx),
                                    child: Text(l10n.cancel),
                                  ),
                                  FilledButton(
                                    onPressed: () {
                                      final v =
                                          int.tryParse(minsCtrl.text.trim());
                                      if (v != null && v > 0 && v <= 10080) {
                                        Navigator.pop(dCtx, v);
                                      }
                                    },
                                    child: Text(l10n.save),
                                  ),
                                ],
                              ),
                            );
                            minsCtrl.dispose();
                            if (mins != null && ctx.mounted) {
                              Navigator.pop(
                                ctx,
                                DateTime.now().add(Duration(minutes: mins)),
                              );
                            }
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _ReminderQuickChip(
                          icon: Icons.schedule_rounded,
                          label: l10n.historyRemindCustom,
                          onTap: () async {
                            final d = await showDatePicker(
                              context: ctx,
                              firstDate: now,
                              lastDate: now.add(const Duration(days: 365)),
                              initialDate: now,
                            );
                            if (d == null || !ctx.mounted) return;
                            final t = await showTimePicker(
                              context: ctx,
                              initialTime: TimeOfDay.fromDateTime(
                                now.add(const Duration(minutes: 5)),
                              ),
                            );
                            if (t == null || !ctx.mounted) return;
                            final dt = DateTime(
                              d.year,
                              d.month,
                              d.day,
                              t.hour,
                              t.minute,
                            );
                            Navigator.pop(ctx, dt);
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: noteCtrl,
                    decoration: InputDecoration(
                      hintText: l10n.historyNoteHint,
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final noteText = noteCtrl.text.trim();
    noteCtrl.dispose();
    if (picked == null || !mounted) return;
    if (!picked.isAfter(DateTime.now())) return;

    await Permission.notification.request();
    final created = await CallReminderService.schedule(
      number: widget.number,
      contactName: widget.contactName,
      triggerAt: picked,
      note: noteText.isEmpty ? null : noteText,
    );
    if (!mounted) return;
    if (created != null) {
      final use24Hour = resolveUse24HourFormat(
        mode: main_app.timeFormatModeNotifier.value,
        systemUse24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
      );
      final fmt = buildDateTimeFormat(
        Localizations.localeOf(context).toString(),
        use24Hour: use24Hour,
        includeYear: false,
      ).format(picked);
      setState(() => _reminders = [..._reminders, created]);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.historyRemindScheduled(fmt))),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not schedule reminder')),
      );
    }
  }

  Future<void> _editNoteForEntry(CallLogEntry entry) async {
    final l10n = AppLocalizations.of(context);
    final key = _entryKey(entry);
    final existing = _matchedNotes[key];
    final ctrl = TextEditingController(text: existing?.text ?? '');
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(existing != null ? l10n.historyEditNote : l10n.historyAddNote),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLines: 3,
          decoration: InputDecoration(
            hintText: l10n.historyNoteHint,
            border: const OutlineInputBorder(),
          ),
        ),
        actions: [
          if (existing != null)
            TextButton(
              onPressed: () => Navigator.pop(ctx, '__DELETE__'),
              child: Text(
                l10n.delete,
                style: const TextStyle(color: Color(0xFFFF453A)),
              ),
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: Text(l10n.save),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (result == null || !mounted) return;

    if (result == '__DELETE__' || result.isEmpty) {
      if (existing != null) {
        await CallNotesService.delete(existing.key);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(l10n.historyNoteDeleted)),
          );
          await _loadHistory();
        }
      }
      return;
    }

    final ok = await CallNotesService.save(
      number: widget.number,
      timestampMs: entry.timestamp ?? DateTime.now().millisecondsSinceEpoch,
      callLogId: entry.id,
      text: result,
    );
    if (ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.historyNoteSaved)),
      );
      await _loadHistory();
    }
  }

  Future<void> _editStandaloneNote(CallNoteEntry note) async {
    final l10n = AppLocalizations.of(context);
    final ctrl = TextEditingController(text: note.text);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.historyEditNote),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLines: 4,
          decoration: InputDecoration(
            hintText: l10n.historyNoteHint,
            border: const OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, '__DELETE__'),
            child: Text(
              l10n.delete,
              style: const TextStyle(color: Color(0xFFFF453A)),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: Text(l10n.save),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (result == null || !mounted) return;

    if (result == '__DELETE__' || result.isEmpty) {
      await CallNotesService.delete(note.key);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.historyNoteDeleted)),
        );
        await _loadHistory();
      }
      return;
    }

    final callLogId = note.key.startsWith('id:') ? note.key.substring(3) : null;
    final ok = await CallNotesService.save(
      number: note.number,
      timestampMs: note.timestampMs,
      callLogId: callLogId,
      text: result,
    );
    if (ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.historyNoteSaved)),
      );
      await _loadHistory();
    }
  }

  Widget _buildQuickActionsRow(AppLocalizations l10n, ColorScheme cs) {
    final locale = Localizations.localeOf(context).toString();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: _HistoryActionPill(
                  icon: Icons.call_outlined,
                  label: l10n.historyActionCall,
                  onTap: _placeCallFromHistory,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _HistoryActionPill(
                  icon: Icons.notifications_active_outlined,
                  label: l10n.historyActionRemind,
                  filled: true,
                  onTap: _openReminderSheet,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _HistoryActionPill(
                  icon: Icons.chat_bubble_outline_rounded,
                  label: l10n.historyActionMessage,
                  onTap: _openSmsFromHistory,
                ),
              ),
            ],
          ),
          if (_sims.length > 1 || _simPref.mode != 'system') ...[
            const SizedBox(height: 8),
            ActionChip(
              avatar: Icon(Icons.sim_card_outlined, size: 16, color: cs.primary),
              label: Text(l10n.historyDefaultSimLabel(_defaultSimPillLabel(l10n))),
              onPressed: _pickDefaultSim,
              visualDensity: VisualDensity.compact,
            ),
          ],
          for (final r in _reminders) ...[
            const SizedBox(height: 6),
            InputChip(
              avatar: Icon(Icons.alarm_rounded, size: 16, color: cs.primary),
              label: Text(
                l10n.historyReminderUpcoming(
                  buildDateTimeFormat(
                    locale,
                    use24Hour: resolveUse24HourFormat(
                      mode: main_app.timeFormatModeNotifier.value,
                      systemUse24Hour: MediaQuery.alwaysUse24HourFormatOf(
                        context,
                      ),
                    ),
                    includeYear: false,
                  ).format(DateTime.fromMillisecondsSinceEpoch(r.triggerAtMs)),
                ),
              ),
              onDeleted: () async {
                await CallReminderService.cancel(r.id);
                if (mounted) {
                  setState(() => _reminders = _reminders.where((x) => x.id != r.id).toList());
                }
              },
              visualDensity: VisualDensity.compact,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSummaryCard(AppLocalizations l10n, ColorScheme cs) {
    final totalCalls = _entries.length;
    final totalSeconds = _entries.fold<int>(
      0,
      (sum, e) => sum + (e.duration ?? 0),
    );
    final inCount = _entries
        .where((e) => _matchesFilter(e, _HistoryFilter.incoming))
        .length;
    final outCount = _entries
        .where((e) => _matchesFilter(e, _HistoryFilter.outgoing))
        .length;
    final missedCount = _entries
        .where((e) => _matchesFilter(e, _HistoryFilter.missed))
        .length;

    final talkLabel = RecordingLibraryService.formatDurationLabel(
      l10n,
      totalSeconds,
    );

    final chips = <(_HistoryFilter, String, int)>[
      (_HistoryFilter.all, l10n.filterAll, totalCalls),
      (_HistoryFilter.incoming, l10n.callTypeIncoming, inCount),
      (_HistoryFilter.outgoing, l10n.callTypeOutgoing, outCount),
      (_HistoryFilter.missed, l10n.filterMissed, missedCount),
    ];

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                l10n.historyTotalCalls(totalCalls),
                style: context.dialerTextStyle(
                  DialerFontRole.primary,
                  TextStyle(
                    color: cs.onSurface,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.historyTotalTalkTime(talkLabel),
                  textAlign: TextAlign.end,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.dialerTextStyle(
                    DialerFontRole.secondary,
                    TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final (filterValue, label, count) in chips)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text('$label ($count)'),
                      selected: _filter == filterValue,
                      onSelected: (_) {
                        setState(() {
                          _filter = filterValue;
                          _expandedEntryKey = null;
                        });
                      },
                      visualDensity: VisualDensity.compact,
                      showCheckmark: false,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  List<CallLogEntry> _visibleEntries() =>
      _entries.where((e) => _matchesFilter(e, _filter)).toList();

  void _enterSelectionMode([String? initialKey]) {
    setState(() {
      _selectionMode = true;
      _expandedEntryKey = null;
      if (initialKey != null) {
        _selectedKeys.add(initialKey);
      }
    });
  }

  void _exitSelectionMode() {
    setState(() {
      _selectionMode = false;
      _selectedKeys.clear();
    });
  }

  void _toggleSelectAllVisible(List<CallLogEntry> visible) {
    final visibleKeys = visible.map(_entryKey).toList();
    final allSelected =
        visibleKeys.isNotEmpty && visibleKeys.every(_selectedKeys.contains);
    setState(() {
      if (allSelected) {
        _selectedKeys.removeAll(visibleKeys);
      } else {
        _selectedKeys.addAll(visibleKeys);
      }
    });
  }

  Future<void> _confirmAndDeleteSelected() async {
    final toDelete =
        _entries.where((e) => _selectedKeys.contains(_entryKey(e))).toList();
    if (toDelete.isEmpty || _deleting) return;

    final l10n = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: cs.surfaceContainerHighest,
        title: Text(
          l10n.historyDeleteSelectedConfirmTitle(toDelete.length),
          style: TextStyle(color: cs.onSurface),
        ),
        content: Text(
          l10n.historyDeleteSelectedConfirmBody,
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              l10n.delete,
              style: const TextStyle(color: Color(0xFFFF453A)),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _deleting = true);
    final result = await RecordingLibraryService.deleteCallLogEntries(toDelete);
    if (!mounted) return;

    setState(() {
      _deleting = false;
      _selectionMode = false;
      _selectedKeys.clear();
      if (result.deletedCount > 0) {
        _modifiedCallLogs = true;
      }
    });

    if (result.deletedCount > 0) {
      if (result.archivedCount > 0) {
        main_app.recordingsRefreshTickNotifier.value++;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            RecordingLibraryService.formatDeletedCallLogsMessage(l10n, result),
          ),
          backgroundColor: cs.surfaceContainerHighest,
        ),
      );
      await _loadHistory();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final title = widget.contactName ?? widget.number;
    final visible = _visibleEntries();
    final allVisibleSelected =
        visible.isNotEmpty &&
        visible.every((e) => _selectedKeys.contains(_entryKey(e)));

    return DialerFontScope(
      surface: DialerFontSurface.callHistory,
      child: PopScope(
        canPop: !_selectionMode,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          if (_selectionMode) {
            _exitSelectionMode();
          }
        },
        child: Scaffold(
          backgroundColor: Theme.of(context).scaffoldBackgroundColor,
          appBar: AppBar(
            backgroundColor: Theme.of(context).scaffoldBackgroundColor,
            elevation: 0,
            leading: IconButton(
              icon: Icon(
                _selectionMode ? Icons.close_rounded : Icons.arrow_back,
                color: cs.onSurface,
              ),
              onPressed: () {
                if (_selectionMode) {
                  _exitSelectionMode();
                } else {
                  Navigator.pop(context, _modifiedCallLogs);
                }
              },
            ),
            title: _selectionMode
                ? Text(
                    l10n.historySelectedCount(_selectedKeys.length),
                    style: context.dialerTextStyle(
                      DialerFontRole.pageTitle,
                      TextStyle(
                        color: cs.onSurface,
                        fontSize: 18,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: context.dialerTextStyle(
                          DialerFontRole.pageTitle,
                          TextStyle(
                            color: cs.onSurface,
                            fontSize: 18,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      if (widget.contactName != null)
                        Text(
                          widget.number,
                          style: context.dialerTextStyle(
                            DialerFontRole.secondary,
                            TextStyle(
                              color: cs.onSurfaceVariant,
                              fontSize: 13,
                            ),
                          ),
                        ),
                    ],
                  ),
            actions: [
              if (!_loading && _entries.isNotEmpty && !_selectionMode)
                IconButton(
                  tooltip: l10n.historySelectCalls,
                  icon: Icon(Icons.checklist_rounded, color: cs.onSurface),
                  onPressed: () => _enterSelectionMode(),
                ),
              if (_selectionMode && visible.isNotEmpty)
                IconButton(
                  tooltip: allVisibleSelected
                      ? l10n.historyDeselectAll
                      : l10n.historySelectAll,
                  icon: Icon(
                    allVisibleSelected
                        ? Icons.deselect_rounded
                        : Icons.select_all_rounded,
                    color: cs.onSurface,
                  ),
                  onPressed: () => _toggleSelectAllVisible(visible),
                ),
              if (_selectionMode)
                IconButton(
                  tooltip: l10n.delete,
                  icon: Icon(
                    Icons.delete_outline_rounded,
                    color: _selectedKeys.isEmpty
                        ? cs.onSurfaceVariant.withValues(alpha: 0.4)
                        : const Color(0xFFFF453A),
                  ),
                  onPressed: _selectedKeys.isEmpty || _deleting
                      ? null
                      : _confirmAndDeleteSelected,
                ),
            ],
          ),
          body: _loading
              ? Center(
                  child: CircularProgressIndicator(
                    color: cs.onSurface,
                    strokeWidth: 1.5,
                  ),
                )
              : _entries.isEmpty && _unmatchedNotes.isEmpty
              ? Center(
                  child: Text(
                    l10n.noCallHistoryFound,
                    style: context.dialerTextStyle(
                      DialerFontRole.secondary,
                      TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                )
              : _buildHistoryBody(l10n),
        ),
      ),
    );
  }

  Widget _buildHistoryBody(AppLocalizations l10n) {
    final cs = Theme.of(context).colorScheme;
    final visible = _entries
        .where((e) => _matchesFilter(e, _filter))
        .toList();
    final dateMap = RecordingLibraryService.groupByDateLabel<CallLogEntry>(
      items: visible,
      timestampMsOf: (e) => e.timestamp ?? 0,
      l10n: l10n,
      locale: Localizations.localeOf(context).toString(),
    );
    final sections = dateMap.keys.toList();
    final locale = Localizations.localeOf(context).toString();

    return ListView(
      padding: const EdgeInsets.only(top: 4, bottom: 24),
      children: [
        _buildQuickActionsRow(l10n, cs),
        _buildSummaryCard(l10n, cs),
        if (_unmatchedNotes.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'SAVED NOTES',
                  style: context.dialerTextStyle(
                    DialerFontRole.sectionHeader,
                    TextStyle(
                      color: cs.onSurfaceVariant,
                      fontSize: 12,
                      letterSpacing: 1.0,
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                for (final note in _unmatchedNotes)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Material(
                      color: cs.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(12),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => _editStandaloneNote(note),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.edit_note_rounded,
                                size: 18,
                                color: cs.primary,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      note.text,
                                      style: context.dialerTextStyle(
                                        DialerFontRole.primary,
                                        TextStyle(
                                          color: cs.onSurface,
                                          fontSize: 13.5,
                                        ),
                                      ),
                                    ),
                                    if (note.timestampMs > 0)
                                      Text(
                                        buildDateTimeFormat(
                                          locale,
                                          use24Hour: resolveUse24HourFormat(
                                            mode: main_app
                                                .timeFormatModeNotifier
                                                .value,
                                            systemUse24Hour: MediaQuery
                                                .alwaysUse24HourFormatOf(
                                                  context,
                                                ),
                                          ),
                                        ).format(
                                          DateTime.fromMillisecondsSinceEpoch(
                                            note.timestampMs,
                                          ),
                                        ),
                                        style: context.dialerTextStyle(
                                          DialerFontRole.secondary,
                                          TextStyle(
                                            color: cs.onSurfaceVariant,
                                            fontSize: 11.5,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        if (!_loading && !_hasAudioPermission)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Material(
              color: cs.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(14),
              child: ListTile(
                dense: true,
                leading: Icon(Icons.folder_open_rounded, color: cs.primary),
                title: Text(l10n.recordingsAudioPermissionTitle),
                subtitle: Text(l10n.recordingsAudioPermissionSubtitle),
                trailing: TextButton(
                  onPressed: _requestAudioPermission,
                  child: Text(l10n.recordingsAllowAccess),
                ),
              ),
            ),
          ),
        if (visible.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 36),
            child: Center(
              child: Text(
                l10n.historyNoFilteredCalls,
                style: context.dialerTextStyle(
                  DialerFontRole.secondary,
                  TextStyle(color: cs.onSurfaceVariant),
                ),
              ),
            ),
          )
        else
          for (final section in sections) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
              child: Text(
                section,
                style: context.dialerTextStyle(
                  DialerFontRole.sectionHeader,
                  TextStyle(
                    color: cs.onSurfaceVariant,
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    letterSpacing: 0.6,
                  ),
                ),
              ),
            ),
            for (final entry in dateMap[section]!)
              _buildCallRow(l10n, entry, locale),
          ],
      ],
    );
  }

  Widget _buildCallRow(
    AppLocalizations l10n,
    CallLogEntry entry,
    String locale,
  ) {
    final cs = Theme.of(context).colorScheme;
    final startMs = entry.timestamp ?? 0;
    final durationSec = entry.duration ?? 0;
    final use24Hour = resolveUse24HourFormat(
      mode: main_app.timeFormatModeNotifier.value,
      systemUse24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    final timeFmt = buildClockFormat(locale, use24Hour: use24Hour);
    final startDt = DateTime.fromMillisecondsSinceEpoch(startMs);
    final startStr = timeFmt.format(startDt);
    final endStr = durationSec > 0
        ? timeFmt.format(
            DateTime.fromMillisecondsSinceEpoch(startMs + (durationSec * 1000)),
          )
        : null;
    final timeWindow = endStr != null && endStr != startStr
        ? '$startStr – $endStr'
        : startStr;

    final color = callTypeVisualColor(
      entry.callType,
      defaultColor: cs.onSurfaceVariant,
      outgoingColor: const Color(0xFF0A84FF),
    );
    final icon = callTypeIconData(entry.callType);
    final typeName = callTypeLabel(l10n, entry.callType);
    final outcome = callOutcomeDetailLabel(
      l10n,
      entry,
      (sec) => RecordingLibraryService.formatDurationLabel(l10n, sec),
    );
    final simName = entry.simDisplayName?.trim() ?? '';
    final isWifi = isWifiCallType(entry.callType);
    final key = _entryKey(entry);
    final ringLabel = CallRingDurationService.formatRingDuration(
      _ringDurations[key],
    );
    final subtitleParts = <String>[
      timeWindow,
      if (durationSec > 0 || outcome != typeName) outcome,
      if (ringLabel != null) ringLabel,
      if (isWifi) l10n.historyWifiCall,
    ];

    final rec = _matchedRecordings[key];
    final note = _matchedNotes[key];
    final isSelected = _selectedKeys.contains(key);
    final isExpanded = !_selectionMode && rec != null && _expandedEntryKey == key;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onLongPress: _selectionMode ? null : () => _enterSelectionMode(key),
          onTap: _selectionMode
              ? () {
                  setState(() {
                    if (isSelected) {
                      _selectedKeys.remove(key);
                    } else {
                      _selectedKeys.add(key);
                    }
                  });
                }
              : (rec == null
                    ? null
                    : () {
                        setState(() {
                          _expandedEntryKey = isExpanded ? null : key;
                        });
                      }),
          child: Container(
            color: _selectionMode && isSelected
                ? cs.primaryContainer.withValues(alpha: 0.25)
                : null,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: [
                if (_selectionMode) ...[
                  Checkbox(
                    value: isSelected,
                    onChanged: (_) {
                      setState(() {
                        if (isSelected) {
                          _selectedKeys.remove(key);
                        } else {
                          _selectedKeys.add(key);
                        }
                      });
                    },
                    visualDensity: VisualDensity.compact,
                  ),
                  const SizedBox(width: 4),
                ],
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.14),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(icon, color: color, size: 20),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        typeName,
                        style: context.dialerTextStyle(
                          DialerFontRole.primary,
                          TextStyle(
                            color: cs.onSurface,
                            fontSize: 15,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitleParts.join(' · '),
                        style: context.dialerTextStyle(
                          DialerFontRole.secondary,
                          TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ),
                if (simName.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  ValueListenableBuilder<SimIconColorsState>(
                    valueListenable: main_app.simIconColorsNotifier,
                    builder: (context, simColors, _) {
                      final style = simColors.resolve(
                        displayName: simName,
                        brightness: Theme.of(context).brightness,
                        themeOutline: cs.onSurfaceVariant,
                      );
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          SimBadge(letter: simName[0], style: style),
                          const SizedBox(height: 2),
                          Text(
                            simName,
                            style: context.dialerTextStyle(
                              DialerFontRole.secondary,
                              TextStyle(
                                color: cs.onSurfaceVariant,
                                fontSize: 10,
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ],
                if (!_selectionMode) ...[
                  IconButton(
                    tooltip: note != null ? l10n.historyEditNote : l10n.historyAddNote,
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                    padding: EdgeInsets.zero,
                    icon: Icon(
                      note != null
                          ? Icons.sticky_note_2_rounded
                          : Icons.edit_note_rounded,
                      size: 19,
                      color: note != null ? cs.primary : cs.onSurfaceVariant,
                    ),
                    onPressed: () => _editNoteForEntry(entry),
                  ),
                ],
                if (!_selectionMode) ...[
                  const SizedBox(width: 2),
                  SizedBox(
                    width: 22,
                    child: rec != null
                        ? Icon(
                            isExpanded
                                ? Icons.expand_less_rounded
                                : Icons.expand_more_rounded,
                            size: 20,
                            color: cs.onSurfaceVariant,
                          )
                        : null,
                  ),
                ],
              ],
            ),
          ),
        ),
        if (!_selectionMode && note != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(68, 0, 16, 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => _editNoteForEntry(entry),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: cs.primaryContainer.withValues(alpha: 0.35),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: cs.primary.withValues(alpha: 0.25),
                    ),
                  ),
                  child: Text(
                    l10n.historyNoteChip(note.text),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: context.dialerTextStyle(
                      DialerFontRole.secondary,
                      TextStyle(color: cs.onSurface, fontSize: 12),
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (isExpanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: InlineCallPlayer(
              key: ValueKey(rec.filePath),
              recordingPath: rec.filePath,
              onDelete: () async {
                final deleted = await RecordingLibraryService.deleteRecording(
                  rec.filePath,
                );
                if (!mounted) return;
                if (deleted) {
                  main_app.recordingsRefreshTickNotifier.value++;
                  _loadHistory();
                } else {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(l10n.recordingsDeleteFailed)),
                  );
                }
              },
            ),
          ),
      ],
    );
  }
}

class _HistoryActionPill extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool filled;
  final VoidCallback onTap;

  const _HistoryActionPill({
    required this.icon,
    required this.label,
    this.filled = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bg = filled ? cs.secondaryContainer : Colors.transparent;
    final fg = filled ? cs.onSecondaryContainer : cs.onSurface;
    final border = filled
        ? Border.all(color: cs.primary.withValues(alpha: 0.18))
        : Border.all(color: cs.outline.withValues(alpha: 0.55));
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(24),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(24),
        child: Container(
          height: 42,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            border: border,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 16, color: fg),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: fg,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ReminderQuickChip extends StatelessWidget {
  final IconData? icon;
  final String label;
  final VoidCallback onTap;

  const _ReminderQuickChip({
    this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          height: 42,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            border: Border.all(color: cs.outline.withValues(alpha: 0.45)),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 16, color: cs.onSurface),
                const SizedBox(width: 6),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: cs.onSurface,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
