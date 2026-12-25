package app.drivetalk.drivetalk

import org.json.JSONArray
import org.json.JSONObject

/** The background calls (device token only). Never on the main thread. */
/**
 * [quick]: a tap on a notification button — Android allows only a few
 * seconds, so shorter waits (owner, 2026-12-10: "Broadcast of Intent …
 * DECLINE" = the app didn't answer in time on a weak network).
 */
class DrivingApi(private val store: DrivingStore, private val quick: Boolean = false) {


    /**
     * kind: "ask" (talk?), "direct" (a friend tapped me: "X wants to talk
     * with you") or "quick" (quick connect, already agreed).
     */
    data class Offer(val id: String, val name: String, val kind: String = "ask")

    /** Why the last call failed ("no network", "server 500: …"), for the log. */
    var lastError: String? = null
        private set

    private fun rpc(fn: String, body: JSONObject): String? {
        if (store.url.isEmpty() || store.key.isEmpty() || store.token.isEmpty()) {
            lastError = "not set up"
            return null
        }
        return try {
            val wait = if (quick) 4_000 else 10_000
            val token = store.token
            val (code, text) = Http.post(
                "${store.url}/rest/v1/rpc/$fn",
                store.key,
                body.put("p_token", token).toString(),
                wait,
                wait,
            )
            if (code in 200..299) {
                lastError = null
                if (text.trim().trim('"') == "bad_token") store.tokenGone(token)
                text
            } else {
                lastError = "server $code: ${text.replace('\n', ' ').take(80)}"
                null
            }
        } catch (e: Exception) {
            lastError = "no network (${e.javaClass.simpleName})"
            null
        }
    }

    /** Asks the push server function [body] (D-119/D-120). Quietly does nothing on failure. */
    private fun callPush(body: JSONObject) {
        if (store.url.isEmpty() || store.key.isEmpty()) return
        try {
            Http.post("${store.url}/functions/v1/$PUSH_FUNCTION", store.key, body.toString(), 10_000, 20_000)
        } catch (e: Exception) {
            // Not set up yet, or no network: the phones still poll.
        }
    }

    /**
     * "I'm on the way": the push function tells my quick-connect friends
     * (D-119; the server decides who, at most once a day each).
     */
    fun notifyTrip() {
        if (store.token.isEmpty()) return
        callPush(JSONObject().put("kind", "trip").put("device_token", store.token))
    }

    /** After my action: whatever the server queued for others goes out now (D-120). */
    fun kick() = callPush(JSONObject().put("kind", "flush"))

    /**
     * Trip availability is a short lease that the running service renews:
     * if the phone kills the service, it ends by itself soon. Only a [new]
     * trip tells the push function; a renewal has nothing to send (a
     * question it creates is sent by the service, see pollOffers).
     */
    fun start(new: Boolean = true): String? = if (store.token.isEmpty()) {
        // Another phone took over this account (see DrivingStore.tokenGone).
        "bad_token"
    } else {
        rpc("auto_start", JSONObject().put("p_minutes", LEASE_MINUTES))?.trim('"')?.also { if (new) kick() }
    }

    companion object {
        /** The push server function as deployed in Supabase (D-119). */
        const val PUSH_FUNCTION = "smooth-responder"

        // Short, renewed every 2 minutes: if the phone stops, friends stop
        // seeing "on the way" within 6 minutes (owner, 2026-11-30).
        const val LEASE_MINUTES = 6
    }

    fun stop(): String? = rpc("auto_stop", JSONObject())?.trim('"')

    /**
     * Free for [minutes]. False if not allowed. The widget and the tile name
     * nobody: whoever I chose in "available to…" sees me. A routine names its
     * group ([circle]) or [everyone].
     */
    fun startManual(minutes: Int, mode: String = "free", circle: String = "", everyone: Boolean = false): Boolean {
        val body = JSONObject().put("p_minutes", minutes).put("p_mode", mode)
        // Meant for one group: only for them, or not at all (a network hiccup
        // must never open it to everyone).
        if (circle.isNotEmpty()) body.put("p_circle", circle)
        val r = if (everyone && circle.isEmpty()) {
            rpc("device_start", JSONObject(body.toString()).put("p_everyone", true))
                // A server from before 86 doesn't know the word: there, no
                // group is everyone.
                ?: if (lastError?.startsWith("server 404") == true) rpc("device_start", body) else null
        } else {
            rpc("device_start", body)
        }
        return (r?.let { it.trim() != "null" } ?: false).also { if (it) kick() }
    }

    /** "Stop" on the notification: end any availability (manual too). */
    fun stopAll(): String? = rpc("device_stop", JSONObject())?.trim('"')

    /**
     * Android blocked or stopped a trip: one short note for the owner (with
     * Android's reason, version and battery setting — D-175). Server 82.
     */
    fun report(kind: String, message: String): Boolean =
        rpc("device_report", JSONObject().put("p_kind", kind).put("p_message", message))
            ?.trim() == "true"

    /** Quick connect: cancel during the 5 seconds (reaches the other side). */
    fun cancelCall(offerId: String): Boolean =
        rpc("device_cancel_call", JSONObject().put("p_offer", offerId))?.trim() == "true"

    /** "In a call" (true) / "call ended" (false): friends see "in a call". */
    fun phoneCall(on: Boolean): String? =
        // A call closes my open questions: the one who said yes is told (D-121).
        rpc("device_phone_call", JSONObject().put("p_on", on))?.trim('"')?.also { if (on) kick() }

    /** Free friends for the home-screen widget (JSON, D-133); null = no answer. */
    fun freeFriends(): String? = rpc("device_free_friends", JSONObject())?.takeIf { it.trim().startsWith("[") }

    /** "It reached my phone" — the one who asked sees it (D-129). */
    fun shown(offerId: String): String? =
        rpc("device_offer_shown", JSONObject().put("p_offer", offerId))?.trim('"')

    fun decline(offerId: String): String? =
        rpc("auto_decline", JSONObject().put("p_offer", offerId))?.trim('"')

    /** "Talk" from the notification: status ("accepted", "pending", …) and who dials. */
    data class Answer(val status: String, val iCall: Boolean)

    fun answer(offerId: String): Answer? {
        val text = rpc("device_answer", JSONObject().put("p_offer", offerId)) ?: return null
        kick()
        return try {
            val o = JSONObject(text)
            Answer(o.optString("status", ""), o.optBoolean("i_call", false))
        } catch (e: Exception) {
            null
        }
    }

    /** A call agreed in the last 2 minutes: do I dial (iCall), or do they? */
    data class Call(val id: String, val name: String, val iCall: Boolean)

    fun calls(): List<Call>? {
        val text = rpc("device_calls", JSONObject()) ?: return null
        return try {
            val arr = JSONArray(text)
            (0 until arr.length()).map {
                val o = arr.getJSONObject(it)
                Call(
                    o.getString("offer_id"),
                    store.nameFor(o.optString("other_id", ""), o.optString("other_name", "")),
                    o.optBoolean("i_call", false),
                )
            }
        } catch (e: Exception) {
            null
        }
    }

    fun offers(): List<Offer>? {
        val text = rpc("auto_offers", JSONObject()) ?: return null
        return try {
            val arr = JSONArray(text)
            (0 until arr.length()).map {
                val o = arr.getJSONObject(it)
                Offer(
                    o.getString("offer_id"),
                    // The name saved in my contacts, if I have one.
                    store.nameFor(o.optString("other_id", ""), o.optString("other_name", "")),
                    o.optString("kind", "ask"),
                )
            }
        } catch (e: Exception) {
            null
        }
    }
}
