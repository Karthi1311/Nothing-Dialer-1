import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_contacts/flutter_contacts.dart';
import 'package:nothing_dialer/l10n/app_localizations.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../extensions/dialer_text_style.dart';
import '../main.dart' as main_app;
import '../services/app_font_config.dart';
import '../services/call_notes_service.dart';
import '../services/call_ring_duration_service.dart';
import '../services/contact_photo_cache.dart';
import '../services/contact_sim_prefs.dart';
import '../services/contacts_cache.dart';
import '../services/contacts_compute.dart';
import '../services/dialer_contacts_loader.dart';
import '../services/favourites_manager.dart';
import '../services/japanese_contact_sort.dart';
import '../services/voice_search.dart';
import '../widgets/concept_d_widgets.dart';
import '../widgets/contact_avatar.dart';
import '../widgets/dialer_font_scope.dart';
import 'contact_detail_screen.dart';
import 'sim_picker_sheet.dart';

enum _ContactsFilter { all, favs, notes, sim1, sim2 }

class _ContactSectionGroup {
  final String label;
  final List<Contact> contacts;
  const _ContactSectionGroup({required this.label, required this.contacts});
}

/// Displays phone contacts synced from the device address book in the solid
/// Nothing OS 3.0 Concept D style (zero glass, zero blur).
class ContactsScreen extends StatefulWidget {
  const ContactsScreen({super.key});

  @override
  State<ContactsScreen> createState() => _ContactsScreenState();
}

class _ContactsScreenState extends State<ContactsScreen> {
  static const _channel = MethodChannel('nothing_dialer/control');
  static const _myCardNameKey = 'my_card_name_v1';
  static const _myCardNumberKey = 'my_card_number_v1';

  static const double _rowHeight = 64.0;
  static const double _dividerHeight = 1.0;
  static const double _cardBorderTotal = 2.0;
  static const double _sectionHeaderHeight = 36.0;
  static const double _sectionCardGap = 6.0;
  static const double _speedDialBlockHeight = 132.0;

  Widget _fontScoped(Widget child) =>
      DialerFontScope(surface: DialerFontSurface.contacts, child: child);

  List<_ContactSectionGroup> _groups = [];
  List<double> _sectionOffsets = [];
  Map<String, int> _fixedSimByContactId = const {};
  Set<String> _noteNumKeys = const {};
  String _myCardName = '';
  String _myCardNumber = '';
  _ContactsFilter _filter = _ContactsFilter.all;
  String? _activeSectionLabel;
  int _visibleContactCount = 0;
  int _totalContactsOnDevice = 0;
  bool _loading = true;
  bool _permissionDenied = false;
  bool _contactsLoadedOnce = false;
  bool _searching = false;
  bool _showCreateNewInSearch = false;

  final _searchController = TextEditingController();
  final ScrollController _listScrollController = ScrollController();
  Timer? _searchRebuild;

  @override
  void initState() {
    super.initState();
    _loadContacts();
    _searchController.addListener(_onSearch);
    _listScrollController.addListener(_onScrollUpdateActiveSection);
    main_app.clearContactsSearchTickNotifier.addListener(
      _handleExternalClearSearch,
    );
    main_app.contactsRefreshTickNotifier.addListener(_handleContactsRefreshTick);
    FavouritesManager.favouritesNotifier.addListener(_onFavouritesChanged);
  }

  @override
  void dispose() {
    _searchRebuild?.cancel();
    FavouritesManager.favouritesNotifier.removeListener(_onFavouritesChanged);
    main_app.contactsRefreshTickNotifier.removeListener(
      _handleContactsRefreshTick,
    );
    main_app.clearContactsSearchTickNotifier.removeListener(
      _handleExternalClearSearch,
    );
    main_app.contactsSearchActiveNotifier.value = false;
    _listScrollController.removeListener(_onScrollUpdateActiveSection);
    _listScrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _onFavouritesChanged() {
    if (!mounted) return;
    final snap = ContactsCache.snapshot;
    if (snap != null) {
      _rebuildGroups(snap, _searchController.text);
    } else {
      setState(() {});
    }
  }

  void _onScrollUpdateActiveSection() {
    if (!_listScrollController.hasClients || _groups.isEmpty) return;
    final offset = _listScrollController.offset;
    String nextActive = _groups.first.label;
    for (int i = 0; i < _sectionOffsets.length && i < _groups.length; i++) {
      if (offset + 24 >= _sectionOffsets[i]) {
        nextActive = _groups[i].label;
      } else {
        break;
      }
    }
    if (nextActive != _activeSectionLabel && mounted) {
      setState(() => _activeSectionLabel = nextActive);
    }
  }

  void _handleExternalClearSearch() {
    if (!mounted || _searchController.text.isEmpty) return;
    _searchRebuild?.cancel();
    _searchController.clear();
    setState(() => _searching = false);
    main_app.contactsSearchActiveNotifier.value = false;
    final snap = ContactsCache.snapshot;
    if (snap != null) {
      _rebuildGroups(snap, '');
    }
    _scheduleResetScrollToTop();
  }

  void _handleContactsRefreshTick() {
    if (!mounted) return;
    unawaited(_loadContacts());
  }

  void _scheduleResetScrollToTop() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_listScrollController.hasClients) return;
      _listScrollController.jumpTo(0);
    });
  }

  int? _resolveFixedSimSync(SharedPreferences prefs, Contact c) {
    final mode = prefs.getString('pref_sim_mode_${c.id}');
    final idx = prefs.getInt('pref_sim_${c.id}');
    if (mode == 'fixed' && idx != null && idx >= 0) return idx;
    if (mode == 'ask') return null;
    if (mode == null && idx != null && idx >= 0) return idx;
    for (final p in c.phones) {
      final key = ContactSimPrefs.normalizeNumberKey(p.number);
      if (key.isEmpty) continue;
      final nMode = prefs.getString('pref_sim_num_mode_$key');
      final nIdx = prefs.getInt('pref_sim_num_$key');
      if (nMode == 'fixed' && nIdx != null && nIdx >= 0) return nIdx;
      if (nMode == 'ask') return null;
    }
    return null;
  }

  Future<void> _refreshContactMeta(List<Contact> contacts) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final notes = await CallNotesService.getAll();
      final simMap = <String, int>{};
      for (final c in contacts) {
        final fixed = _resolveFixedSimSync(prefs, c);
        if (fixed != null) {
          simMap[c.id] = fixed;
        }
      }
      final noteKeys = <String>{
        for (final n in notes)
          if (CallRingDurationService.normalizeNumberKey(n.number).isNotEmpty)
            CallRingDurationService.normalizeNumberKey(n.number),
      };
      final cardName = prefs.getString(_myCardNameKey) ?? '';
      final cardNumber = prefs.getString(_myCardNumberKey) ?? '';
      if (!mounted) return;
      _fixedSimByContactId = simMap;
      _noteNumKeys = noteKeys;
      _myCardName = cardName;
      _myCardNumber = cardNumber;
      _rebuildGroups(contacts, _searchController.text);
    } catch (_) {
      // Keep list responsive even if auxiliary metadata fails to load.
    }
  }

  Future<void> _loadContacts({bool forceRefresh = false}) async {
    if (!_contactsLoadedOnce) {
      setState(() => _loading = true);
    }
    if (forceRefresh) {
      ContactPhotoCache.clear();
    }
    var status = await Permission.contacts.status;
    if (!status.isGranted) {
      status = await Permission.contacts.request();
    }
    if (!status.isGranted) {
      setState(() {
        _loading = false;
        _permissionDenied = true;
      });
      return;
    }
    try {
      final contacts = await ContactsCache.load(
        forceRefresh: forceRefresh,
        fetch: DialerContactsLoader.fetchForCache,
      );
      if (!mounted) return;
      _totalContactsOnDevice = contacts.length;
      _rebuildGroups(contacts, _searchController.text);
      if (mounted) {
        _contactsLoadedOnce = true;
        setState(() {
          _loading = false;
          _permissionDenied = false;
        });
      }
      unawaited(_refreshContactMeta(contacts));
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  bool _contactHasNote(Contact c) {
    if (_noteNumKeys.isEmpty) return false;
    for (final p in c.phones) {
      final key = CallRingDurationService.normalizeNumberKey(p.number);
      if (key.isNotEmpty && _noteNumKeys.contains(key)) return true;
    }
    return false;
  }

  bool _contactIsFav(Contact c) {
    for (final p in c.phones) {
      if (FavouritesManager.isFavourite(p.number)) return true;
    }
    return false;
  }

  List<Contact> _applyFilter(List<Contact> contacts) {
    return switch (_filter) {
      _ContactsFilter.all => contacts,
      _ContactsFilter.favs => contacts.where(_contactIsFav).toList(),
      _ContactsFilter.notes => contacts.where(_contactHasNote).toList(),
      _ContactsFilter.sim1 =>
        contacts.where((c) => _fixedSimByContactId[c.id] == 0).toList(),
      _ContactsFilter.sim2 =>
        contacts.where((c) => _fixedSimByContactId[c.id] == 1).toList(),
    };
  }

  bool get _shouldShowSpeedDial =>
      _searchController.text.trim().isEmpty && _filter == _ContactsFilter.all;

  void _rebuildGroups(List<Contact> contacts, String query) {
    final appLocale = Localizations.localeOf(context);
    final deviceLocale = WidgetsBinding.instance.platformDispatcher.locale;
    final japaneseSort = shouldUseJapaneseContactSort(
      appLocale: appLocale,
      deviceLocale: deviceLocale,
    );
    final filtered = _applyFilter(contacts);
    final rows = <Map<String, dynamic>>[
      for (final c in filtered)
        <String, dynamic>{
          'id': c.id,
          'displayName': c.displayName,
          'phoneticName': contactPhoneticReading(c),
          'phones': c.phones.map((p) => p.number).join(' '),
        },
    ];
    final flatMaps = contactsComputeMain(
      ContactsComputeArgs(
        rows: rows,
        query: query,
        japaneseSort: japaneseSort,
      ),
    );
    if (!mounted) return;
    final byId = {for (final c in filtered) c.id: c};
    final groups = <_ContactSectionGroup>[];
    String? currentLabel;
    List<Contact> currentContacts = [];
    var contactCount = 0;

    for (final m in flatMaps) {
      final kind = m['kind'] as String;
      if (kind == 'section') {
        if (currentLabel != null && currentContacts.isNotEmpty) {
          groups.add(
            _ContactSectionGroup(label: currentLabel, contacts: currentContacts),
          );
        }
        currentLabel = m['label'] as String;
        currentContacts = [];
      } else if (kind == 'contact_id') {
        final id = m['id'] as String;
        final c = byId[id];
        if (c != null) {
          currentContacts.add(c);
          contactCount++;
        }
      }
    }
    if (currentLabel != null && currentContacts.isNotEmpty) {
      groups.add(
        _ContactSectionGroup(label: currentLabel, contacts: currentContacts),
      );
    }

    final showCreateInSearch = query.trim().isNotEmpty;
    final offsets = <double>[];
    double cursor =
        (_shouldShowSpeedDial ? _speedDialBlockHeight : 0.0) +
        (showCreateInSearch ? 56.0 : 0.0);
    for (final g in groups) {
      offsets.add(cursor);
      final rowsH = g.contacts.length * _rowHeight;
      final dividersH = g.contacts.length > 1
          ? (g.contacts.length - 1) * _dividerHeight
          : 0.0;
      cursor +=
          _sectionHeaderHeight + rowsH + dividersH + _cardBorderTotal + _sectionCardGap;
    }

    setState(() {
      _groups = groups;
      _sectionOffsets = offsets;
      _visibleContactCount = contactCount;
      _showCreateNewInSearch = showCreateInSearch;
      _activeSectionLabel = groups.isNotEmpty ? groups.first.label : null;
    });
  }

  void _onSearch() {
    main_app.contactsSearchActiveNotifier.value =
        _searchController.text.isNotEmpty;
    _searchRebuild?.cancel();
    _searchRebuild = Timer(const Duration(milliseconds: 60), () {
      if (!mounted) return;
      final snap = ContactsCache.snapshot;
      if (snap == null) return;
      _rebuildGroups(snap, _searchController.text);
    });
  }

  void _setFilter(_ContactsFilter next) {
    if (_filter == next) return;
    HapticFeedback.selectionClick();
    _filter = next;
    final snap = ContactsCache.snapshot;
    if (snap != null) {
      _rebuildGroups(snap, _searchController.text);
    } else {
      setState(() {});
    }
    _scheduleResetScrollToTop();
  }

  void _jumpToSectionIndex(int index) {
    if (index < 0 || index >= _sectionOffsets.length || index >= _groups.length) {
      return;
    }
    final label = _groups[index].label;
    if (label != _activeSectionLabel) {
      HapticFeedback.selectionClick();
      setState(() => _activeSectionLabel = label);
    }
    if (!_listScrollController.hasClients) return;
    final maxExtent = _listScrollController.position.maxScrollExtent;
    final target = _sectionOffsets[index].clamp(0.0, maxExtent);
    _listScrollController.jumpTo(target);
  }

  Future<void> _call(String number) async {
    final clean = number.trim();
    if (clean.isEmpty) return;
    HapticFeedback.mediumImpact();

    final simIndex = await showSimPicker(context);
    if (simIndex == null || !mounted) return;

    try {
      await _channel.invokeMethod('placeCallWithSim', {
        'number': clean,
        'simIndex': simIndex,
      });
    } on PlatformException catch (e) {
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.callError(e.message ?? ''))),
        );
      }
    }
  }

  Future<void> _message(String number) async {
    final clean = number.trim();
    if (clean.isEmpty) return;
    HapticFeedback.selectionClick();
    try {
      await _channel.invokeMethod('openSmsApp', {'number': clean});
    } on PlatformException catch (e) {
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.genericError(e.message ?? ''))),
        );
      }
    }
  }

  Future<void> _dialVoicemail() async {
    final simIndex = await showSimPicker(context);
    if (simIndex == null || !mounted) return;
    String? vmNumber;
    try {
      vmNumber = await _channel.invokeMethod<String>('getVoiceMailNumber', {
        'simIndex': simIndex,
      });
    } catch (_) {}
    if (!mounted) return;
    final cleaned = vmNumber?.trim() ?? '';
    if (cleaned.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).speedDialVoicemail),
        ),
      );
      return;
    }
    try {
      await _channel.invokeMethod('placeCallWithSim', {
        'number': cleaned,
        'simIndex': simIndex,
      });
    } on PlatformException catch (e) {
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.callError(e.message ?? ''))),
        );
      }
    }
  }

  Future<void> _addContact() async {
    await FlutterContacts.openExternalInsert();
    await _loadContacts(forceRefresh: true);
  }

  Future<void> _showContactDetail(Contact contact) async {
    final result = await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => ContactDetailScreen(contact: contact)),
    );
    if (result == true) {
      await _loadContacts(forceRefresh: true);
    } else if (mounted) {
      final snap = ContactsCache.snapshot;
      if (snap != null) {
        unawaited(_refreshContactMeta(snap));
      }
    }
  }

  String _stripVCardLineBreaks(String raw) =>
      raw.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();

  Future<void> _shareMyCard() async {
    final name = _stripVCardLineBreaks(_myCardName);
    final number = _stripVCardLineBreaks(_myCardNumber);
    if (name.isEmpty && number.isEmpty) {
      await _editMyCard();
      return;
    }
    final lines = <String>[
      'BEGIN:VCARD',
      'VERSION:3.0',
      if (name.isNotEmpty) 'FN:$name',
      if (number.isNotEmpty) 'TEL;TYPE=CELL:$number',
      'END:VCARD',
    ];
    await Share.share(
      lines.join('\n'),
      subject: name.isNotEmpty ? name : 'My Contact Card',
    );
  }

  Future<void> _editMyCard() async {
    final c = ConceptDColors.of(context);
    final nameCtrl = TextEditingController(text: _myCardName);
    final numCtrl = TextEditingController(text: _myCardNumber);
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
        child: SafeArea(
          child: Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: c.borderStrong, width: 1),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: c.borderStrong,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  'MY CARD',
                  style: ctx.dialerTextStyle(
                    DialerFontRole.pageTitle,
                    TextStyle(
                      fontSize: 18,
                      letterSpacing: 1.0,
                      color: c.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: nameCtrl,
                  maxLength: 80,
                  textCapitalization: TextCapitalization.words,
                  style: TextStyle(color: c.textPrimary, fontSize: 14),
                  decoration: InputDecoration(
                    labelText: 'Name',
                    filled: true,
                    fillColor: c.surfaceRaised,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: c.borderSubtle),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: c.borderSubtle),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: numCtrl,
                  maxLength: 32,
                  keyboardType: TextInputType.phone,
                  style: TextStyle(color: c.textPrimary, fontSize: 14),
                  decoration: InputDecoration(
                    labelText: 'Phone number',
                    filled: true,
                    fillColor: c.surfaceRaised,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: c.borderSubtle),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: c.borderSubtle),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    if (_myCardName.isNotEmpty || _myCardNumber.isNotEmpty) ...[
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: c.missed,
                            side: BorderSide(
                              color: c.missed.withValues(alpha: 0.5),
                            ),
                            shape: const StadiumBorder(),
                            padding: const EdgeInsets.symmetric(vertical: 12),
                          ),
                          onPressed: () {
                            nameCtrl.clear();
                            numCtrl.clear();
                            Navigator.pop(ctx, true);
                          },
                          child: const Text('Clear'),
                        ),
                      ),
                      const SizedBox(width: 10),
                    ],
                    Expanded(
                      flex: 2,
                      child: FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: c.activePillBg,
                          foregroundColor: c.activePillFg,
                          shape: const StadiumBorder(),
                          padding: const EdgeInsets.symmetric(vertical: 12),
                        ),
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('Save'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    final nextName = _stripVCardLineBreaks(nameCtrl.text);
    final nextNum = _stripVCardLineBreaks(numCtrl.text);
    nameCtrl.dispose();
    numCtrl.dispose();
    if (saved != true || !mounted) return;
    final prefs = await SharedPreferences.getInstance();
    final safeName = nextName.length > 80 ? nextName.substring(0, 80) : nextName;
    final safeNum = nextNum.length > 32 ? nextNum.substring(0, 32) : nextNum;
    await prefs.setString(_myCardNameKey, safeName);
    await prefs.setString(_myCardNumberKey, safeNum);
    if (!mounted) return;
    setState(() {
      _myCardName = safeName;
      _myCardNumber = safeNum;
    });
  }

  Future<void> _openSpeedDialPicker() async {
    final all = (ContactsCache.snapshot ?? const <Contact>[])
        .where((c) => c.phones.isNotEmpty)
        .toList();
    if (all.isEmpty) {
      await _addContact();
      return;
    }
    final c = ConceptDColors.of(context);
    String q = '';
    final picked = await showModalBottomSheet<Contact>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final ql = q.trim().toLowerCase();
          final matches = ql.isEmpty
              ? all
              : all
                    .where(
                      (ct) =>
                          ct.displayName.toLowerCase().contains(ql) ||
                          ct.phones.any((p) => p.number.toLowerCase().contains(ql)),
                    )
                    .toList();
          return SafeArea(
            child: Container(
              height: MediaQuery.sizeOf(ctx).height * 0.65,
              margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              decoration: BoxDecoration(
                color: c.surface,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: c.borderStrong, width: 1),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: c.borderStrong,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'ADD TO SPEED DIAL',
                    style: ctx.dialerTextStyle(
                      DialerFontRole.pageTitle,
                      TextStyle(
                        fontSize: 16,
                        letterSpacing: 1.0,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    onChanged: (v) => setSheetState(() => q = v),
                    style: TextStyle(color: c.textPrimary, fontSize: 14),
                    decoration: InputDecoration(
                      hintText: 'Search contacts…',
                      hintStyle: TextStyle(color: c.textMuted, fontSize: 14),
                      prefixIcon: Icon(Icons.search_rounded, size: 18, color: c.textMuted),
                      filled: true,
                      fillColor: c.surfaceRaised,
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(999),
                        borderSide: BorderSide(color: c.borderSubtle),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(999),
                        borderSide: BorderSide(color: c.borderSubtle),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: ListView.builder(
                      itemCount: matches.length,
                      itemBuilder: (_, i) {
                        final ct = matches[i];
                        final firstNum = ct.phones.first.number;
                        final isFav = FavouritesManager.isFavourite(firstNum);
                        return ListTile(
                          dense: true,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                          leading: ContactAvatar(
                            contactId: ct.id,
                            displayName: ct.displayName,
                            size: 36,
                            thumbnail: ct.thumbnail,
                            photo: ct.photo,
                          ),
                          title: Text(
                            ct.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: c.textPrimary, fontSize: 14),
                          ),
                          subtitle: Text(
                            firstNum,
                            style: TextStyle(color: c.textSecondary, fontSize: 11.5),
                          ),
                          trailing: Icon(
                            isFav ? Icons.star_rounded : Icons.add_circle_outline_rounded,
                            color: isFav ? c.nothingRed : c.textSecondary,
                            size: 20,
                          ),
                          onTap: () => Navigator.pop(ctx, ct),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (picked == null || picked.phones.isEmpty || !mounted) return;
    await FavouritesManager.addFavourite(
      FavouriteEntry(
        id: picked.id,
        number: picked.phones.first.number,
        name: picked.displayName,
      ),
    );
  }

  Contact? _findContactForFavourite(FavouriteEntry fav) {
    final snap = ContactsCache.snapshot;
    if (snap == null) return null;
    if (fav.id.isNotEmpty) {
      for (final ct in snap) {
        if (ct.id == fav.id) return ct;
      }
    }
    final key = CallRingDurationService.normalizeNumberKey(fav.number);
    if (key.isEmpty) return null;
    for (final ct in snap) {
      if (ct.phones.any(
        (p) => CallRingDurationService.normalizeNumberKey(p.number) == key,
      )) {
        return ct;
      }
    }
    return null;
  }

  Widget _buildMyCardBanner(ConceptDColors c) {
    final hasData = _myCardName.isNotEmpty || _myCardNumber.isNotEmpty;
    final title = _myCardName.isNotEmpty ? _myCardName : 'My Card';
    final subtitle = _myCardNumber.isNotEmpty
        ? _myCardNumber
        : 'Tap to set up your contact card';

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Material(
        color: c.surface,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _editMyCard,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: c.borderSubtle, width: 1),
            ),
            child: Row(
              children: [
                ConceptDDottedRing(
                  size: 44,
                  color: hasData ? c.nothingRed : c.borderStrong,
                  child: Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: c.surfaceRaised,
                      shape: BoxShape.circle,
                    ),
                    alignment: Alignment.center,
                    child: hasData
                        ? Text(
                            title.substring(0, 1).toUpperCase(),
                            style: context.dialerTextStyle(
                              DialerFontRole.sectionHeader,
                              TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                                color: c.textPrimary,
                              ),
                            ),
                          )
                        : Icon(
                            Icons.person_outline_rounded,
                            size: 18,
                            color: c.textSecondary,
                          ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.dialerTextStyle(
                                DialerFontRole.primary,
                                TextStyle(
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: c.surfaceRaised,
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(color: c.borderSubtle),
                            ),
                            child: Text(
                              'YOU',
                              style: TextStyle(
                                fontSize: 8.5,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 0.6,
                                color: c.textSecondary,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 1),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: hasData ? c.textSecondary : c.textMuted,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                ConceptDIconCircle(
                  icon: hasData ? Icons.share_outlined : Icons.edit_outlined,
                  size: 34,
                  iconSize: 16,
                  tooltip: hasData ? 'Share My Card' : 'Edit My Card',
                  onTap: hasData ? _shareMyCard : _editMyCard,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSpeedDialSection(ConceptDColors c) {
    return ValueListenableBuilder<List<FavouriteEntry>>(
      valueListenable: FavouritesManager.favouritesNotifier,
      builder: (context, favs, _) {
        final items = favs.take(6).toList();
        return SizedBox(
          height: _speedDialBlockHeight,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const ConceptDSectionHeader(
                label: 'SPEED DIAL',
                padding: EdgeInsets.fromLTRB(16, 10, 28, 10),
              ),
              SizedBox(
                height: 86,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.fromLTRB(16, 0, 32, 0),
                  children: [
                    _SpeedDialSlot(
                      badge: '1',
                      label: 'VM',
                      dottedColor: c.borderStrong,
                      onTap: _dialVoicemail,
                      child: Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          color: c.surface,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          Icons.voicemail_rounded,
                          size: 20,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    for (int i = 0; i < items.length; i++) ...[
                      Builder(
                        builder: (_) {
                          final fav = items[i];
                          final matched = _findContactForFavourite(fav);
                          final display = fav.name.trim().isNotEmpty
                              ? fav.name.trim()
                              : fav.number;
                          final shortLabel = display.split(' ').first;
                          return _SpeedDialSlot(
                            badge: '${i + 2}',
                            label: shortLabel,
                            dottedColor: i == 0 ? c.nothingRed : c.borderStrong,
                            onTap: () => _call(fav.number),
                            onLongPress: matched != null
                                ? () => _showContactDetail(matched)
                                : null,
                            child: ContactAvatar(
                              contactId: matched?.id ?? fav.id,
                              displayName: display,
                              size: 46,
                              thumbnail: matched?.thumbnail,
                              photo: matched?.photo,
                            ),
                          );
                        },
                      ),
                      const SizedBox(width: 14),
                    ],
                    _SpeedDialSlot(
                      label: 'Add',
                      dottedColor: c.borderSubtle,
                      onTap: _openSpeedDialPicker,
                      child: Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          color: c.surfaceRaised,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          Icons.add_rounded,
                          size: 22,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildAlphabetRail(ConceptDColors c) {
    if (_searching || _groups.length < 2) return const SizedBox.shrink();
    return Positioned(
      right: 2,
      top: 12,
      bottom: 24,
      child: Center(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final maxHeight = constraints.maxHeight;
            final perItem = (maxHeight / _groups.length).clamp(11.0, 18.0);
            final railHeight = perItem * _groups.length;

            void handleOffset(double dy) {
              final idx = (dy / perItem).floor().clamp(0, _groups.length - 1);
              _jumpToSectionIndex(idx);
            }

            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (d) => handleOffset(d.localPosition.dy),
              onVerticalDragStart: (d) => handleOffset(d.localPosition.dy),
              onVerticalDragUpdate: (d) => handleOffset(d.localPosition.dy),
              child: Container(
                width: 22,
                height: railHeight,
                padding: const EdgeInsets.symmetric(vertical: 2),
                decoration: BoxDecoration(
                  color: c.surface.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: c.borderSubtle.withValues(alpha: 0.6),
                    width: 0.5,
                  ),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    for (final g in _groups)
                      Builder(
                        builder: (_) {
                          final active = g.label == _activeSectionLabel;
                          return Container(
                            width: 15,
                            height: 15,
                            alignment: Alignment.center,
                            decoration: active
                                ? const BoxDecoration(
                                    color: ConceptDColors.kNothingRed,
                                    shape: BoxShape.circle,
                                  )
                                : null,
                            child: Text(
                              g.label,
                              style: TextStyle(
                                fontSize: 8.5,
                                height: 1.0,
                                fontWeight: active
                                    ? FontWeight.w800
                                    : FontWeight.w600,
                                color: active ? Colors.white : c.textMuted,
                              ),
                            ),
                          );
                        },
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final c = ConceptDColors.of(context);

    if (_loading) {
      return _fontScoped(
        Center(
          child: CircularProgressIndicator(
            color: c.textPrimary,
            strokeWidth: 1.5,
          ),
        ),
      );
    }
    if (_permissionDenied) {
      return _fontScoped(
        _EmptyState(
          icon: Icons.contacts,
          title: l10n.permissionNeeded,
          subtitle: l10n.grantContactsPermission,
          buttonLabel: l10n.openSettings,
          onButton: openAppSettings,
        ),
      );
    }
    if (_totalContactsOnDevice == 0) {
      return _fontScoped(
        _EmptyState(
          icon: Icons.person_outline,
          title: l10n.noContactsFound,
          subtitle: l10n.contactsEmptySubtitle,
          buttonLabel: l10n.createNewContact,
          onButton: _addContact,
        ),
      );
    }

    final showRail = !_searching && _groups.length >= 2;
    final listRightPad = showRail ? 28.0 : 16.0;
    final headerExtraCount =
        (_shouldShowSpeedDial ? 1 : 0) + (_showCreateNewInSearch ? 1 : 0);

    return _fontScoped(
      Column(
        children: [
          // ─ Pill search bar + New contact button ─
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
            child: Row(
              children: [
                Expanded(
                  child: Container(
                    height: 44,
                    decoration: BoxDecoration(
                      color: c.surface,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: c.borderSubtle, width: 1),
                    ),
                    child: TextField(
                      controller: _searchController,
                      style: context.dialerTextStyle(
                        DialerFontRole.primary,
                        TextStyle(color: c.textPrimary, fontSize: 14.5),
                      ),
                      decoration: InputDecoration(
                        hintText: l10n.searchContacts,
                        hintStyle: context.dialerTextStyle(
                          DialerFontRole.secondary,
                          TextStyle(color: c.textMuted, fontSize: 14.5),
                        ),
                        prefixIcon: Icon(
                          Icons.search_rounded,
                          color: c.textMuted,
                          size: 19,
                        ),
                        suffixIcon: _searching
                            ? IconButton(
                                icon: Icon(
                                  Icons.close_rounded,
                                  color: c.textSecondary,
                                  size: 18,
                                ),
                                onPressed: () {
                                  _searchController.clear();
                                  main_app.contactsSearchActiveNotifier.value =
                                      false;
                                  setState(() => _searching = false);
                                  _scheduleResetScrollToTop();
                                },
                              )
                            : IconButton(
                                icon: Icon(
                                  Icons.mic_none_rounded,
                                  color: c.textMuted,
                                  size: 19,
                                ),
                                tooltip: l10n.voiceSearch,
                                onPressed: () async {
                                  final spoken =
                                      await VoiceSearch.listenWithFeedback(
                                        context,
                                      );
                                  if (spoken == null || !mounted) return;
                                  _searchController.text = spoken;
                                  _searchController.selection =
                                      TextSelection.fromPosition(
                                        TextPosition(offset: spoken.length),
                                      );
                                  setState(() => _searching = true);
                                },
                              ),
                        border: InputBorder.none,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 11,
                        ),
                      ),
                      onChanged: (_) {
                        final active = _searchController.text.isNotEmpty;
                        main_app.contactsSearchActiveNotifier.value = active;
                        setState(() => _searching = active);
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                ConceptDIconCircle(
                  icon: Icons.person_add_alt_1_outlined,
                  size: 44,
                  iconSize: 19,
                  tooltip: l10n.createNewContact,
                  onTap: _addContact,
                ),
              ],
            ),
          ),
          // ─ My Card banner (when not searching) ─
          if (!_searching) _buildMyCardBanner(c),
          // ─ Unified filter pills + contact count ─
          SizedBox(
            height: 36,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                ConceptDFilterPill(
                  label: 'All · $_visibleContactCount',
                  selected: _filter == _ContactsFilter.all,
                  onTap: () => _setFilter(_ContactsFilter.all),
                ),
                const SizedBox(width: 6),
                ConceptDFilterPill(
                  label: 'Favs',
                  showRedDot: true,
                  selected: _filter == _ContactsFilter.favs,
                  onTap: () => _setFilter(_ContactsFilter.favs),
                ),
                const SizedBox(width: 6),
                ConceptDFilterPill(
                  label: 'Notes',
                  selected: _filter == _ContactsFilter.notes,
                  onTap: () => _setFilter(_ContactsFilter.notes),
                ),
                const SizedBox(width: 6),
                ConceptDFilterPill(
                  label: 'SIM 1',
                  selected: _filter == _ContactsFilter.sim1,
                  onTap: () => _setFilter(_ContactsFilter.sim1),
                ),
                const SizedBox(width: 6),
                ConceptDFilterPill(
                  label: 'SIM 2',
                  selected: _filter == _ContactsFilter.sim2,
                  onTap: () => _setFilter(_ContactsFilter.sim2),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          // ─ Grouped A–Z cards + right-edge rail ─
          Expanded(
            child: Stack(
              children: [
                RefreshIndicator(
                  color: c.textPrimary,
                  backgroundColor: c.surface,
                  onRefresh: () => _loadContacts(forceRefresh: true),
                  child: _groups.isEmpty && !_shouldShowSpeedDial
                      ? ListView(
                          padding: const EdgeInsets.fromLTRB(24, 48, 24, 24),
                          children: [
                            if (_showCreateNewInSearch)
                              _buildCreateNewCard(c, l10n),
                            if (_showCreateNewInSearch)
                              const SizedBox(height: 24),
                            Icon(
                              Icons.search_off_rounded,
                              size: 40,
                              color: c.textMuted,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              l10n.noContactsFound,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: c.textPrimary,
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 10),
                            if (_filter != _ContactsFilter.all)
                              Center(
                                child: ConceptDFilterPill(
                                  label: 'Clear filter',
                                  selected: false,
                                  onTap: () => _setFilter(_ContactsFilter.all),
                                ),
                              ),
                          ],
                        )
                      : ListView.builder(
                          controller: _listScrollController,
                          padding: const EdgeInsets.only(bottom: 24),
                          itemCount: headerExtraCount + _groups.length,
                          itemBuilder: (context, idx) {
                            var cursor = idx;
                            if (_shouldShowSpeedDial) {
                              if (cursor == 0) {
                                return _buildSpeedDialSection(c);
                              }
                              cursor--;
                            }
                            if (_showCreateNewInSearch) {
                              if (cursor == 0) {
                                return Padding(
                                  padding: EdgeInsets.fromLTRB(
                                    16,
                                    4,
                                    listRightPad,
                                    6,
                                  ),
                                  child: _buildCreateNewCard(c, l10n),
                                );
                              }
                              cursor--;
                            }
                            final group = _groups[cursor];
                            final isHighlighted =
                                group.label == _activeSectionLabel ||
                                (_activeSectionLabel == null && cursor == 0);
                            return _buildSectionCard(
                              c,
                              group,
                              isHighlighted: isHighlighted,
                              rightPad: listRightPad,
                            );
                          },
                        ),
                ),
                _buildAlphabetRail(c),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCreateNewCard(ConceptDColors c, AppLocalizations l10n) {
    return Material(
      color: c.surface,
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: _addContact,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: c.borderSubtle, width: 1),
          ),
          child: Row(
            children: [
              Icon(Icons.person_add_outlined, color: c.nothingRed, size: 20),
              const SizedBox(width: 12),
              Text(
                l10n.createNewContact,
                style: context.dialerTextStyle(
                  DialerFontRole.primary,
                  TextStyle(
                    color: c.textPrimary,
                    fontSize: 14.5,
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

  Widget _buildSectionCard(
    ConceptDColors c,
    _ContactSectionGroup group, {
    required bool isHighlighted,
    required double rightPad,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: _sectionHeaderHeight,
          child: ConceptDSectionHeader(
            label: group.label,
            trailing: '${group.contacts.length}',
            labelColor: isHighlighted ? c.nothingRed : c.textMuted,
            padding: EdgeInsets.fromLTRB(16, 12, rightPad, 4),
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(16, 0, rightPad, _sectionCardGap),
          child: Container(
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: c.borderSubtle, width: 1),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(19),
              child: Column(
                children: [
                  for (int i = 0; i < group.contacts.length; i++) ...[
                    if (i > 0)
                      Container(
                        height: _dividerHeight,
                        margin: const EdgeInsets.only(left: 68),
                        color: c.borderSubtle,
                      ),
                    _ContactCardRow(
                      contact: group.contacts[i],
                      height: _rowHeight,
                      simIndex: _fixedSimByContactId[group.contacts[i].id],
                      isFavourite: _contactIsFav(group.contacts[i]),
                      hasNote: _contactHasNote(group.contacts[i]),
                      onTap: () => _showContactDetail(group.contacts[i]),
                      onCall: group.contacts[i].phones.isNotEmpty
                          ? () => _call(group.contacts[i].phones.first.number)
                          : null,
                      onMessage: group.contacts[i].phones.isNotEmpty
                          ? () => _message(group.contacts[i].phones.first.number)
                          : null,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _SpeedDialSlot extends StatelessWidget {
  final String? badge;
  final String label;
  final Color dottedColor;
  final Widget child;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  const _SpeedDialSlot({
    this.badge,
    required this.label,
    required this.dottedColor,
    required this.child,
    required this.onTap,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final c = ConceptDColors.of(context);
    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: SizedBox(
        width: 60,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                ConceptDDottedRing(
                  size: 56,
                  color: dottedColor,
                  child: child,
                ),
                if (badge != null)
                  Positioned(
                    right: -2,
                    bottom: -1,
                    child: Container(
                      width: 18,
                      height: 18,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: c.surfaceRaised,
                        shape: BoxShape.circle,
                        border: Border.all(color: c.borderStrong, width: 1),
                      ),
                      child: Text(
                        badge!,
                        style: TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 5),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w500,
                color: c.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ContactCardRow extends StatelessWidget {
  final Contact contact;
  final double height;
  final int? simIndex;
  final bool isFavourite;
  final bool hasNote;
  final VoidCallback onTap;
  final VoidCallback? onCall;
  final VoidCallback? onMessage;

  const _ContactCardRow({
    required this.contact,
    required this.height,
    this.simIndex,
    this.isFavourite = false,
    this.hasNote = false,
    required this.onTap,
    this.onCall,
    this.onMessage,
  });

  @override
  Widget build(BuildContext context) {
    final c = ConceptDColors.of(context);
    final primaryNumber =
        contact.phones.isNotEmpty ? contact.phones.first.number : null;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: height,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                ContactAvatar(
                  contactId: contact.id,
                  displayName: contact.displayName,
                  size: 42,
                  thumbnail: contact.thumbnail,
                  photo: contact.photo,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              contact.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.dialerTextStyle(
                                DialerFontRole.primary,
                                TextStyle(
                                  color: c.textPrimary,
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                          if (isFavourite) ...[
                            const SizedBox(width: 4),
                            Icon(
                              Icons.star_rounded,
                              size: 13,
                              color: c.nothingRed,
                            ),
                          ],
                          if (hasNote) ...[
                            const SizedBox(width: 4),
                            Icon(
                              Icons.edit_note_rounded,
                              size: 14,
                              color: c.textSecondary,
                            ),
                          ],
                        ],
                      ),
                      if (primaryNumber != null) ...[
                        const SizedBox(height: 2),
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                primaryNumber,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: c.textSecondary,
                                  fontSize: 11.5,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                            if (simIndex != null) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: c.surfaceRaised,
                                  borderRadius: BorderRadius.circular(5),
                                  border: Border.all(
                                    color: c.borderSubtle,
                                    width: 0.8,
                                  ),
                                ),
                                child: Text(
                                  'SIM ${simIndex! + 1}',
                                  style: TextStyle(
                                    fontSize: 9,
                                    fontWeight: FontWeight.w600,
                                    color: c.textSecondary,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                if (onMessage != null) ...[
                  const SizedBox(width: 6),
                  ConceptDIconCircle(
                    icon: Icons.sms_outlined,
                    size: 34,
                    iconSize: 15,
                    tooltip: 'Message',
                    onTap: onMessage,
                  ),
                ],
                if (onCall != null) ...[
                  const SizedBox(width: 6),
                  ConceptDIconCircle(
                    icon: contact.phones.length > 1
                        ? Icons.call_rounded
                        : Icons.call_outlined,
                    size: 34,
                    iconSize: 16,
                    tooltip: 'Call',
                    onTap: onCall,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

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
    final c = ConceptDColors.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 46, color: c.textMuted),
            const SizedBox(height: 16),
            Text(
              title,
              style: context.dialerTextStyle(
                DialerFontRole.primary,
                TextStyle(
                  color: c.textPrimary,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              style: context.dialerTextStyle(
                DialerFontRole.secondary,
                TextStyle(color: c.textSecondary, fontSize: 13),
              ),
              textAlign: TextAlign.center,
            ),
            if (buttonLabel != null) ...[
              const SizedBox(height: 20),
              ConceptDFilterPill(
                label: buttonLabel!,
                selected: true,
                onTap: onButton ?? () {},
              ),
            ],
          ],
        ),
      ),
    );
  }
}
