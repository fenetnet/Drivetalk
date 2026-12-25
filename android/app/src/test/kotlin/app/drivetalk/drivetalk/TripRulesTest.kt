package app.drivetalk.drivetalk

import app.drivetalk.drivetalk.TripRules.Pending
import app.drivetalk.drivetalk.TripRules.Reading
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TripRulesTest {
    private val min = 60_000L
    private val driving = Reading(vehicle = 85, onFoot = 5, still = 5)
    private val walking = Reading(vehicle = 5, onFoot = 90, still = 5)
    private val maybeWalking = Reading(vehicle = 5, onFoot = 72, still = 5)
    private val standing = Reading(vehicle = 10, onFoot = 5, still = 95)

    @Test fun `in a vehicle, confirmed`() {
        assertEquals(Pending.TRIP, TripRules.whilePending(driving, 1 * min, 1))
    }

    @Test fun `walking instead - not a trip`() {
        assertEquals(Pending.WALKING, TripRules.whilePending(walking, 1 * min, 1))
    }

    @Test fun `one late check at a red light does not cancel a real drive`() {
        assertEquals(Pending.WAIT, TripRules.whilePending(standing, 5 * min, 1))
        assertEquals(Pending.TRIP, TripRules.whilePending(driving, 6 * min, 2))
    }

    @Test fun `nothing after enough checks, or after 8 minutes - not a trip`() {
        assertEquals(Pending.WAIT, TripRules.whilePending(standing, 3 * min, 3))
        assertEquals(Pending.NO_VEHICLE, TripRules.whilePending(standing, 5 * min, 3))
        assertEquals(Pending.NO_VEHICLE, TripRules.whilePending(standing, 9 * min, 1))
    }

    @Test fun `walking ends a trip, one sure reading or two`() {
        assertEquals("walking, checked", TripRules.duringTrip(walking, 0, 0, 0, false).end)
        val once = TripRules.duringTrip(maybeWalking, 0, 0, 0, false)
        assertNull(once.end)
        assertEquals("walking, checked", TripRules.duringTrip(maybeWalking, 0, once.walkSamples, 0, false).end)
    }

    @Test fun `standing 6 minutes ends it, driving on starts the count again`() {
        val first = TripRules.duringTrip(standing, 1 * min, 0, 0, false)
        assertEquals(1 * min, first.stillSince)
        assertNull(TripRules.duringTrip(standing, 6 * min, 0, first.stillSince, false).end)
        assertEquals("still 6 min", TripRules.duringTrip(standing, 7 * min, 0, first.stillSince, false).end)
        assertEquals(0L, TripRules.duringTrip(driving, 6 * min, 0, first.stillSince, false).stillSince)
    }

    @Test fun `car still connected - a traffic jam does not end it, walking away does`() {
        assertNull(TripRules.duringTrip(standing, 60 * min, 0, 1 * min, true).end)
        assertEquals("walking, car still connected", TripRules.duringTrip(walking, 0, 0, 0, true).end)
    }

    @Test fun `right after the car disconnected, a late in-a-vehicle is ignored`() {
        assertTrue(TripRules.justLeftCar(now = 10 * min, carOffAt = 9 * min))
        assertFalse(TripRules.justLeftCar(now = 10 * min, carOffAt = 4 * min))
        // Never disconnected (or connected again since).
        assertFalse(TripRules.justLeftCar(now = 10 * min, carOffAt = 0))
        // The phone's clock was moved back.
        assertFalse(TripRules.justLeftCar(now = 10 * min, carOffAt = 20 * min))
    }

    @Test fun `stop during a drive holds until that drive is over`() {
        val h = 60 * min
        fun over(now: Long, vehicleAt: Long = 0, carOffAt: Long = 0, car: Boolean? = null) =
            TripRules.stoppedDriveOver(now, stoppedAt = 1 * h, vehicleAt = vehicleAt, carOffAt = carOffAt, carConnected = car)
        assertFalse("a red light", over(1 * h + 10 * min))
        assertFalse("still driving an hour later", over(2 * h, vehicleAt = 2 * h - 3 * min))
        assertTrue("no vehicle for more than 20 minutes", over(2 * h, vehicleAt = 2 * h - 21 * min))
        assertFalse("a long jam, the car still connected", over(2 * h, car = true))
        assertFalse("the car's Bluetooth blinked", over(1 * h + 31 * min, carOffAt = 1 * h + 30 * min))
        assertTrue("the car disconnected: parked", over(1 * h + 33 * min, carOffAt = 1 * h + 30 * min))
        assertFalse("disconnected before this drive", over(1 * h + 5 * min, carOffAt = 30 * min))
        assertTrue("never into the next day", over(8 * h, vehicleAt = 8 * h, car = true))
        assertTrue("the phone's clock was moved back", over(30 * min))
    }

    @Test fun `the car is gone only after it was seen, and twice in a row`() {
        val home = TripRules.CarWatch()
        repeat(5) { assertFalse("never connected: free at home stays free", home.gone(false)) }
        val car = TripRules.CarWatch()
        assertFalse(car.gone(true))
        assertFalse(car.gone(false))
        assertFalse("a blink", car.gone(true))
        assertFalse(car.gone(false))
        assertFalse("can't tell: no change", car.gone(null))
        assertTrue(car.gone(false))
    }

    @Test fun `slow traffic - two still readings with driving between them are not a stop`() {
        val slow = Reading(vehicle = 60, onFoot = 5, still = 35)
        val first = TripRules.duringTrip(standing, 10 * min, 0, 0L, byCarBluetooth = false)
        val between = TripRules.duringTrip(slow, 13 * min, first.walkSamples, first.stillSince, byCarBluetooth = false)
        assertEquals(0L, between.stillSince)
        assertNull(TripRules.duringTrip(standing, 17 * min, 0, between.stillSince, byCarBluetooth = false).end)
    }

    @Test fun `the name after a Hebrew letter gets a hyphen only when it needs one`() {
        assertEquals("יש לי זמן ל-Dani", "יש לי זמן ל{name}".named("Dani"))
        assertEquals("יש לי זמן לדני", "יש לי זמן ל{name}".named("דני"))
        assertEquals("X is free", "{name} is free".named("X"))
    }
}
