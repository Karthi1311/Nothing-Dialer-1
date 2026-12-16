import 'package:flutter/material.dart';
import 'package:call_log/call_log.dart';
import 'package:intl/intl.dart';
import 'package:nothing_dialer/l10n/app_localizations.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../extensions/dialer_text_style.dart';
import '../main.dart' as main_app;
import '../services/app_font_config.dart';
import '../services/l10n_format.dart';
import '../services/native_call_log.dart';
import '../services/recording_library_service.dart';
import '../services/sim_icon_colors.dart';
import '../widgets/dialer_font_scope.dart';
import '../widgets/inline_call_player.dart';
import '../widgets/sim_badge.dart';

/// Shows detailed call history for a single phone number, grouped by date,
/// with summary stats, type filters, call time ranges, SIM badges, and
/// expandable inline playback for calls that have a matching recording.
class CallHistoryScreen extends StatefulWidget {
  final String number;
  final String? contactName;
  final bool initialSelectionMode;

  const CallHistoryScreen({
    super.key,
    required this.number,
    this.contactName,
    this.initialSelectionMode = false,
  });

  @override
  State<CallHistoryScreen> createState() => _CallHistoryScreenState();
}

enum _HistoryFilter { all, incoming, outgoing, missed }

class _CallHistoryScreenState extends State<CallHistoryScreen>
    with WidgetsBindingObserver {
  List<CallLogEntry> _entries = [];
  Map<String, CallRecordingItem> _matchedRecordings = {};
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

      if (mounted) {
        final validKeys = filtered.map(_entryKey).toSet();
        setState(() {
          _entries = filtered;
          _matchedRecordings = matched;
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
              : _entries.isEmpty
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
        _buildSummaryCard(l10n, cs),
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
    final timeFmt = DateFormat.jm(locale);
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
    final subtitleParts = <String>[
      timeWindow,
      if (durationSec > 0 || outcome != typeName) outcome,
      if (isWifi) l10n.historyWifiCall,
    ];

    final key = _entryKey(entry);
    final rec = _matchedRecordings[key];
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
                if (!_selectionMode && rec != null) ...[
                  const SizedBox(width: 6),
                  Icon(
                    isExpanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 20,
                    color: cs.onSurfaceVariant,
                  ),
                ],
              ],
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
