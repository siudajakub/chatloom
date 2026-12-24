// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class LiveUpdatesTest {
    private val seconds = mutableListOf<Long>()
    private var answer = LiveUpdates.Answer.NoAnswer

    private fun TestScope.updates() = LiveUpdates(
        backgroundScope,
        now = { testScheduler.currentTime },
        subscribe = { seconds += testScheduler.currentTime / 1_000; answer },
        onReconnected = {},
    )

    @Test
    fun anUnreachablePhoneIsTriedLessAndLessOften() = runTest {
        val live = updates()
        live.enter(LiveUpdates.INBOX)
        advanceTimeBy(230_000)
        assertEquals(listOf<Long>(0, 15, 45, 105, 165, 225), seconds)
    }

    @Test
    fun aReturningPhoneStartsTheWaitsAgain() = runTest {
        val live = updates()
        live.enter(LiveUpdates.INBOX)
        advanceTimeBy(110_000)
        seconds.clear()
        live.wake()
        advanceTimeBy(50_000)
        assertEquals(listOf<Long>(110, 125, 155), seconds)

        answer = LiveUpdates.Answer.Ok
        live.wake()
        advanceTimeBy(76_000)
        seconds.clear()
        answer = LiveUpdates.Answer.NoAnswer
        advanceTimeBy(100_000)
        // The renewal, then short waits again.
        assertEquals(listOf<Long>(310, 325), seconds)
    }

    @Test
    fun nothingIsAskedWithoutViewers() = runTest {
        val live = updates()
        live.wake()
        advanceTimeBy(300_000)
        assertEquals(emptyList<Long>(), seconds)
        answer = LiveUpdates.Answer.Ok
        live.enter("chat")
        runCurrent()
        live.leave("chat")
        advanceTimeBy(300_000)
        live.wake()
        advanceTimeBy(300_000)
        assertEquals(listOf<Long>(300), seconds)
    }
}
