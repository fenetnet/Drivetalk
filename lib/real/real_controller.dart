import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/providers.dart';
import '../domain/models.dart';
import '../l10n/app_localizations.dart';
import '../platform/contacts_reader.dart';
import '../platform/driving_detector.dart';
import '../platform/phone_dialer.dart';
import '../platform/voice_service.dart';
import 'backend_config.dart';
import 'contacts_hash.dart';
import 'local_store.dart';
import 'photo_cache.dart';
import 'real_backend.dart';
import 'real_models.dart';
import 'routine_suggest.dart';
import '../platform/google_auth.dart';
import '../platform/install_referrer.dart';
import 'supabase_backend.dart';
import 'update_checker.dart';

final realBackendProvider = Provider<RealBackend>(
  (ref) => SupabaseRealBackend(),
);

/// "Continue with Google" on this phone.
final googleAuthProvider = Provider<GoogleAuth>((ref) => DeviceGoogleAuth());

/// "Now" for real mode (tests use fake time).
final realClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// "Now" for everything that is compared with the server's times: the
/// phone's clock, corrected when it is wrong (D-185).
final realNowClockProvider = Provider<DateTime Function()>((ref) {
  final phone = ref.watch(realClockProvider);
  final backend = ref.watch(realBackendProvider);
  return () => phone().add(backend.clockOffset);
});

/// Base of invitation links (empty → message with download link + code).
final inviteBaseUrlProvider = Provider<String>(
  (ref) => BackendConfig.inviteBaseUrl,
);

final apkUrlProvider = Provider<String>((ref) => BackendConfig.apkUrl);

/// Friends' photos on this phone (cache folder, not backed up).
final photoCacheProvider = Provider<PhotoCache>((ref) => FilePhotoCache());

/// Phone contacts (numbers only, hashed before sending). Tests use a fake.
final contactsReaderProvider = Provider<ContactsReader>(
  (ref) => AndroidContactsReader(),
);

/// Automatic driving detection (Android). Tests use a fake.
final drivingDetectorProvider = Provider<DrivingDetector>(
  (ref) => AndroidDrivingDetector(),
);

/// App version for diagnostics (overridden in main from package_info).
final appVersionProvider = Provider<String>((ref) => '?');

/// This build's number (CI run number); null when unknown (e.g. tests).
final appBuildProvider = Provider<int?>((ref) => null);

/// The phone's time zone name (for quiet hours on the server).
final timeZoneProvider = Provider<String?>((ref) => null);

/// "Is there a newer version?" (version.json next to the APK).
final updateCheckerProvider = Provider<UpdateChecker>(
  // Google Play build: ask Google Play; the test APK: the GitHub release.
  (ref) => BackendConfig.store ? PlayUpdateChecker() : HttpUpdateChecker(),
);

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

enum RealPhase { notConfigured, starting, signedOut, ready }

/// Who places the regular phone call once BOTH said yes.
enum CallRole {
  /// I have their number (they chose to share it) → I call.
  iCall,

  /// They have my number → they call me.
  theyCall,

  /// No numbers shared → simulated in-app call (real audio comes later).
  inApp,
}

/// After joining: find people from contacts → result → how it works.
enum FirstRunStep { photo, contacts, result, routine, permissions, car, magic }

/// The phone permissions asked for at the start (and in Settings).
enum PhonePermission { notifications, calls, mic, background, fullScreen }

class PhonePermissions {
  const PhonePermissions({
    required this.supported,
    required this.notifications,
    required this.calls,
    required this.mic,
    required this.background,
    required this.autoDriving,
    this.fullScreen = true,
  });

  /// While driving, a question may open the app (like a call) — Android
  /// 14+ lets the user switch it off (D-130).
  final bool fullScreen;

  /// Android (background notifications etc.); elsewhere only calls + mic.
  final bool supported;
  final bool notifications;
  final bool calls;
  final bool mic;
  final bool background;
  final bool autoDriving;

  bool has(PhonePermission p) => switch (p) {
    PhonePermission.notifications => !supported || notifications,
    PhonePermission.calls => calls,
    PhonePermission.mic => mic,
    PhonePermission.background => !supported || background,
    PhonePermission.fullScreen => !supported || fullScreen,
  };
}

enum CallStage {
  none,
  connecting,
  dialed,
  waitingForTheirCall,
  inApp,
  feedback,
}

class RealCall {
  const RealCall({
    required this.offerId,
    required this.other,
    required this.role,
    required this.startedAt,
    this.phone,
    this.quick = false,
    this.dialFailed = false,
  });

  /// The phone's dialer couldn't be opened (call them by hand).
  final bool dialFailed;

  /// Quick connect (both pre-approved): no question, 5-second cancel.
  final bool quick;
  final String offerId;
  final RealProfile other;
  final CallRole role;
  final DateTime startedAt;

  /// Only for [CallRole.iCall]; never shown on screen or in diagnostics.
  final String? phone;
}

enum RealNoticeKind {
  didNotWorkOut,
  noAnswer,
  later,
  quickCancelled,
  quickTooLate,
  connected,
  inviteProblem,
  error,
  blocked,
  reported,
  unmatched,
  feedbackThanks,
  saved,
  dialFailed,
  micDenied,
  autoDrivingOn,
  autoDrivingOff,
  autoDrivingNoPermission,
  autoDrivingFailed,
  unblocked,
  contactsFound,
  contactsNone,
  contactsNoPermission,
  unblockedReconnected,

  /// Tapping a free friend didn't ask them ([RealNotice.code] says why).
  askFailed,
  friendKept,
}

class RealNotice {
  const RealNotice(this.id, this.kind, {this.name, this.gender, this.code});
  final int id;
  final RealNoticeKind kind;
  final String? name;
  final Gender? gender;

  /// For errors: a short code like "offline" (never secret).
  final String? code;
}

class RealPrefs {
  const RealPrefs({this.voice = true, this.testTab = true, this.language});
  final bool voice;
  final bool testTab;

  /// 'he' / 'en', or null = like the phone (1.2.3).
  final String? language;

  RealPrefs copyWith({
    bool? voice,
    bool? testTab,
    String? Function()? language,
  }) => RealPrefs(
    voice: voice ?? this.voice,
    testTab: testTab ?? this.testTab,
    language: language == null ? this.language : language(),
  );

  Map<String, Object?> toJson() => {
    'voice': voice,
    'testTab': testTab,
    'language': language,
  };
  static RealPrefs fromJson(Map<String, Object?> j) => RealPrefs(
    voice: j['voice'] as bool? ?? true,
    testTab: j['testTab'] as bool? ?? true,
    language: switch (j['language']) {
      'he' => 'he',
      'en' => 'en',
      _ => null,
    },
  );
}

/// The app's language (1.2.3): the one chosen in settings, otherwise the
/// phone's — English for an English phone, Hebrew for everything else.
Locale appLocale(String? chosen, Locale phone) => switch (chosen) {
  'he' => const Locale('he'),
  'en' => const Locale('en'),
  _ => phone.languageCode == 'en' ? const Locale('en') : const Locale('he'),
};

/// The phone's language (tests can replace it).
final phoneLocaleProvider = Provider<Locale>(
  (ref) => WidgetsBinding.instance.platformDispatcher.locale,
);

/// An invitation link/code opened on this phone.
class PendingInvite {
  const PendingInvite(this.token, {this.info, this.loading = false});
  final String token;
  final InviteInfo? info;
  final bool loading;
}

class RealState {
  const RealState({
    required this.phase,
    this.snapshot,
    this.live = LiveStatus.disconnected,
    this.busy = false,
    this.lastError,
    this.lastErrorAt,
    this.invite,
    this.callStage = CallStage.none,
    this.call,
    this.notice,
    this.prefs = const RealPrefs(),
    this.myPhone,
    this.localAnswers = const {},
    this.dismissedOffers = const {},
    this.cached = false,
    this.listening = false,
    this.driving = const DrivingStatus(),
    this.routines = const [],
    this.directCall,
    this.firstRun,
    this.serverSchema,
    this.newBuild,
    this.admin = false,
    this.normalViewFor,
    this.callHiddenFor,
  });

  /// I left the call screen for the main one during this call (its offer
  /// id); a banner brings it back. Another call shows its screen again.
  final String? callHiddenFor;

  /// The call screen is set aside for now.
  bool get callHidden => call != null && callHiddenFor == call!.offerId;

  /// While driving, I chose the regular screen for this trip (its start
  /// time). A new trip shows the driver screen again.
  final DateTime? normalViewFor;

  /// My routines ("every weekday at 8:00, driving").
  final List<Routine> routines;

  /// May calls start without an extra tap (asked ahead)? null = unknown.
  final bool? directCall;

  /// First steps after joining (until a first friend + how it works).
  final FirstRunStep? firstRun;

  /// The server's version (null = not checked yet). Below
  /// [kRequiredSchema]: the server needs an update — said clearly.
  final int? serverSchema;

  /// A newer version of the app is out (its build number).
  final int? newBuild;

  /// The owner's tools are open on this phone (test tab, demo, links…).
  final bool admin;

  bool get serverOutdated =>
      serverSchema != null && serverSchema! < kRequiredSchema;

  final RealPhase phase;
  final RealSnapshot? snapshot;
  final LiveStatus live;
  final bool busy;
  final String? lastError;
  final DateTime? lastErrorAt;
  final PendingInvite? invite;
  final CallStage callStage;
  final RealCall? call;
  final RealNotice? notice;
  final RealPrefs prefs;
  final String? myPhone;

  /// Answers sent but not yet confirmed by a fresh snapshot.
  final Map<String, bool> localAnswers;

  /// Offers I said "not now" to (hidden immediately).
  final Set<String> dismissedOffers;

  /// The screen shows what this phone saved last time (friends, no one
  /// free) until the server answers — the app opens at once.
  final bool cached;
  final bool listening;

  /// Automatic driving availability on this phone.
  final DrivingStatus driving;

  String? get myId => snapshot?.me.id;

  static const _keep = Object();

  RealState copyWith({
    RealPhase? phase,
    Object? snapshot = _keep,
    LiveStatus? live,
    bool? busy,
    Object? lastError = _keep,
    Object? lastErrorAt = _keep,
    Object? invite = _keep,
    CallStage? callStage,
    Object? call = _keep,
    Object? notice = _keep,
    RealPrefs? prefs,
    Object? myPhone = _keep,
    Map<String, bool>? localAnswers,
    Set<String>? dismissedOffers,
    bool? cached,
    bool? listening,
    DrivingStatus? driving,
    List<Routine>? routines,
    bool? directCall,
    Object? firstRun = _keep,
    int? serverSchema,
    int? newBuild,
    bool? admin,
    Object? normalViewFor = _keep,
    Object? callHiddenFor = _keep,
  }) => RealState(
    phase: phase ?? this.phase,
    snapshot: identical(snapshot, _keep)
        ? this.snapshot
        : snapshot as RealSnapshot?,
    live: live ?? this.live,
    busy: busy ?? this.busy,
    lastError: identical(lastError, _keep)
        ? this.lastError
        : lastError as String?,
    lastErrorAt: identical(lastErrorAt, _keep)
        ? this.lastErrorAt
        : lastErrorAt as DateTime?,
    invite: identical(invite, _keep) ? this.invite : invite as PendingInvite?,
    callStage: callStage ?? this.callStage,
    call: identical(call, _keep) ? this.call : call as RealCall?,
    notice: identical(notice, _keep) ? this.notice : notice as RealNotice?,
    prefs: prefs ?? this.prefs,
    myPhone: identical(myPhone, _keep) ? this.myPhone : myPhone as String?,
    localAnswers: localAnswers ?? this.localAnswers,
    dismissedOffers: dismissedOffers ?? this.dismissedOffers,
    cached: cached ?? this.cached,
    listening: listening ?? this.listening,
    driving: driving ?? this.driving,
    routines: routines ?? this.routines,
    directCall: directCall ?? this.directCall,
    serverSchema: serverSchema ?? this.serverSchema,
    newBuild: newBuild ?? this.newBuild,
    admin: admin ?? this.admin,
    normalViewFor: identical(normalViewFor, _keep)
        ? this.normalViewFor
        : normalViewFor as DateTime?,
    callHiddenFor: identical(callHiddenFor, _keep)
        ? this.callHiddenFor
        : callHiddenFor as String?,
    firstRun: identical(firstRun, _keep)
        ? this.firstRun
        : firstRun as FirstRunStep?,
  );
}

// ---------------------------------------------------------------------------
// Pure helpers (also used by the UI)
// ---------------------------------------------------------------------------

/// My availability if it is still running at [now].
RealAvailability? myActiveAvailability(RealState s, DateTime now) {
  final mine = s.snapshot?.mine;
  return mine != null && mine.isActiveAt(now) ? mine : null;
}

/// Friends free right now (not me), soonest-ending last.
List<(RealProfile, RealAvailability)> freeFriends(RealState s, DateTime now) {
  final snap = s.snapshot;
  if (snap == null) return const [];
  return [
    for (final f in snap.friends)
      if (snap.availability[f.id] case final a?
          when a.isActiveAt(now) && !a.inCallAt(now))
        (f, a),
  ]..sort((x, y) => y.$2.expiresAt.compareTo(x.$2.expiresAt));
}

/// Free friends I can really ask now (D-107): not those who'd refuse
/// anyway (rated me "never", said no this time, busy, quiet minutes…).
List<(RealProfile, RealAvailability)> askableFriends(
  RealState s,
  DateTime now,
) {
  final can = s.snapshot?.askable;
  return [
    for (final f in freeFriends(s, now))
      if (can == null || can.contains(f.$1.id)) f,
  ];
}

/// Friends who marked themselves free but are in a call right now.
List<(RealProfile, RealAvailability)> busyFriends(RealState s, DateTime now) {
  final snap = s.snapshot;
  if (snap == null) return const [];
  return [
    for (final f in snap.friends)
      if (snap.availability[f.id] case final a?
          when a.isActiveAt(now) && a.inCallAt(now))
        (f, a),
  ];
}

/// No call in progress (a pending feedback question doesn't count).
bool _callIdle(RealState s) =>
    s.callStage == CallStage.none || s.callStage == CallStage.feedback;

bool? _myAnswer(RealState s, RealOffer o) =>
    s.localAnswers[o.id] ?? o.myAnswer(s.myId!);

/// The offer waiting for MY answer (oldest first), if any.
RealOffer? currentOffer(RealState s, DateTime now) {
  final snap = s.snapshot;
  if (snap == null || !_callIdle(s)) return null;
  final open = [
    for (final o in snap.offers)
      if (o.status == OfferStatus.pending &&
          now.isBefore(o.expiresAt) &&
          _myAnswer(s, o) == null &&
          !s.dismissedOffers.contains(o.id) &&
          snap.friend(o.otherId(snap.me.id)) != null)
        o,
  ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  return open.firstOrNull;
}

/// The offer I said yes to and that waits for the other side.
RealOffer? waitingOffer(RealState s, DateTime now) {
  final snap = s.snapshot;
  if (snap == null || !_callIdle(s)) return null;
  for (final o in snap.offers) {
    if (o.status == OfferStatus.pending &&
        now.isBefore(o.expiresAt) &&
        _myAnswer(s, o) == true &&
        // ⚡ answered for me: nothing to wait for on screen — the phone
        // just rings when they say yes (D-169).
        o.autoAccepted != snap.me.id &&
        snap.friend(o.otherId(snap.me.id)) != null) {
      return o;
    }
  }
  return null;
}

bool isRealDriving(RealState s, DateTime now) =>
    myActiveAvailability(s, now)?.mode == AvailabilityMode.driving;

// ---------------------------------------------------------------------------
// Controller
// ---------------------------------------------------------------------------

final realProvider = NotifierProvider<RealController, RealState>(
  RealController.new,
);

const _prefsKey = 'real.prefs.v1';

/// The server version this app needs (supabase/migrations, schema_version()).
const kRequiredSchema = 50;
const _firstRunKey = 'real.firstRun.v1';
const _adminKey = 'real.admin.v1';

/// SHA-256 of "drivetalk-admin:<code>" — the code itself is not in the app.
/// It only hides the owner's tools from friends; it protects no data.
const _handledKey = 'real.handledOffers.v1';
const _snapCacheKey = 'real.snapCache.v1';
const _googleKey = 'real.google.v1';
const _audienceKey = 'real.audience.v1';
const _groupsNoteKey = 'real.groupsNote.v1';
const _googleCardKey = 'real.googleCard.v1';

class RealController extends Notifier<RealState> {
  late RealBackend _backend;
  late LocalStore _store;
  late PhotoCache _photoCache;
  late DateTime Function() _now;
  final _subs = <StreamSubscription<Object?>>[];
  Timer? _debounce;
  Timer? _ticker;
  Timer? _fastTicker;
  AppLifecycleListener? _lifecycle;
  var _noticeSeq = 0;
  var _voiceSeq = 0;
  var _tick = 0;
  DateTime? _expiryRefreshed;
  var _refreshing = false;
  DateTime? _refreshStarted;

  /// A refresh asked for while one runs: done when the NEXT one finishes
  /// (so "save, then refresh" always shows the saved data).
  Completer<void>? _refreshAgain;
  String? _spokenOfferId;
  String? _shownOfferId;
  DateTime? _lastNudge;

  /// When I started waiting for the other side's answer (per offer).
  final _waitingSince = <String, DateTime>{};
  final _givingUp = <String>{};

  /// Offers whose answer from this phone is on its way: the refresh must not
  /// act on them too (e.g. start the same call twice).
  final _answering = <String>{};

  /// A quick-connect cancel on its way (the countdown poll waits for it).
  String? _cancellingQuick;
  String? _quickTooLate;

  /// The app is on screen (not just running behind another app, which it
  /// does while the availability notification is up).
  var _foreground = true;

  /// When "both said yes" reached this phone (to measure the time to dial).
  DateTime? _bothYesAt;
  var _hadFriends = true;

  /// Downloaded profile photos: user id → (version, JPEG). Also kept on the
  /// phone so they don't download again on every launch.
  final _photos = <String, (int, Uint8List)>{};
  final _photoLoading = <String>{};

  /// Offers whose outcome was already shown (so a restart doesn't repeat it).
  final _handled = <String>{};

  /// Calls still waiting for "when to suggest X again?" behind the one on
  /// screen (several calls in one drive: each is asked, one after another).
  final _laterFeedback = <RealCall>[];

  Locale _locale = const Locale('he');
  AppLocalizations get _l => lookupAppLocalizations(_locale);

  void _useLanguage(String? chosen) {
    _locale = appLocale(chosen, ref.read(phoneLocaleProvider));
    voiceLanguage = _locale.languageCode;
  }

  @override
  RealState build() {
    _backend = ref.watch(realBackendProvider);
    _store = ref.watch(localStoreProvider);
    _photoCache = ref.watch(photoCacheProvider);
    _now = ref.watch(realNowClockProvider);
    ref.onDispose(_dispose);

    var prefs = const RealPrefs();
    try {
      final raw = _store.getString(_prefsKey);
      if (raw != null) {
        prefs = RealPrefs.fromJson(
          (jsonDecode(raw) as Map).cast<String, Object?>(),
        );
      }
      final handled = _store.getString(_handledKey);
      if (handled != null) {
        _handled.addAll((jsonDecode(handled) as List).cast<String>());
      }
    } catch (_) {}

    _useLanguage(prefs.language);
    final routines = _loadRoutines();
    if (!_backend.isConfigured) {
      return RealState(
        admin: _store.getString(_adminKey) == 'on',
        phase: RealPhase.notConfigured,
        prefs: prefs,
        routines: routines,
      );
    }
    Future.microtask(_start);
    return RealState(
      admin: _store.getString(_adminKey) == 'on',
      phase: RealPhase.starting,
      prefs: prefs,
      routines: routines,
      firstRun: FirstRunStep.values
          .asNameMap()[_store.getString(_firstRunKey) ?? ''],
    );
  }

  void _dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _debounce?.cancel();
    _ticker?.cancel();
    _fastTicker?.cancel();
    _pauseLiveTimer?.cancel();
    _lifecycle?.dispose();
  }

  Future<void> _start() async {
    // Photos saved on the phone: in the background, never delaying startup.
    unawaited(
      _photoCache.loadAll().then((saved) {
        if (!ref.mounted || saved.isEmpty) return;
        for (final e in saved.entries) {
          _photos.putIfAbsent(e.key, () => e.value);
        }
        final snap = state.snapshot;
        if (snap != null) state = state.copyWith(snapshot: _withPhotos(snap));
      }, onError: (Object _) {}),
    );
    final detector = ref.read(drivingDetectorProvider);
    _subs.add(
      detector.events.listen((e) {
        if (e == 'action') {
          unawaited(_handleLaunchAction());
        } else if (e == 'stopped') {
          // The server already knows I'm not available: show it at once
          // (the car disconnected, "Stop" on the notification).
          unawaited(_loadDriving());
          unawaited(refresh());
        } else {
          // The background service updates the server; catch up shortly.
          unawaited(_loadDriving());
          Timer(const Duration(seconds: 2), refresh);
        }
      }),
    );
    _subs.add(
      _backend.changes.listen((_) {
        _debounce?.cancel();
        // Behind other apps: changes are gathered for 10 seconds (one
        // refresh instead of many); on screen at once.
        _debounce = Timer(
          _foreground
              ? const Duration(milliseconds: 300)
              : const Duration(seconds: 10),
          refresh,
        );
      }),
    );
    _subs.add(
      _backend.liveStatus.listen((s) {
        if (ref.mounted) state = state.copyWith(live: s);
      }),
    );
    // Safety net when realtime is down: refresh every 10s while something is
    // going on, every minute otherwise; also notice my own expiry promptly.
    _ticker = Timer.periodic(const Duration(seconds: 5), (_) => _onTick());
    // Waiting for an answer: look every 2 seconds, so each step shows at
    // once even when instant updates are down (D-129).
    _fastTicker = Timer.periodic(const Duration(seconds: 2), (_) {
      if (_foreground && !_refreshing && waitingOffer(state, _now()) != null) {
        refresh();
      }
    });
    try {
      _lifecycle = AppLifecycleListener(
        onResume: _onResume,
        onStateChange: _onLifecycle,
      );
      unawaited(checkForUpdate());
    } catch (_) {
      // No binding (pure unit tests).
    }

    _startWatch = Stopwatch()..start();
    try {
      await _backend.start();
    } on RealBackendException catch (e) {
      _setError(e.code);
    }
    if (!ref.mounted) return;
    if (_backend.userId == null) {
      state = state.copyWith(phase: RealPhase.signedOut);
      unawaited(_inviteFromInstall());
      return;
    }
    // Open at once with what this phone saved last time; the server's
    // answer replaces it (owner: the loading screen took too long).
    final saved = _loadSnapCache(_backend.userId!);
    if (saved != null) {
      state = state.copyWith(
        snapshot: saved,
        cached: true,
        phase: RealPhase.ready,
      );
    }
    await refresh();
    if (!ref.mounted) return;
    if (state.lastError == 'no_profile' &&
        (state.snapshot == null || state.cached)) {
      _store.setString(_snapCacheKey, null);
      state = RealState(phase: RealPhase.signedOut, prefs: state.prefs);
      return;
    }
    // Known account but offline: still show the app (it retries).
    state = state.copyWith(phase: RealPhase.ready);
    _afterReady();
  }

  /// Everything that follows a known account on this phone (opening the
  /// app, or coming back with Google).
  void _afterReady() {
    unawaited(_backend.touchSeen().catchError((Object _) {}));
    unawaited(flushCrashes());
    if (state.serverSchema == null) unawaited(_checkSchema());
    unawaited(_loadPhone());
    unawaited(_loadDriving());
    unawaited(_handleLaunchAction());
    unawaited(_maybeSyncContacts());
    unawaited(_ensureDevice());
    unawaited(_ensurePushToken());
    unawaited(_ensurePresets(thenRefresh: true));
    _openPendingInvite();
  }

  void _onTick() {
    if (state.phase != RealPhase.ready) return;
    _tick++;
    if (_foreground) unawaited(checkForUpdate());
    final now = _now();
    final mine = state.snapshot?.mine;
    // My time just ran out: refresh once for it (the server removes the
    // row within a minute; no need to ask every 5 seconds until then).
    final myExpired =
        mine != null &&
        !mine.isActiveAt(now) &&
        _expiryRefreshed != mine.expiresAt;
    if (myExpired) _expiryRefreshed = mine.expiresAt;
    final busy =
        myActiveAvailability(state, now) != null ||
        waitingOffer(state, now) != null;
    // Behind other apps the phone's own service and push notifications do
    // the work (questions, calls); the app itself looks only every 2
    // minutes, so the small free server isn't asked by every pocket
    // (owner, 2026-11-08). On screen: as before.
    final every = !_foreground
        ? 24
        : busy || state.live != LiveStatus.connected
        ? 2
        // The quiet ring was checked on this connection: anything new rings.
        : 12;
    if (myExpired || _tick % every == 0) refresh();
    // Instant updates stopped: try again (at most once a minute).
    if (state.live == LiveStatus.error && _foreground) _reconnectLive();
    checkWaiting();
    // A call screen left open (the call was taken on the phone and the
    // screen forgotten): once I'm back in the app 20 minutes after it
    // started, it moves on to "when again?", so new questions can show
    // again. Never while the app is behind the phone call itself.
    final call = state.call;
    if (call != null &&
        _foreground &&
        const {
          CallStage.waitingForTheirCall,
          CallStage.dialed,
        }.contains(state.callStage) &&
        now.difference(call.startedAt) > const Duration(minutes: 20)) {
      finishCall();
    }
  }

  /// Tests: one tick of the 5-second timer.
  @visibleForTesting
  void debugTick() => _onTick();

  /// How long I wait for the other side after my "yes" before giving up.
  static const waitLimit = Duration(seconds: 30);

  /// A quick connect whose countdown ended this long ago without a call
  /// doesn't start any more (same as the server).
  static const _quickStale = Duration(minutes: 2);

  /// Seconds left before I stop waiting for [offer] (the waiting screen's
  /// countdown); null when not known.
  int? waitSecondsLeft(RealOffer offer, DateTime now) {
    final since = _waitingSince[offer.id];
    if (since == null) return null;
    final left = waitLimit - now.difference(since);
    return left.isNegative ? 0 : (left.inMilliseconds / 1000).ceil();
  }

  /// Runs every 5 seconds (public for tests).
  @visibleForTesting
  void checkWaiting() {
    final now = _now();
    final w = waitingOffer(state, now);
    if (w == null || _handled.contains(w.id) || _givingUp.contains(w.id)) {
      return;
    }
    // Behind other apps (e.g. "Talk" tapped on the notification): the
    // wait counts only while the app is open, never withdrawing my yes
    // unseen.
    if (!_foreground) {
      _waitingSince[w.id] = now;
      return;
    }
    final since = _waitingSince.putIfAbsent(w.id, () => now);
    if (now.difference(since) >= waitLimit) unawaited(_giveUpWaiting(w));
  }

  /// No answer in time: withdraw my "yes" (the other side's question
  /// disappears too) and say so gently.
  Future<void> _giveUpWaiting(RealOffer offer) async {
    if (!_givingUp.add(offer.id)) return;
    try {
      final answer = await _backend.answerOffer(offer.id, accept: false);
      if (!ref.mounted) return;
      // They said yes at the same moment: the call goes on as usual.
      if (answer.status == OfferStatus.accepted) return;
      _dropLocalAnswer(offer.id);
      if (answer.status == OfferStatus.declined) {
        // Maybe they pressed "I'll get back to you": then that is what I
        // hear (the refresh after this shows it), not "no answer".
        await refresh();
        if (!ref.mounted) return;
        final o = state.snapshot?.offers
            .where((x) => x.id == offer.id)
            .firstOrNull;
        if (o?.laterFrom != null && o!.laterFrom != state.myId) return;
      }
      _markHandled(offer.id);
      _event('wait_timeout');
      _notify(RealNoticeKind.noAnswer);
      if (_driving(_now())) _speak(_l.realNoAnswer);
    } on RealBackendException catch (e) {
      _setError(e.code);
    } finally {
      // Kept until here, so the next 5-second check can't give up twice.
      try {
        if (ref.mounted) await refresh();
      } finally {
        _givingUp.remove(offer.id);
      }
    }
  }

  void _dropLocalAnswer(String id) {
    if (!state.localAnswers.containsKey(id)) return;
    state = state.copyWith(localAnswers: {...state.localAnswers}..remove(id));
  }

  /// Behind other apps for a minute: the live line closes (owner, D-173).
  Timer? _pauseLiveTimer;
  var _livePaused = false;

  /// How long behind other apps before the live line closes (tests).
  @visibleForTesting
  static Duration pauseLiveAfter = const Duration(minutes: 1);

  /// Never while something is going on (waiting for an answer, a call):
  /// then it waits for another round.
  void _armPauseLive() {
    _pauseLiveTimer ??= Timer(pauseLiveAfter, () {
      _pauseLiveTimer = null;
      if (_foreground || !ref.mounted) return;
      if (state.call != null || waitingOffer(state, _now()) != null) {
        _armPauseLive();
        return;
      }
      _livePaused = true;
      unawaited(_quietly(_backend.pauseLive));
    });
  }

  void _onLifecycle(AppLifecycleState s) {
    _foreground =
        s == AppLifecycleState.resumed || s == AppLifecycleState.inactive;
    if (_foreground) {
      _pauseLiveTimer?.cancel();
      _pauseLiveTimer = null;
    } else {
      _armPauseLive();
    }
    // Behind another app or locked: no hidden question and no open
    // microphone — the notification takes over there (D-111).
    if (!_foreground && _voiceAsking && ref.mounted) _stopVoice();
  }

  /// Tests: the app goes behind another app / comes back.
  @visibleForTesting
  void debugLifecycle(AppLifecycleState s) {
    _onLifecycle(s);
    if (s == AppLifecycleState.resumed) _onResume();
  }

  DateTime? _lastReconnect;

  void _reconnectLive() {
    final now = DateTime.now();
    if (_lastReconnect != null &&
        now.difference(_lastReconnect!) < const Duration(minutes: 1)) {
      return;
    }
    _lastReconnect = now;
    unawaited(_quietly(_backend.reconnectLive));
  }

  void _onResume() {
    unawaited(checkForUpdate());
    if (_livePaused) {
      _livePaused = false;
      unawaited(_quietly(_backend.reconnectLive));
    }
    if (state.phase != RealPhase.ready) return;
    // Back from the phone call → ask how it went (and I'm free again).
    if (state.callStage == CallStage.dialed) unawaited(_backFromCall());
    if (state.myPhone == null) unawaited(_loadPhone());
    // First what opened the app (a question to ask aloud at once), then
    // the fresh data.
    unawaited(_handleLaunchAction());
    unawaited(_refreshAndRewatch());
    unawaited(_backend.touchSeen().catchError((Object _) {}));
    unawaited(_ensurePushToken());
    // New people from my contacts (at most twice a day).
    unawaited(_maybeSyncContacts());
  }

  // ------------------------------------------------------------ auto driving

  Future<void> _checkSchema() async {
    try {
      final v = await _backend.schemaVersion();
      if (ref.mounted) state = state.copyWith(serverSchema: v);
    } on RealBackendException {
      // Checked again on the next refresh.
    }
  }

  /// "Delete what was synced from my contacts" (connections stay).
  Future<void> clearContacts() async {
    await _run(() async {
      await _backend.clearContactHashes();
      await _store.setString(_contactsSyncKey, null);
      await _store.setString(_localNamesKey, null);
      // Don't upload them again by itself (a manual search turns it back on).
      await _store.setString(_contactsOffKey, 'on');
      _notify(RealNoticeKind.saved);
    });
  }

  // ------------------------------------------------------------ routine hint

  static const _freeLogKey = 'real.freeLog.v1';
  static const _hintNoKey = 'real.routineHintNo.v1';

  List<(DateTime, AvailabilityMode)> _freeLog() {
    try {
      final raw = _store.getString(_freeLogKey);
      if (raw == null) return [];
      return [
        for (final e in jsonDecode(raw) as List)
          (
            DateTime.parse((e as List)[0] as String),
            AvailabilityMode.values.byName(e[1] as String),
          ),
      ];
    } catch (_) {
      return [];
    }
  }

  /// Only on this phone: when I marked myself free (for a routine hint).
  void _logFree(AvailabilityMode mode) {
    final now = _now();
    final keep = [
      for (final e in _freeLog())
        if (now.difference(e.$1) < const Duration(days: 35)) e,
      (now, mode),
    ];
    _store.setString(
      _freeLogKey,
      jsonEncode([
        for (final e in keep) [e.$1.toIso8601String(), e.$2.name],
      ]),
    );
  }

  Set<String> _hintNo() {
    try {
      return {
        ...(jsonDecode(_store.getString(_hintNoKey) ?? '[]') as List)
            .cast<String>(),
      };
    } catch (_) {
      return {};
    }
  }

  /// "Usually free on Sundays around 17:30 — make it a routine?"
  RoutineSuggestion? routineSuggestion(DateTime now) => suggestRoutine(
    log: _freeLog(),
    routines: state.routines,
    dismissed: _hintNo(),
    now: now,
  );

  Future<void> acceptRoutineSuggestion(RoutineSuggestion r) async {
    await saveRoutines([
      ...state.routines,
      Routine(
        id: _now().microsecondsSinceEpoch.toString(),
        weekdays: {r.weekday},
        minuteOfDay: r.minuteOfDay,
        durationMinutes: 30,
        mode: r.mode,
      ),
    ]);
  }

  void dismissRoutineSuggestion(RoutineSuggestion r) {
    _store.setString(_hintNoKey, jsonEncode([..._hintNo(), r.key]));
    state = state.copyWith();
  }

  // ------------------------------------------------------------ app update

  DateTime? _lastUpdateCheck;

  /// Is a newer version published? At start, on return and while the app
  /// is open — every 30 minutes until one is found (Google Play often
  /// learns about a new version a while after the app started).
  Future<void> checkForUpdate({bool force = false}) async {
    final mine = ref.read(appBuildProvider);
    if (mine == null) return;
    if (!force && state.newBuild != null) return;
    final now = _now();
    if (!force &&
        _lastUpdateCheck != null &&
        now.difference(_lastUpdateCheck!) < const Duration(minutes: 30)) {
      return;
    }
    _lastUpdateCheck = now;
    final latest = await ref.read(updateCheckerProvider).latestBuild();
    if (!ref.mounted || latest == null) return;
    if (latest > mine) state = state.copyWith(newBuild: latest);
  }

  // ------------------------------------------------------------ admin

  /// The owner's code opens the test tab and the other tools on this phone.
  /// The owner's code — checked only by the server (the app holds no copy
  /// of it, D-093). True = this account is the owner.
  Future<bool> unlockAdmin(String code) async {
    final trimmed = code.trim();
    if (trimmed.isEmpty) return false;
    bool ok;
    try {
      ok = await _backend.claimOwner(trimmed);
    } on RealBackendException catch (e) {
      _setError(e.code, show: true);
      return false;
    }
    if (!ok || !ref.mounted) return false;
    _store.setString(_adminKey, 'on');
    state = state.copyWith(admin: true);
    return true;
  }

  void lockAdmin() {
    _store.setString(_adminKey, null);
    state = state.copyWith(admin: false);
  }

  // ------------------------------------------------------------ first run

  /// "Let's see who of your people is already here" → contacts.
  var _findingPeople = false;

  Future<void> firstRunFindPeople() async {
    // A second tap while the phone asks / reads the contacts: one search.
    if (_findingPeople) return;
    _findingPeople = true;
    try {
      await syncContacts(quiet: true);
      markMatchesSeen();
      _setFirstRun(FirstRunStep.result);
    } finally {
      _findingPeople = false;
    }
  }

  /// [from]: the step the button belongs to — a second quick tap (now on
  /// the next step) is ignored instead of skipping that step too.
  void firstRunNext({FirstRunStep? from}) {
    if (from != null && state.firstRun != from) return;
    // Past the permissions step: no "before we start…" note again later.
    if (state.firstRun == FirstRunStep.permissions) {
      markPermissionIntroShown();
      // Just asked about all of them: not again on Home.
      _markPermsAsked();
      // New here: nothing is "new" yet.
      _store.setString(_whatsNewKey, _whatsNewId);
    }
    _firstRunAdvance();
  }

  void _firstRunAdvance() => _setFirstRun(switch (state.firstRun) {
    FirstRunStep.photo => FirstRunStep.contacts,
    FirstRunStep.contacts => FirstRunStep.result,
    FirstRunStep.result => FirstRunStep.routine,
    FirstRunStep.routine => FirstRunStep.permissions,
    // Automatic availability on by default, then the car (owner, D-161).
    FirstRunStep.permissions =>
      state.driving.supported ? FirstRunStep.car : FirstRunStep.magic,
    FirstRunStep.car => FirstRunStep.magic,
    _ => null,
  });

  /// First steps: "when are you usually on the road?" → routines Sun–Thu
  /// (availability turns on by itself then; editable in settings).
  /// [morning] / [evening]: minute of the day, or null = not picked.
  Future<void> firstRunRoutines({int? morning, int? evening}) async {
    // A second quick tap: no second set of routines, no skipped step.
    if (state.firstRun != FirstRunStep.routine || _stepBusy) return;
    _stepBusy = true;
    try {
      await _firstRunRoutines(morning: morning, evening: evening);
    } finally {
      _stepBusy = false;
    }
  }

  /// One first step's work at a time (the buttons only grey out later).
  var _stepBusy = false;

  Future<void> _firstRunRoutines({int? morning, int? evening}) async {
    final workdays = {7, 1, 2, 3, 4}; // Sun–Thu
    final now = _now().microsecondsSinceEpoch;
    final picked = [
      if (morning != null)
        Routine(
          id: 'r$now-m',
          name: _l.routineNameToWork,
          weekdays: workdays,
          minuteOfDay: morning,
          durationMinutes: 30,
          mode: AvailabilityMode.driving,
        ),
      if (evening != null)
        Routine(
          id: 'r$now-e',
          name: _l.routineNameHome,
          weekdays: workdays,
          minuteOfDay: evening,
          durationMinutes: 30,
          mode: AvailabilityMode.driving,
        ),
    ];
    if (picked.isNotEmpty) {
      await saveRoutines([...state.routines, ...picked]);
      _event('onboarding_routine');
    }
    firstRunNext(from: FirstRunStep.routine);
  }

  void _setFirstRun(FirstRunStep? step) {
    if (!ref.mounted) return;
    if (step == null && state.firstRun != null) _event('onboarding_completed');
    _store.setString(_firstRunKey, step?.name);
    state = state.copyWith(firstRun: step);
  }

  // ------------------------------------------------------------ talk intent

  /// "I'd like to talk with them" — quietly; they are never told. When both
  /// are free later, they are offered first.
  Future<void> setTalkIntent(RealProfile friend, TalkIntentSpan span) async {
    final now = _now();
    final until = switch (span) {
      TalkIntentSpan.today => DateTime(now.year, now.month, now.day + 1),
      TalkIntentSpan.week => now.add(const Duration(days: 7)),
      TalkIntentSpan.always => null,
    };
    await _run(() => _backend.setTalkIntent(friend.id, until));
    _event('talk_intent_created');
    await refresh();
  }

  Future<void> clearTalkIntent(RealProfile friend) async {
    await _run(() => _backend.clearTalkIntent(friend.id));
    await refresh();
  }

  // ------------------------------------------------------------ direct call

  Future<void> _loadDirectCall() async {
    final ok = await ref.read(phoneDialerProvider).canCallDirectly();
    if (ref.mounted) state = state.copyWith(directCall: ok);
  }

  /// What the phone already allows (asks nothing).
  Future<PhonePermissions> phonePermissions() async {
    await _loadDriving();
    final mic = await ref.read(voiceServiceProvider).micAllowed();
    final d = state.driving;
    return PhonePermissions(
      supported: d.supported,
      notifications: d.notifications,
      calls: state.directCall == true,
      mic: mic,
      background: d.background,
      autoDriving: d.enabled,
      fullScreen: d.fullScreen,
    );
  }

  /// One permission now (a calm moment, never in the middle of a drive).
  Future<void> askPermission(PhonePermission p) async {
    final detector = ref.read(drivingDetectorProvider);
    switch (p) {
      case PhonePermission.notifications:
        await detector.requestNotificationPermission();
      case PhonePermission.calls:
        await askDirectCall();
      case PhonePermission.mic:
        await ref.read(voiceServiceProvider).prepare();
      case PhonePermission.background:
        await allowBackground();
      case PhonePermission.fullScreen:
        await detector.allowFullScreen();
    }
    await _loadDriving();
  }

  /// "Allow all": the ones still missing, one after the other.
  Future<void> askAllPermissions() async {
    final now = await phonePermissions();
    for (final p in PhonePermission.values) {
      if (!now.has(p)) await askPermission(p);
    }
  }

  /// Ask for direct calls now (a calm moment), so later a call starts at once.
  Future<bool> askDirectCall() async {
    final ok = await ref.read(phoneDialerProvider).requestDirectCall();
    if (!ref.mounted) return ok;
    state = state.copyWith(directCall: ok);
    return ok;
  }

  /// Calls always start at once when both said yes (owner decision D-075).
  /// Until Android's "phone calls" permission is given, "I'm free" asks
  /// for it (before any offer shows up); Android itself stops asking after
  /// the user declined twice — then the dialer opens with the number.
  Future<void> _maybeAskDirectCall() async {
    // Right after joining it isn't known yet.
    if (state.directCall == null) await _loadDirectCall();
    if (!ref.mounted || state.directCall != false) return;
    await askDirectCall();
  }

  static const _widgetTipKey = 'real.widgetTip.v1';

  /// Once: the home-screen button / quick tile exist (Android).
  bool get showWidgetTip =>
      state.driving.supported && _store.getString(_widgetTipKey) == null;

  void dismissWidgetTip() {
    _store.setString(_widgetTipKey, 'seen');
    state = state.copyWith();
  }

  // ------------------------------------------------------------ address (1.2.2)

  static const _genderAskedKey = 'real.genderAsked.v1';

  /// Once on Home (owner, 2026-11-11): "when can friends reach you on a
  /// drive?" — any choice or ✕ ends it.
  static const _tripQuietCardKey = 'real.tripQuietCard.v1';

  bool get showTripQuietCard =>
      (state.snapshot?.friends.isNotEmpty ?? false) &&
      state.firstRun == null &&
      _store.getString(_tripQuietCardKey) == null;

  void dismissTripQuietCard() {
    _store.setString(_tripQuietCardKey, 'seen');
    state = state.copyWith();
  }

  /// Joined before the question: ask once on Home (any answer or ✕ ends it).
  bool get showGenderCard =>
      state.snapshot?.me.gender == Gender.unspecified &&
      state.firstRun == null &&
      _store.getString(_genderAskedKey) == null;

  void dismissGenderCard() {
    _store.setString(_genderAskedKey, 'yes');
    state = state.copyWith();
  }

  /// "אתה" / "את" / doesn't matter — only the wording changes.
  Future<void> setMyGender(Gender g) async {
    await _store.setString(_genderAskedKey, 'yes');
    final me = state.snapshot?.me;
    if (me == null) return;
    await updateProfile(me.name, g);
  }

  // ------------------------------------------------------------ growth (1.2.1)

  static const _lonelyDriveKey = 'real.lonelyDrive.v1';
  static const _driveInviteKey = 'real.driveInvite.v1';

  /// Driving and no friend free: remembered, for "invite someone for next
  /// time" after the trip.
  void _noteLonelyDrive(DateTime now) {
    if (!isRealDriving(state, now)) return;
    if (freeFriends(state, now).isNotEmpty) return;
    _store.setString(_lonelyDriveKey, now.toIso8601String());
  }

  /// After a trip where no friend was free (and no talk since): "who would
  /// you call in traffic? invite them". Not while driving (no typing then);
  /// at most once in 3 days.
  bool showDriveInvite(DateTime now) {
    if (isRealDriving(state, now)) return false;
    final lonely = DateTime.tryParse(_store.getString(_lonelyDriveKey) ?? '');
    if (lonely == null || now.difference(lonely).inHours >= 3) return false;
    final talks = state.snapshot?.talks ?? const [];
    if (talks.any((t) => t.$2.isAfter(lonely))) return false;
    final last = DateTime.tryParse(_store.getString(_driveInviteKey) ?? '');
    return last == null || now.difference(last).inDays >= 3;
  }

  void dismissDriveInvite() {
    _store.setString(_driveInviteKey, _now().toIso8601String());
    state = state.copyWith();
  }

  static const _bgTipKey = 'real.backgroundTip.v1';
  static const _usedFreeKey = 'real.usedFree.v1';
  static const _micTipKey = 'real.micTip.v1';

  /// Battery saving may stop the background service: ask once, but only
  /// people who use it (auto driving, routines, or "I'm free" before).
  bool get showBackgroundTip =>
      state.driving.supported &&
      !state.driving.background &&
      _store.getString(_bgTipKey) == null &&
      (state.driving.enabled ||
          state.routines.isNotEmpty ||
          _store.getString(_usedFreeKey) != null);

  /// Settings → "Notifications": the phone's own switch (re-read on return).
  Future<void> openNotificationSettings() =>
      ref.read(drivingDetectorProvider).openNotificationSettings();

  Future<void> allowBackground() async {
    await ref.read(drivingDetectorProvider).allowBackground();
    // The answer is read again when the app comes back (on resume).
  }

  void dismissBackgroundTip() {
    _store.setString(_bgTipKey, 'dismissed');
    state = state.copyWith();
  }

  /// Contacts were searched before (then "My people" shows a small button).
  bool get contactsSynced => _store.getString(_contactsSyncKey) != null;

  Future<void> _loadDriving() async {
    unawaited(_loadDirectCall());
    final detector = ref.read(drivingDetectorProvider);
    final st = await detector.status();
    if (!ref.mounted) return;
    // Keep the notification texts current after app updates.
    if (st.configured && !state.driving.configured) {
      unawaited(detector.updateTexts(_nativeTexts()));
    }
    state = state.copyWith(driving: st);
  }

  /// Turn on automatic driving availability (opt-in). Asks for the
  /// "physical activity" permission (and notifications).
  Future<bool> enableAutoDriving() async {
    final detector = ref.read(drivingDetectorProvider);
    if (!await detector.requestPermission()) {
      _notify(RealNoticeKind.autoDrivingNoPermission);
      await _loadDriving();
      return false;
    }
    var ok = false;
    await _run(() async {
      final token = await _backend.createDeviceToken();
      ok = await detector.enable(
        url: BackendConfig.supabaseUrl,
        key: BackendConfig.supabaseAnonKey,
        token: token,
        minutes: 120,
        texts: _nativeTexts(),
      );
    });
    // Voice answers on the road: the microphone question comes now.
    if (ok && state.prefs.voice) await ref.read(voiceServiceProvider).prepare();
    _notify(
      ok ? RealNoticeKind.autoDrivingOn : RealNoticeKind.autoDrivingFailed,
    );
    await _loadDriving();
    return ok;
  }

  /// Texts for the Android notifications (Hebrew lives in the ARB file).
  Map<String, String> _nativeTexts() => {
    // The car's voice speaks the app's language (1.2.3).
    'ttsLang': _locale.languageCode == 'en' ? 'en-US' : 'he-IL',
    // Minutes of quiet at a trip's start ("on the way" waits for them).
    'tripQuietMin': '${state.snapshot?.tripQuietMinutes ?? 5}',
    'channelStatus': _l.realNotifChannelStatus,
    'channelOffers': _l.realNotifChannelOffers,
    'channelTalk': _l.realNotifChannelTalk,
    // "X is on the way" (D-119).
    'channelTrip': _l.tripNotifChannel,
    'tripTitle': _l.tripNotifTitle('{name}'),
    'tripBody': _l.tripNotifBody,
    'tripTalk': _l.tripNotifTalk,
    'pushTestTitle': _l.pushTestTitle,
    // News (D-120): a new version, notes for the owners.
    'channelNews': _l.notifChannelNews,
    'ownerFeedback': _l.ownerNotifFeedback,
    'ownerCrash': _l.ownerNotifCrash,
    'ownerUser': _l.ownerNotifUser('{name}'),
    'versionTitle': _l.versionNotifTitle,
    'versionBody': _l.versionNotifBody,
    // The "who's free now" widget (D-133).
    'widgetTitle': _l.widgetTitle,
    'widgetEmpty': _l.widgetEmpty,
    'widgetBusy': _l.inCall,
    'widgetLeft': _l.widgetLeft('{m}'),
    'widgetMode_driving': _l.modeDriving,
    'widgetMode_walking': _l.modeWalking,
    'widgetMode_breakTime': _l.modeBreak,
    'widgetMode_free': '',
    // "X tried to reach you" (D-121), by their gender.
    'missedTitleF': _l.missedNotifTitle('{name}', 'female'),
    'missedTitleM': _l.missedNotifTitle('{name}', 'male'),
    'missedTitleO': _l.missedNotifTitle('{name}', 'other'),
    'missedBody': _l.missedNotifBody,
    // The weekly summary (1.2.1).
    'weeklyTitle': _l.weeklyNotifTitle('{people}', '{talks}'),
    'weeklyBody': _l.weeklyNotifBody,
    'statusTitle': _l.realNotifStatusTitle,
    'statusBody': _l.realNotifStatusBody,
    'stop': _l.driverStop,
    'offerTitle': _l.realOfferTitle('{name}', 'other'),
    'directTitle': _l.directTitle('{name}'),
    'voiceDirect': _l.voiceDirect('{name}'),
    'offerBody': _l.realOfferNote,
    'talk': _l.realTalkNow,
    'notNow': _l.realNotNow,
    'voiceOffer': _l.realVoiceOffer('{name}', 'other'),
    'quickTitle': _l.realQuickConnecting('{name}'),
    'quickBody': _l.realQuickConnectingBody,
    'cancel': _l.cancel,
    'publicOffer': _l.realNotifPublic,
    'bgFailedTitle': _l.realBgFailedTitle,
    'bgFailedBody': _l.realBgFailedBody,
    'voiceQuick': _l.realVoiceQuick('{name}'),
    'manualTitle': _l.realNotifManualTitle,
    'quickOff': _l.realQuickOff,
    'quickOn': _l.realQuickOn,
    'tileLabel': 'DriveBond',
    'routineTitle': _l.realRoutineNotifTitle,
    'routineBody': _l.realRoutineNotifBody,
    // The routine asks first when Android won't start the watcher by itself.
    'routineAskTitle': _l.routineAskTitle,
    'routineAskBody': _l.routineAskBody('{minutes}'),
    'routineAskYes': _l.routineAskYes,
    'manualBody': _l.realNotifManualBody,
    // Background: "yes" can't be heard there — say how to answer (D-111).
    'bgVoiceOffer': _l.bgVoiceOffer('{name}'),
    'bgVoiceDirect': _l.bgVoiceDirect('{name}'),
    'publicOfferTalk': _l.notifPublicTalk,
    'answeredTheyCall': _l.answeredTheyCall('{name}'),
    'answeredYouCall': _l.answeredYouCall('{name}'),
    'answeredWaiting': _l.answeredWaiting('{name}'),
    'answeredMissed': _l.answeredMissed,
    'answeredRetry': _l.answeredRetry,
    'voiceYouCall': _l.voiceYouCall('{name}'),
  };

  /// Background notifications need this phone's device token. Created once.
  Future<void> _ensureDevice() => _ensuringDevice ??= _ensureDeviceOnce()
      .whenComplete(() => _ensuringDevice = null);
  Future<void>? _ensuringDevice;

  Future<void> _ensureDeviceOnce() async {
    final detector = ref.read(drivingDetectorProvider);
    final st = await detector.status();
    if (!st.supported || st.configured || !ref.mounted) return;
    try {
      final token = await _backend.createDeviceToken();
      if (!ref.mounted) return;
      await detector.configure(
        url: BackendConfig.supabaseUrl,
        key: BackendConfig.supabaseAnonKey,
        token: token,
        texts: _nativeTexts(),
      );
      await detector.setNames(_localNames);
    } on RealBackendException {
      // Try again next start.
    }
  }

  /// While I'm free: a small notification watches for friends, even when
  /// the app is closed (until my availability ends).
  Future<void> _watchWhileFree({bool ask = true}) async {
    final mine = myActiveAvailability(state, _now());
    if (mine == null || mine.auto) return;
    final detector = ref.read(drivingDetectorProvider);
    // Asking the phone for its status also sends a "stop" still owed from
    // before — which would end what I just started. Starting voids it, so
    // straight to it when this phone is already set up.
    if (!state.driving.configured) await _ensureDevice();
    if (ask) await detector.requestNotificationPermission();
    final tripOnly = _store.getString(_tripOnlyKey);
    await detector.startAvailable(
      // The background service goes by the phone's own clock.
      mine.expiresAt.subtract(_backend.clockOffset),
      endWithTrip: tripOnly == mine.startedAt.toIso8601String(),
      driving: mine.mode == AvailabilityMode.driving,
    );
  }

  /// Back in the app: catch up; and if I'm free but the background watcher
  /// isn't running (Android stopped it), start it again — quietly.
  Future<void> _refreshAndRewatch() async {
    await refresh();
    if (!ref.mounted) return;
    // No answer from the server: what I see may be old ("free" from before
    // the car disconnected) — never start watching on that.
    final fresh = !_passing(state.lastError);
    // Back in the app: instant updates may have stopped meanwhile (while
    // "connecting", the library is already rejoining them by itself).
    if (state.live == LiveStatus.error) _reconnectLive();
    await _loadDriving();
    if (!ref.mounted) return;
    final d = state.driving;
    final mine = myActiveAvailability(state, _now());
    if (fresh &&
        !d.stopping &&
        mine != null &&
        !mine.auto &&
        d.configured &&
        !d.watching &&
        !d.inVehicle) {
      await _watchWhileFree(ask: false);
    }
  }

  Future<void> disableAutoDriving() async {
    // Detection off. The device token stays: it also brings "X is free"
    // notifications whenever I mark myself free.
    await ref.read(drivingDetectorProvider).disable();
    _notify(RealNoticeKind.autoDrivingOff);
    await _loadDriving();
    await refresh();
  }

  /// Sign-up: automatic availability (on unless declined) and the cars
  /// (owner, D-161), then on.
  Future<void> firstRunCar({
    required bool auto,
    List<(String, String)> cars = const [],
  }) async {
    if (state.firstRun != FirstRunStep.car || _stepBusy) return;
    _stepBusy = true;
    try {
      await _firstRunCar(auto: auto, cars: cars);
    } finally {
      _stepBusy = false;
    }
  }

  Future<void> _firstRunCar({
    required bool auto,
    List<(String, String)> cars = const [],
  }) async {
    if (auto && !state.driving.enabled) {
      final ok = await enableAutoDriving();
      if (ok && cars.isNotEmpty) await setCars(cars);
    } else if (auto && cars.isNotEmpty) {
      await setCars(cars);
    } else if (!auto && state.driving.enabled) {
      // Turned off here: off, even if it was on before (review D-164).
      await disableAutoDriving();
    }
    if (ref.mounted) firstRunNext(from: FirstRunStep.car);
  }

  /// Paired Bluetooth devices, to pick the cars.
  Future<List<(String, String)>> carCandidates() =>
      ref.read(drivingDetectorProvider).bondedDevices();

  /// The cars' Bluetooth (address, name) as an extra trip signal; several
  /// cars are fine (turns automatic driving availability on if it was off).
  Future<void> setCars(List<(String, String)> cars) async {
    if (!state.driving.enabled && cars.isNotEmpty) {
      final ok = await enableAutoDriving();
      if (!ok) return;
    }
    await ref.read(drivingDetectorProvider).setCars(cars);
    await _loadDriving();
    _notify(RealNoticeKind.saved);
  }

  /// Developer tools: pretend a trip started / ended.
  Future<void> simulateTrip({required bool enter}) =>
      ref.read(drivingDetectorProvider).simulate(enter: enter);

  /// "Talk now" on a driving notification → answer yes in the app.
  Future<void> _handleLaunchAction() async {
    if (state.phase != RealPhase.ready) return;
    final action = await ref.read(drivingDetectorProvider).takeLaunchAction();
    if (action == null || !ref.mounted) return;
    // Opened on the screen by a question while driving: ask aloud right
    // away with the name we have — no waiting for the server (D-138).
    final name = action.name;
    if (action.wake &&
        name != null &&
        action.kind != 'quick' &&
        action.offerId != _spokenOfferId &&
        _foreground &&
        state.prefs.voice) {
      _spokenOfferId = action.offerId;
      final question = action.kind == 'direct'
          ? _l.voiceDirect(name)
          : _l.realVoiceOffer(name, 'other');
      unawaited(_askAloud(action.offerId, question));
    }
    await refresh();
    // "Talk" on "X is on the way": my tap is my yes — ask them now (free
    // for 30 minutes first, like tapping a free friend).
    if (action.askFriend case final id?) {
      final friend = state.snapshot?.friend(id);
      if (friend == null || !ref.mounted) return;
      await tapFriend(friend);
      return;
    }
    if (!action.accept || !ref.mounted) return;
    RealOffer? find() =>
        state.snapshot?.offers.where((o) => o.id == action.offerId).firstOrNull;
    var offer = find();
    if (offer == null) {
      // Bad reception or a just-made question: look once more.
      await Future<void>.delayed(const Duration(seconds: 2));
      if (!ref.mounted) return;
      await refresh();
      if (!ref.mounted) return;
      offer = find();
    }
    if (offer == null) {
      // Still not here: the tap was a "yes" — tell the server directly (it
      // checks the question is real and still open); the call follows.
      await _quietly(() => _backend.answerOffer(action.offerId, accept: true));
      if (ref.mounted) await refresh();
      return;
    }
    if (offer.status == OfferStatus.pending &&
        _myAnswer(state, offer) == null) {
      await respond(offer, accept: true);
    }
  }

  // ------------------------------------------------------------ account

  Future<void> signIn(String name, Gender gender, {String? phone}) async {
    if (state.busy) return;
    state = state.copyWith(busy: true);
    try {
      await _backend.signIn(name, gender);
      // The account exists from here: even if the number fails to save
      // and the app is closed, the next start still shows the first
      // steps and keeps ⚡ waiting for the first talk.
      await _store.setString(_firstRunKey, FirstRunStep.photo.name);
      await _store.setString(_autoYesLockKey, 'locked');
      // Asked at sign-up (answered or skipped): no card later (1.2.2).
      await _store.setString(_genderAskedKey, 'yes');
      if (phone != null && phone.trim().isNotEmpty) {
        // Joining is complete only with the number saved (friends find
        // each other by it). On failure: stay here and try again.
        await _backend.setMyPhone(phone);
        state = state.copyWith(myPhone: normalizePhone(phone));
      }
      _phoneKnown = true;
      if (!ref.mounted) return;
      // First: a picture (optional), then my people.
      await _store.setString(_firstRunKey, FirstRunStep.photo.name);
      // New here: ⚡ auto-yes opens after the first talk (owner, D-161).
      await _store.setString(_autoYesLockKey, 'locked');
      _event('onboarding_started');
      state = state.copyWith(
        phase: RealPhase.ready,
        busy: false,
        firstRun: FirstRunStep.photo,
      );
      await _ensurePresets();
      await refresh();
      _openPendingInvite();
      unawaited(_ensureDevice());
      // Notifications from the first minute, not from the next start.
      unawaited(_ensurePushToken());
    } on RealBackendException catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(busy: false);
      _setError(e.code, show: true);
    }
  }

  // ------------------------------------------- one tap, "available to"

  /// "Available to…" (D-156): the groups I chose last time (remembered on
  /// this phone), or everyone except them. Empty and not except = everyone.
  ({List<String> ids, bool except}) get audience {
    try {
      final m = jsonDecode(_store.getString(_audienceKey) ?? '{}') as Map;
      final known = {for (final c in state.snapshot?.circles ?? []) c.id};
      return (
        ids: [
          for (final x in (m['ids'] as List? ?? const []))
            if (known.isEmpty || known.contains(x)) '$x',
        ],
        except: m['except'] == true,
      );
    } catch (_) {
      return (ids: const <String>[], except: false);
    }
  }

  /// Choose who sees I'm free: now (if I am) and next time.
  Future<void> setAudienceChoice(
    List<String> ids, {
    bool except = false,
  }) async {
    final before = _store.getString(_audienceKey);
    _store.setString(_audienceKey, jsonEncode({'ids': ids, 'except': except}));
    state = state.copyWith();
    // Shown only if the server knows it too (automatic trips use its copy).
    if (!await _run(() => _backend.setAudience(ids, except: except))) {
      _store.setString(_audienceKey, before);
      if (!ref.mounted) return;
      state = state.copyWith();
    }
    await refresh();
  }

  /// "I'm driving" / "I have time" (owner: one tap, 30 minutes; the time
  /// and the groups can be changed after).
  Future<bool> quickStart(AvailabilityMode mode, {int minutes = 30}) async {
    final a = audience;
    String? circle;
    final ok = await _run(() async {
      circle = await _backend.setAudience(a.ids, except: a.except);
    });
    if (!ok || !ref.mounted) return false;
    return startAvailability(mode, minutes, circleId: circle);
  }

  /// "Until when": a new end (also earlier), from the time sheet.
  Future<void> setUntil(DateTime until) async {
    await _run(() => _backend.setUntil(until));
    await refresh();
    if (ref.mounted) unawaited(_watchWhileFree());
  }

  /// Groups: "what changed" once, only for people who used groups before.
  bool get showGroupsNote {
    if (_store.getString(_groupsNoteKey) != null) return false;
    final snap = state.snapshot;
    return snap != null &&
        (snap.circles.any((c) => c.showModes != null) ||
            snap.othersModes != null);
  }

  void dismissGroupsNote() {
    _store.setString(_groupsNoteKey, 'seen');
    state = state.copyWith();
  }

  // ---------------------------------------------- yes automatically

  /// "Yes automatically while driving" (owner, D-153): friends with at
  /// least [min] stars who tap me (or say yes to me) are connected at once.
  Future<void> setAutoYes({bool? on, int? min}) async {
    await _run(() => _backend.setAutoYes(on: on, min: min));
    if (on != null) _event(on ? 'auto_yes_on' : 'auto_yes_off');
    await refresh();
  }

  /// Free to talk this many minutes after a trip starts (0–15, owner).
  Future<void> setTripQuiet(int minutes) async {
    await _store.setString(_tripQuietCardKey, 'seen');
    await _run(() => _backend.setTripQuiet(minutes.clamp(0, 15)));
    await refresh();
    // The phone tells friends "on the way" when the quiet minutes end.
    if (state.driving.configured && ref.mounted) {
      unawaited(ref.read(drivingDetectorProvider).updateTexts(_nativeTexts()));
    }
  }

  // ------------------------------------------------------------ Google

  GoogleAuth get _google => ref.read(googleAuthProvider);

  /// "Continue with Google" can be offered on this phone.
  bool get googleAvailable => _google.available;

  /// The Google account this DriveBond account is kept with (this phone
  /// only shows it), or null.
  String? get googleEmail =>
      _store.getString(_googleKey) ?? _backend.googleEmail;

  /// Home: a one-time card "keep your account with Google".
  bool get showGoogleCard =>
      googleAvailable &&
      state.phase == RealPhase.ready &&
      state.firstRun == null &&
      googleEmail == null &&
      _store.getString(_googleCardKey) == null;

  void dismissGoogleCard() {
    _store.setString(_googleCardKey, 'no');
    state = state.copyWith();
  }

  GoogleToken? _pendingGoogle;

  Future<GoogleToken?> _askGoogle() async {
    try {
      return await _google.signIn();
    } catch (_) {
      if (ref.mounted) _setError('google_failed', show: true);
      return null;
    }
  }

  /// Keep this account with Google (Settings / the Home card): same
  /// account, same friends. 'linked', 'taken' (that Google account already
  /// has a DriveBond account — [switchToGoogle] moves there), or null
  /// (closed / failed).
  Future<String?> connectGoogle() async {
    final t = await _askGoogle();
    if (t == null || !ref.mounted) return null;
    String? result;
    final ok = await _run(() async {
      result = await _backend.linkGoogle(t.idToken);
    });
    if (!ok || !ref.mounted) return null;
    if (result == 'linked') {
      if (t.email != null) _store.setString(_googleKey, t.email);
      _store.setString(_googleCardKey, 'done');
      _event('google_linked');
      _notify(RealNoticeKind.saved);
    } else {
      _pendingGoogle = t;
    }
    state = state.copyWith();
    return result;
  }

  /// Move this phone to the DriveBond account of that Google account (the
  /// one here is left, like signing out).
  Future<void> switchToGoogle() async {
    final t = _pendingGoogle;
    _pendingGoogle = null;
    if (t == null) return;
    final before = _backend.userId;
    // This phone's background access belongs to the account I'm leaving:
    // given up first (only that account can do it).
    try {
      await _backend.revokeDeviceTokens();
      final push = _store.getString(_pushKey)?.split('|').first;
      if (push != null) await _backend.forgetPushToken(push);
    } on RealBackendException {
      // Moving anyway.
    }
    if (!ref.mounted) return;
    state = state.copyWith(busy: true);
    bool known;
    try {
      // Signed in to Google first; this phone's data is cleared only once
      // that worked (review D-164: a failed move kept nothing).
      known = await _backend.signInWithGoogle(t.idToken);
    } on RealBackendException catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(busy: false);
      _setError(e.code, show: true);
      if (_backend.userId == before) {
        // Still my old account, with everything: only the background
        // access given up above comes back.
        await _store.setString(_pushKey, null);
        unawaited(_reissueDevice());
        unawaited(_ensurePushToken());
      } else {
        // In the Google account, but it couldn't be read: start clean
        // from the sign-up screen ("Continue with Google" again).
        await _clearLocal();
        if (ref.mounted) {
          state = RealState(phase: RealPhase.signedOut, prefs: state.prefs);
        }
      }
      return;
    }
    await _clearLocal();
    if (!ref.mounted) return;
    state = RealState(phase: RealPhase.starting, prefs: state.prefs);
    await _afterGoogle(t, known);
  }

  /// A new background token for this phone (after giving the old one up).
  Future<void> _reissueDevice() async {
    final detector = ref.read(drivingDetectorProvider);
    try {
      final st = await detector.status();
      if (!st.supported || !ref.mounted) return;
      final token = await _backend.createDeviceToken();
      if (!ref.mounted) return;
      await detector.configure(
        url: BackendConfig.supabaseUrl,
        key: BackendConfig.supabaseAnonKey,
        token: token,
        texts: _nativeTexts(),
      );
    } on RealBackendException {
      // Next start (_ensureDevice).
    }
  }

  /// Sign-up screen: "Continue with Google". Coming back → the app opens
  /// with everything; new → returns the name to fill in (they finish
  /// joining as usual).
  Future<String?> googleStart() async {
    final t = await _askGoogle();
    if (t == null || !ref.mounted) return null;
    return _googleIn(t);
  }

  Future<String?> _googleIn(GoogleToken t) async {
    state = state.copyWith(busy: true);
    try {
      final known = await _backend.signInWithGoogle(t.idToken);
      return await _afterGoogle(t, known);
    } on RealBackendException catch (e) {
      if (!ref.mounted) return null;
      state = state.copyWith(
        busy: false,
        phase: _backend.userId == null ? RealPhase.signedOut : state.phase,
      );
      _setError(e.code, show: true);
      return null;
    }
  }

  /// Signed in to Google: back to my account, or (new) the name to fill in.
  Future<String?> _afterGoogle(GoogleToken t, bool known) async {
    try {
      if (!ref.mounted) return null;
      if (t.email != null) _store.setString(_googleKey, t.email);
      _store.setString(_googleCardKey, 'done');
      if (!known) {
        state = state.copyWith(phase: RealPhase.signedOut, busy: false);
        return t.name ?? '';
      }
      _event('google_back');
      // Back on a new phone: nothing here is "new in the update".
      _store.setString(_whatsNewKey, _whatsNewId);
      state = state.copyWith(phase: RealPhase.ready, busy: false);
      await refresh();
      if (!ref.mounted) return null;
      _phoneKnown = false;
      _afterReady();
      return null;
    } on RealBackendException catch (e) {
      if (!ref.mounted) return null;
      state = state.copyWith(busy: false);
      _setError(e.code, show: true);
      return null;
    }
  }

  Future<void> updateProfile(String name, Gender gender) async {
    await _run(() async {
      await _backend.updateProfile(name, gender);
      _notify(RealNoticeKind.saved);
    });
    await refresh();
  }

  Future<void> _loadPhone() async {
    try {
      final p = await _backend.getMyPhone();
      if (!ref.mounted) return;
      _phoneKnown = true;
      state = state.copyWith(myPhone: p);
    } on RealBackendException {
      // Not important enough to bother the user.
    }
  }

  /// Save (or remove, with null/empty) my number for regular calls.
  Future<bool> setMyPhone(String? phone) async {
    final value = (phone == null || phone.trim().isEmpty) ? null : phone;
    if (value != null && normalizePhone(value) == null) {
      _setError('invalid_phone', show: true);
      return false;
    }
    return _run(() async {
      await _backend.setMyPhone(value);
      state = state.copyWith(
        myPhone: value == null ? null : normalizePhone(value),
      );
      _notify(RealNoticeKind.saved);
    });
  }

  /// Start over as a new user on this phone (the old test account stays
  /// on the server but is no longer used).
  Future<void> signOut() async {
    try {
      await _backend.revokeDeviceTokens();
      // No more notifications for this account on this phone.
      // Stored as "token|build|day".
      final push = _store.getString(_pushKey)?.split('|').first;
      if (push != null) await _backend.forgetPushToken(push);
    } on RealBackendException {
      // Signing out anyway.
    }
    await _backend.signOut();
    await _google.signOut();
    // A new account starts clean (groups, routines, tips, lists).
    await _clearLocal();
    if (!ref.mounted) return;
    state = RealState(phase: RealPhase.signedOut, prefs: state.prefs);
  }

  /// Everything this phone kept about the account (sign-out / deletion).
  /// Raised whenever the account on this phone ends (sign-out, a move to
  /// Google, deletion): an answer that left before that is dropped.
  var _epoch = 0;

  Future<void> _clearLocal() async {
    _epoch++;
    final detector = ref.read(drivingDetectorProvider);
    await detector.setRoutines('[]');
    await detector.forget();
    _photos.clear();
    await _photoCache.clear();
    for (final k in [
      _firstRunKey,
      _adminKey,
      _handledKey,
      _routinesKey,
      _contactsSyncKey,
      _localNamesKey,
      _snapCacheKey,
      _googleKey,
      _googleCardKey,
      _audienceKey,
      _groupsNoteKey,
      _contactsOffKey,
      _freeLogKey,
      _hintNoKey,
      _seenMatchesKey,
      _keepInactiveKey,
      _widgetTipKey,
      _bgTipKey,
      _usedFreeKey,
      _milestoneKey,
      _autoYesLockKey,
      _genderAskedKey,
      _tripQuietCardKey,
      _shareUsualKey,
      _lonelyDriveKey,
      _driveInviteKey,
      _quickOffKey,
      _namesCheckedKey,
      _pendingSyncKey,
      _micTipKey,
      _presetsKey,
      _permIntroKey,
      _addNumberKey,
      _knownFriendsKey,
      _quickAsksKey,
      _quickIntroKey,
      _crashesKey,
      _tripOnlyKey,
      _pushKey,
    ]) {
      await _store.setString(k, null);
    }
    _handled.clear();
    _savedSnap = null;
    _lastNameSync = null;
    _laterFeedback.clear();
    _answering.clear();
    _givingUp.clear();
    _cancelOwed.clear();
    _waitingSince.clear();
    _pendingChecked.clear();
    contactMatches = const [];
    _phoneKnown = false;
  }

  /// "Delete my account and my information": on the server (everything,
  /// photo included) and on this phone. Returns an error code or null.
  Future<String?> deleteAccount() async {
    state = state.copyWith(busy: true);
    try {
      // The server first: if it fails, nothing on this phone is lost.
      await _backend.deleteAccount();
    } on RealBackendException catch (e) {
      if (ref.mounted) state = state.copyWith(busy: false);
      return e.code;
    }
    await _google.signOut();
    await _clearLocal();
    if (!ref.mounted) return null;
    state = RealState(phase: RealPhase.signedOut, prefs: state.prefs);
    return null;
  }

  /// Errors a successful refresh proves are over.
  static bool _passing(String? code) =>
      code == 'offline' ||
      code == 'server' ||
      code == 'unknown' ||
      (code?.startsWith('auth') ?? false);

  /// A measurement (never content, numbers or names).
  void _event(String name, {int? ms}) =>
      unawaited(_backend.logEvent(name, ms: ms));

  void setPrefs(RealPrefs prefs) {
    final wasVoice = state.prefs.voice;
    final langChanged = prefs.language != state.prefs.language;
    state = state.copyWith(prefs: prefs);
    _store.setString(_prefsKey, jsonEncode(prefs.toJson()));
    if (langChanged) {
      _useLanguage(prefs.language);
      // Notifications and the voice in the car speak the new language.
      if (state.driving.configured) {
        unawaited(
          ref.read(drivingDetectorProvider).updateTexts(_nativeTexts()),
        );
      }
    }
    if (!prefs.voice) _stopVoice();
    if (prefs.voice && !wasVoice) {
      unawaited(ref.read(voiceServiceProvider).prepare());
    }
  }

  // ------------------------------------------------------------ data

  Future<void> refresh() async {
    // A late timer after the app closed (or a test ended): nothing to do.
    if (!ref.mounted) return;
    if (state.phase == RealPhase.notConfigured ||
        state.phase == RealPhase.signedOut ||
        _backend.userId == null) {
      return;
    }
    if (_refreshing) {
      return (_refreshAgain ??= Completer<void>()).future;
    }
    _refreshing = true;
    _refreshStarted = _now();
    final epoch = _epoch;
    try {
      // While I'm free, let the server create offers that became possible
      // (a pause ended, someone's circle changed) — at most every 15s.
      final now = _now();
      var nudge = false;
      if (myActiveAvailability(state, now) != null &&
          (_lastNudge == null ||
              now.difference(_lastNudge!) > const Duration(seconds: 15))) {
        _lastNudge = now;
        nudge = true;
      }
      final fetched = await _backend.fetchSnapshot(nudge: nudge);
      // Signed out (or moved) meanwhile: never bring the old account back.
      if (!ref.mounted || epoch != _epoch) return;
      final snap = _withPhotos(fetched).withLocalNames(_localNames);
      final prev = state;
      // Drop local answers the server now knows about.
      final answers = {
        for (final e in prev.localAnswers.entries)
          if (snap.offers.any(
            (o) => o.id == e.key && o.myAnswer(snap.me.id) == null,
          ))
            e.key: e.value,
      };
      state = state.copyWith(
        snapshot: snap,
        localAnswers: answers,
        cached: false,
        // It worked: a network or sign-in hiccup is over.
        lastError: _passing(prev.lastError) ? null : prev.lastError,
      );
      final watch = _startWatch;
      if (watch != null) {
        _startWatch = null;
        _startMs = watch.elapsedMilliseconds;
        _startSlowest = _backend.slowest;
      }
      _saveSnapCache(snap);
      _noteLonelyDrive(_now());
      _noteProgress(snap);
      _react(snap);
      unawaited(_loadPhotos(snap));
      unawaited(_checkPending(snap));
      if (state.serverSchema == null) unawaited(_checkSchema());
    } on RealBackendException catch (e) {
      if (ref.mounted) _setError(e.code);
    } finally {
      _refreshing = false;
      final again = _refreshAgain;
      _refreshAgain = null;
      if (again != null) {
        if (ref.mounted) {
          unawaited(refresh().whenComplete(again.complete));
        } else {
          again.complete();
        }
      }
    }
  }

  // ---------------------------------------------------- saved screen

  Stopwatch? _startWatch;
  int? _startMs;
  String? _startSlowest;
  String? _savedSnap;

  /// Me and my friends (ids, names, photo versions) — what the screen needs
  /// to open at once. Nothing about anyone's time, place or number.
  void _saveSnapCache(RealSnapshot snap) {
    Map<String, Object> p(RealProfile x) => {
      'id': x.id,
      'name': x.name,
      'gender': genderToKey(x.gender),
      'photo': x.photoVersion,
    };
    final raw = jsonEncode({
      'me': p(snap.me),
      // Stays on this phone (as shown, also by my contacts' names).
      'friends': [for (final f in snap.friends) p(f)],
    });
    if (raw == _savedSnap) return;
    _savedSnap = raw;
    _store.setString(_snapCacheKey, raw);
  }

  RealSnapshot? _loadSnapCache(String me) {
    try {
      final raw = _store.getString(_snapCacheKey);
      if (raw == null) return null;
      final m = jsonDecode(raw) as Map<String, dynamic>;
      RealProfile p(Map<String, dynamic> x) => RealProfile(
        id: x['id'] as String,
        name: x['name'] as String,
        gender: genderFromKey(x['gender'] as String?),
        photoVersion: (x['photo'] as num?)?.toInt() ?? 0,
      );
      final mine = p(m['me'] as Map<String, dynamic>);
      if (mine.id != me) return null;
      _savedSnap = raw;
      return _withPhotos(
        RealSnapshot(
          me: mine,
          friends: [
            for (final f in m['friends'] as List) p(f as Map<String, dynamic>),
          ],
          availability: const {},
          offers: const [],
          fetchedAt: _now(),
        ),
      ).withLocalNames(_localNames);
    } catch (_) {
      return null;
    }
  }

  // ------------------------------------------------------------ photos

  /// Older versions kept photos in the settings storage: move them out.
  static String _oldPhotoKey(String id) => 'real.photo.$id';

  (int, Uint8List)? _cachedPhoto(String id) {
    final mem = _photos[id];
    if (mem != null) return mem;
    try {
      final raw = _store.getString(_oldPhotoKey(id));
      if (raw == null) return null;
      _store.setString(_oldPhotoKey(id), null);
      final i = raw.indexOf(':');
      final hit = (
        int.parse(raw.substring(0, i)),
        base64Decode(raw.substring(i + 1)),
      );
      _keepPhoto(id, hit.$1, hit.$2);
      return hit;
    } catch (_) {
      return null;
    }
  }

  void _keepPhoto(String id, int version, Uint8List? bytes) {
    if (bytes == null) {
      _photos.remove(id);
      unawaited(_photoCache.remove(id));
    } else {
      _photos[id] = (version, bytes);
      unawaited(_photoCache.put(id, version, bytes));
    }
  }

  /// Fill in every photo we already have at the right version.
  RealSnapshot _withPhotos(RealSnapshot snap) {
    final have = <String, Uint8List>{};
    for (final p in [snap.me, ...snap.friends]) {
      if (p.photoVersion <= 0) continue;
      final c = _cachedPhoto(p.id);
      if (c != null && c.$1 == p.photoVersion) have[p.id] = c.$2;
    }
    return have.isEmpty ? snap : snap.withPhotos(have);
  }

  /// Download new or changed photos in the background, then show them.
  Future<void> _loadPhotos(RealSnapshot snap) async {
    var got = false;
    // Not my friend any more (blocked / removed): forget their photo.
    final visible = {snap.me.id, for (final f in snap.friends) f.id};
    for (final id in _photos.keys.toList()) {
      if (!visible.contains(id)) _keepPhoto(id, 0, null);
    }
    for (final p in [snap.me, ...snap.friends]) {
      if (p.photoVersion <= 0) {
        if (_photos.containsKey(p.id)) _keepPhoto(p.id, 0, null);
        continue;
      }
      if (p.photo != null || _photoLoading.contains(p.id)) continue;
      _photoLoading.add(p.id);
      try {
        final bytes = await _backend.downloadPhoto(p.id);
        if (bytes != null && bytes.isNotEmpty) {
          _keepPhoto(p.id, p.photoVersion, bytes);
          got = true;
        }
      } finally {
        _photoLoading.remove(p.id);
      }
      if (!ref.mounted) return;
    }
    final current = state.snapshot;
    if (got && current != null && ref.mounted) {
      state = state.copyWith(snapshot: _withPhotos(current));
    }
  }

  /// My profile photo (already shrunk to a small JPEG); null removes it.
  /// Returns an error code, or null when it worked.
  Future<String?> setPhoto(Uint8List? jpeg) async {
    try {
      await _backend.setPhoto(jpeg);
    } on RealBackendException catch (e) {
      return e.code;
    }
    final me = _backend.userId;
    if (me != null) {
      final snap = await _backend.fetchSnapshot().then<RealSnapshot?>(
        (s) => s,
        onError: (Object _) => null,
      );
      if (!ref.mounted) return null;
      if (snap != null) _keepPhoto(me, snap.me.photoVersion, jpeg);
      // The normal refresh (with the names saved on this phone).
      await refresh();
    }
    return null;
  }

  /// What changed on the server that the user must see.
  void _react(RealSnapshot snap) {
    final me = snap.me.id;
    final now = _now();
    // I just tapped this friend: the app's own question with them (made as
    // I became free) is never shown or read to me — my tap answers it
    // (owner, D-147).
    final tapping = _tapping;
    if (tapping != null) {
      final hide = {
        for (final o in snap.offers)
          if (o.status == OfferStatus.pending &&
              !o.quick &&
              o.otherId(me) == tapping &&
              (state.localAnswers[o.id] ?? o.myAnswer(me)) == null)
            o.id,
      };
      if (hide.difference(state.dismissedOffers).isNotEmpty) {
        state = state.copyWith(
          dismissedOffers: {...state.dismissedOffers, ...hide},
        );
      }
    }
    // The call is over on either phone (D-131, D-142): the call screen moves
    // on to "how was it?" instead of waiting on with nothing coming — and
    // hiding the questions of friends who see me free. Before everything
    // else, so a call agreed just now can start.
    if (const {
          CallStage.waitingForTheirCall,
          CallStage.dialed,
        }.contains(state.callStage) &&
        snap.offers.any((o) => o.id == state.call?.offerId && o.callOver)) {
      state = state.copyWith(callStage: CallStage.feedback);
    }
    for (final o in snap.offers) {
      if (_cancelOwed.contains(o.id)) {
        _finishOwedCancel(o);
        continue;
      }
      // The other side cancelled the quick connect during the 5 seconds.
      if (o.status == OfferStatus.cancelled &&
          state.call?.offerId == o.id &&
          state.callStage == CallStage.connecting) {
        _endQuick(cancelledByOther: true);
      }
      if (_handled.contains(o.id) || _answering.contains(o.id)) continue;
      if (_givingUp.contains(o.id) && o.status != OfferStatus.accepted) {
        continue;
      }
      final mine = state.localAnswers[o.id] ?? o.myAnswer(me);
      final other = snap.friend(o.otherId(me));
      // A just-agreed call (not one that already ended — e.g. the other
      // side answered "when to suggest again?", which also touches it).
      final agreedAt = o.acceptedAt ?? o.updatedAt;
      final fresh =
          now.difference(o.updatedAt).abs() < const Duration(minutes: 5) &&
          now.difference(agreedAt).abs() < const Duration(minutes: 5) &&
          !o.callOver;
      switch (o.status) {
        case OfferStatus.accepted
            when o.quick &&
                o.caller == null &&
                o.notBefore != null &&
                now.difference(o.notBefore!) > _quickStale:
          // A quick connect nobody started while its countdown was fresh
          // never dials out of the blue later (D-026); the server ends it.
          _markHandled(o.id);
          unawaited(_quietly(() => _backend.startCall(o.id)));
        case OfferStatus.accepted:
          // Behind another app (the notification is up): the phone can't
          // dial from the background — handled when the app is opened.
          if (!_foreground && fresh) break;
          if (other != null && !_callIdle(state)) {
            // Busy with another call / question: this one waits its turn
            // (its own call is, of course, already handled).
            if (state.call?.offerId == o.id) _markHandled(o.id);
            break;
          }
          _markHandled(o.id);
          // (Answered "when again?" already: then it was handled before.
          // My side may have ended by itself when the phone call ended —
          // "how was it?" still comes, below.)
          if (other == null) break;
          if (fresh) {
            unawaited(_beginCall(o, other));
          } else if (now.difference(agreedAt) < const Duration(hours: 12)) {
            // The call happened while the app was closed (e.g. answered
            // from the notification): still ask "when to suggest X again?".
            _askFeedback(
              RealCall(
                offerId: o.id,
                other: other,
                role: CallRole.inApp,
                startedAt: agreedAt,
                quick: o.quick,
              ),
            );
          }
        case OfferStatus.declined when o.laterFrom != null && o.laterFrom != me:
          _markHandled(o.id);
          // "Not now — I'll get back to you": told even if I hadn't answered.
          if (fresh && other != null) {
            _notify(RealNoticeKind.later, name: other.name);
            if (_driving(now)) _speak(_l.realLaterNote(other.name));
          }
        case OfferStatus.declined:
        case OfferStatus.expired:
        case OfferStatus.cancelled:
          _markHandled(o.id);
          // Only the one who said yes is told — gently, without blame.
          // Not when ⚡ said it for me: I did nothing, nothing to tell
          // (owner, 2026-11-09).
          if (fresh && mine == true && o.autoAccepted != me) {
            _notify(RealNoticeKind.didNotWorkOut);
            if (_driving(now)) _speak(_l.realVoiceDidNotWorkOut);
          }
        case OfferStatus.pending:
          break;
      }
    }
    // A new question for me → read it aloud when driving.
    final offer = currentOffer(state, now);
    if (offer != null && offer.id != _shownOfferId && _foreground) {
      _shownOfferId = offer.id;
      _event('offer_shown');
      // The one who asked sees it reached me (D-129).
      unawaited(_quietly(() => _backend.offerShown(offer.id)));
    }
    // The first time on this phone: everyone already here is "known".
    if (_knownFriends == null) _rememberFriends(snap.friends.map((f) => f.id));
    _updateWidget(now);
    final hasFriends = snap.friends.isNotEmpty;
    if (hasFriends && !_hadFriends) _event('first_friend_connected');
    _hadFriends = hasFriends;
    // Read aloud (and listen) only on screen: in the background the
    // notification already reads it — never twice, never a hidden mic.
    if (offer != null &&
        offer.id != _spokenOfferId &&
        _driving(now) &&
        _foreground) {
      _spokenOfferId = offer.id;
      final p = snap.friend(offer.otherId(me))!;
      unawaited(_askByVoice(offer, p));
    }
  }

  bool _driving(DateTime now) => state.prefs.voice && isRealDriving(state, now);

  void _markHandled(String id) {
    _handled.add(id);
    _saveHandled();
  }

  void _unmarkHandled(String id) {
    if (_handled.remove(id)) _saveHandled();
  }

  void _saveHandled() {
    final list = _handled.toList();
    final keep = list.length > 100 ? list.sublist(list.length - 100) : list;
    _store.setString(_handledKey, jsonEncode(keep));
  }

  // ------------------------------------------------------------ availability

  Future<bool> startAvailability(
    AvailabilityMode mode,
    int minutes, {
    String? circleId,
    bool untilTripEnds = false,
  }) async {
    await _maybeAskDirectCall();
    // Answering "yes"/"no" by voice needs the microphone: ask now, while
    // the person is looking at the screen, never in the middle of a drive.
    if (mode == AvailabilityMode.driving && state.prefs.voice) {
      await ref.read(voiceServiceProvider).prepare();
    }
    final ok = await _run(
      () => _backend.setAvailability(
        mode,
        minutes.clamp(1, 180),
        circleId: circleId,
      ),
    );
    _lastNudge = null;
    if (ok) {
      _store.setString(_usedFreeKey, 'yes');
      _event('availability_started');
      _logFree(mode);
    }
    await refresh();
    if (!ref.mounted) return ok;
    if (ok) {
      // "For the whole trip": the background watcher also ends it when the
      // detected trip ends. Remembered by this window's start time.
      final mine = myActiveAvailability(state, _now());
      await _store.setString(
        _tripOnlyKey,
        untilTripEnds && mine != null ? mine.startedAt.toIso8601String() : null,
      );
      if (ref.mounted) unawaited(_watchWhileFree());
      // On the way: my quick-connect friends hear about it (D-119; the
      // server decides who, at most once a day each).
      if (mode == AvailabilityMode.driving) {
        unawaited(_quietly(_backend.notifyTrip));
      }
    }
    return ok;
  }

  static const _tripOnlyKey = 'real.tripOnly.v1';

  /// The push address last saved for this phone (D-119).
  static const _pushKey = 'real.pushToken.v1';

  /// Saves this phone's push address when it's new or changed.
  Future<void> _ensurePushToken() async {
    final detector = ref.read(drivingDetectorProvider);
    final token = await detector.pushToken();
    if (token == null || !ref.mounted) return;
    // Saved again once a day (and after an update): the server forgets an
    // address unused for 180 days, and keeps the build for "new version".
    final now = _now();
    final mark =
        '$token|${ref.read(appBuildProvider)}|'
        '${now.year}-${now.month}-${now.day}';
    if (_store.getString(_pushKey) == mark) return;
    try {
      await _backend.savePushToken(token, build: ref.read(appBuildProvider));
      await _store.setString(_pushKey, mark);
      await detector.setPushReady(true);
    } on RealBackendException {
      // Tried again next time the app opens; until then the background
      // service doesn't count on pushes.
      await detector.setPushReady(false);
    }
  }

  /// The test screen: a notification to my own phone (checks the whole
  /// push chain). Returns a code (see [RealBackend.testPush]).
  Future<String> testPush() async {
    final token = await ref.read(drivingDetectorProvider).pushToken();
    if (token == null) return 'no_app_push';
    // Saved again now, in case it changed or the server was just updated.
    try {
      await _backend.savePushToken(token, build: ref.read(appBuildProvider));
      await ref.read(drivingDetectorProvider).setPushReady(true);
    } on RealBackendException catch (e) {
      // Saving this phone's address failed (the reason, for the owner).
      return e.code == 'offline' ? 'offline' : 'save_failed: ${e.code}';
    }
    return _backend.testPush();
  }

  /// "Tell my quick-connect friends when I'm on the way" (D-119).
  Future<void> setTripNotify(bool on) async {
    await _run(() => _backend.setTripNotify(on));
    await refresh();
  }

  Future<void> stopAvailability() async {
    _stopVoice();
    // I stopped: the question I was waiting on ends without a "sorry".
    final w = waitingOffer(state, _now());
    // Also end the trip-bound background service, if one is running.
    final drive = state.driving.inVehicle;
    if (drive) {
      await ref.read(drivingDetectorProvider).simulate(enter: false);
    }
    await ref.read(drivingDetectorProvider).stopAvailable(drive: drive);
    final ok = await _run(_backend.clearAvailability);
    if (ok && w != null) _markHandled(w.id);
    unawaited(_loadDriving());
    await refresh();
  }

  // ------------------------------------------------------------ offers

  Future<void> respond(RealOffer offer, {required bool accept}) async {
    _stopVoice();
    if (accept) {
      state = state.copyWith(
        localAnswers: {...state.localAnswers, offer.id: true},
      );
    } else {
      // "Not now" hides it at once; the other side only hears "didn't work out".
      state = state.copyWith(
        dismissedOffers: {...state.dismissedOffers, offer.id},
      );
      _markHandled(offer.id);
    }
    _answering.add(offer.id);
    try {
      if (accept) {
        _event('offer_accepted_local');
        _waitingSince[offer.id] = _now();
      }
      final answer = await _backend.answerOffer(offer.id, accept: accept);
      final status = answer.status;
      if (!ref.mounted) return;
      if (accept && status == OfferStatus.accepted) {
        final other = state.snapshot?.friend(offer.otherId(state.myId!));
        // The app went away while the answer was on its way: Android won't
        // let it dial from the background — the call starts when I'm back.
        if (!_foreground) return;
        _event('both_accepted');
        // An old call's screen is still open: the refresh below closes it
        // if that call is over, and starts this one.
        if (other == null || _callIdle(state)) _markHandled(offer.id);
        if (other != null && _callIdle(state)) {
          // I said the second "yes": I dial — now, not after a countdown.
          _bothYesAt = DateTime.now();
          _startCall(offer, other, iCall: answer.iCall, phone: answer.phone);
        }
      } else if (accept &&
          (status == OfferStatus.expired ||
              status == OfferStatus.cancelled ||
              status == OfferStatus.declined)) {
        _markHandled(offer.id);
        _notify(RealNoticeKind.didNotWorkOut);
      }
    } on RealBackendException catch (e) {
      if (!ref.mounted) return;
      final answers = {...state.localAnswers}..remove(offer.id);
      state = state.copyWith(localAnswers: answers);
      _setError(e.code, show: true);
    } finally {
      _answering.remove(offer.id);
    }
    await refresh();
  }

  /// "Not now — I'll get back to you": a no, and they are told so.
  Future<void> respondLater(RealOffer offer) async {
    _stopVoice();
    state = state.copyWith(
      dismissedOffers: {...state.dismissedOffers, offer.id},
    );
    _markHandled(offer.id);
    await _run(() => _backend.declineLater(offer.id));
    await refresh();
  }

  /// Questions I cancelled without network: the server doesn't know yet.
  final _cancelOwed = <String>{};

  /// There is network again: my "cancel" goes out. If they said yes
  /// meanwhile, the call is closed for both — nobody waits for it, and my
  /// phone doesn't dial after I said no.
  void _finishOwedCancel(RealOffer o) {
    if (_answering.contains(o.id)) return;
    if (o.status != OfferStatus.pending) {
      _cancelOwed.remove(o.id);
      _markHandled(o.id);
      if (o.status == OfferStatus.accepted && !o.callOver) {
        unawaited(_quietly(() => _backend.endCall(o.id)));
      }
      return;
    }
    _answering.add(o.id);
    unawaited(() async {
      try {
        final answer = await _backend.answerOffer(o.id, accept: false);
        _cancelOwed.remove(o.id);
        if (answer.status == OfferStatus.accepted) {
          await _backend.endCall(o.id);
        }
        if (!ref.mounted) return;
        _markHandled(o.id);
        _dropLocalAnswer(o.id);
      } on RealBackendException {
        // Still no network: with the next refresh.
      } finally {
        _answering.remove(o.id);
      }
      await refresh();
    }());
  }

  /// Stop waiting for the other side (counts as "not now" for this offer).
  Future<void> cancelWaiting(RealOffer offer) async {
    OfferAnswer? answer;
    _answering.add(offer.id);
    bool sent;
    try {
      sent = await _run(
        () async =>
            answer = await _backend.answerOffer(offer.id, accept: false),
      );
    } finally {
      _answering.remove(offer.id);
    }
    // No network: they still see my question and may say yes. I'm told, and
    // the cancel goes out by itself when there is network again.
    if (!sent) {
      _cancelOwed.add(offer.id);
      return refresh();
    }
    // They said yes at the same moment: the call goes on (the refresh
    // starts it, so I see who calls whom). Otherwise it's simply over.
    if (answer?.status != OfferStatus.accepted) {
      _markHandled(offer.id);
      _dropLocalAnswer(offer.id);
    }
    await refresh();
  }

  Future<void> _askByVoice(RealOffer offer, RealProfile p) {
    final direct = offer.askedBy(p.id);
    final question = direct
        ? _l.voiceDirect(p.name)
        : _l.realVoiceOffer(p.name, _genderKey(p.gender));
    return _askAloud(offer.id, question);
  }

  /// Ask [question] aloud and listen for yes / no. The question may not be
  /// loaded yet (opened from the notification): then the answer goes to
  /// the server directly.
  Future<void> _askAloud(String offerId, String question) async {
    final seq = ++_voiceSeq;
    final voice = ref.read(voiceServiceProvider);
    // Still open: the current question, or one not loaded yet.
    bool stillOpen() {
      final known = state.snapshot?.offers.any((o) => o.id == offerId) ?? false;
      return !known || currentOffer(state, _now())?.id == offerId;
    }

    Future<void> answer(bool yes) async {
      final offer = state.snapshot?.offers
          .where((o) => o.id == offerId)
          .firstOrNull;
      if (offer != null) {
        await respond(offer, accept: yes);
        return;
      }
      await _quietly(() => _backend.answerOffer(offerId, accept: yes));
      if (ref.mounted) await refresh();
    }

    // No answer: asked once more right away (D-112, D-139) — only
    // while the app is on screen.
    _askingSeq = seq;
    try {
      for (var i = 0; i < _askTimes; i++) {
        if (!_foreground || !stillOpen()) return;
        await voice.speak(question);
        if (seq != _voiceSeq || !ref.mounted || !_foreground) return;
        state = state.copyWith(listening: true);
        final heard = await voice.listenYesNo(timeout: _askListen[i]);
        if (seq != _voiceSeq || !ref.mounted) return;
        state = state.copyWith(listening: false);
        if (!stillOpen()) return;
        switch (heard) {
          // Said back, so the driver knows it was heard (owner).
          case VoiceAnswer.yes:
            unawaited(voice.speak(_l.voiceHeardYes));
            await answer(true);
            return;
          case VoiceAnswer.no:
            unawaited(voice.speak(_l.voiceHeardNo));
            await answer(false);
            return;
          case VoiceAnswer.permissionDenied:
            // Said once; after that the buttons simply do the job.
            if (_store.getString(_micTipKey) == null) {
              _store.setString(_micTipKey, 'shown');
              _notify(RealNoticeKind.micDenied);
            }
            return;
          case VoiceAnswer.unavailable:
            return; // the big buttons are always there
          case VoiceAnswer.none:
            break; // nothing heard: ask again
        }
      }
      // Asked and nothing heard: the buttons still work — say so once.
      if (seq == _voiceSeq && ref.mounted && _foreground && stillOpen()) {
        await voice.speak(_l.voiceNotHeard);
      }
    } finally {
      if (_askingSeq == seq) _askingSeq = null;
      // Stopped from elsewhere mid-listen: the "listening" line goes too.
      if (ref.mounted && state.listening && _askingSeq == null) {
        state = state.copyWith(listening: false);
      }
    }
  }

  /// A question is being asked aloud (and listened for) right now.
  int? _askingSeq;
  bool get _voiceAsking => _askingSeq != null;

  /// The question twice at most: 10 seconds to take it in and answer,
  /// then once more with 6 — about 22 seconds in all, inside the
  /// question's 30, and music paused as little as possible (owner, D-139).
  static const _askTimes = 2;
  static const _askListen = [Duration(seconds: 10), Duration(seconds: 6)];

  void _speak(String text) {
    // Never speak into an open mic: a question being asked stops first.
    if (_voiceAsking) _stopVoice();
    _voiceSeq++;
    unawaited(ref.read(voiceServiceProvider).speak(text));
  }

  void _stopVoice() {
    _voiceSeq++;
    _askingSeq = null;
    ref.read(voiceServiceProvider).stop();
    if (state.listening) state = state.copyWith(listening: false);
  }

  // ------------------------------------------------------------ the call

  /// "How was it?" for the last call, not answered yet: asked after the
  /// one that starts now ([next]).
  void _keepFeedbackForLater(String next) {
    final last = state.call;
    if (state.callStage == CallStage.feedback &&
        last != null &&
        last.offerId != next &&
        !_laterFeedback.any((c) => c.offerId == last.offerId)) {
      _laterFeedback.add(last);
    }
  }

  /// An agreed call I learned about from the server (not from my own
  /// "yes"): they dial me, or — after a restart — I still have to dial.
  Future<void> _beginCall(RealOffer offer, RealProfile other) async {
    if (!_callIdle(state)) return;
    _keepFeedbackForLater(offer.id);
    if (offer.quick && offer.caller == null) {
      await _beginQuick(offer, other);
      return;
    }
    // Who calls whom depends on my own number: know it first (right after
    // the app starts it may still be loading).
    if (!_phoneKnown) {
      await _loadPhone();
      if (!ref.mounted || !_callIdle(state)) return;
    }
    final me = state.myId!;
    if (offer.caller != null && offer.caller != me) {
      _startCall(offer, other, iCall: false);
      return;
    }
    // I'm the caller (or an older server): ask for the number.
    try {
      final r = await _backend.startCall(offer.id);
      if (!ref.mounted || !_callIdle(state)) return;
      if (r.state == CallStartState.ready) {
        _startCall(offer, other, iCall: r.iCall, phone: r.phone);
      }
    } on RealBackendException catch (e) {
      _setError(e.code);
      // Not lost: the next refresh tries again while it's still fresh.
      _unmarkHandled(offer.id);
    }
  }

  /// Both agreed: go. The caller's phone dials at once; the other side is
  /// told who is calling. No extra screens, no countdown.
  void _startCall(
    RealOffer offer,
    RealProfile other, {
    required bool iCall,
    String? phone,
  }) {
    _stopVoice();
    _keepFeedbackForLater(offer.id);
    final role = iCall
        ? (phone != null ? CallRole.iCall : CallRole.inApp)
        : (state.myPhone != null ? CallRole.theyCall : CallRole.inApp);
    final call = RealCall(
      offerId: offer.id,
      other: other,
      role: role,
      startedAt: _now(),
      phone: role == CallRole.iCall ? phone : null,
      quick: offer.quick,
    );
    state = state.copyWith(call: call, callStage: CallStage.connecting);
    // Only my own dialing is measured ("both said yes" → dialing).
    if (role != CallRole.iCall) _bothYesAt = null;
    // The background service shouldn't also say "X is calling you" about it
    // (for my own dialing: once the phone really dialed, see [_dial]).
    if (role == CallRole.theyCall) {
      unawaited(ref.read(drivingDetectorProvider).callHandled(call.offerId));
    }
    switch (role) {
      case CallRole.iCall:
        unawaited(_dial());
        if (_driving(_now())) {
          _speak(_l.realVoiceCalling(other.name));
        }
      case CallRole.theyCall:
        state = state.copyWith(callStage: CallStage.waitingForTheirCall);
        if (_driving(_now())) {
          _speak(_l.realVoiceTheyCall(other.name, _genderKey(other.gender)));
        }
      case CallRole.inApp:
        state = state.copyWith(callStage: CallStage.inApp);
    }
  }

  /// Quick connect: "Connecting to Dani…" with Cancel. The server decides
  /// when the 5 seconds (after both phones saw it) are over.
  Future<void> _beginQuick(RealOffer offer, RealProfile other) async {
    _stopVoice();
    state = state.copyWith(
      callStage: CallStage.connecting,
      call: RealCall(
        offerId: offer.id,
        other: other,
        role: CallRole.inApp,
        startedAt: _now(),
        quick: true,
      ),
    );
    _speak(_l.realVoiceQuick(other.name));
    try {
      await _backend.seenCall(offer.id);
    } on RealBackendException {
      // start_call below marks it seen too.
    }
    await _pollQuick(offer, other);
  }

  Future<void> _pollQuick(RealOffer offer, RealProfile other) async {
    for (var tries = 0; tries < 120; tries++) {
      if (!ref.mounted ||
          state.call?.offerId != offer.id ||
          state.callStage != CallStage.connecting) {
        return;
      }
      CallStart r;
      try {
        r = await _backend.startCall(offer.id);
      } on RealBackendException catch (e) {
        _setError(e.code);
        r = const CallStart(CallStartState.wait, waitMs: 1000);
      }
      if (!ref.mounted ||
          state.call?.offerId != offer.id ||
          state.callStage != CallStage.connecting) {
        return;
      }
      if (_cancellingQuick == offer.id) {
        // "Cancel" was tapped: wait for the server's answer to it.
        await Future<void>.delayed(const Duration(milliseconds: 200));
        continue;
      }
      switch (r.state) {
        case CallStartState.ready:
          if (_quickTooLate == offer.id) {
            _quickTooLate = null;
            _notify(RealNoticeKind.quickTooLate);
          }
          _startCall(offer, other, iCall: r.iCall, phone: r.phone);
          return;
        case CallStartState.cancelled:
        case CallStartState.gone:
          _endQuick(cancelledByOther: r.state == CallStartState.cancelled);
          return;
        case CallStartState.wait:
          final ms = (r.waitMs ?? 500).clamp(100, 500);
          await Future<void>.delayed(Duration(milliseconds: ms));
      }
    }
    if (ref.mounted && state.call?.offerId == offer.id) {
      // Gave up: tell the server too, so the other phone stops waiting.
      await _quietly(() async {
        await _backend.cancelCall(offer.id);
      });
      if (ref.mounted && state.call?.offerId == offer.id) {
        _endQuick(cancelledByOther: false);
      }
    }
  }

  void _endQuick({required bool cancelledByOther}) {
    _stopVoice();
    final id = state.call?.offerId;
    state = state.copyWith(callStage: CallStage.none, call: null);
    if (id != null) unawaited(_quietly(() => _backend.endCall(id)));
    _notify(
      cancelledByOther
          ? RealNoticeKind.quickCancelled
          : RealNoticeKind.didNotWorkOut,
    );
  }

  Future<void> _quietly(Future<void> Function() body) async {
    try {
      await body();
    } on RealBackendException {
      // Not worth bothering the user.
    }
  }

  /// When the phone was told to dial (the call may take a moment to start).
  DateTime? _dialedAt;

  /// The app is back after dialing. Only when the phone call is really
  /// over: "how was it?" (and I'm free again). The phone opening its call
  /// screen can bring the app back for a moment before the call even
  /// starts — that's not the end of it (owner).
  Future<void> _backFromCall() async {
    final id = state.call?.offerId;
    bool stillDialed() =>
        ref.mounted &&
        state.callStage == CallStage.dialed &&
        state.call?.offerId == id;
    Future<bool> onPhone() async {
      try {
        return (await ref.read(drivingDetectorProvider).status()).inCallNow;
      } catch (_) {
        return false;
      }
    }

    final at = _dialedAt;
    // Seconds after dialing: the call is still starting (the screen keeps
    // its "finished" button; the phone's "call over" also ends it).
    if (at != null && _now().difference(at) < const Duration(seconds: 10)) {
      return;
    }
    if (!stillDialed() || !_foreground) return;
    if (await onPhone()) return; // still talking: asked when it ends
    if (!stillDialed()) return;
    state = state.copyWith(callStage: CallStage.feedback);
    if (id != null) unawaited(_quietly(() => _backend.endCall(id)));
  }

  Future<void> _dial() async {
    final call = state.call;
    if (call == null || call.phone == null) return;
    if (state.callStage != CallStage.connecting) return;
    _dialedAt = _now();
    state = state.copyWith(callStage: CallStage.dialed);
    final since = _bothYesAt;
    _bothYesAt = null;
    final r = await ref.read(phoneDialerProvider).call(call.phone!);
    // The key number: from "both said yes" to the phone dialing.
    _event(
      'dial_started',
      ms: since == null
          ? null
          : DateTime.now().difference(since).inMilliseconds,
    );
    if (!ref.mounted) return;
    if (r == DialResult.calling || r == DialResult.openedDialer) {
      // Dialing: the background service needn't say "tap to call" too.
      unawaited(ref.read(drivingDetectorProvider).callHandled(call.offerId));
    }
    if (r == DialResult.failed || r == DialResult.unsupported) {
      // Couldn't open the phone: fall back to the in-app (simulated) call.
      state = state.copyWith(
        callStage: CallStage.inApp,
        call: RealCall(
          offerId: call.offerId,
          other: call.other,
          role: call.role,
          startedAt: call.startedAt,
          quick: call.quick,
          dialFailed: true,
        ),
      );
    }
  }

  /// Quick connect: cancel during the 5 seconds (reaches the other side).
  Future<void> cancelCall() async {
    final call = state.call;
    if (call == null || state.callStage != CallStage.connecting) return;
    if (_cancellingQuick == call.offerId) return;
    _stopVoice();
    _cancellingQuick = call.offerId;
    var cancelled = true;
    try {
      cancelled = await _backend.cancelCall(call.offerId);
    } on RealBackendException {
      // Offline: at least stop on this phone.
    } finally {
      _cancellingQuick = null;
    }
    if (!ref.mounted) return;
    if (!cancelled) {
      // Too late (the 5 seconds were over) — or the other side already
      // cancelled. Keep going; the next check tells which.
      _quickTooLate = call.offerId;
      return;
    }
    if (state.call?.offerId == call.offerId) {
      state = state.copyWith(callStage: CallStage.none, call: null);
    }
    await _quietly(() => _backend.endCall(call.offerId));
  }

  void finishCall() {
    _stopVoice();
    final id = state.call?.offerId;
    state = state.copyWith(callStage: CallStage.feedback);
    // Free both of us right away (feedback can wait).
    if (id != null) unawaited(_quietly(() => _backend.endCall(id)));
  }

  /// After the call: it was good / not again soon / we didn't talk.
  /// After the call: when to suggest them again (0 = any time) and
  /// whether we really talked. Skipping keeps the 3 quiet days (D-108).
  Future<void> afterCall(int days, {bool talked = true}) async {
    final call = state.call;
    state = state.copyWith(callStage: CallStage.none, call: null);
    _nextFeedback();
    if (call == null) return;
    try {
      await _backend.afterCall(call.offerId, days: days, talked: talked);
      _event('call_feedback_submitted');
      if (ref.mounted) _notify(RealNoticeKind.feedbackThanks);
    } on RealBackendException catch (e) {
      // At least free me for the next offer.
      await _quietly(() => _backend.endCall(call.offerId));
      if (ref.mounted) _setError(e.code);
    }
  }

  /// "When to suggest X again?" now — or after the one already on screen.
  void _askFeedback(RealCall call) {
    final shown = state.call;
    if (state.callStage == CallStage.feedback &&
        shown != null &&
        shown.offerId != call.offerId) {
      if (!_laterFeedback.any((c) => c.offerId == call.offerId)) {
        _laterFeedback.add(call);
      }
      return;
    }
    state = state.copyWith(callStage: CallStage.feedback, call: call);
  }

  /// The next call waiting for "when again?" (several in one drive).
  void _nextFeedback() {
    if (_laterFeedback.isEmpty || state.callStage != CallStage.none) return;
    state = state.copyWith(
      callStage: CallStage.feedback,
      call: _laterFeedback.removeAt(0),
    );
  }

  void skipFeedback() {
    final call = state.call;
    state = state.copyWith(callStage: CallStage.none, call: null);
    _nextFeedback();
    if (call != null) unawaited(_quietly(() => _backend.endCall(call.offerId)));
  }

  // ------------------------------------------------------------ invitations

  /// The text to share, with a link (or download link + code).
  Future<String?> createInviteMessage() async {
    String? message;
    await _run(() async {
      final inv = await _backend.createInvitation();
      message = inviteMessageFor(
        _l,
        token: inv.token,
        baseUrl: ref.read(inviteBaseUrlProvider),
        apkUrl: ref.read(apkUrlProvider),
        store: BackendConfig.store,
      );
    });
    return message;
  }

  /// A new invitation code, quietly (null = couldn't make one now).
  Future<String?> createInviteToken() async {
    try {
      return (await _backend.createInvitation()).token;
    } on RealBackendException {
      return null;
    }
  }

  /// Installed from a friend's Google Play link (1.3.0): their invitation
  /// opens by itself — once, on a phone with no account yet.
  Future<void> _inviteFromInstall() async {
    if (_store.getString(_referrerKey) != null) return;
    await _store.setString(_referrerKey, 'checked');
    final token = inviteFromReferrer(
      await ref.read(installReferrerProvider).get(),
    );
    if (token == null || !ref.mounted || state.invite != null) return;
    _event('invite_from_install');
    openInvite(token);
  }

  /// Phone-level (kept on sign-out): the install's invitation was looked at.
  static const _referrerKey = 'real.referrerChecked.v1';

  /// A link or code was opened on this phone.
  void openInvite(String token) {
    state = state.copyWith(invite: PendingInvite(token, loading: true));
    _openPendingInvite();
  }

  /// Returns false if [input] contains no invitation code.
  bool openInviteText(String input) {
    final token = parseInviteToken(input);
    if (token == null) return false;
    openInvite(token);
    return true;
  }

  Future<void> _openPendingInvite() async {
    final inv = state.invite;
    if (inv == null || state.phase != RealPhase.ready) return;
    try {
      final info = await _backend.getInvitation(inv.token);
      if (!ref.mounted || state.invite?.token != inv.token) return;
      state = state.copyWith(invite: PendingInvite(inv.token, info: info));
    } on RealBackendException catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(invite: null);
      _setError(e.code, show: true);
    }
  }

  Future<void> acceptInvite() async {
    final inv = state.invite;
    if (inv == null) return;
    final before = {...?state.snapshot?.friends.map((f) => f.id)};
    _joiningInvite = true;
    await _run(() async {
      final r = await _backend.acceptInvitation(inv.token);
      final name = inv.info?.inviterName;
      state = state.copyWith(invite: null);
      switch (r) {
        case AcceptResult.accepted:
        case AcceptResult.alreadyConnected:
          _notify(
            RealNoticeKind.connected,
            name: name,
            gender: inv.info?.inviterGender,
          );
        case AcceptResult.own:
        case AcceptResult.used:
        case AcceptResult.expired:
        case AcceptResult.notFound:
          _notify(RealNoticeKind.inviteProblem, code: r.name);
      }
    });
    try {
      await refresh();
      // The one I just joined through their invitation isn't news to me.
      _rememberFriends([
        for (final f in state.snapshot?.friends ?? const <RealProfile>[])
          if (!before.contains(f.id)) f.id,
      ]);
    } finally {
      _joiningInvite = false;
    }
  }

  void dismissInvite() => state = state.copyWith(invite: null);

  // ------------------------------------------------------------ safety

  Future<void> block(RealProfile p) async {
    await _run(() async {
      await _backend.block(p.id);
      _notify(RealNoticeKind.blocked, name: p.name, gender: p.gender);
    });
    await refresh();
  }

  // ------------------------------------------------------------ routines

  static const _routinesKey = 'real.routines.v1';

  List<Routine> _loadRoutines() {
    try {
      final raw = _store.getString(_routinesKey);
      if (raw == null) return const [];
      return [
        for (final r in jsonDecode(raw) as List)
          Routine.fromJson((r as Map).cast<String, Object?>()),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// Save routines here and hand them to the phone's alarm.
  Future<void> saveRoutines(List<Routine> list) async {
    await _ensureDevice();
    // A routine is useless if its notifications can't be shown.
    if (list.isNotEmpty) {
      await ref.read(drivingDetectorProvider).requestNotificationPermission();
    }
    await _storeRoutines(list);
    _notify(RealNoticeKind.saved);
  }

  // ------------------------------------------------------------ usual times

  static const _shareUsualKey = 'real.shareUsual.v1';

  /// "Friends see when I'm usually on the road" (item 4; off unless on).
  bool get shareUsualTimes => _store.getString(_shareUsualKey) == 'on';

  Future<void> setShareUsualTimes(bool on) async {
    await _store.setString(_shareUsualKey, on ? 'on' : null);
    state = state.copyWith();
    // The switch shows what friends really see: without an answer from the
    // server it goes back (and the user is told).
    if (!await _run(() => _backend.setUsualTimes(_usualTimes()))) {
      await _store.setString(_shareUsualKey, on ? null : 'on');
      if (ref.mounted) state = state.copyWith();
    }
  }

  /// My routines to my friends — only while sharing is on.
  Future<void> _shareUsual() async {
    if (!shareUsualTimes) return;
    await _quietly(() => _backend.setUsualTimes(_usualTimes()));
  }

  /// What friends see: my routines, or nothing (which deletes them there).
  List<UsualTime> _usualTimes() => [
    if (shareUsualTimes)
      for (final r in state.routines)
        if (r.weekdays.isNotEmpty)
          UsualTime(
            weekdays: r.weekdays,
            startMinute: r.minuteOfDay,
            minutes: r.durationMinutes,
            mode: r.mode,
          ),
  ];

  Future<void> _storeRoutines(List<Routine> list) async {
    state = state.copyWith(routines: list);
    unawaited(_shareUsual());
    await _store.setString(
      _routinesKey,
      jsonEncode([for (final r in list) r.toJson()]),
    );
    await ref
        .read(drivingDetectorProvider)
        .setRoutines(
          jsonEncode([
            for (final r in list)
              {
                'id': r.id,
                'days': r.weekdays.toList(),
                'hour': r.minuteOfDay ~/ 60,
                'minute': r.minuteOfDay % 60,
                'mode': r.mode.name,
                'minutes': r.durationMinutes,
                'circle': r.circleId ?? '',
                'enabled': true,
              },
          ]),
        );
  }

  /// A routine whose time is now, while I'm not free yet.
  Routine? dueRoutine(DateTime now) {
    if (myActiveAvailability(state, now) != null) return null;
    for (final r in state.routines) {
      final minutes = now.hour * 60 + now.minute;
      if (r.weekdays.contains(now.weekday) &&
          minutes >= r.minuteOfDay &&
          minutes - r.minuteOfDay <= 20) {
        return r;
      }
    }
    return null;
  }

  // ------------------------------------------------------------ contacts

  static const _contactsSyncKey = 'real.contactsSyncedAt';

  /// Friends from the phone's contacts: whoever has my number and whose
  /// number I have becomes a friend automatically (owner decision D-047).
  /// Only hashes of numbers leave the phone; names never do.
  /// [quiet]: no pop-up about the result (the first-run screen shows it).
  Future<void> syncContacts({
    bool ask = true,
    bool quiet = false,
    bool auto = false,
  }) async {
    if (!auto) await _store.setString(_contactsOffKey, null);
    final reader = ref.read(contactsReaderProvider);
    final allowed = ask
        ? await reader.requestPermission()
        : await reader.hasPermission();
    if (!ref.mounted) return;
    if (!allowed) {
      if (ask && !quiet) _notify(RealNoticeKind.contactsNoPermission);
      return;
    }
    final contacts = await reader.contacts();
    if (!ref.mounted) return;
    // Hash → the name saved on THIS phone (never sent anywhere).
    final saved = <String, String>{};
    for (final c in contacts) {
      final h = hashPhone(c.number);
      if (h == null || (saved[h]?.isNotEmpty ?? false)) continue;
      saved[h] = c.name.trim();
    }
    Future<void> body() async {
      // The server takes up to 5000 numbers at a time.
      final found = await _backend.syncContacts(saved.keys.take(5000).toList());
      if (!ref.mounted) return;
      _store.setString(_contactsSyncKey, _now().toIso8601String());
      final names = {..._localNames};
      for (final m in found) {
        final local = saved[m.hash] ?? '';
        if (local.trim().isNotEmpty) names[m.id] = local.trim();
      }
      _saveLocalNames(names);
      contactMatches = [
        for (final m in found)
          if (!m.isFriend) names[m.id] == null ? m : m.named(names[m.id]!),
      ];
      if (!quiet && ask && contactMatches.isEmpty) {
        _notify(RealNoticeKind.contactsNone);
      }
    }

    if (auto) {
      // In the background: no spinner, no error message.
      try {
        await body();
      } on RealBackendException {
        return;
      }
    } else {
      await _run(body);
    }
    if (ref.mounted) await refresh();
  }

  static const _seenMatchesKey = 'real.contactsSeen.v1';
  static const _localNamesKey = 'real.localNames.v1';
  static const _contactsOffKey = 'real.contactsOff.v1';

  /// Friend id → the name saved in MY contacts. Only on this phone.
  Map<String, String> get _localNames {
    try {
      return (jsonDecode(_store.getString(_localNamesKey) ?? '{}') as Map)
          .cast<String, String>();
    } catch (_) {
      return {};
    }
  }

  void _saveLocalNames(Map<String, String> names) {
    _store.setString(_localNamesKey, jsonEncode(names));
    // The background notifications use the same names.
    unawaited(ref.read(drivingDetectorProvider).setNames(names));
  }

  /// Contacts who use DriveTalk and aren't my friends yet (from the last
  /// search). Nobody is added unless I pick them.
  List<ContactMatch> contactMatches = const [];

  Set<String> get _seenMatches {
    try {
      return {
        ...(jsonDecode(_store.getString(_seenMatchesKey) ?? '[]') as List)
            .cast<String>(),
      };
    } catch (_) {
      return {};
    }
  }

  void _markSeen(Iterable<String> ids) {
    final all = {..._seenMatches, ...ids}.toList();
    final keep = all.length > 500 ? all.sublist(all.length - 500) : all;
    _store.setString(_seenMatchesKey, jsonEncode(keep));
  }

  /// Someone from my contacts joined since I last looked → one quiet card.
  ContactMatch? get newContactMatch {
    final seen = _seenMatches;
    return contactMatches.where((m) => !seen.contains(m.id)).firstOrNull;
  }

  /// The list was shown: what's in it isn't "new" any more.
  void markMatchesSeen() => _markSeen(contactMatches.map((m) => m.id));

  /// Add the people I picked — connected at once.
  Future<void> addContacts(List<ContactMatch> picked) async {
    if (picked.isEmpty) return;
    _markSeen(picked.map((m) => m.id));
    final ids = {for (final m in picked) m.id};
    _rememberFriends(ids); // I added them: no "X added you" card
    final ok = await _run(() async {
      final names = await _backend.addContacts(ids.toList());
      if (!ref.mounted) return;
      contactMatches = [
        for (final m in contactMatches)
          if (!ids.contains(m.id)) m,
      ];
      if (names.isNotEmpty) {
        _notify(RealNoticeKind.contactsFound, name: names.join(', '));
      }
    });
    if (ok) _event('contacts_added');
    await refresh();
  }

  /// People I removed — to bring someone back. null = couldn't load.
  Future<List<ContactMatch>?> removedFriends() async {
    try {
      final names = _localNames;
      return [
        for (final m in await _backend.removedFriends())
          names[m.id] == null ? m : m.named(names[m.id]!),
      ];
    } on RealBackendException catch (e) {
      _setError(e.code);
      return null;
    }
  }

  /// Bring back someone I removed: friends again at once.
  Future<bool> restoreFriend(ContactMatch m) async {
    var ok = false;
    _rememberFriends([m.id]);
    await _run(() async => ok = await _backend.restoreFriend(m.id));
    if (ok) _notify(RealNoticeKind.contactsFound, name: m.name);
    await refresh();
    return ok;
  }

  /// "Not this one" on the new-contact card.
  void dismissMatch(ContactMatch m) {
    _markSeen([m.id]);
    state = state.copyWith();
  }

  /// How much I want to talk with this friend: 0 (never offer) – 5 (first).
  Future<void> setRating(RealProfile friend, int rating) async {
    await _run(() => _backend.setRating(friend.id, rating.clamp(0, 5)));
    await refresh();
  }

  /// "Cancel the pause" on a friend's card (D-113).
  Future<void> clearPause(RealProfile friend) async {
    await _run(() => _backend.clearPause(friend.id));
    await refresh();
  }

  /// Quick connect with one friend (D-112).
  Future<void> setQuick(RealProfile friend, bool on) async {
    await _run(() => _backend.setQuick(friend.id, on));
    _seenQuickAsk(friend.id);
    await refresh();
  }

  static const _quickAsksKey = 'real.quickAsksSeen.v1';
  static const _quickIntroKey = 'real.quickIntro.v1';

  Set<String> get _quickAsksSeen {
    final raw = _store.getString(_quickAsksKey);
    if (raw == null) return {};
    try {
      return (jsonDecode(raw) as List).cast<String>().toSet();
    } catch (_) {
      return {};
    }
  }

  void _seenQuickAsk(String id) {
    final seen = _quickAsksSeen..add(id);
    _store.setString(_quickAsksKey, jsonEncode(seen.toList()));
  }

  /// A friend turned quick connect on for me (and I haven't): asked once,
  /// only here in the app.
  RealProfile? get quickAsk {
    final snap = state.snapshot;
    if (snap == null) return null;
    final seen = _quickAsksSeen;
    for (final f in snap.friends) {
      if (snap.quickTheirs.contains(f.id) &&
          !snap.quickMine.contains(f.id) &&
          !seen.contains(f.id)) {
        return f;
      }
    }
    return null;
  }

  void dismissQuickAsk(RealProfile f) {
    _seenQuickAsk(f.id);
    state = state.copyWith();
  }

  /// Once: "quick connect" exists (when I have friends and use none).
  bool get showQuickIntro {
    final snap = state.snapshot;
    return snap != null &&
        snap.friends.isNotEmpty &&
        snap.quickMine.isEmpty &&
        _store.getString(_quickIntroKey) == null;
  }

  void dismissQuickIntro() {
    _store.setString(_quickIntroKey, 'seen');
    state = state.copyWith();
  }

  static const _keepInactiveKey = 'real.keepInactive.v1';

  /// A friend who hasn't opened the app for a week (maybe removed it):
  /// suggest removing them, once per friend.
  RealProfile? get inactiveFriend {
    final snap = state.snapshot;
    if (snap == null) return null;
    final kept = _keptInactive;
    for (final f in snap.friends) {
      if ((snap.inactiveDays[f.id] ?? 0) >= 7 && !kept.contains(f.id)) {
        return f;
      }
    }
    return null;
  }

  Set<String> get _keptInactive {
    try {
      return {
        ...(jsonDecode(_store.getString(_keepInactiveKey) ?? '[]') as List)
            .cast<String>(),
      };
    } catch (_) {
      return {};
    }
  }

  /// "Keep them" on the inactive card.
  void keepInactive(RealProfile f) {
    _store.setString(_keepInactiveKey, jsonEncode([..._keptInactive, f.id]));
    state = state.copyWith();
  }

  /// "Send feedback" (settings): a short note to the owner.
  Future<bool> sendFeedback(String text) async {
    if (text.trim().isEmpty) return false;
    final ok = await _run(
      () =>
          _backend.sendFeedback(text.trim(), build: ref.read(appBuildProvider)),
    );
    if (ok) _notify(RealNoticeKind.feedbackThanks);
    return ok;
  }

  /// "Report a problem" (owner): the note plus what the test tab shows —
  /// versions, states, the phone's log; no friends' names, no numbers,
  /// never words from the voice (D-143).
  Future<bool> reportProblem(String text) async {
    if (text.trim().isEmpty) return false;
    await _loadDriving();
    final p = await phonePermissions();
    final details = [
      diagnostics(forReport: true),
      'permissions: '
          '${[for (final k in PhonePermission.values) '${k.name}=${p.has(k) ? 'ok' : 'NO'}'].join(', ')}',
    ].join('\n');
    final ok = await _run(
      () => _backend.sendFeedback(
        text.trim(),
        build: ref.read(appBuildProvider),
        details: details,
      ),
    );
    if (ok) _notify(RealNoticeKind.feedbackThanks);
    return ok;
  }

  /// Owner only: people by name or phone number, with their state on the
  /// server (null = couldn't load / not owner). A number is hashed here.
  Future<List<Map<String, Object?>>?> ownerLookup(String query) async {
    final q = query.trim();
    final digits = q.replaceAll(RegExp(r'[^0-9+]'), '');
    final hash = digits.length >= 9 ? hashPhone(q) : null;
    try {
      return await _backend.ownerLookup(hash ?? q);
    } on RealBackendException catch (e) {
      _notOwner(e);
      return null;
    }
  }

  /// Owner only: feedback and reports (null = couldn't load / not owner).
  Future<List<OwnerNote>?> ownerNotes({required bool reports}) async {
    try {
      return reports
          ? await _backend.ownerReports()
          : await _backend.ownerFeedback();
    } on RealBackendException catch (e) {
      _notOwner(e);
      return null;
    }
  }

  /// The server doesn't know this account as the owner (e.g. the code was
  /// entered before the server could check it): lock, so entering the
  /// code again registers it.
  void _notOwner(RealBackendException e) {
    if (e.code == 'not_owner') {
      lockAdmin();
    } else {
      _setError(e.code);
    }
  }

  /// Owner numbers (totals only). null = couldn't load.
  Future<Map<String, num?>?> appStats(int days) async {
    try {
      return await _backend.appStats(days);
    } on RealBackendException catch (e) {
      _notOwner(e);
      return null;
    }
  }

  // ------------------------------------------------- calm & private (D-106)

  /// Why [friend] (free) can't be asked right now — null when unknown.
  Future<String?> askWhy(RealProfile friend) async {
    try {
      return await _backend.askWhy(friend.id);
    } on RealBackendException {
      return null;
    }
  }

  /// The friend I'm tapping right now.
  String? _tapping;

  /// Tap a free friend (Home, the widget, "X is on the way"): I'm marked
  /// free for 30 minutes if I'm not, and they're asked. A question with
  /// them that appears as I become free is never shown: no second "talk?"
  /// (owner).
  Future<bool> tapFriend(RealProfile friend) async {
    _tapping = friend.id;
    try {
      final now = _now();
      if (myActiveAvailability(state, now) == null) {
        // Free to the people I chose ("available to"), as on Home.
        if (!await quickStart(AvailabilityMode.free)) return false;
      } else {
        _react(state.snapshot!);
      }
      if (!ref.mounted) return false;
      final me = state.myId ?? '';
      final auto = state.snapshot?.offers
          .where(
            (o) =>
                o.status == OfferStatus.pending &&
                !o.quick &&
                o.otherId(me) == friend.id &&
                _myAnswer(state, o) == null,
          )
          .firstOrNull;
      // They already said yes to it: my yes connects us (and I call).
      if (auto != null && auto.myAnswer(friend.id) == true) {
        await respond(auto, accept: true);
        return true;
      }
      if (auto != null) {
        // The server replaces it with my direct ask (server 62)…
        if (await askFriend(friend, quiet: true)) return true;
        if (!ref.mounted) return false;
        // …an older server says "busy": the question itself takes my yes.
        await respond(auto, accept: true);
        return true;
      }
      // Quick connect may already be connecting us.
      final connecting =
          state.snapshot?.offers.any(
            (o) =>
                o.otherId(state.myId ?? '') == friend.id &&
                o.status == OfferStatus.accepted &&
                !o.callOver,
          ) ??
          false;
      if (connecting) return true;
      return await askFriend(friend);
    } finally {
      _tapping = null;
    }
  }

  /// Tap a free friend: ask them now (my tap is my yes). True if asked.
  Future<bool> askFriend(RealProfile friend, {bool quiet = false}) async {
    _stopVoice();
    // My own open question gives way — once the server really asked (it
    // cancels mine then); otherwise I keep waiting for it as before.
    final w = waitingOffer(state, _now());
    String? result;
    final ok = await _run(() async {
      result = await _backend.askFriend(friend.id);
    });
    if (w != null && result == 'asked') _markHandled(w.id);
    if (ok && result != 'asked') {
      // They tapped me at the same moment: their question is already open,
      // and my tap is my yes to it.
      await refresh();
      if (!ref.mounted) return false;
      final now = _now();
      final theirs = state.snapshot?.offers
          .where(
            (o) =>
                o.askedBy(friend.id) &&
                o.status == OfferStatus.pending &&
                now.isBefore(o.expiresAt) &&
                _myAnswer(state, o) == null,
          )
          .firstOrNull;
      if (theirs != null) {
        await respond(theirs, accept: true);
        return true;
      }
    }
    if (ok && result != 'asked' && !quiet && ref.mounted) {
      _notify(
        RealNoticeKind.askFailed,
        name: friend.name,
        gender: friend.gender,
        code: result,
      );
    }
    if (result == 'asked') _event('ask_friend');
    await refresh();
    return result == 'asked';
  }

  /// While driving: the regular screen for a moment (or back).
  void showNormalView(bool on) {
    final mine = myActiveAvailability(state, _now());
    state = state.copyWith(normalViewFor: on ? mine?.startedAt : null);
  }

  /// During a call: the main screen for a moment (or back to the call).
  void hideCall(bool hide) {
    state = state.copyWith(callHiddenFor: hide ? state.call?.offerId : null);
  }

  /// "Still free" after a question I didn't answer.
  Future<void> stillFree() async {
    await _run(_backend.stillFree);
    await refresh();
  }

  /// "Ready now": the first quiet minutes of an automatic trip end.
  Future<void> readyNow() async {
    await _run(_backend.readyNow);
    await refresh();
  }

  /// After trips with no answer: keep automatic detection (or turn it off).
  Future<void> keepAuto({required bool keep}) async {
    await _run(_backend.keepAuto);
    if (!keep) {
      await disableAutoDriving();
    } else {
      await refresh();
    }
  }

  /// More minutes on my free time.
  Future<void> extendAvailability(int minutes) async {
    await _run(() => _backend.extendAvailability(minutes));
    await refresh();
    if (ref.mounted) unawaited(_watchWhileFree());
  }

  /// "Free without my name" (friends see only how many are free).
  Future<void> setAnonymous(bool on) async {
    await _run(() => _backend.setSettings(anonymous: on));
    await refresh();
  }

  /// In a call, look simply not free.
  Future<void> setHideInCall(bool on) async {
    await _run(() => _backend.setSettings(hideInCall: on));
    await refresh();
  }

  /// One quiet-hours schedule (minutes after midnight); null = none. [days]:
  /// bit 0 = Sunday … bit 6 = Saturday (127 = every day; null = as before).
  Future<void> setQuietHours(int? from, int? to, {int? days}) async {
    if (from == null || to == null) return setQuietRanges(const []);
    final cur = state.snapshot?.status.quietRanges ?? const <QuietRange>[];
    await setQuietRanges([
      QuietRange(from, to, days ?? cur.firstOrNull?.days),
      ...cur.skip(1),
    ]);
  }

  /// All quiet-hours schedules at once (D-124; up to 4, empty = none).
  Future<void> setQuietRanges(List<QuietRange> ranges) async {
    await _run(
      () => _backend.setQuietRanges(
        ranges.take(4).toList(),
        timeZone: ref.read(timeZoneProvider),
      ),
    );
    await refresh();
  }

  /// Keep a friend who added me from their contacts.
  Future<void> approveFriend(RealProfile f) async {
    _rememberFriends([f.id]);
    final ok = await _run(() => _backend.approveFriend(f.id));
    if (ok && ref.mounted) {
      _notify(RealNoticeKind.friendKept, name: f.name, gender: f.gender);
    }
    await refresh();
  }

  /// Owner only: crash notes (null = couldn't load / not owner).
  Future<List<OwnerNote>?> ownerCrashes() async {
    try {
      return await _backend.ownerCrashes();
    } on RealBackendException catch (e) {
      _notOwner(e);
      return null;
    }
  }

  static const _crashesKey = 'real.crashes.v1';

  /// A crash: a short technical note to the owner (no personal data).
  /// Kept on the phone until it reaches the server.
  Future<void> reportCrash(String kind, Object error, StackTrace? stack) async {
    final note = {
      'kind': kind,
      'message': _short('$error', 500),
      'stack': _short('${stack ?? ''}', 4000),
    };
    final queue = _crashQueue()..add(note);
    await _store.setString(
      _crashesKey,
      jsonEncode(queue.length > 5 ? queue.sublist(queue.length - 5) : queue),
    );
    await flushCrashes();
  }

  List<Map<String, dynamic>> _crashQueue() {
    try {
      return [
        for (final x
            in jsonDecode(_store.getString(_crashesKey) ?? '[]') as List)
          Map<String, dynamic>.from(x as Map),
      ];
    } catch (_) {
      return [];
    }
  }

  var _flushing = false;

  /// Send crash notes waiting on the phone (after a restart too).
  Future<void> flushCrashes() async {
    if (_flushing || _backend.userId == null) return;
    final queue = _crashQueue();
    if (queue.isEmpty) return;
    _flushing = true;
    try {
      for (final c in queue) {
        await _backend.reportCrash(
          build: '${ref.read(appBuildProvider) ?? ''}',
          kind: '${c['kind']}',
          message: _scrub('${c['message']}'),
          stack: _scrub('${c['stack']}'),
        );
      }
      await _store.setString(_crashesKey, null);
    } catch (_) {
      // Next start.
    } finally {
      _flushing = false;
    }
  }

  static String _short(String s, int max) =>
      s.length <= max ? s : s.substring(0, max);

  /// A crash note never carries ids, numbers or emails (an error's text can
  /// include the input or a web address): replaced before sending. Also
  /// covers notes the Android side wrote.
  @visibleForTesting
  static String scrubCrashText(String s) => s
      .replaceAll(
        RegExp(
          r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
          r'[0-9a-fA-F]{4}-[0-9a-fA-F]{12}',
        ),
        '<id>',
      )
      .replaceAll(RegExp(r'[\w.+-]+@[\w-]+\.[\w.]+'), '<email>')
      .replaceAll(RegExp(r'\+?\d[\d\s-]{6,}\d'), '<number>');

  static String _scrub(String s) => scrubCrashText(s);

  /// Hide my status from friends (and theirs from me). Offers go on.
  Future<void> setHideStatus(bool hide) async {
    await _run(() => _backend.setHideStatus(hide));
    await refresh();
  }

  Future<void> _maybeSyncContacts() async {
    final last = DateTime.tryParse(_store.getString(_contactsSyncKey) ?? '');
    // Permission taken away since the last sync: remove what was uploaded.
    if (last != null &&
        !await ref.read(contactsReaderProvider).hasPermission()) {
      try {
        await _backend.clearContactHashes();
        await _store.setString(_contactsSyncKey, null);
        await _store.setString(_localNamesKey, null);
      } on RealBackendException {
        // Next time.
      }
      return;
    }
    if (last != null && _now().difference(last) < const Duration(hours: 12)) {
      return;
    }
    if (_store.getString(_contactsOffKey) != null) return;
    await syncContacts(ask: false, auto: true);
  }

  /// Null: the list didn't arrive (the screen says so, never "nobody").
  Future<List<RealProfile>?> blockedPeople() async {
    try {
      return await _backend.blockedPeople();
    } on RealBackendException catch (e) {
      _setError(e.code);
      return null;
    }
  }

  Future<void> unblock(RealProfile p) async {
    await _run(() async {
      final back = await _backend.unblock(p.id);
      _notify(
        back ? RealNoticeKind.unblockedReconnected : RealNoticeKind.unblocked,
        name: p.name,
        gender: p.gender,
      );
    });
    await refresh();
  }

  // ------------------------------------------------------------ who sees me

  static const _presetsKey = 'real.presetCircles.v1';
  static const _addNumberKey = 'real.addNumberLater.v1';
  static const _knownFriendsKey = 'real.knownFriends.v1';
  var _joiningInvite = false;

  Set<String>? get _knownFriends {
    final raw = _store.getString(_knownFriendsKey);
    if (raw == null) return null;
    try {
      return {for (final x in jsonDecode(raw) as List) x as String};
    } catch (_) {
      return null;
    }
  }

  void _rememberFriends(Iterable<String> ids) {
    final all = {...?_knownFriends, ...ids}.toList();
    final keep = all.length > 1000 ? all.sublist(all.length - 1000) : all;
    _store.setString(_knownFriendsKey, jsonEncode(keep));
  }

  static const _pendingSyncKey = 'real.pendingSync.v1';

  /// Pending "keep?" questions already checked against my contacts.
  final _pendingChecked = <String>{};

  /// Someone added me and the server doesn't know I have their number
  /// (e.g. they joined after my last contacts search): look again first,
  /// so I'm not asked about someone I do have saved.
  Future<void> _checkPending(RealSnapshot snap) async {
    final fresh = snap.status.pending.difference(_pendingChecked);
    if (fresh.isEmpty) return;
    _pendingChecked.addAll(fresh);
    // At most every 6 hours: a cold start shouldn't use up the day's
    // contact searches (shared with "search again" and the test screen).
    final last = DateTime.tryParse(_store.getString(_pendingSyncKey) ?? '');
    if (last != null && _now().difference(last) < const Duration(hours: 6)) {
      return;
    }
    await _store.setString(_pendingSyncKey, _now().toIso8601String());
    final synced = _store.getString(_contactsSyncKey) != null;
    if (synced &&
        _store.getString(_contactsOffKey) == null &&
        await ref.read(contactsReaderProvider).hasPermission()) {
      await syncContacts(ask: false, quiet: true, auto: true);
    }
    if (ref.mounted) state = state.copyWith();
  }

  /// Someone who added me from their contacts and waits for my "keep"
  /// (after my contacts were checked again).
  RealProfile? get pendingFriend {
    final snap = state.snapshot;
    if (snap == null) return null;
    for (final id in snap.status.pending) {
      if (!_pendingChecked.contains(id)) continue;
      if (snap.friend(id) case final f?) return f;
    }
    return null;
  }

  /// A friend who appeared without me adding them on this phone: they
  /// found me in their contacts, or used my invitation. One card each.
  RealProfile? get newFriend {
    final known = _knownFriends;
    if (known == null || _joiningInvite) return null;
    final pending = state.snapshot?.status.pending ?? const {};
    return state.snapshot?.friends
        .where((f) => !known.contains(f.id) && !pending.contains(f.id))
        .firstOrNull;
  }

  void dismissNewFriend(RealProfile f) {
    _rememberFriends([f.id]);
    state = state.copyWith();
  }

  /// Whether my number was read from the server (so "no number" is real,
  /// not just "not loaded yet").
  var _phoneKnown = false;

  /// "Add your number so friends find you" — when I have none (again a
  /// week after "not now").
  bool get showAddNumber {
    if (!_phoneKnown || state.myPhone != null) return false;
    final later = DateTime.tryParse(_store.getString(_addNumberKey) ?? '');
    return later == null || _now().difference(later) > const Duration(days: 7);
  }

  void addNumberLater() {
    _store.setString(_addNumberKey, _now().toIso8601String());
    state = state.copyWith();
  }

  static const _permIntroKey = 'real.permIntro.v1';

  /// The first "I have time" on a phone that will ask questions (Android):
  /// one short note about them first.
  bool get needsPermissionIntro =>
      state.driving.supported && _store.getString(_permIntroKey) == null;

  void markPermissionIntroShown() => _store.setString(_permIntroKey, 'shown');

  /// "What's new" (owner): shown once to people who had the app before;
  /// raise [_whatsNewId] when the lines in app_he.arb change.
  static const _whatsNewId = '170';
  static const _whatsNewKey = 'real.whatsNew.v1';

  bool get showWhatsNew =>
      state.firstRun == null && _store.getString(_whatsNewKey) != _whatsNewId;

  void dismissWhatsNew() {
    _store.setString(_whatsNewKey, _whatsNewId);
    state = state.copyWith();
  }

  // ------------------------------------------------- first call, 🔥 (D-159)

  /// Talks through the app (both said yes and someone said "we talked").
  int get talkCount => state.snapshot?.talkCount ?? 0;

  /// Celebrated once each (owner): the first talk, then 5, 10, 25, 50, 100.
  static const milestones = [1, 5, 10, 25, 50, 100];
  static const _milestoneKey = 'real.milestone.v1';

  /// A milestone reached and not celebrated yet, or null. People who had
  /// talks before this version start from where they are (no old parties).
  int? get milestoneDue {
    final seen = int.tryParse(_store.getString(_milestoneKey) ?? '');
    if (seen == null || state.firstRun != null) return null;
    final reached = milestones.lastWhere(
      (m) => m <= talkCount,
      orElse: () => 0,
    );
    return reached > seen ? reached : null;
  }

  void milestoneSeen(int m) {
    _store.setString(_milestoneKey, '$m');
    state = state.copyWith();
  }

  static const _autoYesLockKey = 'real.autoYesLock.v1';

  /// ⚡ auto-yes waits for the first talk — for people who joined with this
  /// version only (nothing is taken from anyone).
  bool get autoYesLocked =>
      _store.getString(_autoYesLockKey) != null &&
      !state.cached &&
      talkCount == 0;

  /// The first party says "unlocked" (it was locked for me).
  bool get autoYesWasLocked => _store.getString(_autoYesLockKey) != null;

  /// "Your first talk" in 3 steps on Home, until the first talk.
  bool get showJourney =>
      state.firstRun == null &&
      state.snapshot != null &&
      // The saved screen has no talks: wait for the server's answer.
      !state.cached &&
      talkCount == 0;

  /// I was free at least once (step 2 of the journey; also a trip).
  bool get wasFree =>
      _store.getString(_usedFreeKey) != null ||
      myActiveAvailability(state, _now()) != null;

  static const _quickOffKey = 'real.quickOff.v1';

  /// Quick connect is gone (owner, D-161): my old ones are turned off once,
  /// so nothing happens that I can no longer see or change.
  var _quickOffRunning = false;

  Future<void> _quickOff(RealSnapshot snap) async {
    if (_store.getString(_quickOffKey) != null || _quickOffRunning) return;
    _quickOffRunning = true;
    try {
      for (final id in snap.quickMine) {
        await _backend.setQuick(id, false);
      }
      _store.setString(_quickOffKey, 'done');
    } on RealBackendException {
      // Next time.
    } finally {
      _quickOffRunning = false;
    }
  }

  static const _namesCheckedKey = 'real.namesChecked.v1';
  DateTime? _lastNameSync;

  /// Friends already looked up in my contacts (kept, so a friend who just
  /// isn't in my contacts doesn't cost a contacts search on every start).
  Set<String> get _namesCheckedFor {
    try {
      return (jsonDecode(_store.getString(_namesCheckedKey) ?? '[]') as List)
          .cast<String>()
          .toSet();
    } catch (_) {
      return {};
    }
  }

  /// A new friend I have no contact name for yet (e.g. joined with Google
  /// after my last sync): look in my contacts now, quietly, so I see the
  /// name I saved — not their Google name (owner).
  void _nameNewFriends(RealSnapshot snap) {
    if (_store.getString(_contactsSyncKey) == null ||
        _store.getString(_contactsOffKey) != null) {
      return;
    }
    final names = _localNames;
    final checked = _namesCheckedFor;
    final unknown = [
      for (final f in snap.friends)
        if (!names.containsKey(f.id) && !checked.contains(f.id)) f.id,
    ];
    if (unknown.isEmpty) return;
    final now = _now();
    if (_lastNameSync != null &&
        now.difference(_lastNameSync!) < const Duration(minutes: 2)) {
      return;
    }
    _store.setString(
      _namesCheckedKey,
      jsonEncode({..._namesCheckedFor, ...unknown}.toList()),
    );
    _lastNameSync = now;
    unawaited(syncContacts(ask: false, auto: true));
  }

  void _noteProgress(RealSnapshot snap) {
    unawaited(_quickOff(snap));
    _nameNewFriends(snap);
    if (_store.getString(_milestoneKey) == null) {
      final n = snap.talkCount;
      _store.setString(
        _milestoneKey,
        '${milestones.lastWhere((m) => m <= n, orElse: () => 0)}',
      );
    }
  }

  static const _healthHideKey = 'real.healthHide.v1';

  /// A phone setting that stops the app working, or null (owner: one line
  /// on Home with a fix). The microphone only when voice is on; hidden by
  /// the user: not again for a week.
  Future<PhonePermission?> healthIssue() async {
    if (state.firstRun != null) return null;
    final p = await phonePermissions();
    if (!p.supported) return null;
    final hidden = _store.getString(_healthHideKey)?.split('|');
    final hiddenWhat = hidden != null && hidden.length == 2 ? hidden[0] : null;
    final hiddenAt = hidden != null && hidden.length == 2
        ? DateTime.tryParse(hidden[1])
        : null;
    for (final k in [
      PhonePermission.notifications,
      PhonePermission.background,
      PhonePermission.calls,
      if (state.prefs.voice) PhonePermission.mic,
    ]) {
      if (p.has(k)) continue;
      if (hiddenWhat == k.name &&
          hiddenAt != null &&
          _now().difference(hiddenAt) < const Duration(days: 7)) {
        continue;
      }
      return k;
    }
    return null;
  }

  void hideHealthIssue(PhonePermission p) =>
      _store.setString(_healthHideKey, '${p.name}|${_now().toIso8601String()}');

  static const _permAskKey = 'real.permAsk.v2';

  /// Permissions this phone was already asked about (the first steps, or
  /// this note). Before this was kept: the four of the first steps.
  Set<String> get _permsAsked =>
      _store.getString(_permAskKey)?.split(',').toSet() ??
      {'notifications', 'calls', 'mic', 'background'};

  void _markPermsAsked() => _store.setString(
    _permAskKey,
    PhonePermission.values.map((p) => p.name).join(','),
  );

  /// An update that needs a NEW permission (e.g. "full screen", D-130) and
  /// it's missing: Home shows the list with "allow all", once. Not on every
  /// update (owner, D-136).
  Future<bool> shouldAskMissingPermissions() async {
    if (state.firstRun != null) return false;
    final asked = _permsAsked;
    if (PhonePermission.values.every((k) => asked.contains(k.name))) {
      return false;
    }
    final p = await phonePermissions();
    if (!p.supported) return false;
    final fresh = PhonePermission.values.where(
      (k) => !asked.contains(k.name) && !p.has(k),
    );
    if (fresh.isEmpty) return false;
    _markPermsAsked();
    return true;
  }

  /// Family / friends / work, once (empty; the server remembers it too).
  Future<void> _ensurePresets({bool thenRefresh = false}) async {
    if (_store.getString(_presetsKey) != null) return;
    try {
      await _backend.ensurePresetCircles([
        _l.circleFamily,
        _l.circleFriends,
        _l.circleWork,
      ]);
      await _store.setString(_presetsKey, 'done');
      if (thenRefresh && ref.mounted) await refresh();
    } on RealBackendException {
      // Next start.
    }
  }

  /// Who in this circle sees that I'm free (always / never / some modes).
  Future<bool> setCircleRule(RealCircle circle, ShowRule rule) =>
      saveCircle(circle.copyWith(show: rule));

  /// "Everyone else" (friends in none of my circles).
  Future<void> setOthersRule(ShowRule rule) async {
    await _run(() async {
      await _backend.setOthersVisibility(rule.modes);
      _notify(RealNoticeKind.saved);
    });
    _lastNudge = null; // who can be asked may have changed: look now
    await refresh();
  }

  /// Put a friend in exactly these circles of mine.
  Future<void> setFriendCircles(RealProfile f, Set<String> circleIds) async {
    final circles = state.snapshot?.circles ?? const <RealCircle>[];
    await _run(() async {
      for (final c in circles) {
        final inIt = c.memberIds.contains(f.id);
        final want = circleIds.contains(c.id);
        if (inIt == want) continue;
        await _backend.saveCircle(
          c.copyWith(
            memberIds: {
              for (final m in c.memberIds)
                if (m != f.id) m,
              if (want) f.id,
            },
          ),
        );
      }
    });
    _lastNudge = null;
    await refresh();
  }

  Future<bool> saveCircle(RealCircle circle) async {
    final ok = await _run(() async {
      await _backend.saveCircle(circle);
      _notify(RealNoticeKind.saved);
    });
    _lastNudge = null;
    await refresh();
    return ok;
  }

  Future<void> deleteCircle(RealCircle circle) async {
    final mine = myActiveAvailability(state, _now());
    final ok = await _run(() => _backend.deleteCircle(circle.id));
    if (ok) {
      // Routines for that group go back to "everyone" (else they'd fail).
      final routines = state.routines;
      if (routines.any((r) => r.circleId == circle.id)) {
        await _storeRoutines([
          for (final r in routines)
            r.circleId == circle.id ? r.withoutCircle() : r,
        ]);
      }
      // The server ends free time that was only for that group: the
      // background watcher stops too.
      if (mine != null && mine.circleId == circle.id) {
        await ref.read(drivingDetectorProvider).stopAvailable();
      }
    }
    await refresh();
  }

  Future<void> unmatch(RealProfile p) async {
    await _run(() async {
      await _backend.unmatch(p.id);
      _notify(RealNoticeKind.unmatched, name: p.name, gender: p.gender);
    });
    await refresh();
  }

  Future<void> report(RealProfile p, ReportReason reason) async {
    await _run(() async {
      await _backend.report(p.id, reason);
      _notify(RealNoticeKind.reported);
    });
  }

  // ------------------------------------------------------------ diagnostics

  /// Text for "copy test info": no keys, tokens, phone numbers or full ids.
  String? _widgetSent;

  /// The "who's free now" widget gets what the home screen shows (D-133);
  /// it also refreshes itself (push / every 30 minutes) with the device
  /// token, made here if the phone has none yet.
  void _updateWidget(DateTime now) {
    if (!state.driving.friendsWidget) return;
    if (!state.driving.configured) unawaited(_quietly(_ensureDevice));
    final json = jsonEncode([
      for (final (p, a) in [
        ...freeFriends(state, now),
        ...busyFriends(state, now),
      ])
        {
          'id': p.id,
          'name': p.name,
          'mode': a.mode.name,
          'until': a.expiresAt.toUtc().toIso8601String(),
          'busy': a.inCallAt(now),
        },
    ]);
    if (json == _widgetSent) return;
    _widgetSent = json;
    unawaited(
      _quietly(() => ref.read(drivingDetectorProvider).setWidgetFriends(json)),
    );
  }

  /// Test screen: "why isn't this number among my contacts here?" (D-132).
  /// Each line is one step: the number, my contacts, the server.
  Future<List<String>> whyNotShown(String raw) async {
    final l = _l;
    final e = e164Phone(raw);
    if (e == null) return [l.whyBadNumber];
    final lines = [l.whyNumber(e)];
    final reader = ref.read(contactsReaderProvider);
    if (!await reader.hasPermission()) {
      lines.add(l.whyNoContacts);
    } else {
      final saved = (await reader.contacts())
          .where((c) => e164Phone(c.number) == e)
          .firstOrNull;
      lines.add(
        saved == null
            ? l.whyNotInContacts
            : l.whyInContacts(saved.name, saved.number),
      );
    }
    try {
      final r = await _backend.contactCheck(hashPhone(raw)!);
      lines.add(switch (r) {
        'me' => l.whyMe,
        'not_user' => l.whyNotUser,
        'friend' => l.whyFriend,
        'removed' => l.whyRemoved,
        'blocked' => l.whyBlocked,
        'rate_limited' => l.whyRateLimited,
        'old_server' => l.whyOldServer,
        _ => l.whyUser,
      });
    } on RealBackendException {
      lines.add(l.realErrorOffline);
    }
    return lines;
  }

  /// The phone's own state (and log), fresh — before copying the test info.
  Future<void> reloadDriving() => _loadDriving();

  String diagnostics({bool forReport = false}) {
    final s = state;
    final now = _now();
    final snap = s.snapshot;
    final mine = myActiveAvailability(s, now);
    final lastOffer = snap?.offers.isEmpty ?? true
        ? null
        : (snap!.offers.toList()
                ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt)))
              .first;
    String short(String? id) =>
        id == null ? '—' : (id.length <= 6 ? id : id.substring(0, 6));
    String time(DateTime? t) => t == null
        ? '—'
        : '${t.hour.toString().padLeft(2, '0')}:'
              '${t.minute.toString().padLeft(2, '0')}:'
              '${t.second.toString().padLeft(2, '0')}';
    return [
      'DriveBond — test info',
      'version: ${ref.read(appVersionProvider)}',
      'mode: real',
      'server: ${BackendConfig.backendHost}',
      'configured: ${_backend.isConfigured}',
      'server schema: ${state.serverSchema ?? '?'} (app needs $kRequiredSchema)',
      'phase: ${s.phase.name}',
      'user: ${short(_backend.userId)}',
      'live: ${s.live.name}',
      'realtime tables: ${_backend.realtimeTables.isEmpty ? '—' : [for (final e in _backend.realtimeTables.entries) '${e.key}=${e.value ? 'ok' : 'FAILED'}'].join(', ')}',
      if (_backend.liveNote != null) 'live note: ${_backend.liveNote}',
      'friends: ${snap?.friends.length ?? 0}',
      'me available: ${mine == null ? 'no' : '${mine.mode.name}, ${mine.minutesLeftAt(now)} min left'}',
      'friends free now: ${freeFriends(s, now).length}',
      'last offer: ${lastOffer == null ? '—' : '${lastOffer.status.name}, my answer ${lastOffer.myAnswer(snap!.me.id) ?? 'none'}, ${time(lastOffer.updatedAt)}'}',
      'call stage: ${s.callStage.name}${s.call == null ? '' : ' (${s.call!.role.name})'}',
      'phone shared: ${s.myPhone != null ? 'yes' : 'no'}',
      'auto driving: ${s.driving.enabled ? 'on' : 'off'}'
          '${s.driving.supported ? '' : ' (unsupported)'}'
          '${s.driving.permission ? '' : ' (no permission)'}'
          '${s.driving.inVehicle ? ', in vehicle' : ''}'
          // Battery saving may stop the trip service (owner, 2026-11-12).
          '${s.driving.background ? ', battery: unrestricted' : ', battery: optimized'}',
      'my phone in a call now: ${s.driving.inCallNow ? 'yes' : 'no'}',
      // Friends' names stay on this phone (a report goes to the owner).
      if (!forReport) 'friends in a call: ${_busyLine(s, now, time)}',
      'last refresh: ${time(snap?.fetchedAt)}',
      'opened in: ${_startMs == null ? (s.cached ? 'waiting (saved screen)' : '—') : '${(_startMs! / 1000).toStringAsFixed(1)}s'}'
          '${_startSlowest == null ? '' : ', slowest: $_startSlowest'}',
      if (_backend.slowest != null) 'last refresh slowest: ${_backend.slowest}',
      if (_refreshing) 'refreshing since: ${time(_refreshStarted)}',
      'last error: ${s.lastError ?? '—'}${s.lastErrorAt == null ? '' : ' at ${time(s.lastErrorAt)}'}',
      'now: ${now.toIso8601String()}',
      if (s.driving.log.isNotEmpty) ...['phone log:', s.driving.log],
    ].join('\n');
  }

  /// Who looks "in a call", and why: their phone said so, or a call
  /// through the app (agreed, not finished yet).
  String _busyLine(RealState s, DateTime now, String Function(DateTime?) time) {
    final busy = busyFriends(s, now);
    if (busy.isEmpty) return '—';
    return [
      for (final (p, a) in busy)
        '${p.name} '
            '(${a.phoneUntil != null && now.isBefore(a.phoneUntil!) ? 'phone' : 'app call'}'
            ' until ${time(a.busyUntil)})',
    ].join(', ');
  }

  // ------------------------------------------------------------ helpers

  Future<bool> _run(Future<void> Function() body) async {
    state = state.copyWith(busy: true);
    try {
      await body();
      if (ref.mounted) state = state.copyWith(busy: false);
      return true;
    } on RealBackendException catch (e) {
      if (ref.mounted) {
        state = state.copyWith(busy: false);
        _setError(e.code, show: true);
      }
      return false;
    }
  }

  void _setError(String code, {bool show = false}) {
    state = state.copyWith(lastError: code, lastErrorAt: _now());
    if (show) _notify(RealNoticeKind.error, code: code);
  }

  void _notify(
    RealNoticeKind kind, {
    String? name,
    Gender? gender,
    String? code,
  }) {
    state = state.copyWith(
      notice: RealNotice(
        ++_noticeSeq,
        kind,
        name: name,
        gender: gender,
        code: code,
      ),
    );
  }
}

/// Gender-neutral texts for everyone (D-073).
String _genderKey(Gender g) => switch (g) {
  Gender.female => 'female',
  Gender.male => 'male',
  Gender.unspecified => 'other',
};

/// The share text. With an invite site: message + link. Without: message +
/// download link + code to type in the app.
/// [store]: sent from the Google Play app — the invite page then offers the
/// store (not the test APK), so the friend installs from Google Play too.
String inviteMessageFor(
  AppLocalizations l, {
  required String token,
  required String baseUrl,
  required String apkUrl,
  bool store = false,
}) {
  final base = baseUrl.endsWith('/')
      ? baseUrl.substring(0, baseUrl.length - 1)
      : baseUrl;
  if (base.isNotEmpty) {
    return '${l.realInviteMessage}\n$base/i/$token${store ? '?p=1' : ''}';
  }
  return '${l.realInviteMessage}\n${l.realInviteMessageNoSite(apkUrl, token)}';
}
