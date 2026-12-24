// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.demo

import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.data.Hello
import pl.personal.chatloom.wear.data.Media
import pl.personal.chatloom.wear.data.Message
import pl.personal.chatloom.wear.data.Poll
import pl.personal.chatloom.wear.data.PollOption
import pl.personal.chatloom.wear.data.Quote
import pl.personal.chatloom.wear.data.Reaction
import pl.personal.chatloom.wear.data.Thread
import pl.personal.chatloom.wear.data.Transcript

/** Invented people and conversations, covering every kind of message and every state. */
class DemoData(private val now: Long) {
    private fun ago(minutes: Int) = now - minutes * 60_000L

    val hello = Hello(
        quickReplies = listOf("On my way", "OK, thanks!", "Can't talk now, later?", "Yes", "No"),
        reactions = listOf("❤️", "😂", "😮", "😢", "😡", "👍"),
        unread = 6,
        suggestions = true,
    )

    val suggestions = listOf("Great, see you there", "I might be five minutes late", "Should I get us a table?")
    val moreSuggestions = listOf("Can't wait!", "Leaving in ten minutes", "Which entrance is the main one?")
    val longSuggestions = listOf(
        "Perfect, I'll finish up here, take the tram at half past five and be at the main entrance just before six. ".repeat(4).take(397) + "...",
        "OK", "Rindfleischetikettierungsueberwachungsaufgabenuebertragungsgesetz",
    )

    val anna = Chat(
        "p:anna", "Anna Nowak", "avatar:anna", listOf("whatsapp", "messenger"), preview = "Perfect, see you at six by the main entrance",
        ts = ago(3), unread = 2, pinned = true, canSend = true, sendVia = "whatsapp", voice = "opus",
    )
    val trip = Chat(
        "r:trip", "Tatra weekend", null, listOf("messenger"), group = true, preview = "Who is driving on Friday?", previewSender = "Piotr",
        ts = ago(18), unread = 14, canSend = true, voice = "aac",
    )
    val team = Chat(
        "r:team", "Design team", null, listOf("slack"), group = true, preview = "New build is up", previewSender = "Marek",
        ts = ago(65), unread = 3, muted = true, canSend = true,
    )
    val mama = Chat("r:mama", "Mama", "avatar:mama", listOf("whatsapp"), preview = "Voice message", ts = ago(190), markedUnread = true, canSend = true, voice = "opus")
    val kasia = Chat("r:kasia", "Katarzyna Wiśniewska-Zielińska", null, listOf("instagram"), preview = "😂😂", ts = ago(60 * 26), canSend = true, voice = "aac", ephemeral = true)
    val leo = Chat("r:leo", "Leo", null, listOf("telegram"), preview = "You: Sent the files, tell me if anything is missing", ts = ago(60 * 24 * 3), canSend = true, voice = "opus")
    val bank = Chat("r:bank", "Dentist", null, listOf("gmessages"), preview = "Your visit is confirmed for 14 January, 9:30", ts = ago(60 * 24 * 12))

    val main = listOf(anna, trip, team, mama, kasia, leo, bank)
    val more = List(8) {
        Chat("r:old$it", listOf("Ola", "Tomek", "Book club", "Bartek", "Ewa Lis", "Neighbours", "Jan", "Ada")[it], null, listOf("signal"), preview = "See you then!", ts = ago(60 * 24 * (20 + it)), canSend = true)
    }
    val aside = listOf(leo.copy(id = "r:news", title = "Flat hunting", preview = "Two new offers in Wola"), bank)
    val requests = listOf(Chat("r:unknown", "Michael B.", null, listOf("instagram"), preview = "Hi! Is the bike still for sale?", ts = ago(240), unread = 1, canSend = true))

    private fun text(id: String, sender: String, minutes: Int, text: String, network: String? = null) =
        Message(id, sender, sender == "You", ago(minutes), "text", text, network = network, canReact = true, canReply = true, status = "read")

    val annaThread = Thread(
        anna,
        listOf(
            text("a1", "Anna", 60 * 26, "Did you manage to get the tickets?", "messenger"),
            text("a2", "You", 60 * 26 - 4, "Yes! Two seats in row 7", "messenger").copy(reactions = listOf(Reaction("❤️"))),
            text("a3", "Anna", 52, "Are we still on for today?", "whatsapp"),
            text("a4", "Anna", 51, "I finish at five", "whatsapp"),
            text("a5", "You", 44, "Yes! Where do we meet?", "whatsapp").copy(replyTo = Quote("Anna", "Are we still on for today?")),
            Message(
                "a6", "Anna", ts = ago(30), kind = "voice", text = "Voice message", network = "whatsapp", canReact = true, canReply = true,
                media = Media(durationMs = 14_000, playable = true),
                transcript = Transcript("done", "Let's meet at the cafe by the station, the one with the green door. If I'm late just order me a flat white.", "Meet at the station cafe"),
            ),
            text("a7", "You", 9, "Great, I'll be there before six", "whatsapp"),
            text("a8", "Anna", 4, "Perfect", "whatsapp").copy(reactions = listOf(Reaction("👍", own = true))),
            text("a9", "Anna", 3, "See you at six by the main entrance", "whatsapp"),
        ),
        cursor = "c1", hasMore = true, reactions = hello.reactions,
    )

    val tripThread = Thread(
        trip,
        listOf(
            text("t1", "Piotr", 300, "I found a cabin near Zakopane, four beds and a sauna"),
            Message("t2", "Piotr", ts = ago(299), kind = "image", text = "Photo", media = Media("photo:cabin", 1200, 800), canReact = true, canReply = true, reactions = listOf(Reaction("😮", 3), Reaction("❤️", 2, true))),
            text("t3", "Maja", 290, "Wow, book it!"),
            text("t4", "You", 288, "I'm in"),
            Message(
                "t5", "Maja", ts = ago(120), kind = "poll", text = "Poll: When do we leave?", canReply = true,
                poll = Poll("When do we leave?", options = listOf(PollOption("o1", "Friday 16:00", 3, true), PollOption("o2", "Friday 19:00", 1), PollOption("o3", "Saturday 7:00", 2), PollOption("o4", "Doesn't matter", 0))),
            ),
            Message("t6", "Maja", ts = ago(119), kind = "sticker", text = "Sticker", media = Media("sticker:cat", 512, 512), canReact = true, canReply = true),
            Message("t7", "Ola", ts = ago(70), kind = "notice", text = "Ola joined the group"),
            Message("t8", "Ola", ts = ago(66), kind = "deleted", text = "Ola deleted this message"),
            text("t9", "Piotr", 18, "Who is driving on Friday?"),
        ),
        cursor = "c1", hasMore = true, reactions = hello.reactions,
    )

    val mamaThread = Thread(
        mama,
        listOf(
            Message("m1", "Mama", ts = ago(60 * 30), kind = "call", text = "Missed voice call"),
            text("m2", "Mama", 60 * 29, "Call me when you can"),
            Message("m3", "You", true, ago(60 * 28), "call", "Voice call · 12 min"),
            Message("m4", "Mama", ts = ago(400), kind = "location", text = "Location: Market Square 4", canReact = true, canReply = true),
            Message("m5", "Mama", ts = ago(398), kind = "file", text = "recipe-pierogi.pdf", canReact = true, canReply = true),
            Message("m6", "Mama", ts = ago(395), kind = "round", text = "Video message", media = Media("photo:round", 400, 400, 21_000), canReact = true, canReply = true),
            Message("m7", "Mama", ts = ago(190), kind = "voice", text = "Voice message", media = Media(durationMs = 47_000, playable = true), transcript = Transcript("none", canRequest = true), canReact = true, canReply = true),
        ),
        reactions = hello.reactions,
    )

    val leoThread = Thread(
        leo,
        listOf(
            text("l1", "Leo", 60 * 24 * 3 + 9, "Can you send the scans tonight?"),
            text("l2", "You", 60 * 24 * 3 + 4, "Sure").copy(status = "read"),
            text("l3", "You", 60 * 24 * 3 + 2, "Here is the link to the folder").copy(status = "unconfirmed"),
            text("l4", "You", 60 * 24 * 3, "Sent the files, tell me if anything is missing").copy(status = "failed"),
        ),
        reactions = listOf("👍", "🔥"),
    )

    val kasiaThread = Thread(
        kasia,
        listOf(
            text("k1", "Katarzyna", 60 * 27, "You have to see this, the dog stole an entire baguette and ran three blocks with it before anyone could catch him. The baker was laughing so hard that he gave us another one for free!"),
            text("k2", "You", 60 * 26 + 2, "No way"),
            text("k3", "Katarzyna", 60 * 26, "😂😂"),
        ),
        reactions = hello.reactions,
    )

    val threads = listOf(annaThread, tripThread, mamaThread, leoThread, kasiaThread, Thread(team, listOf(text("d1", "Marek", 65, "New build is up"))), Thread(bank, listOf(text("b1", "Dentist", 60 * 24 * 12, "Your visit is confirmed for 14 January, 9:30"))))
        .associateBy { it.chat.id }

    /** One earlier page for [thread]. */
    fun older(thread: Thread) = thread.copy(
        messages = List(12) { text("${thread.chat.id}:older$it", if (it % 4 < 2) thread.chat.title.substringBefore(' ') else "You", 60 * 50 - it * 2, "Earlier message number ${it + 1}", thread.messages.first().network) } + thread.messages,
        hasMore = false, cursor = null,
    )
}
