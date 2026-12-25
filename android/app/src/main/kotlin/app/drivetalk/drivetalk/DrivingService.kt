package app.drivetalk.drivetalk

import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import java.util.Locale
import java.util.concurrent.Executors

/**
 * Runs only during a detected trip (with the feature turned on):
 * marks me available on the server, checks every 10 seconds whether a friend
 * is free too, and shows (and reads aloud) "X is free now. Talk?".
 * Stops when the trip ends, when "Stop" is tapped, or after 3 hours.
 * Trip availability is a 15-minute lease renewed every 4 minutes.
 */
class DrivingService : Service() {
    companion object {
        const val ACTION_START = "app.drivetalk.driving.START"
        const val ACTION_END = "app.drivetalk.driving.END"
        const val ACTION_MANUAL = "app.drivetalk.driving.MANUAL"
        const val ACTION_QUIET_END = "app.drivetalk.driving.QUIET_END"
        const val ACTION_STOP_ALL = "app.drivetalk.driving.STOP_ALL"
        private const val POLL_MS = 10_000L
        private const val FAST_POLL_MS = 3_000L
        private const val FAST_MS = 2 * 60_000L

        /** Renew the trip lease well before it runs out. */
        private const val RENEW_MS = 2 * 60 * 1000L
        private const val MAX_MS = 3 * 60 * 60 * 1000L
        /** "In a call" lasts 3 minutes on the server: renew every 2. */
        private const val PHONE_RENEW_MS = 2 * 60 * 1000L

        /** Spoken like directions: other sound is lowered, not stopped. */
        private val VOICE_ATTRS: AudioAttributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()

        /** The service is running in this process (the app re-arms it if not). */
        @Volatile var watching = false
            private set

        @Volatile private var instance: DrivingService? = null

        /**
         * A push said "something for you" (D-120): look now. False when the
         * service isn't running (then the push itself shows it).
         */
        fun pollNow(): Boolean = instance?.pollSoon() ?: false

        fun start(context: Context) = send(context, ACTION_START)

        fun end(context: Context) = send(context, ACTION_END)

        /** I marked myself free in the app: watch for friends until [until]. */
        fun startManual(context: Context) = send(context, ACTION_MANUAL)

        /** The app already cleared availability: just stop watching. */
        fun quietEnd(context: Context) = send(context, ACTION_QUIET_END)

        /**
         * My car's Bluetooth disconnected: not available from this moment,
         * whatever turned it on — the trip, a routine or a button (owner,
         * 2026-12-24). Works also when the service isn't running, and never
         * depends on Android letting it start.
         */
        fun carOff(context: Context, why: String, done: (() -> Unit)? = null) {
            val app = context.applicationContext
            val store = DrivingStore(app)
            val was = watching || store.inVehicle || store.freeNow
            store.carOffAt = System.currentTimeMillis()
            TripCheck.notATrip(app, why)
            TripCheck.stop(app)
            if (was) store.log(if (store.inVehicle) "trip end ($why)" else "free time ended ($why)")
            store.inVehicle = false
            store.availableUntil = 0L
            store.endWithTrip = false
            DrivingEvents.send("exit")
            instance?.finish(callServer = false)
            QuickFree.refreshAll(app)
            // Always told, also if this phone thought nothing was on.
            StopNow.send(app, StopNow.What.ALL, done)
        }

        /**
         * "Stop" on the notification or the widget: clear availability on
         * the server; during a drive it holds until the drive is over.
         */
        fun stopAll(context: Context): Boolean {
            TripCheck.stoppedByMe(context, onTrip = DrivingStore(context).inVehicle)
            return send(context, ACTION_STOP_ALL)
        }

        private fun batteryFree(context: Context): Boolean = try {
            val pm = context.getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
            pm.isIgnoringBatteryOptimizations(context.packageName)
        } catch (e: Exception) {
            false
        }

        // Allowed from the background: activity-recognition events and
        // notification actions are exempt from Android's start limits.
        // False when Android refused (the caller then must not claim "free").
        private fun send(context: Context, action: String): Boolean {
            val i = Intent(context, DrivingService::class.java).setAction(action)
            return try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(i)
                } else {
                    context.startService(i)
                }
                true
            } catch (e: Exception) {
                undo(context, action, e)
                false
            }
        }

        // Android didn't let the service run (battery saver, the daily
        // limit on Android 15…). Never leave "free" on the server without
        // alerts on this phone: undo it and say so.
        private fun undo(context: Context, action: String?, error: Exception? = null) {
            val store = DrivingStore(context)
            val api = DrivingApi(store)
            // Visible in the test info: why a trip didn't show — Android's
            // own reason (e.g. a time limit) and the battery setting.
            val why = "service refused (${action ?: "start"}): " +
                "${error?.javaClass?.simpleName ?: "?"} ${error?.message?.take(90) ?: ""}" +
                " · battery: ${if (batteryFree(context)) "unrestricted" else "optimized"}"
            store.log(why)
            // The owner sees it too, with Android's version (D-175).
            Thread { api.report("trip_blocked", "$why · android ${Build.VERSION.SDK_INT} · ${Build.MANUFACTURER}") }.start()
            when (action) {
                ACTION_END -> StopNow.send(context, StopNow.What.TRIP)
                ACTION_STOP_ALL -> StopNow.send(context, StopNow.What.ALL)
                ACTION_QUIET_END -> Unit
                ACTION_MANUAL -> {
                    StopNow.send(context, StopNow.What.ALL)
                    DrivingStore(context).availableUntil = 0L
                    QuickFree.refreshAll(context)
                    DrivingNotifications.showProblem(context)
                }
                else -> {
                    StopNow.send(context, StopNow.What.TRIP)
                    // No trip after all: never stay "in a vehicle" (a car
                    // Bluetooth trip would otherwise ignore every later
                    // signal until the car disconnects).
                    store.inVehicle = false
                    TripCheck.stop(context)
                    DrivingNotifications.showProblem(context)
                }
            }
        }
    }

    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    /** Offers on screen now (to remove them once gone: cancelled, answered, timed out). */
    private val quickShown = mutableSetOf<String>()
    private var startedAt = 0L
    private var renewedAt = 0L
    private var running = false

    /** When the detected trip started (0 = none) and whether friends heard. */
    private var tripAt = 0L
    private var tripTold = false
    private var manual = false
    /** Last "in a call" sent to the server, and when (renewed every 2 minutes). */
    private var phoneBusy = false
    private var phoneSentAt = 0L
    private var tts: TextToSpeech? = null
    private var ttsReady = false
    /** The latest start request (so finishing never stops a newer one). */
    private var lastStartId = 0
    /** One offers request at a time (a slow network must not pile them up). */
    private var polling = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        DrivingNotifications.ensureChannels(this)
        val store = DrivingStore(this)
        // The trip ended, but I'm still free (from the app, the widget or a
        // routine): keep watching until that time, as a manual window.
        // "For the whole trip" ends here instead.
        val keepFree = intent?.action == ACTION_END && running &&
            store.freeNow && !store.endWithTrip
        if (intent?.action == ACTION_MANUAL || keepFree) manual = true
        if (intent?.action == ACTION_START) manual = false
        lastStartId = startId
        val notification = DrivingNotifications.status(this, manual)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                // No daily time limit (dataSync gets 6 hours a day on
                // Android 15+, which cut trips short — owner, 2026-11-12).
                startForeground(
                    DrivingNotifications.ID_STATUS,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
                )
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    DrivingNotifications.ID_STATUS,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                )
            } else {
                startForeground(DrivingNotifications.ID_STATUS, notification)
            }
        } catch (e: Exception) {
            // Refused (e.g. Android 15's daily limit): undo, don't crash.
            if (!running) {
                undo(this, intent?.action, e)
                stopSelf(startId)
            }
            return START_NOT_STICKY
        }
        when (intent?.action) {
            ACTION_END -> when {
                store.freeNow && store.endWithTrip -> {
                    // "For the whole trip": the trip is over, so is my free time.
                    StopNow.send(this, StopNow.What.ALL)
                    store.availableUntil = 0L
                    finish(callServer = false)
                }
                // The trip ended but my own free time goes on.
                manual && running -> {
                    tripAt = 0L
                    tripTold = false
                }
                else -> finish(callServer = true)
            }
            ACTION_QUIET_END -> finish(callServer = false)
            ACTION_STOP_ALL -> {
                StopNow.send(this, StopNow.What.ALL)
                finish(callServer = false, why = "stopped from the notification")
            }
            // Over before Android got to start us (the car disconnected a
            // moment after it connected): never begin what already ended.
            ACTION_MANUAL -> if (store.freeNow) begin(callStart = false) else finish(callServer = false)
            else -> when {
                store.inVehicle -> begin(callStart = true)
                store.freeNow && running -> manual = true
                else -> finish(callServer = false)
            }
        }
        return START_NOT_STICKY
    }

    private fun begin(callStart: Boolean) {
        // Free again: an older "stop" still waiting for a network is void
        // ("everything" is still sent before a trip: renewTrip).
        if (!callStart || DrivingStore(this).stopOwed != StopNow.What.ALL.name) StopNow.clear(this)
        if (callStart && tripAt == 0L) tripAt = System.currentTimeMillis()
        if (running) {
            // Already watching (e.g. manual → a trip started): just update.
            if (callStart) {
                startedAt = System.currentTimeMillis()
                renewedAt = startedAt
                renewTrip()
            }
            return
        }
        running = true
        watching = true
        instance = this
        startedAt = System.currentTimeMillis()
        tts = TextToSpeech(this) { status ->
            if (status == TextToSpeech.SUCCESS) {
                // The app's language (1.2.3): Hebrew unless English was chosen.
                tts?.language = Locale.forLanguageTag(DrivingStore(this).text("ttsLang", "he-IL"))
                tts?.setSpeechRate(1.15f)
                // Like a navigation app: music / Waze get quieter meanwhile.
                tts?.setAudioAttributes(VOICE_ATTRS)
                tts?.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                    override fun onStart(utteranceId: String?) {}
                    override fun onDone(utteranceId: String?) = releaseFocus()
                    @Deprecated("Deprecated in Java")
                    override fun onError(utteranceId: String?) = releaseFocus()
                })
                ttsReady = true
            }
        }
        val store = DrivingStore(this)
        renewedAt = System.currentTimeMillis()
        if (callStart) renewTrip()
        main.postDelayed(poll, 3_000)
    }

    /** Mark me free for the trip ([new]), or renew it (every 2 minutes). */
    private fun renewTrip(new: Boolean = true) {
        val store = DrivingStore(this)
        io.execute {
            // First what's still owed from before (then the trip counts).
            if (store.stopOwed == StopNow.What.ALL.name) StopNow.deliver(applicationContext)
            val api = DrivingApi(store)
            val r = api.start(new)
            // Quiet hours (also when they begin mid-trip): the server didn't
            // mark me free, so don't claim "available while driving".
            if ((r == "available" || r == null) && !store.inVehicle) {
                // The trip ended while this was on its way: take it back.
                StopNow.send(this, StopNow.What.TRIP)
            } else if (r == "bad_token" || r == "quiet_hours") {
                main.post { if (running && !manual) finish(callServer = false, why = "server: $r") }
            } else if (r != "available" && r != "already_available") {
                // No answer (network) or something else: kept, renewed again.
                store.log("trip renew: ${r?.let { "server said $it" } ?: api.lastError ?: "no answer"}")
            }
        }
    }

    /** A trip by the car's Bluetooth: it was connected, also if the service began later. */
    private val carWatch by lazy {
        val store = DrivingStore(this)
        TripRules.CarWatch(seen = store.inVehicle && store.tripByBluetooth)
    }

    /** Ticks of [poll]; with push working, offers are fetched every 3rd. */
    private var ticks = 0

    private fun pollSoon(): Boolean {
        if (!running) return false
        main.post {
            callsUntil = System.currentTimeMillis() + 3 * 60_000L
            fastUntil = System.currentTimeMillis() + FAST_MS
            if (running && !polling) {
                polling = true
                io.execute { pollOffers(this) }
            }
        }
        return true
    }

    private val poll: Runnable = object : Runnable {
        override fun run() {
            if (!running) return
            val now = System.currentTimeMillis()
            val ctx = this@DrivingService
            val store = DrivingStore(ctx)
            if (manual && now <= startedAt + MAX_MS && now > store.availableUntil &&
                store.inVehicle && store.enabled
            ) {
                // My own free time is over but the trip goes on: back to
                // "available while driving", as before it.
                manual = false
                store.availableUntil = 0L
                if (tripAt == 0L) tripAt = now
                renewedAt = now
                renewTrip()
                QuickFree.refreshAll(ctx)
            }
            if (now - startedAt > MAX_MS || (manual && now > store.availableUntil)) {
                finish(
                    callServer = !manual,
                    why = if (now - startedAt > MAX_MS) "3 hours" else "my free time ended",
                )
                return
            }
            if (!manual && now - renewedAt > RENEW_MS) {
                renewedAt = now
                renewTrip(new = false)
            }
            // Android's "car disconnected" can be missed: looked at here too.
            if (carWatch.gone(CarLink.connected(ctx))) {
                carOff(ctx, "car bluetooth gone")
                return
            }
            checkPhoneCall(now)
            // After the trip's quiet first minutes: my quick-connect friends
            // hear I'm on the way (once per trip, D-119).
            if (!manual && tripAt > 0L && !tripTold && now - tripAt > tripTellMs(store)) {
                tripTold = true
                io.execute { DrivingApi(DrivingStore(ctx)).notifyTrip() }
            }
            // With push working, the server wakes this service when there is
            // something (D-120): looking every 30 seconds is a safety net.
            ticks++
            // Around a question: every 3 seconds, so "agreed" or "cancelled"
            // shows at once (D-129).
            val fast = now < fastUntil
            val due = fast || !DrivingStore(ctx).pushReady || ticks % 3 == 0
            if (due && !polling) {
                polling = true
                io.execute { pollOffers(ctx) }
            }
            main.postDelayed(this, if (fast) FAST_POLL_MS else POLL_MS)
        }
    }

    /**
     * "On the way" goes out when my quiet minutes at the trip's start end
     * (chosen in Settings, 0–15, default 5 — owner, 2026-11-11), plus 30 s.
     */
    private fun tripTellMs(store: DrivingStore): Long {
        val minutes = store.text("tripQuietMin", "5").toIntOrNull()?.coerceIn(0, 15) ?: 5
        return minutes * 60_000L + 30_000L
    }

    /** Until when to also ask "is a call agreed?" (after a question was shown). */
    @Volatile private var callsUntil = 0L

    /** Until when to look every 3 seconds (2 minutes from a question). */
    @Volatile private var fastUntil = 0L

    private fun pollOffers(ctx: Context) {
        // null = no answer (network): keep what is shown, try again later.
        val api = DrivingApi(DrivingStore(ctx))
        val offers = api.offers()
        // A question that wasn't here before: the other side should hear it
        // now too, not at the server's next round (up to a minute).
        if (offers != null) {
            val known = DrivingStore(ctx)
            if (offers.any { !known.wasShown(it.id) }) api.kick()
        }
        // Only right after a question: a call agreed with me (D-111).
        val calls = if (System.currentTimeMillis() < callsUntil) api.calls() else null
        main.post {
            polling = false
            if (offers == null || !running) return@post
            val store = DrivingStore(ctx)
            for (o in offers) {
                // Remembered on the phone: not repeated after a restart.
                if (store.markShown(o.id)) {
                    fastUntil = System.currentTimeMillis() + FAST_MS
                    // Opening on the screen: the app asks aloud itself, at
                    // once — never read twice (owner, D-138).
                    if (DrivingNotifications.showOffer(ctx, o)) continue
                    // In the background "yes" can't be heard: say how to answer.
                    val text = when (o.kind) {
                        "quick" -> store.text("voiceQuick", "{name}")
                        "direct" -> store.text("bgVoiceDirect", store.text("voiceDirect", "{name}"))
                        else -> store.text("bgVoiceOffer", store.text("voiceOffer", "{name}"))
                    }
                    // Said once: in the background "yes" can't be heard, so
                    // repeating it only nags (D-115); the notification stays.
                    speak(text.named(o.name))
                }
            }
            if (offers.isNotEmpty()) callsUntil = System.currentTimeMillis() + 3 * 60_000L
            // On screen, the app shows the call itself.
            // In a call right now: the call is already happening.
            val inCall = PhoneState.inCall(ctx)
            for (c in if (MainActivity.onScreen) emptyList<DrivingApi.Call>() else calls ?: emptyList()) {
                if (inCall) {
                    // They're calling me — that's this call: nothing to add,
                    // not even after it ends. (A call I should make waits.)
                    if (!c.iCall) store.markShown("call:${c.id}")
                    continue
                }
                if (store.markShown("call:${c.id}")) {
                    DrivingNotifications.showCall(ctx, c.id, c.name, c.iCall)
                    if (c.iCall) speak(store.text("voiceYouCall", "{name}").named(c.name))
                }
            }
            // An offer that's gone (cancelled / answered / timed out): remove it.
            val ids = offers.map { it.id }.toSet()
            for (id in quickShown - ids) DrivingNotifications.cancelOffer(ctx, id)
            quickShown.clear()
            quickShown.addAll(ids)
        }
    }

    /**
     * Is the phone in a call (regular, or e.g. WhatsApp)? Only yes/no, from
     * the sound system: no permission, no number, no call log. Friends then
     * see "in a call" and nobody is offered me until it ends.
     */
    private fun checkPhoneCall(now: Long) {
        val busy = PhoneState.inCall(this)
        if (busy == phoneBusy && !(busy && now - phoneSentAt > PHONE_RENEW_MS)) return
        if (busy && !phoneBusy) {
            // A call started: the open questions are closed (D-121) — stop
            // asking aloud and take their notifications away.
            tts?.stop()
            for (id in quickShown) DrivingNotifications.cancelOffer(this, id)
            quickShown.clear()
        }
        // Remembered only once the server has it (else: again in 10 s).
        phoneSentAt = now
        val store = DrivingStore(this)
        if (busy != phoneBusy) store.log(if (busy) "phone call: yes" else "phone call: ended")
        io.execute {
            val ok = DrivingApi(store).phoneCall(busy) != null
            main.post {
                if (ok) phoneBusy = busy else phoneSentAt = 0L
            }
        }
    }

    private fun speak(text: String, utteranceId: String = "offer") {
        // On screen, the app asks by voice itself — never twice.
        if (MainActivity.onScreen) return
        if (!ttsReady) return
        requestFocus()
        tts?.speak(text, TextToSpeech.QUEUE_FLUSH, null, utteranceId)
    }

    private var focus: AudioFocusRequest? = null

    private fun requestFocus() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val audio = getSystemService(AUDIO_SERVICE) as? AudioManager ?: return
        val r = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
            .setAudioAttributes(VOICE_ATTRS)
            .build()
        focus = r
        audio.requestAudioFocus(r)
    }

    private fun releaseFocus() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val audio = getSystemService(AUDIO_SERVICE) as? AudioManager ?: return
        focus?.let { audio.abandonAudioFocusRequest(it) }
        focus = null
    }

    private fun finish(callServer: Boolean, why: String? = null) {
        // Visible in the test info: why a trip / free time ended.
        if (why != null && running) DrivingStore(this).log("trip end ($why)")
        running = false
        watching = false
        if (instance === this) instance = null
        tripAt = 0L
        tripTold = false
        main.removeCallbacks(poll)
        val store = DrivingStore(this)
        // "In a call" doesn't outlive the service. Still on the phone: it
        // runs out by itself in 3 minutes — "call over" now would close my
        // side of a call I'm still in (D-131).
        if (phoneBusy && !PhoneState.inCall(this)) io.execute { DrivingApi(store).phoneCall(false) }
        phoneBusy = false
        store.inVehicle = false
        if (callServer) StopNow.send(this, StopNow.What.TRIP)
        for (id in quickShown) DrivingNotifications.cancelOffer(this, id)
        quickShown.clear()
        releaseFocus()
        tts?.shutdown()
        tts = null
        if (manual) store.availableUntil = 0L
        if (!store.freeNow) store.endWithTrip = false
        QuickFree.refreshAll(this)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf(lastStartId)
    }

    /**
     * Android 15+: a dataSync service gets a few hours a day. When time is
     * up, stop cleanly and tell the server (no "free" left behind).
     */
    override fun onTimeout(startId: Int, fgsType: Int) {
        val api = DrivingApi(DrivingStore(this))
        io.execute {
            api.report("trip_time_limit", "android stopped the trip service (time limit) · android ${Build.VERSION.SDK_INT} · ${Build.MANUFACTURER}")
        }
        if (manual) StopNow.send(this, StopNow.What.ALL)
        finish(callServer = !manual, why = "android time limit")
    }

    override fun onDestroy() {
        running = false
        watching = false
        if (instance === this) instance = null
        main.removeCallbacks(poll)
        tts?.shutdown()
        io.shutdown()
        super.onDestroy()
    }
}
