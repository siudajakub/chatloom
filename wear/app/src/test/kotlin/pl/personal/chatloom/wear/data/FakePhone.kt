// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive

/** A phone that answers from [answers]; without an entry it stays silent. */
internal class FakePhone(private val scope: CoroutineScope) : PhoneTransport {
    override var secure = true
    var phone: Phone = Phone.Found("phone")
    var delivers = true
    val requests = mutableListOf<Request>()
    val files = mutableMapOf<String, ByteArray>()
    val links = mutableListOf<String>()
    var takesFiles = true
    var fileMs = 0L
    var active = 0
    var mostActive = 0
    val changes = MutableSharedFlow<Unit>()
    lateinit var receive: suspend (nodeId: String, body: ByteArray) -> Unit

    /** method → raw result JSON, or `!code` for an error. */
    val answers = mutableMapOf<String, suspend (Request) -> String?>()

    override suspend fun findPhone() = phone
    override fun phoneChanges() = changes

    override suspend fun send(nodeId: String, path: String, body: ByteArray): Boolean {
        if (!delivers) return false
        val request = WireJson.decodeFromString(Request.serializer(), Frame.unwrap(body)!!)
        requests += request
        scope.launch {
            active++
            mostActive = maxOf(mostActive, active)
            val answer = answers[request.method]?.invoke(request)
            active--
            if (answer != null) respond(request.id, answer, nodeId)
        }
        return true
    }

    suspend fun respond(id: String, answer: String, nodeId: String = "phone") {
        val json = if (answer.startsWith("!")) """{"v":1,"id":"$id","ok":false,"error":"${answer.drop(1)}"}"""
        else """{"v":1,"id":"$id","ok":true,"result":$answer}"""
        receive(nodeId, Frame.wrap(json)!!)
    }

    override suspend fun sendFile(nodeId: String, path: String, file: File): Boolean {
        delay(fileMs)
        if (takesFiles) files[path] = file.readBytes()
        return takesFiles
    }

    override suspend fun openLink(nodeId: String, link: String): Boolean {
        links += link
        return true
    }

    fun sent(method: String) = requests.filter { it.method == method }

    companion object {
        fun after(ms: Long, answer: String): suspend (Request) -> String? = { delay(ms); answer }
    }
}

internal fun Request.text(key: String) = params[key]?.jsonPrimitive?.contentOrNull
internal fun fixture(name: String) = File("../fixtures/$name").readText()
internal fun JsonObject.json() = toString()
