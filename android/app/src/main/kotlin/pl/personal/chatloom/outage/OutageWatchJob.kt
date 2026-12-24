// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.outage

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.Calendar
import java.util.Collections
import java.util.concurrent.Executors

/**
 * Looks at the server about once an hour and tells the user when something is
 * broken, without Flutter and with the app closed. Android runs it together
 * with other work, so it costs one small request; [nudge] adds a look, at most
 * every ten minutes, when a push arrived or the app came to the screen.
 *
 * Jobs do not survive a reboot: that would need RECEIVE_BOOT_COMPLETED, which
 * this app does not have (nothing of it starts at boot). The first push or app
 * start after a reboot calls [nudge], which schedules the hourly job again.
 */
class OutageWatchJob : JobService() {
    private val stopped = Collections.synchronizedSet(mutableSetOf<Int>())

    override fun onStartJob(params: JobParameters): Boolean {
        stopped -= params.jobId
        val context = applicationContext
        worker.execute {
            guarded { look(context) { params.jobId in stopped } }
            jobFinished(params, false)
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        // Usually the network went away: the request must not count as failed.
        stopped += params.jobId
        return false
    }

    companion object {
        private const val HOURLY = 0x4F555431
        private const val SOON = 0x4F555432
        private const val AGAIN = 0x4F555433
        private const val HOUR_MS = 60 * 60 * 1000L

        /** Longer than every wait of [OutageWatch], so the second look decides. */
        private const val AGAIN_MS = 16 * 60 * 1000L
        private const val TIMEOUT_MS = 10_000
        private const val MAX_BYTES = 32 * 1024
        private const val PATH = "/_personal/health/v1/status"

        /** Looks, settings changes and their stored result never overlap. */
        private val worker = Executors.newSingleThreadExecutor { Thread(it, "outage-watch") }

        /** A push arrived or the app is on screen; returns at once. */
        fun nudge(context: Context) {
            val app = context.applicationContext
            worker.execute {
                guarded {
                    val store = OutageStore(app)
                    if (!store.watching) return@guarded
                    keepHourly(app)
                    if (OutageWatch.due(store.checkedAt, now())) schedule(app, SOON) {}
                }
            }
        }

        internal fun setEnabled(context: Context, enabled: Boolean) = worker.execute {
            guarded {
                val store = OutageStore(context)
                if (store.enabled == enabled) return@guarded
                store.setEnabled(enabled)
                if (enabled) {
                    if (store.watching) keepHourly(context)
                } else {
                    stop(context, store)
                    store.reset()
                }
            }
        }

        internal fun configure(context: Context, base: String, token: String) = worker.execute {
            guarded {
                val store = OutageStore(context)
                store.configure(base, token)
                if (store.watching) {
                    keepHourly(context)
                    schedule(context, SOON) {}
                }
            }
        }

        internal fun clear(context: Context) = worker.execute {
            guarded {
                val store = OutageStore(context)
                stop(context, store)
                store.clear()
            }
        }

        private fun stop(context: Context, store: OutageStore) {
            val jobs = context.getSystemService(JobScheduler::class.java)
            for (id in listOf(HOURLY, SOON, AGAIN)) jobs.cancel(id)
            OutageNotifier(context).cancel(store.state.records.map { it.code })
        }

        /** Scheduling a periodic job again would start its hour over. */
        private fun keepHourly(context: Context) {
            if (context.getSystemService(JobScheduler::class.java).getPendingJob(HOURLY) != null) return
            schedule(context, HOURLY) { setPeriodic(HOUR_MS) }
        }

        private fun schedule(context: Context, id: Int, setup: JobInfo.Builder.() -> Unit) {
            val job = JobInfo.Builder(id, ComponentName(context, OutageWatchJob::class.java))
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .apply(setup)
                .build()
            context.getSystemService(JobScheduler::class.java).schedule(job)
        }

        private fun look(context: Context, stopped: () -> Boolean) {
            val store = OutageStore(context)
            val base = store.base
            val token = store.token
            if (!store.enabled || base == null || token == null) return
            val at = now()
            if (!OutageWatch.due(store.checkedAt, at)) return
            if (!networkWorks(context)) return
            val reading = read(base, token, store)
            // Only a network that worked before and after proves the server silent.
            if (stopped() || (reading == OutageReading.Unreachable && !networkWorks(context))) return

            val decision = OutageWatch.judge(store.state, reading, at)
            store.checked(at, decision.state)
            val notifier = OutageNotifier(context)
            val quiet = OutageWatch.quietAt(Calendar.getInstance().get(Calendar.HOUR_OF_DAY))
            notifier.recovered(decision.recovered)
            var state = decision.state
            if (decision.alert.isNotEmpty() && notifier.alert(decision.alert, quiet)) {
                state = state.withShown(decision.alert)
                store.shown(state)
            }
            if (decision.alert.isNotEmpty() || decision.recovered.isNotEmpty()) {
                notifier.group(state.records.filter { it.shown }.map { it.code } + decision.recovered)
            }
            if (decision.lookAgain) schedule(context, AGAIN) { setMinimumLatency(AGAIN_MS) }
        }

        /** VALIDATED: Android itself reached the internet, so no captive portal and no dead Wi-Fi. */
        private fun networkWorks(context: Context): Boolean {
            val connectivity = context.getSystemService(ConnectivityManager::class.java)
            val network = connectivity.activeNetwork ?: return false
            return connectivity.getNetworkCapabilities(network)
                ?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true
        }

        private fun read(base: String, token: String, store: OutageStore): OutageReading {
            var connection: HttpURLConnection? = null
            return try {
                connection = (URL(base + PATH).openConnection() as HttpURLConnection).apply {
                    connectTimeout = TIMEOUT_MS
                    readTimeout = TIMEOUT_MS
                    // The token goes to the configured gateway only.
                    instanceFollowRedirects = false
                    useCaches = false
                    setRequestProperty("Authorization", "Bearer $token")
                    setRequestProperty("Accept", "application/json")
                }
                val code = connection.responseCode
                when {
                    code == HttpURLConnection.HTTP_OK ->
                        OutageStatus.parse(connection.body())?.let { OutageReading.Answered(it) } ?: OutageReading.Unknown
                    code == HttpURLConnection.HTTP_UNAUTHORIZED -> {
                        store.refused()
                        OutageReading.Unknown
                    }
                    // A proxy in front of a gateway that is down.
                    code in 502..504 -> OutageReading.Unreachable
                    else -> OutageReading.Unknown
                }
            } catch (_: IOException) {
                OutageReading.Unreachable
            } finally {
                connection?.disconnect()
            }
        }

        private fun HttpURLConnection.body(): String = inputStream.use { input ->
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(4096)
            while (out.size() <= MAX_BYTES) {
                val read = input.read(buffer)
                if (read < 0) return String(out.toByteArray(), Charsets.UTF_8)
                out.write(buffer, 0, read)
            }
            // Not a status: too long.
            ""
        }

        private fun now() = System.currentTimeMillis() / 1000

        /** A watcher must never take the app down with it. */
        private inline fun guarded(work: () -> Unit) {
            try {
                work()
            } catch (e: RuntimeException) {
                Log.w("ChatLoomOutage", "Failed: ${e.javaClass.simpleName}")
            }
        }
    }
}
