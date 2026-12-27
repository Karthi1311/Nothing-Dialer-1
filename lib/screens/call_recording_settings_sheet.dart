import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_contacts/flutter_contacts.dart';
import 'package:nothing_dialer/l10n/app_localizations.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import '../extensions/dialer_text_style.dart';
import '../services/app_font_config.dart';
import '../services/contact_by_phone.dart';
import '../services/contacts_cache.dart';
import '../services/recording_library_service.dart';
import '../widgets/settings_picker_sheet.dart';
import 'saved_recordings_screen.dart';

Future<void> showCallRecordingSettingsSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    isDismissible: true,
    enableDrag: true,
    backgroundColor: Colors.transparent,
    builder: (sheetContext) => const _CallRecordingSettingsSheet(),
  );
}

class _CallRecordingSettingsSheet extends StatefulWidget {
  const _CallRecordingSettingsSheet();

  @override
  State<_CallRecordingSettingsSheet> createState() =>
      _CallRecordingSettingsSheetState();
}

class _RecordingEngineStatus {
  final bool shizukuInstalled;
  final bool shizukuBinderAlive;
  final bool shizukuPermissionGranted;
  final int? shizukuUid;
  final bool adbSupported;
  final bool adbReady;
  final bool adbPairedBefore;
  final int? adbPairingPort;
  final int? adbConnectPort;
  final bool adbWifiConnected;
  final bool? adbWirelessEnabled;
  final String adbStatusStage;
  final bool microphoneGranted;

  const _RecordingEngineStatus({
    this.shizukuInstalled = false,
    this.shizukuBinderAlive = false,
    this.shizukuPermissionGranted = false,
    this.shizukuUid,
    this.adbSupported = false,
    this.adbReady = false,
    this.adbPairedBefore = false,
    this.adbPairingPort,
    this.adbConnectPort,
    this.adbWifiConnected = true,
    this.adbWirelessEnabled,
    this.adbStatusStage = 'idle',
    this.microphoneGranted = false,
  });

  bool get shizukuReady => shizukuBinderAlive && shizukuPermissionGranted;
  bool get captureReady => adbReady || shizukuReady;
}

class _CallRecordingSettingsSheetState
    extends State<_CallRecordingSettingsSheet>
    with WidgetsBindingObserver {
  static const _recChannel = MethodChannel('nothing_dialer/recording');

  String _mode = 'off'; // 'off' | 'all' | 'unsaved' | 'selected'
  List<String> _selectedNumbers = [];
  _RecordingEngineStatus _engineStatus = const _RecordingEngineStatus();
  bool _loading = true;
  bool _requestingShizuku = false;
  bool _startingAdb = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadPrefs();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshEngineStatus();
    }
  }

  Future<_RecordingEngineStatus> _fetchEngineStatus() async {
    try {
      final raw = await _recChannel.invokeMapMethod<String, dynamic>(
        'getRecordingEngineStatus',
      );
      if (raw != null) {
        return _RecordingEngineStatus(
          shizukuInstalled: raw['shizukuInstalled'] == true,
          shizukuBinderAlive: raw['shizukuBinderAlive'] == true,
          shizukuPermissionGranted: raw['shizukuPermissionGranted'] == true,
          shizukuUid: (raw['shizukuUid'] as num?)?.toInt(),
          adbSupported: raw['adbSupported'] == true,
          adbReady: raw['adbReady'] == true,
          adbPairedBefore: raw['adbPairedBefore'] == true,
          adbPairingPort: (raw['adbPairingPort'] as num?)?.toInt(),
          adbConnectPort: (raw['adbConnectPort'] as num?)?.toInt(),
          adbWifiConnected: raw['adbWifiConnected'] != false,
          adbWirelessEnabled: raw['adbWirelessEnabled'] is bool
              ? raw['adbWirelessEnabled'] as bool
              : null,
          adbStatusStage: (raw['adbStatusStage'] as String?) ?? 'idle',
          microphoneGranted: raw['microphoneGranted'] == true,
        );
      }
    } catch (_) {}
    return const _RecordingEngineStatus();
  }

  Future<void> _refreshEngineStatus() async {
    final status = await _fetchEngineStatus();
    if (mounted) {
      setState(() => _engineStatus = status);
    }
  }

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final mode = prefs.getString('call_recording_mode') ?? 'off';
    final jsonStr = prefs.getString('call_recording_selected_numbers') ?? '[]';
    List<String> parsed = [];
    try {
      parsed = (jsonDecode(jsonStr) as List).cast<String>();
    } catch (_) {}

    if (await Permission.contacts.isGranted && !ContactsCache.hasData) {
      try {
        await ContactsCache.load(
          fetch: () => FlutterContacts.getContacts(
            withProperties: true,
            withThumbnail: false,
          ),
        );
      } catch (_) {}
    }

    final engineStatus = await _fetchEngineStatus();

    if (mounted) {
      setState(() {
        _mode = mode;
        _selectedNumbers = parsed;
        _engineStatus = engineStatus;
        _loading = false;
      });
    }
  }

  Future<void> _setMode(String mode) async {
    if (mode != 'off' && !_engineStatus.captureReady) {
      final status = await Permission.microphone.request();
      await _refreshEngineStatus();
      if (!status.isGranted && !_engineStatus.captureReady) {
        if (mounted) {
          final l10n = AppLocalizations.of(context);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(l10n.callRecordingPermissionHint),
              action: status.isPermanentlyDenied
                  ? SnackBarAction(
                      label: l10n.settings,
                      onPressed: openAppSettings,
                    )
                  : null,
            ),
          );
        }
        return;
      }
    }
    setState(() => _mode = mode);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('call_recording_mode', mode);
  }

  Future<void> _grantShizukuPermission() async {
    if (_requestingShizuku) return;
    setState(() => _requestingShizuku = true);
    try {
      await _recChannel.invokeMethod<bool>('requestShizukuPermission');
    } catch (_) {}
    await _refreshEngineStatus();
    if (mounted) {
      setState(() => _requestingShizuku = false);
    }
  }

  Future<void> _openOrInstallShizuku() async {
    if (_engineStatus.shizukuInstalled) {
      try {
        final opened = await _recChannel.invokeMethod<bool>('openShizukuApp');
        if (opened == true) return;
      } catch (_) {}
    }
    final playUri = Uri.parse(
      'https://play.google.com/store/apps/details?id=moe.shizuku.privileged.api',
    );
    final launched = await launchUrl(
      playUri,
      mode: LaunchMode.externalApplication,
    );
    if (!launched) {
      final siteUri = Uri.parse('https://shizuku.rikka.app/download/');
      await launchUrl(siteUri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _startAdbQuick() async {
    if (_startingAdb) return;
    setState(() => _startingAdb = true);
    try {
      final res = await _recChannel.invokeMapMethod<String, dynamic>(
        'startAdbRecorder',
      );
      await _refreshEngineStatus();
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      if (res?['ok'] == true) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(l10n.adbStartedTurnOffHint)));
      } else {
        await _openAdbSetupDialog(initialError: res?['error'] as String?);
      }
    } catch (_) {
      if (mounted) await _openAdbSetupDialog();
    } finally {
      if (mounted) setState(() => _startingAdb = false);
    }
  }

  Future<void> _stopAdbDaemon() async {
    try {
      await _recChannel.invokeMethod('stopAdbRecorder');
    } catch (_) {}
    await _refreshEngineStatus();
  }

  Future<void> _openAdbSetupDialog({
    String? initialError,
    bool launchNotificationFlow = false,
  }) async {
    if (launchNotificationFlow) {
      unawaited(_launchNotificationPairing());
    }
    final started = await showDialog<bool>(
      context: context,
      builder: (_) => _AdbSetupDialog(
        channel: _recChannel,
        initialStatus: _engineStatus,
        initialError: initialError,
      ),
    );
    if (started != true) {
      await _recChannel
          .invokeMethod('cancelAdbNotificationPairing')
          .catchError((_) {});
    }
    await _refreshEngineStatus();
    if (started == true && mounted) {
      final l10n = AppLocalizations.of(context);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.adbStartedTurnOffHint)));
    }
  }

  Future<void> _launchNotificationPairing() async {
    try {
      await Permission.notification.request();
      await _recChannel.invokeMethod('startAdbNotificationPairing');
    } catch (_) {}
  }

  Widget _buildEngineCard({
    required BuildContext context,
    required AppLocalizations l10n,
    required Color accentColor,
    required IconData icon,
    required String label,
    String? actionLabel,
    VoidCallback? onAction,
    String? secondaryActionLabel,
    VoidCallback? onSecondaryAction,
    bool showRefresh = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(icon, color: accentColor, size: 18),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              style: context.dialerTextStyle(
                DialerFontRole.secondary,
                TextStyle(fontSize: 12.5, color: cs.onSurface),
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (secondaryActionLabel != null && onSecondaryAction != null)
            TextButton(
              onPressed: onSecondaryAction,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              child: Text(secondaryActionLabel),
            ),
          if (actionLabel != null)
            TextButton(
              onPressed: onAction,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              child: Text(actionLabel),
            ),
          if (showRefresh)
            IconButton(
              tooltip: l10n.callRecordingRefreshTooltip,
              onPressed: _refreshEngineStatus,
              icon: const Icon(Icons.refresh_rounded, size: 16),
              visualDensity: VisualDensity.compact,
            ),
        ],
      ),
    );
  }

  Widget _buildAdbEngineCard(BuildContext context, AppLocalizations l10n) {
    final st = _engineStatus;
    if (!st.adbSupported) return const SizedBox.shrink();

    final cs = Theme.of(context).colorScheme;
    if (st.adbReady) {
      return _buildEngineCard(
        context: context,
        l10n: l10n,
        accentColor: const Color(0xFF34C759),
        icon: Icons.check_circle_outline,
        label: l10n.adbEngineStatusActive,
        actionLabel: l10n.adbEngineActionStop,
        onAction: _stopAdbDaemon,
        showRefresh: true,
      );
    }
    if (st.adbPairedBefore) {
      return _buildEngineCard(
        context: context,
        l10n: l10n,
        accentColor: const Color(0xFFFF9F0A),
        icon: Icons.developer_mode_outlined,
        label: l10n.adbEngineStatusPaired,
        secondaryActionLabel: l10n.adbEngineActionSetup,
        onSecondaryAction: () => _openAdbSetupDialog(),
        actionLabel: _startingAdb ? '...' : l10n.adbEngineActionStart,
        onAction: _startingAdb ? null : _startAdbQuick,
        showRefresh: true,
      );
    }
    return _buildEngineCard(
      context: context,
      l10n: l10n,
      accentColor: cs.primary,
      icon: Icons.usb_outlined,
      label: l10n.adbEngineStatusSetup,
      actionLabel: l10n.adbEngineActionSetup,
      onAction: () => _openAdbSetupDialog(launchNotificationFlow: true),
      showRefresh: true,
    );
  }

  Widget _buildShizukuStatusCard(BuildContext context, AppLocalizations l10n) {
    final cs = Theme.of(context).colorScheme;
    final st = _engineStatus;

    final Color accentColor;
    final IconData icon;
    final String label;
    final String? actionLabel;
    final VoidCallback? onAction;

    if (st.shizukuReady) {
      accentColor = const Color(0xFF34C759);
      icon = Icons.check_circle_outline;
      label = l10n.shizukuStatusActive;
      actionLabel = null;
      onAction = null;
    } else if (st.shizukuBinderAlive) {
      accentColor = const Color(0xFFFF9F0A);
      icon = Icons.admin_panel_settings_outlined;
      label = l10n.shizukuStatusPermissionNeeded;
      actionLabel = _requestingShizuku ? '...' : l10n.shizukuActionAllow;
      onAction = _requestingShizuku ? null : _grantShizukuPermission;
    } else if (st.shizukuInstalled) {
      accentColor = const Color(0xFFFF9F0A);
      icon = Icons.power_settings_new_rounded;
      label = l10n.shizukuStatusStopped;
      actionLabel = l10n.shizukuActionOpen;
      onAction = _openOrInstallShizuku;
    } else {
      accentColor = cs.onSurfaceVariant;
      icon = Icons.info_outline;
      label = l10n.shizukuStatusRequired;
      actionLabel = l10n.shizukuActionGet;
      onAction = _openOrInstallShizuku;
    }

    return _buildEngineCard(
      context: context,
      l10n: l10n,
      accentColor: accentColor,
      icon: icon,
      label: label,
      actionLabel: actionLabel,
      onAction: onAction,
      showRefresh: !st.adbSupported,
    );
  }

  Future<void> _saveSelectedNumbers(List<String> updated) async {
    setState(() => _selectedNumbers = updated);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'call_recording_selected_numbers',
      jsonEncode(updated),
    );
  }

  Future<void> _removeNumber(String number) async {
    final updated = List<String>.from(_selectedNumbers)..remove(number);
    await _saveSelectedNumbers(updated);
  }

  Future<void> _showContactPickerSheet() async {
    final status = await Permission.contacts.request();
    if (!mounted) return;
    if (!status.isGranted) {
      final l10n = AppLocalizations.of(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.callRecordingContactsPermissionRequired),
          action: status.isPermanentlyDenied
              ? SnackBarAction(label: l10n.settings, onPressed: openAppSettings)
              : null,
        ),
      );
      return;
    }

    final result = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) =>
          _SelectRecordingContactsSheet(initialNumbers: _selectedNumbers),
    );

    if (result != null && mounted) {
      await _saveSelectedNumbers(result);
    }
  }

  Widget _buildModeOption({
    required String title,
    required String subtitle,
    required String value,
    required IconData icon,
  }) {
    final isSelected = _mode == value;
    final theme = Theme.of(context);

    return Semantics(
      inMutuallyExclusiveGroup: true,
      checked: isSelected,
      child: InkWell(
        onTap: () => _setMode(value),
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          child: Row(
            children: [
              Icon(
                icon,
                color: isSelected
                    ? theme.colorScheme.primary
                    : theme.colorScheme.onSurfaceVariant,
                size: 24,
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: context.dialerTextStyle(
                        DialerFontRole.primary,
                        TextStyle(
                          fontSize: 15,
                          fontWeight: isSelected
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color: theme.colorScheme.onSurface,
                        ),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: context.dialerTextStyle(
                        DialerFontRole.secondary,
                        TextStyle(
                          fontSize: 12,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                isSelected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                color: isSelected
                    ? theme.colorScheme.primary
                    : theme.colorScheme.onSurfaceVariant,
                size: 22,
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return wrapSettingsPickerSheet(
        context,
        child: const SizedBox(
          height: 150,
          child: Center(child: CircularProgressIndicator()),
        ),
      );
    }

    final l10n = AppLocalizations.of(context);
    return wrapSettingsPickerSheet(
      context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          const SettingsPickerHandle(),
          SettingsPickerTitle(title: l10n.callRecordingTitle),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text(
              l10n.callRecordingSaveInfo,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: ListTile(
              dense: true,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              tileColor: Theme.of(context).colorScheme.surfaceContainerHigh,
              leading: Icon(
                Icons.mic_none_outlined,
                color: Theme.of(context).colorScheme.primary,
              ),
              title: Text(
                l10n.viewSavedRecordings,
                style: context.dialerTextStyle(
                  DialerFontRole.primary,
                  const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
              ),
              trailing: const Icon(Icons.chevron_right_rounded, size: 20),
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => const SavedRecordingsScreen(),
                  ),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: ListTile(
              dense: true,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              tileColor: Theme.of(context).colorScheme.surfaceContainerHigh,
              leading: Icon(
                Icons.restore_from_trash_outlined,
                color: Theme.of(context).colorScheme.primary,
              ),
              title: Text(
                l10n.deletedLogRecordingsTitle,
                style: context.dialerTextStyle(
                  DialerFontRole.primary,
                  const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
              ),
              trailing: const Icon(Icons.chevron_right_rounded, size: 20),
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => const SavedRecordingsScreen(
                      initialFilter: RecordingLibraryFilter.deletedLogs,
                    ),
                  ),
                );
              },
            ),
          ),
          _buildAdbEngineCard(context, l10n),
          _buildShizukuStatusCard(context, l10n),
          _buildModeOption(
            title: l10n.callRecordingModeOff,
            subtitle: l10n.callRecordingModeOffSubtitle,
            value: 'off',
            icon: Icons.mic_off_outlined,
          ),
          _buildModeOption(
            title: l10n.callRecordingModeAll,
            subtitle: l10n.callRecordingModeAllSubtitle,
            value: 'all',
            icon: Icons.all_inclusive_rounded,
          ),
          _buildModeOption(
            title: l10n.callRecordingModeUnsaved,
            subtitle: l10n.callRecordingModeUnsavedSubtitle,
            value: 'unsaved',
            icon: Icons.person_off_outlined,
          ),
          _buildModeOption(
            title: l10n.callRecordingModeSelected,
            subtitle: l10n.callRecordingModeSelectedSubtitle,
            value: 'selected',
            icon: Icons.how_to_reg_outlined,
          ),
          if (_mode == 'selected') ...[
            const Divider(indent: 20, endIndent: 20),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    l10n.callRecordingSelectedNumbersCount(
                      _selectedNumbers.length,
                    ),
                    style: context.dialerTextStyle(
                      DialerFontRole.primary,
                      const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    icon: const Icon(Icons.contacts_outlined, size: 18),
                    label: Text(l10n.callRecordingSelectContacts),
                    onPressed: _showContactPickerSheet,
                  ),
                ],
              ),
            ),
            if (_selectedNumbers.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 12,
                ),
                child: Text(
                  l10n.callRecordingNoNumbersSelected,
                  style: context.dialerTextStyle(
                    DialerFontRole.secondary,
                    TextStyle(
                      fontSize: 13,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 200),
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: _selectedNumbers.length,
                  itemBuilder: (ctx, i) {
                    final num = _selectedNumbers[i];
                    final contact = findContactByPhone(num);
                    final displayName = contact?.displayName;
                    return ListTile(
                      dense: true,
                      leading: const Icon(Icons.phone_outlined, size: 18),
                      title: Text(
                        displayName != null && displayName.isNotEmpty
                            ? displayName
                            : num,
                      ),
                      subtitle: displayName != null && displayName.isNotEmpty
                          ? Text(num)
                          : null,
                      trailing: IconButton(
                        icon: const Icon(
                          Icons.remove_circle_outline,
                          size: 18,
                          color: Color(0xFFFF453A),
                        ),
                        onPressed: () => _removeNumber(num),
                      ),
                    );
                  },
                ),
              ),
          ],
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

class _ContactPhoneItem {
  final String displayName;
  final String number;
  final String label;
  final String normalizedDigits;

  const _ContactPhoneItem({
    required this.displayName,
    required this.number,
    required this.label,
    required this.normalizedDigits,
  });
}

class _SelectRecordingContactsSheet extends StatefulWidget {
  final List<String> initialNumbers;

  const _SelectRecordingContactsSheet({required this.initialNumbers});

  @override
  State<_SelectRecordingContactsSheet> createState() =>
      _SelectRecordingContactsSheetState();
}

class _SelectRecordingContactsSheetState
    extends State<_SelectRecordingContactsSheet> {
  final TextEditingController _searchController = TextEditingController();
  List<_ContactPhoneItem> _allItems = [];
  late List<String> _selectedNumbers;
  String _query = '';
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _selectedNumbers = List<String>.from(widget.initialNumbers);
    _loadContacts();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  String _digitsOnly(String value) => value.replaceAll(RegExp(r'\D'), '');

  bool _isNumberSelected(String number) {
    final target = _digitsOnly(number);
    if (target.isEmpty) return false;
    return _selectedNumbers.any((existing) {
      final ex = _digitsOnly(existing);
      if (ex.isEmpty) return false;
      if (ex == target) return true;
      if (ex.length >= 7 && target.length >= 7) {
        return ex.endsWith(target) || target.endsWith(ex);
      }
      return false;
    });
  }

  void _toggleNumber(String number) {
    final target = _digitsOnly(number);
    if (target.isEmpty) return;
    setState(() {
      final idx = _selectedNumbers.indexWhere((existing) {
        final ex = _digitsOnly(existing);
        if (ex.isEmpty) return false;
        if (ex == target) return true;
        if (ex.length >= 7 && target.length >= 7) {
          return ex.endsWith(target) || target.endsWith(ex);
        }
        return false;
      });
      if (idx >= 0) {
        _selectedNumbers.removeAt(idx);
      } else {
        _selectedNumbers.add(number.trim());
      }
    });
  }

  Future<void> _loadContacts() async {
    try {
      final contacts = await ContactsCache.load(
        fetch: () => FlutterContacts.getContacts(
          withProperties: true,
          withThumbnail: false,
        ),
      );
      final sorted = contacts.where((c) => c.phones.isNotEmpty).toList()
        ..sort(
          (a, b) => a.displayName.toLowerCase().compareTo(
            b.displayName.toLowerCase(),
          ),
        );
      final items = <_ContactPhoneItem>[];
      final seenDigits = <String>{};
      for (final c in sorted) {
        for (final p in c.phones) {
          final digits = _digitsOnly(p.number);
          if (digits.isEmpty || !seenDigits.add('${c.id}:$digits')) continue;
          items.add(
            _ContactPhoneItem(
              displayName: c.displayName.isNotEmpty ? c.displayName : p.number,
              number: p.number.trim(),
              label: p.label.name,
              normalizedDigits: digits,
            ),
          );
        }
      }
      if (mounted) {
        setState(() {
          _allItems = items;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final q = _query.trim().toLowerCase();
    final qDigits = _digitsOnly(_query);
    final filtered = q.isEmpty
        ? _allItems
        : _allItems.where((item) {
            if (item.displayName.toLowerCase().contains(q)) return true;
            if (item.number.toLowerCase().contains(q)) return true;
            if (qDigits.isNotEmpty && item.normalizedDigits.contains(qDigits)) {
              return true;
            }
            return false;
          }).toList();

    final canAddManual = qDigits.length >= 3 && !_isNumberSelected(_query);

    return wrapSettingsPickerSheet(
      context,
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.78,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SettingsPickerHandle(),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.callRecordingSelectContactsTitle,
                      style: context.dialerTextStyle(
                        DialerFontRole.pageTitle,
                        const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, _selectedNumbers),
                    child: Text(
                      l10n.callRecordingSaveCount(_selectedNumbers.length),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
              child: TextField(
                controller: _searchController,
                onChanged: (val) => setState(() => _query = val),
                decoration: InputDecoration(
                  hintText: l10n.callRecordingSearchHint,
                  prefixIcon: const Icon(Icons.search),
                  suffixIcon: _query.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () {
                            _searchController.clear();
                            setState(() => _query = '');
                          },
                        )
                      : null,
                  filled: true,
                  fillColor: theme.colorScheme.surfaceContainerHighest
                      .withValues(alpha: 0.45),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide.none,
                  ),
                  contentPadding: const EdgeInsets.symmetric(vertical: 10),
                ),
              ),
            ),
            if (canAddManual)
              ListTile(
                leading: const Icon(Icons.add_circle_outline),
                title: Text(l10n.callRecordingAddNumber(_query.trim())),
                subtitle: Text(l10n.callRecordingAddCustomSubtitle),
                onTap: () {
                  _toggleNumber(_query.trim());
                  _searchController.clear();
                  setState(() => _query = '');
                },
              ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : filtered.isEmpty
                  ? Center(
                      child: Text(
                        l10n.callRecordingNoMatchingContacts,
                        style: context.dialerTextStyle(
                          DialerFontRole.secondary,
                          TextStyle(color: theme.colorScheme.onSurfaceVariant),
                        ),
                      ),
                    )
                  : ListView.builder(
                      itemCount: filtered.length,
                      itemBuilder: (ctx, i) {
                        final item = filtered[i];
                        final selected = _isNumberSelected(item.number);
                        final initial = item.displayName.isNotEmpty
                            ? item.displayName[0].toUpperCase()
                            : '?';
                        return CheckboxListTile(
                          value: selected,
                          onChanged: (_) => _toggleNumber(item.number),
                          secondary: CircleAvatar(
                            backgroundColor:
                                theme.colorScheme.surfaceContainerHighest,
                            child: Text(
                              initial,
                              style: TextStyle(
                                color: theme.colorScheme.onSurface,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          title: Text(
                            item.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${item.number} · ${item.label}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AdbSetupDialog extends StatefulWidget {
  final MethodChannel channel;
  final _RecordingEngineStatus initialStatus;
  final String? initialError;

  const _AdbSetupDialog({
    required this.channel,
    required this.initialStatus,
    this.initialError,
  });

  @override
  State<_AdbSetupDialog> createState() => _AdbSetupDialogState();
}

class _AdbSetupDialogState extends State<_AdbSetupDialog> {
  final _pairingPortCtrl = TextEditingController();
  final _pairingCodeCtrl = TextEditingController();
  final _connectPortCtrl = TextEditingController();

  Timer? _pollTimer;
  Timer? _mdnsSlowTimer;
  bool _busy = false;
  bool _showManualFields = false;
  bool _mdnsSlow = false;
  bool _pairedBefore = false;
  bool _wifiConnected = true;
  bool? _wirelessEnabled;
  String _statusStage = 'idle';
  String? _error;
  int? _detectedPairingPort;
  int? _detectedConnectPort;

  @override
  void initState() {
    super.initState();
    _error = widget.initialError;
    _pairedBefore = widget.initialStatus.adbPairedBefore;
    _wifiConnected = widget.initialStatus.adbWifiConnected;
    _wirelessEnabled = widget.initialStatus.adbWirelessEnabled;
    _statusStage = widget.initialStatus.adbStatusStage;
    _detectedPairingPort = widget.initialStatus.adbPairingPort;
    _detectedConnectPort = widget.initialStatus.adbConnectPort;
    if (_detectedPairingPort != null) {
      _pairingPortCtrl.text = '$_detectedPairingPort';
    }
    if (_detectedConnectPort != null) {
      _connectPortCtrl.text = '$_detectedConnectPort';
    }
    _startDiscovery();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _mdnsSlowTimer?.cancel();
    widget.channel.invokeMethod('stopAdbDiscovery').catchError((_) {});
    _pairingPortCtrl.dispose();
    _pairingCodeCtrl.dispose();
    _connectPortCtrl.dispose();
    super.dispose();
  }

  Future<void> _startDiscovery() async {
    try {
      await widget.channel.invokeMethod('startAdbDiscovery');
    } catch (_) {}
    _mdnsSlowTimer?.cancel();
    _mdnsSlowTimer = Timer(const Duration(seconds: 6), () {
      if (!mounted) return;
      if (_detectedPairingPort == null && _detectedConnectPort == null) {
        setState(() => _mdnsSlow = true);
      }
    });
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _pollPorts();
    });
  }

  Future<void> _pollPorts() async {
    try {
      final raw = await widget.channel.invokeMapMethod<String, dynamic>(
        'getRecordingEngineStatus',
      );
      if (!mounted || raw == null) return;
      if (raw['adbReady'] == true) {
        _pollTimer?.cancel();
        _mdnsSlowTimer?.cancel();
        Navigator.pop(context, true);
        return;
      }
      final pairPort = (raw['adbPairingPort'] as num?)?.toInt();
      final connPort = (raw['adbConnectPort'] as num?)?.toInt();
      setState(() {
        _detectedPairingPort = pairPort;
        _detectedConnectPort = connPort;
        _pairedBefore = raw['adbPairedBefore'] == true;
        _wifiConnected = raw['adbWifiConnected'] != false;
        _wirelessEnabled = raw['adbWirelessEnabled'] is bool
            ? raw['adbWirelessEnabled'] as bool
            : null;
        _statusStage = (raw['adbStatusStage'] as String?) ?? _statusStage;
        if (pairPort != null || connPort != null) {
          _mdnsSlow = false;
        }
        if (_pairingPortCtrl.text.isEmpty && pairPort != null) {
          _pairingPortCtrl.text = '$pairPort';
        }
        if (_connectPortCtrl.text.isEmpty && connPort != null) {
          _connectPortCtrl.text = '$connPort';
        }
      });
    } catch (_) {}
  }

  Future<void> _copyDiagnostics() async {
    final l10n = AppLocalizations.of(context);
    try {
      final text =
          await widget.channel.invokeMethod<String>('getAdbDiagnostics') ?? '';
      if (text.isNotEmpty) {
        await Clipboard.setData(ClipboardData(text: text));
      }
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(l10n.adbCopiedDebugInfo)));
      }
    } catch (_) {}
  }

  String? _buildLiveStatusHint(AppLocalizations l10n) {
    if (_statusStage == 'paired_connecting') {
      return l10n.adbStatusPairedConnecting;
    }
    if (!_wifiConnected && _wirelessEnabled != true) {
      return l10n.adbStatusWifiOff;
    }
    if (_wirelessEnabled == false) {
      return l10n.adbStatusWirelessOff;
    }
    if (_mdnsSlow && _detectedPairingPort == null && _detectedConnectPort == null) {
      return l10n.adbStatusMdnsSlow;
    }
    return null;
  }

  Future<void> _openDevSettingsWithNotification() async {
    try {
      await Permission.notification.request();
      await widget.channel.invokeMethod('startAdbNotificationPairing');
    } catch (_) {}
  }

  Future<void> _submitPairAndStart() async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context);
    final pairingPort = int.tryParse(_pairingPortCtrl.text.trim());
    final pairingCode = _pairingCodeCtrl.text.replaceAll(RegExp(r'\D'), '');
    final connectPort = int.tryParse(_connectPortCtrl.text.trim());

    if (pairingPort == null || pairingPort <= 0 || pairingCode.length < 4) {
      setState(() => _error = l10n.adbInvalidPortOrCodeError);
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await widget.channel
          .invokeMapMethod<String, dynamic>('pairAndStartAdbRecorder', {
            'pairingPort': pairingPort,
            'pairingCode': pairingCode,
            if (connectPort != null && connectPort > 0)
              'connectPort': connectPort,
          });
      if (!mounted) return;
      if (res?['ok'] == true) {
        Navigator.pop(context, true);
      } else {
        setState(() {
          _busy = false;
          _error = (res?['error'] as String?) ?? l10n.adbGenericFailure;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = l10n.adbGenericFailure;
        });
      }
    }
  }

  Future<void> _submitQuickStart() async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context);
    final connectPort = int.tryParse(_connectPortCtrl.text.trim());

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await widget.channel.invokeMapMethod<String, dynamic>(
        'startAdbRecorder',
        {
          if (connectPort != null && connectPort > 0)
            'connectPort': connectPort,
        },
      );
      if (!mounted) return;
      if (res?['ok'] == true) {
        Navigator.pop(context, true);
      } else {
        setState(() {
          _busy = false;
          _error = (res?['error'] as String?) ?? l10n.adbGenericFailure;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = l10n.adbGenericFailure;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final liveHint = _buildLiveStatusHint(l10n);

    return AlertDialog(
      title: Text(l10n.adbSetupSheetTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.adbSetupSteps,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _busy ? null : _openDevSettingsWithNotification,
              icon: const Icon(Icons.notifications_active_outlined, size: 18),
              label: Text(l10n.adbEngineActionPairNotification),
            ),
            if (_pairedBefore) ...[
              const SizedBox(height: 8),
              FilledButton.tonal(
                onPressed: _busy ? null : _submitQuickStart,
                child: Text(
                  _busy
                      ? '...'
                      : (_detectedConnectPort != null
                          ? '${l10n.adbEngineActionStart} ($_detectedConnectPort)'
                          : l10n.adbEngineActionStart),
                ),
              ),
            ],
            if (liveHint != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  liveHint,
                  style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12),
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.errorContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _error!,
                      style: TextStyle(color: cs.onErrorContainer, fontSize: 12),
                    ),
                    const SizedBox(height: 4),
                    TextButton.icon(
                      onPressed: _copyDiagnostics,
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        minimumSize: const Size(0, 28),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        foregroundColor: cs.onErrorContainer,
                      ),
                      icon: const Icon(Icons.copy_rounded, size: 14),
                      label: Text(
                        l10n.adbCopyDebugInfo,
                        style: const TextStyle(fontSize: 11.5),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () =>
                    setState(() => _showManualFields = !_showManualFields),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                ),
                child: Text(
                  l10n.adbEngineActionManualEntry,
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
            ),
            if (_showManualFields) ...[
              const SizedBox(height: 8),
              Text(
                l10n.adbPairSectionTitle,
                style: Theme.of(context).textTheme.labelLarge,
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _pairingPortCtrl,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: InputDecoration(
                  labelText: l10n.adbPairingPortLabel,
                  helperText: _detectedPairingPort != null
                      ? l10n.adbPortDetectedHint(_detectedPairingPort!)
                      : null,
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _pairingCodeCtrl,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                maxLength: 6,
                decoration: InputDecoration(
                  labelText: l10n.adbPairingCodeLabel,
                  counterText: '',
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: _busy ? null : _submitPairAndStart,
                child: Text(_busy ? '...' : l10n.adbEngineActionPair),
              ),
              const Divider(height: 24),
              Text(
                l10n.adbConnectSectionTitle,
                style: Theme.of(context).textTheme.labelLarge,
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _connectPortCtrl,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: InputDecoration(
                  labelText: l10n.adbConnectPortOptionalLabel,
                  helperText: _detectedConnectPort != null
                      ? l10n.adbPortDetectedHint(_detectedConnectPort!)
                      : null,
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              FilledButton.tonal(
                onPressed: _busy ? null : _submitQuickStart,
                child: Text(_busy ? '...' : l10n.adbEngineActionStart),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context, false),
          child: Text(l10n.cancel),
        ),
      ],
    );
  }
}
