// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import org.json.JSONException
import org.json.JSONObject

internal object WearPaths {
    const val REQUEST = "/chatloom/v1/req"
    const val RESPONSE = "/chatloom/v1/res"
    const val EVENT = "/chatloom/v1/event"
    const val INBOX = "/chatloom/v1/inbox"
    const val INBOX_KEY = "b"
    const val VOICE = "/chatloom/v1/voice/"
    const val MEDIA = "/chatloom/v1/media/"
    const val WATCH_CAPABILITY = "chatloom_watch"

    /** Used as a file name and as part of a path, so nothing else is let through. */
    private val token = Regex("[A-Za-z0-9_-]{8,64}")

    fun isToken(value: String?) = value != null && token.matches(value)

    fun voiceActionId(path: String): String? =
        if (path.startsWith(VOICE)) path.removePrefix(VOICE).takeIf(::isToken) else null
}

/** What the native side has to know about a request; the rest passes through to Dart unread. */
internal class WearRequest private constructor(private val body: JSONObject, val id: String, val method: String) {
    val isVoice get() = method == "sendVoice"
    val isMedia get() = method == "media"
    val actionId: String? get() = body.optJSONObject("params")?.optString("actionId")

    /** The path is ours alone: one that came from the watch is dropped, for every method. */
    fun json(voiceFile: String? = null): String {
        body.optJSONObject("params")?.apply {
            remove(FILE_PATH)
            if (voiceFile != null) put(FILE_PATH, voiceFile)
        }
        return body.toString()
    }

    companion object {
        private const val FILE_PATH = "filePath"

        fun parse(json: String): WearRequest? = try {
            val body = JSONObject(json)
            val id = body.optString("id")
            val method = body.optString("method")
            if (id.length in 1..128 && method.length in 1..32) WearRequest(body, id, method) else null
        } catch (_: JSONException) {
            null
        }

        fun isOk(response: String): Boolean = try {
            JSONObject(response).optBoolean("ok")
        } catch (_: JSONException) {
            false
        }

        fun error(id: String, code: String): String =
            JSONObject().put("v", 1).put("id", id).put("ok", false).put("error", code).toString()
    }
}
