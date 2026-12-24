// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import android.content.Intent
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import pl.personal.chatloom.wear.ChatOpener
import pl.personal.chatloom.wear.chatToOpen

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class LaunchTest {
    private fun intent(chat: String?, token: String?) = Intent().putExtra("chatId", chat).putExtra("launchToken", token)

    @Test fun `the tile opens its chat`() = assertEquals("p:anna", chatToOpen(intent("p:anna", "secret"), "secret"))

    @Test fun `any other app only opens the list`() {
        assertNull(chatToOpen(intent("p:anna", null), "secret"))
        assertNull(chatToOpen(intent("p:anna", "guess"), "secret"))
        assertNull(chatToOpen(intent("p:anna", ""), ""))
        assertNull(chatToOpen(intent("", "secret"), "secret"))
        assertNull(chatToOpen(Intent(), "secret"))
    }

    /** Opens each intent while the token for the first one is still being read, and says which chats opened. */
    private fun TestScope.opened(vararg intents: Intent): List<String> {
        val slow = CompletableDeferred<String>()
        var reads = 0
        // The file is read to its end, whatever happened to the one who asked for it.
        val opener = ChatOpener(backgroundScope) { if (reads++ == 0) withContext(NonCancellable) { slow.await() } else "secret" }
        intents.forEach { opener.open(it); runCurrent() }
        slow.complete("secret")
        runCurrent()
        val chats = ArrayList<String>()
        backgroundScope.launch { opener.chats.collect { chats += it } }
        runCurrent()
        return chats
    }

    @Test fun `the newest tap wins, also over one still being checked`() = runTest {
        assertEquals(listOf("p:anna"), opened(intent("p:anna", "secret")))
        assertEquals(listOf("r:trip"), opened(intent("p:anna", "secret"), intent("r:trip", "secret")))
    }

    @Test fun `a plain start takes back a chat that has not opened yet`() = runTest {
        assertEquals(emptyList<String>(), opened(intent("p:anna", "secret"), Intent()))
    }
}
