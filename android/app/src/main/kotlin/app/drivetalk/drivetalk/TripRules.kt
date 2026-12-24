package app.drivetalk.drivetalk

/**
 * The rules for when a drive starts and ends — plain logic with no Android
 * in it, so it is tested (android/app/src/test).
 */
object TripRules {
    /** How sure Android is (0–100) of each, at one check. */
    data class Reading(val vehicle: Int, val onFoot: Int, val still: Int)

    const val SURE = 70

    /** One reading this sure of walking is enough (two at [SURE] otherwise). */
    const val VERY_SURE = 80
    const val CONFIRM_WITHIN_MS = 4 * 60_000L

    /**
     * Android sometimes checks far less often than asked (screen off): one
     * late reading at a red light must not cancel a real drive.
     */
    const val MIN_CHECKS = 3
    const val CONFIRM_AT_MOST_MS = 8 * 60_000L

    /** Standing still this long ends a trip (owner, 2026-11-30). */
    const val PARKED_MS = 6 * 60_000L

    /** Right after the car disconnected, Android still says "in a vehicle". */
    const val AFTER_CAR_MS = 5 * 60_000L

    enum class Pending { WAIT, TRIP, WALKING, NO_VEHICLE }

    /** Android said "in a vehicle" [since] ago; this is check number [checks]. */
    fun whilePending(r: Reading, sinceMs: Long, checks: Int): Pending = when {
        r.vehicle >= SURE -> Pending.TRIP
        r.onFoot >= SURE -> Pending.WALKING
        sinceMs > CONFIRM_AT_MOST_MS -> Pending.NO_VEHICLE
        sinceMs > CONFIRM_WITHIN_MS && checks >= MIN_CHECKS -> Pending.NO_VEHICLE
        else -> Pending.WAIT
    }

    /** What a check says during a trip. */
    data class OnTrip(val walkSamples: Int, val stillSince: Long, val end: String? = null)

    fun duringTrip(
        r: Reading,
        now: Long,
        walkSamples: Int,
        stillSince: Long,
        byCarBluetooth: Boolean,
    ): OnTrip = when {
        r.vehicle >= SURE -> OnTrip(0, 0L)
        r.onFoot >= SURE -> OnTrip(
            walkSamples + 1,
            0L,
            if (r.onFoot >= VERY_SURE || walkSamples + 1 >= 2) {
                if (byCarBluetooth) "walking, car still connected" else "walking, checked"
            } else {
                null
            },
        )
        // The car is still connected: standing in traffic doesn't end it —
        // only walking away, or the car disconnecting.
        byCarBluetooth -> OnTrip(if (r.still >= SURE) 0 else walkSamples, stillSince)
        r.still >= SURE -> {
            val since = if (stillSince == 0L) now else stillSince
            OnTrip(0, since, if (now - since >= PARKED_MS) "still 6 min" else null)
        }
        else -> OnTrip(walkSamples, if (r.vehicle > r.still) 0L else stillSince)
    }

    /** Just got out of the car: "in a vehicle" is old news. */
    fun justLeftCar(now: Long, carOffAt: Long): Boolean =
        carOffAt in 1..now && now - carOffAt < AFTER_CAR_MS

    /**
     * The car's Bluetooth, as the service sees it every few seconds. Gone
     * only after it was seen connected, and twice in a row (not a blink).
     */
    class CarWatch(private var seen: Boolean = false) {
        private var missing = 0

        fun gone(connected: Boolean?): Boolean {
            when (connected) {
                true -> {
                    seen = true
                    missing = 0
                }
                false -> if (seen) missing++
                null -> Unit
            }
            return missing >= 2
        }
    }
}
