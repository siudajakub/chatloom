// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Channel between [WearBridge] and WatchBridge in Dart; methods in wear/PROTOCOL.md. */
class WearBridgePlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var bridge: WearBridge? = null
    private val main = Handler(Looper.getMainLooper())
    private val queue = WearRequestQueue(send = ::toDart, later = { delay, action -> main.postDelayed(action, delay) })

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        bridge = WearBridge.get(binding.applicationContext)
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        bridge = null
        queue.close()
    }

    internal fun request(nodeId: String, json: String, answer: (String?) -> Unit) = queue.add(nodeId, json, answer)

    private fun toDart(nodeId: String, json: String, answer: (String?) -> Unit) {
        val channel = channel ?: return answer(null)
        channel.invokeMethod(
            "request",
            mapOf("nodeId" to nodeId, "json" to json),
            object : MethodChannel.Result {
                override fun success(result: Any?) = answer(result as? String)
                override fun error(code: String, message: String?, details: Any?) = answer(null)
                override fun notImplemented() = answer(null)
            },
        )
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val bridge = bridge ?: return result.error("unavailable", null, null)
        val done = { failure: String? ->
            if (failure == null) result.success(null) else result.error(failure, null, null)
        }
        try {
            when (call.method) {
                "ready" -> {
                    queue.ready()
                    result.success(null)
                }
                "publishInbox" ->
                    bridge.publishInbox(call.required("json"), call.argument<Any>("urgent") != false, done)
                "revokeMedia" -> {
                    bridge.revokeMedia()
                    result.success(null)
                }
                "event" -> bridge.sendEvent(call.required("nodeIds"), call.required("json"), done)
                "sendFile" ->
                    bridge.sendFile(call.required("nodeId"), call.required("requestId"), call.required("path"), done)
                "shrinkImage" ->
                    bridge.shrinkImage(call.required("bytes"), call.required("maxPx"), call.required("maxBytes")) {
                        if (it == null) result.error("unsupported", null, null) else result.success(it)
                    }
                "nodes" -> bridge.nodes {
                    if (it == null) result.error("unavailable", null, null) else result.success(it)
                }
                else -> result.notImplemented()
            }
        } catch (_: IllegalArgumentException) {
            result.error("bad_request", null, null)
        }
    }

    private inline fun <reified T : Any> MethodCall.required(name: String): T =
        requireNotNull(argument<Any>(name) as? T)

    private companion object { const val CHANNEL = "pl.personal.chat/wear" }
}
