// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.components

import android.graphics.BitmapFactory
import android.icu.text.BreakIterator
import android.util.LruCache
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.wear.compose.material3.Text
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import pl.personal.chatloom.wear.data.WatchRepository
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.LocalPalette

/** Decoded pictures, so scrolling back does not decode again. Never written to disk here. */
class ImageStore(private val repository: WatchRepository) {
    private val cache = object : LruCache<String, ImageBitmap>(8 * 1024 * 1024) {
        override fun sizeOf(key: String, value: ImageBitmap) = value.width * value.height * 4
    }

    /** Part of the key of every picture on the screen, so a cleared store also empties them. */
    var generation by mutableIntStateOf(0)
        private set

    fun cached(ref: String, px: Int): ImageBitmap? = cache.get("$px:$ref")

    /** Pictures on their way; a screenshot waits for them. */
    internal var loading = 0
        private set

    suspend fun load(ref: String, px: Int): ImageBitmap? {
        cached(ref, px)?.let { return it }
        val before = generation
        loading++
        return try {
            val bytes = repository.image(ref, px) ?: return null
            withContext(Dispatchers.Default) { decode(bytes, px) }?.takeIf { generation == before }?.also { cache.put("$px:$ref", it) }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        } finally {
            loading--
        }
    }

    fun clear() {
        generation++
        cache.evictAll()
    }

    /** The system needs memory: pictures on the screen stay, the rest is decoded again when it is needed. */
    fun trim() = cache.evictAll()

    /** Never larger than it is shown: [px] is the longer side. */
    private fun decode(bytes: ByteArray, px: Int): ImageBitmap? {
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
        val longest = maxOf(options.outWidth, options.outHeight)
        var sample = 1
        while (longest / (sample * 2) >= px) sample *= 2
        options.inJustDecodeBounds = false
        options.inSampleSize = sample
        if (longest > px) {
            // The halving above is cheap but coarse; the densities do the rest of the way.
            options.inScaled = true
            options.inDensity = longest
            options.inTargetDensity = px * sample
        }
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)?.also { it.prepareToDraw() }?.asImageBitmap()
    }
}

val LocalImages = staticCompositionLocalOf<ImageStore> { error("No ImageStore") }

sealed interface Picture {
    data object Loading : Picture
    data object Failed : Picture
    data class Ready(val bitmap: ImageBitmap) : Picture
}

@Composable
fun rememberPicture(ref: String?, px: Int): Pair<Picture, () -> Unit> {
    val images = LocalImages.current
    val generation = images.generation
    var attempt by remember(ref, px, generation) { mutableIntStateOf(0) }
    var state by remember(ref, px, generation) {
        mutableStateOf(ref?.let { images.cached(it, px) }?.let(Picture::Ready) ?: if (ref == null) Picture.Failed else Picture.Loading)
    }
    LaunchedEffect(ref, px, generation, attempt) {
        if (ref == null || state is Picture.Ready) return@LaunchedEffect
        state = Picture.Loading
        state = images.load(ref, px)?.let(Picture::Ready) ?: Picture.Failed
    }
    return state to { attempt++ }
}

/** First and last word, as `NotionInitialAvatar.initials`. */
internal fun initials(name: String): String {
    val words = name.trim().split(Regex("\\s+")).filter(String::isNotEmpty)
    if (words.isEmpty()) return "?"
    fun first(word: String): String {
        val end = BreakIterator.getCharacterInstance().run { setText(word); first(); next() }
        return if (end > 0) word.substring(0, end) else word.take(1)
    }
    return if (words.size == 1) first(words[0]) else first(words.first()) + first(words.last())
}

/** Photo or initials, with the network mark at the corner. Decorative: the row says the name. */
@Composable
fun Avatar(name: String, ref: String?, networks: List<String>, size: Dp, modifier: Modifier = Modifier) {
    val px = with(LocalDensity.current) { size.roundToPx() }
    val (picture) = rememberPicture(ref, px)
    val colors = LocalPalette.current.avatar(name)
    Box(modifier.size(size).clearAndSetSemantics { }) {
        Box(Modifier.fillMaxSize().clip(CircleShape).background(colors.background), contentAlignment = Alignment.Center) {
            when (picture) {
                is Picture.Ready -> Image(picture.bitmap, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
                else -> Text(
                    initials(name),
                    color = colors.foreground,
                    maxLines = 1,
                    // The circle does not grow with the font setting, so the letters must not either.
                    style = with(LocalDensity.current) { TextStyle(fontSize = (size / 2.5f).toSp(), fontWeight = FontWeight.SemiBold) },
                )
            }
        }
        // A merged person shows both networks; more than two would only be noise.
        networks.filter { networkName(it) != null }.take(2).forEachIndexed { index, network ->
            NetworkBadge(network, Modifier.align(Alignment.BottomEnd).offset(x = 4.dp - 11.dp * index, y = 3.dp))
        }
    }
}

@Composable
private fun NetworkBadge(network: String, modifier: Modifier = Modifier) {
    Box(
        modifier.size(17.dp).clip(CircleShape).background(Ink.Background).padding(1.5.dp).clip(CircleShape).background(Ink.Border),
        contentAlignment = Alignment.Center,
    ) { NetworkGlyph(network, 9.dp) }
}
