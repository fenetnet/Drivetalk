package app.drivetalk.drivetalk

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context

/**
 * "Not available any more" must reach the server (owner, 2026-12-24: "it
 * can't be that I'm at home and the app still thinks I'm free"). Parking is
 * exactly where reception is worst, so: tried at once, again a few times,
 * and if there's still no network Android itself sends it the moment there
 * is (a one-time job, also if the app was closed meanwhile).
 */
object StopNow {
    /** Only the automatic trip, or everything (my own free time too). */
    enum class What { TRIP, ALL }

    private const val JOB_ID = 7301
    private const val MAX_AGE_MS = 3 * 60 * 60_000L
    private val WAITS_MS = longArrayOf(0L, 2_000L, 5_000L, 10_000L)

    /** [done] runs once it was sent, or after the last quick try. */
    fun send(context: Context, what: What, done: (() -> Unit)? = null) {
        val app = context.applicationContext
        val store = DrivingStore(app)
        // Never replace "everything" by "only the trip".
        store.owe(if (store.stopOwed == What.ALL.name) What.ALL.name else what.name)
        schedule(app)
        Thread {
            try {
                for (wait in WAITS_MS) {
                    if (wait > 0L) Thread.sleep(wait)
                    if (deliver(app)) break
                }
            } catch (e: Exception) {
                // The job sends it later.
            } finally {
                done?.invoke()
            }
        }.start()
    }

    /**
     * A "stop" is still waiting for a network. Asked when the app opens:
     * sent now if there is one, not only when Android gets to the job.
     */
    fun owed(context: Context): Boolean {
        val store = DrivingStore(context)
        if (store.stopOwed.isEmpty()) return false
        val app = context.applicationContext
        Thread {
            try {
                deliver(app)
            } catch (e: Exception) {
                // The job sends it.
            }
        }.start()
        return true
    }

    /** One try. True when nothing is owed any more. Never on the main thread. */
    fun deliver(app: Context): Boolean {
        val store = DrivingStore(app)
        val number = store.stopNumber
        val owed = store.stopOwed
        if (owed.isEmpty()) return true
        // Free time never lasts longer than this: nothing left to stop, and
        // an old "stop" must not end something newer.
        if (System.currentTimeMillis() - store.stopOwedAt > MAX_AGE_MS) {
            clear(app)
            return true
        }
        val api = DrivingApi(store, quick = true)
        val answer = if (owed == What.ALL.name) api.stopAll() else api.stop()
        // An old token (another phone took over): not done — sent again once
        // the app got a new one.
        if (answer == null || answer == "bad_token") return false
        // (Free again, or a newer stop, meanwhile: not this one's to clear.)
        if (store.stopNumber == number) clear(app)
        // The open app shows it at once.
        DrivingEvents.send("stopped")
        return true
    }

    /** Free again (a new trip, my own choice): the old "stop" no longer counts. */
    fun clear(context: Context) {
        val store = DrivingStore(context)
        if (store.stopOwed.isEmpty()) return
        store.stopOwed = ""
        try {
            context.getSystemService(JobScheduler::class.java)?.cancel(JOB_ID)
        } catch (e: Exception) {
            // Not scheduled.
        }
    }

    private fun schedule(app: Context) {
        try {
            app.getSystemService(JobScheduler::class.java)?.schedule(
                JobInfo.Builder(JOB_ID, ComponentName(app, StopJob::class.java))
                    .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                    .setMinimumLatency(20_000L)
                    // Also after the phone was restarted.
                    .setPersisted(true)
                    .setBackoffCriteria(30_000L, JobInfo.BACKOFF_POLICY_LINEAR)
                    .build(),
            )
        } catch (e: Exception) {
            // The quick tries above, and the server's own time limit, remain.
        }
    }
}

/** Sends an owed "stop" once there is a network. */
class StopJob : JobService() {
    override fun onStartJob(params: JobParameters?): Boolean {
        Thread {
            val sent = try {
                StopNow.deliver(applicationContext)
            } catch (e: Exception) {
                false
            }
            if (sent) DrivingStore(applicationContext).log("stop sent once there was a network")
            jobFinished(params, !sent)
        }.start()
        return true
    }

    override fun onStopJob(params: JobParameters?): Boolean =
        DrivingStore(applicationContext).stopOwed.isNotEmpty()
}
