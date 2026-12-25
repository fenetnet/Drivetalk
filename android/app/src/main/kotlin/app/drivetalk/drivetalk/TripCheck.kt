package app.drivetalk.drivetalk

import android.annotation.SuppressLint
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import com.google.android.gms.location.ActivityRecognition
import com.google.android.gms.location.ActivityRecognitionResult
import com.google.android.gms.location.DetectedActivity

/**
 * The double check (D-127). Android's "in a vehicle" can be wrong (a brisk
 * walk, a bouncing bag), and its "trip over" can be late or never come. So
 * around a trip the phone also asks Android "what am I doing now?" about
 * once a minute — the same permission, no GPS, only while a trip may be on:
 * - "in a vehicle" from Android starts a trip only once a check agrees
 *   (walking instead → it wasn't a trip; nothing after 4 minutes and at
 *   least 3 checks → no trip);
 * - during the trip, walking (one very sure reading, or two), or standing
 *   still for 6 minutes, ends it.
 * The car's Bluetooth starts a trip at once and ends it when it
 * disconnects — or when I walk away while the car is still connected.
 * "Stop" during a drive holds until that drive is over (owner,
 * 2026-12-25): the checks go on, only to know when.
 * The rules themselves: TripRules.
 */
object TripCheck {
    const val ACTION_SAMPLE = "app.drivetalk.driving.SAMPLE"
    private const val INTERVAL_MS = 60_000L

    private fun pendingIntent(context: Context): PendingIntent {
        val i = Intent(context, DrivingReceiver::class.java).setAction(ACTION_SAMPLE)
        var flags = PendingIntent.FLAG_UPDATE_CURRENT
        // The system adds the result to this intent → must be mutable.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) flags = flags or PendingIntent.FLAG_MUTABLE
        return PendingIntent.getBroadcast(context, 43, i, flags)
    }

    @SuppressLint("MissingPermission")
    private fun startSampling(context: Context) {
        if (!DrivingDetection.hasPermission(context)) return
        try {
            ActivityRecognition.getClient(context)
                .requestActivityUpdates(INTERVAL_MS, pendingIntent(context))
        } catch (e: Exception) {
            // No checks: Android's own events still start and end trips.
        }
    }

    @SuppressLint("MissingPermission")
    private fun stopSampling(context: Context) {
        try {
            if (DrivingDetection.hasPermission(context)) {
                ActivityRecognition.getClient(context)
                    .removeActivityUpdates(pendingIntent(context))
            }
        } catch (e: Exception) {
            // Nothing to stop.
        }
    }

    /** "Stop" (notification, widget, the app): not available on this drive any more. */
    fun stoppedByMe(context: Context, onTrip: Boolean) {
        val store = DrivingStore(context)
        if (!store.enabled) return
        // Still being checked ("in a vehicle?"): the same drive.
        if (!onTrip && store.pendingTripAt == 0L) return
        if (!onTrip) store.tripByBluetooth = false
        store.pendingTripAt = 0L
        store.walkSamples = 0
        store.stillSince = 0L
        store.driveVehicleAt = 0L
        store.driveStoppedAt = System.currentTimeMillis()
        store.log("stopped by me: not available until this drive is over")
        startSampling(context)
    }

    /** Still the drive I pressed "Stop" on? (Forgotten once it's over.) */
    fun onStoppedDrive(context: Context): Boolean {
        val store = DrivingStore(context)
        if (store.driveStoppedAt == 0L) return false
        val over = TripRules.stoppedDriveOver(
            System.currentTimeMillis(),
            store.driveStoppedAt,
            store.driveVehicleAt,
            store.carOffAt,
            CarLink.connected(context),
        )
        if (over) stoppedDriveOver(context, "no vehicle any more")
        return !over
    }

    /** "In a vehicle" (or my car connected) on the drive I stopped: not a new trip. */
    fun ignoredOnStoppedDrive(context: Context, why: String) {
        val store = DrivingStore(context)
        store.log("$why — ignored, stopped by me on this drive")
        store.driveVehicleAt = System.currentTimeMillis()
        if (why.startsWith("car bluetooth")) store.tripByBluetooth = true
        // (Also after the phone restarted.)
        startSampling(context)
    }

    /** The drive I stopped is over: the next one counts as usual. */
    private fun stoppedDriveOver(context: Context, why: String) {
        DrivingStore(context).driveStoppedAt = 0L
        DrivingStore(context).log("the drive I stopped is over ($why)")
        stop(context)
    }

    /** I'm free again by my own choice: "Stop" no longer holds. */
    fun freeByMe(context: Context) {
        val store = DrivingStore(context)
        if (store.driveStoppedAt != 0L) store.driveStoppedAt = 0L
    }

    /** Android said "in a vehicle": check before it counts. */
    fun maybeTrip(context: Context) {
        val store = DrivingStore(context)
        if (!store.enabled || store.inVehicle) return
        val now = System.currentTimeMillis()
        if (TripRules.justLeftCar(now, store.carOffAt)) {
            store.log("in a vehicle? (android) — ignored, the car just disconnected")
            return
        }
        if (store.pendingTripAt == 0L) store.log("in a vehicle? (android) — checking")
        store.pendingTripAt = now
        store.pendingChecks = 0
        store.walkSamples = 0
        startSampling(context)
    }

    /** Android said "walking" before the check agreed: it wasn't a trip. */
    fun notATrip(context: Context, why: String) {
        val store = DrivingStore(context)
        if (store.pendingTripAt == 0L) return
        store.pendingTripAt = 0L
        store.log("not a trip ($why)")
        if (!store.inVehicle) stopSampling(context)
    }

    /** A trip started (confirmed, or by the car's Bluetooth). */
    fun tripStarted(context: Context, byBluetooth: Boolean) {
        val store = DrivingStore(context)
        store.pendingTripAt = 0L
        store.driveStoppedAt = 0L
        store.walkSamples = 0
        store.stillSince = 0L
        store.tripByBluetooth = byBluetooth
        // Checked also on a car-Bluetooth trip: walking away ends it even
        // while the car stays connected (owner, 2026-11-30).
        startSampling(context)
    }

    /** The trip is over (or detection turned off): no more checks. */
    fun stop(context: Context) {
        val store = DrivingStore(context)
        store.pendingTripAt = 0L
        store.walkSamples = 0
        store.stillSince = 0L
        stopSampling(context)
    }

    /** One answer to "what am I doing now?". */
    fun onSample(context: Context, intent: Intent) {
        if (!ActivityRecognitionResult.hasResult(intent)) return
        val r = ActivityRecognitionResult.extractResult(intent) ?: return
        val store = DrivingStore(context)
        if (!store.enabled) return stop(context)
        val now = System.currentTimeMillis()
        val reading = TripRules.Reading(
            vehicle = r.getActivityConfidence(DetectedActivity.IN_VEHICLE),
            onFoot = maxOf(
                r.getActivityConfidence(DetectedActivity.ON_FOOT),
                r.getActivityConfidence(DetectedActivity.WALKING),
                r.getActivityConfidence(DetectedActivity.RUNNING),
            ),
            still = r.getActivityConfidence(DetectedActivity.STILL),
        )

        if (store.pendingTripAt > 0L && !store.inVehicle) {
            val checks = store.pendingChecks + 1
            store.pendingChecks = checks
            val since = now - store.pendingTripAt
            when (TripRules.whilePending(reading, since, checks)) {
                TripRules.Pending.TRIP -> {
                    store.pendingTripAt = 0L
                    DrivingReceiver.onVehicle(context, true, "android, checked")
                }
                TripRules.Pending.WALKING -> notATrip(context, "walking")
                TripRules.Pending.NO_VEHICLE -> notATrip(
                    context,
                    "no vehicle in ${since / 60_000L} min, $checks checks, last: " +
                        "vehicle ${reading.vehicle} still ${reading.still} foot ${reading.onFoot}",
                )
                TripRules.Pending.WAIT -> Unit
            }
            return
        }
        if (!store.inVehicle && onStoppedDrive(context)) {
            if (reading.vehicle >= TripRules.SURE) store.driveVehicleAt = now
            val t = TripRules.duringTrip(
                reading,
                now,
                store.walkSamples,
                store.stillSince,
                store.tripByBluetooth,
            )
            store.walkSamples = t.walkSamples
            store.stillSince = t.stillSince
            if (t.end != null) stoppedDriveOver(context, t.end)
            return
        }
        if (!store.inVehicle) return stop(context)
        // Android closed the app mid-trip: watch again.
        if (!DrivingService.watching && !DrivingService.start(context)) {
            store.inVehicle = false
            return stop(context)
        }
        val t = TripRules.duringTrip(
            reading,
            now,
            store.walkSamples,
            store.stillSince,
            store.tripByBluetooth,
        )
        store.walkSamples = t.walkSamples
        store.stillSince = t.stillSince
        if (t.end != null) DrivingReceiver.onVehicle(context, false, t.end)
    }
}
