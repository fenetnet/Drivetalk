// Design preview of the real mode with made-up friends — for screenshots
// only (never shipped as the app's entry point):
//   flutter build web -t lib/debug/real_preview.dart
//   open …/#home | #offer | #waiting | #connected | #driving | #drivingOffer
//        | #people | #settings | #test | #onboarding | #feedback
//        | #first-photo | #first-contacts | #first-result | #first-routine
//        | #first-permissions | #first-magic | #new-home | #new-free
//        | #lonely | #week (1.2.1) | #first-few | #usual (1.3.0)
//        | #onboarding-name | #gender (1.2.2)

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/app.dart';
import '../app/providers.dart';
import '../domain/models.dart';
import '../features/real/real_root.dart';
import '../features/real/real_stats.dart';
import '../platform/contacts_reader.dart';
import '../platform/driving_detector.dart';
import '../platform/phone_dialer.dart';
import '../platform/google_auth.dart';
import '../platform/voice_service.dart';
import '../real/deep_links.dart';
import '../real/local_store.dart';
import '../real/memory_backend.dart';
import '../real/real_controller.dart';
import '../real/real_models.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final screen = Uri.base.fragment.isEmpty ? 'home' : Uri.base.fragment;
  final server = MemoryServer();
  final me = MemoryRealBackend(server);
  final store = MemoryLocalStore()
    ..values['real.contactsSyncedAt'] = DateTime.now().toIso8601String()
    ..values['real.widgetTip.v1'] = 'seen';

  final friends = <String, MemoryRealBackend>{};
  Future<MemoryRealBackend> friend(String name, Gender g, String phone) async {
    final b = MemoryRealBackend(server);
    await b.signIn(name, g);
    await b.setMyPhone(phone);
    friends[b.userId!] = b;
    return b;
  }

  // A new person, step by step (D-156 tour): signed in, friends who use
  // the app are in their contacts but not connected yet.
  final newcomer = screen.startsWith('first-') || screen.startsWith('new-');
  final contacts = FakeContactsReader()..asked = true;
  if (newcomer) {
    await me.signIn('נתנאל', Gender.male);
    await me.setMyPhone('0521111111');
    final found = [
      await friend('יוני', Gender.male, '0532222222'),
      await friend('מיכל', Gender.female, '0543333333'),
      await friend('דנה', Gender.female, '0504444444'),
    ];
    contacts.numbers = screen == 'first-few'
        // Only one friend from the contacts: "invite more" (1.3.0).
        ? ['0532222222']
        : ['0532222222', '0543333333', '0504444444'];
    if (screen.startsWith('new-')) {
      for (final f in found) {
        final inv = await me.createInvitation();
        await f.acceptInvitation(inv.token);
      }
      if (screen == 'new-free') {
        await found[1].setAvailability(AvailabilityMode.driving, 25);
      }
    } else {
      store.values['real.firstRun.v1'] = screen == 'first-few'
          ? 'result'
          : screen.substring('first-'.length);
    }
    store.values['real.whatsNew.v1'] = '170';
    store.values['real.googleCard.v1'] = 'no';
    // Joined with this version: ⚡ auto-yes waits for the first talk.
    store.values['real.autoYesLock.v1'] = 'locked';
  } else if (screen == 'onboarding-name') {
    RealOnboarding.debugSkipIntro = true;
  } else if (screen != 'onboarding') {
    await me.signIn('נתנאל', Gender.male);
    await me.setMyPhone('0521111111');
    final yoni = await friend('יוני', Gender.male, '0532222222');
    final mom = await friend('מיכל', Gender.female, '0543333333');
    final dana = await friend('דנה', Gender.female, '0504444444');
    // Friends who aren't free right now (made-up names).
    final omer = await friend('עומר', Gender.male, '0525555555');
    final shira = await friend('שירה', Gender.female, '0536666666');
    for (final f in [yoni, mom, dana, omer, shira]) {
      final inv = await me.createInvitation();
      await f.acceptInvitation(inv.token);
    }
    await me.setRating(mom.userId!, 5);
    await me.setRating(yoni.userId!, 4);
    await me.setRating(dana.userId!, 4);
    await me.setRating(omer.userId!, 3);
    await me.setRating(shira.userId!, 2);
    await me.saveCircle(
      RealCircle(id: '', name: 'משפחה', memberIds: {mom.userId!}),
    );
    await me.saveCircle(
      RealCircle(id: '', name: 'חברים מהצבא', memberIds: {yoni.userId!}),
    );
    // Talks behind me (D-159): the first one, or five — and the party.
    if (screen == 'party' || screen == 'party5' || screen == 'week') {
      final n = screen == 'party' ? 1 : 5;
      for (var i = 0; i < n; i++) {
        final f = [yoni, mom, dana, omer, shira][i];
        await f.setAvailability(AvailabilityMode.free, 30);
        await me.setAvailability(AvailabilityMode.free, 30);
        await me.nudgeOffers();
        final o = (await me.fetchSnapshot()).offers.firstWhere(
          (o) => o.status == OfferStatus.pending,
        );
        await me.answerOffer(o.id, accept: true);
        await f.answerOffer(o.id, accept: true);
        await me.afterCall(o.id, days: 0, talked: true);
        await f.afterCall(o.id, days: 0, talked: true);
        await me.clearAvailability();
        await f.clearAvailability();
      }
      store.values['real.milestone.v1'] = screen == 'week'
          ? '5'
          : n == 1
          ? '0'
          : '1';
    }
    // 1.2.1: after a lonely trip ("invite").
    if (const ['lonely', 'week', 'driving'].contains(screen)) {
      store.values['real.whatsNew.v1'] = '170';
      store.values['real.googleCard.v1'] = 'no';
    }
    if (screen == 'gender') {
      // Joined before the question: neutral, not asked yet.
      await me.updateProfile('נתנאל', Gender.unspecified);
      store.values['real.whatsNew.v1'] = '170';
      store.values['real.googleCard.v1'] = 'no';
    }
    if (screen == 'lonely') {
      store.values['real.lonelyDrive.v1'] = DateTime.now()
          .subtract(const Duration(minutes: 20))
          .toIso8601String();
    }
    if (screen == 'usual') {
      // Nobody free now; two friends share their regular times (item 4).
      server.usualTimes[mom.userId!] = const [
        UsualTime(
          weekdays: {1, 2, 3, 4, 5, 6, 7},
          startMinute: 17 * 60 + 30,
          minutes: 30,
          mode: AvailabilityMode.driving,
        ),
      ];
      server.usualTimes[yoni.userId!] = const [
        UsualTime(
          weekdays: {7, 1, 2, 3, 4},
          startMinute: 7 * 60 + 30,
          minutes: 40,
          mode: AvailabilityMode.driving,
        ),
      ];
      store.values['real.whatsNew.v1'] = '170';
      store.values['real.googleCard.v1'] = 'no';
    }
    if (screen != 'driving' && screen != 'usual') {
      // Home: three faces fit the card (driving, break, in a call).
      if (screen != 'home') {
        await mom.setAvailability(AvailabilityMode.walking, 40);
      }
      await dana.setAvailability(AvailabilityMode.breakTime, 15);
      // Free, but on the phone right now.
      await shira.setAvailability(AvailabilityMode.free, 30);
      server.phoneCall(shira.userId!, true);
    }
    switch (screen) {
      case 'offer' || 'waiting' || 'connected' || 'feedback':
        await yoni.setAvailability(AvailabilityMode.driving, 25);
        await me.setAvailability(AvailabilityMode.free, 30);
      case 'drivingOffer':
        await yoni.setAvailability(AvailabilityMode.walking, 25);
        await me.setAvailability(AvailabilityMode.driving, 60);
      case 'driving':
        await me.setAvailability(AvailabilityMode.driving, 60);
      case 'usual':
        break;
      default:
        await yoni.setAvailability(AvailabilityMode.driving, 25);
    }
    RealShell.debugInitialTab = switch (screen) {
      'people' => 1,
      'test' => 2,
      'settings' => 3,
      _ => 0,
    };
  }

  final container = ProviderContainer(
    overrides: [
      realBackendProvider.overrideWithValue(me),
      localStoreProvider.overrideWithValue(store),
      voiceServiceProvider.overrideWithValue(
        SilentVoiceService()..prepared = 1,
      ),
      // Calls allowed, as on a set-up phone (no warning line in pictures).
      phoneDialerProvider.overrideWithValue(_ReadyDialer()),
      drivingDetectorProvider.overrideWithValue(
        FakeDrivingDetector()
          ..enabled = true
          ..cars = const [('AA:BB', 'Toyota')],
      ),
      contactsReaderProvider.overrideWithValue(contacts),
      // The Google button as on a phone.
      googleAuthProvider.overrideWithValue(FakeGoogleAuth()),
      incomingLinksProvider.overrideWithValue(const Stream.empty()),
      appVersionProvider.overrideWithValue('preview'),
    ],
  );
  container.read(realProvider);
  await Future<void>.delayed(const Duration(milliseconds: 50));
  final c = container.read(realProvider.notifier);
  await c.refresh();
  if (screen == 'first-result' || screen == 'first-few') {
    await c.firstRunFindPeople();
  }
  if (screen == 'week') {
    // The "when again?" questions of those talks: already answered.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    for (var i = 0; i < 6; i++) {
      c.skipFeedback();
    }
  }
  final now = DateTime.now();
  final offer = currentOffer(container.read(realProvider), now);
  if (screen == 'waiting' && offer != null) {
    await c.respond(offer, accept: true);
  }
  if ((screen == 'connected' || screen == 'feedback') && offer != null) {
    await c.respond(offer, accept: true);
    final otherId = offer.userA == me.userId ? offer.userB : offer.userA;
    await friends[otherId]!.answerOffer(offer.id, accept: true);
    await c.refresh();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    if (screen == 'feedback') c.finishCall();
  }

  // The owner's numbers (1.2.0): this phone is the owner's.
  if (screen == 'stats') server.owners.add(me.userId!);

  runApp(
    UncontrolledProviderScope(
      container: container,
      child: const DriveTalkApp(),
    ),
  );
  if (screen == 'stats') {
    await Future<void>.delayed(const Duration(milliseconds: 800));
    navigatorKey.currentState?.push(
      MaterialPageRoute<void>(builder: (_) => const RealStatsScreen()),
    );
  }
}

class _ReadyDialer extends PhoneDialer {
  @override
  Future<DialResult> call(String number, {bool direct = true}) async =>
      DialResult.unsupported;

  @override
  Future<bool> canCallDirectly() async => true;
}
