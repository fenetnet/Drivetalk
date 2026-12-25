import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/theme.dart';
import '../../domain/models.dart';
import '../../l10n/app_localizations.dart';
import '../../real/backend_config.dart';
import '../../real/real_controller.dart';
import '../../real/real_models.dart';
import '../common/labels.dart';
import '../../domain/hebrew_text.dart';

/// "Now" for real-mode screens, refreshed every second.
final realNowProvider = NotifierProvider<RealNow, DateTime>(RealNow.new);

class RealNow extends Notifier<DateTime> {
  @override
  DateTime build() {
    final clock = ref.watch(realNowClockProvider);
    final t = Timer.periodic(
      const Duration(seconds: 1),
      (_) => state = clock(),
    );
    ref.onDispose(t.cancel);
    return clock();
  }
}

/// Simple words for an error code. Never shows technical details.
String realErrorText(AppLocalizations l, String code) => switch (code) {
  'offline' => l.realErrorOfflineAction,
  'anonymous_disabled' => l.realErrorAnonymousDisabled,
  'bad_key' => l.realErrorGeneric('bad_key — המפתח הציבורי לא תקין'),
  'schema_missing' => l.realErrorSchema,
  'invalid_phone' => l.realErrorInvalidPhone,
  'invalid_name' => l.realErrorInvalidName,
  'rate_limited' => l.realErrorRateLimited,
  'too_many_open_invitations' => l.realErrorTooManyInvites,
  'google_failed' => l.realErrorGoogle,
  _ => l.realErrorGeneric(code),
};

String inviteProblemText(AppLocalizations l, String? code) => switch (code) {
  'used' => l.realInviteProblemUsed,
  'expired' => l.realInviteProblemExpired,
  'own' => l.realInviteProblemOwn,
  _ => l.realInviteProblemNotFound,
};

String offerStatusText(AppLocalizations l, OfferStatus s) => switch (s) {
  OfferStatus.pending => l.realOfferPending,
  OfferStatus.accepted => l.realOfferAccepted,
  OfferStatus.declined => l.realOfferDeclined,
  OfferStatus.expired => l.realOfferExpired,
  OfferStatus.cancelled => l.realOfferCancelled,
};

/// Color moods of the full-screen moments (see the approved design).
enum MomentStyle { light, coral, green, dark }

extension MomentColors on MomentStyle {
  Color get background => switch (this) {
    MomentStyle.light => AppColors.cream,
    MomentStyle.coral => AppColors.terracotta,
    MomentStyle.green => AppColors.sageDark,
    MomentStyle.dark => AppColors.driverBg,
  };

  /// Two soft rings behind the picture.
  (Color, Color) get rings => switch (this) {
    MomentStyle.light => (AppColors.blush, AppColors.blushDeep),
    MomentStyle.coral => (const Color(0xFF1866BA), const Color(0xFF1A6FC4)),
    MomentStyle.green => (const Color(0xFF337460), const Color(0xFF397F67)),
    MomentStyle.dark => (const Color(0xFF1B1F2D), const Color(0xFF1F2434)),
  };

  Color get text => this == MomentStyle.light ? AppColors.ink : Colors.white;
  Color get softText => switch (this) {
    // Darker than usual: it's read on the blue circles too.
    MomentStyle.light => const Color(0xFF55525F),
    MomentStyle.dark => const Color(0xFFC9CCDA),
    _ => Colors.white.withValues(alpha: 0.97),
  };
  bool get onColor => this != MomentStyle.light;
}

/// Round avatar with a white rim; [online] adds the green "free" ring + dot.
class RealAvatar extends StatelessWidget {
  const RealAvatar({
    super.key,
    required this.person,
    this.size = 64,
    this.online = false,
    this.rim = Colors.white,
  });
  final Person person;
  final double size;
  final bool online;
  final Color rim;

  @override
  Widget build(BuildContext context) {
    final dot = size * 0.25;
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            width: size,
            height: size,
            alignment: Alignment.center,
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Color(person.avatarColor),
              border: Border.all(color: rim, width: size * 0.05),
              boxShadow: [
                if (online)
                  BoxShadow(color: AppColors.sage, spreadRadius: size * 0.035),
              ],
              image: person.photo == null
                  ? null
                  : DecorationImage(
                      image: MemoryImage(person.photo!),
                      fit: BoxFit.cover,
                    ),
            ),
            child: person.photo != null
                ? null
                : Text(
                    person.initial,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: size * 0.4,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
          ),
          if (online)
            PositionedDirectional(
              bottom: size * 0.02,
              end: size * 0.02,
              child: Container(
                width: dot,
                height: dot,
                decoration: BoxDecoration(
                  color: AppColors.sage,
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: dot * 0.18),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// The big avatar of a moment, inside a white ring with a soft shadow.
class HeroAvatar extends StatelessWidget {
  const HeroAvatar({
    super.key,
    required this.person,
    this.size = 168,
    this.ring = Colors.white,
  });
  final Person person;
  final double size;
  final Color ring;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: ring,
        shape: BoxShape.circle,
        boxShadow: const [
          BoxShadow(
            color: Color(0x470D2A4A),
            blurRadius: 40,
            offset: Offset(0, 20),
          ),
        ],
      ),
      child: RealAvatar(
        person: person,
        size: size - 16,
        rim: Colors.transparent,
      ),
    );
  }
}

/// Main action of a moment: a big pill. On a colored background it is white
/// with the background's color as text; on cream it is coral.
class PrimaryPill extends StatelessWidget {
  const PrimaryPill({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.style = MomentStyle.light,
    this.height = 76,
    this.color,
  });
  final String label;
  final IconData? icon;
  final VoidCallback? onTap;
  final MomentStyle style;
  final double height;

  /// Override (e.g. the driver's green "yes").
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final bg =
        color ??
        switch (style) {
          MomentStyle.light => AppColors.terracotta,
          MomentStyle.dark => AppColors.sage,
          _ => Colors.white,
        };
    final fg = color != null
        ? Colors.white
        : switch (style) {
            MomentStyle.coral => AppColors.coralDeep,
            MomentStyle.green => AppColors.sageDark,
            _ => Colors.white,
          };
    final big = height >= 100;
    final k = MomentScale.of(context);
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: math.max(48, height * k)),
      child: FilledButton(
        style: FilledButton.styleFrom(
          backgroundColor: bg,
          foregroundColor: fg,
          elevation: style.onColor ? 6 : 2,
          shadowColor: const Color(0x550D2A4A),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(height * k / 2.2),
          ),
          textStyle: TextStyle(
            fontFamily: 'Rubik',
            fontSize: (big ? 32 : 24) * (k < 1 ? 0.5 + k / 2 : 1),
            fontWeight: FontWeight.w800,
          ),
        ),
        onPressed: onTap,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (icon != null) ...[
              Icon(icon, size: (big ? 40 : 28) * k),
              const SizedBox(width: 12),
            ],
            // Never "…": a long label gets smaller instead (small phones).
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(label, maxLines: 1),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Secondary action: an outlined pill (on color) or a dark slab (driving).
class SecondaryPill extends StatelessWidget {
  const SecondaryPill({
    super.key,
    required this.label,
    required this.onTap,
    this.style = MomentStyle.light,
    this.height = 60,
  });
  final String label;
  final VoidCallback? onTap;
  final MomentStyle style;
  final double height;

  @override
  Widget build(BuildContext context) {
    final k = MomentScale.of(context);
    final minHeight = math.max(48.0, height * k);
    final text = TextStyle(
      fontFamily: 'Rubik',
      fontSize: (height >= 80 ? 26 : 19) * (k < 1 ? 0.5 + k / 2 : 1),
      fontWeight: FontWeight.w700,
    );
    if (style == MomentStyle.dark) {
      return ConstrainedBox(
        constraints: BoxConstraints(minHeight: minHeight),
        child: FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: AppColors.driverCard,
            foregroundColor: Colors.white,
            textStyle: text,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(28),
            ),
          ),
          onPressed: onTap,
          child: Text(label, textAlign: TextAlign.center),
        ),
      );
    }
    final fg = style.onColor ? Colors.white : AppColors.ink;
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: minHeight),
      child: OutlinedButton(
        style: OutlinedButton.styleFrom(
          foregroundColor: fg,
          textStyle: text,
          side: BorderSide(
            color: style.onColor
                ? Colors.white.withValues(alpha: 0.7)
                : const Color(0xFFD6E4F0),
            width: 2,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(height / 2),
          ),
        ),
        onPressed: onTap,
        child: Text(label, textAlign: TextAlign.center),
      ),
    );
  }
}

/// How much the big buttons of a moment shrink on a short screen (a small
/// phone, or one lying sideways in the car): 1 = as designed.
class MomentScale extends InheritedWidget {
  const MomentScale({super.key, required this.scale, required super.child});
  final double scale;

  static double of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MomentScale>()?.scale ?? 1;

  @override
  bool updateShouldNotify(MomentScale old) => old.scale != scale;
}

/// Kept for screens that still use it (big icon button).
class BigActionButton extends StatelessWidget {
  const BigActionButton({
    super.key,
    required this.label,
    required this.icon,
    required this.onTap,
    this.color = AppColors.sageDark,
    this.dark = false,
    this.height = 84,
  });
  final String label;
  final IconData icon;
  final VoidCallback? onTap;
  final Color color;
  final bool dark;
  final double height;

  @override
  Widget build(BuildContext context) => PrimaryPill(
    label: label,
    icon: icon,
    onTap: onTap,
    color: color,
    height: height,
  );
}

/// A small rounded label on a colored moment ("Yoni · driving · 25 min").
class MomentChip extends StatelessWidget {
  const MomentChip({
    super.key,
    required this.text,
    this.style = MomentStyle.light,
    this.icon,
    this.dot,
  });
  final String text;
  final MomentStyle style;
  final IconData? icon;
  final Color? dot;

  @override
  Widget build(BuildContext context) {
    final fg = switch (style) {
      MomentStyle.dark => const Color(0xFF9CD9BE),
      MomentStyle.light => AppColors.sageDark,
      _ => Colors.white,
    };
    final bg = switch (style) {
      MomentStyle.dark => AppColors.sage.withValues(alpha: 0.16),
      MomentStyle.light => AppColors.mint,
      _ => Colors.white.withValues(alpha: 0.18),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dot != null) ...[
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
            ),
            const SizedBox(width: 8),
          ],
          if (icon != null) ...[
            Icon(icon, size: 16, color: fg),
            const SizedBox(width: 6),
          ],
          Flexible(
            child: Text(
              text,
              style: TextStyle(
                color: fg,
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Full-screen layout for the moments that matter (offer, waiting, call):
/// a colored ground with soft rings, one picture, a line or two, and up to
/// three big buttons at the bottom.
class MomentLayout extends ConsumerWidget {
  const MomentLayout({
    super.key,
    required this.top,
    required this.actions,
    this.style = MomentStyle.light,
    this.footer,
    this.header,
    this.fit = true,
  });

  /// The question itself is always seen whole: on a short screen, or with
  /// very large text, it gets smaller instead of hiding behind the
  /// buttons. False for long texts, which scroll.
  final bool fit;
  final Widget top;
  final List<Widget> actions;
  final MomentStyle style;
  final String? footer;

  /// Optional chip at the very top.
  final Widget? header;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final st = style;
    final listening = ref.watch(realProvider.select((s) => s.listening));
    final (r1, r2) = st.rings;
    return Scaffold(
      backgroundColor: st.background,
      body: Stack(
        children: [
          // Soft decorative rings, centered behind the picture.
          Positioned.fill(
            child: IgnorePointer(
              child: Align(
                alignment: const Alignment(0, -0.38),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Container(
                      width: 430,
                      height: 430,
                      decoration: BoxDecoration(
                        color: r1,
                        shape: BoxShape.circle,
                      ),
                    ),
                    Container(
                      width: 320,
                      height: 320,
                      decoration: BoxDecoration(
                        color: r2,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          SafeArea(
            child: LayoutBuilder(
              builder: (context, box) {
                final sideways =
                    box.maxWidth > box.maxHeight && box.maxHeight < 520;
                final k = sideways
                    ? 0.62
                    : ((box.maxHeight - 60) / 640).clamp(0.62, 1.0);
                final pad = k < 1 ? 14.0 : 20.0;
                final question = LayoutBuilder(
                  builder: (context, room) => Center(
                    child: fit
                        ? FittedBox(
                            fit: BoxFit.scaleDown,
                            child: SizedBox(width: room.maxWidth, child: top),
                          )
                        : SingleChildScrollView(child: top),
                  ),
                );
                final buttons = Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (listening)
                      _Listening(style: st, text: l.driverListening),
                    for (final a in actions) ...[a, SizedBox(height: 14 * k)],
                    if (footer != null)
                      Text(
                        footer!,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: st.softText, fontSize: 13),
                      ),
                  ],
                );
                return MomentScale(
                  scale: k,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(24, pad, 24, pad),
                    child: sideways
                        // Lying sideways (a car mount): who asks on one
                        // side, the buttons on the other.
                        ? Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(
                                child: Column(
                                  children: [
                                    ?header,
                                    Expanded(child: question),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 24),
                              Expanded(
                                child: Center(
                                  child: SingleChildScrollView(child: buttons),
                                ),
                              ),
                            ],
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (header != null) Center(child: header),
                              Expanded(child: question),
                              const SizedBox(height: 8),
                              // Very large text: the buttons scroll, the
                              // question keeps its third of the screen.
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxHeight: box.maxHeight * 0.64,
                                ),
                                child: SingleChildScrollView(child: buttons),
                              ),
                            ],
                          ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// "Listening now": big and clear, from a glance (D-138).
class _Listening extends StatelessWidget {
  const _Listening({required this.style, required this.text});
  final MomentStyle style;
  final String text;

  @override
  Widget build(BuildContext context) {
    final k = MomentScale.of(context);
    final color = style.onColor ? AppColors.terracotta : Colors.white;
    // Big already: with the phone's largest text it must not push "yes" away.
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.2,
      child: Padding(
        padding: EdgeInsets.only(bottom: 14 * k),
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: 18, vertical: 12 * k),
          decoration: BoxDecoration(
            color: style.onColor ? AppColors.sand : AppColors.terracotta,
            borderRadius: BorderRadius.circular(40),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.mic_rounded, size: 34 * k, color: color),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  text,
                  style: TextStyle(
                    color: color,
                    fontSize: k < 1 ? 17 : 21,
                    fontWeight: FontWeight.w700,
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

class MomentText extends StatelessWidget {
  const MomentText(
    this.text, {
    super.key,
    this.size = 26,
    this.style = MomentStyle.light,
    this.soft = false,
  });
  final String text;
  final double size;
  final MomentStyle style;
  final bool soft;

  @override
  Widget build(BuildContext context) {
    final st = style;
    return Text(
      joinHebrewPrefixes(text),
      textAlign: TextAlign.center,
      style: TextStyle(
        color: soft ? st.softText : st.text,
        fontSize: size,
        fontWeight: soft ? FontWeight.w500 : FontWeight.w800,
        height: 1.15,
      ),
    );
  }
}

/// A white rounded card of settings rows with a small title above.
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({super.key, this.title, required this.children});
  final String? title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title != null)
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(8, 8, 8, 8),
              child: Text(
                title!,
                style: const TextStyle(
                  color: AppColors.inkSoft,
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          Material(
            color: Colors.white,
            borderRadius: BorderRadius.circular(22),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (var i = 0; i < children.length; i++) ...[
                  if (i > 0)
                    const Divider(
                      height: 1,
                      indent: 16,
                      endIndent: 16,
                      color: Color(0xFFE1ECF5),
                    ),
                  children[i],
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Download the newest APK in the browser; Android then offers to install
/// it over this version.
Future<void> openAppUpdate() async {
  try {
    await launchUrl(
      Uri.parse(BackendConfig.apkUrl),
      mode: LaunchMode.externalApplication,
    );
  } catch (_) {
    // No browser: nothing else to do.
  }
}

/// My picture: from the gallery or the camera (or remove it). True = saved.
Future<bool> editMyPhoto(
  BuildContext context,
  WidgetRef ref, {
  required bool hasPhoto,
}) async {
  final l = AppLocalizations.of(context);
  final choice = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (sheet) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.photo_library_rounded),
            title: Text(l.photoFromGallery),
            onTap: () => Navigator.pop(sheet, 'gallery'),
          ),
          ListTile(
            leading: const Icon(Icons.photo_camera_rounded),
            title: Text(l.photoFromCamera),
            onTap: () => Navigator.pop(sheet, 'camera'),
          ),
          if (hasPhoto)
            ListTile(
              leading: const Icon(Icons.delete_outline_rounded),
              title: Text(l.photoRemove),
              onTap: () => Navigator.pop(sheet, 'remove'),
            ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
  if (choice == null || !context.mounted) return false; // Dismissed.
  final messenger = ScaffoldMessenger.of(context);
  final c = ref.read(realProvider.notifier);
  Uint8List? bytes;
  if (choice != 'remove') {
    try {
      final file = await ImagePicker().pickImage(
        source: choice == 'camera' ? ImageSource.camera : ImageSource.gallery,
        maxWidth: 512,
        maxHeight: 512,
        imageQuality: 80,
      );
      if (file == null) return false;
      bytes = await file.readAsBytes();
    } catch (_) {
      return false; // Camera/gallery unavailable.
    }
  }
  final error = await c.setPhoto(bytes);
  messenger.showSnackBar(
    SnackBar(
      content: Text(
        error != null
            ? realErrorText(l, error)
            : bytes == null
            ? l.realPhotoRemoved
            : l.realPhotoSaved,
      ),
    ),
  );
  return error == null && bytes != null;
}

/// A friend's status with a small picture: 🚗 driving, ☕ break, 📞 in a call…
class StatusLine extends StatelessWidget {
  const StatusLine({
    super.key,
    required this.icon,
    required this.text,
    required this.color,
    this.bold = false,
    this.size = 14,
    this.center = false,
  });
  final IconData icon;
  final String text;
  final Color color;
  final bool bold;
  final double size;
  final bool center;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: center ? MainAxisSize.min : MainAxisSize.max,
    mainAxisAlignment: center
        ? MainAxisAlignment.center
        : MainAxisAlignment.start,
    children: [
      Icon(icon, size: size + 3, color: color),
      const SizedBox(width: 4),
      Flexible(
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: size,
            color: color,
            fontWeight: bold ? FontWeight.w600 : null,
          ),
        ),
      ),
    ],
  );
}

/// "My number": add, change or remove it (shared only after both say yes).
Future<void> editMyPhone(BuildContext context, WidgetRef ref) async {
  // Read before the dialog: the card that opened it may be gone after.
  final c = ref.read(realProvider.notifier);
  final l = context.l10n;
  final phone = TextEditingController(
    text: ref.read(realProvider).myPhone ?? '',
  );
  final ok = await showDialog<bool>(
    context: context,
    builder: (d) => AlertDialog(
      scrollable: true,
      title: Text(l.realMyNumber),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: phone,
            keyboardType: TextInputType.phone,
            textDirection: TextDirection.ltr,
            decoration: InputDecoration(labelText: l.realPhoneLabel),
          ),
          const SizedBox(height: 8),
          Text(
            l.realPhoneHelp,
            style: const TextStyle(fontSize: 13, color: AppColors.inkSoft),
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
  );
  if (ok ?? false) await c.setMyPhone(phone.text);
}

/// "Send feedback": a short note to the owner (no names or numbers added).
/// [problem]: "report a problem" — the app's technical details go along
/// (D-143), and the dialog says so.
Future<void> openFeedbackDialog(
  BuildContext context,
  WidgetRef ref, {
  bool problem = false,
}) async {
  final l = context.l10n;
  // Read before the dialog: the screen may be gone when it closes.
  final c = ref.read(realProvider.notifier);
  final text = TextEditingController();
  final send = await showDialog<bool>(
    context: context,
    builder: (d) => AlertDialog(
      scrollable: true,
      title: Text(problem ? l.problemTitle : l.feedbackTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: text,
            autofocus: true,
            maxLength: 1000,
            minLines: 3,
            maxLines: 6,
            decoration: InputDecoration(
              hintText: problem ? l.problemHint : l.feedbackHint,
            ),
          ),
          if (problem)
            Text(
              l.problemDetails,
              style: const TextStyle(fontSize: 13, color: AppColors.inkSoft),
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
          child: Text(l.feedbackSend),
        ),
      ],
    ),
  );
  if (send ?? false) {
    await (problem ? c.reportProblem(text.text) : c.sendFeedback(text.text));
  }
  // (Not disposed here: the dialog is still fading out with it.)
}

/// "Keep my account with Google" (Settings, Home card). When that Google
/// account already has a DriveBond account: ask before moving there.
Future<void> connectGoogleFlow(BuildContext context, WidgetRef ref) async {
  final c = ref.read(realProvider.notifier);
  final l = AppLocalizations.of(context);
  final result = await c.connectGoogle();
  if (result != 'taken' || !context.mounted) return;
  final move = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: Text(l.googleTakenTitle),
      content: Text(l.googleTakenBody),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: Text(l.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(l.googleSwitch),
        ),
      ],
    ),
  );
  if (move ?? false) await c.switchToGoogle();
}

/// The "G" button (sign-up, Settings, Home card).
class GoogleButton extends StatelessWidget {
  const GoogleButton({super.key, required this.label, this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 58,
      child: OutlinedButton(
        onPressed: onTap,
        style: OutlinedButton.styleFrom(
          backgroundColor: Colors.white,
          foregroundColor: AppColors.ink,
          side: const BorderSide(color: Color(0xFFDADCE0)),
          shape: const StadiumBorder(),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Text(
              'G',
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w800,
                color: Color(0xFF4285F4),
              ),
            ),
            const SizedBox(width: 12),
            // Small phone, large text: shrink rather than overflow.
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// "Connects at once" gold (D-153, owner).
const instantGold = Color(0xFFF5A524);

/// A friend who'd say yes to me at once (D-153, owner): a gold ring that
/// softly grows and fades, and a small ⚡. [animate] false on the driver
/// screen (nothing moving while driving) and when the phone asks for less
/// motion.
class InstantRing extends StatefulWidget {
  const InstantRing({
    super.key,
    required this.on,
    required this.child,
    this.animate = true,
  });

  final bool on;
  final Widget child;
  final bool animate;

  @override
  State<InstantRing> createState() => _InstantRingState();
}

class _InstantRingState extends State<InstantRing>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  );

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.on) {
      if (_pulse.isAnimating) _pulse.stop();
      return widget.child;
    }
    final moving =
        widget.animate &&
        !(MediaQuery.maybeDisableAnimationsOf(context) ?? false);
    if (moving && !_pulse.isAnimating) {
      _pulse.repeat();
    } else if (!moving && _pulse.isAnimating) {
      _pulse.stop();
    }
    final ring = Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: instantGold, width: 3),
      ),
      child: widget.child,
    );
    return Semantics(
      label: AppLocalizations.of(context).instantFriend,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          if (moving)
            Positioned.fill(
              child: AnimatedBuilder(
                animation: _pulse,
                builder: (_, _) => Transform.scale(
                  scale: 1 + 0.3 * _pulse.value,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: instantGold.withValues(
                          alpha: 0.7 * (1 - _pulse.value),
                        ),
                        width: 3,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ring,
          const PositionedDirectional(bottom: 0, start: 0, child: BoltBadge()),
        ],
      ),
    );
  }
}

/// The small gold ⚡ ("connects at once").
class BoltBadge extends StatelessWidget {
  const BoltBadge({super.key, this.size = 22});
  final double size;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: instantGold,
      shape: BoxShape.circle,
      border: Border.all(color: Colors.white, width: 2),
    ),
    child: Icon(Icons.bolt_rounded, color: Colors.white, size: size * 0.7),
  );
}

/// "How should we address you?" — אתה / את / doesn't matter (owner, 1.2.2).
/// Only for the wording; nothing else depends on it.
class GenderChoice extends StatelessWidget {
  const GenderChoice({super.key, required this.value, required this.onChanged});
  final Gender? value;
  final ValueChanged<Gender> onChanged;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return SegmentedButton<Gender>(
      emptySelectionAllowed: true,
      showSelectedIcon: false,
      segments: [
        ButtonSegment(value: Gender.male, label: Text(l.genderMale)),
        ButtonSegment(value: Gender.female, label: Text(l.genderFemale)),
        ButtonSegment(value: Gender.unspecified, label: Text(l.genderAny)),
      ],
      selected: {?value},
      onSelectionChanged: (v) {
        if (v.isNotEmpty) onChanged(v.first);
      },
    );
  }
}
