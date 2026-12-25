package app.drivetalk.drivetalk

import android.content.Context
import android.content.SharedPreferences

/**
 * Settings for automatic driving availability, kept in the app's private
 * storage on this phone. The device token can only start/stop driving
 * availability, list open offers (names) and say "not now" for its owner.
 */
class DrivingStore(context: Context) {
    companion object {
        /** One "shown" update at a time (notification actions run on other threads). */
        private val lock = Any()
    }

    private val prefs: SharedPreferences =
        context.getSharedPreferences("drivetalk_driving", Context.MODE_PRIVATE)

    var enabled: Boolean
        get() = prefs.getBoolean("enabled", false)
        set(v) = prefs.edit().putBoolean("enabled", v).apply()

    var inVehicle: Boolean
        get() = prefs.getBoolean("inVehicle", false)
        set(v) = prefs.edit().putBoolean("inVehicle", v).apply()

    /** The double check (TripCheck): Android said "vehicle" at (ms), 0 = none. */
    var pendingTripAt: Long
        get() = prefs.getLong("pendingTripAt", 0L)
        set(v) = prefs.edit().putLong("pendingTripAt", v).apply()

    var walkSamples: Int
        get() = prefs.getInt("walkSamples", 0)
        set(v) = prefs.edit().putInt("walkSamples", v).apply()

    var stillSince: Long
        get() = prefs.getLong("stillSince", 0L)
        set(v) = prefs.edit().putLong("stillSince", v).apply()

    /** The "who's free now" widget's list (JSON, D-133). */
    var widgetFriends: String
        get() = prefs.getString("widgetFriends", "[]") ?: "[]"
        set(v) = prefs.edit().putString("widgetFriends", v).apply()

    /** My own free time is "driving" (set by the app) — like a trip (D-130). */
    var manualDriving: Boolean
        get() = prefs.getBoolean("manualDriving", false)
        set(v) = prefs.edit().putBoolean("manualDriving", v).apply()

    /** Driving now (a trip, or my free time as "driving"). */
    val drivingNow: Boolean get() = inVehicle || (freeNow && manualDriving)

    /** This trip came from the car's Bluetooth (it ends it too). */
    var tripByBluetooth: Boolean
        get() = prefs.getBoolean("tripByBluetooth", false)
        set(v) = prefs.edit().putBoolean("tripByBluetooth", v).apply()

    /** I pressed "Stop" on this drive at (ms); 0 = no (see TripCheck). */
    var driveStoppedAt: Long
        get() = prefs.getLong("driveStoppedAt", 0L)
        set(v) {
            // commit: it must survive the app being closed right after.
            prefs.edit().putLong("driveStoppedAt", v).commit()
        }

    /** … and since then, last seen in a vehicle at (ms). */
    var driveVehicleAt: Long
        get() = prefs.getLong("driveVehicleAt", 0L)
        set(v) = prefs.edit().putLong("driveVehicleAt", v).apply()

    /** Checks so far while "in a vehicle?" is being confirmed. */
    var pendingChecks: Int
        get() = prefs.getInt("pendingChecks", 0)
        set(v) = prefs.edit().putInt("pendingChecks", v).apply()

    /** When my car's Bluetooth disconnected (ms); 0 = connected since. */
    var carOffAt: Long
        get() = prefs.getLong("carOffAt", 0L)
        set(v) = prefs.edit().putLong("carOffAt", v).apply()

    /** A "stop" the server hasn't confirmed yet (see StopNow); "" = none. */
    var stopOwed: String
        get() = prefs.getString("stopOwed", "") ?: ""
        set(v) {
            // commit: it must survive the app being closed right after.
            prefs.edit().putString("stopOwed", v).commit()
        }

    /** Counts the stops: an answer to an old one never clears a newer one. */
    val stopNumber: Long get() = prefs.getLong("stopNumber", 0L)

    /** When the owed stop happened (ms). */
    val stopOwedAt: Long get() = prefs.getLong("stopOwedAt", 0L)

    fun owe(what: String) {
        prefs.edit()
            .putString("stopOwed", what)
            .putLong("stopNumber", stopNumber + 1)
            .putLong("stopOwedAt", System.currentTimeMillis())
            .commit()
    }

    /**
     * The server doesn't know this phone's [old] token any more (the same
     * account was opened on another phone): the app asks for a new one when
     * it opens, and until then the widget says "open the app".
     */
    fun tokenGone(old: String) = synchronized(lock) {
        if (token == old) prefs.edit().putString("token", "").commit()
    }

    /** Manual availability: keep the service until this time (ms). */
    var availableUntil: Long
        get() = prefs.getLong("availableUntil", 0L)
        set(v) = prefs.edit().putLong("availableUntil", v).apply()

    /**
     * "For the whole trip": the free time ends when the detected trip ends
     * (not only at its time limit).
     */
    var endWithTrip: Boolean
        get() = prefs.getBoolean("endWithTrip", false)
        set(v) = prefs.edit().putBoolean("endWithTrip", v).apply()

    val configured: Boolean get() = token.isNotEmpty() && url.isNotEmpty()

    /** Free right now (as far as this phone knows). */
    val freeNow: Boolean get() = availableUntil > System.currentTimeMillis()

    /** My routines as JSON (set by the app): see Routines.kt. */
    var routines: String
        get() = prefs.getString("routines", "[]") ?: "[]"
        set(v) = prefs.edit().putString("routines", v).apply()

    /** Friend id → the name saved in my contacts (stays on this phone). */
    var names: String
        get() = prefs.getString("names", "{}") ?: "{}"
        set(v) = prefs.edit().putString("names", v).apply()

    /** The name to show/say: mine for them if I saved one, else theirs. */
    fun nameFor(otherId: String, fallback: String): String = try {
        org.json.JSONObject(names).optString(otherId, "").ifBlank { fallback }
    } catch (e: Exception) {
        fallback
    }

    /** The car's Bluetooth (optional, extra trip signal). */
    var carAddress: String
        get() = prefs.getString("carAddress", "") ?: ""
        set(v) = prefs.edit().putString("carAddress", v).apply()
    /** Several cars (owner: some have two): addresses joined with ','. */
    val carAddresses: List<String>
        get() = carAddress.split(',').map { it.trim() }.filter { it.isNotEmpty() }
    var carName: String
        get() = prefs.getString("carName", "") ?: ""
        set(v) = prefs.edit().putString("carName", v).apply()

    val url: String get() = prefs.getString("url", "") ?: ""
    val key: String get() = prefs.getString("key", "") ?: ""
    val token: String get() = prefs.getString("token", "") ?: ""
    val minutes: Int get() = prefs.getInt("minutes", 120)

    /**
     * A short log of what the phone did (trip start/end and why, pushes,
     * notifications, phone calls) for the test info. No names or numbers;
     * stays on the phone; the last 15 lines.
     */
    fun log(event: String) = synchronized(lock) {
        val time = java.text.SimpleDateFormat("dd/MM HH:mm:ss", java.util.Locale.US)
            .format(java.util.Date())
        val old = prefs.getString("eventLog", "") ?: ""
        val lines = (old.split('\n').filter { it.isNotBlank() } + "$time $event").takeLast(25)
        // commit, not apply: a refusal may be followed by the process ending.
        prefs.edit().putString("eventLog", lines.joinToString("\n")).commit()
    }

    val eventLog: String
        get() = prefs.getString("eventLog", "") ?: ""

    /**
     * Offers already shown (and read aloud), so a restarted service doesn't
     * show them again. id → when (ms); kept for 3 hours.
     */
    fun markShown(offerId: String): Boolean = synchronized(lock) {
        val now = System.currentTimeMillis()
        val json = try {
            org.json.JSONObject(prefs.getString("shownOffers", "{}") ?: "{}")
        } catch (e: Exception) {
            org.json.JSONObject()
        }
        if (json.has(offerId)) return@synchronized false
        val keep = org.json.JSONObject()
        for (k in json.keys()) {
            val t = json.optLong(k)
            if (now - t < 3 * 60 * 60 * 1000L) keep.put(k, t)
        }
        keep.put(offerId, now)
        prefs.edit().putString("shownOffers", keep.toString()).apply()
        true
    }

    /** Was this offer shown in a notification here (in the last 3 hours)? */
    fun wasShown(offerId: String): Boolean = try {
        org.json.JSONObject(prefs.getString("shownOffers", "{}") ?: "{}").has(offerId)
    } catch (e: Exception) {
        false
    }

    /** Push notifications work on this phone (D-120): poll the server less often. */
    var pushReady: Boolean
        get() = prefs.getBoolean("pushReady", false)
        set(v) = prefs.edit().putBoolean("pushReady", v).apply()

    /** Texts come from the app (Hebrew strings live in the app's ARB file). */
    fun text(name: String, fallback: String): String =
        prefs.getString("text_$name", null) ?: fallback

    /** Server address + this phone's device token (no detection yet). */
    fun configure(url: String, key: String, token: String, texts: Map<String, String>) {
        val e = prefs.edit()
            .putString("url", url.trimEnd('/'))
            .putString("key", key)
            .putString("token", token)
        for ((k, v) in texts) e.putString("text_$k", v)
        e.commit()
    }

    fun save(url: String, key: String, token: String, minutes: Int, texts: Map<String, String>) {
        configure(url, key, token, texts)
        prefs.edit().putInt("minutes", minutes).putBoolean("enabled", true).commit()
    }

    fun saveTexts(texts: Map<String, String>) {
        val e = prefs.edit()
        for ((k, v) in texts) e.putString("text_$k", v)
        e.apply()
    }

    fun clear() {
        prefs.edit().clear().apply()
    }
}

private val gluedPrefix = Regex("(^|[\\s\"(״׳])([ובלמשהכ]{1,3})([A-Za-z0-9])")

/** The name in its place; "לDani" → "ל-Dani" (like joinHebrewPrefixes in the app). */
fun String.named(name: String): String =
    replace("{name}", name).replace(gluedPrefix, "$1$2-$3")
