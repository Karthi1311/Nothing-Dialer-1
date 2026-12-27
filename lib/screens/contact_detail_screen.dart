import 'dart:async';
import 'dart:io';

import 'package:call_log/call_log.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_contacts/flutter_contacts.dart';
import 'package:image_picker/image_picker.dart';
import 'package:nothing_dialer/l10n/app_localizations.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../extensions/dialer_text_style.dart';
import '../main.dart' as main_app;
import '../services/app_font_config.dart';
import '../services/blocking_manager.dart';
import '../services/call_notes_service.dart';
import '../services/call_reminder_service.dart';
import '../services/call_ring_duration_service.dart';
import '../services/contact_photo_account.dart';
import '../services/contact_photo_cache.dart';
import '../services/contact_photo_picker_recovery.dart';
import '../services/contact_photo_processor.dart';
import '../services/contact_photo_visibility.dart';
import '../services/contact_photo_writer.dart';
import '../services/contact_sim_prefs.dart';
import '../services/favourites_manager.dart';
import '../services/native_call_log.dart';
import '../services/time_format_prefs.dart';
import '../widgets/concept_d_sheets.dart';
import '../widgets/concept_d_widgets.dart';
import '../widgets/contact_avatar.dart';
import '../widgets/contact_photo_fullscreen_backdrop.dart';
import '../widgets/dialer_font_scope.dart';
import '../widgets/sim_badge.dart';
import 'call_history_screen.dart';
import 'contact_photo_crop_screen.dart';
import 'sim_picker_sheet.dart';

class ContactDetailScreen extends StatefulWidget {
  final Contact contact;
  const ContactDetailScreen({super.key, required this.contact});

  @override
  State<ContactDetailScreen> createState() => _ContactDetailScreenState();
}

class _ContactDetailScreenState extends State<ContactDetailScreen> {
  static const _channel = MethodChannel('nothing_dialer/control');

  late Contact _contact;

  /// Per-contact SIM: `system`, `ask`, or `fixed`.
  String _callingSimMode = 'system';

  /// 0-based index when [_callingSimMode] is `fixed`.
  int? _preferredSim;

  String? _customRingtoneName;
  String _ringtoneSelection = 'default';
  String? _ringtoneUri;
  bool _sendToVoicemail = false;

  // Concept D activity card data
  List<CallLogEntry> _recentCalls = const [];
  Map<String, int> _ringDurations = const {};
  List<CallNoteEntry> _notes = const [];
  List<CallReminderItem> _reminders = const [];
  bool _activityLoading = false;

  @override
  void initState() {
    super.initState();
    _contact = widget.contact;
    _refreshContact();
    _loadPreferences();
    unawaited(_loadContactActivity());
    BlockingManager.blockedNumbersNotifier.addListener(
      _onBlockedNumbersChanged,
    );
  }

  void _onBlockedNumbersChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    BlockingManager.blockedNumbersNotifier.removeListener(
      _onBlockedNumbersChanged,
    );
    super.dispose();
  }

  Future<void> _loadPreferences() async {
    final prefs = await SharedPreferences.getInstance();
    var mode = prefs.getString('pref_sim_mode_${_contact.id}');
    var simIdx = prefs.getInt('pref_sim_${_contact.id}');

    // Migrate legacy storage (SIM index only, no mode key).
    if (mode == null) {
      if (simIdx != null && simIdx >= 0) {
        mode = 'fixed';
        await prefs.setString('pref_sim_mode_${_contact.id}', 'fixed');
      } else if (simIdx == -1) {
        mode = 'ask';
        await prefs.remove('pref_sim_${_contact.id}');
        await prefs.setString('pref_sim_mode_${_contact.id}', 'ask');
        simIdx = null;
      } else {
        mode = 'system';
      }
    }

    if ((mode == 'system' || mode == 'ask') && simIdx != null) {
      await prefs.remove('pref_sim_${_contact.id}');
      simIdx = null;
    }

    await _loadRingtoneState(prefs);

    bool sendToVm = false;
    try {
      sendToVm =
          await _channel.invokeMethod<bool>('getContactSendToVoicemail', {
            'contactId': _contact.id,
          }) ??
          false;
    } catch (_) {}

    if (mounted) {
      setState(() {
        _callingSimMode = mode ?? 'system';
        _preferredSim = _callingSimMode == 'fixed' ? simIdx : null;
        _sendToVoicemail = sendToVm;
      });
    }
  }

  Future<void> _loadContactActivity() async {
    final numbers = [
      for (final p in _contact.phones)
        if (p.number.trim().isNotEmpty) p.number.trim(),
    ];
    if (numbers.isEmpty) {
      if (mounted) {
        setState(() {
          _recentCalls = const [];
          _ringDurations = const {};
          _notes = const [];
          _reminders = const [];
          _activityLoading = false;
        });
      }
      return;
    }

    if (mounted) setState(() => _activityLoading = true);

    try {
      final seenCallKeys = <String>{};
      final allCalls = <CallLogEntry>[];
      final allRingEntries = <CallRingDurationEntry>[];
      final seenNoteKeys = <String>{};
      final allNotes = <CallNoteEntry>[];
      final seenReminderIds = <int>{};
      final allReminders = <CallReminderItem>[];

      for (final num in numbers.take(5)) {
        final results = await Future.wait([
          NativeCallLog.query(number: num, limit: 5),
          CallRingDurationService.getForNumber(num),
          CallNotesService.getForNumber(num),
          CallReminderService.listForNumber(num),
        ]);
        final calls = results[0] as List<CallLogEntry>;
        final rings = results[1] as List<CallRingDurationEntry>;
        final notes = results[2] as List<CallNoteEntry>;
        final rems = results[3] as List<CallReminderItem>;

        for (final entry in calls) {
          final k = CallRingDurationService.entryKey(entry);
          if (seenCallKeys.add(k)) allCalls.add(entry);
        }
        allRingEntries.addAll(rings);
        for (final n in notes) {
          if (seenNoteKeys.add(n.key)) allNotes.add(n);
        }
        for (final r in rems) {
          if (seenReminderIds.add(r.id)) allReminders.add(r);
        }
      }

      allCalls.sort((a, b) => (b.timestamp ?? 0).compareTo(a.timestamp ?? 0));
      allNotes.sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final upcomingReminders =
          allReminders.where((r) => r.triggerAtMs >= nowMs - 60000).toList()
            ..sort((a, b) => a.triggerAtMs.compareTo(b.triggerAtMs));

      final topCalls = allCalls.take(3).toList();
      final matchedRings =
          CallRingDurationService.matchRingDurationsToEntries(
            topCalls,
            allRingEntries,
          );

      if (!mounted) return;
      setState(() {
        _recentCalls = topCalls;
        _ringDurations = matchedRings;
        _notes = allNotes;
        _reminders = upcomingReminders;
        _activityLoading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _activityLoading = false);
    }
  }

  /// Contacts.CUSTOM_RINGTONE is the source of truth; prefs are a UI cache only.
  Future<void> _loadRingtoneState([SharedPreferences? existingPrefs]) async {
    final l10n = mounted ? AppLocalizations.of(context) : null;
    final prefs = existingPrefs ?? await SharedPreferences.getInstance();

    String selection = 'default';
    String? uri;
    String? title;

    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'getContactRingtone',
        {'contactId': _contact.id},
      );
      if (raw != null) {
        selection = (raw['selection'] as String?) ?? 'default';
        uri = raw['uri'] as String?;
        title = raw['title'] as String?;
      }
    } catch (_) {
      final cached = prefs.getString('pref_ringtone_${_contact.id}');
      if (cached == null || cached == 'default') {
        selection = 'default';
      } else if (cached == 'silent') {
        selection = 'silent';
        uri = 'silent';
      } else {
        selection = 'ringtone';
        uri = cached;
        try {
          title = await _channel.invokeMethod<String>(
            'getRingtoneTitle',
            cached,
          );
        } catch (_) {}
      }
    }

    final resolvedL10n = mounted ? AppLocalizations.of(context) : l10n;
    switch (selection) {
      case 'silent':
        await prefs.setString('pref_ringtone_${_contact.id}', 'silent');
        title = resolvedL10n?.ringtoneSilent;
        break;
      case 'ringtone':
        if (uri != null) {
          await prefs.setString('pref_ringtone_${_contact.id}', uri);
        }
        title ??= resolvedL10n?.customRingtone;
        break;
      default:
        await prefs.remove('pref_ringtone_${_contact.id}');
        title = null;
        selection = 'default';
        uri = null;
        break;
    }

    if (mounted) {
      setState(() {
        _ringtoneSelection = selection;
        _ringtoneUri = uri;
        _customRingtoneName = title;
      });
    }
  }

  Future<void> _refreshContact() async {
    final fullContact = await FlutterContacts.getContact(
      _contact.id,
      withProperties: true,
      withThumbnail: true,
      withPhoto: true,
      withAccounts: true,
    );
    if (fullContact != null && mounted) {
      final photoBytes = fullContact.photo ?? fullContact.thumbnail;
      if (photoBytes != null && photoBytes.isNotEmpty) {
        ContactPhotoCache.put(fullContact.id, photoBytes);
      } else {
        ContactPhotoCache.markMissing(fullContact.id);
      }
      setState(() => _contact = fullContact);
      unawaited(_loadContactActivity());
    }
  }

  Future<void> _showPhotoOptions() async {
    final l10n = AppLocalizations.of(context);
    final c = ConceptDColors.of(context);
    final hasPhoto = _contact.photo != null || _contact.thumbnail != null;

    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return SafeArea(
          child: Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            padding: const EdgeInsets.symmetric(vertical: 8),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: c.borderStrong, width: 1),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  leading: Icon(
                    Icons.photo_library_outlined,
                    color: c.textPrimary,
                  ),
                  title: Text(
                    l10n.contactPhotoPickFromGallery,
                    style: TextStyle(color: c.textPrimary),
                  ),
                  onTap: () => Navigator.pop(ctx, 'pick'),
                ),
                if (hasPhoto)
                  ListTile(
                    leading: Icon(Icons.delete_outline, color: c.missed),
                    title: Text(
                      l10n.contactPhotoRemove,
                      style: TextStyle(color: c.missed),
                    ),
                    onTap: () => Navigator.pop(ctx, 'remove'),
                  ),
              ],
            ),
          ),
        );
      },
    );

    if (!mounted || action == null) return;
    if (action == 'pick') {
      await _pickContactPhotoFromGallery();
    } else if (action == 'remove') {
      await _removeContactPhoto();
    }
  }

  Future<void> _pickContactPhotoFromGallery() async {
    try {
      await ContactPhotoPickerRecovery.markPending(_contact.id);
      final picker = ImagePicker();
      final file = await picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 2048,
        maxHeight: 2048,
        imageQuality: 90,
      );
      if (file == null || !mounted) {
        await ContactPhotoPickerRecovery.clearPending();
        return;
      }

      final imageBytes = await file.readAsBytes();
      if (!mounted) {
        await ContactPhotoPickerRecovery.clearPending();
        return;
      }
      final croppedBytes = await showContactPhotoCropScreen(
        context,
        imageBytes: imageBytes,
      );
      if (croppedBytes == null || !mounted) {
        await ContactPhotoPickerRecovery.clearPending();
        return;
      }

      await _savePickedContactPhoto(croppedBytes);
      await ContactPhotoPickerRecovery.clearPending();
    } catch (_) {
      await ContactPhotoPickerRecovery.clearPending();
      _showContactPhotoError();
    }
  }

  Future<void> _savePickedContactPhoto(Uint8List croppedBytes) async {
    final l10n = AppLocalizations.of(context);
    try {
      final bytes = await normalizeContactPhotoBytesAsync(croppedBytes);
      final full = await FlutterContacts.getContact(
        _contact.id,
        withProperties: true,
        withThumbnail: true,
        withPhoto: true,
        withAccounts: true,
      );
      if (full == null || !mounted) return;

      final savedDirectly = await ContactPhotoWriter.save(_contact.id, bytes);
      late final Contact updated;
      if (savedDirectly) {
        full.photo = bytes;
        full.thumbnail = null;
        updated = full;
      } else {
        prioritizePhotoAccount(full);
        full.photo = bytes;
        updated = await full.update();
        if (updated.photo == null && updated.thumbnail == null) {
          throw StateError('Contacts provider did not persist the photo');
        }
      }
      if (updated.displayName.isEmpty) {
        updated.displayName = full.displayName;
      }

      ContactPhotoCache.replace(_contact.id, bytes);
      setState(() => _contact = updated);
      await ensureContactPhotosVisible();

      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(l10n.contactPhotoUpdated)));
      }
    } catch (_) {
      _showContactPhotoError();
    }
  }

  Future<void> _removeContactPhoto() async {
    final l10n = AppLocalizations.of(context);
    try {
      final full = await FlutterContacts.getContact(
        _contact.id,
        withProperties: true,
        withThumbnail: true,
        withPhoto: true,
        withAccounts: true,
      );
      if (full == null || !mounted) return;

      prioritizePhotoAccount(full);
      full.photo = null;
      full.thumbnail = null;
      await full.update();
      ContactPhotoCache.invalidate(_contact.id);
      await _refreshContact();

      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(l10n.contactPhotoRemoved)));
      }
    } catch (_) {
      _showContactPhotoError();
    }
  }

  void _showContactPhotoError() {
    if (!mounted) return;
    final l10n = AppLocalizations.of(context);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(l10n.contactPhotoPickError)));
  }

  Future<void> _placeCall(String number, {bool video = false}) async {
    final clean = number.trim();
    if (clean.isEmpty) return;
    HapticFeedback.mediumImpact();

    int? simIndex;
    switch (_callingSimMode) {
      case 'fixed':
        simIndex = _preferredSim;
        simIndex ??= await showSimPicker(context, rememberChoice: false);
        break;
      case 'ask':
        simIndex = await showSimPicker(context, rememberChoice: false);
        break;
      case 'system':
      default:
        simIndex = await showSimPicker(context);
        break;
    }

    if (simIndex == null || !mounted) return;

    try {
      await _channel.invokeMethod(
        video ? 'placeVideoCall' : 'placeCallWithSim',
        {'number': clean, 'simIndex': simIndex},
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
          SnackBar(content: Text(msg)),
        );
      }
    }
  }

  Future<void> _call(String number) => _placeCall(number, video: false);
  Future<void> _videoCall(String number) => _placeCall(number, video: true);

  Future<void> _message(String number) async {
    final clean = number.trim();
    if (clean.isEmpty) return;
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

  void _copyNumber(String number) {
    Clipboard.setData(ClipboardData(text: number));
    HapticFeedback.selectionClick();
    if (!mounted) return;
    final l10n = AppLocalizations.of(context);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(l10n.numberCopied)));
  }

  Future<void> _editContact() async {
    await FlutterContacts.openExternalEdit(_contact.id);
    ContactPhotoCache.invalidate(_contact.id);
    await _refreshContact();
  }

  Future<void> _openCallHistory(String number) async {
    final clean = number.trim();
    if (clean.isEmpty) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => CallHistoryScreen(
          number: clean,
          contactName: _contact.displayName,
          contactId: _contact.id,
        ),
      ),
    );
    if (mounted) {
      unawaited(_loadContactActivity());
    }
  }

  Future<void> _setCallingSim() async {
    final l10n = AppLocalizations.of(context);
    final c = ConceptDColors.of(context);
    try {
      final raw = await _channel.invokeMethod<List<dynamic>>('getSimCards');
      if (!mounted) return;
      if (raw == null || raw.isEmpty) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(l10n.noSimCardsFound)));
        return;
      }
      final sims = raw.cast<Map<dynamic, dynamic>>();

      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: Colors.transparent,
        builder: (sheetContext) => SafeArea(
          child: Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            padding: const EdgeInsets.fromLTRB(4, 12, 4, 12),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: c.borderStrong, width: 1),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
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
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                  child: Text(
                    l10n.callingSimForContactTitle.toUpperCase(),
                    style: sheetContext.dialerTextStyle(
                      DialerFontRole.pageTitle,
                      TextStyle(
                        color: c.textPrimary,
                        fontSize: 16,
                        letterSpacing: 0.9,
                      ),
                    ),
                  ),
                ),
                ListTile(
                  leading: Icon(Icons.settings_rounded, color: c.textSecondary),
                  title: Text(
                    l10n.simSameAsSystem,
                    style: TextStyle(color: c.textPrimary),
                  ),
                  subtitle: Text(
                    l10n.simSameAsSystemSubtitle,
                    style: TextStyle(color: c.textSecondary, fontSize: 12),
                  ),
                  trailing: _callingSimMode == 'system'
                      ? Icon(Icons.check_rounded, color: c.nothingRed)
                      : null,
                  onTap: () async {
                    await ContactSimPrefs.save(
                      contactId: _contact.id,
                      numbers: _contact.phones.map((p) => p.number),
                      mode: 'system',
                    );
                    if (mounted) {
                      setState(() {
                        _callingSimMode = 'system';
                        _preferredSim = null;
                      });
                    }
                    if (sheetContext.mounted) Navigator.pop(sheetContext);
                  },
                ),
                ListTile(
                  leading: Icon(
                    Icons.help_outline_rounded,
                    color: c.textSecondary,
                  ),
                  title: Text(
                    l10n.askEveryTime,
                    style: TextStyle(color: c.textPrimary),
                  ),
                  subtitle: Text(
                    l10n.simAskEveryTimeForContact,
                    style: TextStyle(color: c.textSecondary, fontSize: 12),
                  ),
                  trailing: _callingSimMode == 'ask'
                      ? Icon(Icons.check_rounded, color: c.nothingRed)
                      : null,
                  onTap: () async {
                    await ContactSimPrefs.save(
                      contactId: _contact.id,
                      numbers: _contact.phones.map((p) => p.number),
                      mode: 'ask',
                    );
                    if (mounted) {
                      setState(() {
                        _callingSimMode = 'ask';
                        _preferredSim = null;
                      });
                    }
                    if (sheetContext.mounted) Navigator.pop(sheetContext);
                  },
                ),
                ...sims.asMap().entries.map((e) {
                  final idx = e.key;
                  final sim = e.value;
                  final label =
                      sim['label'] as String? ?? l10n.simSlot(idx + 1);
                  final slot = (sim['slot'] as int?) ?? (idx + 1);
                  final simIndex = (sim['index'] as num?)?.toInt() ?? idx;
                  final selected =
                      _callingSimMode == 'fixed' && _preferredSim == idx;
                  return ListTile(
                    leading: SimIconListLeading(
                      simIndex: simIndex,
                      label: label,
                    ),
                    title: Text(label, style: TextStyle(color: c.textPrimary)),
                    subtitle: Text(
                      l10n.simSlot(slot),
                      style: TextStyle(color: c.textSecondary, fontSize: 12),
                    ),
                    trailing: selected
                        ? Icon(Icons.check_rounded, color: c.nothingRed)
                        : null,
                    onTap: () async {
                      await ContactSimPrefs.save(
                        contactId: _contact.id,
                        numbers: _contact.phones.map((p) => p.number),
                        mode: 'fixed',
                        simIndex: idx,
                      );
                      if (mounted) {
                        setState(() {
                          _callingSimMode = 'fixed';
                          _preferredSim = idx;
                        });
                      }
                      if (sheetContext.mounted) Navigator.pop(sheetContext);
                    },
                  );
                }),
              ],
            ),
          ),
        ),
      );
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.couldNotLoadSims(e.message ?? ''))),
        );
      }
    }
  }

  Future<void> _pickRingtone() async {
    final l10n = AppLocalizations.of(context);
    try {
      final raw = await _channel.invokeMethod<List<dynamic>>('listRingtones');
      if (!mounted) return;
      final tones = (raw ?? const <dynamic>[])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();

      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: Colors.transparent,
        isScrollControlled: true,
        builder: (sheetContext) {
          return _ContactRingtoneSheet(
            tones: tones,
            currentSelection: _ringtoneSelection,
            currentUri: _ringtoneUri,
            defaultLabel: l10n.ringtoneDefault,
            silentLabel: l10n.ringtoneSilent,
            title: l10n.selectContactRingtone,
            onPreview: (uri) async {
              try {
                await _channel.invokeMethod('previewRingtone', {'uri': uri});
              } catch (_) {}
            },
            onStopPreview: () async {
              try {
                await _channel.invokeMethod('stopRingtonePreview');
              } catch (_) {}
            },
            onSelected: (selection, uri) =>
                _applyContactRingtone(selection, uri, showSnack: false),
          );
        },
      ).whenComplete(() async {
        try {
          await _channel.invokeMethod('stopRingtonePreview');
        } catch (_) {}
      });
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.failedPickRingtone(e.message ?? ''))),
        );
      }
    }
  }

  Future<void> _applyContactRingtone(
    String selection,
    String? uri, {
    bool showSnack = true,
  }) async {
    final l10n = AppLocalizations.of(context);
    try {
      final ringtoneUri = switch (selection) {
        'default' => null,
        'silent' => 'silent',
        _ => uri,
      };

      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'setContactRingtone',
        {'contactId': _contact.id, 'ringtoneUri': ringtoneUri},
      );

      final prefs = await SharedPreferences.getInstance();
      final appliedSelection = (raw?['selection'] as String?) ?? selection;
      final appliedUri = raw?['uri'] as String?;
      final appliedTitle = raw?['title'] as String?;

      String? displayTitle;
      switch (appliedSelection) {
        case 'silent':
          await prefs.setString('pref_ringtone_${_contact.id}', 'silent');
          displayTitle = l10n.ringtoneSilent;
          break;
        case 'ringtone':
          if (appliedUri != null) {
            await prefs.setString('pref_ringtone_${_contact.id}', appliedUri);
          }
          displayTitle = appliedTitle ?? l10n.customRingtone;
          break;
        default:
          await prefs.remove('pref_ringtone_${_contact.id}');
          displayTitle = null;
          break;
      }

      if (!mounted) return;
      setState(() {
        _ringtoneSelection =
            appliedSelection == 'ringtone' || appliedSelection == 'silent'
            ? appliedSelection
            : 'default';
        _ringtoneUri = appliedUri;
        _customRingtoneName = displayTitle;
      });

      if (showSnack) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              appliedSelection == 'default'
                  ? l10n.ringtoneClearedForContact
                  : l10n.ringtoneSetForContact,
            ),
          ),
        );
      }
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.failedSetRingtone(e.message ?? ''))),
        );
      }
      rethrow;
    }
  }

  /// Strips path separators and unsafe filename chars to prevent path traversal.
  String _safeVcfFilename(String displayName) {
    final cleaned = displayName
        .trim()
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_')
        .replaceAll(RegExp(r'\.{2,}'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    if (cleaned.isEmpty) return 'contact';
    return cleaned.length > 64 ? cleaned.substring(0, 64) : cleaned;
  }

  Future<void> _shareContact() async {
    final l10n = AppLocalizations.of(context);
    final vcard = _contact.toVCard();
    final directory = await getTemporaryDirectory();
    final safeBase = _safeVcfFilename(_contact.displayName);
    final path = '${directory.path}/$safeBase.vcf';
    final file = File(path);
    await file.writeAsString(vcard);

    await Share.shareXFiles([
      XFile(path),
    ], subject: l10n.shareContactSubject(_contact.displayName));
  }

  Future<void> _deleteContact() async {
    final l10n = AppLocalizations.of(context);
    final c = ConceptDColors.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: c.borderStrong),
        ),
        title: Text(
          l10n.deleteContactQuestion,
          style: TextStyle(color: c.textPrimary),
        ),
        content: Text(
          l10n.deleteContactBody,
          style: TextStyle(color: c.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(
              l10n.cancel,
              style: TextStyle(color: c.textSecondary),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.delete, style: TextStyle(color: c.missed)),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await FlutterContacts.deleteContact(_contact);
      if (mounted) Navigator.pop(context, true);
    }
  }

  Future<void> _toggleBlockContact() async {
    final l10n = AppLocalizations.of(context);
    final c = ConceptDColors.of(context);
    final phoneNumbers = _contact.phones.map((p) => p.number).toList();
    if (phoneNumbers.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.noPhoneNumbersToBlock)));
      return;
    }

    final bool isBlocked = phoneNumbers.any(
      (n) => BlockingManager.isBlocked(n),
    );

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: c.borderStrong),
        ),
        title: Text(
          isBlocked ? l10n.unblockContactQuestion : l10n.blockContactQuestion,
          style: TextStyle(color: c.textPrimary),
        ),
        content: Text(
          isBlocked ? l10n.unblockContactBody : l10n.blockContactBody,
          style: TextStyle(color: c.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel, style: TextStyle(color: c.textSecondary)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(
              isBlocked ? l10n.unblock : l10n.block,
              style: TextStyle(color: isBlocked ? c.textPrimary : c.missed),
            ),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      try {
        for (final number in phoneNumbers) {
          if (isBlocked) {
            await BlockingManager.unblockNumber(number);
          } else {
            await BlockingManager.blockNumber(number);
          }
        }
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                isBlocked ? l10n.contactUnblocked : l10n.contactBlocked,
              ),
            ),
          );
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(l10n.genericError(e.toString()))),
          );
        }
      }
    }
  }

  String _formatTimestamp(BuildContext context, int? tsMs) {
    if (tsMs == null || tsMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(tsMs);
    final use24 = resolveUse24HourFormat(
      mode: main_app.timeFormatModeNotifier.value,
      systemUse24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    final now = DateTime.now();
    final sameDay =
        now.year == dt.year && now.month == dt.month && now.day == dt.day;
    final locale = Localizations.localeOf(context).toString();
    if (sameDay) {
      return buildClockFormat(locale, use24Hour: use24).format(dt);
    }
    return buildDateTimeFormat(locale, use24Hour: use24, includeYear: false)
        .format(dt);
  }

  String _formatTalkDuration(int? seconds) {
    if (seconds == null || seconds <= 0) return '';
    if (seconds < 60) return '${seconds}s';
    final mins = seconds ~/ 60;
    final rem = seconds % 60;
    if (mins < 60) return rem > 0 ? '${mins}m ${rem}s' : '${mins}m';
    final hrs = mins ~/ 60;
    final rMins = mins % 60;
    return '${hrs}h ${rMins}m';
  }

  CallNoteEntry? _findNoteForCall(CallLogEntry call) {
    final ts = call.timestamp ?? 0;
    if (ts <= 0 || _notes.isEmpty) return null;
    for (final n in _notes) {
      if ((n.timestampMs - ts).abs() <= 10000) return n;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final c = ConceptDColors.of(context);

    return DialerFontScope(
      surface: DialerFontSurface.contactDetail,
      child: Scaffold(
        backgroundColor: c.canvas,
        appBar: AppBar(
          backgroundColor: c.canvas,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          leading: IconButton(
            icon: Icon(Icons.arrow_back_rounded, color: c.textPrimary),
            onPressed: () => Navigator.pop(context),
          ),
          actions: [
            ValueListenableBuilder<List<FavouriteEntry>>(
              valueListenable: FavouritesManager.favouritesNotifier,
              builder: (context, _, __) {
                final phones = _contact.phones;
                if (phones.isEmpty) return const SizedBox.shrink();
                final num = phones.first.number;
                final fav = FavouritesManager.isFavourite(num);
                return IconButton(
                  tooltip: fav ? 'Remove favourite' : 'Add favourite',
                  icon: Icon(
                    fav ? Icons.star_rounded : Icons.star_outline_rounded,
                    color: fav ? c.nothingRed : c.textPrimary,
                  ),
                  onPressed: () async {
                    HapticFeedback.selectionClick();
                    if (fav) {
                      await FavouritesManager.removeFavourite(num);
                    } else {
                      await FavouritesManager.addFavourite(
                        FavouriteEntry(
                          id: _contact.id,
                          number: num,
                          name: _contact.displayName,
                        ),
                      );
                    }
                    if (mounted) setState(() {});
                  },
                );
              },
            ),
            IconButton(
              tooltip: l10n.contactPhotoPickFromGallery,
              icon: Icon(
                Icons.add_photo_alternate_outlined,
                color: c.textPrimary,
              ),
              onPressed: _showPhotoOptions,
            ),
            IconButton(
              tooltip: 'Edit contact',
              icon: Icon(Icons.edit_outlined, color: c.textPrimary),
              onPressed: _editContact,
            ),
          ],
        ),
        body: ListenableBuilder(
          listenable: Listenable.merge([
            main_app.contactPhotoModeNotifier,
            main_app.contactPhotoFullscreenPlacementNotifier,
            main_app.timeFormatModeNotifier,
          ]),
          builder: (context, _) {
            final fullscreen = main_app
                .contactPhotoModeNotifier
                .value
                .usesFullscreenBackground;
            final placement =
                main_app.contactPhotoFullscreenPlacementNotifier.value;
            final photoBytes = _contact.photo ?? _contact.thumbnail;
            final overlayBase = c.isDark ? Colors.black : Colors.white;
            final cacheWidth =
                (MediaQuery.sizeOf(context).width *
                        MediaQuery.devicePixelRatioOf(context))
                    .round()
                    .clamp(1, 2048);

            return Stack(
              fit: StackFit.expand,
              children: [
                if (fullscreen && photoBytes != null)
                  ContactPhotoFullscreenBackdrop(
                    photoBytes: photoBytes,
                    placement: placement,
                    overlayBase: overlayBase,
                    cacheWidth: cacheWidth,
                  ),
                SingleChildScrollView(
                  padding: const EdgeInsets.only(bottom: 40),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const SizedBox(height: 12),
                      _buildHeroSection(
                        c,
                        l10n,
                        hideAvatar: fullscreen && photoBytes != null,
                      ),
                      if (_contact.phones.isNotEmpty) ...[
                        const SizedBox(height: 20),
                        _buildActionPillRow(c),
                        const SizedBox(height: 16),
                        _buildPhoneSection(c, l10n),
                        const SizedBox(height: 10),
                        _buildRecentCallsSection(c, l10n),
                      ],
                      if (_contact.socialMedias.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        _buildConnectedAppsSection(c, l10n),
                      ],
                      const SizedBox(height: 10),
                      _buildSettingsSection(c, l10n),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildHeroSection(
    ConceptDColors c,
    AppLocalizations l10n, {
    bool hideAvatar = false,
  }) {
    final primaryNum =
        _contact.phones.isNotEmpty ? _contact.phones.first.number : null;
    final isFav =
        primaryNum != null && FavouritesManager.isFavourite(primaryNum);
    final simChipLabel = switch (_callingSimMode) {
      'fixed' when _preferredSim != null =>
        'Default: ${l10n.simSlot(_preferredSim! + 1)}',
      'ask' => 'Default: ${l10n.askEveryTime}',
      _ => null,
    };

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Column(
        children: [
          if (!hideAvatar)
            ConceptDDottedRing(
              size: 118,
              strokeWidth: 1.7,
              color: isFav ? c.nothingRed : c.borderStrong,
              child: ContactAvatar(
                contactId: _contact.id,
                displayName: _contact.displayName,
                size: 98,
                thumbnail: _contact.thumbnail,
                photo: _contact.photo,
                preferFullPhoto: true,
                fontSizeFactor: 0.36,
                onTap: _showPhotoOptions,
              ),
            ),
          SizedBox(height: hideAvatar ? 0 : 14),
          Text(
            _contact.displayName.toUpperCase(),
            textAlign: TextAlign.center,
            style: context.dialerTextStyle(
              DialerFontRole.pageTitle,
              TextStyle(
                color: c.textPrimary,
                fontSize: 24,
                fontWeight: FontWeight.w500,
                letterSpacing: 1.2,
              ),
            ),
          ),
          if (primaryNum != null) ...[
            const SizedBox(height: 4),
            GestureDetector(
              onTap: () => _copyNumber(primaryNum),
              child: Text(
                primaryNum,
                style: TextStyle(
                  color: c.textSecondary,
                  fontSize: 13.5,
                  letterSpacing: 0.4,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
          if (simChipLabel != null) ...[
            const SizedBox(height: 10),
            Material(
              color: c.surface,
              shape: StadiumBorder(side: BorderSide(color: c.borderSubtle)),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: _setCallingSim,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 5,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.sim_card_outlined,
                        size: 13,
                        color: c.textSecondary,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        simChipLabel,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: c.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildActionPillRow(ConceptDColors c) {
    final primaryNum = _contact.phones.first.number.trim();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Expanded(
            child: ConceptDActionPill(
              icon: Icons.call_rounded,
              label: 'Call',
              primary: true,
              onTap: primaryNum.isEmpty ? null : () => _call(primaryNum),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: ConceptDActionPill(
              icon: Icons.sms_outlined,
              label: 'SMS',
              onTap: primaryNum.isEmpty ? null : () => _message(primaryNum),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: ConceptDActionPill(
              icon: Icons.edit_note_rounded,
              label: 'Note',
              onTap: primaryNum.isEmpty
                  ? null
                  : () async {
                      final saved = await showConceptDNoteSheet(
                        context,
                        number: primaryNum,
                        title: 'Call note',
                      );
                      if (saved && mounted) {
                        unawaited(_loadContactActivity());
                      }
                    },
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: ConceptDActionPill(
              icon: Icons.alarm_add_outlined,
              label: 'Remind',
              onTap: primaryNum.isEmpty
                  ? null
                  : () async {
                      final created = await showConceptDReminderSheet(
                        context,
                        number: primaryNum,
                        contactName: _contact.displayName,
                      );
                      if (created != null && mounted) {
                        unawaited(_loadContactActivity());
                      }
                    },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPhoneSection(ConceptDColors c, AppLocalizations l10n) {
    if (_contact.phones.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const ConceptDSectionHeader(label: 'PHONE NUMBERS'),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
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
                  for (int i = 0; i < _contact.phones.length; i++) ...[
                    if (i > 0) Container(height: 1, color: c.borderSubtle),
                    Builder(
                      builder: (_) {
                        final phone = _contact.phones[i];
                        return InkWell(
                          onTap: () => _copyNumber(phone.number),
                          onLongPress: () => _copyNumber(phone.number),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        phone.number,
                                        style: TextStyle(
                                          color: c.textPrimary,
                                          fontSize: 15,
                                          fontWeight: FontWeight.w500,
                                          fontFeatures: const [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        phone.label.name.capitalize(),
                                        style: TextStyle(
                                          color: c.textMuted,
                                          fontSize: 11.5,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                ConceptDIconCircle(
                                  icon: Icons.copy_rounded,
                                  size: 32,
                                  iconSize: 15,
                                  tooltip: l10n.copyNumber,
                                  onTap: () => _copyNumber(phone.number),
                                ),
                                const SizedBox(width: 6),
                                ConceptDIconCircle(
                                  icon: Icons.videocam_outlined,
                                  size: 32,
                                  iconSize: 16,
                                  tooltip: l10n.videoCall,
                                  onTap: () => _videoCall(phone.number),
                                ),
                                const SizedBox(width: 6),
                                ConceptDIconCircle(
                                  icon: Icons.sms_outlined,
                                  size: 32,
                                  iconSize: 15,
                                  tooltip: l10n.message,
                                  onTap: () => _message(phone.number),
                                ),
                                const SizedBox(width: 6),
                                ConceptDIconCircle(
                                  icon: Icons.call_outlined,
                                  size: 32,
                                  iconSize: 16,
                                  tooltip: l10n.callTypeOutgoing,
                                  onTap: () => _call(phone.number),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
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

  Widget _buildRecentCallsSection(ConceptDColors c, AppLocalizations l10n) {
    final primaryNum = _contact.phones.first.number.trim();
    final upcoming = _reminders.isNotEmpty ? _reminders.first : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const ConceptDSectionHeader(label: 'RECENT CALLS'),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Container(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: c.borderSubtle, width: 1),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (upcoming != null) ...[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: ConceptDReminderBadge(
                      label: _formatTimestamp(context, upcoming.triggerAtMs),
                      onTap: () => _openCallHistory(primaryNum),
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                if (_activityLoading && _recentCalls.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    child: Center(
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.5,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  )
                else if (_recentCalls.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: Text(
                      'No recent calls with this contact',
                      style: TextStyle(color: c.textMuted, fontSize: 12.5),
                    ),
                  )
                else
                  for (int i = 0; i < _recentCalls.length; i++) ...[
                    _buildRecentCallRow(
                      c,
                      _recentCalls[i],
                      isLast: i == _recentCalls.length - 1,
                    ),
                  ],
                const SizedBox(height: 4),
                Container(height: 1, color: c.borderSubtle),
                InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => _openCallHistory(primaryNum),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(2, 10, 2, 4),
                    child: Row(
                      children: [
                        Text(
                          'View all call history',
                          style: TextStyle(
                            color: c.textPrimary,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        if (_notes.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          Text(
                            '${_notes.length} note${_notes.length == 1 ? '' : 's'}',
                            style: TextStyle(
                              color: c.textMuted,
                              fontSize: 11.5,
                            ),
                          ),
                        ],
                        const Spacer(),
                        Icon(
                          Icons.arrow_forward_rounded,
                          size: 15,
                          color: c.textSecondary,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildRecentCallRow(
    ConceptDColors c,
    CallLogEntry entry, {
    required bool isLast,
  }) {
    final isMissed =
        entry.callType == CallType.missed ||
        entry.callType == CallType.rejected;
    final isIncoming =
        entry.callType == CallType.incoming ||
        entry.callType == CallType.wifiIncoming;
    final dotColor = isMissed
        ? c.missed
        : isIncoming
        ? c.incoming
        : c.outgoing;
    final typeLabel = switch (entry.callType) {
      CallType.missed => 'Missed call',
      CallType.rejected => 'Declined call',
      CallType.incoming || CallType.wifiIncoming => 'Incoming call',
      CallType.outgoing || CallType.wifiOutgoing => 'Outgoing call',
      _ => 'Call',
    };
    final ringSec = _ringDurations[CallRingDurationService.entryKey(entry)];
    final ringLabel = CallRingDurationService.formatRingDuration(ringSec);
    final talkLabel = _formatTalkDuration(entry.duration);
    final metaLabel = talkLabel.isNotEmpty
        ? talkLabel
        : (ringLabel ?? '');
    final timeStr = _formatTimestamp(context, entry.timestamp);
    final note = _findNoteForCall(entry);

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 18,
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
                if (!isLast)
                  Expanded(
                    child: Container(
                      width: 1,
                      margin: const EdgeInsets.symmetric(vertical: 3),
                      color: c.borderStrong,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(bottom: isLast ? 6 : 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          typeLabel,
                          style: TextStyle(
                            color: isMissed ? c.missed : c.textPrimary,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      Text(
                        timeStr,
                        style: TextStyle(
                          color: c.textSecondary,
                          fontSize: 11.5,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                  if (metaLabel.isNotEmpty) ...[
                    const SizedBox(height: 1.5),
                    Text(
                      metaLabel,
                      style: TextStyle(
                        color: c.textMuted,
                        fontSize: 11.5,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                  if (note != null) ...[
                    const SizedBox(height: 6),
                    ConceptDNoteChip(
                      text: note.text,
                      onTap: () async {
                        final ok = await showConceptDNoteSheet(
                          context,
                          number: entry.number ?? _contact.phones.first.number,
                          timestampMs: entry.timestamp,
                          callLogId: entry.id,
                          existing: note,
                        );
                        if (ok && mounted) {
                          unawaited(_loadContactActivity());
                        }
                      },
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildConnectedAppsSection(ConceptDColors c, AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ConceptDSectionHeader(label: l10n.connectedApps),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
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
                  for (int i = 0; i < _contact.socialMedias.length; i++) ...[
                    if (i > 0) Container(height: 1, color: c.borderSubtle),
                    Builder(
                      builder: (_) {
                        final social = _contact.socialMedias[i];
                        IconData icon = Icons.link_outlined;
                        Color color = c.textPrimary;
                        if (social.label == SocialMediaLabel.whatsapp) {
                          icon = Icons.chat_outlined;
                          color = const Color(0xFF25D366);
                        } else if (social.label == SocialMediaLabel.telegram) {
                          icon = Icons.send_outlined;
                          color = const Color(0xFF24A1DE);
                        } else if (social.label == SocialMediaLabel.facebook) {
                          icon = Icons.public_outlined;
                          color = const Color(0xFF1877F2);
                        }
                        return ListTile(
                          leading: Icon(icon, color: color, size: 22),
                          title: Text(
                            social.label.name.capitalize(),
                            style: TextStyle(
                              color: c.textPrimary,
                              fontSize: 14.5,
                            ),
                          ),
                          subtitle: social.userName.isNotEmpty
                              ? Text(
                                  social.userName,
                                  style: TextStyle(
                                    color: c.textSecondary,
                                    fontSize: 12,
                                  ),
                                )
                              : null,
                        );
                      },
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

  Widget _buildSettingsSection(ConceptDColors c, AppLocalizations l10n) {
    final String simText = switch (_callingSimMode) {
      'ask' => l10n.askEveryTime,
      'fixed' when _preferredSim != null => l10n.simSlot(_preferredSim! + 1),
      'fixed' => l10n.simNotSet,
      _ => l10n.simSameAsSystem,
    };
    final ringtoneText = switch (_ringtoneSelection) {
      'silent' => l10n.ringtoneSilent,
      'ringtone' => _customRingtoneName ?? l10n.customRingtone,
      _ => l10n.ringtoneDefault,
    };
    final primaryNum =
        _contact.phones.isNotEmpty ? _contact.phones.first.number.trim() : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ConceptDSectionHeader(label: l10n.contactSettings),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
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
                  _settingsRow(
                    c,
                    icon: Icons.sim_card_outlined,
                    title: l10n.setCallingSim,
                    subtitle: simText,
                    onTap: _setCallingSim,
                  ),
                  Container(height: 1, color: c.borderSubtle),
                  _settingsRow(
                    c,
                    icon: Icons.music_note_outlined,
                    title: l10n.contactRingtone,
                    subtitle: ringtoneText,
                    onTap: _pickRingtone,
                  ),
                  Container(height: 1, color: c.borderSubtle),
                  _settingsRow(
                    c,
                    icon: Icons.share_outlined,
                    title: l10n.shareContact,
                    onTap: _shareContact,
                  ),
                  if (primaryNum.isNotEmpty) ...[
                    Container(height: 1, color: c.borderSubtle),
                    _settingsRow(
                      c,
                      icon: Icons.edit_note_rounded,
                      title: 'Notes & reminders',
                      subtitle:
                          '${_notes.length} note${_notes.length == 1 ? '' : 's'} · ${_reminders.length} upcoming',
                      onTap: () => _openCallHistory(primaryNum),
                    ),
                  ],
                  Container(height: 1, color: c.borderSubtle),
                  SwitchListTile(
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 2,
                    ),
                    secondary: Icon(
                      Icons.voicemail_outlined,
                      color: _sendToVoicemail ? c.nothingRed : c.textSecondary,
                      size: 21,
                    ),
                    title: Text(
                      l10n.routeToVoicemail,
                      style: TextStyle(
                        color: c.textPrimary,
                        fontSize: 14.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    subtitle: Text(
                      _sendToVoicemail
                          ? l10n.routeToVoicemailOn
                          : l10n.voicemailStatusOff,
                      style: TextStyle(
                        color: _sendToVoicemail ? c.nothingRed : c.textMuted,
                        fontSize: 12,
                      ),
                    ),
                    activeThumbColor: Colors.white,
                    activeTrackColor: c.nothingRed,
                    value: _sendToVoicemail,
                    onChanged: (val) async {
                      try {
                        final updated =
                            await _channel.invokeMethod<bool>(
                              'setContactSendToVoicemail',
                              {'contactId': _contact.id, 'enabled': val},
                            ) ??
                            val;
                        if (mounted) {
                          setState(() => _sendToVoicemail = updated);
                        }
                      } catch (_) {}
                    },
                  ),
                  Container(height: 1, color: c.borderSubtle),
                  ValueListenableBuilder<List<String>>(
                    valueListenable: BlockingManager.blockedNumbersNotifier,
                    builder: (context, _, __) {
                      final isBlocked = _contact.phones.any(
                        (n) => BlockingManager.isBlocked(n.number),
                      );
                      return _settingsRow(
                        c,
                        icon: Icons.block_rounded,
                        title: isBlocked
                            ? l10n.unblockNumbers
                            : l10n.blockNumbers,
                        textColor: isBlocked ? c.textPrimary : c.missed,
                        iconColor: isBlocked ? c.textPrimary : c.missed,
                        onTap: _toggleBlockContact,
                      );
                    },
                  ),
                  Container(height: 1, color: c.borderSubtle),
                  _settingsRow(
                    c,
                    icon: Icons.delete_outline_rounded,
                    title: l10n.delete,
                    textColor: c.missed,
                    iconColor: c.missed,
                    onTap: _deleteContact,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _settingsRow(
    ConceptDColors c, {
    required IconData icon,
    required String title,
    String? subtitle,
    Color? textColor,
    Color? iconColor,
    VoidCallback? onTap,
  }) {
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 1),
      leading: Icon(icon, color: iconColor ?? c.textSecondary, size: 21),
      title: Text(
        title,
        style: TextStyle(
          color: textColor ?? c.textPrimary,
          fontSize: 14.5,
          fontWeight: FontWeight.w500,
        ),
      ),
      subtitle: subtitle != null
          ? Text(
              subtitle,
              style: TextStyle(color: c.textSecondary, fontSize: 12),
            )
          : null,
      trailing: onTap != null
          ? Icon(Icons.chevron_right_rounded, size: 18, color: c.textMuted)
          : null,
      onTap: onTap,
    );
  }
}

extension StringExtension on String {
  String capitalize() {
    if (isEmpty) return this;
    return '${this[0].toUpperCase()}${substring(1)}';
  }
}

/// In-app ringtone picker — never launches the system picker, so the phone-wide
/// default ringtone cannot be mutated as a side effect.
class _ContactRingtoneSheet extends StatefulWidget {
  const _ContactRingtoneSheet({
    required this.tones,
    required this.currentSelection,
    required this.currentUri,
    required this.defaultLabel,
    required this.silentLabel,
    required this.title,
    required this.onPreview,
    required this.onStopPreview,
    required this.onSelected,
  });

  final List<Map<String, dynamic>> tones;
  final String currentSelection;
  final String? currentUri;
  final String defaultLabel;
  final String silentLabel;
  final String title;
  final Future<void> Function(String? uri) onPreview;
  final Future<void> Function() onStopPreview;
  final Future<void> Function(String selection, String? uri) onSelected;

  @override
  State<_ContactRingtoneSheet> createState() => _ContactRingtoneSheetState();
}

class _ContactRingtoneSheetState extends State<_ContactRingtoneSheet> {
  late String _selection;
  String? _uri;

  @override
  void initState() {
    super.initState();
    _selection = widget.currentSelection;
    _uri = widget.currentUri;
  }

  @override
  void dispose() {
    widget.onStopPreview();
    super.dispose();
  }

  Future<void> _choose(String selection, String? uri) async {
    setState(() {
      _selection = selection;
      _uri = uri;
    });
    if (selection == 'ringtone') {
      await widget.onPreview(uri);
    } else {
      await widget.onStopPreview();
    }
    try {
      await widget.onSelected(selection, uri);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final c = ConceptDColors.of(context);
    final maxHeight = MediaQuery.sizeOf(context).height * 0.75;

    return SafeArea(
      child: Container(
        constraints: BoxConstraints(maxHeight: maxHeight),
        margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: c.borderStrong, width: 1),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 12),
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
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 8),
              child: Text(
                widget.title.toUpperCase(),
                style: context.dialerTextStyle(
                  DialerFontRole.pageTitle,
                  TextStyle(
                    color: c.textPrimary,
                    fontSize: 16,
                    letterSpacing: 0.9,
                  ),
                ),
              ),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: widget.tones.length + 2,
                itemBuilder: (context, index) {
                  if (index == 0) {
                    return _tile(
                      c,
                      label: widget.defaultLabel,
                      selected: _selection == 'default',
                      onTap: () => _choose('default', null),
                    );
                  }
                  if (index == 1) {
                    return _tile(
                      c,
                      label: widget.silentLabel,
                      selected: _selection == 'silent',
                      onTap: () => _choose('silent', 'silent'),
                    );
                  }
                  final tone = widget.tones[index - 2];
                  final uri = tone['uri'] as String?;
                  final title = (tone['title'] as String?) ?? '';
                  final selected =
                      _selection == 'ringtone' && _uri != null && _uri == uri;
                  return _tile(
                    c,
                    label: title,
                    selected: selected,
                    onTap: () => _choose('ringtone', uri),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tile(
    ConceptDColors c, {
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 20),
      title: Text(
        label,
        style: TextStyle(
          color: c.textPrimary,
          fontSize: 14.5,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
        ),
      ),
      trailing: selected
          ? Icon(Icons.check_rounded, color: c.nothingRed)
          : null,
      onTap: onTap,
    );
  }
}
