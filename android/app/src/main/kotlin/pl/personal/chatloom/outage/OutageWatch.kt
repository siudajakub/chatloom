// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.outage

import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

/** The gateway's content-free status; times in seconds of the gateway's own clock. */
internal data class OutageStatus(
    val now: Long,
    val startedAt: Long,
    val workerSeenAt: Long?,
    val issues: Set<String>,
    val pushFailingSince: Long?,
) {
    companion object {
        private const val MAX_ISSUES = 16

        /** Null when [json] is not a status this app understands. */
        fun parse(json: String): OutageStatus? = try {
            val root = JSONObject(json)
            val worker = root.optJSONObject("worker")
            val issues = worker?.optJSONArray("issues") ?: JSONArray()
            OutageStatus(
                now = root.getLong("now"),
                startedAt = root.getLong("startedAt"),
                workerSeenAt = worker?.seconds("seenAt"),
                issues = (0 until minOf(issues.length(), MAX_ISSUES))
                    .mapNotNull { issues.optJSONObject(it)?.optString("code") }
                    .filter { it !in OutageCodes.own && OutageText.of(it) != null }
                    .toSet(),
                pushFailingSince = root.optJSONObject("push")?.seconds("failingSince"),
            ).takeIf { root.optInt("v") == 1 }
        } catch (_: JSONException) {
            null
        }

        private fun JSONObject.seconds(name: String): Long? = if (isNull(name)) null else getLong(name)
    }
}

/** What one look at the server learned. */
internal sealed class OutageReading {
    /** The phone itself has no working network: nothing. */
    object NoNetwork : OutageReading()

    /** No answer although Android says the network works. */
    object Unreachable : OutageReading()

    /** An answer without a status: an older gateway, or a refused token. */
    object Unknown : OutageReading()

    class Answered(val status: OutageStatus) : OutageReading()
}

/** One outage from its first sight until it is over. [clearedAt]: the first look that found it gone. */
internal data class OutageRecord(val code: String, val shown: Boolean = false, val clearedAt: Long? = null)

/** Everything kept between two looks; times in seconds of the phone's clock. */
internal data class OutageState(val failingSince: Long? = null, val records: List<OutageRecord> = emptyList()) {
    /** Marks what a notification was really posted for. */
    fun withShown(codes: Collection<String>) =
        copy(records = records.map { if (it.code in codes) it.copy(shown = true) else it })

    fun toJson(): String = JSONObject().apply {
        failingSince?.let { put("failingSince", it) }
        put("records", JSONArray().apply {
            for (record in records) {
                put(JSONObject().apply {
                    put("code", record.code)
                    put("shown", record.shown)
                    record.clearedAt?.let { put("clearedAt", it) }
                })
            }
        })
    }.toString()

    companion object {
        fun parse(json: String?): OutageState = try {
            val root = JSONObject(json ?: "{}")
            val records = root.optJSONArray("records") ?: JSONArray()
            OutageState(
                root.time("failingSince"),
                (0 until records.length()).mapNotNull { records.optJSONObject(it) }.map {
                    OutageRecord(it.getString("code"), it.optBoolean("shown"), it.time("clearedAt"))
                },
            )
        } catch (_: JSONException) {
            OutageState()
        }

        private fun JSONObject.time(name: String): Long? = if (has(name)) getLong(name) else null
    }
}

/**
 * [alert]: outages without a notification yet. [recovered]: outages that were
 * shown and are over. [lookAgain]: something waits for a second look, which is
 * worth one more job before the hourly one.
 */
internal class OutageDecision(
    val state: OutageState,
    val alert: List<String>,
    val recovered: List<String>,
    val lookAgain: Boolean,
)

/** Decides what is an outage and when it is over. No Android, no clock, no network. */
internal object OutageWatch {
    const val UNREACHABLE_AFTER = 15 * 60L
    const val SILENT_AFTER = 20 * 60L
    const val PUSH_FAILING_AFTER = 30 * 60L
    const val RECOVERED_AFTER = 10 * 60L
    const val LOOK_EVERY = 10 * 60L

    /** Hours of the day in which an alert makes no sound. */
    fun quietAt(hour: Int) = hour >= 22 || hour < 8

    /** At most one look every ten minutes; a clock set back does not stop it. */
    fun due(lastAt: Long?, at: Long) = lastAt == null || at < lastAt || at - lastAt >= LOOK_EVERY

    fun judge(before: OutageState, reading: OutageReading, at: Long): OutageDecision {
        val failingSince: Long?
        val present: Set<String>
        // Neither present nor over: not known now, so left as it was.
        val over: (String) -> Boolean
        when (reading) {
            OutageReading.NoNetwork -> return OutageDecision(before, emptyList(), emptyList(), false)
            OutageReading.Unreachable -> {
                failingSince = before.failingSince?.takeIf { it <= at } ?: at
                present = if (at - failingSince >= UNREACHABLE_AFTER) setOf(OutageCodes.SERVER) else emptySet()
                over = { false }
            }
            OutageReading.Unknown -> {
                failingSince = null
                present = emptySet()
                over = { it == OutageCodes.SERVER }
            }
            is OutageReading.Answered -> {
                val status = reading.status
                failingSince = null
                present = presentIn(status)
                over = { it !in present && knownIn(status, it) }
            }
        }

        val recovered = mutableListOf<String>()
        var clearing = false
        val records = before.records.mapNotNull { record ->
            when {
                record.code in present -> record.copy(clearedAt = null)
                !over(record.code) -> record
                else -> {
                    val clearedAt = record.clearedAt?.takeIf { it <= at } ?: at
                    if (at - clearedAt >= RECOVERED_AFTER) {
                        if (record.shown) recovered += record.code
                        null
                    } else {
                        clearing = true
                        record.copy(clearedAt = clearedAt)
                    }
                }
            }
        }
        val known = records.map { it.code }
        val all = records + present.filter { it !in known }.map { OutageRecord(it) }
        return OutageDecision(
            state = OutageState(failingSince, all),
            alert = all.filter { !it.shown && it.code in present }.map { it.code },
            recovered = recovered,
            lookAgain = clearing || (failingSince != null && present.isEmpty()),
        )
    }

    private fun presentIn(status: OutageStatus): Set<String> = buildSet {
        if (workerSilent(status)) add(OutageCodes.WORKER)
        // What a silent worker reported last may be over.
        if (workerHeard(status)) addAll(status.issues)
        val failing = status.pushFailingSince
        if (failing != null && status.now - failing > PUSH_FAILING_AFTER) add(OutageCodes.PUSH)
    }

    private fun knownIn(status: OutageStatus, code: String) = when (code) {
        OutageCodes.SERVER -> true
        OutageCodes.PUSH -> status.pushFailingSince == null
        else -> workerHeard(status)
    }

    private fun workerHeard(status: OutageStatus) =
        status.workerSeenAt != null && status.now - status.workerSeenAt <= SILENT_AFTER

    /** Right after a gateway restart the worker has had no chance to report. */
    private fun workerSilent(status: OutageStatus) =
        status.workerSeenAt != null && !workerHeard(status) && status.now - status.startedAt > SILENT_AFTER
}
