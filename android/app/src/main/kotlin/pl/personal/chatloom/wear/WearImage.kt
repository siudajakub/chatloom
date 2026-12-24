// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.os.Build
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import kotlin.math.max
import kotlin.math.roundToInt

/** Makes a picture small enough for one message to the watch. */
internal object WearImage {
    /** Null when it is not an image Android can decode, or will not fit at any useful quality. */
    fun shrink(bytes: ByteArray, maxPx: Int, maxBytes: Int): ByteArray? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        val rotation = rotation(bytes)
        val asIs = bounds.outMimeType == "image/jpeg" || bounds.outMimeType == "image/png"
        if (asIs && rotation == 0 && bytes.size <= maxBytes && max(bounds.outWidth, bounds.outHeight) <= maxPx) return bytes

        val options = BitmapFactory.Options().apply { inSampleSize = sampleSize(bounds.outWidth, bounds.outHeight, maxPx) }
        var bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options) ?: return null
        var side = maxPx
        while (true) {
            bitmap = scaled(bitmap, side, if (side == maxPx) rotation else 0)
            for (quality in QUALITIES) encode(bitmap, quality).takeIf { it.size <= maxBytes }?.let { return it }
            side = side * 3 / 4
            if (side < MIN_PX) return null
        }
    }

    /** The largest power of two that still leaves at least [maxPx] on the longer side. */
    fun sampleSize(width: Int, height: Int, maxPx: Int): Int {
        var sample = 1
        while (max(width, height) / (sample * 2) >= maxPx) sample *= 2
        return sample
    }

    private fun scaled(bitmap: Bitmap, side: Int, rotation: Int): Bitmap {
        val scale = minOf(1f, side.toFloat() / max(bitmap.width, bitmap.height))
        if (scale == 1f && rotation == 0) return bitmap
        val sized = Bitmap.createScaledBitmap(
            bitmap,
            (bitmap.width * scale).roundToInt().coerceAtLeast(1),
            (bitmap.height * scale).roundToInt().coerceAtLeast(1),
            true,
        )
        if (rotation == 0) return sized
        return Bitmap.createBitmap(sized, 0, 0, sized.width, sized.height, Matrix().apply { postRotate(rotation.toFloat()) }, true)
    }

    private fun encode(bitmap: Bitmap, quality: Int): ByteArray {
        // JPEG would turn the transparent parts of a sticker black.
        @Suppress("DEPRECATION")
        val format = when {
            !bitmap.hasAlpha() -> Bitmap.CompressFormat.JPEG
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R -> Bitmap.CompressFormat.WEBP_LOSSY
            else -> Bitmap.CompressFormat.WEBP
        }
        return ByteArrayOutputStream().also { bitmap.compress(format, quality, it) }.toByteArray()
    }

    private fun rotation(bytes: ByteArray): Int = try {
        when (ExifInterface(ByteArrayInputStream(bytes)).getAttributeInt(ExifInterface.TAG_ORIENTATION, 1)) {
            ExifInterface.ORIENTATION_ROTATE_90 -> 90
            ExifInterface.ORIENTATION_ROTATE_180 -> 180
            ExifInterface.ORIENTATION_ROTATE_270 -> 270
            else -> 0
        }
    } catch (_: IOException) {
        0
    }

    private val QUALITIES = intArrayOf(82, 70, 55, 40)
    private const val MIN_PX = 48
}
