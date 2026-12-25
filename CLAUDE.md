# CLAUDE.md — DriveTalk

Guidance for Claude (and any developer) working in this repository.

## What this project is

DriveTalk is a voice-first social app that turns "dead time" (commutes, traffic,
walks, breaks) into real human connection through audio calls with the *right*
person for right now — close friends, dormant connections, colleagues, and
controlled friends-of-friends. Android first (Flutter), iPhone later.

Full vision: `docs/product.md`. Architecture: `docs/architecture.md`.
Decisions log: `docs/decisions.md`. Current status: `docs/handoff.md`.

## Working with the owner

- The owner is **not a programmer**. Explain results and decisions in simple
  Hebrew, from the user's point of view. Do not explain code unless asked.
- **Big change** → short plan → owner approves → then implement.
  **Small change** → implement directly.
- If the owner must open an account, install software, connect a phone, or click
  somewhere → stop and guide step by step.
- Before any paid service / account creation (Supabase, LiveKit, etc.) →
  present: what it does, what to open, cost, free tier, alternatives. Wait for approval.
- After every significant step: update `docs/handoff.md`; record meaningful
  decisions in `docs/decisions.md`.

## Hard rules (never break)

- No secrets / service keys in the app or in git. Ever.
- No call recording, no transcription, no AI over call content. Voice notes
  ("leave a message") are a separate, user-initiated feature (simulated now).
- A call starts only with consent from both sides: either the other side says
  yes to "talk now", or BOTH sides pre-approved each other for "quick connect"
  (owner decision D-026) — and even then with a visible/spoken cancellable
  countdown (5s), max 1 per availability window and 1 per person per day.
  Exception (owner, D-153, D-169): ⚡ "yes automatically" — a person's
  own opt-in switch (off by default) is a standing yes for friends with
  enough stars, in every mode, no daily limit. The ⚡ side is not asked;
  when both have it, no countdown (owner, 2026-11-04).
  Automatic availability ≠ automatic call consent. Quick connect left the
  app (D-161, step 1; the server still honors old pairs until step 2).
  New users: ⚡ auto-yes opens after their first talk.
- Calls go through the phone's regular dialer when numbers may be shared
  (connections; friends-of-friends/groups only if BOTH allow it). Otherwise the
  call stays inside the app so numbers remain private. Never read the call log.
- Voice in the car: read aloud + "yes"/"no" via the phone's speech recognizer.
  Nothing recorded or stored. Buttons always work as a fallback.
- Fake people's numbers are never dialed. Real dialing in the prototype only
  to a test number the owner enters in the developer screen.
- Automatic driving availability (owner, D-161): **on by default at
  sign-up** (a switch the user can turn off on that screen; Android still
  asks its own permission), then the car's Bluetooth. Existing users who
  turned it off stay off.
- Never claim the user is "the driver" — only "the device is probably in a vehicle".
- No continuous GPS for driving detection. No background GPS without explaining
  why there is no alternative and getting explicit owner approval.
- Never expose location, route, or speed to other users. Server knows at most:
  available / mode / expires_at.
- Availability always has an automatic expiry.
- "Stop" during a drive (notification, widget or app) holds until that drive
  is over; only the user's own "I'm free" brings them back sooner (owner, D-186).
- Do not read the phone Call Log. Contacts (owner decision D-047): only
  phone NUMBERS are read, hashed (SHA-256 of +972… form) on the phone; names
  never leave it. The server keeps only hashes of numbers that belong to
  DriveTalk users (D-072). Nobody connects automatically: a search lists
  contacts who use DriveTalk and the user picks who to add (connected at
  once; anyone can remove; removed pairs never come back from contacts) (D-074).
- No infinite-scroll feed. No anonymous random chat as a core feature.
- No separate driver screen (owner decision D-156): while driving, the
  regular Home says "you're driving". Questions while driving come aloud
  and full screen (big yes/no); no typing while driving.
- Match explanations must only use data we actually have — never invent reasons.
- Matching weights live in configuration, not hard-coded in logic.
- Block / Report / Unmatch / Don't-suggest-again exist from day one.
- A server change must keep working with the app version people already
  have installed (D-118 broke older apps: friends' list empty until they
  updated). Removing or limiting something an app reads takes two steps:
  first an app that no longer reads it, then — once everyone updated — the
  server change.
- No age gate in the prototype (owner decision D-035). Revisit before a
  public store release (store requirements, Phase 9).

## Tech stack

- Flutter (Dart), Android first.
- State management: Riverpod 3 (see decisions log).
- Hebrew + RTL first; English too (1.2.3, `app_en.arb`): the phone's language
  (English phone → English, anything else → Hebrew) or Settings → Language.
  Every new text goes into BOTH `app_he.arb` and `app_en.arb`.
- Phase 1 uses fake/mock services only. Later: Supabase (Postgres + Auth +
  Realtime + RLS + server functions), LiveKit (audio only) — both need owner approval.
- Android driving detection: official Activity Recognition Transition API
  (IN_VEHICLE ENTER/EXIT) via a small Kotlin platform bridge if no reliable,
  maintained Flutter package exists. Optional car Bluetooth as extra signal.
- iPhone: App Intents (Start/Stop/Start Driving/Pause Availability) for
  Shortcuts automations (Driving Focus, CarPlay). Core Motion only as a
  foreground signal.

## Code layout

```
lib/
  app/            app shell, theme, device providers (dialer, voice),
                  dev-tools flag
  real/           backend interface, Supabase + in-memory backends,
                  RealController (all app logic), deep links, local store
  features/real/  the screens (onboarding, first run, home, people, offer,
                  waiting, call, feedback, invite, test, settings)
  features/       shared widgets/labels, availability picker, routines,
                  block/report sheets
  domain/         shared models (pure Dart)
  platform/       device bridges (driving detection, contacts, dialer, voice)
  debug/          real_preview.dart (web preview with sample friends)
  l10n/           app_he.arb (template) + generated localizations
supabase/migrations/          the whole server schema (RLS, functions, realtime)
                              — matching rules/limits live in SQL there.
                              Policy helper checks live in schema `private`
                              (D-110): a NEW policy calls private.<helper>;
                              functions keep calling public.<helper> (internal
                              copies). Never grant a helper to authenticated.
invite_site/                  static invitation page (published to gh-pages)
tool/e2e/                     backend end-to-end check against a local Supabase
test/             two-phone flow tests (in-memory server), screen tests,
                  live test against a local Supabase
```

The Phase 1 demo (fake people) was removed (D-071); it is in git history
before that commit. All user-facing text lives in `lib/l10n/app_he.arb`.

## Commands

Flutter 3.47.x stable. In the cloud container Flutter is installed at
`/opt/sdk/flutter/bin` (add to PATH; not persisted between sessions — reinstall
from storage.googleapis.com/flutter_infra_release if missing).

```
flutter pub get
flutter gen-l10n            # after editing lib/l10n/app_he.arb
dart format lib test
flutter analyze             # must be clean
flutter test                # must pass
flutter run --dart-define=DEV_TOOLS=true
flutter build web --release --dart-define=DEV_TOOLS=true --no-web-resources-cdn
```

Real mode is configured only by CI repository variables `SUPABASE_URL`,
`SUPABASE_ANON_KEY` (public anon/publishable key), `INVITE_BASE_URL`
(→ `--dart-define`). Never the service_role / secret key.
Local backend: `supabase start` (docker) + `tool/e2e` and
`SUPABASE_LIVE_URL=… SUPABASE_LIVE_KEY=… flutter test test/supabase_live_test.dart`.

The Android SDK cannot be downloaded in the cloud container (dl.google.com is
blocked), so APKs are built by GitHub Actions (`.github/workflows/android.yml`).

`DEV_TOOLS=true` compiles in the developer screen. Store builds must not pass it.

## Git

- Develop on the assigned feature branch; merge to `main` only after checks pass
  and with owner approval.
- Clear commit messages. Never commit secrets, `.env`, keystores, or `google-services.json` with real keys.
- Only `main` and `claude/social-voice-app-mnrxc1` publish (Play, server,
  site — D-110). A new working branch must be added to the three workflows.

## Versions (D-160)

`version:` in `pubspec.yaml` is what users see (now 1.3.8). The build
number is the GitHub run number (always rising). Bug fixes: 1.0.1, 1.0.2…;
new features: 1.1.0, 1.2.0…; 2.0.0 only with owner approval. Raise it in the
same commit as the change. CI uploads to Internal testing only.

## Work phases

1. Interactive local prototype, fake data only  ✅ (removed, D-071)
2. Auth + users + social graph + backend  ← **current** (built; owner must
   set up Supabase + variables — `docs/setup-guide.md`)
3. Realtime availability + matchmaking
4. Android automatic driving detection  ✅ built (D-045): Kotlin
   `Driving*.kt` (Activity Recognition, foreground service, device-token
   RPCs in `supabase/migrations/20261003000000_auto_driving.sql`)
5. Real audio calls
6. Notifications + Availability Beacon
7. iPhone + App Intents + Driving Focus/CarPlay
8. Friends-of-friends + serendipity improvements
9. Safety, moderation, analytics, store readiness

Each phase ends with something the owner can test before moving on.
