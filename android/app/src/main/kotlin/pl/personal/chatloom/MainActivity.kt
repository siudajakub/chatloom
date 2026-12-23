package pl.personal.chatloom

import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine

import android.content.Context
import android.content.Intent
import android.os.Bundle
import pl.personal.chatloom.media.MediaStorePlugin
import pl.personal.chatloom.round.TelegramRoundPlugin
import pl.personal.chatloom.wear.WearBridgePlugin

class MainActivity : FlutterFragmentActivity() {

    override fun attachBaseContext(base: Context) {
        super.attachBaseContext(base)
    }


    override fun onCreate(savedInstanceState: Bundle?) {
        intent?.let(::dropBareLink)
        super.onCreate(savedInstanceState)
    }

    override fun onNewIntent(intent: Intent) {
        dropBareLink(intent)
        super.onNewIntent(intent)
    }

    /**
     * `pl.personal.chat://chat` (the watch's "Open on phone" without a chat)
     * only opens the app. Flutter would route it as a link to an unnamed chat
     * and show the new-chat page.
     */
    private fun dropBareLink(intent: Intent) {
        val link = intent.data ?: return
        if (link.scheme == "pl.personal.chat" && link.host == "chat" && link.path.orEmpty().trim('/').isEmpty() &&
            link.query == null && link.fragment == null
        ) {
            intent.data = null
            intent.action = Intent.ACTION_MAIN
        }
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine? {
        return provideEngine(this)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        // do nothing, because the engine was been configured in provideEngine
    }

    companion object {
        var engine: FlutterEngine? = null
        fun provideEngine(context: Context): FlutterEngine {
            val eng = engine ?: FlutterEngine(context, emptyArray(), true, false)
            if (!eng.plugins.has(TelegramRoundPlugin::class.java)) {
                eng.plugins.add(TelegramRoundPlugin())
            }
            // battery-lifecycle (BP-08): Battery Saver -> lite mode.
            if (!eng.plugins.has(PowerSavingPlugin::class.java)) {
                eng.plugins.add(PowerSavingPlugin())
            }
            if (!eng.plugins.has(MediaStorePlugin::class.java)) {
                eng.plugins.add(MediaStorePlugin())
            }
            if (!eng.plugins.has(WearBridgePlugin::class.java)) {
                eng.plugins.add(WearBridgePlugin())
            }
            engine = eng
            return eng
        }
    }
}
