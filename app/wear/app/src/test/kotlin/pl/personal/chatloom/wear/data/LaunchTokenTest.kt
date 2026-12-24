// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import java.io.File
import java.nio.file.Files
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class LaunchTokenTest {
    @Test
    fun isMadeOncePerInstallation() {
        val directory = Files.createTempDirectory("token").toFile()
        val token = WatchGraph.launchToken(File(directory, "a"))
        assertTrue(token, Regex("[0-9a-f]{32}").matches(token))
        assertEquals(token, WatchGraph.launchToken(File(directory, "a")))
        assertNotEquals(token, WatchGraph.launchToken(File(directory, "b")))
        File(directory, "a").writeText("cut")
        assertEquals(32, WatchGraph.launchToken(File(directory, "a")).length)
        directory.deleteRecursively()
    }
}
