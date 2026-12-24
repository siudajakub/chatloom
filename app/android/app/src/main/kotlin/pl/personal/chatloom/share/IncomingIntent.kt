package pl.personal.chatloom.share

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import java.io.File
import java.security.MessageDigest

/**
 * Makes an intent from another app safe before Flutter and its plugins read it.
 *
 * MainActivity is exported, so any app can send it anything. The share plugin
 * copies a stream to `cacheDir/<name given by the other app>`, where `../`
 * reaches this app's own files, and takes a `file://` URI or a text as a path.
 * So shared streams are copied here, each into a folder of its own under a
 * cleaned name, and the plugin only ever sees those copies.
 */
object IncomingIntent {
    private const val FOLDER = "shared_in"
    private const val KEEP_MS = 7L * 24 * 60 * 60 * 1000
    private const val MAX_FILES = 100

    /** Extras with which another app could choose the first page or the engine. */
    private val launchExtras = listOf(
        "route", "initial_route", "dart_entrypoint", "dart_entrypoint_uri",
        "dart_entrypoint_args", "cached_engine_id", "cached_engine_group_id",
        "background_mode", "destroy_engine_with_activity", "enable_state_restoration",
    )

    fun clean(context: Context, intent: Intent): Intent = try {
        val safe = Intent(intent)
        launchExtras.forEach(safe::removeExtra)
        when (safe.action) {
            // With a type the plugin would open the address as a file.
            Intent.ACTION_VIEW -> if (safe.type != null) safe.setDataAndType(safe.data, null)
            Intent.ACTION_SEND -> cleanSend(context, safe)
            Intent.ACTION_SEND_MULTIPLE -> cleanSendMultiple(context, safe)
        }
        safe
    } catch (_: RuntimeException) {
        // Extras that cannot be read (another app's own classes): just open.
        Intent(Intent.ACTION_MAIN)
    }

    @Suppress("DEPRECATION")
    private fun cleanSend(context: Context, intent: Intent) {
        val file = (intent.getParcelableExtra(Intent.EXTRA_STREAM) as? Uri)
            ?.let { copy(context, it, intent.type) }
        if (file != null) {
            intent.putExtra(Intent.EXTRA_STREAM, Uri.fromFile(file))
            return
        }
        intent.removeExtra(Intent.EXTRA_STREAM)
        if (intent.getStringExtra(Intent.EXTRA_TEXT).isNullOrBlank()) {
            intent.action = Intent.ACTION_MAIN
        } else {
            // Without a stream it is text, whatever type it claims.
            intent.setDataAndType(null, "text/plain")
        }
    }

    @Suppress("DEPRECATION")
    private fun cleanSendMultiple(context: Context, intent: Intent) {
        val uris = intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
        val types = intent.getStringArrayExtra(Intent.EXTRA_MIME_TYPES)
        val files = ArrayList<Uri>()
        val fileTypes = ArrayList<String?>()
        uris.take(MAX_FILES).forEachIndexed { index, uri ->
            val file = copy(context, uri, types?.getOrNull(index)) ?: return@forEachIndexed
            files.add(Uri.fromFile(file))
            fileTypes.add(types?.getOrNull(index))
        }
        if (files.isEmpty()) {
            intent.removeExtra(Intent.EXTRA_STREAM)
            intent.action = Intent.ACTION_MAIN
            return
        }
        intent.putParcelableArrayListExtra(Intent.EXTRA_STREAM, files)
        if (types != null) intent.putExtra(Intent.EXTRA_MIME_TYPES, fileTypes.toTypedArray())
    }

    /** A private copy of another app's [uri], or null when it is not one. */
    private fun copy(context: Context, uri: Uri, type: String?): File? {
        val authority = uri.authority?.substringAfterLast('@')
        if (uri.scheme != "content" || authority.isNullOrEmpty()) return null
        // This app's own files are not something another app shares.
        val owner = context.packageManager.resolveContentProvider(authority, 0)?.packageName
        if (owner == context.packageName) return null
        val root = File(context.cacheDir, FOLDER)
        val old = System.currentTimeMillis() - KEEP_MS
        root.listFiles()?.filter { it.lastModified() < old }?.forEach { it.deleteRecursively() }
        // The same share keeps its path, so a replayed intent is recognised.
        val folder = File(root, folderName(uri.toString()))
        return try {
            val resolver = context.contentResolver
            val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { if (it.moveToFirst()) it.getString(0) else null }
            val extension = MimeTypeMap.getSingleton()
                .getExtensionFromMimeType(resolver.getType(uri) ?: type)
            val file = File(folder, safeName(name, extension))
            folder.mkdirs()
            folder.setLastModified(System.currentTimeMillis())
            val input = resolver.openInputStream(uri) ?: return null
            input.use { from -> file.outputStream().use { from.copyTo(it) } }
            file
        } catch (_: Exception) {
            null // gone, no permission, or a broken provider
        }
    }

    internal fun folderName(uri: String): String =
        MessageDigest.getInstance("SHA-256").digest(uri.toByteArray())
            .take(16).joinToString("") { "%02x".format(it) }

    /** The last part of [name], without anything that means a path. */
    internal fun safeName(name: String?, extension: String?): String {
        val last = name.orEmpty().split('/', '\\').last()
            .filterNot { it.isISOControl() }
            .trim().trimStart('.')
        if (last.isEmpty()) return if (extension.isNullOrEmpty()) "file" else "file.$extension"
        if (last.length <= 100) return last
        val end = last.substringAfterLast('.', "").take(10)
        return if (end.isEmpty()) last.take(100) else "${last.take(89)}.$end"
    }
}
