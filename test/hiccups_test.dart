// What goes wrong around a call between two people: a phone with the wrong
// time, no network in the middle, a busy server, both tapping at once
// (found by the check of 2026-12-24, D-185).
import 'package:drivetalk/domain/models.dart';
import 'package:drivetalk/platform/driving_detector.dart' show LaunchAction;
import 'package:drivetalk/real/memory_backend.dart';
import 'package:drivetalk/real/real_backend.dart';
import 'package:drivetalk/real/real_controller.dart';
import 'package:drivetalk/real/real_models.dart';
import 'package:drivetalk/real/routine_suggest.dart';
import 'package:drivetalk/real/server_clock.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'real_flow_test.dart' show Phone, pump;

/// A phone whose server can also be too busy to answer.
class _BusyBackend extends MemoryRealBackend {
  _BusyBackend(super.server, {super.phoneClock});
  bool busy = false;

  @override
  Future<RealSnapshot> fetchSnapshot({bool nudge = false}) async {
    if (busy) throw const RealBackendException('server');
    return super.fetchSnapshot(nudge: nudge);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DateTime now;
  late MemoryServer server;
  final phones = <Phone>[];
  DateTime clock() => now;

  setUp(() {
    now = DateTime(2026, 10, 2, 8);
    server = MemoryServer(now: clock);
  });
  tearDown(() {
    for (final p in phones) {
      p.dispose();
    }
    phones.clear();
  });

  Future<Phone> phone(
    String name,
    String number, {
    Duration skew = Duration.zero,
  }) async {
    DateTime mine() => now.add(skew);
    final p = Phone(
      server,
      mine,
      sameBackend: _BusyBackend(server, phoneClock: mine),
    );
    phones.add(p);
    await p.boot();
    await p.c.signIn(name, Gender.male, phone: number);
    return p;
  }

  void friends(Phone a, Phone b) =>
      server.connect(a.backend.userId!, b.backend.userId!);

  RealProfile of(Phone me, Phone other) =>
      me.s.snapshot!.friend(other.backend.userId!)!;

  Future<void> tap(Phone a, Phone b) async {
    expect(await a.c.tapFriend(of(a, b)), isTrue);
    await pump(5);
  }

  group('phone clock wrong', () {
    for (final (label, skew) in const [
      ('6 minutes ahead', Duration(minutes: 6)),
      ('6 minutes behind', Duration(minutes: -6)),
      ('an hour behind (summer time)', Duration(hours: -1)),
      ('an hour ahead (summer time)', Duration(hours: 1)),
    ]) {
      test('$label: I tapped, he said yes: my phone dials', () async {
        final a = await phone('א', '0521111111', skew: skew);
        final b = await phone('ב', '0532222222');
        friends(a, b);
        await b.c.startAvailability(AvailabilityMode.free, 60);
        await a.c.refresh();
        await a.c.tapFriend(of(a, b));
        await b.c.refresh();
        await b.c.respond(currentOffer(b.s, now)!, accept: true);
        await pump(20);
        expect(b.s.callStage, CallStage.waitingForTheirCall);
        await a.c.refresh();
        await pump(20);
        expect(a.dialer.dialed, [
          '0532222222',
        ], reason: 'stage: ${a.s.callStage}');
      });
    }

    test('an hour ahead: "I have time" shows me as free', () async {
      final a = await phone('א', '0521111111', skew: const Duration(hours: 1));
      await a.c.startAvailability(AvailabilityMode.free, 30);
      await pump(20);
      final read = a.container.read(realNowClockProvider);
      expect(myActiveAvailability(a.s, read()), isNotNull);
      // The background service goes by the phone's own clock.
      expect(a.driving.availableUntil, now.add(const Duration(minutes: 90)));
    });

    test('one minute ahead: his question still shows on my phone', () async {
      final a = await phone('א', '0521111111');
      final b = await phone(
        'ב',
        '0532222222',
        skew: const Duration(minutes: 1),
      );
      friends(a, b);
      await b.c.startAvailability(AvailabilityMode.free, 60);
      await a.c.refresh();
      await tap(a, b);
      await b.c.refresh();
      expect(
        currentOffer(b.s, b.container.read(realNowClockProvider)()),
        isNotNull,
      );
    });
  });

  test('turning off "friends see my usual times" without network: the switch '
      'shows what friends really see', () async {
    final a = await phone('א', '0521111111');
    final b = await phone('ב', '0532222222');
    friends(a, b);
    await a.c.saveRoutines([
      Routine(
        id: '1',
        weekdays: {7, 1, 2, 3, 4},
        minuteOfDay: 450,
        durationMinutes: 30,
        mode: AvailabilityMode.driving,
      ),
    ]);
    await a.c.setShareUsualTimes(true);
    a.backend.offline = true;
    await a.c.setShareUsualTimes(false);
    expect(a.c.shareUsualTimes, isTrue, reason: 'friends still see them');
    expect(a.s.notice?.kind, RealNoticeKind.error);
    a.backend.offline = false;
    await a.c.setShareUsualTimes(false);
    expect(a.c.shareUsualTimes, isFalse);
    await b.c.refresh();
    expect(b.s.snapshot!.usualTimes, isEmpty);
  });

  test('"available to" chosen without network: Home keeps showing what the '
      'server knows', () async {
    final a = await phone('א', '0521111111');
    await a.c.refresh();
    final before = a.c.audience.ids;
    final family = a.s.snapshot!.circles.first;
    a.backend.offline = true;
    await a.c.setAudienceChoice([family.id]);
    expect(a.c.audience.ids, before);
    expect(a.s.notice?.kind, RealNoticeKind.error);
    a.backend.offline = false;
    await a.c.setAudienceChoice([family.id]);
    expect(a.c.audience.ids, [family.id]);
  });

  test('cancel in a tunnel, then he says yes: he is not left waiting for a '
      'call that never comes', () async {
    final a = await phone('א', '0521111111');
    final b = await phone('ב', '0532222222');
    friends(a, b);
    await b.c.startAvailability(AvailabilityMode.free, 60);
    await a.c.refresh();
    await tap(a, b);
    final w = waitingOffer(a.s, now)!;
    a.backend.offline = true;
    await a.c.cancelWaiting(w);
    now = now.add(const Duration(seconds: 8));
    await b.c.refresh();
    await b.c.respond(currentOffer(b.s, now)!, accept: true);
    await pump(20);
    expect(b.s.callStage, CallStage.waitingForTheirCall);
    now = now.add(const Duration(seconds: 5));
    a.backend.offline = false;
    await a.c.refresh();
    await pump(20);
    now = now.add(const Duration(seconds: 30));
    await a.c.refresh();
    await b.c.refresh();
    await pump(20);
    expect(a.dialer.dialed, isEmpty, reason: 'my last word was "cancel"');
    expect(b.s.callStage, isNot(CallStage.waitingForTheirCall));
  });

  test('cancel in a tunnel, he did not answer yet: it reaches him as soon as '
      'there is network', () async {
    final a = await phone('א', '0521111111');
    final b = await phone('ב', '0532222222');
    friends(a, b);
    await b.c.startAvailability(AvailabilityMode.free, 60);
    await a.c.refresh();
    await tap(a, b);
    a.backend.offline = true;
    await a.c.cancelWaiting(waitingOffer(a.s, now)!);
    expect(a.s.notice?.kind, RealNoticeKind.error);
    a.backend.offline = false;
    await a.c.refresh();
    await pump(20);
    expect(waitingOffer(a.s, now), isNull);
    await b.c.refresh();
    expect(currentOffer(b.s, now), isNull);
  });

  test('two calls in one drive, the second one with MY yes last: '
      '"when again?" is still asked for the first', () async {
    final a = await phone('א', '0521111111');
    final b = await phone('ב', '0532222222');
    final c = await phone('ג', '0543333333');
    friends(a, b);
    friends(a, c);
    await b.c.startAvailability(AvailabilityMode.free, 60);
    await a.c.refresh();
    await tap(a, b);
    await b.c.refresh();
    await b.c.respond(currentOffer(b.s, now)!, accept: true);
    await a.c.refresh();
    await pump(20);
    expect(a.s.callStage, CallStage.dialed);
    a.c.finishCall(); // the call is over; "how was it?" left for later
    await pump(5);
    expect(a.s.callStage, CallStage.feedback);
    b.c.finishCall();
    now = now.add(const Duration(minutes: 7));
    // C taps me; I say yes (mine is the last yes).
    await c.c.startAvailability(AvailabilityMode.free, 60);
    await c.c.refresh();
    await a.c.refresh();
    await pump(5);
    if (currentOffer(a.s, now) == null) await tap(c, a);
    await c.c.refresh();
    if (currentOffer(c.s, now) case final o?) {
      await c.c.respond(o, accept: true);
    }
    await a.c.refresh();
    await a.c.respond(currentOffer(a.s, now)!, accept: true);
    await pump(20);
    expect(a.s.call!.other.name, 'ג');
    a.c.finishCall();
    await pump(5);
    await a.c.afterCall(3);
    expect(a.s.callStage, CallStage.feedback, reason: 'the first call too');
    expect(a.s.call?.other.name, 'ב');
  });

  test('server busy: the old "free" never starts the watcher again', () async {
    final a = await phone('א', '0521111111');
    await a.c.enableAutoDriving();
    await a.c.startAvailability(AvailabilityMode.free, 30);
    await pump(20);
    final started = a.driving.startAvailableCalls;
    // The car disconnected; the server was told, then it got busy.
    server.availability.remove(a.backend.userId);
    (a.backend as _BusyBackend).busy = true;
    a.driving.carDisconnected();
    await pump(5);
    a.c.debugLifecycle(AppLifecycleState.resumed);
    await pump(20);
    expect(a.driving.startAvailableCalls, started);
  });

  test('both tap each other at the same moment: connected', () async {
    final a = await phone('א', '0521111111');
    final b = await phone('ב', '0532222222');
    friends(a, b);
    await a.c.startAvailability(AvailabilityMode.free, 60);
    await b.c.startAvailability(AvailabilityMode.free, 60);
    // Clear the app's own question between them.
    for (final o in server.offers.values.toList()) {
      server.offers.remove(o.toReal().id);
    }
    await a.c.refresh();
    await b.c.refresh();
    for (final o in server.offers.values.toList()) {
      server.offers.remove(o.toReal().id);
    }
    await a.c.askFriend(of(a, b));
    // B's phone doesn't know yet; B taps A.
    await b.c.askFriend(of(b, a));
    await pump(20);
    expect(b.s.notice?.kind, isNot(RealNoticeKind.askFailed));
    await a.c.refresh();
    await pump(20);
    expect(
      [...a.dialer.dialed, ...b.dialer.dialed],
      hasLength(1),
      reason: 'both tapped: one phone dials',
    );
  });

  test('the caller closed the call: my "X is calling you" screen ends and '
      'the next question shows (D-142)', () async {
    final a = await phone('א', '0521111111');
    final x = await phone('X', '0532222222');
    final c = await phone('ג', '0543333333');
    friends(a, x);
    friends(a, c);
    await a.c.startAvailability(AvailabilityMode.free, 60);
    await x.c.refresh();
    await x.c.tapFriend(of(x, a));
    await a.c.refresh();
    await a.c.respond(currentOffer(a.s, now)!, accept: true);
    await x.c.refresh();
    await pump(20);
    expect(x.s.callStage, CallStage.dialed);
    expect(a.s.callStage, CallStage.waitingForTheirCall);
    // No answer / no reception: X closes it: "we didn't talk".
    now = now.add(const Duration(seconds: 40));
    x.c.finishCall();
    await pump(5);
    await x.c.afterCall(0, talked: false);
    // Another friend sees me free and taps me.
    now = now.add(const Duration(minutes: 1));
    await c.c.refresh();
    await c.c.startAvailability(AvailabilityMode.free, 60);
    await a.c.refresh();
    // (The app itself may already have asked us; otherwise C taps.)
    if (!server.offers.values.any((o) => o.status == OfferStatus.pending)) {
      expect(await c.c.askFriend(of(c, a)), isTrue, reason: 'server: can ask');
    }
    await a.c.refresh();
    await pump(5);
    final open = a.s.snapshot!.offers
        .where(
          (o) => o.status == OfferStatus.pending && now.isBefore(o.expiresAt),
        )
        .length;
    expect(open, 1, reason: 'the question reached my phone');
    expect(
      currentOffer(a.s, now),
      isNotNull,
      reason: 'my app: ${a.s.callStage}, open questions I got: $open',
    );
  });

  test('answered "Talk" on a notification while an old call screen is still '
      'open: the call is not lost', () async {
    final a = await phone('א', ''); // no number: A dials
    final x = await phone('X', '0532222222');
    final c = await phone('ג', '0543333333');
    friends(a, x);
    friends(a, c);
    await a.c.startAvailability(AvailabilityMode.free, 60);
    await x.c.refresh();
    await x.c.tapFriend(of(x, a));
    await a.c.refresh();
    await a.c.respond(currentOffer(a.s, now)!, accept: true);
    await x.c.refresh();
    await pump(20);
    a.dialer.dialed.clear();
    final stage = a.s.callStage;
    x.c.finishCall();
    await pump(5);
    now = now.add(const Duration(minutes: 7));
    await c.c.refresh();
    await c.c.tapFriend(of(c, a));
    final o = server.offers.values.last.toReal();
    a.driving.tapNotification(LaunchAction(o.id, accept: true));
    await pump(50);
    final after = server.offers[o.id]!.toReal();
    expect(after.status, OfferStatus.accepted);
    expect(
      a.s.call?.offerId,
      o.id,
      reason:
          'was $stage; now ${a.s.callStage}, caller is me: '
          '${after.caller == a.backend.userId}, dialed ${a.dialer.dialed}',
    );
  });

  test('blocked / removed / deleted between question and yes: nobody dials, '
      'nobody is stuck', () async {
    for (final how in ['block', 'delete']) {
      final a = await phone(
        'א$how',
        how == 'block' ? '0521111111' : '0521111113',
      );
      final b = await phone(
        'ב$how',
        how == 'block' ? '0532222222' : '0532222224',
      );
      friends(a, b);
      await b.c.startAvailability(AvailabilityMode.free, 60);
      await a.c.refresh();
      await a.c.tapFriend(of(a, b));
      await b.c.refresh();
      final q = currentOffer(b.s, now)!;
      if (how == 'block') {
        await a.backend.block(b.backend.userId!);
      } else {
        await a.backend.deleteAccount();
      }
      await b.c.respond(q, accept: true);
      await pump(30);
      expect(b.dialer.dialed, isEmpty, reason: how);
      expect(a.dialer.dialed, isEmpty, reason: how);
      expect(b.s.callStage, CallStage.none, reason: how);
    }
  });

  test('200 friends, long and emoji names', () async {
    final a = await phone('א', '0521111111');
    for (var i = 0; i < 200; i++) {
      final id = 'f${i.toString().padLeft(4, '0')}';
      server.profiles[id] = RealProfile(
        id: id,
        name: i.isEven ? '👨‍👩‍👧‍👦 ${'שם' * 18}' : '🚗' * 20,
      );
      server.connect(a.backend.userId!, id);
      server.availability[id] = RealAvailability(
        userId: id,
        mode: AvailabilityMode.free,
        startedAt: now,
        expiresAt: now.add(const Duration(hours: 1)),
      );
    }
    await a.c.refresh();
    expect(a.s.snapshot!.friends, hasLength(200));
    expect(freeFriends(a.s, now), hasLength(200));
    for (final f in a.s.snapshot!.friends) {
      expect(f.toPerson().initial, isNotEmpty);
    }
  });

  test('always free around 23:50 on Sundays: not suggested for 00:00 of '
      'that same Sunday (a day early)', () {
    // 4, 11, 18 October 2026 are Sundays.
    final r = suggestRoutine(
      log: [
        for (final d in [4, 11, 18])
          (DateTime(2026, 10, d, 23, 50), AvailabilityMode.free),
      ],
      routines: const [],
      dismissed: const {},
      now: DateTime(2026, 10, 20, 12),
    )!;
    expect((
      r.weekday,
      r.minuteOfDay,
    ), anyOf((DateTime.monday, 0), (DateTime.sunday, 23 * 60 + 30)));
  });

  test(
    'a usual time on the day the clock changes: by the clock on the wall',
    () {
      // Israel: 2027-03-26 at 02:00. (Elsewhere this day is an ordinary one.)
      final u = UsualTime(
        weekdays: {DateTime.friday},
        startMinute: 17 * 60,
        minutes: 30,
        mode: AvailabilityMode.driving,
      );
      final next = u.nextAfter(DateTime(2027, 3, 26, 1))!;
      expect((next.day, next.hour, next.minute), (26, 17, 0));
    },
  );

  group("the server's clock", () {
    test('learned from the answers; small differences are ignored', () async {
      final phone = DateTime.utc(2026, 12, 24, 10);
      Future<Duration> offset(
        String? date, {
        String path = '/rest/v1/rpc/app_refresh',
      }) async {
        final clock = ServerClock();
        final client = ServerTimeClient(
          clock,
          now: () => phone,
          inner: MockClient(
            (_) async => http.Response('', 200, headers: {'date': ?date}),
          ),
        );
        await client.get(Uri.parse('https://x.example$path'));
        return clock.offset;
      }

      expect(
        await offset('Thu, 24 Dec 2026 09:54:00 GMT'),
        const Duration(minutes: -6, milliseconds: 500),
      );
      expect(await offset('Thu, 24 Dec 2026 10:00:03 GMT'), Duration.zero);
      expect(await offset(null), Duration.zero);
      expect(await offset('nonsense'), Duration.zero);
      expect(
        await offset('Thu, 24 Dec 2026 09:54:00 GMT', path: '/storage/v1/x'),
        Duration.zero,
      );
    });

    test('an answer that took too long teaches nothing', () {
      final t = DateTime.utc(2026, 12, 24, 10);
      final clock = ServerClock()
        ..heard(t, t, t.add(const Duration(seconds: 25)));
      expect(clock.offset, Duration.zero);
      clock.heard(
        t.add(const Duration(minutes: 3)),
        t,
        t.add(const Duration(seconds: 2)),
      );
      expect(clock.offset.inSeconds, 179);
      // The phone's clock was put right.
      clock.heard(t, t, t);
      expect(clock.offset, Duration.zero);
    });
  });
}
