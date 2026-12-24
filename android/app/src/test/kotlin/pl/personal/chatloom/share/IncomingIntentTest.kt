package pl.personal.chatloom.share

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class IncomingIntentTest {
    @Test
    fun aNameNeverLeavesItsFolder() {
        for ((name, safe) in listOf(
            "../shared_prefs/FlutterSharedPreferences.xml" to "FlutterSharedPreferences.xml",
            "/data/data/app/files/key" to "key",
            "..\\..\\key" to "key",
            "a/.." to "file.jpg",
            ".." to "file.jpg",
            "" to "file.jpg",
            null to "file.jpg",
            ".hidden" to "hidden",
            "Zdjęcie 1.jpg" to "Zdjęcie 1.jpg",
            "a\u0000b\n.jpg" to "ab.jpg",
        )) {
            assertEquals(safe, IncomingIntent.safeName(name, "jpg"))
        }
    }

    @Test
    fun aLongNameKeepsItsExtension() {
        val name = IncomingIntent.safeName("x".repeat(300) + ".jpeg", null)
        assertTrue(name.length <= 100)
        assertTrue(name.endsWith(".jpeg"))
    }

    @Test
    fun everyAddressHasItsOwnFolder() {
        assertEquals(IncomingIntent.folderName("content://a/1"), IncomingIntent.folderName("content://a/1"))
        assertNotEquals(IncomingIntent.folderName("content://a/1"), IncomingIntent.folderName("content://a/2"))
    }
}
