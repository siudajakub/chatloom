// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ActivityScenario
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import pl.personal.chatloom.wear.demo.DemoActivity
import pl.personal.chatloom.wear.ui.components.WakingPhone

/** On a real watch system image, with no phone and no pairing. */
@RunWith(AndroidJUnit4::class)
class SmokeTest {
    @get:Rule val rule = createEmptyComposeRule()
    private val context: Context = ApplicationProvider.getApplicationContext()

    /**
     * Right after the system has started, the window itself can take a while.
     * `waitUntilAtLeastOneExists` fails at once when there is none yet.
     */
    private fun waitFor(matcher: SemanticsMatcher) = rule.waitUntil(20_000) {
        rule.onAllNodes(matcher).fetchSemanticsNodes(atLeastOneRootRequired = false).isNotEmpty()
    }

    @Test fun startsWithoutAPhone() {
        ActivityScenario.launch<MainActivity>(Intent(context, MainActivity::class.java)).use {
            // Both are short: the placeholder comes after a moment and gives way to words.
            val waiting = hasContentDescription("Loading chats") or hasText(WakingPhone)
            val alone = hasText("Phone not connected") or hasText("Phone app not found")
            waitFor(waiting or alone)
        }
    }

    @Test fun opensAChatAndTheReplyScreen() {
        ActivityScenario.launch<DemoActivity>(Intent(context, DemoActivity::class.java)).use {
            val row = hasContentDescription("Anna Nowak", substring = true)
            waitFor(row)
            rule.onNode(row).performClick()
            waitFor(hasText("See you at six by the main entrance"))
            rule.onNode(hasText("Reply")).performClick()
            waitFor(hasContentDescription("Dictate or type"))
        }
    }
}
