// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.outage

import android.content.Context
import android.content.Intent
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Channel to OutageAlerts in Dart, which gets the token and opens the tapped problem. */
class OutageWatchPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var context: Context? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context = context ?: return result.error("unavailable", null, null)
        when (call.method) {
            "setEnabled" -> {
                OutageWatchJob.setEnabled(context, call.arguments == true)
                result.success(null)
            }
            "hasToken" -> result.success(OutageStore(context).token != null)
            "configure" -> {
                val base = call.argument<String>("base")
                val token = call.argument<String>("token")
                if (base == null || !base.startsWith("https://") || token.isNullOrEmpty()) {
                    return result.error("bad_request", null, null)
                }
                OutageWatchJob.configure(context, base, token)
                result.success(null)
            }
            "clear" -> {
                OutageWatchJob.clear(context)
                result.success(null)
            }
            "takeTapped" -> {
                result.success(tapped)
                tapped = null
            }
            else -> result.notImplemented()
        }
    }

    companion object {
        /** Same name as `OutageTokenSetup.channel`. */
        const val CHANNEL = "pl.personal.chat/outage"

        /** Code of the alert the user tapped, until Dart takes it. */
        private var tapped: String? = null

        /**
         * Reads the tap from the activity's [intent]. One that Android repeats
         * from the list of recent apps is not a new tap.
         */
        fun onIntent(intent: Intent, engine: FlutterEngine?) {
            if (intent.action != OutageNotifier.TAP_ACTION) return
            val code = intent.getStringExtra(OutageNotifier.TAP_CODE)
            intent.removeExtra(OutageNotifier.TAP_CODE)
            if (code == null || intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
            tapped = code
            // Without Dart yet it is taken when the app is up.
            (engine?.plugins?.get(OutageWatchPlugin::class.java) as? OutageWatchPlugin)
                ?.channel?.invokeMethod("tapped", null)
        }
    }
}
