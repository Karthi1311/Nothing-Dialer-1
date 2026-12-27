import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_contacts/flutter_contacts.dart';
import 'package:nothing_dialer/l10n/app_localizations.dart';
import 'package:permission_handler/permission_handler.dart';

import '../extensions/dialer_text_style.dart';
import '../main.dart' as main_app;
import '../services/app_font_config.dart';
import '../services/contact_by_phone.dart';
import '../services/contact_photo_style.dart';
import '../services/contacts_cache.dart';
import '../services/dialer_contacts_loader.dart';
import '../services/recording_library_service.dart';
import '../services/time_format_prefs.dart';
import '../widgets/contact_avatar.dart';
import '../widgets/dialer_font_scope.dart';
import '../widgets/inline_call_player.dart';

/// Dedicated screen listing all saved call recordings (app-private & legacy),
/// including a dedicated Deleted logs view so recordings from deleted call
/// history remain preserved until the user listens to or clears them.
class SavedRecordingsScreen extends StatefulWidget {
  final RecordingLibraryFilter initialFilter;

  const SavedRecordingsScreen({
    super.key,
    this.initialFilter = RecordingLibraryFilter.all,
  });

  @override
  State<SavedRecordingsScreen> createState() => _SavedRecordingsScreenState();
}

class _ResolvedRecording {
  final CallRecordingItem item;
  final Contact? contact;
  final String displayName;
  final String subtitleNumber;

  const _ResolvedRecording({
    required this.item,
    required this.contact,
    required this.displayName,
    required this.subtitleNumber,
  });
}

sealed class _RecordingListRow {
  const _RecordingListRow();
}

class _DateHeaderRow extends _RecordingListRow {
  final String label;
  const _DateHeaderRow(this.label);
}

class _RecordingEntryRow extends _RecordingListRow {
  final _ResolvedRecording resolved;
  const _RecordingEntryRow(this.resolved);
}

class _SavedRecordingsScreenState extends State<SavedRecordingsScreen>
    with WidgetsBindingObserver {
  final TextEditingController _searchController = TextEditingController();

  bool _loading = true;
  bool _clearingDeleted = false;
  bool _hasAudioPermission = false;
  bool _promptedPermissionThisSession = false;
  bool _searchVisible = false;
  String _searchQuery = '';
  String? _expandedPath;
  late RecordingLibraryFilter _filter;
  List<_ResolvedRecording> _allRecordings = const [];

  @override
  void initState() {
    super.initState();
    _filter = widget.initialFilter;
    WidgetsBinding.instance.addObserver(this);
    main_app.recordingsRefreshTickNotifier.addListener(_onRecordingsTick);
    _loadRecordings(allowPermissionPrompt: true);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    main_app.recordingsRefreshTickNotifier.removeListener(_onRecordingsTick);
    _searchController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _loadRecordings(allowPermissionPrompt: false);
    }
  }

  void _onRecordingsTick() {
    if (!mounted) return;
    _loadRecordings(allowPermissionPrompt: false);
  }

  Future<void> _ensureContactsWarm() async {
    if (ContactsCache.hasData) return;
    try {
      final status = await Permission.contacts.status;
      if (!status.isGranted) return;
      await ContactsCache.load(fetch: DialerContactsLoader.fetchForCache);
    } catch (_) {}
  }

  Future<void> _loadRecordings({required bool allowPermissionPrompt}) async {
    try {
      var hasPerm = await RecordingLibraryService.hasAudioLibraryPermission();
      if (!hasPerm &&
          allowPermissionPrompt &&
          !_promptedPermissionThisSession) {
        _promptedPermissionThisSession = true;
        hasPerm = await RecordingLibraryService.requestAudioLibraryPermission();
        if (hasPerm) {
          main_app.recordingsRefreshTickNotifier.value++;
        }
      }

      await _ensureContactsWarm();
      final raw = await RecordingLibraryService.fetchRecordings();
      if (!mounted) return;

      final l10n = AppLocalizations.of(context);
      final resolved = raw.map((rec) {
        final hasNumber = rec.number.isNotEmpty && rec.number != 'Unknown';
        final contact = hasNumber ? findContactByPhone(rec.number) : null;
        final contactName = contact?.displayName.trim() ?? '';
        final display = contactName.isNotEmpty
            ? contactName
            : (hasNumber ? rec.number : l10n.recordingsUnknownCaller);
        final subtitleNum = contactName.isNotEmpty && hasNumber
            ? rec.number
            : '';
        return _ResolvedRecording(
          item: rec,
          contact: contact,
          displayName: display,
          subtitleNumber: subtitleNum,
        );
      }).toList();

      setState(() {
        _hasAudioPermission = hasPerm;
        _allRecordings = resolved;
        if (_expandedPath != null &&
            !resolved.any((r) => r.item.filePath == _expandedPath)) {
          _expandedPath = null;
        }
        _loading = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _requestAudioAccess() async {
    final granted =
        await RecordingLibraryService.requestAudioPermissionOrOpenSettings();
    if (!mounted) return;
    if (granted) {
      main_app.recordingsRefreshTickNotifier.value++;
      await _loadRecordings(allowPermissionPrompt: false);
    }
  }

  Future<void> _confirmAndDelete(CallRecordingItem rec) async {
    final l10n = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: cs.surfaceContainerHighest,
        title: Text(
          l10n.recordingsDeleteConfirmTitle,
          style: TextStyle(color: cs.onSurface),
        ),
        content: Text(
          l10n.recordingsDeleteConfirmBody,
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

    final deleted = await RecordingLibraryService.deleteRecording(rec.filePath);
    if (!mounted) return;
    if (deleted) {
      main_app.recordingsRefreshTickNotifier.value++;
      await _loadRecordings(allowPermissionPrompt: false);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.recordingsDeleteFailed),
          backgroundColor: cs.surfaceContainerHighest,
        ),
      );
    }
  }

  Future<void> _confirmAndClearDeletedLogs() async {
    final deletedLogItems =
        _allRecordings.where((r) => r.item.isDeletedLog).toList();
    if (deletedLogItems.isEmpty || _clearingDeleted) return;

    final l10n = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: cs.surfaceContainerHighest,
        title: Text(
          l10n.recordingsClearDeletedConfirmTitle,
          style: TextStyle(color: cs.onSurface),
        ),
        content: Text(
          l10n.recordingsClearDeletedConfirmBody(deletedLogItems.length),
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
              l10n.recordingsClearDeletedAction,
              style: const TextStyle(color: Color(0xFFFF453A)),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _clearingDeleted = true);
    final outcome = await RecordingLibraryService.clearDeletedLogRecordings();
    if (!mounted) return;
    setState(() => _clearingDeleted = false);
    if (outcome.deletedCount > 0) {
      main_app.recordingsRefreshTickNotifier.value++;
      await _loadRecordings(allowPermissionPrompt: false);
    } else if (outcome.failedCount > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.recordingsDeleteFailed),
          backgroundColor: cs.surfaceContainerHighest,
        ),
      );
    }
  }

  List<_ResolvedRecording> _filteredRecordings() {
    Iterable<_ResolvedRecording> items = _allRecordings;
    switch (_filter) {
      case RecordingLibraryFilter.all:
        break;
      case RecordingLibraryFilter.active:
        items = items.where((r) => !r.item.isDeletedLog);
        break;
      case RecordingLibraryFilter.deletedLogs:
        items = items.where((r) => r.item.isDeletedLog);
        break;
    }

    final q = _searchQuery.trim().toLowerCase();
    if (q.isEmpty) return items.toList();
    final qDigits = RecordingLibraryService.digitsOnly(q);
    return items.where((r) {
      if (r.displayName.toLowerCase().contains(q)) return true;
      if (r.item.number.toLowerCase().contains(q)) return true;
      if (qDigits.isNotEmpty &&
          RecordingLibraryService.digitsOnly(r.item.number).contains(qDigits)) {
        return true;
      }
      return false;
    }).toList();
  }

  List<_RecordingListRow> _buildFlattenedRows(
    AppLocalizations l10n,
    String locale,
    List<_ResolvedRecording> filtered,
  ) {
    final grouped = RecordingLibraryService.groupByDateLabel<_ResolvedRecording>(
      items: filtered,
      timestampMsOf: (r) => r.item.timestampMs,
      l10n: l10n,
      locale: locale,
    );
    final rows = <_RecordingListRow>[];
    for (final entry in grouped.entries) {
      rows.add(_DateHeaderRow(entry.key));
      for (final r in entry.value) {
        rows.add(_RecordingEntryRow(r));
      }
    }
    return rows;
  }

  String _formatMetadataLine(
    AppLocalizations l10n,
    String locale,
    CallRecordingItem rec,
  ) {
    final dt = DateTime.fromMillisecondsSinceEpoch(rec.timestampMs);
    final use24Hour = resolveUse24HourFormat(
      mode: main_app.timeFormatModeNotifier.value,
      systemUse24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    final timeStr = buildClockFormat(locale, use24Hour: use24Hour).format(dt);
    final parts = <String>[];
    if (rec.durationMs > 0) {
      final sec = (rec.durationMs / 1000).round().clamp(1, 86400);
      parts.add(RecordingLibraryService.formatDurationLabel(l10n, sec));
    }
    parts.add(timeStr);
    final sizeLabel = RecordingLibraryService.formatFileSize(rec.fileSizeBytes);
    if (sizeLabel.isNotEmpty) {
      parts.add(sizeLabel);
    }
    if (rec.isDeletedLog && _filter == RecordingLibraryFilter.all) {
      parts.add(l10n.recordingsDeletedLogHint);
    }
    return parts.join(' · ');
  }

  Widget _buildFilterStrip(AppLocalizations l10n) {
    final allCount = _allRecordings.length;
    final activeCount = _allRecordings.where((r) => !r.item.isDeletedLog).length;
    final deletedCount = _allRecordings.where((r) => r.item.isDeletedLog).length;

    final chips = <(RecordingLibraryFilter, String, int)>[
      (RecordingLibraryFilter.all, l10n.recordingsFilterAll, allCount),
      (RecordingLibraryFilter.active, l10n.recordingsFilterCallLogs, activeCount),
      (
        RecordingLibraryFilter.deletedLogs,
        l10n.recordingsFilterDeletedLogs,
        deletedCount,
      ),
    ];

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Row(
        children: [
          for (final (value, label, count) in chips)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                label: Text('$label ($count)'),
                selected: _filter == value,
                onSelected: (_) {
                  setState(() {
                    _filter = value;
                    _expandedPath = null;
                  });
                },
                visualDensity: VisualDensity.compact,
                showCheckmark: false,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPermissionBanner(AppLocalizations l10n, ColorScheme cs) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: cs.primaryContainer.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(Icons.folder_open_rounded, color: cs.primary, size: 22),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.recordingsAudioPermissionTitle,
                  style: context.dialerTextStyle(
                    DialerFontRole.primary,
                    TextStyle(
                      color: cs.onSurface,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  l10n.recordingsAudioPermissionSubtitle,
                  style: context.dialerTextStyle(
                    DialerFontRole.secondary,
                    TextStyle(color: cs.onSurfaceVariant, fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          FilledButton.tonal(
            onPressed: _requestAudioAccess,
            child: Text(l10n.recordingsAllowAccess),
          ),
        ],
      ),
    );
  }

  Widget _buildRecordingRow(
    AppLocalizations l10n,
    String locale,
    _ResolvedRecording resolved,
  ) {
    final cs = Theme.of(context).colorScheme;
    final rec = resolved.item;
    final isExpanded = _expandedPath == rec.filePath;
    final metaLine = _formatMetadataLine(l10n, locale, rec);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onTap: () {
            setState(() {
              _expandedPath = isExpanded ? null : rec.filePath;
            });
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: [
                ContactAvatarSlot(
                  baseSize: 42,
                  surface: ContactAvatarSurface.recents,
                  child: ContactAvatar(
                    contactId: resolved.contact?.id ?? '',
                    displayName: resolved.displayName,
                    size: 42,
                    thumbnail: resolved.contact?.thumbnail,
                    photo: resolved.contact?.photo,
                    surface: ContactAvatarSurface.recents,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        resolved.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.dialerTextStyle(
                          DialerFontRole.primary,
                          TextStyle(
                            color: cs.onSurface,
                            fontSize: 15,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      if (resolved.subtitleNumber.isNotEmpty) ...[
                        const SizedBox(height: 1),
                        Text(
                          resolved.subtitleNumber,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.dialerTextStyle(
                            DialerFontRole.secondary,
                            TextStyle(color: cs.onSurfaceVariant, fontSize: 12),
                          ),
                        ),
                      ],
                      const SizedBox(height: 2),
                      Text(
                        metaLine,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.dialerTextStyle(
                          DialerFontRole.secondary,
                          TextStyle(
                            color: rec.isDeletedLog
                                ? const Color(0xFFFF9F0A)
                                : cs.onSurfaceVariant,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(
                  isExpanded
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  size: 20,
                  color: cs.onSurfaceVariant,
                ),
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
              onDelete: () => _confirmAndDelete(rec),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final locale = Localizations.localeOf(context).toString();
    final filtered = _filteredRecordings();
    final rows = _buildFlattenedRows(l10n, locale, filtered);
    final deletedCount = _allRecordings.where((r) => r.item.isDeletedLog).length;
    final titleText = _filter == RecordingLibraryFilter.deletedLogs
        ? l10n.deletedLogRecordingsTitle
        : l10n.savedRecordingsTitle;

    return DialerFontScope(
      surface: DialerFontSurface.callHistory,
      child: Scaffold(
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        appBar: AppBar(
          backgroundColor: Theme.of(context).scaffoldBackgroundColor,
          elevation: 0,
          leading: IconButton(
            icon: Icon(Icons.arrow_back, color: cs.onSurface),
            onPressed: () => Navigator.pop(context),
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                titleText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.dialerTextStyle(
                  DialerFontRole.pageTitle,
                  TextStyle(
                    color: cs.onSurface,
                    fontSize: 18,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              if (!_loading)
                Text(
                  l10n.recordingsCount(filtered.length),
                  style: context.dialerTextStyle(
                    DialerFontRole.secondary,
                    TextStyle(color: cs.onSurfaceVariant, fontSize: 12),
                  ),
                ),
            ],
          ),
          actions: [
            if (_filter == RecordingLibraryFilter.deletedLogs &&
                deletedCount > 0)
              TextButton.icon(
                onPressed: _clearingDeleted ? null : _confirmAndClearDeletedLogs,
                icon: const Icon(
                  Icons.delete_sweep_outlined,
                  size: 18,
                  color: Color(0xFFFF453A),
                ),
                label: Text(
                  l10n.recordingsClearDeletedAction,
                  style: const TextStyle(color: Color(0xFFFF453A)),
                ),
              ),
            IconButton(
              icon: Icon(
                _searchVisible ? Icons.close_rounded : Icons.search_rounded,
                color: cs.onSurface,
              ),
              onPressed: () {
                setState(() {
                  _searchVisible = !_searchVisible;
                  if (!_searchVisible) {
                    _searchController.clear();
                    _searchQuery = '';
                  }
                });
              },
            ),
            IconButton(
              tooltip: l10n.callRecordingRefreshTooltip,
              icon: Icon(Icons.refresh_rounded, color: cs.onSurface),
              onPressed: () => _loadRecordings(allowPermissionPrompt: false),
            ),
          ],
        ),
        body: Column(
          children: [
            if (_searchVisible)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: TextField(
                  controller: _searchController,
                  autofocus: true,
                  onChanged: (v) => setState(() => _searchQuery = v),
                  decoration: InputDecoration(
                    hintText: l10n.recordingsSearchHint,
                    prefixIcon: const Icon(Icons.search_rounded),
                    isDense: true,
                    filled: true,
                    fillColor: cs.surfaceContainerHighest,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
            if (!_loading) _buildFilterStrip(l10n),
            if (!_loading && !_hasAudioPermission)
              _buildPermissionBanner(l10n, cs),
            Expanded(
              child: _loading
                  ? Center(
                      child: CircularProgressIndicator(
                        color: cs.onSurface,
                        strokeWidth: 1.5,
                      ),
                    )
                  : rows.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: Text(
                          _searchQuery.trim().isNotEmpty
                              ? l10n.recordingsNoMatches
                              : (_filter == RecordingLibraryFilter.deletedLogs
                                    ? l10n.recordingsDeletedLogsEmpty
                                    : l10n.recordingsEmpty),
                          textAlign: TextAlign.center,
                          style: context.dialerTextStyle(
                            DialerFontRole.secondary,
                            TextStyle(color: cs.onSurfaceVariant),
                          ),
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.only(top: 4, bottom: 24),
                      itemCount: rows.length,
                      itemBuilder: (context, index) {
                        final row = rows[index];
                        switch (row) {
                          case _DateHeaderRow(:final label):
                            return Padding(
                              padding: const EdgeInsets.fromLTRB(
                                16,
                                18,
                                16,
                                8,
                              ),
                              child: Text(
                                label,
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
                            );
                          case _RecordingEntryRow(:final resolved):
                            return _buildRecordingRow(l10n, locale, resolved);
                        }
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
