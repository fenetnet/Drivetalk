import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../domain/models.dart';
import 'backend_config.dart';
import 'real_backend.dart';
import 'real_models.dart';
import 'server_clock.dart';

/// The real backend: Supabase (Postgres + Row Level Security + Realtime).
///
/// The app holds only the public URL and anon/publishable key. Everything a
/// user may read or change is enforced by the database (see
/// supabase/migrations), not by this code.
/// The push server function's name as deployed in Supabase (D-119; the
/// dashboard named it, source: supabase/functions/smooth-responder).
const kPushFunction = 'smooth-responder';

class SupabaseRealBackend implements RealBackend {
  /// [client] is for tests against a real server (several users per process).
  SupabaseRealBackend({SupabaseClient? client})
    : _client = client,
      _injected = client != null;

  SupabaseClient? _client;
  final bool _injected;
  final _channels = <String, RealtimeChannel>{};

  /// Realtime per table: subscribed or not (a failing table never breaks the
  /// others). For the test tab / diagnostics.
  @override
  final realtimeTables = <String, bool>{};
  final _clock = ServerClock();

  @override
  Duration get clockOffset => _clock.offset;

  /// Now, by the server's clock.
  DateTime _serverNow() => DateTime.now().add(_clock.offset);
  final _changes = StreamController<void>.broadcast();
  final _live = StreamController<LiveStatus>.broadcast();

  @override
  bool get isConfigured => _injected || BackendConfig.isConfigured;

  SupabaseClient get _c {
    final c = _client;
    if (c == null) throw const RealBackendException('not_configured');
    return c;
  }

  @override
  String? get userId => _client?.auth.currentUser?.id;

  @override
  Future<void> start() async {
    if (!isConfigured) return;
    if (_client == null) {
      await _guard(() async {
        await Supabase.initialize(
          url: BackendConfig.supabaseUrl,
          publishableKey: BackendConfig.supabaseAnonKey,
          debug: false,
          httpClient: ServerTimeClient(_clock),
        );
      });
      _client = Supabase.instance.client;
    }
    if (userId != null) _subscribe();
  }

  @override
  Future<RealProfile> signIn(String name, Gender gender) => _guard(() async {
    if (_c.auth.currentUser == null) {
      await _c.auth.signInAnonymously();
    }
    final p = await updateProfile(name, gender);
    _subscribe();
    return p;
  }).whenComplete(_kickPush);

  @override
  Future<RealProfile> updateProfile(String name, Gender gender) =>
      _guard(() async {
        final row = await _c.rpc(
          'ensure_profile',
          params: {'p_name': name.trim(), 'p_gender': genderToKey(gender)},
        );
        return _profile(Map<String, dynamic>.from(row as Map));
      });

  @override
  Future<void> signOut() async {
    await _unsubscribe();
    _forgetLastAnswer();
    try {
      await _client?.auth.signOut();
    } catch (_) {
      // Signing out locally is enough.
    }
  }

  @override
  String? get googleEmail {
    final u = _client?.auth.currentUser;
    for (final i in u?.identities ?? const <UserIdentity>[]) {
      if (i.provider == 'google') {
        return (i.identityData?['email'] as String?) ?? u?.email;
      }
    }
    return null;
  }

  @override
  Future<String> linkGoogle(String idToken) => _guard(() async {
    try {
      await _c.auth.linkIdentityWithIdToken(
        provider: OAuthProvider.google,
        idToken: idToken,
      );
      return 'linked';
    } on AuthException catch (e) {
      final m = '${e.code} ${e.message}'.toLowerCase();
      if (m.contains('identity_already_exists') ||
          m.contains('already linked') ||
          m.contains('already exists')) {
        return 'taken';
      }
      rethrow;
    }
  });

  @override
  Future<bool> signInWithGoogle(String idToken) => _guard(() async {
    await _unsubscribe();
    await _c.auth.signInWithIdToken(
      provider: OAuthProvider.google,
      idToken: idToken,
    );
    _subscribe();
    final me = userId;
    if (me == null) return false;
    final row = await _c
        .from('profiles')
        .select('id')
        .eq('id', me)
        .maybeSingle();
    return row != null;
  }).whenComplete(_kickPush);

  @override
  Future<void> setAutoYes({bool? on, int? min}) =>
      _guard(() => _c.rpc('set_auto_yes', params: {'p_on': on, 'p_min': min}));

  @override
  Future<void> setTripQuiet(int minutes) =>
      _guard(() => _c.rpc('set_trip_quiet', params: {'p_minutes': minutes}));

  @override
  String? slowest;

  /// All of a refresh's requests at once; remembers the slowest (shown in
  /// the test info, to tell a slow server from a slow phone).
  Future<List<T>> _timed<T>(List<String> names, List<Future<T>> all) async {
    final watch = Stopwatch()..start();
    final took = List<int>.filled(all.length, 0);
    final results = await Future.wait([
      for (var k = 0; k < all.length; k++)
        all[k].whenComplete(() => took[k] = watch.elapsedMilliseconds),
    ]);
    var worst = 0;
    for (var k = 1; k < took.length; k++) {
      if (took[k] > took[worst]) worst = k;
    }
    slowest = took.isEmpty
        ? null
        : '${worst < names.length ? names[worst] : '#$worst'} ${took[worst]}ms';
    return results;
  }

  /// Server 78 and newer: everything in one request (owner, D-173). Off
  /// for a while when it fails; the separate requests are the fallback.
  DateTime? _oneAnswerOffUntil;

  Future<List<List<Map<String, dynamic>>>> _fetchParts(
    String me,
    String since,
    bool nudge,
  ) async {
    final off = _oneAnswerOffUntil;
    if (off == null || DateTime.now().isAfter(off)) {
      try {
        return await _fetchOne(nudge);
      } on PostgrestException catch (e) {
        // The server is struggling: never answer that with 17 more
        // requests from every phone. (No network isn't caught here at all.)
        if (isServerBusy(e)) rethrow;
        // An older server keeps the separate requests for 30 minutes;
        // anything else tries the one request again next time.
        if (isOlderServer(e)) {
          _oneAnswerOffUntil = DateTime.now().add(const Duration(minutes: 30));
        }
      }
    }
    if (nudge) await _nudgeQuietly();
    return _fetchMany(me, since);
  }

  /// The server answered that it can't right now (no free connection, out of
  /// memory, a time limit, restarting) — not that something is wrong with
  /// the question.
  @visibleForTesting
  static bool isServerBusy(PostgrestException e) {
    final c = e.code ?? '';
    return c.startsWith('PGRST00') ||
        c.startsWith('53') || // no resources / connections
        c.startsWith('57') || // cancelled, shutting down
        c.startsWith('08') || // connection
        (c.length == 3 && (c.startsWith('5') || c == '429'));
  }

  /// Server 80 (1.3.3): "did anything change?" — the fingerprint of the
  /// last full answer, for this account only. Off for 30 minutes on an
  /// older server (then app_snapshot as in 1.3.2).
  String? _lastHash;
  String? _lastHashUser;
  List<List<Map<String, dynamic>>>? _lastParts;

  /// Which question the server knows: app_refresh (85), then
  /// app_snapshot_if_changed (80), then app_snapshot (78). A missing one is
  /// asked again after 30 minutes.
  final _missingUntil = <String, DateTime>{};

  /// How many refreshes the server answered "nothing changed" (tests,
  /// diagnostics).
  var unchangedCount = 0;

  Future<List<List<Map<String, dynamic>>>> _fetchOne(bool nudge) async {
    final watch = Stopwatch()..start();
    final me = userId;
    var nudged = !nudge;
    for (final fn in const ['app_refresh', 'app_snapshot_if_changed']) {
      final off = _missingUntil[fn];
      if (off != null && DateTime.now().isBefore(off)) continue;
      final known = me != null && _lastHashUser == me && _lastParts != null
          ? _lastHash
          : null;
      if (fn != 'app_refresh' && !nudged) {
        nudged = true;
        await _nudgeQuietly();
      }
      try {
        final m = Map<String, dynamic>.from(
          await _c.rpc(
            fn,
            params: {
              'p_hash': known,
              if (fn == 'app_refresh') 'p_nudge': nudge,
            },
          ) as Map,
        );
        final cached = _lastParts;
        if (m['same'] == true && known != null && cached != null) {
          unchangedCount++;
          slowest = '$fn same ${watch.elapsedMilliseconds}ms';
          return cached;
        }
        final parts = oneAnswerParts(m);
        _lastHash = m['hash'] as String?;
        _lastHashUser = me;
        _lastParts = parts;
        slowest = '$fn ${watch.elapsedMilliseconds}ms';
        return parts;
      } on PostgrestException catch (e) {
        if (!isOlderServer(e)) rethrow;
        _missingUntil[fn] = DateTime.now().add(const Duration(minutes: 30));
      }
    }
    if (!nudged) await _nudgeQuietly();
    final m = Map<String, dynamic>.from(await _c.rpc('app_snapshot') as Map);
    slowest = 'app_snapshot ${watch.elapsedMilliseconds}ms';
    return oneAnswerParts(m);
  }

  /// (An older server: a separate request.) The data comes either way.
  Future<void> _nudgeQuietly() async {
    try {
      await _c.rpc('nudge_offers');
    } on PostgrestException {
      // The next refresh asks again.
    }
  }

  /// A different account (sign out, new login): never its old answer.
  void _forgetLastAnswer() {
    _lastHash = null;
    _lastHashUser = null;
    _lastParts = null;
  }

  /// The one answer, in the order of the separate requests (tests).
  @visibleForTesting
  static List<List<Map<String, dynamic>>> oneAnswerParts(
    Map<String, dynamic> m,
  ) {
    List<Map<String, dynamic>> list(String k) => [
      for (final x in m[k] as List? ?? const [])
        Map<String, dynamic>.from(x as Map),
    ];
    List<Map<String, dynamic>> one(String k) => [
      if (m[k] is Map) Map<String, dynamic>.from(m[k] as Map),
    ];
    return [
      list('profiles'),
      list('availability'),
      list('offers'),
      list('talks'),
      list('intents'),
      list('circles'),
      list('ratings'),
      list('activity'),
      list('hide'),
      list('others'),
      [
        for (final x in m['askable'] as List? ?? const []) {'id': '$x'},
      ],
      one('status'),
      list('quick'),
      list('pauses'),
      list('mine'),
      one('auto_yes'),
      list('usual'),
      [
        {'n': m['old_talks'] ?? 0},
      ],
    ];
  }

  Future<List<List<Map<String, dynamic>>>> _fetchMany(String me, String since) {
    return _timed(
      const [
        'profiles',
        'availability',
        'offers',
        'talks',
        'intents',
        'circles',
        'ratings',
        'friends_activity',
        'my_profile',
        'others_visibility',
        'askable_friends',
        'my_status',
        'quick_status',
        'my_pauses',
        'my_availability_details',
        'auto_yes_status',
        'friends_usual_times',
      ],
      [
        _c
            .from('profiles')
            .select('id, display_name, gender, photo_version')
            .then<List<Map<String, dynamic>>>(
              (r) => r,
              // Older server (before photos).
              onError: _ifOlder(
                () => _c.from('profiles').select('id, display_name, gender'),
              ),
            ),
        _c
            .from('availability')
            // Friends' start time and group aren't sent (D-118); mine come
            // from my_availability_details below.
            .select(
              'user_id, mode, expires_at, source, '
              'call_until, phone_until, missed_at, quiet_until',
            )
            .then<List<Map<String, dynamic>>>(
              (r) => r,
              // Older server (before D-104).
              onError: _ifOlder(
                () => _c
                    .from('availability')
                    .select(
                      'user_id, mode, started_at, expires_at, circle_id, source, '
                      'call_until, phone_until',
                    ),
              ),
            ),
        _c
            .from('match_offers')
            .select()
            .gt('updated_at', since)
            .order('updated_at', ascending: false)
            .limit(50),
        // Talk history: only real talks (someone said "we talked").
        _c
            .from('match_offers')
            .select('user_a, user_b, updated_at')
            .eq('status', 'accepted')
            .eq('talked', true)
            .order('updated_at', ascending: false)
            .limit(300)
            .then<List<Map<String, dynamic>>>(
              (r) => r,
              // Older server (no "talked" yet): both said yes.
              onError: _ifOlder(
                () => _c
                    .from('match_offers')
                    .select('user_a, user_b, updated_at')
                    .eq('status', 'accepted')
                    .order('updated_at', ascending: false)
                    .limit(300),
              ),
            ),
        // "I'd like to talk" (mine only); optional on an older server.
        _c
            .from('talk_intents')
            .select('to_user, expires_at')
            .then<List<Map<String, dynamic>>>(
              (r) => r,
              onError: _ifOlder(() => <Map<String, dynamic>>[]),
            ),
        // Circles are optional: an older server without them still works.
        _c
            .from('circles')
            .select('id, name, quick, show_modes, circle_members(member)')
            .then<List<Map<String, dynamic>>>(
              (r) => r,
              onError: _ifOlder(() => <Map<String, dynamic>>[]),
            ),
        // My ratings (optional on an older server).
        _c
            .from('friend_ratings')
            .select('friend, rating')
            .then<List<Map<String, dynamic>>>(
              (r) => r,
              onError: _ifOlder(() => <Map<String, dynamic>>[]),
            ),
        // Friends' days since last seen (optional on an older server).
        _c
            .rpc('friends_activity')
            .then<List<Map<String, dynamic>>>(
              (r) => [for (final x in r as List) Map<String, dynamic>.from(x)],
              onError: _ifOlder(() => <Map<String, dynamic>>[]),
            ),
        // Do I hide my status? (optional on an older server)
        _c
            .from('profiles')
            .select('hide_status')
            .eq('id', me)
            .then<List<Map<String, dynamic>>>(
              (r) => r,
              onError: _ifOlder(() => <Map<String, dynamic>>[]),
            ),
        // "Everyone else": who sees that I'm free (mine only).
        _c
            .from('others_visibility')
            .select('show_modes')
            .then<List<Map<String, dynamic>>>(
              (r) => r,
              onError: _ifOlder(() => <Map<String, dynamic>>[]),
            ),
        // Free friends I can really ask (optional on an older server).
        _c
            .rpc('askable_friends')
            .then<List<Map<String, dynamic>>>(
              (r) => [
                for (final x in r as List) {'id': '$x'},
              ],
              onError: _ifOlder(
                () => [
                  {'old': true},
                ],
              ),
            ),
        // My private settings and counts (optional on an older server).
        _c
            .rpc('my_status')
            .then<List<Map<String, dynamic>>>(
              (r) => [Map<String, dynamic>.from(r as Map)],
              onError: _ifOlder(() => <Map<String, dynamic>>[]),
            ),
        // Quick connect per friend (optional on an older server).
        _c
            .rpc('quick_status')
            .then<List<Map<String, dynamic>>>(
              (r) => [for (final x in r as List) Map<String, dynamic>.from(x)],
              onError: _ifOlder(() => <Map<String, dynamic>>[]),
            ),
        // My pauses after calls (optional on an older server).
        _c
            .rpc('my_pauses')
            .then<List<Map<String, dynamic>>>(
              (r) => [for (final x in r as List) Map<String, dynamic>.from(x)],
              onError: _ifOlder(() => <Map<String, dynamic>>[]),
            ),
        // When my own free time started and for which group (D-118).
        _c
            .rpc('my_availability_details')
            .then<List<Map<String, dynamic>>>(
              (r) => [for (final x in r as List) Map<String, dynamic>.from(x)],
              // Older server: friends' rows still carry them.
              onError: _ifOlder(
                () => _c
                    .from('availability')
                    .select('started_at, circle_id')
                    .eq('user_id', me),
              ),
            ),
        // "Yes automatically while driving" (optional on an older server).
        _c
            .rpc('auto_yes_status')
            .then<List<Map<String, dynamic>>>(
              (r) => [Map<String, dynamic>.from(r as Map)],
              onError: _ifOlder(() => <Map<String, dynamic>>[]),
            ),
        // Friends' usual times (server 76; optional on an older server).
        _c
            .rpc('friends_usual_times')
            .then<List<Map<String, dynamic>>>(
              (r) => [for (final x in r as List) Map<String, dynamic>.from(x)],
              onError: _ifOlder(() => <Map<String, dynamic>>[]),
            ),
      ],
    );
  }

  @override
  Future<RealSnapshot> fetchSnapshot({bool nudge = false}) => _guard(() async {
    final me = userId;
    if (me == null) throw const RealBackendException('not_authenticated');
    final since = _serverNow()
        .toUtc()
        .subtract(const Duration(hours: 12))
        .toIso8601String();
    final results = await _fetchParts(me, since, nudge);
    final autoYes = results[15].firstOrNull;
    final profiles = [
      for (final r in results[0]) _profile(Map<String, dynamic>.from(r)),
    ];
    final mine = profiles.where((p) => p.id == me).firstOrNull;
    if (mine == null) throw const RealBackendException('no_profile');
    final mineExtra = results[14].firstOrNull;
    final myStart = mineExtra?['started_at'];
    final myCircle = mineExtra?['circle_id'] as String?;
    return RealSnapshot(
      me: mine,
      friends: [
        for (final p in profiles)
          if (p.id != me) p,
      ]..sort((a, b) => a.name.compareTo(b.name)),
      availability: {
        for (final r in results[1])
          r['user_id'] as String: RealAvailability(
            userId: r['user_id'] as String,
            mode: modeFromKey(r['mode'] as String?),
            // Friends' start isn't sent (D-118): their end stands in.
            startedAt: _time(
              (r['user_id'] == me ? myStart : null) ??
                  r['started_at'] ??
                  r['expires_at'],
            ),
            expiresAt: _time(r['expires_at']),
            circleId: r['user_id'] == me ? myCircle : null,
            auto: r['source'] == 'auto',
            busyUntil: _later(
              _maybeTime(r['call_until']),
              _maybeTime(r['phone_until']),
            ),
            phoneUntil: _maybeTime(r['phone_until']),
            missedAt: _maybeTime(r['missed_at']),
            quietUntil: _maybeTime(r['quiet_until']),
          ),
      },
      offers: [for (final r in results[2]) _offer(r)],
      lastTalk: _lastTalk(results[3], me),
      // (Only in the one answer, from server 86.)
      oldTalks: results.length > 17
          ? (results[17].firstOrNull?['n'] as num? ?? 0).toInt()
          : 0,
      talks: [
        for (final r in results[3])
          (
            (r['user_a'] == me ? r['user_b'] : r['user_a']) as String,
            _time(r['updated_at']),
          ),
      ],
      intents: {
        for (final r in results[4])
          if (r['expires_at'] == null ||
              _time(r['expires_at']).isAfter(_serverNow()))
            r['to_user'] as String: TalkIntent(
              friendId: r['to_user'] as String,
              until: r['expires_at'] == null ? null : _time(r['expires_at']),
            ),
      },
      circles: [
        for (final r in results[5])
          RealCircle(
            id: r['id'] as String,
            name: r['name'] as String,
            quick: r['quick'] == true,
            showModes: modesFromKeys(r['show_modes']),
            memberIds: {
              for (final m in (r['circle_members'] as List? ?? const []))
                (m as Map)['member'] as String,
            },
          ),
      ]..sort((a, b) => a.name.compareTo(b.name)),
      ratings: {
        for (final r in results[6])
          r['friend'] as String: (r['rating'] as num).toInt(),
      },
      inactiveDays: {
        for (final r in results[7])
          r['user_id'] as String: (r['days'] as num).toInt(),
      },
      hidden: results[8].firstOrNull?['hide_status'] == true,
      othersModes: modesFromKeys(results[9].firstOrNull?['show_modes']),
      status: _myStatus(results[11].firstOrNull),
      quickMine: {
        for (final r in results[12])
          if (r['mine'] == true) r['user_id'] as String,
      },
      quickTheirs: {
        for (final r in results[12])
          if (r['theirs'] == true) r['user_id'] as String,
      },
      autoYes: autoYes?['on'] == true,
      autoYesMin: (autoYes?['min'] as num?)?.toInt() ?? 3,
      tripQuietMinutes: (autoYes?['trip_quiet'] as num?)?.toInt() ?? 5,
      instant: {for (final x in autoYes?['instant'] as List? ?? const []) '$x'},
      usualTimes: _usualTimes(results[16]),
      pauses: {
        for (final r in results[13])
          r['user_id'] as String: (
            until: _time(r['until']),
            chosen: r['chosen'] == true,
          ),
      },
      askable: results[10].firstOrNull?['old'] == true
          ? null
          : {for (final r in results[10]) r['id'] as String},
      fetchedAt: _serverNow(),
    );
  });

  @override
  Stream<void> get changes => _changes.stream;

  @override
  Stream<LiveStatus> get liveStatus => _live.stream;

  @override
  Future<CreatedInvitation> createInvitation() => _guard(() async {
    final rows = await _c.rpc('create_invitation') as List;
    final r = Map<String, dynamic>.from(rows.single as Map);
    return CreatedInvitation(r['token'] as String, _time(r['expires_at']));
  });

  @override
  Future<InviteInfo> getInvitation(String token) => _guard(() async {
    final rows = await _c.rpc('get_invitation', params: {'p_token': token});
    final r = Map<String, dynamic>.from((rows as List).single as Map);
    final g = r['inviter_gender'] as String?;
    return InviteInfo(
      inviteStatusFromKey(r['status'] as String?),
      inviterName: r['inviter_name'] as String?,
      inviterGender: g == null ? null : genderFromKey(g),
    );
  });

  @override
  Future<AcceptResult> acceptInvitation(String token) => _guard(() async {
    final r = await _c.rpc('accept_invitation', params: {'p_token': token});
    return acceptResultFromKey(r as String?);
  });

  @override
  Future<void> setAvailability(
    AvailabilityMode mode,
    int minutes, {
    String? circleId,
  }) => _guard(() async {
    await _c.rpc(
      'set_availability',
      params: {'p_mode': mode.name, 'p_minutes': minutes, 'p_circle': circleId},
    );
  }).whenComplete(_kickPush);

  @override
  Future<void> nudgeOffers() => _guard(() async => _c.rpc('nudge_offers'));

  @override
  Future<List<RealProfile>> blockedPeople() => _guard(() async {
    final rows = await _c.rpc('my_blocks') as List;
    return [
      for (final r in rows)
        RealProfile(
          id: (r as Map)['user_id'] as String,
          name: r['display_name'] as String,
          gender: genderFromKey(r['gender'] as String?),
        ),
    ];
  });

  @override
  Future<bool> unblock(String userId) => _guard(
    () async =>
        await _c.rpc('unblock_user', params: {'p_user': userId}) ==
        'reconnected',
  );

  @override
  Future<RealCircle> saveCircle(RealCircle circle) => _guard(() async {
    String id;
    try {
      // All or nothing, in one step.
      id = await _c.rpc(
        'save_circle',
        params: {
          'p_id': circle.id.isEmpty ? null : circle.id,
          'p_name': circle.name.trim(),
          'p_quick': circle.quick,
          'p_members': circle.memberIds.toList(),
        },
      ) as String;
    } on PostgrestException catch (e) {
      if (!_missingFunction(e)) rethrow;
      id = await _saveCircleOld(circle);
    }
    // Who sees that I'm free (my own circle: the owner policy allows it).
    await _c
        .from('circles')
        .update({'show_modes': modesToKeys(circle.showModes)})
        .eq('id', id);
    return RealCircle(
      id: id,
      name: circle.name.trim(),
      quick: circle.quick,
      memberIds: circle.memberIds,
      showModes: circle.showModes,
    );
  });

  /// Older server: the same in three steps.
  Future<String> _saveCircleOld(RealCircle circle) async {
    final values = {'name': circle.name.trim(), 'quick': circle.quick};
    final row = circle.id.isEmpty
        ? await _c.from('circles').insert(values).select('id').single()
        : await _c
              .from('circles')
              .update(values)
              .eq('id', circle.id)
              .select('id')
              .single();
    final id = row['id'] as String;
    await _c.from('circle_members').delete().eq('circle_id', id);
    if (circle.memberIds.isNotEmpty) {
      await _c.from('circle_members').insert([
        for (final m in circle.memberIds) {'circle_id': id, 'member': m},
      ]);
    }
    return id;
  }

  @override
  Future<void> deleteCircle(String circleId) =>
      _guard(() async => _c.from('circles').delete().eq('id', circleId));

  @override
  Future<void> clearAvailability() =>
      _guard(() async => _c.rpc('clear_availability'));

  @override
  Future<OfferAnswer> declineLater(String offerId) => _guard(() async {
    try {
      final r = Map<String, dynamic>.from(
        await _c.rpc('decline_later', params: {'p_offer': offerId}) as Map,
      );
      return OfferAnswer(_status(r['status'] as String?));
    } on PostgrestException catch (e) {
      // Older server: a plain "not now".
      if (!_missingFunction(e)) rethrow;
      return answerOffer(offerId, accept: false);
    }
  });

  @override
  Future<Map<String, num?>> appStats(int days) => _guard(() async {
    final r = Map<String, dynamic>.from(
      await _c.rpc('app_stats', params: {'p_days': days}) as Map,
    );
    return {for (final e in r.entries) e.key: e.value as num?};
  });

  @override
  Future<OfferAnswer> answerOffer(String offerId, {required bool accept}) =>
      _guard(() async {
        final params = {'p_offer': offerId, 'p_accept': accept};
        Object? r;
        try {
          r = await _c.rpc('answer_offer', params: params);
        } on PostgrestException catch (e) {
          if (!_missingFunction(e)) rethrow;
          // Server not updated yet: the older two-step way.
          final status = _status(
            await _c.rpc('respond_offer', params: params) as String?,
          );
          if (status != OfferStatus.accepted) return OfferAnswer(status);
          final rows = await _c.rpc(
            'call_details',
            params: {'p_offer': offerId},
          );
          final d = Map<String, dynamic>.from((rows as List).single as Map);
          final phone = d['other_phone'] as String?;
          return OfferAnswer(status, iCall: phone != null, phone: phone);
        }
        final m = Map<String, dynamic>.from(r as Map);
        if (m['status'] == 'not_found') {
          throw const RealBackendException('not_found');
        }
        return OfferAnswer(
          _status(m['status'] as String?),
          iCall: m['i_call'] == true,
          phone: m['phone'] as String?,
        );
      }).whenComplete(_kickPush);

  @override
  Future<String> contactCheck(String hash) => _guard(() async {
    try {
      final r = await _c.rpc('contact_check', params: {'p_hash': hash});
      return '$r';
    } on PostgrestException catch (e) {
      if (_missingFunction(e)) return 'old_server';
      rethrow;
    }
  });

  @override
  Future<void> offerShown(String offerId) => _guard(() async {
    try {
      await _c.rpc('offer_shown', params: {'p_offer': offerId});
    } on PostgrestException catch (e) {
      // An older server: nothing to tell.
      if (!_missingFunction(e)) rethrow;
    }
  });

  @override
  Future<void> seenCall(String offerId) => _guard(() async {
    try {
      await _c.rpc('seen_call', params: {'p_offer': offerId});
    } on PostgrestException catch (e) {
      if (!_missingFunction(e)) rethrow;
    }
  });

  @override
  Future<bool> cancelCall(String offerId) => _guard(() async {
    try {
      return await _c.rpc('cancel_call', params: {'p_offer': offerId}) == true;
    } on PostgrestException catch (e) {
      if (!_missingFunction(e)) rethrow;
      return true; // Older server: the countdown was only on the phone.
    }
  });

  @override
  Future<CallStart> startCall(String offerId) => _guard(() async {
    try {
      final m = Map<String, dynamic>.from(
        await _c.rpc('start_call', params: {'p_offer': offerId}) as Map,
      );
      return CallStart(
        switch (m['state']) {
          'ready' => CallStartState.ready,
          'wait' => CallStartState.wait,
          'cancelled' => CallStartState.cancelled,
          _ => CallStartState.gone,
        },
        iCall: m['i_call'] == true,
        phone: m['phone'] as String?,
        waitMs: (m['wait_ms'] as num?)?.toInt(),
      );
    } on PostgrestException catch (e) {
      if (!_missingFunction(e)) rethrow;
      final rows = await _c.rpc('call_details', params: {'p_offer': offerId});
      final d = Map<String, dynamic>.from((rows as List).single as Map);
      final phone = d['other_phone'] as String?;
      return CallStart(
        CallStartState.ready,
        iCall: phone != null,
        phone: phone,
      );
    }
  });

  @override
  Future<void> endCall(String offerId) => _guard(() async {
    try {
      await _c.rpc('end_call', params: {'p_offer': offerId});
    } on PostgrestException catch (e) {
      if (!_missingFunction(e)) rethrow;
    }
  });

  /// The server doesn't have this function yet (an update wasn't pasted).
  static bool _missingFunction(PostgrestException e) =>
      e.code == 'PGRST202' ||
      e.message.toLowerCase().contains('could not find the function');

  /// The server doesn't have it yet (a table, column, link or function from
  /// a later update).
  @visibleForTesting
  static bool isOlderServer(Object e) =>
      e is PostgrestException &&
      (_missingFunction(e) ||
          const {
            '42703', // column
            '42P01', // table
            '42883', // function
            'PGRST200', // link between tables
            'PGRST204', // column
            'PGRST205', // table
          }.contains(e.code));

  /// The snapshot does without a part only on an older server. Any other
  /// error (no network, a hiccup) fails the whole refresh, so the screen
  /// keeps what it had: no photos lost, no switches flipping for a moment.
  static FutureOr<List<Map<String, dynamic>>> Function(Object, StackTrace)
  _ifOlder(FutureOr<List<Map<String, dynamic>>> Function() fallback) =>
      (e, st) =>
          isOlderServer(e) ? fallback() : Error.throwWithStackTrace(e, st);

  @override
  Future<void> afterCall(
    String offerId, {
    required int days,
    required bool talked,
  }) => _guard(() async {
    try {
      await _c.rpc(
        'after_call',
        params: {'p_offer': offerId, 'p_days': days, 'p_talked': talked},
      );
    } on PostgrestException catch (e) {
      if (!_missingFunction(e)) rethrow;
      // Older server: the closest old answer.
      await _c.rpc(
        'call_feedback',
        params: {
          'p_offer': offerId,
          'p_result': !talked
              ? 'no_talk'
              : days >= 7
              ? 'not_soon'
              : 'good',
        },
      );
    }
  });

  @override
  Future<String?> getMyPhone() => _guard(() async {
    final rows = await _c.from('phone_numbers').select('phone');
    return rows.isEmpty ? null : rows.first['phone'] as String?;
  });

  @override
  Future<void> setMyPhone(String? phone) => _guard(() async {
    final me = userId;
    if (me == null) throw const RealBackendException('not_authenticated');
    if (phone == null) {
      await _c.from('phone_numbers').delete().eq('user_id', me);
      return;
    }
    final n = normalizePhone(phone);
    if (n == null) throw const RealBackendException('invalid_phone');
    await _c.from('phone_numbers').upsert({
      'user_id': me,
      'phone': n,
      'updated_at': _serverNow().toUtc().toIso8601String(),
    });
  });

  @override
  Future<List<ContactMatch>> syncContacts(List<String> hashes) =>
      _guard(() async {
        final rows =
            await _c.rpc('find_friends', params: {'p_hashes': hashes}) as List;
        return [
          for (final r in rows)
            if ((r as Map)['user_id'] != null)
              ContactMatch(
                r['user_id'] as String,
                r['display_name'] as String,
                hash: r['hash'] as String?,
                isFriend: r['is_friend'] == true,
              ),
        ];
      });

  @override
  Future<List<String>> addContacts(List<String> userIds) => _guard(() async {
    final rows =
        await _c.rpc('add_contacts', params: {'p_users': userIds}) as List;
    return [for (final r in rows) (r as Map)['display_name'] as String];
  });

  @override
  Future<List<ContactMatch>> removedFriends() => _guard(() async {
    final rows = await _c.rpc('my_removed') as List;
    return [
      for (final r in rows.cast<Map>())
        ContactMatch(r['user_id'] as String, r['display_name'] as String),
    ];
  });

  @override
  Future<bool> restoreFriend(String userId) => _guard(
    () async =>
        await _c.rpc('restore_friend', params: {'p_user': userId}) == true,
  );

  @override
  Future<void> setRating(String friendId, int rating) => _guard(
    () => _c.rpc(
      'set_rating',
      params: {'p_friend': friendId, 'p_rating': rating},
    ),
  );

  @override
  Future<void> clearPause(String userId) =>
      _guard(() => _c.rpc('clear_pause', params: {'p_user': userId}));

  @override
  Future<void> setQuick(String userId, bool on) =>
      _guard(() => _c.rpc('set_quick', params: {'p_user': userId, 'p_on': on}));

  @override
  Future<void> setHideStatus(bool hide) =>
      _guard(() => _c.rpc('set_hide_status', params: {'p_hide': hide}));

  @override
  Future<void> savePushToken(String token, {int? build}) => _guard(
    () => _c.rpc(
      'save_push_token',
      params: {'p_token': token, 'p_build': ?build},
    ),
  );

  DateTime? _lastKick;
  Timer? _laterKick;

  /// After an action that may notify someone (a question, an answer, an
  /// agreed call, feedback…): the push function sends whatever the server
  /// queued (D-120). Never waited for, never an error for the user.
  /// At most one every 2 seconds; one asked for sooner goes out right after.
  void _kickPush() {
    final now = DateTime.now();
    if (_lastKick != null) {
      final left = const Duration(seconds: 2) - now.difference(_lastKick!);
      if (left > Duration.zero) {
        _laterKick ??= Timer(left, () {
          _laterKick = null;
          _kickPush();
        });
        return;
      }
    }
    _lastKick = now;
    unawaited(
      _c.functions
          .invoke(kPushFunction, body: {'kind': 'flush'})
          .then<void>((_) {}, onError: (Object _) {}),
    );
  }

  @override
  Future<void> forgetPushToken(String token) =>
      _guard(() => _c.rpc('forget_push_token', params: {'p_token': token}));

  @override
  Future<void> setTripNotify(bool on) =>
      _guard(() => _c.rpc('set_trip_notify', params: {'p_on': on}));

  @override
  Future<String> testPush() async {
    try {
      final r = await _c.functions.invoke(
        kPushFunction,
        body: {'kind': 'test'},
      );
      final data = r.data;
      if (data is Map && data['error'] is String) {
        return [data['error'], data['detail']].whereType<String>().join(': ');
      }
      return 'sent';
    } on FunctionException catch (e) {
      final d = e.details;
      if (d is Map && d['error'] is String) {
        return [d['error'], d['detail']].whereType<String>().join(': ');
      }
      return switch (e.status) {
        404 => 'no_function',
        401 || 403 => 'not_allowed',
        _ => 'error_${e.status}',
      };
    } catch (_) {
      return 'offline';
    }
  }

  @override
  Future<void> notifyTrip() => _guard(() async {
    // The push server function (Firebase); not set up yet → nothing.
    await _c.functions.invoke(kPushFunction, body: {'kind': 'trip'});
  });

  @override
  Future<void> setOthersVisibility(Set<AvailabilityMode>? modes) =>
      _guard(() async {
        await _c.from('others_visibility').upsert({
          'user_id': _c.auth.currentUser!.id,
          'show_modes': modesToKeys(modes),
          'updated_at': _serverNow().toUtc().toIso8601String(),
        });
      });

  @override
  Future<void> ensurePresetCircles(List<String> names) =>
      _guard(() => _c.rpc('ensure_preset_circles', params: {'p_names': names}));

  @override
  Future<String> createDeviceToken() =>
      _guard(() async => await _c.rpc('create_device_token') as String);

  @override
  Future<void> revokeDeviceTokens() =>
      _guard(() async => _c.rpc('revoke_device_tokens'));

  @override
  Future<void> setPhoto(Uint8List? jpeg) => _guard(() async {
    final me = userId;
    if (me == null) throw const RealBackendException('not_authenticated');
    final bucket = _c.storage.from('avatars');
    try {
      if (jpeg == null) {
        await bucket.remove(['$me.jpg']);
      } else {
        await bucket.uploadBinary(
          '$me.jpg',
          jpeg,
          fileOptions: const FileOptions(
            upsert: true,
            contentType: 'image/jpeg',
          ),
        );
      }
    } on StorageException catch (e) {
      // No "avatars" storage yet = the photos server update wasn't added.
      final m = e.message.toLowerCase();
      throw RealBackendException(
        m.contains('bucket') || e.statusCode == '404'
            ? 'schema_missing'
            : 'unknown',
      );
    }
    await _c.rpc('set_photo', params: {'p_has': jpeg != null});
  }, limit: const Duration(seconds: 60));

  @override
  Future<Uint8List?> downloadPhoto(String userId) async {
    try {
      return await _c.storage.from('avatars').download('$userId.jpg');
    } catch (_) {
      return null; // No photo, not allowed, or offline — show the letter.
    }
  }

  @override
  Future<void> setTalkIntent(String userId, DateTime? until) => _guard(
    () => _c.rpc(
      'set_talk_intent',
      params: {'p_user': userId, 'p_until': until?.toUtc().toIso8601String()},
    ),
  );

  @override
  Future<void> clearTalkIntent(String userId) =>
      _guard(() => _c.rpc('clear_talk_intent', params: {'p_user': userId}));

  @override
  Future<int> schemaVersion() => _guard(() async {
    try {
      return (await _c.rpc('schema_version') as num).toInt();
    } on PostgrestException catch (e) {
      if (_missingFunction(e)) return 0;
      rethrow;
    }
  });

  @override
  Future<void> clearContactHashes() =>
      _guard(() => _c.rpc('clear_contact_hashes'));

  @override
  Future<void> deleteAccount() => _guard(() async {
    final me = userId;
    if (me == null) throw const RealBackendException('not_authenticated');
    try {
      await _c.storage.from('avatars').remove(['$me.jpg']);
    } catch (_) {
      // No photo (or no storage): nothing to remove.
    }
    await _c.rpc('delete_my_account');
    await signOut();
  });

  @override
  // Too many tries says so (rate_limited) — not "wrong code" (D-110).
  Future<bool> claimOwner(String code) => _guard(
    () async => await _c.rpc('claim_owner', params: {'p_code': code}) == true,
  );

  @override
  Future<List<OwnerNote>> ownerFeedback() => _guard(() async {
    List rows;
    try {
      rows = await _c.rpc('owner_feedback_details') as List;
    } on PostgrestException {
      rows = await _c.rpc('owner_feedback') as List; // an older server
    }
    return [
      for (final r in rows.cast<Map>())
        OwnerNote(
          _time(r['created_at']),
          '${r['display_name']}${r['app_build'] == null ? '' : ' · ${r['app_build']}'}',
          r['body'] as String,
          details: r['diag'] as String?,
        ),
    ];
  });

  @override
  Future<List<OwnerNote>> ownerReports() => _guard(() async {
    final rows = await _c.rpc('owner_reports') as List;
    return [
      for (final r in rows.cast<Map>())
        OwnerNote(
          _time(r['created_at']),
          '${r['reporter']} → ${r['reported']}',
          r['reason'] as String,
        ),
    ];
  });

  @override
  Future<List<OwnerNote>> ownerCrashes() => _guard(() async {
    List rows;
    try {
      // With who had it (server 71).
      rows = await _c.rpc('owner_crashes_details') as List;
    } on PostgrestException {
      rows = await _c.rpc('owner_crashes') as List; // an older server
    }
    return [
      for (final r in rows.cast<Map>())
        OwnerNote(
          _time(r['created_at']),
          [
            if (r['display_name'] != null) r['display_name'],
            r['kind'] ?? '',
            r['build'] ?? '',
          ].join(' · '),
          '${r['message'] ?? ''}\n\n${r['stack'] ?? ''}'.trim(),
        ),
    ];
  });

  @override
  Future<String> askWhy(String userId) async {
    try {
      return await _guard(
        () async =>
            await _c.rpc('ask_why', params: {'p_user': userId}) as String,
      );
    } on RealBackendException {
      return 'unknown'; // an older server: the general note
    }
  }

  @override
  Future<String> askFriend(String userId) => _guard(
    () async =>
        await _c.rpc('ask_friend', params: {'p_user': userId}) as String,
  ).whenComplete(_kickPush);

  @override
  Future<bool> stillFree() =>
      _guard(() async => await _c.rpc('still_free') == true);

  @override
  Future<bool> readyNow() =>
      _guard(() async => await _c.rpc('ready_now') == true);

  @override
  Future<void> keepAuto() => _guard(() async => _c.rpc('keep_auto'));

  @override
  Future<DateTime?> extendAvailability(int minutes) => _guard(
    () async => _maybeTime(
      await _c.rpc('extend_availability', params: {'p_minutes': minutes}),
    ),
  );

  @override
  Future<DateTime?> setUntil(DateTime until) => _guard(
    () async => _maybeTime(
      await _c.rpc(
        'set_until',
        params: {'p_until': until.toUtc().toIso8601String()},
      ),
    ),
  );

  @override
  Future<String?> setAudience(List<String> circleIds, {bool except = false}) =>
      _guard(() async {
        try {
          final r = await _c.rpc(
            'set_audience',
            params: {'p_circles': circleIds, 'p_except': except},
          );
          return r as String?;
        } on PostgrestException catch (e) {
          // An older server: one group at a time (or everyone).
          if (_codeFrom(e.message) != 'schema_missing') rethrow;
          return !except && circleIds.length == 1 ? circleIds.single : null;
        }
      });

  @override
  Future<void> setSettings({
    bool? anonymous,
    bool? hideInCall,
    int? quietFrom,
    int? quietTo,
    int? quietDays,
    bool clearQuiet = false,
    String? timeZone,
  }) => _guard(
    () async => _c.rpc(
      'set_settings',
      params: {
        'p_anonymous': ?anonymous,
        'p_hide_in_call': ?hideInCall,
        'p_quiet_from': ?quietFrom,
        'p_quiet_to': ?quietTo,
        'p_quiet_days': ?quietDays,
        'p_clear_quiet': clearQuiet,
        'p_time_zone': ?timeZone,
      },
    ),
  );

  @override
  Future<void> setQuietRanges(List<QuietRange> ranges, {String? timeZone}) =>
      _guard(
        () async => _c.rpc(
          'set_quiet_ranges',
          params: {
            'p_ranges': [for (final r in ranges) r.toJson()],
            'p_time_zone': ?timeZone,
          },
        ),
      );

  @override
  Future<bool> approveFriend(String userId) => _guard(
    () async =>
        await _c.rpc('approve_friend', params: {'p_user': userId}) == true,
  );

  @override
  Future<void> reportCrash({
    required String build,
    required String kind,
    required String message,
    required String stack,
  }) => _guard(
    () async => _c.rpc(
      'report_crash',
      params: {
        'p_build': build,
        'p_kind': kind,
        'p_message': message,
        'p_stack': stack,
      },
    ),
  ).whenComplete(_kickPush);

  @override
  Future<void> touchSeen() async {
    try {
      await _c.rpc('touch_seen');
    } catch (_) {
      // Older server / offline: not important.
    }
  }

  @override
  Future<void> sendFeedback(String text, {int? build, String? details}) =>
      _guard(
        () => _c.rpc(
          'send_feedback',
          params: {'p_body': text, 'p_build': build, 'p_diag': ?details},
        ),
      ).whenComplete(_kickPush);

  @override
  Future<List<Map<String, Object?>>> ownerLookup(String query) =>
      _guard(() async {
        final rows =
            await _c.rpc('owner_lookup', params: {'p_query': query}) as List;
        return [for (final r in rows.cast<Map>()) r.cast<String, Object?>()];
      });

  @override
  Future<void> logEvent(String name, {int? ms}) async {
    try {
      await _c.rpc('log_event', params: {'p_name': name, 'p_ms': ms});
    } catch (_) {
      // Measurements never get in the way.
    }
  }

  @override
  Future<void> block(String userId) =>
      _guard(() async => _c.rpc('block_user', params: {'p_user': userId}));

  @override
  Future<void> unmatch(String userId) => _guard(() async {
    final me = this.userId!;
    final a = me.compareTo(userId) < 0 ? me : userId;
    final b = a == me ? userId : me;
    await _c.from('connections').delete().eq('user_a', a).eq('user_b', b);
  });

  @override
  Future<void> report(String userId, ReportReason reason) => _guard(() async {
    await _c.from('reports').insert({
      'reported': userId,
      'reason': reason.name,
    });
  });

  // ------------------------------------------------------------ realtime

  /// The core tables: without them, "instant updates" really don't work.
  static const _coreTables = {'availability', 'match_offers'};

  /// Server 78 (D-173): a quiet "ring" on my own private channel instead of
  /// every table's changes. Checked on every connection (ring_me must
  /// arrive); if it never does, the table changes as before — and the ring
  /// is tried again after 10 minutes, the next time the line opens.
  DateTime? _ringOffUntil;
  var _ringTries = 0;
  Completer<void>? _ringHeard;
  String? _ringWhy;

  @override
  String? liveNote;

  bool get _ringAllowed {
    final off = _ringOffUntil;
    return off == null || DateTime.now().isAfter(off);
  }

  void _subscribe() {
    if (_channels.isNotEmpty || _client == null) return;
    _live.add(LiveStatus.connecting);
    if (_ringAllowed) {
      unawaited(_subscribeRing());
    } else {
      _subscribeTables();
    }
  }

  Future<void> _subscribeRing() async {
    final me = userId;
    if (me == null) return;
    // A private channel needs the current login.
    final token = _c.auth.currentSession?.accessToken;
    if (token != null) {
      try {
        await _c.realtime.setAuth(token);
      } catch (_) {}
    }
    if (userId != me || _channels.isNotEmpty) return;
    final ch = _c
        .channel('u:$me', opts: const RealtimeChannelConfig(private: true))
        .onBroadcast(
          event: 'ping',
          callback: (_) {
            final heard = _ringHeard;
            if (heard != null && !heard.isCompleted) heard.complete();
            _changes.add(null);
          },
        );
    _channels['ring'] = ch;
    var checking = false;
    ch.subscribe((status, [error]) {
      if (!identical(_channels['ring'], ch)) return;
      switch (status) {
        case RealtimeSubscribeStatus.subscribed:
          if (checking) return;
          checking = true;
          unawaited(_checkRing(ch));
        case RealtimeSubscribeStatus.closed:
        case RealtimeSubscribeStatus.channelError:
        case RealtimeSubscribeStatus.timedOut:
          if (realtimeTables['ring'] == true) {
            // It worked and stopped: reconnectLive opens it again.
            realtimeTables['ring'] = false;
            _live.add(LiveStatus.error);
          } else if (!checking) {
            checking = true;
            _ringWhy = 'join ${status.name}${error == null ? '' : ': $error'}';
            unawaited(_ringFailed());
          }
      }
    });
  }

  /// When to ring myself (seconds after joining) until one arrives. The
  /// server opens its line for rings only when the first person connects,
  /// and until it's open — many seconds on a busy small server — rings are
  /// lost, though joining already worked (owner's test info, 2026-12-21:
  /// "no ring within 5 s"). So: again, a little later each time.
  static const _ringAt = [0, 1, 3, 6, 10, 15, 22];
  static const _ringWait = Duration(seconds: 30);

  Future<void> _checkRing(RealtimeChannel ch) async {
    final heard = _ringHeard = Completer<void>();
    final watch = Stopwatch()..start();
    var rings = 0;
    String? why;
    var gone = false;
    bool current() => identical(_channels['ring'], ch);
    for (final at in _ringAt) {
      final wait = Duration(seconds: at) - watch.elapsed;
      if (wait > Duration.zero) {
        await Future.any([heard.future, Future<void>.delayed(wait)]);
      }
      if (heard.isCompleted || !current()) break;
      try {
        rings++;
        if (await _c.rpc('ring_me') != true) why = 'ring_me said no';
      } on PostgrestException catch (e) {
        why = 'ring_me: ${e.code}';
        // Busy right now: the next try, a little later. A server without
        // the ring (or not allowed): no use trying on.
        if (isServerBusy(e)) continue;
        gone = true;
        break;
      } catch (e) {
        why = 'ring_me: ${e.runtimeType}';
      }
    }
    if (!heard.isCompleted && current() && !gone) {
      final left = _ringWait - watch.elapsed;
      if (left > Duration.zero) {
        await Future.any([heard.future, Future<void>.delayed(left)]);
      }
    }
    if (!current()) return;
    if (!heard.isCompleted) {
      _ringWhy = why ?? 'no ring within ${_ringWait.inSeconds} s';
      return _ringFailed(again: false);
    }
    _ringTries = 0;
    _ringOffUntil = null;
    liveNote = rings <= 1
        ? null
        : 'ring ok at try $rings (${watch.elapsedMilliseconds} ms)';
    realtimeTables['ring'] = true;
    _live.add(LiveStatus.connected);
    // Catch up on anything missed while (re)connecting.
    _changes.add(null);
  }

  /// Joining failed: once more ([again]). Then the old way (table changes).
  Future<void> _ringFailed({bool again = true}) async {
    await _unsubscribe(quiet: true);
    _ringTries++;
    if (!again || _ringTries >= 2) {
      _ringTries = 0;
      _ringOffUntil = DateTime.now().add(const Duration(minutes: 10));
      final t = DateTime.now();
      liveNote =
          'ring off for 10 min (${_ringWhy ?? '?'}) at '
          '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
      _subscribeTables();
    } else {
      await _subscribeRing();
    }
  }

  void _subscribeTables() {
    final stamp = DateTime.now().millisecondsSinceEpoch;
    // (profiles and friend_ratings never send changes: not watched.)
    for (final table in const [
      'availability',
      'match_offers',
      'connections',
      'circles',
      'circle_members',
    ]) {
      // One channel per table: if one table can't be watched (e.g. not
      // enabled for Realtime on the server), the others still work.
      final ch = _c
          .channel('drivetalk-$table-$stamp')
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: table,
            callback: (_) => _changes.add(null),
          );
      _channels[table] = ch;
      ch.subscribe((status, [error]) {
        // A channel already replaced (reconnect): its late news don't count.
        if (!identical(_channels[table], ch)) return;
        switch (status) {
          case RealtimeSubscribeStatus.subscribed:
            realtimeTables[table] = true;
            // Catch up on anything missed while (re)connecting.
            _changes.add(null);
          case RealtimeSubscribeStatus.closed:
          case RealtimeSubscribeStatus.channelError:
          case RealtimeSubscribeStatus.timedOut:
            realtimeTables[table] = false;
        }
        _reportLive();
      });
    }
  }

  @override
  Future<void> reconnectLive() async {
    if (_client == null || _c.auth.currentUser == null) return;
    final working =
        _channels.isNotEmpty &&
        (realtimeTables['ring'] == true ||
            _coreTables.every((t) => realtimeTables[t] == true));
    if (working) return;
    await _unsubscribe();
    // The current login for the new channels.
    final token = _c.auth.currentSession?.accessToken;
    if (token != null) await _c.realtime.setAuth(token);
    _ringTries = 0;
    _subscribe();
  }

  @override
  Future<void> pauseLive() async {
    if (_client == null) return;
    await _unsubscribe();
  }

  void _reportLive() {
    final core = [for (final t in _coreTables) realtimeTables[t]];
    if (core.every((v) => v == true)) {
      _live.add(LiveStatus.connected);
    } else if (core.any((v) => v == false)) {
      _live.add(LiveStatus.error);
    }
  }

  Future<void> _unsubscribe({bool quiet = false}) async {
    final all = [..._channels.values];
    _channels.clear();
    realtimeTables.clear();
    for (final ch in all) {
      try {
        await _c.removeChannel(ch);
      } catch (_) {}
    }
    if (!quiet) _live.add(LiveStatus.disconnected);
  }

  // ------------------------------------------------------------- helpers

  /// Turns any failure into a short, secret-free code.
  /// A request that hangs (network switch, tunnel) must not block the app
  /// forever: after [limit] it counts as "offline" and is retried later.
  Future<T> _guard<T>(
    Future<T> Function() body, {
    Duration limit = const Duration(seconds: 20),
  }) async {
    try {
      return await body().timeout(limit);
    } on RealBackendException {
      rethrow;
    } on PostgrestException catch (e) {
      throw RealBackendException(_codeFrom(e.message));
    } on AuthException catch (e) {
      final m = e.message.toLowerCase();
      // No network while the sign-in token renews (e.g. after an hour in a
      // tunnel): that's simply "offline", not a sign-in problem.
      if (e is AuthRetryableFetchException ||
          (e.statusCode == null &&
              (m.contains('socket') ||
                  m.contains('clientexception') ||
                  m.contains('failed host lookup') ||
                  m.contains('connection')))) {
        throw const RealBackendException('offline');
      }
      throw RealBackendException(
        m.contains('anonymous') && m.contains('disabled')
            ? 'anonymous_disabled'
            : m.contains('rate') || e.statusCode == '429'
            ? 'rate_limited'
            : m.contains('api key') || m.contains('apikey')
            ? 'bad_key'
            : 'auth ${e.statusCode ?? ''} ${_short(e.message)}'.trim(),
      );
    } catch (e) {
      final s = e.toString().toLowerCase();
      if (s.contains('socket') ||
          s.contains('failed host lookup') ||
          s.contains('clientexception') ||
          s.contains('timeout') ||
          s.contains('connection')) {
        throw const RealBackendException('offline');
      }
      throw const RealBackendException('unknown');
    }
  }

  /// A short, readable reason for the test screen (long token-like runs
  /// removed, just in case).
  static String _short(String message) {
    final clean = message
        .replaceAll(RegExp(r'[A-Za-z0-9_\-.]{24,}'), '…')
        .replaceAll(RegExp(r'\s+'), ' ');
    return clean.length > 80 ? '${clean.substring(0, 80)}…' : clean;
  }

  static String _codeFrom(String message) {
    const known = [
      'invalid_minutes',
      'not_authenticated',
      'no_profile',
      'too_many_open_invitations',
      'invalid_circle',
      'not_owner',
      'rate_limited',
      'too_many_contacts',
    ];
    for (final k in known) {
      if (message.contains(k)) return k;
    }
    if (message.contains('permission denied') ||
        message.contains('row-level security')) {
      return 'not_allowed';
    }
    if (message.contains('display_name')) return 'invalid_name';
    // Only the "is this a phone number" rule of the phone_numbers table.
    if (message.contains('phone_numbers_phone_check')) return 'invalid_phone';
    if (message.contains('does not exist') ||
        message.contains('Could not find')) {
      return 'schema_missing';
    }
    return 'server';
  }

  static Map<String, DateTime> _lastTalk(
    List<Map<String, dynamic>> rows,
    String me,
  ) {
    final out = <String, DateTime>{};
    for (final r in rows) {
      final other = r['user_a'] == me ? r['user_b'] : r['user_a'];
      final t = _time(r['updated_at']);
      final prev = out[other as String];
      if (prev == null || t.isAfter(prev)) out[other] = t;
    }
    return out;
  }

  static Map<String, List<UsualTime>> _usualTimes(
    List<Map<String, dynamic>> rows,
  ) {
    final out = <String, List<UsualTime>>{};
    for (final r in rows) {
      (out[r['user_id'] as String] ??= []).add(
        UsualTime(
          weekdays: UsualTime.daysOf((r['days'] as num).toInt()),
          startMinute: (r['start_minute'] as num).toInt(),
          minutes: (r['minutes'] as num).toInt(),
          mode: modeFromKey(r['mode'] as String?),
        ),
      );
    }
    return out;
  }

  /// Share my regular times with friends (server 76), or stop (empty).
  @override
  Future<void> setUsualTimes(List<UsualTime> times) => _guard(() async {
    await _c.rpc(
      'set_usual_times',
      params: {
        'p_times': [
          for (final t in times)
            {
              'days': UsualTime.bitsOf(t.weekdays),
              'start': t.startMinute,
              'minutes': t.minutes.clamp(5, 240),
              'mode': t.mode.name,
            },
        ],
      },
    );
  });

  static RealProfile _profile(Map<String, dynamic> r) => RealProfile(
    id: r['id'] as String,
    name: r['display_name'] as String,
    gender: genderFromKey(r['gender'] as String?),
    photoVersion: (r['photo_version'] as num?)?.toInt() ?? 0,
  );

  static RealOffer _offer(Map<String, dynamic> r) => RealOffer(
    id: r['id'] as String,
    userA: r['user_a'] as String,
    userB: r['user_b'] as String,
    status: _status(r['status'] as String?),
    createdAt: _time(r['created_at']),
    updatedAt: _time(r['updated_at']),
    expiresAt: _time(r['expires_at']),
    aAccepted: _answer(r['a_response']),
    bAccepted: _answer(r['b_response']),
    quick: r['quick'] == true,
    caller: r['caller'] as String?,
    notBefore: r['not_before'] == null ? null : _time(r['not_before']),
    laterFrom: r['later_from'] as String?,
    sharedUntil: _maybeTime(r['shared_until']),
    lastTalk: _maybeTime(r['last_talk']),
    direct: r['direct'] == true,
    acceptedAt: _maybeTime(r['accepted_at']),
    endedA: r['ended_a'] == true,
    endedB: r['ended_b'] == true,
    shownA: _maybeTime(r['shown_a']),
    shownB: _maybeTime(r['shown_b']),
    autoAccepted: r['auto_accepted'] as String?,
  );

  /// The list (server 50), or the older single range.
  static List<QuietRange> _quietRanges(Map<String, dynamic> r) {
    if (r['quiet_ranges'] case final List list) {
      return [for (final j in list) ?QuietRange.fromJson(j)];
    }
    final f = (r['quiet_from'] as num?)?.toInt();
    final t = (r['quiet_to'] as num?)?.toInt();
    if (f == null || t == null || f == t) return const [];
    return [QuietRange(f, t, (r['quiet_days'] as num?)?.toInt())];
  }

  static MyStatus _myStatus(Map<String, dynamic>? r) => r == null
      ? const MyStatus()
      : MyStatus(
          anonymous: r['anonymous'] == true,
          hideInCall: r['hide_in_call'] == true,
          quietFrom: (r['quiet_from'] as num?)?.toInt(),
          quietTo: (r['quiet_to'] as num?)?.toInt(),
          quietDays: (r['quiet_days'] as num?)?.toInt(),
          quietRanges: _quietRanges(r),
          autoMissed: (r['auto_missed'] as num?)?.toInt() ?? 0,
          hiddenFree: (r['hidden_free'] as num?)?.toInt() ?? 0,
          pending: {for (final x in (r['pending'] as List? ?? const [])) '$x'},
          tripNotify: r['trip_notify'] != false,
        );

  static bool? _answer(Object? v) => switch (v) {
    'accept' => true,
    'decline' => false,
    _ => null,
  };

  static OfferStatus _status(String? s) => switch (s) {
    'accepted' => OfferStatus.accepted,
    'declined' => OfferStatus.declined,
    'expired' => OfferStatus.expired,
    'cancelled' => OfferStatus.cancelled,
    _ => OfferStatus.pending,
  };

  static DateTime _time(Object? v) => DateTime.parse(v as String).toLocal();
  static DateTime? _maybeTime(Object? v) => v == null ? null : _time(v);
  static DateTime? _later(DateTime? a, DateTime? b) =>
      a == null || (b != null && b.isAfter(a)) ? b : a;
}
