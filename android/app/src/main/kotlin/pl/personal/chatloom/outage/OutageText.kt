// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.outage

/** Problems this phone finds itself; the worker's codes are `WorkerIssueCodes` in Dart. */
internal object OutageCodes {
    const val SERVER = "server_unreachable"
    const val WORKER = "worker_silent"
    const val PUSH = "push_rejected"
    const val NETWORK = "network_signed_out:"

    /** Never taken from the gateway's answer. */
    val own = setOf(SERVER, WORKER)
}

/** Fixed sentences: a problem never names a chat or a person. */
internal class OutageText private constructor(val title: String, val body: String) {
    companion object {
        private val networks = mapOf(
            "whatsapp" to "WhatsApp",
            "messenger" to "Messenger",
            "instagram" to "Instagram",
            "telegram" to "Telegram",
            "signal" to "Signal",
            "slack" to "Slack",
            "discord" to "Discord",
            "imessage" to "iMessage",
            "sms" to "SMS",
        )

        /** Null for a code this version does not know. */
        fun of(code: String): OutageText? {
            if (code.startsWith(OutageCodes.NETWORK)) {
                val name = networks[code.removePrefix(OutageCodes.NETWORK)] ?: return null
                return OutageText("$name is signed out", "Messages won’t arrive until you sign in again.")
            }
            return when (code) {
                OutageCodes.SERVER ->
                    OutageText("The server isn’t answering", "New messages may not alert you until it’s back.")
                OutageCodes.WORKER -> OutageText(
                    "Background worker is offline",
                    "Transcripts, reminders and scheduled messages wait until it’s back.",
                )
                OutageCodes.PUSH -> OutageText(
                    "Notifications are being rejected",
                    "New messages may not alert you. The push server needs valid Firebase credentials.",
                )
                "bridge_server_signed_out" -> OutageText(
                    "Bridge server is signed out",
                    "Transcripts of bridged chats wait. Sign it in again with your recovery key.",
                )
                "bridge_server_unreachable" -> OutageText(
                    "Bridge server isn’t answering",
                    "Transcripts of bridged chats wait. Check that it’s running.",
                )
                "matrix_sync_stalled" -> OutageText(
                    "Background worker can’t sync",
                    "Transcripts, reminders and scheduled messages wait.",
                )
                "transcripts_stuck" ->
                    OutageText("Transcripts are stuck", "Voice messages wait for their text.")
                "ai_key_rejected" -> OutageText(
                    "AI key was rejected",
                    "Transcripts, summaries and suggestions wait for a valid key.",
                )
                "ai_credit_empty" -> OutageText(
                    "AI credit has run out",
                    "Transcripts, summaries and suggestions wait until you add credit.",
                )
                "reminders_stuck" -> OutageText("Reminders are stuck", "Due reminders may not alert you.")
                else -> null
            }
        }

        fun recovered(code: String) = OutageText("Works again", "Solved: ${of(code)?.title ?: "a problem"}.")
    }
}
