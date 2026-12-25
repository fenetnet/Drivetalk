import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/app.dart';
import '../../app/theme.dart';
import '../../real/backend_config.dart';
import '../../real/real_controller.dart';
import '../../real/real_models.dart';
import '../common/labels.dart';
import '../common/widgets.dart';
import '../match/safety_actions.dart';
import 'real_circles.dart';
import 'real_common.dart';
import 'real_quick.dart';

/// "This week I talked with N friends" + an invitation link (1.2.1).
Future<void> shareWeek(BuildContext context, WidgetRef ref, int people) async {
  final l = context.l10n;
  final invite = BackendConfig.store
      ? l.realInviteStore(BackendConfig.playUrl)
      : l.realInviteSimple(
          ref.read(apkUrlProvider),
          BackendConfig.downloadPageUrl,
        );
  final text = '${l.weekShareText(people)}\n\n$invite';
  try {
    await SharePlus.instance.share(
      ShareParams(text: text, subject: l.realInviteShareSubject),
    );
  } catch (_) {}
}

/// Create an invitation and open the phone's share sheet (WhatsApp, SMS…).
/// Falls back to copying when sharing isn't available.
/// Normally just the download link (in the Google Play build it carries an
/// invitation, so the friend is connected after installing). [withCode] adds a personal
/// code, for a friend who isn't saved in my contacts.
Future<void> shareInvite(
  BuildContext context,
  WidgetRef ref, {
  bool withCode = false,
}) async {
  final l = context.l10n;
  final text = withCode
      ? await ref.read(realProvider.notifier).createInviteMessage()
      : BackendConfig.store
      // The store link carries an invitation: after installing, the friend
      // is connected to me by itself (1.3.0). Offline: the plain link.
      ? l.realInviteStore(
          playLinkWithInvite(
            await ref.read(realProvider.notifier).createInviteToken(),
          ),
        )
      : l.realInviteSimple(
          ref.read(apkUrlProvider),
          BackendConfig.downloadPageUrl,
        );
  if (text == null) return;
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    try {
      await SharePlus.instance.share(
        ShareParams(text: text, subject: l.realInviteShareSubject),
      );
      return;
    } catch (_) {
      // Fall through to copying.
    }
  }
  await Clipboard.setData(ClipboardData(text: text));
  messengerKey.currentState?.showSnackBar(
    SnackBar(
      content: Text(l.realInviteCopied),
      behavior: SnackBarBehavior.floating,
    ),
  );
}

/// "I have an invitation code": paste a link, a code or the whole message.
Future<void> openInviteCodeSheet(BuildContext context, WidgetRef ref) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => const _CodeSheet(),
  );
}

class _CodeSheet extends ConsumerStatefulWidget {
  const _CodeSheet();

  @override
  ConsumerState<_CodeSheet> createState() => _CodeSheetState();
}

class _CodeSheetState extends ConsumerState<_CodeSheet> {
  final _text = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _open() {
    final token = parseInviteToken(_text.text);
    if (token == null) {
      setState(() => _error = context.l10n.realCodeInvalid);
      return;
    }
    // Close first: opening the invitation takes over the whole screen.
    Navigator.of(context).pop();
    ref.read(realProvider.notifier).openInvite(token);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        24,
        0,
        24,
        24 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.realHaveCode, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          TextField(
            controller: _text,
            autofocus: true,
            minLines: 1,
            maxLines: 4,
            textDirection: TextDirection.ltr,
            decoration: InputDecoration(
              hintText: l.realCodeHint,
              errorText: _error,
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                tooltip: l.pasteCode,
                icon: const Icon(Icons.content_paste_rounded),
                onPressed: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  if (data?.text != null) _text.text = data!.text!;
                },
              ),
            ),
            onSubmitted: (_) => _open(),
          ),
          const SizedBox(height: 16),
          FilledButton(onPressed: _open, child: Text(l.realOpen)),
        ],
      ),
    );
  }
}

/// My real friends, with who's free right now. Invite / enter a code.
class RealPeopleScreen extends ConsumerWidget {
  const RealPeopleScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final s = ref.watch(realProvider);
    final now = ref.watch(realNowProvider);
    final snap = s.snapshot;
    final friends = snap?.friends ?? const <RealProfile>[];
    bool isAsleep(RealProfile f) => (snap?.inactiveDays[f.id] ?? 0) >= 30;
    final active = [
      for (final f in friends)
        if (!isAsleep(f)) f,
    ];
    final asleep = [
      for (final f in friends)
        if (isAsleep(f)) f,
    ];
    Widget friendCard(RealProfile f) => Card(
      clipBehavior: Clip.antiAlias,
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        leading: RealAvatar(
          person: f.toPerson(),
          size: 48,
          online:
              (snap!.availability[f.id]?.isActiveAt(now) ?? false) &&
              !(snap.availability[f.id]?.inCallAt(now) ?? false),
        ),
        title: Row(
          children: [
            Flexible(
              child: Text(
                f.name,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            switch (snap.availability[f.id]) {
              final a? when a.isActiveAt(now) && a.inCallAt(now) => StatusLine(
                icon: Icons.call_rounded,
                text: l.inCall,
                color: AppColors.coralDeep,
                bold: true,
              ),
              final a? when a.isActiveAt(now) => StatusLine(
                icon: modeIcon(a.mode),
                text: a.auto
                    ? friendModeLabel(l, a.mode, f.gender)
                    : '${friendModeLabel(l, a.mode, f.gender)} · '
                          '${l.timeLeftMinutes(a.minutesLeftAt(now))}',
                color: AppColors.sageDark,
              ),
              _ => Text(switch (snap.inactiveDays[f.id] ?? 0) {
                >= 30 => l.inactiveMonth,
                final d when d >= 7 => l.inactiveDays(d),
                _ => l.realNotFree,
              }),
            },
            RatingStars(rating: snap.ratingOf(f.id)),
            // Their shared regular time (item 4).
            if (snap.usualTimes[f.id]?.firstOrNull case final t?)
              StatusLine(
                icon: Icons.schedule_rounded,
                text: usualLineText(l, t.weekdays, t.startMinute),
                color: AppColors.inkSoft,
              ),
            // My pause after a call (D-113): easy to keep track of.
            if (snap.pauses[f.id] case final p? when p.until.isAfter(now))
              StatusLine(
                icon: Icons.pause_circle_rounded,
                text: l.pauseChip(pauseWhen(l, p.until, now)),
                color: AppColors.inkSoft,
              ),
          ],
        ),
        trailing: const Icon(Icons.more_vert_rounded),
        onTap: () => _friendActions(context, ref, f),
      ),
    );

    return SafeArea(
      child: RefreshIndicator(
        onRefresh: ref.read(realProvider.notifier).refresh,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
          children: [
            Text(
              l.realTabPeople,
              style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 16),
            // One way in: contacts, an invitation, or a code I got.
            FilledButton.icon(
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(56),
              ),
              onPressed: () => _addFriend(context, ref),
              icon: const Icon(Icons.person_add_rounded),
              label: Text(l.addFriend, style: const TextStyle(fontSize: 18)),
            ),
            const SizedBox(height: 16),
            if (friends.isNotEmpty) ...[
              const RealCirclesEntry(),
              const SizedBox(height: 12),
            ],
            if (friends.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Text(
                  l.realNoFriendsBody,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: AppColors.inkSoft),
                ),
              ),
            for (final f in active) friendCard(f),
            // Haven't opened the app for a month: out of the way, not gone.
            if (asleep.isNotEmpty)
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text(l.peopleAsleepTitle(asleep.length)),
                subtitle: Text(l.peopleAsleepBody),
                children: [for (final f in asleep) friendCard(f)],
              ),
            const SizedBox(height: 8),
            Center(
              child: TextButton.icon(
                onPressed: () => _openRemoved(context, ref),
                icon: const Icon(Icons.restore_rounded),
                label: Text(l.removedTitle),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// People I removed, each with "bring back".
  Future<void> _openRemoved(BuildContext context, WidgetRef ref) async {
    final l = context.l10n;
    final c = ref.read(realProvider.notifier);
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: FutureBuilder<List<ContactMatch>?>(
          future: c.removedFriends(),
          builder: (context, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return const Padding(
                padding: EdgeInsets.all(32),
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final people = snap.data ?? const <ContactMatch>[];
            // Null = the list didn't arrive (never "nobody").
            final empty = snap.data == null ? l.loadFailed : l.removedEmpty;
            return SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    l.removedTitle,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    people.isEmpty ? empty : l.removedBody,
                    style: const TextStyle(color: AppColors.inkSoft),
                  ),
                  const SizedBox(height: 8),
                  for (final m in people)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.person_outline_rounded),
                      title: Text(m.name),
                      trailing: FilledButton.tonal(
                        onPressed: () async {
                          Navigator.pop(sheet);
                          await c.restoreFriend(m);
                        },
                        child: Text(l.removedRestore),
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Future<void> _friendActions(
    BuildContext context,
    WidgetRef ref,
    RealProfile f,
  ) async {
    final l = context.l10n;
    final c = ref.read(realProvider.notifier);
    final person = f.toPerson();
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      // Tall enough for everything; scrolls on small screens so "report"
      // at the bottom is always reachable.
      isScrollControlled: true,
      builder: (sheet) => Consumer(
        // They removed or blocked me meanwhile: the card closes (nothing
        // here would work any more).
        builder: (sheet, ref, child) {
          final here = ref.watch(
            realProvider.select((s) => s.snapshot?.friend(f.id) != null),
          );
          if (!here) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              final route = ModalRoute.of(sheet);
              if (sheet.mounted && (route?.isCurrent ?? false)) {
                Navigator.of(sheet).pop();
              }
            });
          }
          return child!;
        },
        child: SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                PersonAvatar(person: person, size: 64),
                const SizedBox(height: 8),
                Text(f.name, style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 8),
                PauseTile(friend: f),
                const Divider(),
                // Saved in place: the card stays open (like the groups).
                RatingPicker(friend: f),
                const Divider(),
                FriendCirclesPicker(friend: f),
                const Divider(),
                ListTile(
                  leading: const Icon(Icons.person_remove_rounded),
                  title: Text(l.unmatch),
                  onTap: () => Navigator.pop(sheet, 'unmatch'),
                ),
                ListTile(
                  leading: const Icon(
                    Icons.block_rounded,
                    color: AppColors.danger,
                  ),
                  title: Text(l.block),
                  onTap: () => Navigator.pop(sheet, 'block'),
                ),
                ListTile(
                  leading: const Icon(Icons.flag_rounded),
                  title: Text(l.report),
                  onTap: () => Navigator.pop(sheet, 'report'),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );
    if (!context.mounted) return;
    switch (action) {
      case 'unmatch':
        final ok = await showDialog<bool>(
          context: context,
          builder: (d) => AlertDialog(
            content: Text(l.personUnmatchConfirm(f.name)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(d, false),
                child: Text(l.cancel),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(d, true),
                child: Text(l.confirm),
              ),
            ],
          ),
        );
        if (ok ?? false) await c.unmatch(f);
      case 'block':
        await confirmBlock(context, ref, person, onBlock: () => c.block(f));
      case 'report':
        await showReportSheet(
          context,
          ref,
          person,
          onReport: (reason, alsoBlock) async {
            await c.report(f, reason);
            if (alsoBlock) await c.block(f);
          },
        );
    }
  }
}

/// "Add a friend": from my contacts, send an invitation, or a code I got.
Future<void> _addFriend(BuildContext context, WidgetRef ref) {
  final l = context.l10n;
  Widget option(
    BuildContext d,
    IconData icon,
    String title,
    String body,
    void Function() go,
  ) => ListTile(
    contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
    leading: CircleAvatar(
      backgroundColor: const Color(0xFFDCEBE3),
      child: Icon(icon, color: AppColors.sageDark),
    ),
    title: Text(
      title,
      style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
    ),
    subtitle: Text(body),
    onTap: () {
      Navigator.pop(d);
      go();
    },
  );
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (d) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l.addFriend, style: Theme.of(d).textTheme.titleLarge),
            const SizedBox(height: 8),
            option(
              d,
              Icons.contacts_rounded,
              l.realContactsButton,
              l.addFriendContactsBody,
              () => openContactPicker(context, ref),
            ),
            option(
              d,
              Icons.share_rounded,
              l.realInviteFriend,
              l.addFriendInviteBody,
              () => shareInvite(context, ref),
            ),
            option(
              d,
              Icons.key_rounded,
              l.realHaveCode,
              l.addFriendCodeBody,
              () => openInviteCodeSheet(context, ref),
            ),
          ],
        ),
      ),
    ),
  );
}

/// 0–5 as small stars (0 = "not offered").
class RatingStars extends StatelessWidget {
  const RatingStars({super.key, required this.rating});
  final int rating;

  @override
  Widget build(BuildContext context) {
    if (rating == 0) {
      return Text(
        context.l10n.ratingNever,
        style: const TextStyle(color: AppColors.inkSoft, fontSize: 13),
      );
    }
    return Semantics(
      label: context.l10n.ratingLabel(rating),
      excludeSemantics: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 1; i <= 5; i++)
            Icon(
              i <= rating ? Icons.star_rounded : Icons.star_outline_rounded,
              size: 16,
              color: i <= rating ? AppColors.terracotta : AppColors.inkSoft,
            ),
        ],
      ),
    );
  }
}

/// "How much do I want to talk with them?" 0 (never offer) – 5 (first).
/// Only I see it.
class RatingPicker extends ConsumerStatefulWidget {
  const RatingPicker({super.key, required this.friend, this.onDone});
  final RealProfile friend;
  final VoidCallback? onDone;

  @override
  ConsumerState<RatingPicker> createState() => _RatingPickerState();
}

class _RatingPickerState extends ConsumerState<RatingPicker> {
  /// One save at a time (a quick second tap waits for the first).
  var _saving = false;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final friend = widget.friend;
    final current = ref.watch(realProvider).snapshot?.ratingOf(friend.id) ?? 3;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l.ratingTitle,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            alignment: WrapAlignment.center,
            children: [
              for (var r = 0; r <= 5; r++)
                ChoiceChip(
                  label: Text('$r'),
                  selected: r == current,
                  onSelected: _saving
                      ? null
                      : (_) async {
                          if (r == current) return;
                          final c = ref.read(realProvider.notifier);
                          setState(() => _saving = true);
                          try {
                            await c.setRating(friend, r);
                          } finally {
                            if (mounted) setState(() => _saving = false);
                          }
                          if (mounted) widget.onDone?.call();
                        },
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            l.ratingHelp,
            textAlign: TextAlign.center,
            style: const TextStyle(color: AppColors.inkSoft, fontSize: 13),
          ),
        ],
      ),
    );
  }
}

/// Search my contacts, then pick who to add. Nobody is added otherwise,
/// and nobody is told who wasn't picked.
Future<void> openContactPicker(BuildContext context, WidgetRef ref) async {
  final c = ref.read(realProvider.notifier);
  await c.syncContacts();
  if (!context.mounted || c.contactMatches.isEmpty) return;
  c.markMatchesSeen();
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => const _ContactPickerSheet(),
  );
}

class _ContactPickerSheet extends ConsumerWidget {
  const _ContactPickerSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    ref.watch(realProvider);
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.8,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l.contactsPickTitle,
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 6),
              Text(
                l.contactsPickBody,
                style: const TextStyle(color: AppColors.inkSoft),
              ),
              const SizedBox(height: 12),
              const Flexible(child: ContactPickList()),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () => Navigator.pop(context),
                child: Text(l.done),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// My contacts who use DriveTalk, each with "Add".
class ContactPickList extends ConsumerWidget {
  const ContactPickList({super.key, this.scrolls = true});

  /// False inside a page that scrolls itself (one scroll, not two).
  final bool scrolls;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final busy = ref.watch(realProvider.select((s) => s.busy));
    final c = ref.read(realProvider.notifier);
    final matches = c.contactMatches;
    return ListView(
      shrinkWrap: true,
      physics: scrolls ? null : const NeverScrollableScrollPhysics(),
      children: [
        for (final m in matches)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.person_rounded),
            title: Text(m.name),
            trailing: FilledButton.tonal(
              onPressed: busy ? null : () => c.addContacts([m]),
              child: Text(l.contactsAdd),
            ),
          ),
      ],
    );
  }
}

/// Which of my groups this friend is in (that decides when they see me
/// free). Each tap saves.
class FriendCirclesPicker extends ConsumerWidget {
  const FriendCirclesPicker({super.key, required this.friend});
  final RealProfile friend;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final s = ref.watch(realProvider);
    final circles = s.snapshot?.circles ?? const <RealCircle>[];
    if (circles.isEmpty) return const SizedBox.shrink();
    final inIds = {
      for (final c in circles)
        if (c.memberIds.contains(friend.id)) c.id,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l.friendCirclesTitle,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          Text(
            l.friendCirclesBody,
            style: const TextStyle(color: AppColors.inkSoft, fontSize: 13),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final c in circles)
                FilterChip(
                  label: Text(c.name),
                  selected: inIds.contains(c.id),
                  onSelected: s.busy
                      ? null
                      : (on) => ref
                            .read(realProvider.notifier)
                            .setFriendCircles(
                              friend,
                              on
                                  ? {...inIds, c.id}
                                  : ({...inIds}..remove(c.id)),
                            ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
