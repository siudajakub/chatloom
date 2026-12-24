// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.util.zip.GZIPOutputStream
import kotlin.random.Random
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class FrameTest {
    @Test
    fun shortStaysPlainAndLongIsCompressed() {
        val short = """{"a":"ż"}"""
        assertEquals(0, Frame.wrap(short)!![0].toInt())
        assertEquals(short, Frame.unwrap(Frame.wrap(short)!!))
        val long = "abc żółć ".repeat(20_000)
        val body = Frame.wrap(long)!!
        assertEquals(1, body[0].toInt())
        assertTrue(body.size < 5_000)
        assertEquals(long, Frame.unwrap(body))
    }

    @Test
    fun refusesWhatDoesNotFit() {
        val noise = Random(1).nextBytes(200_000).joinToString("") { "%02x".format(it) }
        assertNull(Frame.wrap(noise))
        assertNull(Frame.unwrap(ByteArray(Frame.MAX_BYTES + 1)))
    }

    @Test
    fun refusesDamageAndBombs() {
        assertNull(Frame.unwrap(ByteArray(0)))
        assertNull(Frame.unwrap(byteArrayOf(7, 1, 2)))
        assertNull(Frame.unwrap(byteArrayOf(1, 1, 2)))
        val bomb = ByteArrayOutputStream().apply { write(1); GZIPOutputStream(this).use { it.write(ByteArray(30_000_000)) } }
        assertTrue(bomb.size() < Frame.MAX_BYTES)
        assertNull(Frame.unwrap(bomb.toByteArray()))
    }

    @Test
    fun aFileIsCompleteOrAbsent() {
        val dir = Files.createTempDirectory("frame").toFile()
        val source = File(dir, "a").apply { writeBytes(Random(2).nextBytes(50_000)) }
        val wire = ByteArrayOutputStream().also { ChannelFile.write(source, it) }.toByteArray()
        val target = File(dir, "in/b")
        ChannelFile.read(ByteArrayInputStream(wire), target)
        assertArrayEquals(source.readBytes(), target.readBytes())

        assertArrayEquals(source.readBytes(), ChannelFile.readBytes(ByteArrayInputStream(wire), 50_000))
        assertNull(ChannelFile.readBytes(ByteArrayInputStream(wire), 49_999))
        assertThrows(IOException::class.java) { ChannelFile.readBytes(ByteArrayInputStream(wire, 0, wire.size - 1), 50_000) }

        val cut = File(dir, "in/c")
        assertThrows(IOException::class.java) { ChannelFile.read(ByteArrayInputStream(wire, 0, wire.size - 1), cut) }
        assertFalse(cut.exists())
        assertThrows(IOException::class.java) { ChannelFile.read(ByteArrayInputStream(ByteArray(8) { 127 }), cut) }
        assertEquals(listOf("b"), File(dir, "in").list()!!.toList())
        dir.deleteRecursively()
    }
}
