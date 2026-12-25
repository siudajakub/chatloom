package pl.personal.chatloom.calls

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import pl.personal.chatloom.calls.WhatsAppCallRows.Row

class WhatsAppCallRowsTest {
    private val number = "48600100200"

    @Test
    fun theAddressWins() {
        val rows = listOf(
            Row(1, "48600100201@s.whatsapp.net", "Voice call +48 600 100 201"),
            Row(2, "$number@s.whatsapp.net", "Voice call +48 600 100 200"),
        )
        assertEquals(2L, WhatsAppCallRows.find(rows, number)?.id)
    }

    @Test
    fun theFullNumberInTheLabelIsEnough() {
        val rows = listOf(Row(3, "77@lid", "Połączenie głosowe +48 600 100 200"))
        assertEquals(3L, WhatsAppCallRows.find(rows, number)?.id)
    }

    @Test
    fun aSimilarNumberIsNeverCalled() {
        val rows = listOf(
            Row(4, "600100200@s.whatsapp.net", "Voice call 600 100 200"),
            Row(5, "148600100200@s.whatsapp.net", "Voice call +1 48600100200"),
            Row(6, null, null),
        )
        assertNull(WhatsAppCallRows.find(rows, number))
    }

    @Test
    fun onlyAFullNumberIsLookedUp() {
        assertEquals(number, WhatsAppCallRows.number(number))
        for (bad in listOf(null, "", "123", "+48600100200", "48600100200@lid", "1".repeat(16))) {
            assertNull(WhatsAppCallRows.number(bad))
        }
    }
}
