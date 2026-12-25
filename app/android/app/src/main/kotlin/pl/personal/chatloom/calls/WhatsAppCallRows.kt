// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.calls

/** The rows WhatsApp adds to a saved contact: "Voice call +48…", "Video call +48…". */
object WhatsAppCallRows {
    const val PACKAGE = "com.whatsapp"

    data class Row(val id: Long, val address: String?, val label: String?)

    fun mimeType(video: Boolean): String =
        if (video) "vnd.android.cursor.item/vnd.com.whatsapp.video.call"
        else "vnd.android.cursor.item/vnd.com.whatsapp.voip.call"

    /** Digits of a full international number, or null for anything else. */
    fun number(value: String?): String? =
        value?.takeIf { it.length in 7..15 && it.all { char -> char in '0'..'9' } }

    /**
     * The row that calls exactly [number]: by its WhatsApp address, else by the
     * full number in its label. Never a similar number: this row starts a call.
     */
    fun find(rows: List<Row>, number: String): Row? =
        rows.firstOrNull { it.address == "$number@s.whatsapp.net" }
            ?: rows.firstOrNull { row -> row.label?.contains('+') == true && digits(row.label) == number }

    private fun digits(label: String) = label.substringAfter('+').filter { it in '0'..'9' }
}
