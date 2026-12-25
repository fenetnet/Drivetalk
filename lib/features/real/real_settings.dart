import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:share_plus/share_plus.dart';

import '../../domain/models.dart';
import '../../l10n/app_localizations.dart';
import '../../app/app.dart';
import '../../app/theme.dart';
import '../../real/backend_config.dart';
import '../../real/real_controller.dart';
import '../../real/real_models.dart';
import '../common/labels.dart';
import '../common/widgets.dart';
import '../settings/routines_screen.dart';
import 'real_circles.dart';
import 'real_common.dart';
import 'real_quiet.dart';
import 'real_stats.dart';

class RealSettingsScreen extends ConsumerWidget {
  const RealSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final s = ref.watch(realProvider);
    final c = ref.read(realProvider.notifier);
    final me = s.snapshot?.me;
    final apk = ref.watch(apkUrlProvider);

    return Scaffold(
      appBar: AppBar(
        title: Text(
          l.tabSettings,
          style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          SettingsGroup(
            title: l.realGroupAccount,
            children: [
              // One row: my picture, name and number. Tap to change.
              ListTile(
                leading: me == null
                    ? const Icon(Icons.person_rounded)
                    : PersonAvatar(person: me.toPerson(), size: 44),
                title: Text(
                  me?.name ?? '—',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  s.myPhone ?? l.realNotShared,
                  textDirection: TextDirection.ltr,
                  // Under the name, in Hebrew and in English.
                  textAlign: Directionality.of(context) == TextDirection.rtl
                      ? TextAlign.right
                      : TextAlign.left,
                ),
                trailing: const Icon(Icons.edit_rounded),
                onTap: me == null || s.busy
                    ? null
                    : () => _editProfile(context, ref, me.photo != null),
              ),
              if (c.googleAvailable)
                ListTile(
                  leading: const Text(
                    'G',
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF4285F4),
                    ),
                  ),
                  title: Text(l.googleSettingsTitle),
                  subtitle: Text(
                    c.googleEmail == null
                        ? l.googleSettingsOff
                        : l.googleConnected(c.googleEmail!),
                  ),
                  trailing: c.googleEmail == null
                      ? const Icon(Icons.chevron_right_rounded)
                      : const Icon(
                          Icons.check_circle_rounded,
                          color: AppColors.sage,
                        ),
                  onTap: c.googleEmail != null || s.busy
                      ? null
                      : () => connectGoogleFlow(context, ref),
                ),
            ],
          ),
          // Short rows: the name and what's chosen now. What it means is
          // explained where it's changed (owner, 2026-12-24).
          SettingsGroup(
            title: l.settingsDriving,
            children: [
              if (s.driving.supported && s.driving.enabled)
                ListTile(
                  leading: const Icon(Icons.bluetooth_rounded),
                  title: Text(l.realCarTitle),
                  subtitle: Text(
                    s.driving.carName.isEmpty
                        ? l.realCarNone
                        : '${s.driving.carName}\n${l.realCarOffNote}',
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => _pickCar(context, ref),
                ),
              // Free to talk how long after a drive starts (owner,
              // 2026-11-11): right away up to a quarter of an hour.
              ListTile(
                leading: const Icon(Icons.timer_outlined),
                title: Text(l.tripQuietTitle),
                subtitle: Text(
                  tripQuietLabel(l, s.snapshot?.tripQuietMinutes ?? 5),
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                enabled: !s.busy && s.snapshot != null,
                onTap: () async {
                  final v = await showTripQuietPicker(
                    context,
                    s.snapshot?.tripQuietMinutes ?? 5,
                  );
                  if (v != null) await c.setTripQuiet(v);
                },
              ),
              ListTile(
                leading: const Icon(Icons.schedule_rounded),
                title: Text(l.routinesTitle),
                subtitle: Text(l.routinesCount(s.routines.length)),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const RoutinesScreen(),
                  ),
                ),
              ),
              // The switches themselves live on Home (owner): here only
              // "from how many stars" for ⚡ auto-yes.
              ListTile(
                leading: const Icon(Icons.bolt_rounded, color: instantGold),
                title: Text(l.autoYesTitle),
                subtitle: Text(_autoYesStars(l, s.snapshot?.autoYesMin ?? 3)),
                trailing: const Icon(Icons.chevron_right_rounded),
                enabled: !s.busy && s.snapshot != null,
                onTap: () => _pickAutoYesStars(context, ref),
              ),
            ],
          ),
          SettingsGroup(
            title: l.settingsVoiceAlerts,
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.record_voice_over_rounded),
                title: Text(l.settingsVoiceReadout),
                subtitle: Text(l.settingsVoiceReadoutBody),
                value: s.prefs.voice,
                onChanged: (v) => c.setPrefs(s.prefs.copyWith(voice: v)),
              ),
              // "X is on the way" to friends with ⚡ auto-yes for me (D-161).
              SwitchListTile(
                secondary: const Icon(Icons.campaign_rounded),
                title: Text(l.settingsTripNotify),
                subtitle: Text(l.settingsTripNotifyBody),
                value: s.snapshot?.status.tripNotify ?? true,
                onChanged: s.snapshot == null || s.busy
                    ? null
                    : c.setTripNotify,
              ),
              if (s.driving.supported)
                ListTile(
                  leading: const Icon(Icons.bedtime_rounded),
                  title: Text(l.settingsQuietHours),
                  subtitle: Text(quietSummary(context, s.snapshot?.status)),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: s.snapshot == null
                      ? null
                      : () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const QuietHoursScreen(),
                          ),
                        ),
                ),
            ],
          ),
          SettingsGroup(
            title: l.settingsPrivacy,
            children: [
              ListTile(
                leading: const Icon(Icons.visibility_rounded),
                title: Text(l.whoSeesTitle),
                subtitle: Text(l.whoSeesSubtitle),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: s.snapshot == null
                    ? null
                    : () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const RealCirclesScreen(),
                        ),
                      ),
              ),
              // "Friends see when I'm usually on the road" (item 4).
              SwitchListTile(
                secondary: const Icon(Icons.event_repeat_rounded),
                title: Text(l.settingsShareUsual),
                subtitle: Text(
                  s.routines.isEmpty
                      ? l.settingsShareUsualNoRoutine
                      : l.settingsShareUsualHint,
                ),
                value: c.shareUsualTimes,
                onChanged: c.setShareUsualTimes,
              ),
              SwitchListTile(
                secondary: const Icon(Icons.person_off_rounded),
                title: Text(l.settingsAnonymous),
                subtitle: Text(l.settingsAnonymousHint),
                value: s.snapshot?.status.anonymous ?? false,
                onChanged: s.snapshot == null || s.busy ? null : c.setAnonymous,
              ),
              SwitchListTile(
                secondary: const Icon(Icons.phone_disabled_rounded),
                title: Text(l.settingsHideInCall),
                subtitle: Text(l.settingsHideInCallHint),
                value: s.snapshot?.status.hideInCall ?? false,
                onChanged: s.snapshot == null || s.busy
                    ? null
                    : c.setHideInCall,
              ),
              ListTile(
                leading: const Icon(Icons.block_rounded),
                title: Text(l.realBlockedTitle),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  showDragHandle: true,
                  builder: (_) => const _BlockedSheet(),
                ),
              ),
              ListTile(
                leading: const Icon(
                  Icons.verified_user_rounded,
                  color: AppColors.sageDark,
                ),
                title: Text(l.settingsPrivacyInfo),
                subtitle: Text(l.settingsPrivacyBody),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _privacySheet(context, ref),
              ),
            ],
          ),
          SettingsGroup(
            title: l.settingsGeneral,
            children: [
              // Hebrew / English / like the phone (1.2.3).
              ListTile(
                leading: const Icon(Icons.translate_rounded),
                title: Text(l.settingsLanguage),
                subtitle: Text(switch (s.prefs.language) {
                  'he' => l.languageHe,
                  'en' => l.languageEn,
                  _ => l.languagePhone,
                }),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pickLanguage(context, ref),
              ),
              ListTile(
                leading: const Icon(Icons.system_update_rounded),
                title: Text(l.updateCheck),
                subtitle: Text(
                  s.newBuild != null
                      ? l.updateAvailable
                      : '${l.updateCurrent} ${ref.watch(appVersionProvider)}',
                ),
                // The owner's tools are hidden: a long press here asks for
                // the owner's code (users and store reviewers never see it).
                onLongPress: s.admin ? null : () => _askAdminCode(context, ref),
                onTap: () async {
                  // Google Play build: the store page has the update.
                  if (BackendConfig.store) return openAppUpdate();
                  final c = ref.read(realProvider.notifier);
                  await c.checkForUpdate(force: true);
                  if (!context.mounted) return;
                  if (ref.read(realProvider).newBuild != null) {
                    await openAppUpdate();
                  } else {
                    messengerKey.currentState?.showSnackBar(
                      SnackBar(content: Text(l.updateNone)),
                    );
                  }
                },
              ),
              // One row for both (owner): the technical details help either way.
              ListTile(
                leading: const Icon(Icons.rate_review_rounded),
                title: Text(l.feedbackOrProblem),
                subtitle: Text(l.feedbackOrProblemBody),
                onTap: () => openFeedbackDialog(context, ref, problem: true),
              ),
              // The accessibility statement (IS 5568, 1.2.5).
              ListTile(
                leading: const Icon(Icons.accessibility_new_rounded),
                title: Text(l.settingsAccessibility),
                trailing: const Icon(Icons.open_in_new_rounded),
                onTap: () => launchUrl(
                  Uri.parse(BackendConfig.accessibilityUrl),
                  mode: LaunchMode.externalApplication,
                ),
              ),
            ],
          ),
          if (s.admin)
            SettingsGroup(
              title: l.adminTitle,
              children: [
                ListTile(
                  leading: const Icon(Icons.bar_chart_rounded),
                  title: Text(l.statsTitle),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const RealStatsScreen(),
                    ),
                  ),
                ),
                SwitchListTile(
                  secondary: const Icon(Icons.fact_check_rounded),
                  title: Text(l.realTestModeToggle),
                  subtitle: Text(l.realTestModeBody),
                  value: s.prefs.testTab,
                  onChanged: (v) => c.setPrefs(s.prefs.copyWith(testTab: v)),
                ),
                ListTile(
                  leading: const Icon(Icons.download_rounded),
                  title: Text(l.realDownloadLink),
                  subtitle: Text(
                    apk,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textDirection: TextDirection.ltr,
                  ),
                  trailing: IconButton(
                    tooltip: l.realShareApp,
                    icon: const Icon(Icons.share_rounded),
                    onPressed: () async {
                      if (!kIsWeb &&
                          defaultTargetPlatform == TargetPlatform.android) {
                        await SharePlus.instance.share(ShareParams(text: apk));
                      } else {
                        await Clipboard.setData(ClipboardData(text: apk));
                        messengerKey.currentState?.showSnackBar(
                          SnackBar(content: Text(l.realCopied)),
                        );
                      }
                    },
                  ),
                ),
                ListTile(
                  leading: const Icon(
                    Icons.restart_alt_rounded,
                    color: AppColors.danger,
                  ),
                  title: Text(l.realStartOver),
                  onTap: () async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (d) => AlertDialog(
                        scrollable: true,
                        content: Text(l.realStartOverConfirm),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(d, false),
                            child: Text(l.cancel),
                          ),
                          FilledButton(
                            style: FilledButton.styleFrom(
                              backgroundColor: AppColors.danger,
                            ),
                            onPressed: () => Navigator.pop(d, true),
                            child: Text(l.confirm),
                          ),
                        ],
                      ),
                    );
                    if (ok ?? false) await c.signOut();
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.lock_rounded),
                  title: Text(l.adminLock),
                  onTap: c.lockAdmin,
                ),
              ],
            ),
          SettingsGroup(
            children: [
              ListTile(
                leading: const Icon(
                  Icons.delete_forever_rounded,
                  color: AppColors.danger,
                ),
                title: Text(
                  l.realDeleteAccount,
                  style: const TextStyle(color: AppColors.danger),
                ),
                onTap: s.busy ? null : () => _deleteAccount(context, ref),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// The owner's tools, behind the owner's code.
  Future<void> _askAdminCode(BuildContext context, WidgetRef ref) async {
    final l = context.l10n;
    final code = TextEditingController();
    var wrong = false;
    await showDialog<void>(
      context: context,
      builder: (d) => StatefulBuilder(
        builder: (d, setState) {
          Future<void> submit() async {
            final ok = await ref
                .read(realProvider.notifier)
                .unlockAdmin(code.text);
            if (!d.mounted) return;
            if (ok) {
              Navigator.pop(d);
            } else {
              setState(() => wrong = true);
            }
          }

          return AlertDialog(
            scrollable: true,
            title: Text(l.adminTitle),
            content: TextField(
              controller: code,
              autofocus: true,
              obscureText: true,
              keyboardType: TextInputType.number,
              onSubmitted: (_) => submit(),
              decoration: InputDecoration(
                labelText: l.adminCode,
                errorText: wrong ? l.adminWrong : null,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(d),
                child: Text(l.cancel),
              ),
              FilledButton(onPressed: submit, child: Text(l.confirm)),
            ],
          );
        },
      ),
    );
  }

  static String _autoYesStars(AppLocalizations l, int min) => switch (min) {
    >= 5 => l.autoYesStars5,
    4 => l.autoYesStars4,
    _ => l.autoYesStars3,
  };

  /// ⚡ auto-yes: what it does, and from how many stars.
  Future<void> _pickAutoYesStars(BuildContext context, WidgetRef ref) async {
    final l = context.l10n;
    final now = (ref.read(realProvider).snapshot?.autoYesMin ?? 3).clamp(3, 5);
    final picked = await showDialog<int>(
      context: context,
      builder: (d) => AlertDialog(
        scrollable: true,
        icon: const Icon(Icons.bolt_rounded, color: instantGold, size: 32),
        title: Text(l.autoYesTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l.autoYesBody),
            const SizedBox(height: 16),
            Text(
              l.autoYesFrom,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            RadioGroup<int>(
              groupValue: now,
              onChanged: (v) => Navigator.pop(d, v),
              child: Column(
                children: [
                  for (final v in const [3, 4, 5])
                    RadioListTile<int>(
                      contentPadding: EdgeInsets.zero,
                      value: v,
                      title: Text(_autoYesStars(l, v)),
                    ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: Text(l.cancel)),
        ],
      ),
    );
    if (picked != null && picked != now) {
      await ref.read(realProvider.notifier).setAutoYes(min: picked);
    }
  }

  /// Tick the cars (several are fine: some people have two).
  Future<void> _pickCar(BuildContext context, WidgetRef ref) async {
    final l = context.l10n;
    final c = ref.read(realProvider.notifier);
    final found = await c.carCandidates();
    if (!context.mounted) return;
    final driving = ref.read(realProvider).driving;
    final chosen = {...driving.carAddresses};
    // A chosen car that isn't in the list now (Bluetooth off, no
    // permission, unpaired) stays chosen until I untick it myself.
    final names = driving.carName.split(', ');
    final named = names.length == driving.carAddresses.length;
    final devices = [
      ...found,
      for (final (i, a) in driving.carAddresses.indexed)
        if (!found.any((d) => d.$2 == a)) (named ? names[i] : a, a),
    ];
    final picked = await showModalBottomSheet<List<(String, String)>>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, setSheet) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            children: [
              Text(
                l.realCarPick,
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 4),
              Text(l.realCarBody),
              const SizedBox(height: 4),
              Text(l.realCarPickHint),
              const SizedBox(height: 8),
              if (found.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Text(
                    devices.isEmpty
                        ? l.realCarNoDevices
                        : l.realCarBluetoothOff,
                  ),
                ),
              for (final (name, address) in devices)
                CheckboxListTile(
                  secondary: const Icon(Icons.directions_car_rounded),
                  title: Text(name),
                  subtitle: found.any((d) => d.$2 == address)
                      ? null
                      : Text(l.realCarNotHere),
                  value: chosen.contains(address),
                  onChanged: (on) => setSheet(
                    () => on == true
                        ? chosen.add(address)
                        : chosen.remove(address),
                  ),
                ),
              const SizedBox(height: 12),
              if (devices.isEmpty)
                FilledButton(
                  onPressed: () => Navigator.pop(sheet),
                  child: Text(l.close),
                )
              else
                FilledButton(
                  onPressed: () => Navigator.pop(sheet, [
                    for (final (name, address) in devices)
                      if (chosen.contains(address)) (address, name),
                  ]),
                  child: Text(l.realCarSave),
                ),
            ],
          ),
        ),
      ),
    );
    if (picked != null) await c.setCars(picked);
  }

  /// Name / picture / number, from the one profile row.
  Future<void> _editProfile(
    BuildContext context,
    WidgetRef ref,
    bool hasPhoto,
  ) async {
    final l = context.l10n;
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              leading: const Icon(Icons.badge_rounded),
              title: Text(l.realNameTitle),
              onTap: () => Navigator.pop(sheet, 'name'),
            ),
            // "אתה" / "את" / doesn't matter (1.2.2).
            ListTile(
              leading: const Icon(Icons.wc_rounded),
              title: Text(l.genderQuestion),
              onTap: () => Navigator.pop(sheet, 'gender'),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_rounded),
              title: Text(l.realPhotoTitle),
              onTap: () => Navigator.pop(sheet, 'photo'),
            ),
            ListTile(
              leading: const Icon(Icons.phone_rounded),
              title: Text(l.realMyNumber),
              onTap: () => Navigator.pop(sheet, 'phone'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!context.mounted) return;
    switch (choice) {
      case 'name':
        await _editName(context, ref);
      case 'gender':
        await _editGender(context, ref);
      case 'photo':
        await editMyPhoto(context, ref, hasPhoto: hasPhoto);
      case 'phone':
        await editMyPhone(context, ref);
    }
  }

  /// What the server knows (short), and "delete what was synced".
  Future<void> _privacySheet(BuildContext context, WidgetRef ref) async {
    final l = context.l10n;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(l.realPrivacyNote, style: const TextStyle(fontSize: 16)),
              const SizedBox(height: 16),
              OutlinedButton.icon(
                icon: const Icon(Icons.contacts_rounded),
                label: Text(l.realClearContacts),
                onPressed: () {
                  Navigator.pop(sheet);
                  ref.read(realProvider.notifier).clearContacts();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _deleteAccount(BuildContext context, WidgetRef ref) async {
    final l = context.l10n;
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        scrollable: true,
        title: Text(l.realDeleteAccount),
        content: Text(l.realDeleteAccountConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: Text(l.cancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: () => Navigator.pop(d, true),
            child: Text(l.realDeleteAccountGo),
          ),
        ],
      ),
    );
    if (!(ok ?? false) || !context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final error = await ref.read(realProvider.notifier).deleteAccount();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          error == null ? l.realDeleteAccountDone : realErrorText(l, error),
        ),
      ),
    );
  }

  Future<void> _pickLanguage(BuildContext context, WidgetRef ref) async {
    final l = context.l10n;
    final c = ref.read(realProvider.notifier);
    final now = ref.read(realProvider).prefs;
    final picked = await showDialog<String>(
      context: context,
      builder: (d) => SimpleDialog(
        title: Text(l.settingsLanguage),
        children: [
          for (final (code, label) in [
            ('phone', l.languagePhone),
            ('he', l.languageHe),
            ('en', l.languageEn),
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(d, code),
              child: Row(
                children: [
                  Icon(
                    (now.language ?? 'phone') == code
                        ? Icons.radio_button_checked_rounded
                        : Icons.radio_button_off_rounded,
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Text(label, style: const TextStyle(fontSize: 17)),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
    if (picked == null) return;
    c.setPrefs(now.copyWith(language: () => picked == 'phone' ? null : picked));
  }

  Future<void> _editGender(BuildContext context, WidgetRef ref) async {
    final l = context.l10n;
    final c = ref.read(realProvider.notifier);
    final picked = await showDialog<Gender>(
      context: context,
      builder: (d) => AlertDialog(
        scrollable: true,
        title: Text(l.genderQuestion),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GenderChoice(
              value: ref.read(realProvider).snapshot?.me.gender,
              onChanged: (g) => Navigator.pop(d, g),
            ),
            const SizedBox(height: 10),
            Text(l.genderHint),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: Text(l.cancel)),
        ],
      ),
    );
    if (picked != null) await c.setMyGender(picked);
  }

  Future<void> _editName(BuildContext context, WidgetRef ref) async {
    final l = context.l10n;
    final c = ref.read(realProvider.notifier);
    final me = ref.read(realProvider).snapshot!.me;
    final name = TextEditingController(text: me.name);
    final gender = me.gender;
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => StatefulBuilder(
        builder: (d, setState) => AlertDialog(
          scrollable: true,
          title: Text(l.realNameTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: name,
                maxLength: 40,
                decoration: InputDecoration(labelText: l.onbNameLabel),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(d, false),
              child: Text(l.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(d, true),
              child: Text(l.save),
            ),
          ],
        ),
      ),
    );
    if ((ok ?? false) && name.text.trim().isNotEmpty) {
      await c.updateProfile(name.text, gender);
    }
  }
}

class _BlockedSheet extends ConsumerStatefulWidget {
  const _BlockedSheet();

  @override
  ConsumerState<_BlockedSheet> createState() => _BlockedSheetState();
}

class _BlockedSheetState extends ConsumerState<_BlockedSheet> {
  List<RealProfile>? _people;
  var _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!mounted) return;
    final list = await ref.read(realProvider.notifier).blockedPeople();
    if (!mounted) return;
    setState(() {
      _people = list;
      _loaded = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final people = _people;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l.realBlockedTitle,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 4),
            Text(l.realBlockedBody),
            const SizedBox(height: 8),
            if (!_loaded)
              const Center(child: CircularProgressIndicator())
            else if (people == null || people.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 16),
                child: Text(people == null ? l.loadFailed : l.realBlockedEmpty),
              )
            else
              for (final p in people)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: PersonAvatar(person: p.toPerson(), size: 40),
                  title: Text(p.name),
                  trailing: TextButton(
                    onPressed: () async {
                      await ref.read(realProvider.notifier).unblock(p);
                      if (mounted) await _load();
                    },
                    child: Text(l.realUnblock),
                  ),
                ),
          ],
        ),
      ),
    );
  }
}

/// "Right away" / "After 5 min".
String tripQuietLabel(AppLocalizations l, int minutes) =>
    minutes <= 0 ? l.tripQuietNow : l.tripQuietAfter(minutes);

/// A clock-like picker: right away up to 15 minutes, one minute at a time.
Future<int?> showTripQuietPicker(BuildContext context, int current) {
  var value = current.clamp(0, 15).toDouble();
  final l = context.l10n;
  return showDialog<int>(
    context: context,
    builder: (d) => StatefulBuilder(
      builder: (d, set) => AlertDialog(
        scrollable: true,
        title: Text(l.tripQuietTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(l.tripQuietBody),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.timer_outlined, size: 28),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    tripQuietLabel(l, value.round()),
                    style: Theme.of(d).textTheme.headlineSmall,
                  ),
                ),
              ],
            ),
            Slider(
              value: value,
              min: 0,
              max: 15,
              divisions: 15,
              label: tripQuietLabel(l, value.round()),
              semanticFormatterCallback: (v) => tripQuietLabel(l, v.round()),
              onChanged: (v) => set(() => value = v),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: Text(l.cancel)),
          FilledButton(
            onPressed: () => Navigator.pop(d, value.round()),
            child: Text(l.save),
          ),
        ],
      ),
    ),
  );
}
