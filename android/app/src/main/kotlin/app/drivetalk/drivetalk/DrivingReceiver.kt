package app.drivetalk.drivetalk

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import com.google.android.gms.location.ActivityTransition
import com.google.android.gms.location.ActivityTransitionResult
import com.google.android.gms.location.DetectedActivity
import android.os.Handler
import android.os.Looper
import java.util.concurrent.atomic.AtomicBoolean

/**
 * - Trip started / ended (from Android's activity recognition: the phone's
 *   motion sensors, no GPS) → start / end [DrivingService].
 * - "Stop", "Talk" and "Not now" from the notifications ("Talk" answers
 *   right there — no need to open the app).
 */
class DrivingReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_TRANSITION = "app.drivetalk.driving.TRANSITION"
        const val ACTION_STOP = "app.drivetalk.driving.STOP"
        const val ACTION_DECLINE = "app.drivetalk.driving.DECLINE"
        const val ACTION_CANCEL_CALL = "app.drivetalk.driving.CANCEL_CALL"
        const val ACTION_ACCEPT = "app.drivetalk.driving.ACCEPT"
        const val EXTRA_NAME = "app.drivetalk.name"
        private val main = Handler(Looper.getMainLooper())

        /**
         * A tap on a notification button: Android gives it about 10
         * seconds, so it's reported done within 8 whatever the network,
         * and the call to the server goes on by itself — each tap on its
         * own thread, never queued behind another (owner, 2026-12-10).
         */
        private fun inBackground(pending: BroadcastReceiver.PendingResult, work: () -> Unit) {
            val done = finishOnce(pending)
            Thread {
                try {
                    work()
                } catch (e: Exception) {
                    // Nothing more to do: the app shows the state when opened.
                } finally {
                    done()
                }
            }.start()
        }

        /** For [goAsync]: call the result when done (after 8 s it's done anyway). */
        fun finishOnce(pending: BroadcastReceiver.PendingResult): () -> Unit {
            val finished = AtomicBoolean(false)
            val done = { if (finished.compareAndSet(false, true)) pending.finish() }
            main.postDelayed({ done() }, 8_000)
            return done
        }

        /** No reception at the moment of the tap: one more try 3 s later. */
        private fun <T> withRetry(api: DrivingApi, call: () -> T?): T? =
            call() ?: if (api.lastError?.startsWith("no network") == true) {
                Thread.sleep(3_000)
                call()
            } else {
                null
            }


        /** Shared by real detections and the developer "simulate" buttons. */
        fun onVehicle(context: Context, entered: Boolean, why: String = "test") {
            val store = DrivingStore(context)
            if (!store.enabled) return
            // A new trip always (re)starts the service, even if a previous
            // one was never closed; "trip over" only matters during a trip
            // (and isn't logged otherwise: every walk would push the useful
            // lines out of the short log).
            if (!entered && !store.inVehicle) return
            if (entered && !store.inVehicle && TripCheck.onStoppedDrive(context)) {
                TripCheck.ignoredOnStoppedDrive(context, why)
                return
            }
            store.log((if (entered) "trip start" else "trip end") + " ($why)")
            store.inVehicle = entered
            if (entered) TripCheck.tripStarted(context, why.startsWith("car bluetooth")) else TripCheck.stop(context)
            DrivingEvents.send(if (entered) "enter" else "exit")
            if (entered) DrivingService.start(context) else DrivingService.end(context)
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            ACTION_TRANSITION -> {
                if (!ActivityTransitionResult.hasResult(intent)) return
                val result = ActivityTransitionResult.extractResult(intent) ?: return
                // Use the latest event only (several can arrive together).
                val e = result.transitionEvents.maxByOrNull { it.elapsedRealTimeNanos } ?: return
                val entered = e.activityType == DetectedActivity.IN_VEHICLE &&
                    e.transitionType == ActivityTransition.ACTIVITY_TRANSITION_ENTER
                val why = when (e.activityType) {
                    DetectedActivity.IN_VEHICLE -> if (entered) "android: in vehicle" else "android: left vehicle"
                    DetectedActivity.WALKING -> "walking"
                    DetectedActivity.RUNNING -> "running"
                    DetectedActivity.ON_BICYCLE -> "bicycle"
                    else -> "other"
                }
                val store = DrivingStore(context)
                when {
                    // A trip from the car's Bluetooth starts and ends with it.
                    store.inVehicle && store.tripByBluetooth ->
                        store.log("$why — ignored, trip by car bluetooth")
                    // "Stop" holds until this drive is over: walking or
                    // parked, as the checks see it (a long red light isn't).
                    store.enabled && !store.inVehicle && TripCheck.onStoppedDrive(context) ->
                        if (entered) TripCheck.ignoredOnStoppedDrive(context, why)
                    // Android's "in a vehicle" counts once a check agrees (D-127).
                    entered && store.enabled && !store.inVehicle -> TripCheck.maybeTrip(context)
                    // Walking before the check agreed: it wasn't a trip.
                    !entered && !store.inVehicle && store.pendingTripAt > 0L -> TripCheck.notATrip(context, why)
                    else -> onVehicle(context, entered, why)
                }
            }
            TripCheck.ACTION_SAMPLE -> TripCheck.onSample(context, intent)
            ACTION_STOP -> {
                DrivingService.stopAll(context)
                DrivingStore(context).inVehicle = false
                DrivingEvents.send("exit")
            }
            ACTION_CANCEL_CALL -> {
                val offer = intent.getStringExtra(MainActivity.EXTRA_OFFER) ?: return
                DrivingNotifications.cancelOffer(context, offer)
                val store = DrivingStore(context)
                inBackground(goAsync()) {
                    val api = DrivingApi(store, quick = true)
                    withRetry(api) { if (api.cancelCall(offer)) true else null }
                }
            }
            ACTION_ACCEPT -> {
                val offer = intent.getStringExtra(MainActivity.EXTRA_OFFER) ?: return
                val name = intent.getStringExtra(EXTRA_NAME) ?: ""
                DrivingNotifications.cancelOffer(context, offer)
                val store = DrivingStore(context)
                inBackground(goAsync()) {
                    val api = DrivingApi(store, quick = true)
                    val r = withRetry(api) { api.answer(offer) }
                    // Agreed now: told once here (the service won't repeat
                    // "X is calling you"). Still waiting for the other
                    // side: the service tells when they say yes.
                    if (r?.status == "accepted") store.markShown("call:$offer")
                    DrivingNotifications.showAnswered(context, offer, name, r?.status, r?.iCall ?: false)
                }
            }
            ACTION_DECLINE -> {
                val offer = intent.getStringExtra(MainActivity.EXTRA_OFFER) ?: return
                DrivingNotifications.cancelOffer(context, offer)
                val store = DrivingStore(context)
                inBackground(goAsync()) {
                    val api = DrivingApi(store, quick = true)
                    withRetry(api) { api.decline(offer) }
                }
            }
        }
    }
}

/** Re-arm detection after the phone restarts (registrations don't survive). */
class DrivingBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED &&
            intent.action != Intent.ACTION_MY_PACKAGE_REPLACED
        ) {
            return
        }
        val store = DrivingStore(context)
        store.inVehicle = false
        TripCheck.stop(context)
        if (store.enabled) DrivingDetection.register(context)
        Routines.schedule(context)
        // A "not available" that never got out before the restart.
        StopNow.owed(context)
        // Restarted (or updated) in the car: Android doesn't say "connected"
        // again.
        if (store.enabled && CarLink.connected(context) == true) {
            DrivingReceiver.onVehicle(context, true, "car bluetooth, after a restart")
        }
    }
}
