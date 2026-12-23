// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import android.content.Intent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import pl.personal.chatloom.wear.chatToOpen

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
}
