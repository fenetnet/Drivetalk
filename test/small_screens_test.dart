// Check of 1.3.7: a small phone, a phone lying sideways in the car, large
// text. Who is asking and what is asked is always seen, with both answers.
import 'package:drivetalk/app/app.dart';
import 'package:drivetalk/app/providers.dart';
import 'package:drivetalk/domain/models.dart';
import 'package:drivetalk/features/real/real_root.dart';
import 'package:drivetalk/platform/contacts_reader.dart';
import 'package:drivetalk/platform/driving_detector.dart';
import 'package:drivetalk/platform/phone_dialer.dart';
import 'package:drivetalk/platform/voice_service.dart';
import 'package:drivetalk/real/deep_links.dart';
import 'package:drivetalk/real/local_store.dart';
import 'package:drivetalk/real/memory_backend.dart';
import 'package:drivetalk/real/real_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Dialer extends PhoneDialer {
  @override
  Future<bool> requestDirectCall() async => false;
  @override
  Future<bool> canCallDirectly() async => true;
  @override
  Future<DialResult> call(String number, {bool direct = true}) async =>
      DialResult.calling;
}

class _Phone {
  _Phone({String lang = 'he'}) {
    c = ProviderContainer(
      overrides: [
        phoneLocaleProvider.overrideWithValue(Locale(lang)),
        realBackendProvider.overrideWithValue(me),
        localStoreProvider.overrideWithValue(store),
        realClockProvider.overrideWithValue(server.now),
        voiceServiceProvider.overrideWithValue(SilentVoiceService()),
        incomingLinksProvider.overrideWithValue(const Stream.empty()),
        contactsReaderProvider.overrideWithValue(FakeContactsReader()),
        drivingDetectorProvider.overrideWithValue(driving),
        phoneDialerProvider.overrideWithValue(_Dialer()),
      ],
    );
  }
  static final _now = DateTime(2026, 9, 24, 17, 40);
  final server = MemoryServer(now: () => _now);
  late final me = MemoryRealBackend(server);
  late final friend = MemoryRealBackend(server);
  final driving = FakeDrivingDetector();
  final store = MemoryLocalStore()
    ..values['real.contactsSyncedAt'] = _now.toIso8601String()
    ..values['real.genderAsked.v1'] = 'yes'
    ..values['real.googleCard.v1'] = 'no'
    ..values['real.tripQuietCard.v1'] = 'seen';
  late final ProviderContainer c;
  RealController get ctl => c.read(realProvider.notifier);
  RealState get s => c.read(realProvider);

  Future<void> join() async {
    await me.signIn('נתנאל', Gender.male);
    await me.setMyPhone('0521111111');
    await friend.signIn('מיכל לוי', Gender.female);
    await friend.setMyPhone('0543333333');
    await friend.acceptInvitation((await me.createInvitation()).token);
  }

  Future<void> start() async {
    c.read(realProvider);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await ctl.refresh();
  }
}

Future<void> _settle(WidgetTester t, [int n = 8]) async {
  for (var i = 0; i < n; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

void _size(WidgetTester t, double w, double h, double text) {
  t.view.physicalSize = Size(w * 2, h * 2);
  t.view.devicePixelRatio = 2;
  t.platformDispatcher.textScaleFactorTestValue = text;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
}

Future<void> _open(WidgetTester t, _Phone p, {int tab = 0}) async {
  RealShell.debugInitialTab = tab;
  addTearDown(() => RealShell.debugInitialTab = 0);
  await t.pumpWidget(
    UncontrolledProviderScope(container: p.c, child: const DriveTalkApp()),
  );
  await _settle(t);
}

Future<void> _close(WidgetTester t, _Phone p) async {
  await t.pumpWidget(const SizedBox());
  p.c.dispose();
  await t.pump(const Duration(seconds: 1));
}

/// Really on the screen: inside it and not behind something else.
void _seen(WidgetTester t, Finder f, String what) {
  expect(f.hitTestable(), findsWidgets, reason: '$what is hidden');
  final screen = Offset.zero & (t.view.physicalSize / t.view.devicePixelRatio);
  final r = t.getRect(f.hitTestable().first);
  expect(
    screen.contains(r.topLeft) && screen.contains(r.bottomRight),
    isTrue,
    reason: '$what is cut: $r in $screen',
  );
}

/// Same, but large text may need a scroll to reach it.
Future<void> _reachable(WidgetTester t, Finder f, String what) async {
  await t.ensureVisible(f.first);
  await t.pump(const Duration(milliseconds: 100));
  _seen(t, f, what);
}

void main() {
  for (final (lang, w, h, text) in [
    ('he', 320.0, 568.0, 1.0),
    ('he', 320.0, 568.0, 2.0),
    ('he', 360.0, 640.0, 1.0),
    ('en', 360.0, 640.0, 1.3),
    ('he', 393.0, 851.0, 1.5),
    ('he', 800.0, 360.0, 1.0),
    ('en', 800.0, 360.0, 1.3),
    ('he', 640.0, 360.0, 1.0),
  ]) {
    final size = '$lang ${w.toInt()}x${h.toInt()} text x$text';

    testWidgets('driving: who asks, "yes" and "no" are seen — $size', (
      t,
    ) async {
      _size(t, w, h, text);
      final p = _Phone(lang: lang);
      p.driving
        ..enabled = true
        ..inVehicle = true;
      await t.runAsync(() async {
        await p.join();
        await p.me.setTripQuiet(0);
        p.server.autoStart(await p.me.createDeviceToken());
        await p.start();
      });
      await _open(t, p);
      await t.runAsync(() async {
        await p.friend.setAvailability(AvailabilityMode.free, 40);
        await p.ctl.refresh();
      });
      await _settle(t);
      expect(p.s.listening, isTrue, reason: 'the "listening" line is there');
      _seen(t, find.textContaining('מיכל'), 'the name');
      _seen(t, find.byIcon(Icons.call_rounded), '"yes"');
      final no = find.text(lang == 'he' ? 'לא עכשיו' : 'Not now');
      if (text < 2) {
        _seen(t, no, '"no"');
      } else {
        await _reachable(t, no, '"no"');
      }
      expect(t.takeException(), isNull);
      await _close(t, p);
    });

    testWidgets('question, call and after it: the words are seen — $size', (
      t,
    ) async {
      _size(t, w, h, text);
      final p = _Phone(lang: lang);
      await t.runAsync(() async {
        await p.join();
        await p.start();
        await p.ctl.startAvailability(AvailabilityMode.free, 60);
        await p.friend.setAvailability(AvailabilityMode.free, 40);
        await p.ctl.refresh();
      });
      await _open(t, p);
      _seen(t, find.textContaining('מיכל'), 'the question');
      await t.runAsync(
        () => p.ctl.respond(currentOffer(p.s, p.server.now())!, accept: true),
      );
      await _settle(t);
      _seen(t, find.textContaining('מיכל'), 'waiting for whom');
      await t.runAsync(() async {
        final offer = (await p.friend.fetchSnapshot()).offers.first;
        await p.friend.answerOffer(offer.id, accept: true);
        await p.ctl.refresh();
        await Future<void>.delayed(const Duration(milliseconds: 60));
      });
      await _settle(t);
      _seen(t, find.textContaining('מיכל'), 'who calls');
      await t.runAsync(() async => p.ctl.finishCall());
      await _settle(t);
      _seen(
        t,
        find.textContaining(lang == 'he' ? 'מתי להציע' : 'When should'),
        'the question after the call',
      );
      await _reachable(
        t,
        find.text(lang == 'he' ? 'בעוד שבוע' : 'In a week'),
        'its answers',
      );
      expect(t.takeException(), isNull);
      await _close(t, p);
    });
  }

  group('my cars', () {
    Future<_Phone> openCars(
      WidgetTester t, {
      required List<(String, String)> found,
      required List<(String, String)> chosen,
    }) async {
      _size(t, 400, 860, 1);
      final p = _Phone();
      p.driving
        ..enabled = true
        ..cars = chosen
        ..devices = found;
      await t.runAsync(() async {
        await p.join();
        await p.start();
        await p.ctl.phonePermissions();
      });
      await _open(t, p, tab: 2);
      final row = find.text('הרכבים שלי (בלוטות׳)');
      await t.scrollUntilVisible(row, 200);
      await t.ensureVisible(row);
      await _settle(t, 3);
      await t.tap(row);
      await _settle(t);
      return p;
    }

    testWidgets('Bluetooth off and "save": my car stays', (t) async {
      final p = await openCars(
        t,
        found: const [],
        chosen: const [('AA:BB', 'Toyota')],
      );
      expect(find.text('Toyota'), findsWidgets);
      expect(find.textContaining('כדאי להדליק את הבלוטות׳'), findsOneWidget);
      await t.tap(find.text('שמירה'));
      await _settle(t);
      expect(p.driving.cars, [('AA:BB', 'Toyota')]);
      await _close(t, p);
    });

    testWidgets('one car not in the list now: both stay; unticking removes', (
      t,
    ) async {
      final p = await openCars(
        t,
        found: const [('Toyota', 'AA:BB')],
        chosen: const [('AA:BB', 'Toyota'), ('CC:DD', 'Work car')],
      );
      expect(find.text('לא מחובר לטלפון כרגע'), findsOneWidget);
      await t.tap(find.text('שמירה'));
      await _settle(t);
      expect(p.driving.cars, hasLength(2));
      await _close(t, p);
    });

    testWidgets('nothing chosen, nothing found: only "close"', (t) async {
      final p = await openCars(t, found: const [], chosen: const []);
      expect(find.text('שמירה'), findsNothing);
      await t.tap(find.text('סגירה'));
      await _settle(t);
      expect(p.driving.cars, isEmpty);
      await _close(t, p);
    });
  });

  testWidgets('offline: a list that did not load never says "nobody"', (
    t,
  ) async {
    _size(t, 400, 860, 1);
    final p = _Phone();
    await t.runAsync(() async {
      await p.join();
      await p.start();
      await p.ctl.block(p.s.snapshot!.friends.single);
    });
    p.me.offline = true;
    await _open(t, p, tab: 2);
    await t.scrollUntilVisible(find.text('חסומים'), 200);
    await _settle(t, 3);
    await t.tap(find.text('חסומים'));
    await _settle(t);
    expect(find.text('לא חסמת אף אחד'), findsNothing);
    expect(find.textContaining('לא הצלחנו לטעון'), findsOneWidget);
    await _close(t, p);
  });
}
