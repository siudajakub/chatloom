// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.calls

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.ContactsContract
import android.provider.Settings
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.util.concurrent.Executors

/**
 * Starts a call in WhatsApp through the row WhatsApp adds to a saved contact,
 * as the Contacts app does. Contacts are read only for a tapped call, only
 * WhatsApp's call rows, and nothing of them goes to Dart or leaves the phone.
 */
class NativeCallPlugin :
    FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler, PluginRegistry.RequestPermissionsResultListener {
    private var channel: MethodChannel? = null
    private var binding: ActivityPluginBinding? = null
    private var pending: Pair<MethodCall, MethodChannel.Result>? = null
    private val lookups = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        lookups.shutdown()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        this.binding = binding
        binding.addRequestPermissionsResultListener(this)
    }

    override fun onDetachedFromActivity() {
        binding?.removeRequestPermissionsResultListener(this)
        binding = null
        pending?.second?.success(UNAVAILABLE)
        pending = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val activity = binding?.activity ?: return result.success(if (call.method == "call") UNAVAILABLE else false)
        when (call.method) {
            "canReadContacts" -> result.success(canReadContacts(activity))
            "openSettings" -> result.success(openSettings(activity))
            "call" -> call(activity, call, result)
            else -> result.notImplemented()
        }
    }

    private fun call(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        val number = WhatsAppCallRows.number(call.argument("number")) ?: return result.success(UNAVAILABLE)
        val video = call.argument<Boolean>("video") == true
        if (!installed(activity)) return result.success("app_missing")
        if (!canReadContacts(activity)) {
            if (pending != null) return result.success(UNAVAILABLE)
            pending = call to result
            activity.requestPermissions(arrayOf(Manifest.permission.READ_CONTACTS), PERMISSION_REQUEST)
            return
        }
        lookups.execute {
            val row = try {
                WhatsAppCallRows.find(rows(activity, video), number)
            } catch (e: Exception) {
                main.post { result.success(UNAVAILABLE) }
                return@execute
            }
            main.post { result.success(if (row == null) "not_in_contacts" else start(row, video)) }
        }
    }

    private fun start(row: WhatsAppCallRows.Row, video: Boolean): String {
        // The app was left or closed meanwhile: no call out of nowhere.
        val activity = binding?.activity ?: return UNAVAILABLE
        val uri = ContentUris.withAppendedId(ContactsContract.Data.CONTENT_URI, row.id)
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, WhatsAppCallRows.mimeType(video))
            .setPackage(WhatsAppCallRows.PACKAGE)
        return try {
            activity.startActivity(intent)
            "started"
        } catch (e: ActivityNotFoundException) {
            UNAVAILABLE
        } catch (e: SecurityException) {
            UNAVAILABLE
        }
    }

    private fun rows(context: Context, video: Boolean): List<WhatsAppCallRows.Row> {
        val data = ContactsContract.Data.CONTENT_URI
        val columns = arrayOf(ContactsContract.Data._ID, ContactsContract.Data.DATA1, ContactsContract.Data.DATA3)
        val cursor = context.contentResolver.query(
            data, columns, "${ContactsContract.Data.MIMETYPE} = ?", arrayOf(WhatsAppCallRows.mimeType(video)), null,
        ) ?: return emptyList()
        return cursor.use {
            buildList {
                while (it.moveToNext()) add(WhatsAppCallRows.Row(it.getLong(0), it.getString(1), it.getString(2)))
            }
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray,
    ): Boolean {
        if (requestCode != PERMISSION_REQUEST) return false
        val (call, result) = pending ?: return true
        pending = null
        val activity = binding?.activity
        when {
            activity == null -> result.success(UNAVAILABLE)
            canReadContacts(activity) -> call(activity, call, result)
            // Android no longer asks: only the app's settings can allow it.
            grantResults.isNotEmpty() &&
                !activity.shouldShowRequestPermissionRationale(Manifest.permission.READ_CONTACTS) ->
                result.success("contacts_blocked")
            else -> result.success("contacts_denied")
        }
        return true
    }

    private fun canReadContacts(context: Context) =
        context.checkSelfPermission(Manifest.permission.READ_CONTACTS) == PackageManager.PERMISSION_GRANTED

    private fun installed(context: Context) = try {
        context.packageManager.getPackageInfo(WhatsAppCallRows.PACKAGE, 0)
        true
    } catch (e: PackageManager.NameNotFoundException) {
        false
    }

    private fun openSettings(activity: Activity) = try {
        activity.startActivity(
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", activity.packageName, null)),
        )
        true
    } catch (e: ActivityNotFoundException) {
        false
    }

    companion object {
        /** Same name as `NativeCalls.channel`. */
        const val CHANNEL = "pl.personal.chat/native_call"
        private const val PERMISSION_REQUEST = 48213
        private const val UNAVAILABLE = "unavailable"
    }
}
