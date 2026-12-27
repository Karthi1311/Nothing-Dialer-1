import 'dart:async';
import 'dart:math' as math;

import 'package:call_log/call_log.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_contacts/flutter_contacts.dart';
import 'package:permission_handler/permission_handler.dart';
import '../services/blocking_manager.dart';
import '../services/call_notes_service.dart';
import '../services/call_reminder_service.dart';
import '../services/call_ring_duration_service.dart';
import '../services/recording_library_service.dart';
import '../services/contacts_cache.dart';
import '../services/contacts_compute.dart';
import '../services/contact_by_phone.dart';
import '../services/dialer_contacts_loader.dart';
import '../services/japanese_contact_sort.dart';
import '../services/contact_photo_style.dart';
import '../services/favourites_manager.dart';
import '../services/native_call_log.dart';
import '../services/recents_compute.dart';
import '../services/l10n_format.dart';
import '../services/voice_search.dart';
import 'package:nothing_dialer/l10n/app_localizations.dart';
import 'sim_picker_sheet.dart';
import 'floating_dialpad.dart';
import 'call_history_screen.dart';
import 'contact_detail_screen.dart';
import '../main.dart' as main_app;
import '../extensions/dialer_text_style.dart';
import '../services/app_font_config.dart';
import '../services/sim_icon_colors.dart';
import '../services/time_format_prefs.dart';
import '../widgets/dialer_font_scope.dart';
import '../widgets/contact_avatar.dart';
import '../widgets/concept_d_sheets.dart';
import '../widgets/concept_d_widgets.dart';
import '../widgets/sim_badge.dart';

// ─── Grouped call model ──────────────────────────────────────────────────────

/// Represents consecutive calls to/from the same number with the same type.
class _GroupedCall {
  final String name;
  final String number;
  final CallType? callType;
  final int count;
  final int? timestamp; // most recent
  final int? duration; // most recent
  final String? simDisplayName;
  final String relativeTime;
  final List<String> entryRelativeTimes;
  final List<CallLogEntry> entries;

  /// True when this row is from the "Frequently contacted" block (special expand UI).
  final bool isFrequentContact;

  _GroupedCall({
    required this.name,
    required this.number,
    required this.callType,
    required this.count,
    required this.timestamp,
    required this.duration,
    required this.simDisplayName,
    required this.relativeTime,
    required this.entryRelativeTimes,
    required this.entries,
    this.isFrequentContact = false,
  });
}

/// Section header for the "Frequently contacted" block (with period subtitle).
class _FrequentHeader {
  final String periodSubtitle;
  const _FrequentHeader({required this.periodSubtitle});
}

/// Marker before the main date-grouped call history when frequent section is shown.
class _RecentHistoryHeader {
  const _RecentHistoryHeader();
}

/// Horizontal favourites strip at top of Recents.
class _FavouritesRowMarker {
  const _FavouritesRowMarker();
}

// ─── Screen ──────────────────────────────────────────────────────────────────

/// Displays the device's call log grouped by date, with consecutive
/// same-number/same-type calls merged (like Google Phone).
class RecentsScreen extends StatefulWidget {
  const RecentsScreen({super.key});

  @override
  State<RecentsScreen> createState() => _RecentsScreenState();
}

class _RecentsScreenState extends State<RecentsScreen>
    with AutomaticKeepAliveClientMixin, WidgetsBindingObserver {
  @override
  bool get wantKeepAlive => true;

  Widget _fontScoped(Widget child) =>
      DialerFontScope(surface: DialerFontSurface.recents, child: child);

  List<CallLogEntry> _entries = [];
  Map<String, int> _ringDurationsByKey = const {};
  Map<String, CallNoteEntry> _notesByNumKey = const {};
  Map<String, CallReminderItem> _remindersByNumKey = const {};
  String? _extraFilter; // null | 'notes' | 'reminders'
  bool? _lastSystemUse24Hour;
  List<Object> _flatItems = [];
  bool _loading = true;
  bool _permissionDenied = false;
  String _searchQuery = '';
  final _searchController = TextEditingController();
  final ScrollController _listScrollController = ScrollController();

  int? _lastMaxTimestampMs;
  bool _rebuildInFlight = false;
  bool _rebuildPending = false;
  int _callLogLoadSerial = 0;
  List<Contact> _contactSearchHits = [];
  int _contactSearchGeneration = 0;
  Timer? _searchDebounce;
  List<Contact>? _cachedContactsForSearch;
  List<Map<String, dynamic>> _cachedContactSearchRows = const [];
  Map<String, Contact> _cachedContactSearchById = const {};

  static const _channel = MethodChannel('nothing_dialer/control');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadCallLog();
    main_app.recentsRefreshTickNotifier.addListener(_handleRecentsRefreshTick);
    main_app.clearRecentsSearchTickNotifier.addListener(
      _handleExternalClearSearch,
    );
    main_app.frequentContactsPeriodNotifier.addListener(
      _onFrequentSettingsChanged,
    );
    main_app.frequentContactsMaxNotifier.addListener(
      _onFrequentSettingsChanged,
    );
    main_app.recentsFilterNotifier.addListener(
      _onRecentsFilterOrFavouritesChanged,
    );
    FavouritesManager.favouritesNotifier.addListener(
      _onRecentsFilterOrFavouritesChanged,
    );
    FavouritesManager.showFavouritesStripOnRecents.addListener(
      _onRecentsFilterOrFavouritesChanged,
    );
    main_app.recentsSearchShowContactsNotifier.addListener(
      _onRecentsSearchContactsPrefChanged,
    );
    main_app.contactPhotoModeNotifier.addListener(_onContactPhotoModeChanged);
    main_app.recentsShowContactPhotosNotifier.addListener(
      _onContactPhotoModeChanged,
    );
    main_app.timeFormatModeNotifier.addListener(_onTimeFormatChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final systemUse24 = MediaQuery.alwaysUse24HourFormatOf(context);
    if (_lastSystemUse24Hour != null && _lastSystemUse24Hour != systemUse24) {
      if (main_app.timeFormatModeNotifier.value == kTimeFormatSystem) {
        unawaited(_scheduleRebuild());
      }
    }
    _lastSystemUse24Hour = systemUse24;
  }

  void _onTimeFormatChanged() {
    if (mounted) unawaited(_scheduleRebuild());
  }

  void _onRecentsSearchContactsPrefChanged() {
    if (!mounted) return;
    if (!main_app.recentsSearchShowContactsNotifier.value) {
      setState(() => _contactSearchHits = []);
    } else if (_searchQuery.isNotEmpty) {
      unawaited(_scheduleContactSearch());
    } else {
      setState(() {});
    }
  }

  void _onContactPhotoModeChanged() {
    if (!mounted) return;
    if (main_app.contactPhotoModeNotifier.value.showsPhotos &&
        main_app.recentsShowContactPhotosNotifier.value) {
      unawaited(_warmContactCacheForPhotos());
    } else {
      setState(() {});
    }
  }

  Future<void> _warmContactCacheForPhotos() async {
    if (!main_app.contactPhotoModeNotifier.value.showsPhotos) return;
    if (!main_app.recentsShowContactPhotosNotifier.value) return;
    if (ContactsCache.hasData) {
      if (mounted) setState(() {});
      return;
    }

    final status = await Permission.contacts.request();
    if (!status.isGranted) return;
    try {
      await ContactsCache.load(fetch: DialerContactsLoader.fetchForCache);
      if (mounted) setState(() {});
    } catch (_) {
      // Recents remains usable with initials when contacts are unavailable.
    }
  }

  void _onRecentsFilterOrFavouritesChanged() {
    if (!mounted) return;
    _extraFilter = null;
    unawaited(_scheduleRebuild());
  }

  Future<void> _refreshNotesAndReminders() async {
    final notesFuture = CallNotesService.getAll();
    final remindersFuture = CallReminderService.listAll();
    final notes = await notesFuture;
    final reminders = await remindersFuture;
    final notesMap = <String, CallNoteEntry>{};
    for (final n in notes) {
      final key = CallRingDurationService.normalizeNumberKey(n.number);
      if (key.isEmpty) continue;
      final existing = notesMap[key];
      if (existing == null || n.updatedAtMs > existing.updatedAtMs) {
        notesMap[key] = n;
      }
    }
    final remMap = <String, CallReminderItem>{};
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    for (final r in reminders) {
      if (r.triggerAtMs < nowMs - 60000) continue;
      final key = CallRingDurationService.normalizeNumberKey(r.number);
      if (key.isEmpty) continue;
      final existing = remMap[key];
      if (existing == null || r.triggerAtMs < existing.triggerAtMs) {
        remMap[key] = r;
      }
    }
    if (!mounted) return;
    setState(() {
      _notesByNumKey = notesMap;
      _remindersByNumKey = remMap;
    });
  }

  void _onFrequentSettingsChanged() {
    if (mounted) unawaited(_scheduleRebuild());
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    main_app.recentsRefreshTickNotifier.removeListener(
      _handleRecentsRefreshTick,
    );
    main_app.clearRecentsSearchTickNotifier.removeListener(
      _handleExternalClearSearch,
    );
    main_app.frequentContactsPeriodNotifier.removeListener(
      _onFrequentSettingsChanged,
    );
    main_app.frequentContactsMaxNotifier.removeListener(
      _onFrequentSettingsChanged,
    );
    main_app.recentsFilterNotifier.removeListener(
      _onRecentsFilterOrFavouritesChanged,
    );
    FavouritesManager.favouritesNotifier.removeListener(
      _onRecentsFilterOrFavouritesChanged,
    );
    FavouritesManager.showFavouritesStripOnRecents.removeListener(
      _onRecentsFilterOrFavouritesChanged,
    );
    main_app.recentsSearchShowContactsNotifier.removeListener(
      _onRecentsSearchContactsPrefChanged,
    );
    main_app.contactPhotoModeNotifier.removeListener(
      _onContactPhotoModeChanged,
    );
    main_app.recentsShowContactPhotosNotifier.removeListener(
      _onContactPhotoModeChanged,
    );
    main_app.timeFormatModeNotifier.removeListener(_onTimeFormatChanged);
    main_app.recentsSearchActiveNotifier.value = false;
    _listScrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_maybeReloadCallLogIfNewer());
    }
  }

  Future<void> _maybeReloadCallLogIfNewer() async {
    if (!mounted || _permissionDenied || _loading) return;
    try {
      final summary = await NativeCallLog.getSummary();
      if (!mounted) return;
      if (summary != null) {
        if (summary.count == _entries.length &&
            summary.latestTimestampMs == _lastMaxTimestampMs) {
          return;
        }
        await _loadCallLog(silent: true);
        return;
      }
      final fresh = await NativeCallLog.query();
      if (!mounted) return;
      if (fresh.isEmpty) {
        if (_entries.isNotEmpty) {
          await _loadCallLog(preloadedSorted: fresh, silent: true);
        }
        return;
      }
      final maxTs = fresh.first.timestamp;
      if (maxTs != _lastMaxTimestampMs || fresh.length != _entries.length) {
        await _loadCallLog(preloadedSorted: fresh, silent: true);
      }
    } catch (_) {}
  }

  void _handleRecentsRefreshTick() {
    if (!mounted || _entries.isEmpty) return;
    // Names only. Reloading the call log here made Recents hitch every time
    // a contact was saved or the app came back to the foreground.
    unawaited(_scheduleRebuild());
  }

  void _handleExternalClearSearch() {
    if (!mounted || _searchQuery.isEmpty) return;
    _searchDebounce?.cancel();
    setState(() {
      _searchController.clear();
      _searchQuery = '';
      _contactSearchHits = [];
      main_app.recentsSearchActiveNotifier.value = false;
    });
    _contactSearchGeneration++;
    unawaited(_scheduleRebuild());
    _scheduleResetScrollToTop();
  }

  void _scheduleResetScrollToTop() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_listScrollController.hasClients) return;
      _listScrollController.jumpTo(0);
    });
  }

  Future<void> _loadCallLog({
    List<CallLogEntry>? preloadedSorted,
    bool silent = false,
  }) async {
    final loadSerial = ++_callLogLoadSerial;
    // Keep the current list on screen while names are refreshed after a
    // contact save. The spinner is only for the first load.
    if (!silent && _entries.isEmpty && mounted) {
      setState(() => _loading = true);
    }

    if (preloadedSorted == null) {
      final status = await Permission.phone.request();
      if (!mounted || loadSerial != _callLogLoadSerial) return;
      if (!status.isGranted) {
        setState(() {
          _loading = false;
          _permissionDenied = true;
        });
        return;
      }
    }

    try {
      final List<CallLogEntry> list;
      if (preloadedSorted != null) {
        list = preloadedSorted;
        final ringFuture = CallRingDurationService.getAll();
        final metaFuture = _refreshNotesAndReminders();
        await BlockingManager.refreshBlockedNumbers();
        final ringEntries = await ringFuture;
        await metaFuture;
        if (!mounted || loadSerial != _callLogLoadSerial) return;
        _ringDurationsByKey =
            CallRingDurationService.matchRingDurationsToEntries(
              list,
              ringEntries,
            );
      } else {
        final entriesFuture = NativeCallLog.query();
        final ringFuture = CallRingDurationService.getAll();
        final metaFuture = _refreshNotesAndReminders();
        final blockedFuture = BlockingManager.refreshBlockedNumbers();
        final entries = await entriesFuture;
        final ringEntries = await ringFuture;
        await metaFuture;
        await blockedFuture;
        if (!mounted || loadSerial != _callLogLoadSerial) return;
        list = entries.toList()
          ..sort((a, b) => (b.timestamp ?? 0).compareTo(a.timestamp ?? 0));
        _ringDurationsByKey =
            CallRingDurationService.matchRingDurationsToEntries(
              list,
              ringEntries,
            );
      }

      if (!mounted || loadSerial != _callLogLoadSerial) return;
      _entries = list;
      _lastMaxTimestampMs = list.isEmpty ? null : list.first.timestamp;
      await _scheduleRebuild();
      unawaited(_warmContactCacheForPhotos());
      if (!mounted || loadSerial != _callLogLoadSerial) return;
      if (_loading) {
        setState(() => _loading = false);
      }
    } catch (e, st) {
      debugPrint('RecentsScreen: _loadCallLog failed: $e\n$st');
      if (mounted && loadSerial == _callLogLoadSerial && _loading) {
        setState(() => _loading = false);
      }
    }
  }

  RecentsComputeArgs _recentsComputeArgs(
    List<Map<String, dynamic>> serialized,
  ) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final l10n = AppLocalizations.of(context);
    final locale = Localizations.localeOf(context);
    final timeLabels = RecentsTimeLabels(
      today: l10n.today,
      yesterday: l10n.yesterday,
      justNow: l10n.justNow,
      localeName: locale.toLanguageTag(),
      minutesAgoTemplate: l10n.minutesAgo(0).replaceFirst('0', '{count}'),
      hoursAgoTemplate: l10n.hoursAgo(0).replaceFirst('0', '{count}'),
    );
    return RecentsComputeArgs(
      allEntries: serialized,
      recentsFilter: main_app.recentsFilterNotifier.value,
      searchQuery: _searchQuery,
      frequentMax: main_app.frequentContactsMaxNotifier.value,
      frequentPeriod: main_app.frequentContactsPeriodNotifier.value,
      showFavouritesStrip: FavouritesManager.showFavouritesStripOnRecents.value,
      showFrequentSection: true,
      nowMs: nowMs,
      timeLabels: timeLabels,
      frequentPeriodLabel: frequentPeriodLabel(
        l10n,
        main_app.frequentContactsPeriodNotifier.value,
      ),
      use24Hour: resolveUse24HourFormat(
        mode: main_app.timeFormatModeNotifier.value,
        systemUse24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
      ),
    );
  }

  Future<void> _performRecentsRebuild() async {
    if (_entries.isEmpty) {
      if (mounted && !_loading) {
        setState(() => _flatItems = []);
      }
      return;
    }

    final contacts = await _contactsForNameLookup();
    if (!mounted) return;
    final serialized = [
      for (final entry in _entries) _entryWithLiveName(entry, contacts),
    ];
    final args = _recentsComputeArgs(serialized);
    RecentsProcessOutput output;
    try {
      output = await compute(recentsComputeIsolate, args);
    } catch (e, st) {
      debugPrint(
        'RecentsScreen: compute failed, rebuilding on UI isolate: $e\n$st',
      );
      output = recentsComputeMain(args);
    }
    if (!mounted) return;
    setState(() {
      _flatItems = _flatItemsFromOutput(output);
    });
  }

  /// Address book is the source of truth for Recents names. The call log keeps
  /// the name from when the call happened, so a number saved afterwards stays
  /// blank there until Android rewrites that cache — which it often does not.
  Future<List<Contact>?> _contactsForNameLookup() async {
    final status = await Permission.contacts.status;
    if (!status.isGranted) return null;
    try {
      return await ContactsCache.load(
        fetch: DialerContactsLoader.fetchForCache,
      );
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> _entryWithLiveName(
    CallLogEntry entry,
    List<Contact>? contacts,
  ) {
    final map = serializeCallLogEntry(entry);
    if (contacts == null) return map;
    final live =
        findContactByPhone(
          entry.number ?? '',
          contacts: contacts,
        )?.displayName.trim() ??
        '';
    if (live.isNotEmpty) map['name'] = live;
    return map;
  }

  Future<void> _scheduleRebuild() async {
    if (!mounted) return;
    if (_rebuildInFlight) {
      _rebuildPending = true;
      return;
    }
    _rebuildInFlight = true;
    try {
      do {
        _rebuildPending = false;
        await _performRecentsRebuild();
      } while (_rebuildPending && mounted);
    } finally {
      _rebuildInFlight = false;
    }
  }

  bool get _recentsSearchHasMatches =>
      _flatItems.any((item) => item is _GroupedCall);

  Future<void> _scheduleContactSearch() async {
    if (!mounted) return;
    if (_searchQuery.isEmpty ||
        !main_app.recentsSearchShowContactsNotifier.value) {
      if (_contactSearchHits.isNotEmpty && mounted) {
        setState(() => _contactSearchHits = []);
      }
      return;
    }

    final generation = ++_contactSearchGeneration;
    final query = _searchQuery;

    final status = await Permission.contacts.status;
    if (!mounted || generation != _contactSearchGeneration) return;
    if (!status.isGranted) {
      if (_contactSearchHits.isNotEmpty) {
        setState(() => _contactSearchHits = []);
      }
      return;
    }

    try {
      final allContacts = await ContactsCache.load(
        fetch: DialerContactsLoader.fetchForCache,
      );
      if (!mounted || generation != _contactSearchGeneration) return;

      final appLocale = Localizations.localeOf(context);
      final deviceLocale = WidgetsBinding.instance.platformDispatcher.locale;
      final japaneseSort = shouldUseJapaneseContactSort(
        appLocale: appLocale,
        deviceLocale: deviceLocale,
      );
      if (!identical(_cachedContactsForSearch, allContacts)) {
        _cachedContactsForSearch = allContacts;
        final withPhones = allContacts.where((c) => c.phones.isNotEmpty);
        _cachedContactSearchById = {for (final c in withPhones) c.id: c};
        _cachedContactSearchRows = withPhones
            .map(
              (c) => <String, dynamic>{
                'id': c.id,
                'displayName': c.displayName,
                'phoneticName': contactPhoneticReading(c),
                'phones': c.phones.map((p) => p.number).join(' '),
              },
            )
            .toList();
      }
      final flatMaps = await compute(
        contactsComputeMain,
        ContactsComputeArgs(
          rows: _cachedContactSearchRows,
          query: query,
          japaneseSort: japaneseSort,
        ),
      );
      if (!mounted || generation != _contactSearchGeneration) return;
      final hits = <Contact>[];
      for (final m in flatMaps) {
        if (m['kind'] == 'contact_id') {
          final c = _cachedContactSearchById[m['id'] as String];
          if (c != null) hits.add(c);
        }
      }
      setState(() => _contactSearchHits = hits);
    } catch (e, st) {
      debugPrint('RecentsScreen._scheduleContactSearch failed: $e\n$st');
    }
  }

  void _openContactDetail(Contact contact) {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => ContactDetailScreen(contact: contact)),
    );
  }

  Widget _buildContactSearchRow(Contact contact) {
    final phone = contact.phones.isNotEmpty ? contact.phones.first.number : '';

    return InkWell(
      onTap: () => _openContactDetail(contact),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            ContactAvatar(
              contactId: contact.id,
              displayName: contact.displayName,
              size: 44,
              thumbnail: contact.thumbnail,
              photo: contact.photo,
              fontSizeFactor: 0.36,
              surface: ContactAvatarSurface.recents,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    contact.displayName,
                    style: context.dialerTextStyle(
                      DialerFontRole.primary,
                      TextStyle(
                        color: Theme.of(context).colorScheme.onSurface,
                        fontSize: 15,
                      ),
                    ),
                  ),
                  if (phone.isNotEmpty)
                    Text(
                      phone,
                      style: context.dialerTextStyle(
                        DialerFontRole.secondary,
                        TextStyle(
                          color: Theme.of(context).colorScheme.outline,
                          fontSize: 12,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (contact.phones.isNotEmpty)
              IconButton(
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                onPressed: () => _call(contact.phones.first.number),
                icon: Icon(
                  contact.phones.length > 1 ? Icons.call : Icons.call_outlined,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  size: 20,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildFromContactsSectionHeader(AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Divider(
            height: 1,
            color: Theme.of(context).colorScheme.outlineVariant,
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
          child: Text(
            l10n.fromContacts,
            style: context.dialerTextStyle(
              DialerFontRole.sectionHeader,
              TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontSize: 12,
                fontWeight: FontWeight.w500,
                letterSpacing: 0.6,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildCompactRecentsSearchEmpty(AppLocalizations l10n) {
    final variant = Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.history, size: 28, color: variant),
          const SizedBox(width: 12),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                l10n.noRecentCalls,
                style: context.dialerTextStyle(
                  DialerFontRole.secondary,
                  TextStyle(color: variant, fontSize: 15),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchResultsList(AppLocalizations l10n) {
    final showContacts =
        main_app.recentsSearchShowContactsNotifier.value &&
        _contactSearchHits.isNotEmpty;
    final hasRecents = _recentsSearchHasMatches;
    final recentsCount = hasRecents ? _flatItems.length : 1;
    final contactsSectionCount = showContacts
        ? (1 + _contactSearchHits.length)
        : 0;
    final totalCount = recentsCount + contactsSectionCount;

    return ListView.builder(
      controller: _listScrollController,
      scrollCacheExtent: const ScrollCacheExtent.pixels(250),
      padding: const EdgeInsets.only(top: 8, bottom: 120),
      itemCount: totalCount,
      itemBuilder: (context, idx) {
        if (idx < recentsCount) {
          if (!hasRecents) {
            return showContacts
                ? _buildCompactRecentsSearchEmpty(l10n)
                : SizedBox(
                    height: MediaQuery.sizeOf(context).height * 0.35,
                    child: _EmptyState(
                      icon: Icons.history,
                      title: l10n.noRecentCalls,
                      subtitle: l10n.callHistoryEmpty,
                    ),
                  );
          }
          return _buildFlatItem(context, l10n, _flatItems[idx]);
        }
        final contactIdx = idx - recentsCount;
        if (contactIdx == 0) {
          return _buildFromContactsSectionHeader(l10n);
        }
        return RepaintBoundary(
          child: _buildContactSearchRow(_contactSearchHits[contactIdx - 1]),
        );
      },
    );
  }

  Widget _buildFlatItem(
    BuildContext context,
    AppLocalizations l10n,
    Object item,
  ) {
    if (item is _FavouritesRowMarker) {
      return _buildFavouritesStrip();
    }
    if (item is _FrequentHeader) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Text(
                l10n.frequentlyContactedHeader,
                style: context.dialerTextStyle(
                  DialerFontRole.sectionHeader,
                  TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    letterSpacing: 0.6,
                  ),
                ),
              ),
            ),
            Text(
              item.periodSubtitle,
              style: context.dialerTextStyle(
                DialerFontRole.secondary,
                TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 11,
                  fontWeight: FontWeight.w400,
                ),
              ),
            ),
          ],
        ),
      );
    }
    if (item is _RecentHistoryHeader) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
        child: Text(
          l10n.recentHistory,
          style: context.dialerTextStyle(
            DialerFontRole.sectionHeader,
            TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontSize: 12,
              fontWeight: FontWeight.w500,
              letterSpacing: 0.6,
            ),
          ),
        ),
      );
    }
    if (item is String) {
      return ConceptDSectionHeader(label: item);
    }
    if (item is _GroupedCall) {
      final numKey = CallRingDurationService.normalizeNumberKey(item.number);
      return _CallTile(
        group: item,
        isBlocked: BlockingManager.isBlocked(item.number),
        ringDurationsByKey: _ringDurationsByKey,
        note: _notesByNumKey[numKey],
        reminder: _remindersByNumKey[numKey],
        onMetaChanged: () => unawaited(_refreshNotesAndReminders()),
        typeColor: _callTypeColor(item.callType),
        typeIcon: _callTypeIcon(item.callType),
        onCallTap: () => _call(item.number),
        onLongPress: (Offset globalPosition) =>
            _showOptions(item, globalPosition),
        onContactActionTap: () => _handleContactAction(item),
        onHistoryTap: () => _openCallHistoryScreen(
          number: item.number,
          contactName: item.name.isNotEmpty ? item.name : null,
        ),
      );
    }
    return const SizedBox.shrink();
  }

  _GroupedCall _groupedCallFromMap(Map<String, dynamic> m) {
    final entryMaps = (m['entries'] as List<dynamic>)
        .map((e) => CallLogEntry.fromMap(Map<dynamic, dynamic>.from(e as Map)))
        .toList();
    return _GroupedCall(
      name: m['name'] as String,
      number: m['number'] as String,
      callType: getCallType((m['callType'] as num).toInt()),
      count: (m['count'] as num).toInt(),
      timestamp: (m['timestamp'] as num?)?.toInt(),
      duration: (m['duration'] as num?)?.toInt(),
      simDisplayName: m['simDisplayName'] as String?,
      relativeTime: m['relativeTime'] as String,
      entryRelativeTimes: (m['entryRelativeTimes'] as List<dynamic>)
          .map((e) => e as String)
          .toList(),
      entries: entryMaps,
      isFrequentContact: m['isFrequentContact'] as bool? ?? false,
    );
  }

  List<Object> _flatItemsFromOutput(RecentsProcessOutput out) {
    final r = <Object>[];
    for (final m in out.flatItems) {
      final kind = m['kind'] as String;
      switch (kind) {
        case 'favourites_marker':
          r.add(const _FavouritesRowMarker());
          break;
        case 'frequent_header':
          r.add(_FrequentHeader(periodSubtitle: m['subtitle'] as String));
          break;
        case 'recent_history_header':
          r.add(const _RecentHistoryHeader());
          break;
        case 'section':
          r.add(m['label'] as String);
          break;
        case 'group':
          r.add(_groupedCallFromMap(Map<String, dynamic>.from(m)));
          break;
      }
    }
    return r;
  }

  Widget _buildFavouritesStrip() {
    return ValueListenableBuilder<List<FavouriteEntry>>(
      valueListenable: FavouritesManager.favouritesNotifier,
      builder: (context, favs, _) {
        final l10n = AppLocalizations.of(context);
        if (favs.isEmpty) {
          return Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Text(
                    l10n.favourites,
                    style: context.dialerTextStyle(
                      DialerFontRole.sectionHeader,
                      TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 0.6,
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Text(
                    l10n.noFavouritesRecentsHint,
                    style: context.dialerTextStyle(
                      DialerFontRole.secondary,
                      TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                        fontSize: 13,
                        height: 1.35,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        }
        return Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Text(
                  l10n.favourites,
                  style: context.dialerTextStyle(
                    DialerFontRole.sectionHeader,
                    TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      letterSpacing: 0.6,
                    ),
                  ),
                ),
              ),
              ValueListenableBuilder<double>(
                valueListenable: main_app.recentsAvatarSizeScaleNotifier,
                builder: (context, avatarScale, _) {
                  final favAvatarBase = 56.0;
                  final stripHeight = math.max(
                    96.0,
                    favAvatarBase * avatarScale + 40,
                  );
                  return SizedBox(
                    height: stripHeight,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      itemCount: favs.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 16),
                      itemBuilder: (context, i) {
                        final e = favs[i];
                        final display = e.name.isNotEmpty ? e.name : e.number;
                        final matchedContact = findContactByPhone(e.number);
                        final syn = _GroupedCall(
                          name: e.name,
                          number: e.number,
                          callType: CallType.outgoing,
                          count: 1,
                          timestamp: DateTime.now().millisecondsSinceEpoch,
                          duration: 0,
                          simDisplayName: null,
                          relativeTime: '',
                          entryRelativeTimes: const [''],
                          entries: <CallLogEntry>[],
                        );
                        final itemWidth = math.max(
                          68.0,
                          favAvatarBase * avatarScale + 8,
                        );
                        return SizedBox(
                          width: itemWidth,
                          child: GestureDetector(
                            onLongPressStart: (details) {
                              _showOptions(
                                syn,
                                details.globalPosition,
                                fromFavouriteStrip: true,
                              );
                            },
                            child: Material(
                              color: Colors.transparent,
                              child: InkWell(
                                borderRadius: BorderRadius.circular(12),
                                onTap: () => _call(e.number),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    ContactAvatarSlot(
                                      baseSize: favAvatarBase,
                                      surface: ContactAvatarSurface.recents,
                                      child: ContactAvatar(
                                        contactId: e.id.isNotEmpty
                                            ? e.id
                                            : (matchedContact?.id ?? ''),
                                        displayName: display,
                                        size: favAvatarBase,
                                        thumbnail: matchedContact?.thumbnail,
                                        photo: matchedContact?.photo,
                                        fontSizeFactor: 0.38,
                                        surface: ContactAvatarSurface.recents,
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      display,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      textAlign: TextAlign.center,
                                      style: context.dialerTextStyle(
                                        DialerFontRole.primary,
                                        TextStyle(
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.onSurface,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  );
                },
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _call(String number) async {
    HapticFeedback.mediumImpact();
    final simIndex = await showSimPicker(context);
    if (simIndex == null || !mounted) return;
    final l10n = AppLocalizations.of(context);

    try {
      await _channel.invokeMethod('placeCallWithSim', {
        'number': number,
        'simIndex': simIndex,
      });
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.callError(e.message ?? '')),
            backgroundColor: Theme.of(
              context,
            ).colorScheme.surfaceContainerHighest,
          ),
        );
      }
    }
  }

  void _showOptions(
    _GroupedCall group,
    Offset globalPosition, {
    bool fromFavouriteStrip = false,
  }) {
    FocusScope.of(context).unfocus();
    HapticFeedback.selectionClick();

    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context);

    final specs = <_RecentsMenuItemSpec>[
      _RecentsMenuItemSpec(
        icon: Icons.copy_rounded,
        label: l10n.copyNumber,
        value: 'copy',
      ),
      _RecentsMenuItemSpec(
        icon: Icons.edit_outlined,
        label: l10n.editNumberBeforeCall,
        value: 'edit_before_call',
      ),
      if (fromFavouriteStrip)
        _RecentsMenuItemSpec(
          icon: Icons.star_outline,
          label: l10n.removeFromFavourites,
          value: 'remove_favourite',
        ),
      if (!fromFavouriteStrip && FavouritesManager.isFavourite(group.number))
        _RecentsMenuItemSpec(
          icon: Icons.star_rounded,
          label: l10n.removeFromFavourites,
          value: 'remove_favourite_recents',
          iconColor: cs.primary,
        ),
      if (!fromFavouriteStrip && !FavouritesManager.isFavourite(group.number))
        _RecentsMenuItemSpec(
          icon: Icons.star_outline_rounded,
          label: l10n.addToFavourites,
          value: 'add_favourite_recents',
        ),
      if (BlockingManager.isBlocked(group.number))
        _RecentsMenuItemSpec(
          icon: Icons.check_circle_outline,
          label: l10n.unblock,
          value: 'unblock',
        )
      else
        _RecentsMenuItemSpec(
          icon: Icons.block,
          label: l10n.blockNumber,
          value: 'block',
        ),
      if (!fromFavouriteStrip)
        _RecentsMenuItemSpec(
          icon: Icons.delete_outline,
          label: l10n.delete,
          value: 'delete',
          iconColor: const Color(0xFFFF453A),
          textColor: const Color(0xFFFF453A),
        ),
    ];

    final overlayRenderObject = Overlay.of(context).context.findRenderObject();
    if (overlayRenderObject is! RenderBox) return;
    final overlay = overlayRenderObject;
    // Sit just under the row so the menu doesn’t cover the pressed number.
    final anchor = overlay.globalToLocal(globalPosition) + const Offset(0, 14);

    showGeneralDialog<String>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: Colors.black.withValues(alpha: 0.25),
      transitionDuration: const Duration(milliseconds: 130),
      transitionBuilder: (ctx, animation, secondaryAnimation, child) => child,
      pageBuilder: (ctx, animation, secondaryAnimation) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
        );
        final media = MediaQuery.of(ctx);
        final dialogCs = Theme.of(ctx).colorScheme;
        return Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => Navigator.pop(ctx),
              ),
            ),
            CustomSingleChildLayout(
              delegate: _RecentsMenuLayoutDelegate(
                anchor: anchor,
                screenSize: media.size,
                safePadding: media.padding,
              ),
              child: FadeTransition(
                opacity: curved,
                child: ScaleTransition(
                  scale: Tween<double>(begin: 0.96, end: 1.0).animate(curved),
                  alignment: Alignment.topLeft,
                  child: Material(
                    color: dialogCs.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(12),
                    elevation: 0,
                    clipBehavior: Clip.antiAlias,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minWidth: 176,
                        maxWidth: 236,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
                            child: Text(
                              group.number,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: dialogCs.onSurfaceVariant,
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                                letterSpacing: 0.15,
                              ),
                            ),
                          ),
                          for (final spec in specs)
                            InkWell(
                              onTap: () => Navigator.pop(ctx, spec.value),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 18,
                                  vertical: 13,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      spec.icon,
                                      size: 18,
                                      color:
                                          spec.iconColor ?? dialogCs.onSurface,
                                    ),
                                    const SizedBox(width: 14),
                                    Expanded(
                                      child: Text(
                                        spec.label,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color:
                                              spec.textColor ??
                                              dialogCs.onSurface,
                                          fontSize: 14,
                                          height: 1.25,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    ).then((value) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      if (value == 'copy') {
        Clipboard.setData(ClipboardData(text: group.number));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              l10n.numberCopied,
              style: TextStyle(color: Theme.of(context).colorScheme.onSurface),
            ),
            backgroundColor: Theme.of(
              context,
            ).colorScheme.surfaceContainerHighest,
          ),
        );
      } else if (value == 'edit_before_call') {
        // Find the dialer shell and open dialpad with initial digits.
        // We know DialerShell handles floating_dialpad state. The recents screen is nested inside DialerShell's PageView.
        // Easiest is to pop back to shell and broadcast a notification or use a global key, but DialerShell currently handles opening it via FAB.
        // We can just call showFloatingDialpad from floating_dialpad.dart directly here.
        importFloatingDialpad(group.number);
      } else if (value == 'remove_favourite') {
        FavouritesManager.removeFavourite(group.number);
      } else if (value == 'add_favourite_recents') {
        final contact = findContactByPhone(group.number);
        FavouritesManager.addFavourite(
          FavouriteEntry(
            id: contact?.id ?? '',
            number: group.number,
            name: group.name,
          ),
        );
      } else if (value == 'remove_favourite_recents') {
        FavouritesManager.removeFavourite(group.number);
      } else if (value == 'block') {
        showDialog(
          context: context,
          builder: (context) => AlertDialog(
            backgroundColor: Theme.of(
              context,
            ).colorScheme.surfaceContainerHighest,
            title: Text(
              l10n.blockNumberQuestion,
              style: TextStyle(color: Theme.of(context).colorScheme.onSurface),
            ),
            content: Text(
              l10n.blockNumberConfirm(group.number),
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(
                  l10n.cancel,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
              TextButton(
                onPressed: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  Navigator.pop(context);
                  try {
                    final contacts = await ContactsCache.load(
                      fetch: DialerContactsLoader.fetchForCache,
                    );
                    final matchedContact = findContactByPhone(
                      group.number,
                      contacts: contacts,
                    );

                    if (matchedContact != null) {
                      debugPrint(
                        'RecentsScreen: Blocking all numbers for matched contact (${matchedContact.phones.length})',
                      );
                      for (var phone in matchedContact.phones) {
                        await BlockingManager.blockNumber(phone.number);
                      }
                    } else {
                      debugPrint(
                        'RecentsScreen: No contact match, blocking single number',
                      );
                      await BlockingManager.blockNumber(group.number);
                    }

                    if (mounted) {
                      messenger.showSnackBar(
                        SnackBar(
                          content: Text(l10n.blocked),
                          backgroundColor: const Color(0xFF333333),
                        ),
                      );
                      _loadCallLog();
                    }
                  } catch (e) {
                    if (mounted) {
                      messenger.showSnackBar(
                        SnackBar(
                          content: Text(l10n.couldNotBlock),
                          backgroundColor: const Color(0xFF333333),
                        ),
                      );
                    }
                  }
                },
                child: Text(
                  l10n.block,
                  style: const TextStyle(color: Color(0xFFFF453A)),
                ),
              ),
            ],
          ),
        );
      } else if (value == 'contact_info') {
        _handleContactAction(group);
      } else if (value == 'unblock') {
        _unblockNumber(group.number);
      } else if (value == 'delete') {
        _deleteCallLog(group);
      }
    });
  }

  Future<void> _handleContactAction(_GroupedCall group) async {
    Contact? found;
    try {
      final contacts = await ContactsCache.load(
        fetch: DialerContactsLoader.fetchForCache,
      );
      found = findContactByPhone(group.number, contacts: contacts);
      if (found == null && group.name.trim().isNotEmpty) {
        final lowerName = group.name.toLowerCase().trim();
        for (final c in contacts) {
          if (c.displayName.toLowerCase().trim() == lowerName) {
            found = c;
            break;
          }
        }
      }
    } catch (_) {
      // Fall through to insert / not-found handling below.
    }

    if (!mounted) return;
    if (found != null) {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => ContactDetailScreen(contact: found!)),
      );
    } else if (group.name.isEmpty) {
      await FlutterContacts.openExternalInsert(
        Contact(phones: [Phone(group.number)]),
      );
    } else {
      final l10n = AppLocalizations.of(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.contactNotOnDevice),
          backgroundColor: Theme.of(
            context,
          ).colorScheme.surfaceContainerHighest,
        ),
      );
    }
  }

  Future<void> _unblockNumber(String number) async {
    final l10n = AppLocalizations.of(context);
    try {
      final contacts = await ContactsCache.load(
        fetch: DialerContactsLoader.fetchForCache,
      );
      final matchedContact = findContactByPhone(number, contacts: contacts);

      if (matchedContact != null) {
        debugPrint(
          'RecentsScreen: Unblocking all numbers for matched contact (${matchedContact.phones.length})',
        );
        for (var phone in matchedContact.phones) {
          await BlockingManager.unblockNumber(phone.number);
        }
      } else {
        debugPrint(
          'RecentsScreen: No contact match, unblocking single number',
        );
        await BlockingManager.unblockNumber(number);
      }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.unblocked),
            backgroundColor: Theme.of(
              context,
            ).colorScheme.surfaceContainerHighest,
          ),
        );
        _loadCallLog(); // Refresh list
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.couldNotUnblockNumber),
            backgroundColor: Theme.of(
              context,
            ).colorScheme.surfaceContainerHighest,
          ),
        );
      }
    }
  }

  Future<void> _openCallHistoryScreen({
    required String number,
    String? contactName,
    bool initialSelectionMode = false,
  }) async {
    final matched = findContactByPhone(number);
    final live = matched?.displayName.trim() ?? '';
    final effectiveName = live.isNotEmpty
        ? live
        : (contactName != null && contactName.trim().isNotEmpty
              ? contactName.trim()
              : null);
    final modified = await Navigator.push<bool>(
      context,
      MaterialPageRoute<bool>(
        builder: (_) => CallHistoryScreen(
          number: number,
          contactName: effectiveName,
          initialSelectionMode: initialSelectionMode,
        ),
      ),
    );
    if (modified == true && mounted) {
      await _loadCallLog(silent: true);
    }
  }

  Future<void> _deleteCallLog(_GroupedCall group) async {
    final validEntries = group.entries
        .where((e) => (e.id ?? '').trim().isNotEmpty)
        .toList();
    if (validEntries.isEmpty) return;

    final l10n = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final contact = findContactByPhone(group.number);
    final resolvedName =
        (contact?.displayName.trim().isNotEmpty ?? false)
            ? contact!.displayName.trim()
            : group.name;

    if (validEntries.length == 1) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: cs.surfaceContainerHighest,
          title: Text(
            l10n.historyDeleteSelectedConfirmTitle(1),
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
      await _performRecentsEntriesDelete(validEntries);
      return;
    }

    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: cs.surfaceContainerHighest,
        title: Text(
          l10n.historyDeleteSelectedConfirmTitle(validEntries.length),
          style: TextStyle(color: cs.onSurface),
        ),
        content: Text(
          l10n.recentsDeleteGroupConfirmBody(validEntries.length),
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'select'),
            child: Text(l10n.historySelectCalls),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'delete_all'),
            child: Text(
              l10n.recentsDeleteGroupAll(validEntries.length),
              style: const TextStyle(color: Color(0xFFFF453A)),
            ),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'select') {
      await _openCallHistoryScreen(
        number: group.number,
        contactName: resolvedName.isNotEmpty ? resolvedName : null,
        initialSelectionMode: true,
      );
    } else if (action == 'delete_all') {
      await _performRecentsEntriesDelete(validEntries);
    }
  }

  Future<void> _performRecentsEntriesDelete(List<CallLogEntry> entries) async {
    final result = await RecordingLibraryService.deleteCallLogEntries(entries);
    if (!mounted) return;
    final l10n = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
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
    }
    await _loadCallLog(silent: true);
  }

  Color _callTypeColor(CallType? type) => callTypeVisualColor(
    type,
    defaultColor: Theme.of(context).colorScheme.onSurfaceVariant,
  );

  IconData _callTypeIcon(CallType? type) => callTypeIconData(type);

  // ── Build ───────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final l10n = AppLocalizations.of(context);
    if (_loading) {
      return _fontScoped(
        Center(
          child: CircularProgressIndicator(
            color: Theme.of(context).colorScheme.onSurface,
            strokeWidth: 1.5,
          ),
        ),
      );
    }

    if (_permissionDenied) {
      return _fontScoped(
        _EmptyState(
          icon: Icons.phone_locked,
          title: l10n.permissionNeeded,
          subtitle: l10n.grantPhonePermission,
          buttonLabel: l10n.openSettings,
          onButton: openAppSettings,
        ),
      );
    }

    final c = ConceptDColors.of(context);
    return _fontScoped(
      Column(
        children: [
          // Pill search bar (Concept D)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
            child: Container(
              decoration: BoxDecoration(
                color: c.surface,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: c.borderSubtle, width: 1),
              ),
              child: TextField(
                controller: _searchController,
                onChanged: (v) {
                  _searchDebounce?.cancel();
                  setState(() {
                    _searchQuery = v;
                    main_app.recentsSearchActiveNotifier.value = v.isNotEmpty;
                    if (v.isEmpty) _contactSearchHits = [];
                  });
                  if (v.isEmpty) {
                    _contactSearchGeneration++;
                    unawaited(_scheduleRebuild());
                    _scheduleResetScrollToTop();
                  } else {
                    _searchDebounce = Timer(
                      const Duration(milliseconds: 120),
                      () {
                        if (!mounted) return;
                        unawaited(_scheduleRebuild());
                        unawaited(_scheduleContactSearch());
                      },
                    );
                  }
                },
                style: context.dialerTextStyle(
                  DialerFontRole.primary,
                  TextStyle(color: c.textPrimary, fontSize: 14.5),
                ),
                decoration: InputDecoration(
                  hintText: l10n.searchRecentCalls,
                  hintStyle: context.dialerTextStyle(
                    DialerFontRole.secondary,
                    TextStyle(color: c.textMuted, fontSize: 14.5),
                  ),
                  prefixIcon: Icon(
                    Icons.search_rounded,
                    color: c.textSecondary,
                    size: 20,
                  ),
                  suffixIcon: _searchQuery.isNotEmpty
                      ? IconButton(
                          icon: Icon(
                            Icons.close_rounded,
                            color: c.textSecondary,
                            size: 18,
                          ),
                          onPressed: () {
                            _searchDebounce?.cancel();
                            setState(() {
                              _searchController.clear();
                              _searchQuery = '';
                              _contactSearchHits = [];
                              main_app.recentsSearchActiveNotifier.value = false;
                            });
                            _contactSearchGeneration++;
                            unawaited(_scheduleRebuild());
                            _scheduleResetScrollToTop();
                          },
                        )
                      : IconButton(
                          icon: Icon(
                            Icons.mic_none_rounded,
                            color: c.textSecondary,
                            size: 20,
                          ),
                          tooltip: l10n.voiceSearch,
                          onPressed: () async {
                            final spoken = await VoiceSearch.listenWithFeedback(
                              context,
                            );
                            if (spoken == null || !mounted) return;
                            setState(() {
                              _searchController.text = spoken;
                              _searchController.selection =
                                  TextSelection.fromPosition(
                                    TextPosition(offset: spoken.length),
                                  );
                              _searchQuery = spoken;
                              main_app.recentsSearchActiveNotifier.value = true;
                            });
                            unawaited(_scheduleRebuild());
                            unawaited(_scheduleContactSearch());
                          },
                        ),
                  filled: false,
                  border: InputBorder.none,
                  contentPadding: const EdgeInsets.symmetric(vertical: 11),
                ),
              ),
            ),
          ),

          // Unified inline Concept D filter pills
          ValueListenableBuilder<String>(
            valueListenable: main_app.recentsFilterNotifier,
            builder: (context, activeFilter, _) {
              return SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Row(
                  children: [
                    ConceptDFilterPill(
                      label: l10n.filterAll,
                      selected: _extraFilter == null && activeFilter == 'all',
                      onTap: () {
                        setState(() => _extraFilter = null);
                        if (activeFilter != 'all') {
                          main_app.recentsFilterNotifier.value = 'all';
                        }
                      },
                    ),
                    const SizedBox(width: 8),
                    ConceptDFilterPill(
                      label: l10n.filterMissed,
                      showRedDot: true,
                      selected:
                          _extraFilter == null && activeFilter == 'missed',
                      onTap: () {
                        setState(() => _extraFilter = null);
                        if (activeFilter != 'missed') {
                          main_app.recentsFilterNotifier.value = 'missed';
                        }
                      },
                    ),
                    const SizedBox(width: 8),
                    ConceptDFilterPill(
                      label: 'Notes',
                      selected: _extraFilter == 'notes',
                      onTap: () {
                        setState(() {
                          _extraFilter = _extraFilter == 'notes'
                              ? null
                              : 'notes';
                        });
                      },
                    ),
                    const SizedBox(width: 8),
                    ConceptDFilterPill(
                      label: 'Reminders',
                      selected: _extraFilter == 'reminders',
                      onTap: () {
                        setState(() {
                          _extraFilter = _extraFilter == 'reminders'
                              ? null
                              : 'reminders';
                        });
                      },
                    ),
                  ],
                ),
              );
            },
          ),

          // Call list
          Expanded(
            child: RefreshIndicator(
              color: Theme.of(context).colorScheme.onSurface,
              backgroundColor: Theme.of(context).colorScheme.surface,
              onRefresh: _loadCallLog,
              child: ValueListenableBuilder<List<String>>(
                valueListenable: BlockingManager.blockedNumbersNotifier,
                builder: (context, _, __) {
                  return ListenableBuilder(
                    listenable: main_app.recentsSearchShowContactsNotifier,
                    builder: (context, ___) {
                      if (_searchQuery.isNotEmpty) {
                        return _buildSearchResultsList(l10n);
                      }
                      final visibleItems = _applyExtraFilter(_flatItems);
                      if (visibleItems.isEmpty) {
                        return SingleChildScrollView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          child: SizedBox(
                            height: MediaQuery.sizeOf(context).height * 0.45,
                            child: _EmptyState(
                              icon: _extraFilter == 'notes'
                                  ? Icons.edit_note_rounded
                                  : _extraFilter == 'reminders'
                                  ? Icons.alarm_outlined
                                  : Icons.history,
                              title: _extraFilter == 'notes'
                                  ? 'No calls with notes'
                                  : _extraFilter == 'reminders'
                                  ? 'No calls with reminders'
                                  : l10n.noRecentCalls,
                              subtitle: _extraFilter == null
                                  ? l10n.callHistoryEmpty
                                  : 'Add one from any call card or Call History.',
                            ),
                          ),
                        );
                      }
                      return ListView.builder(
                        controller: _listScrollController,
                        scrollCacheExtent: const ScrollCacheExtent.pixels(250),
                        padding: const EdgeInsets.only(top: 4, bottom: 24),
                        itemCount: visibleItems.length,
                        itemBuilder: (context, idx) =>
                            _buildFlatItem(context, l10n, visibleItems[idx]),
                      );
                    },
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  List<Object> _applyExtraFilter(List<Object> items) {
    if (_extraFilter == null) return items;
    final out = <Object>[];
    String? pendingSection;
    for (final item in items) {
      if (item is _FavouritesRowMarker ||
          item is _FrequentHeader ||
          item is _RecentHistoryHeader) {
        continue;
      }
      if (item is String) {
        pendingSection = item;
        continue;
      }
      if (item is _GroupedCall) {
        final key = CallRingDurationService.normalizeNumberKey(item.number);
        final match = _extraFilter == 'notes'
            ? _notesByNumKey.containsKey(key)
            : _remindersByNumKey.containsKey(key);
        if (match) {
          if (pendingSection != null) {
            out.add(pendingSection);
            pendingSection = null;
          }
          out.add(item);
        }
      }
    }
    return out;
  }

  Future<void> _invokeRecentsCall(
    String number,
    int simIndex, {
    bool video = false,
  }) async {
    try {
      await _channel.invokeMethod(
        video ? 'placeVideoCall' : 'placeCallWithSim',
        {'number': number, 'simIndex': simIndex},
      );
    } on PlatformException catch (e) {
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        final msg = video
            ? (e.message?.isNotEmpty == true
                  ? e.message!
                  : l10n.couldNotPlaceVideoCall)
            : l10n.callError(e.message ?? '');
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(msg),
            backgroundColor: Theme.of(
              context,
            ).colorScheme.surfaceContainerHighest,
          ),
        );
      }
    }
  }

  void importFloatingDialpad(String number) {
    // Show the floating dialpad directly from recents screen
    showFloatingDialpad(
      context,
      initialDigits: number,
      onCall: (digits, simIndex) =>
          _invokeRecentsCall(digits, simIndex, video: false),
      onVideoCall: (digits, simIndex) =>
          _invokeRecentsCall(digits, simIndex, video: true),
    );
  }
}

// ─── Call tile (Google Phone style) ──────────────────────────────────────────

class _CallTile extends StatefulWidget {
  final _GroupedCall group;
  final bool isBlocked;
  final Map<String, int> ringDurationsByKey;
  final CallNoteEntry? note;
  final CallReminderItem? reminder;
  final VoidCallback? onMetaChanged;
  final Color typeColor;
  final IconData typeIcon;
  final VoidCallback onCallTap;
  final void Function(Offset) onLongPress;
  final VoidCallback onContactActionTap;
  final VoidCallback onHistoryTap;

  const _CallTile({
    required this.group,
    this.isBlocked = false,
    this.ringDurationsByKey = const {},
    this.note,
    this.reminder,
    this.onMetaChanged,
    required this.typeColor,
    required this.typeIcon,
    required this.onCallTap,
    required this.onLongPress,
    required this.onContactActionTap,
    required this.onHistoryTap,
  });

  @override
  State<_CallTile> createState() => _CallTileState();
}

class _CallTileState extends State<_CallTile>
    with SingleTickerProviderStateMixin {
  bool _expanded = false;
  late AnimationController _animController;
  late Animation<double> _expandAnimation;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 250),
    );
    _animController.addStatusListener(_onAnimStatusChanged);
    _expandAnimation = CurvedAnimation(
      parent: _animController,
      curve: Curves.easeInOut,
    );
  }

  void _onAnimStatusChanged(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && !_expanded && mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _animController.removeStatusListener(_onAnimStatusChanged);
    _animController.dispose();
    super.dispose();
  }

  void _toggleExpand() {
    if (!mounted) return;
    setState(() {
      _expanded = !_expanded;
      if (_expanded) {
        _animController.forward();
      } else {
        _animController.reverse();
      }
    });
  }

  Widget _buildExpandedEntryDetailRow(
    BuildContext context,
    CallLogEntry entry,
    String relativeTime,
    AppLocalizations l10n,
  ) {
    final cs = Theme.of(context).colorScheme;
    final locale = Localizations.localeOf(context).toString();
    final use24Hour = resolveUse24HourFormat(
      mode: main_app.timeFormatModeNotifier.value,
      systemUse24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    final dt = DateTime.fromMillisecondsSinceEpoch(entry.timestamp ?? 0);
    final clockTime = (entry.timestamp ?? 0) > 0
        ? buildClockFormat(locale, use24Hour: use24Hour).format(dt)
        : '';
    final typeText = callTypeLabel(l10n, entry.callType);
    final outcome = callOutcomeDetailLabel(
      l10n,
      entry,
      (sec) => RecordingLibraryService.formatDurationLabel(l10n, sec),
    );
    final ringLabel = CallRingDurationService.formatRingDuration(
      widget.ringDurationsByKey[CallRingDurationService.entryKey(entry)],
    );
    final simName = entry.simDisplayName?.trim() ?? '';
    final parts = <String>[
      if (typeText.isNotEmpty) typeText,
      if (clockTime.isNotEmpty) '$clockTime ($relativeTime)' else relativeTime,
      if (outcome.isNotEmpty && outcome != typeText) outcome,
      if (ringLabel != null) ringLabel,
      if (simName.isNotEmpty) simName,
    ];
    final entryColor = callTypeVisualColor(
      entry.callType,
      defaultColor: cs.onSurfaceVariant,
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 8.0),
      child: Row(
        children: [
          Icon(
            callTypeIconData(entry.callType),
            size: 14,
            color: entryColor,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              parts.join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.dialerTextStyle(
                DialerFontRole.secondary,
                TextStyle(
                  color: cs.onSurfaceVariant,
                  fontSize: 13,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = ConceptDColors.of(context);
    final group = widget.group;
    final l10n = AppLocalizations.of(context);
    final matchedContact = findContactByPhone(group.number);
    final liveName = matchedContact?.displayName.trim() ?? '';
    final resolvedName = liveName.isNotEmpty ? liveName : group.name;
    final displayName = resolvedName.isNotEmpty ? resolvedName : group.number;
    final isMissed =
        group.callType == CallType.missed ||
        group.callType == CallType.rejected;
    final dotColor = isMissed
        ? c.missed
        : (group.callType == CallType.incoming ||
              group.callType == CallType.wifiIncoming)
        ? c.incoming
        : c.outgoing;
    final ringLabel = group.entries.isNotEmpty
        ? CallRingDurationService.formatRingDuration(
            widget.ringDurationsByKey[CallRingDurationService.entryKey(
              group.entries.first,
            )],
          )
        : null;
    final use24Hour = resolveUse24HourFormat(
      mode: main_app.timeFormatModeNotifier.value,
      systemUse24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    final reminderLabel = widget.reminder != null
        ? buildClockFormat(
            Localizations.localeOf(context).toString(),
            use24Hour: use24Hour,
          ).format(
            DateTime.fromMillisecondsSinceEpoch(widget.reminder!.triggerAtMs),
          )
        : null;
    final typeText = callTypeLabel(l10n, group.callType);
    final subtitleText = [
      if (resolvedName.isNotEmpty) group.number else if (typeText.isNotEmpty) typeText,
      if (ringLabel != null) ringLabel,
      if (group.simDisplayName != null && group.simDisplayName!.isNotEmpty)
        group.simDisplayName!,
    ].join(' · ');

    return RepaintBoundary(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 4),
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Concept D vertical timeline rail
              SizedBox(
                width: 14,
                child: Column(
                  children: [
                    const SizedBox(height: 5),
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Expanded(child: Container(width: 1.5, color: c.borderSubtle)),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              // Main timeline column
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Text(
                          group.relativeTime,
                          style: TextStyle(
                            color: c.textMuted,
                            fontSize: 10.5,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        if (group.count > 1) ...[
                          const SizedBox(width: 6),
                          Text(
                            '(${group.count})',
                            style: TextStyle(
                              color: isMissed ? c.missed : c.textMuted,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                        const Spacer(),
                        if (reminderLabel != null && !_expanded)
                          ConceptDReminderBadge(
                            label: reminderLabel,
                            onTap: widget.onHistoryTap,
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Dismissible(
                      key: ValueKey(
                        'swipe_${group.number}_${group.timestamp ?? 0}_${group.callType?.index ?? 0}',
                      ),
                      direction: DismissDirection.startToEnd,
                      confirmDismiss: (_) async {
                        HapticFeedback.mediumImpact();
                        widget.onCallTap();
                        return false;
                      },
                      background: Container(
                        alignment: Alignment.centerLeft,
                        padding: const EdgeInsets.only(left: 18),
                        decoration: BoxDecoration(
                          color: c.incoming,
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: const Icon(
                          Icons.call_rounded,
                          color: Colors.black,
                          size: 20,
                        ),
                      ),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onLongPressStart: (details) =>
                            widget.onLongPress(details.globalPosition),
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 200),
                          decoration: BoxDecoration(
                            color: _expanded ? c.surface : Colors.transparent,
                            borderRadius: BorderRadius.circular(20),
                            border: _expanded
                                ? Border.all(color: c.borderStrong, width: 1)
                                : null,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              InkWell(
                                borderRadius: BorderRadius.circular(20),
                                onTap: _toggleExpand,
                                child: Padding(
                                  padding: EdgeInsets.symmetric(
                                    horizontal: _expanded ? 12 : 4,
                                    vertical: _expanded ? 12 : 6,
                                  ),
                                  child: Row(
                                    children: [
                                      if (!_expanded) ...[
                                        widget.isBlocked
                                            ? SizedBox(
                                                width: 40,
                                                height: 40,
                                                child: Center(
                                                  child: Icon(
                                                    Icons.block,
                                                    color: c.missed,
                                                    size: 20,
                                                  ),
                                                ),
                                              )
                                            : ContactAvatarSlot(
                                                baseSize: 40,
                                                surface:
                                                    ContactAvatarSurface.recents,
                                                child: ContactAvatar(
                                                  contactId:
                                                      matchedContact?.id ?? '',
                                                  displayName: displayName,
                                                  size: 40,
                                                  thumbnail:
                                                      matchedContact?.thumbnail,
                                                  photo: matchedContact?.photo,
                                                  fontSizeFactor: 0.38,
                                                  surface: ContactAvatarSurface
                                                      .recents,
                                                ),
                                              ),
                                        const SizedBox(width: 12),
                                      ],
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              displayName,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: context.dialerTextStyle(
                                                DialerFontRole.primary,
                                                TextStyle(
                                                  color: isMissed
                                                      ? c.missed
                                                      : c.textPrimary,
                                                  fontSize: _expanded ? 16 : 15,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Row(
                                              children: [
                                                Icon(
                                                  widget.typeIcon,
                                                  size: 13,
                                                  color: widget.typeColor,
                                                ),
                                                const SizedBox(width: 5),
                                                Expanded(
                                                  child: Text(
                                                    subtitleText,
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: context
                                                        .dialerTextStyle(
                                                          DialerFontRole
                                                              .secondary,
                                                          TextStyle(
                                                            color: isMissed &&
                                                                    _expanded
                                                                ? c.missed
                                                                : c
                                                                      .textSecondary,
                                                            fontSize: 12,
                                                          ),
                                                        ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ),
                                      ),
                                      if (!_expanded) ...[
                                        if (group.simDisplayName != null &&
                                            group.simDisplayName!.isNotEmpty)
                                          Padding(
                                            padding: const EdgeInsets.only(
                                              right: 8,
                                            ),
                                            child: ValueListenableBuilder<
                                              SimIconColorsState
                                            >(
                                              valueListenable:
                                                  main_app.simIconColorsNotifier,
                                              builder: (context, simColors, _) {
                                                final badge = simColors.resolve(
                                                  displayName:
                                                      group.simDisplayName,
                                                  brightness: Theme.of(
                                                    context,
                                                  ).brightness,
                                                  themeOutline: c.textMuted,
                                                );
                                                return SimBadge(
                                                  letter:
                                                      group.simDisplayName![0],
                                                  style: badge,
                                                );
                                              },
                                            ),
                                          ),
                                        ConceptDIconCircle(
                                          icon: Icons.call_outlined,
                                          size: 34,
                                          iconSize: 16,
                                          onTap: widget.onCallTap,
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                              if (widget.note != null && !_expanded)
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    56,
                                    0,
                                    4,
                                    6,
                                  ),
                                  child: Align(
                                    alignment: Alignment.centerLeft,
                                    child: ConceptDNoteChip(
                                      text: widget.note!.text,
                                      onTap: widget.onHistoryTap,
                                    ),
                                  ),
                                ),
                              if (_expanded || !_animController.isDismissed)
                                SizeTransition(
                                  sizeFactor: _expandAnimation,
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      12,
                                      0,
                                      12,
                                      12,
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        if (widget.note != null) ...[
                                          ConceptDNoteChip(
                                            text: widget.note!.text,
                                            onTap: () async {
                                              final saved =
                                                  await showConceptDNoteSheet(
                                                    context,
                                                    number: group.number,
                                                    timestampMs:
                                                        group.timestamp,
                                                    callLogId:
                                                        group.entries.isNotEmpty
                                                        ? group.entries.first.id
                                                        : null,
                                                    existing: widget.note,
                                                  );
                                              if (saved) {
                                                widget.onMetaChanged?.call();
                                              }
                                            },
                                          ),
                                          const SizedBox(height: 8),
                                        ],
                                        if (reminderLabel != null) ...[
                                          ConceptDReminderBadge(
                                            label: reminderLabel,
                                            onTap: widget.onHistoryTap,
                                          ),
                                          const SizedBox(height: 8),
                                        ],
                                        // 4 unified Concept D Action Pills
                                        Row(
                                          children: [
                                            Expanded(
                                              child: ConceptDActionPill(
                                                icon: Icons.call_rounded,
                                                label: 'Call',
                                                primary: true,
                                                onTap: widget.onCallTap,
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            Expanded(
                                              child: ConceptDActionPill(
                                                icon:
                                                    Icons.chat_bubble_outline_rounded,
                                                label: 'SMS',
                                                onTap: () async {
                                                  final clean = group.number
                                                      .trim();
                                                  if (clean.isEmpty) return;
                                                  const channel = MethodChannel(
                                                    'nothing_dialer/control',
                                                  );
                                                  try {
                                                    await channel.invokeMethod(
                                                      'openSmsApp',
                                                      {'number': clean},
                                                    );
                                                  } catch (_) {}
                                                },
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            Expanded(
                                              child: ConceptDActionPill(
                                                icon: Icons.edit_note_rounded,
                                                label: 'Note',
                                                onTap: () async {
                                                  final saved =
                                                      await showConceptDNoteSheet(
                                                        context,
                                                        number: group.number,
                                                        timestampMs:
                                                            group.timestamp,
                                                        callLogId:
                                                            group
                                                                .entries
                                                                .isNotEmpty
                                                            ? group
                                                                  .entries
                                                                  .first
                                                                  .id
                                                            : null,
                                                        existing: widget.note,
                                                      );
                                                  if (saved) {
                                                    widget.onMetaChanged
                                                        ?.call();
                                                  }
                                                },
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            Expanded(
                                              child: ConceptDActionPill(
                                                icon:
                                                    Icons.notifications_none_rounded,
                                                label: 'Remind',
                                                onTap: () async {
                                                  final created =
                                                      await showConceptDReminderSheet(
                                                        context,
                                                        number: group.number,
                                                        contactName:
                                                            resolvedName
                                                                .isNotEmpty
                                                            ? resolvedName
                                                            : null,
                                                      );
                                                  if (created != null) {
                                                    widget.onMetaChanged
                                                        ?.call();
                                                  }
                                                },
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 10),
                                        // Secondary details & history links
                                        if (group.entries.length > 1) ...[
                                          for (
                                            int i = 0;
                                            i <
                                                (group.entries.length > 4
                                                    ? 4
                                                    : group.entries.length);
                                            i++
                                          )
                                            _buildExpandedEntryDetailRow(
                                              context,
                                              group.entries[i],
                                              group.entryRelativeTimes[i],
                                              l10n,
                                            ),
                                          const SizedBox(height: 4),
                                        ],
                                        Row(
                                          children: [
                                            TextButton.icon(
                                              style: TextButton.styleFrom(
                                                foregroundColor:
                                                    c.textSecondary,
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                      vertical: 4,
                                                    ),
                                                minimumSize: Size.zero,
                                                tapTargetSize:
                                                    MaterialTapTargetSize
                                                        .shrinkWrap,
                                              ),
                                              onPressed: widget.onHistoryTap,
                                              icon: const Icon(
                                                Icons.history_rounded,
                                                size: 14,
                                              ),
                                              label: Text(
                                                l10n.history,
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            TextButton.icon(
                                              style: TextButton.styleFrom(
                                                foregroundColor:
                                                    c.textSecondary,
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                      vertical: 4,
                                                    ),
                                                minimumSize: Size.zero,
                                                tapTargetSize:
                                                    MaterialTapTargetSize
                                                        .shrinkWrap,
                                              ),
                                              onPressed: () {
                                                if (_expanded) _toggleExpand();
                                                widget.onContactActionTap();
                                              },
                                              icon: Icon(
                                                resolvedName.isNotEmpty
                                                    ? Icons.person_outline
                                                    : Icons.person_add_outlined,
                                                size: 14,
                                              ),
                                              label: Text(
                                                resolvedName.isNotEmpty
                                                    ? l10n.viewContact
                                                    : l10n.addToContact,
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ─── Recents long-press context menu (small flat popup) ───────────────────────

class _RecentsMenuItemSpec {
  final IconData icon;
  final String label;
  final String value;
  final Color? iconColor;
  final Color? textColor;

  const _RecentsMenuItemSpec({
    required this.icon,
    required this.label,
    required this.value,
    this.iconColor,
    this.textColor,
  });
}

class _RecentsMenuLayoutDelegate extends SingleChildLayoutDelegate {
  _RecentsMenuLayoutDelegate({
    required this.anchor,
    required this.screenSize,
    required this.safePadding,
  });

  final Offset anchor;
  final Size screenSize;
  final EdgeInsets safePadding;

  static const double _margin = 8;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final maxW = math.max(
      0.0,
      screenSize.width - safePadding.horizontal - _margin * 2,
    );
    final maxH = math.max(
      0.0,
      screenSize.height - safePadding.vertical - _margin * 2,
    );
    return BoxConstraints.loose(Size(maxW, maxH));
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final minX = safePadding.left + _margin;
    final minY = safePadding.top + _margin;
    final maxX =
        screenSize.width - safePadding.right - _margin - childSize.width;
    final maxY =
        screenSize.height - safePadding.bottom - _margin - childSize.height;
    var x = anchor.dx;
    var y = anchor.dy;
    x = x.clamp(minX, math.max(minX, maxX));
    y = y.clamp(minY, math.max(minY, maxY));
    return Offset(x, y);
  }

  @override
  bool shouldRelayout(covariant _RecentsMenuLayoutDelegate oldDelegate) {
    return anchor != oldDelegate.anchor ||
        screenSize != oldDelegate.screenSize ||
        safePadding != oldDelegate.safePadding;
  }
}

// ─── Empty state ─────────────────────────────────────────────────────────────

class _EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final String? buttonLabel;
  final VoidCallback? onButton;

  const _EmptyState({
    required this.icon,
    required this.title,
    required this.subtitle,
    this.buttonLabel,
    this.onButton,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            size: 48,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          SizedBox(height: 16),
          Text(
            title,
            style: context.dialerTextStyle(
              DialerFontRole.secondary,
              TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontSize: 16,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            subtitle,
            style: context.dialerTextStyle(
              DialerFontRole.secondary,
              TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontSize: 13,
              ),
            ),
            textAlign: TextAlign.center,
          ),
          if (buttonLabel != null) ...[
            SizedBox(height: 20),
            TextButton(
              onPressed: onButton,
              child: Text(
                buttonLabel!,
                style: context.dialerTextStyle(
                  DialerFontRole.button,
                  TextStyle(color: Theme.of(context).colorScheme.primary),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
