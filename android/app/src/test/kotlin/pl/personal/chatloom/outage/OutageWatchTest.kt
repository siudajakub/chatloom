// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.outage

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class OutageWatchTest {
    private val start = 1_800_000_000L
    private var at = start
    private var state = OutageState()

    /** One look [minutes] after the last; shows what it is told to unless [notify] is off. */
    private fun look(minutes: Long, reading: OutageReading, notify: Boolean = true): OutageDecision {
        at += minutes * 60
        val decision = OutageWatch.judge(state, reading, at)
        // Every look goes through the stored form, as on the phone.
        val kept = if (notify) decision.state.withShown(decision.alert) else decision.state
        state = OutageState.parse(kept.toJson())
        assertEquals(kept, state)
        return decision
    }

    private fun status(
        vararg issues: String,
        workerAge: Long? = 1,
        up: Long = 600,
        pushFailing: Long? = null,
    ): OutageReading {
        // The gateway's clock is its own.
        val now = 5_000_000L
        return OutageReading.Answered(
            OutageStatus(now, now - up * 60, workerAge?.let { now - it * 60 }, issues.toSet(), pushFailing?.let { now - it * 60 }),
        )
    }

    private fun assertQuiet(decision: OutageDecision) {
        assertEquals(emptyList<String>(), decision.alert)
        assertEquals(emptyList<String>(), decision.recovered)
    }

    @Test
    fun anUnreachableServerNeedsTwoFailuresFifteenMinutesApart() {
        val first = look(0, OutageReading.Unreachable)
        assertQuiet(first)
        assertTrue(first.lookAgain)
        assertQuiet(look(10, OutageReading.Unreachable))
        assertEquals(listOf(OutageCodes.SERVER), look(5, OutageReading.Unreachable).alert)
        // The same outage is never told twice.
        assertQuiet(look(60, OutageReading.Unreachable))
        assertFalse(look(60, OutageReading.Unreachable).lookAgain)
    }

    @Test
    fun anAnswerBetweenTwoFailuresStartsOver() {
        look(0, OutageReading.Unreachable)
        assertQuiet(look(10, status()))
        assertQuiet(look(10, OutageReading.Unreachable))
        assertEquals(listOf(OutageCodes.SERVER), look(16, OutageReading.Unreachable).alert)
    }

    @Test
    fun aPhoneWithoutNetworkLearnsNothing() {
        look(0, OutageReading.Unreachable)
        val before = state
        assertQuiet(look(60, OutageReading.NoNetwork))
        assertEquals(before, state)
    }

    @Test
    fun worksAgainComesOnceAfterTwoGoodLooks() {
        assertEquals(listOf("transcripts_stuck"), look(0, status("transcripts_stuck")).alert)
        val good = look(60, status())
        assertQuiet(good)
        assertTrue(good.lookAgain)
        // Back within the ten minutes: still the same outage.
        assertQuiet(look(10 - 1, status("transcripts_stuck")))
        assertQuiet(look(60, status()))
        assertEquals(listOf("transcripts_stuck"), look(10, status()).recovered)
        assertQuiet(look(60, status()))
        // A later one is a new outage.
        assertEquals(listOf("transcripts_stuck"), look(60, status("transcripts_stuck")).alert)
    }

    @Test
    fun anOutageNobodyWasShownEndsQuietly() {
        assertEquals(listOf("ai_key_rejected"), look(0, status("ai_key_rejected"), notify = false).alert)
        // The permission is still missing: tried again, not lost.
        assertEquals(listOf("ai_key_rejected"), look(60, status("ai_key_rejected"), notify = false).alert)
        assertQuiet(look(60, status()))
        assertQuiet(look(60, status()))
        assertEquals(OutageState(), state)
    }

    @Test
    fun aSilentWorkerIsAnOutageAndItsOldReportsAreNot() {
        assertQuiet(look(0, status(workerAge = 20)))
        assertEquals(listOf(OutageCodes.WORKER), look(60, status("reminders_stuck", workerAge = 21)).alert)
        // Heard again: the silence is over, the report counts.
        assertEquals(listOf("reminders_stuck"), look(60, status("reminders_stuck")).alert)
        assertEquals(listOf(OutageCodes.WORKER), look(60, status("reminders_stuck")).recovered)
    }

    @Test
    fun aFreshGatewayOrOneThatNeverHeardAWorkerAccusesNobody() {
        assertQuiet(look(0, status(workerAge = 90, up = 20)))
        assertQuiet(look(60, status(workerAge = null)))
        assertEquals(emptyList<OutageRecord>(), state.records)
    }

    @Test
    fun whatIsNotKnownNowIsNeitherOverNorNew() {
        look(0, status("transcripts_stuck"))
        for (reading in listOf(OutageReading.Unreachable, OutageReading.Unknown, status(workerAge = 90, up = 5))) {
            assertQuiet(look(20, reading))
        }
        assertEquals(listOf(OutageRecord("transcripts_stuck", shown = true)), state.records)
    }

    @Test
    fun rejectedPushesAreToldAfterHalfAnHour() {
        assertQuiet(look(0, status(pushFailing = 30)))
        assertEquals(listOf(OutageCodes.PUSH), look(60, status(pushFailing = 31)).alert)
        // Failing again for a moment is not "works again".
        assertQuiet(look(60, status(pushFailing = 5)))
        assertQuiet(look(60, status()))
        assertEquals(listOf(OutageCodes.PUSH), look(60, status()).recovered)
    }

    @Test
    fun severalProblemsComeTogether() {
        assertEquals(
            setOf("ai_credit_empty", "network_signed_out:whatsapp", OutageCodes.PUSH),
            look(0, status("ai_credit_empty", "network_signed_out:whatsapp", pushFailing = 60)).alert.toSet(),
        )
        assertEquals(listOf("matrix_sync_stalled"), look(60, status("ai_credit_empty", "matrix_sync_stalled")).alert)
    }

    @Test
    fun aClockSetBackNeitherAlertsNorStops() {
        look(0, OutageReading.Unreachable)
        assertQuiet(look(-600, OutageReading.Unreachable))
        assertEquals(listOf(OutageCodes.SERVER), look(15, OutageReading.Unreachable).alert)
        assertTrue(OutageWatch.due(null, start))
        assertTrue(OutageWatch.due(start, start - 1))
        assertFalse(OutageWatch.due(start, start + 599))
        assertTrue(OutageWatch.due(start, start + 600))
    }

    @Test
    fun nightsAreQuiet() {
        assertEquals((22..23) + (0..7), (0..23).filter(OutageWatch::quietAt).sortedBy { (it + 2) % 24 })
    }

    @Test
    fun readsTheGatewaysStatus() {
        val json = """{"v":1,"now":900,"startedAt":100,"worker":{"seenAt":880,"issues":[
            {"code":"bridge_server_signed_out","since":5},{"code":"network_signed_out:telegram","since":5},
            {"code":"network_signed_out:Some Name","since":5},{"code":"worker_silent","since":5},{"code":"new_one","since":5},7
            ]},"push":{"failingSince":null}}"""
        val status = OutageStatus.parse(json)!!
        assertEquals(880L, status.workerSeenAt)
        assertEquals(setOf("bridge_server_signed_out", "network_signed_out:telegram"), status.issues)
        assertNull(status.pushFailingSince)
        val fresh = OutageStatus.parse("""{"v":1,"now":9,"startedAt":1,"worker":{"seenAt":null,"issues":[]},"push":{"failingSince":3}}""")!!
        assertNull(fresh.workerSeenAt)
        assertEquals(3L, fresh.pushFailingSince)
        for (bad in listOf("", "[]", "{}", """{"v":2,"now":9,"startedAt":1}""", """{"v":1,"now":"soon","startedAt":1}""")) {
            assertNull(bad, OutageStatus.parse(bad))
        }
    }

    @Test
    fun aDamagedStateStartsEmpty() {
        for (bad in listOf(null, "", "nonsense", """{"records":[{}]}""")) assertEquals(OutageState(), OutageState.parse(bad))
    }

    @Test
    fun everyCodeHasFixedSentences() {
        // The codes of `WorkerIssueCodes` (worker_readiness.dart) and this phone's own.
        val codes = listOf(
            "bridge_server_signed_out", "bridge_server_unreachable", "matrix_sync_stalled", "transcripts_stuck",
            "ai_key_rejected", "ai_credit_empty", "reminders_stuck", "push_rejected", "network_signed_out:signal",
            OutageCodes.SERVER, OutageCodes.WORKER,
        )
        for (code in codes) assertNotNull(code, OutageText.of(code))
        assertEquals(codes.size, codes.map { OutageText.of(it)!!.title }.toSet().size)
        assertEquals("Solved: Signal is signed out.", OutageText.recovered("network_signed_out:signal").body)
        assertNull(OutageText.of("network_signed_out:matrix"))
        assertNull(OutageText.of("anything"))
    }
}
