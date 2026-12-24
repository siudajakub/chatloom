// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.demo

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Shader
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.sin
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import pl.personal.chatloom.wear.data.Failure
import pl.personal.chatloom.wear.data.Hello
import pl.personal.chatloom.wear.data.Inbox
import pl.personal.chatloom.wear.data.InboxFilter
import pl.personal.chatloom.wear.data.Link
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.data.Media
import pl.personal.chatloom.wear.data.Message
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.data.Quote
import pl.personal.chatloom.wear.data.Reaction
import pl.personal.chatloom.wear.data.Recording
import pl.personal.chatloom.wear.data.Thread
import pl.personal.chatloom.wear.data.Transcript
import pl.personal.chatloom.wear.data.VoiceAudio
import pl.personal.chatloom.wear.data.WatchRepository

/** A phone that is not there: keeps everything in memory and writes down what was asked of it. */
class FakeWatchRepository(
    private val clock: () -> Long,
    private val files: File,
    private val latencyMs: Long = 0,
) : WatchRepository {
    val data = DemoData(clock())

    /** One line per call that would reach the phone, oldest first. */
    val calls = ArrayList<String>()

    /** While set, every action fails with it. */
    var failWith: Failure? = null

    /** The watch's disk is full: a send cannot be kept, so it does not happen. */
    var failStore = false

    /** While set, a send waits for it. */
    var holdStore: CompletableDeferred<Unit>? = null

    var suggestions = data.suggestions

    /** While set, suggested replies wait for it. */
    var holdSuggest: CompletableDeferred<Unit>? = null

    override val link = MutableStateFlow(Link.Connected)
    override val hello = MutableStateFlow(data.hello)
    val inboxes = InboxFilter.entries.associateWith { filter ->
        val chats = when (filter) {
            InboxFilter.Main -> data.main
            InboxFilter.Unread -> data.main.filter { it.isUnread }
            InboxFilter.Aside -> data.aside
            InboxFilter.Requests -> data.requests
        }
        MutableStateFlow(Loaded<Inbox>(Inbox(unread = data.hello.unread, chats = chats, hasMore = filter == InboxFilter.Main)))
    }
    val threads = data.threads.mapValues { MutableStateFlow(Loaded<Thread>(it.value)) }.toMutableMap()

    fun threadState(chatId: String) = threads.getOrPut(chatId) { MutableStateFlow(Loaded(null, error = Failure.NotFound)) }

    fun receive(chatId: String, message: Message) = edit(chatId) { it.copy(messages = it.messages + message, chat = it.chat.copy(unread = it.chat.unread + 1)) }

    private fun edit(chatId: String, change: (Thread) -> Thread) =
        threadState(chatId).update { loaded -> loaded.copy(value = loaded.value?.let(change)) }

    private fun editMessage(chatId: String, id: String, change: (Message) -> Message) =
        edit(chatId) { thread -> thread.copy(messages = thread.messages.map { if (it.id == id) change(it) else it }) }

    private suspend fun <T> answer(call: String, value: () -> T): Outcome<T> {
        calls += call
        if (latencyMs > 0) delay(latencyMs)
        failWith?.let { return Outcome.Failed(it) }
        return Outcome.Ok(value())
    }

    override fun inbox(filter: InboxFilter): Flow<Loaded<Inbox>> = inboxes.getValue(filter)
    override suspend fun refreshInbox(filter: InboxFilter) { calls += "refresh ${filter.wire}" }

    override suspend fun loadMoreInbox(filter: InboxFilter) = answer("more ${filter.wire}") {
        inboxes.getValue(filter).update { it.copy(value = it.value?.let { inbox -> inbox.copy(chats = inbox.chats + data.more, hasMore = false) }) }
    }

    override suspend fun search(query: String) = answer("search $query") {
        Inbox(chats = (data.main + data.more).filter { it.title.contains(query, ignoreCase = true) })
    }

    override fun thread(chatId: String): Flow<Loaded<Thread>> = threadState(chatId)
    override suspend fun loadOlder(chatId: String) = answer("older $chatId") { edit(chatId, data::older) }

    private suspend fun store(): Outcome<Unit>? {
        holdStore?.await()
        return if (failStore) Outcome.Failed(Failure.Internal) else null
    }

    override suspend fun sendText(chatId: String, text: String, replyTo: String?, route: String?): Outcome<Unit> {
        store()?.let { return it }
        calls += "text $chatId ${replyTo ?: "-"} $text" + via(route)
        push(chatId, "text", text, replyTo)
        return Outcome.Ok(Unit)
    }

    override suspend fun sendVoice(chatId: String, recording: Recording, replyTo: String?, route: String?): Outcome<Unit> {
        store()?.let { return it }
        calls += "voice $chatId ${replyTo ?: "-"} ${recording.file.extension}" + via(route)
        push(chatId, "voice", "Voice message", replyTo, Media(durationMs = recording.durationMs, playable = true))
        return Outcome.Ok(Unit)
    }

    private fun via(route: String?) = if (route == null) "" else " via $route"

    private var pushed = 0

    private fun push(chatId: String, kind: String, text: String, replyTo: String?, media: Media? = null, status: String = "sending") = edit(chatId) { thread ->
        val quoted = replyTo?.let { id -> thread.messages.firstOrNull { it.id == id } }
        thread.copy(
            messages = thread.messages + Message(
                "local:${++pushed}", "You", true, clock(), kind, text, status = status, media = media,
                replyTo = quoted?.let { Quote(it.sender, it.text) }, replyToId = replyTo, network = quoted?.network ?: thread.chat.sendVia,
            ),
        )
    }

    fun settle(chatId: String, status: String, canRetry: Boolean = true) = edit(chatId) { thread ->
        thread.copy(messages = thread.messages.map { if (it.status == "sending") it.copy(status = status, canRetry = canRetry) else it })
    }

    /** Written while the phone was away. */
    fun queue(chatId: String, vararg texts: String) = texts.forEach { push(chatId, "text", it, null, status = "waiting") }

    /** A recording that the network of [replyTo] cannot take. */
    fun refuse(chatId: String, replyTo: String?) {
        push(chatId, "voice", "Voice message", replyTo, Media(durationMs = 6_000, playable = true))
        settle(chatId, "failed", canRetry = false)
    }

    /** The user deleted the unsent message on the phone. */
    fun cancel(chatId: String) = edit(chatId) { thread -> thread.copy(messages = thread.messages.filterNot { it.status == "sending" }) }

    override fun retry(chatId: String, messageId: String) {
        calls += "retry $chatId $messageId"
        editMessage(chatId, messageId) { it.copy(status = "sending") }
    }

    override suspend fun react(chatId: String, messageId: String, key: String, remove: Boolean) = answer("react $messageId $key $remove") {
        editMessage(chatId, messageId) { message ->
            val others = message.reactions.filterNot { it.own }
            message.copy(reactions = if (remove) others else others + Reaction(key, own = true))
        }
    }

    override suspend fun vote(chatId: String, messageId: String, optionIds: List<String>) = answer("vote $messageId ${optionIds.joinToString(",")}") {
        editMessage(chatId, messageId) { message ->
            message.copy(poll = message.poll?.let { poll ->
                poll.copy(options = poll.options.map { it.copy(own = it.id in optionIds, votes = it.votes - (if (it.own) 1 else 0) + (if (it.id in optionIds) 1 else 0)) })
            })
        }
    }

    override suspend fun markRead(chatId: String, messageId: String?) = answer("read $chatId ${messageId ?: "null"}") {
        edit(chatId) { it.copy(chat = it.chat.copy(unread = 0, markedUnread = false)) }
    }

    override suspend fun markUnread(chatId: String) = answer("unread $chatId") { }
    override suspend fun mute(chatId: String, muted: Boolean, until: Long?) = answer("mute $chatId $muted $until") { }
    override suspend fun pin(chatId: String, value: Boolean) = answer("pin $chatId $value") { }
    override suspend fun archive(chatId: String, value: Boolean) = answer("archive $chatId $value") {
        inboxes.getValue(InboxFilter.Main).update { it.copy(value = it.value?.let { inbox -> inbox.copy(chats = inbox.chats.filterNot { chat -> chat.id == chatId }) }) }
    }
    override suspend fun remind(chatId: String, dueAt: Long) = answer("remind $chatId $dueAt") { }
    override suspend fun transcribe(chatId: String, messageId: String) = answer("transcribe $messageId") {
        Transcript("done", "I made too much soup, come over on Sunday and take some home.", "Soup on Sunday").also { done -> editMessage(chatId, messageId) { it.copy(transcript = done) } }
    }

    override suspend fun suggest(chatId: String, replyTo: String?, avoid: List<String>): Outcome<List<String>> {
        val result = answer("suggest $chatId ${replyTo ?: "-"}" + if (avoid.isEmpty()) "" else " not ${avoid.joinToString("|")}") {
            if (avoid.isEmpty()) suggestions else data.moreSuggestions
        }
        holdSuggest?.await()
        return result
    }

    override suspend fun image(ref: String, px: Int): ByteArray? = if (failWith != null) null else DemoPictures.draw(ref, px)
    override suspend fun voiceAudio(chatId: String, messageId: String): Outcome<VoiceAudio> =
        answer("audio $messageId") { VoiceAudio.Stored(DemoPictures.tone(File(files, "demo.wav"))) }
    override suspend fun openOnPhone(chatId: String?) = answer("open $chatId") { }

    /** Puts the phone into one of the situations the state screens explain. */
    fun block(failure: Failure?, link: Link = Link.Connected, hidden: Boolean = false) {
        this.link.value = link
        hello.value = if (hidden) Hello(hidden = true, unread = 3) else data.hello
        val stale = failure == null
        inboxes.values.forEach { it.value = Loaded(if (hidden) Inbox(hidden = true, unread = 3) else null, stale, failure) }
        val reason = if (hidden) Failure.ContentHidden else failure?.takeIf { it == Failure.SignedOut || it == Failure.Disabled }
        if (reason != null) threads.values.forEach { it.value = Loaded(null, error = reason) }
    }

    /** The phone answers again, with a list it has just made. */
    fun unblock() {
        link.value = Link.Connected
        hello.value = data.hello
        inboxes.getValue(InboxFilter.Main).value = Loaded(Inbox(unread = data.hello.unread, updatedAt = clock() + 1, chats = data.main))
        data.threads.forEach { (id, thread) -> threadState(id).value = Loaded(thread) }
    }
}

/** Drawn on the spot, so the demo ships no pictures. */
private object DemoPictures {
    fun draw(ref: String, px: Int): ByteArray {
        val (kind, name) = ref.split(":")
        val wide = kind == "photo" && name != "round"
        val bitmap = Bitmap.createBitmap(px, if (wide) px * 2 / 3 else px, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        when (kind) {
            "avatar" -> portrait(canvas, name)
            "sticker" -> cat(canvas)
            else -> cabin(canvas)
        }
        return ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
    }

    private fun Canvas.sky(top: Long, bottom: Long) = drawPaint(Paint().apply {
        shader = LinearGradient(0f, 0f, 0f, height.toFloat(), top.toInt(), bottom.toInt(), Shader.TileMode.CLAMP)
    })

    private fun paint(color: Long) = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = color.toInt() }

    private fun portrait(canvas: Canvas, name: String) = with(canvas) {
        val s = width / 100f
        if (name == "anna") sky(0xFFF6B48F, 0xFFD9668B) else sky(0xFF8FC7B5, 0xFF3F7F8C)
        val hair = paint(if (name == "anna") 0xFF4A2A22 else 0xFFB9B2AA)
        drawCircle(50 * s, 44 * s, 27 * s, hair)
        drawRect(23 * s, 44 * s, 77 * s, 74 * s, hair)
        drawOval(18 * s, 72 * s, 82 * s, 130 * s, paint(if (name == "anna") 0xFFF4F1EA else 0xFF274653))
        drawRect(43 * s, 62 * s, 57 * s, 80 * s, paint(0xFFE9B99A))
        drawCircle(50 * s, 48 * s, 19 * s, paint(0xFFF3C9AC))
    }

    private fun cabin(canvas: Canvas) = with(canvas) {
        val w = width / 120f
        val h = height / 80f
        sky(0xFF2C4A7C, 0xFFF0A878)
        fun shape(color: Long, vararg points: Float) = drawPath(Path().apply {
            moveTo(points[0] * w, points[1] * h)
            for (i in 2 until points.size step 2) lineTo(points[i] * w, points[i + 1] * h)
            close()
        }, paint(color))
        shape(0xFF5B6E93, 0f, 52f, 28f, 20f, 46f, 40f, 70f, 12f, 98f, 42f, 120f, 26f, 120f, 80f, 0f, 80f)
        shape(0xFFEFF3F8, 70f, 12f, 62f, 22f, 69f, 20f, 74f, 25f, 79f, 21f)
        shape(0xFF22384A, 0f, 60f, 120f, 54f, 120f, 80f, 0f, 80f)
        shape(0xFF6B3F2A, 44f, 52f, 80f, 52f, 80f, 70f, 44f, 70f)
        shape(0xFF3B241B, 38f, 54f, 62f, 38f, 86f, 54f)
        shape(0xFFFFD27A, 52f, 57f, 60f, 57f, 60f, 64f, 52f, 64f)
        shape(0xFFFFD27A, 66f, 57f, 74f, 57f, 74f, 64f, 66f, 64f)
    }

    private fun cat(canvas: Canvas) = with(canvas) {
        val s = width / 100f
        val fur = paint(0xFFF2A65A)
        listOf(18f to 44f, 56f to 82f).forEach { (left, right) ->
            drawPath(Path().apply { moveTo(left * s, 42 * s); lineTo((if (left < 50) left + 4 else right - 4) * s, 12 * s); lineTo(right * s, 30 * s); close() }, fur)
        }
        drawCircle(50 * s, 54 * s, 34 * s, fur)
        val dark = paint(0xFF2B1B12)
        drawCircle(38 * s, 50 * s, 5 * s, dark)
        drawCircle(62 * s, 50 * s, 5 * s, dark)
        drawCircle(50 * s, 60 * s, 3 * s, paint(0xFFE0607E))
        val line = Paint(dark).apply { style = Paint.Style.STROKE; strokeWidth = 2.4f * s; strokeCap = Paint.Cap.ROUND }
        drawArc(40 * s, 58 * s, 50 * s, 70 * s, 20f, 140f, false, line)
        drawArc(50 * s, 58 * s, 60 * s, 70 * s, 20f, 140f, false, line)
    }

    /** Twelve quiet seconds, so that a picture can be taken while it plays. */
    fun tone(file: File): File {
        val rate = 16_000
        val samples = rate * 12
        val bytes = ByteBuffer.allocate(44 + samples * 2).order(ByteOrder.LITTLE_ENDIAN)
        bytes.put("RIFF".toByteArray()).putInt(36 + samples * 2).put("WAVEfmt ".toByteArray()).putInt(16)
            .putShort(1).putShort(1).putInt(rate).putInt(rate * 2).putShort(2).putShort(16).put("data".toByteArray()).putInt(samples * 2)
        repeat(samples) { bytes.putShort((sin(2 * PI * 330 * it / rate) * 3000).toInt().toShort()) }
        file.parentFile?.mkdirs()
        file.writeBytes(bytes.array())
        return file
    }
}
