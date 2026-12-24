// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.Build
import android.util.Log

/**
 * Keeps the process running for a request that takes more than a few seconds.
 * A process that Play services have let go of is cached, and a cached process
 * is frozen after about ten seconds, in the middle of a cold start or a voice
 * message. A foreground service may not start from there; an expedited job may.
 * Refused or late, it changes nothing: the watch asks again.
 */
class WearKeepAliveJob : JobService() {
    override fun onStartJob(params: JobParameters): Boolean {
        val bridge = WearBridge.get(this)
        synchronized(lock) {
            if (!bridge.hold.isBusy) return false
            running = this to params
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        synchronized(lock) { running = null }
        return false
    }

    companion object {
        private const val JOB_ID = 0x57454152
        private val lock = Any()
        private var running: Pair<JobService, JobParameters>? = null

        internal fun start(context: Context) {
            try {
                val job = JobInfo.Builder(JOB_ID, ComponentName(context, WearKeepAliveJob::class.java)).apply {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) setExpedited(true) else setOverrideDeadline(0)
                }.build()
                context.getSystemService(JobScheduler::class.java).schedule(job)
            } catch (e: RuntimeException) {
                Log.w("ChatLoomWear", "Keep-alive refused: ${e.javaClass.simpleName}")
            }
        }

        internal fun finish() {
            val done = synchronized(lock) { running.also { running = null } } ?: return
            done.first.jobFinished(done.second, false)
        }
    }
}
