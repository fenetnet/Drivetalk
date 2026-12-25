// Runs the real-mode controller against a REAL Supabase (local docker), to
// check the app's requests and parsing. Skipped unless SUPABASE_LIVE_URL and
// SUPABASE_LIVE_KEY are set, e.g.:
//   SUPABASE_LIVE_URL=http://127.0.0.1:54321 SUPABASE_LIVE_KEY=sb_publishable_… \
//     flutter test test/supabase_live_test.dart
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Locale;

import 'package:drivetalk/app/providers.dart';
import 'package:drivetalk/domain/models.dart';
import 'package:drivetalk/platform/contacts_reader.dart';
import 'package:drivetalk/platform/driving_detector.dart';
import 'package:drivetalk/platform/phone_dialer.dart';
import 'package:drivetalk/platform/voice_service.dart';
import 'package:drivetalk/real/local_store.dart';
import 'package:drivetalk/real/real_controller.dart';
import 'package:drivetalk/real/real_models.dart';
import 'package:drivetalk/real/supabase_backend.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

final url = Platform.environment['SUPABASE_LIVE_URL'];
final key = Platform.environment['SUPABASE_LIVE_KEY'];

class _Dialer extends PhoneDialer {
  final dialed = <String>[];
  @override
  Future<DialResult> call(String number, {bool direct = true}) async {
    dialed.add(number);
    return DialResult.calling;
  }
}

ProviderContainer _phone(_Dialer dialer) => ProviderContainer(
  overrides: [
    realBackendProvider.overrideWithValue(
      SupabaseRealBackend(
        client: SupabaseClient(
          url!,
          key!,
          authOptions: const AuthClientOptions(
            authFlowType: AuthFlowType.implicit,
          ),
        ),
      ),
    ),
    localStoreProvider.overrideWithValue(MemoryLocalStore()),
    phoneLocaleProvider.overrideWithValue(const Locale('he', 'IL')),
    voiceServiceProvider.overrideWithValue(SilentVoiceService()),
    phoneDialerProvider.overrideWithValue(dialer),
    drivingDetectorProvider.overrideWithValue(FakeDrivingDetector()),
    contactsReaderProvider.overrideWithValue(FakeContactsReader()),
    inviteBaseUrlProvider.overrideWithValue('https://invite.example'),
  ],
);

Future<void> settle([int ms = 300]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  test('two phones against a real server', () async {
    final meDialer = _Dialer();
    final me = _phone(meDialer);
    final yoni = _phone(_Dialer());
    final m = me.read(realProvider.notifier);
    final y = yoni.read(realProvider.notifier);
    await settle();

    await m.signIn('נתנאל', Gender.male);
    await y.signIn('יוני', Gender.male, phone: '050-765-4321');
    expect(me.read(realProvider).phase, RealPhase.ready);
    expect(yoni.read(realProvider).myPhone, '0507654321');

    final msg = await m.createInviteMessage();
    expect(y.openInviteText(msg!), isTrue);
    await settle();
    expect(yoni.read(realProvider).invite?.info?.inviterName, 'נתנאל');
    await y.acceptInvite();
    await m.refresh();
    expect(me.read(realProvider).snapshot!.friends.single.name, 'יוני');

    // Quick connect per friend (D-112): through the real server.
    await m.setQuick(me.read(realProvider).snapshot!.friends.single, true);
    expect(me.read(realProvider).lastError, isNull);
    expect(me.read(realProvider).snapshot!.quickMine, hasLength(1));
    await y.refresh();
    expect(y.quickAsk?.name, 'נתנאל');
    await y.setQuick(y.quickAsk!, true);
    expect(
      yoni
          .read(realProvider)
          .snapshot!
          .quickBoth(me.read(realProvider).snapshot!.me.id),
      isTrue,
    );
    await m.setQuick(me.read(realProvider).snapshot!.friends.single, false);
    await y.setQuick(yoni.read(realProvider).snapshot!.friends.single, false);

    await m.startAvailability(AvailabilityMode.driving, 30);
    await y.startAvailability(AvailabilityMode.walking, 30);
    await m.refresh();
    final now = DateTime.now();
    final offer = currentOffer(me.read(realProvider), now)!;
    expect(offer.status, OfferStatus.pending);
    expect(
      freeFriends(me.read(realProvider), now).single.$2.mode,
      AvailabilityMode.walking,
    );

    await m.respond(offer, accept: true);
    expect(waitingOffer(me.read(realProvider), DateTime.now()), isNotNull);
    await y.refresh();
    await y.respond(
      currentOffer(yoni.read(realProvider), DateTime.now())!,
      accept: true,
    );
    // Realtime or the next refresh brings "accepted" to me.
    await m.refresh();
    await settle();
    // Only Yoni shared a number → I dial, at once (no countdown).
    expect(me.read(realProvider).call?.role, CallRole.iCall);
    expect(meDialer.dialed, ['0507654321']);
    m.finishCall();
    await m.afterCall(3);
    expect(me.read(realProvider).lastError, isNull);

    expect(m.diagnostics(), isNot(contains('0507654321')));
    // Circles through the real server.
    final yoniId = me.read(realProvider).snapshot!.friends.single.id;
    expect(
      await m.saveCircle(
        RealCircle(id: '', name: 'קרובים', memberIds: {yoniId}),
      ),
      isTrue,
    );
    // Family / friends / work were made at joining (D-095).
    expect(me.read(realProvider).snapshot!.circles.map((c) => c.name).toSet(), {
      'משפחה',
      'חברים',
      'עבודה',
      'קרובים',
    });
    RealCircle named(String n) =>
        me.read(realProvider).snapshot!.circles.firstWhere((c) => c.name == n);
    final circle = named('קרובים');
    expect(circle.memberIds, {yoniId});
    // Groups aren't "quick" (D-116): quick connect is per person.
    expect(circle.quick, isFalse);
    await m.saveCircle(circle.copyWith(name: 'שכנים', memberIds: {}));
    expect(named('שכנים').memberIds, isEmpty);
    await m.deleteCircle(named('שכנים'));
    expect(me.read(realProvider).snapshot!.circles, hasLength(3));

    // Who sees me: Yoni in "work", work = never → he doesn't see me free.
    final yoniProfile = me.read(realProvider).snapshot!.friends.single;
    await m.setFriendCircles(yoniProfile, {named('עבודה').id});
    await m.setCircleRule(named('עבודה'), ShowRule.never);
    expect(named('עבודה').showModes, isEmpty);
    await m.startAvailability(AvailabilityMode.free, 20);
    await y.refresh();
    expect(freeFriends(yoni.read(realProvider), DateTime.now()), isEmpty);
    await m.setCircleRule(named('עבודה'), ShowRule.always);
    await y.refresh();
    expect(freeFriends(yoni.read(realProvider), DateTime.now()), hasLength(1));
    await m.setOthersRule(const ShowRule({AvailabilityMode.driving}));
    expect(me.read(realProvider).snapshot!.othersModes, {
      AvailabilityMode.driving,
    });
    await m.setOthersRule(ShowRule.always);
    await m.setFriendCircles(yoniProfile, {});

    // Automatic driving: the phone gets a background token.
    expect(await m.enableAutoDriving(), isTrue);
    expect(me.read(realProvider).driving.enabled, isTrue);
    await m.disableAutoDriving();

    await m.stopAvailability();
    final meProfile = yoni.read(realProvider).snapshot!.friends.single;
    await y.block(meProfile);
    await m.refresh();
    expect(me.read(realProvider).snapshot!.friends, isEmpty);
    expect((await y.blockedPeople())!.single.name, 'נתנאל');
    await y.unblock(meProfile);
    await m.refresh();
    expect(me.read(realProvider).snapshot!.friends.single.name, 'יוני');

    // Profile photo: mine → Yoni downloads and shows it.
    final pic = Uint8List.fromList(List.generate(500, (i) => i % 256));
    expect(await m.setPhoto(pic), isNull);
    await y.refresh();
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(
      yoni.read(realProvider).snapshot!.friends.single.toPerson().photo,
      pic,
    );
    expect(await m.setPhoto(null), isNull);

    final yoniP = me.read(realProvider).snapshot!.friends.single;
    // Rating and "hide my status" are read back from the real server.
    await m.setRating(yoniP, 5);
    await m.setHideStatus(true);
    await m.refresh();
    expect(me.read(realProvider).snapshot!.ratingOf(yoniP.id), 5);
    expect(me.read(realProvider).snapshot!.hidden, isTrue);
    await m.setHideStatus(false);

    // Several quiet schedules are saved and read back (D-124).
    await m.setQuietRanges(const [
      QuietRange(23 * 60, 6 * 60, 31),
      QuietRange(60, 9 * 60, 96),
    ]);
    final ranges = me.read(realProvider).snapshot!.status.quietRanges;
    expect(
      [for (final r in ranges) (r.from, r.to, r.days)],
      [(23 * 60, 6 * 60, 31), (60, 9 * 60, 96)],
    );
    await m.setQuietRanges(const []);
    expect(me.read(realProvider).snapshot!.status.quietRanges, isEmpty);

    // Instant updates dropped: reconnecting opens them again. Server 78:
    // the quiet ring on my own channel (it checked that the ring arrives);
    // an older server: the table changes (D-173).
    final live = me.read(realBackendProvider) as SupabaseRealBackend;
    final ring = await me.read(realBackendProvider).schemaVersion() >= 78;
    bool working() => ring
        ? live.realtimeTables['ring'] == true
        : live.realtimeTables['availability'] == true &&
              live.realtimeTables['match_offers'] == true;
    for (var i = 0; i < 100 && !working(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(working(), isTrue, reason: ring ? 'the ring' : 'table changes');
    live.realtimeTables[ring ? 'ring' : 'availability'] = false;
    await live.reconnectLive();
    for (var i = 0; i < 100 && !working(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(working(), isTrue, reason: 'open again after reconnecting');
    expect(
      live.realtimeTables.containsKey('availability'),
      !ring,
      reason: 'the ring replaces the table changes, not on top of them',
    );

    // Server 80 (1.3.3): nothing changed → the server says only "same",
    // and the screen shows exactly what it showed; a change → all of it.
    if (await me.read(realBackendProvider).schemaVersion() >= 80) {
      await m.refresh();
      final before = me.read(realProvider).snapshot!;
      final same = live.unchangedCount;
      await m.refresh();
      expect(live.unchangedCount, same + 1, reason: 'nothing changed');
      final after = me.read(realProvider).snapshot!;
      expect(after.friends.map((f) => f.id), before.friends.map((f) => f.id));
      expect(after.availability.keys, before.availability.keys);
      await m.setQuietRanges(const [QuietRange(60, 120, 127)]);
      expect(
        me.read(realProvider).snapshot!.status.quietRanges,
        hasLength(1),
        reason: 'a change arrives in full',
      );
      await m.setQuietRanges(const []);
    }

    // Delete my account through the real server.
    expect(await m.deleteAccount(), isNull);
    expect(me.read(realProvider).phase, RealPhase.signedOut);
    await y.refresh();
    expect(yoni.read(realProvider).snapshot!.friends, isEmpty);

    me.dispose();
    yoni.dispose();
  }, skip: url == null || key == null ? 'no live server configured' : false);
}
