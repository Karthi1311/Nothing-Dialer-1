import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import '../extensions/dialer_text_style.dart';
import '../main.dart' as main_app;
import '../services/app_font_config.dart';
import '../services/call_notes_service.dart';
import '../services/call_reminder_service.dart';
import '../services/time_format_prefs.dart';
import 'concept_d_widgets.dart';

/// Shared quick-note bottom sheet used across Recents and View Contact.
/// Trims and caps note text at 500 chars to match native `CallNotesStore`.
Future<bool> showConceptDNoteSheet(
  BuildContext context, {
  required String number,
  int? timestampMs,
  String? callLogId,
  CallNoteEntry? existing,
  String? title,
}) async {
  final cleanNum = number.trim();
  if (cleanNum.isEmpty) return false;
  final c = ConceptDColors.of(context);
  final ctrl = TextEditingController(text: existing?.text ?? '');
  final result = await showModalBottomSheet<String?>(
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
              Row(
                children: [
                  Expanded(
                    child: Text(
                      (title ?? 'CALL NOTE').toUpperCase(),
                      style: ctx.dialerTextStyle(
                        DialerFontRole.pageTitle,
                        TextStyle(
                          fontSize: 18,
                          letterSpacing: 1.0,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                  ),
                  ConceptDIconCircle(
                    icon: Icons.close_rounded,
                    size: 32,
                    iconSize: 16,
                    onTap: () => Navigator.pop(ctx),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: ctrl,
                maxLines: 3,
                maxLength: 500,
                autofocus: true,
                style: ctx.dialerTextStyle(
                  DialerFontRole.primary,
                  TextStyle(color: c.textPrimary, fontSize: 14),
                ),
                decoration: InputDecoration(
                  hintText: 'Write a quick note…',
                  hintStyle: ctx.dialerTextStyle(
                    DialerFontRole.secondary,
                    TextStyle(color: c.textMuted, fontSize: 14),
                  ),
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
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide(color: c.textSecondary),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final preset in const [
                    'Call back later',
                    'Follow up',
                    'Busy right now',
                  ])
                    ConceptDFilterPill(
                      label: preset,
                      selected: false,
                      onTap: () {
                        final cur = ctrl.text.trim();
                        final next = cur.isEmpty ? preset : '$cur · $preset';
                        ctrl.text = next.length > 500
                            ? next.substring(0, 500)
                            : next;
                        ctrl.selection = TextSelection.fromPosition(
                          TextPosition(offset: ctrl.text.length),
                        );
                      },
                    ),
                ],
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  if (existing != null) ...[
                    Expanded(
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: c.missed,
                          side: BorderSide(color: c.missed.withValues(alpha: 0.5)),
                          shape: const StadiumBorder(),
                          padding: const EdgeInsets.symmetric(vertical: 12),
                        ),
                        onPressed: () => Navigator.pop(ctx, ''),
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
                      onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
                      child: const Text('Save note'),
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
  ctrl.dispose();
  if (result == null) return false;
  if (result.isEmpty) {
    if (existing != null) {
      return CallNotesService.delete(existing.key);
    }
    return false;
  }
  final safeText = result.length > 500 ? result.substring(0, 500) : result;
  return CallNotesService.save(
    number: cleanNum,
    timestampMs: timestampMs ?? DateTime.now().millisecondsSinceEpoch,
    callLogId: callLogId,
    text: safeText,
  );
}

/// Shared quick callback reminder sheet used across Recents and View Contact.
Future<CallReminderItem?> showConceptDReminderSheet(
  BuildContext context, {
  required String number,
  String? contactName,
}) async {
  final cleanNum = number.trim();
  if (cleanNum.isEmpty) return null;
  final c = ConceptDColors.of(context);
  final noteCtrl = TextEditingController();
  final picked = await showModalBottomSheet<DateTime>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) {
      final now = DateTime.now();
      final tonight = DateTime(now.year, now.month, now.day, 20, 0);
      final tonightAt = tonight.isAfter(now)
          ? tonight
          : tonight.add(const Duration(days: 1));
      return Padding(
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
                  'REMIND TO CALL BACK',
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
                  controller: noteCtrl,
                  maxLength: 200,
                  style: ctx.dialerTextStyle(
                    DialerFontRole.primary,
                    TextStyle(color: c.textPrimary, fontSize: 13.5),
                  ),
                  decoration: InputDecoration(
                    hintText: 'Optional reminder note',
                    hintStyle: TextStyle(color: c.textMuted, fontSize: 13.5),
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
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final entry in <(String, DateTime)>[
                      ('2 min', now.add(const Duration(minutes: 2))),
                      ('5 min', now.add(const Duration(minutes: 5))),
                      ('15 min', now.add(const Duration(minutes: 15))),
                      ('30 min', now.add(const Duration(minutes: 30))),
                      ('1 hr', now.add(const Duration(hours: 1))),
                      ('Tonight', tonightAt),
                    ])
                      ConceptDFilterPill(
                        label: entry.$1,
                        selected: false,
                        onTap: () => Navigator.pop(ctx, entry.$2),
                      ),
                    ConceptDFilterPill(
                      label: 'Custom mins',
                      selected: false,
                      onTap: () async {
                        final minsCtrl = TextEditingController();
                        final mins = await showDialog<int>(
                          context: ctx,
                          builder: (dCtx) => AlertDialog(
                            backgroundColor: c.surface,
                            title: Text(
                              'Custom minutes',
                              style: TextStyle(color: c.textPrimary),
                            ),
                            content: TextField(
                              controller: minsCtrl,
                              keyboardType: TextInputType.number,
                              autofocus: true,
                              style: TextStyle(color: c.textPrimary),
                              decoration: const InputDecoration(
                                hintText: '1 – 10080',
                              ),
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(dCtx),
                                child: const Text('Cancel'),
                              ),
                              FilledButton(
                                onPressed: () {
                                  final v = int.tryParse(minsCtrl.text.trim());
                                  if (v == null || v < 1 || v > 10080) {
                                    Navigator.pop(dCtx);
                                    return;
                                  }
                                  Navigator.pop(dCtx, v);
                                },
                                child: const Text('Set'),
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
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
  final noteText = noteCtrl.text.trim();
  noteCtrl.dispose();
  if (picked == null || !context.mounted) return null;
  if (!picked.isAfter(DateTime.now())) return null;

  await Permission.notification.request();
  final created = await CallReminderService.schedule(
    number: cleanNum,
    contactName: contactName?.trim().isNotEmpty == true
        ? contactName!.trim()
        : null,
    triggerAt: picked,
    note: noteText.isEmpty ? null : noteText.substring(0, noteText.length.clamp(0, 200)),
  );
  if (context.mounted) {
    final use24 = resolveUse24HourFormat(
      mode: main_app.timeFormatModeNotifier.value,
      systemUse24Hour: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    final when = buildDateTimeFormat(
      Localizations.localeOf(context).toString(),
      use24Hour: use24,
      includeYear: false,
    ).format(picked);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          created != null
              ? 'Reminder set for $when'
              : 'Could not schedule reminder',
        ),
      ),
    );
  }
  return created;
}
