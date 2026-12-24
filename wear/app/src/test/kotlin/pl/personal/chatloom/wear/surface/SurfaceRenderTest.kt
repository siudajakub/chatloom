// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.surface

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.os.Handler
import android.os.Looper
import android.view.PixelCopy
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.TextView
import androidx.wear.protolayout.DeviceParametersBuilders
import androidx.wear.protolayout.LayoutElementBuilders.Layout
import androidx.wear.protolayout.ProtoLayoutScope
import androidx.wear.protolayout.material3.materialScopeWithResources
import androidx.wear.tiles.renderer.TileRenderer
import androidx.wear.watchface.complications.data.ComplicationType
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.TimeUnit
import kotlin.math.abs
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.data.WatchGraph

/** Lays the tile out with the system's own renderer; the pictures are for looking at (build/surfaces). */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [34], application = android.app.Application::class)
class SurfaceRenderTest {
    private val chats = SurfaceState.Chats(
        5,
        listOf(
            Chat("a", "Anna Nowak", unread = 2, preview = "See you at 6 by the station"),
            Chat("b", "Design team", preview = "New build is up", previewSender = "Marek", group = true),
        ),
    )

    @Test
    @Config(qualifiers = "w198dp-h198dp-small-notlong-round-watch-320dpi")
    fun small() = check("small", 198)

    @Test
    @Config(qualifiers = "w225dp-h225dp-small-notlong-round-watch-320dpi")
    fun large() = check("large", 225)

    private fun check(name: String, dp: Int) {
        val tile = render("$name-chats", dp, chats)
        assertEquals(2, descriptions(tile.view).count { "Anna" in it || "Marek" in it })
        tile.assertWhole("Anna Nowak")
        tile.assertWhole("Design team")
        tile.assertRoundAvatar()
        render(
            "$name-long", dp,
            SurfaceState.Chats(
                104,
                listOf(
                    Chat("a", "Aleksandra Kowalska-Nowak", unread = 104, preview = "The table is booked for eight"),
                    Chat("c", "Ola", unread = 3),
                ),
            ),
        ).run { listOf("99+", "Ola", "3 new messages").forEach { assertWhole(it) } }

        render("$name-hidden", dp, SurfaceState.Hidden(3)).assertWhole("Open")
        val count = render("$name-count", dp, SurfaceState.CountOnly(3))
        assertTrue(descriptions(count.view).none { "Anna" in it })
        // A renderer from before the font scale was reported.
        render("$name-empty", dp, SurfaceState.Empty, fontScale = null).assertWhole("Open")
    }

    private class Rendered(val view: View, val picture: Bitmap) {
        private fun <T : View> all(type: Class<T>, from: View = view): List<T> =
            listOfNotNull(from.takeIf(type::isInstance)?.let(type::cast)) +
                ((from as? ViewGroup)?.let { group -> (0 until group.childCount).flatMap { all(type, group.getChildAt(it)) } }.orEmpty())

        /** On the picture at a size that can be read, on one line and with nothing cut off. */
        fun assertWhole(text: String) {
            val found = all(TextView::class.java).firstOrNull { it.text.toString() == text }
            assertNotNull("$text is missing", found)
            val layout = found!!.layout
            assertEquals(text, 1, layout.lineCount)
            assertEquals(text, 0, layout.getEllipsisCount(0))
            assertTrue("$text is ${found.textSize} px", found.textSize in 16f..60f)
            assertTrue("$text needs ${layout.height} of ${found.height} px", found.height >= layout.height)
            val visible = Rect()
            assertTrue(text, found.getGlobalVisibleRect(visible))
            assertEquals(text, found.height, visible.height())
        }

        fun assertRoundAvatar() {
            val image = all(ImageView::class.java).maxBy { it.width }
            val at = IntArray(2).also(image::getLocationInWindow)
            assertEquals(image.width, image.height)
            assertColor(FACE, picture.getPixel(at[0] + image.width / 2, at[1] + image.height * 2 / 5))
            val row = TILE_COLORS.surfaceContainer.staticArgb
            for (x in listOf(3, image.width - 4)) for (y in listOf(3, image.height - 4)) {
                assertColor(row, picture.getPixel(at[0] + x, at[1] + y))
            }
        }

        private fun assertColor(expected: Int, actual: Int) {
            val apart = listOf(16, 8, 0).maxOf { abs((expected shr it and 0xFF) - (actual shr it and 0xFF)) }
            assertTrue("%08x is not %08x".format(actual, expected), apart <= 6)
        }
    }

    private fun render(name: String, dp: Int, state: SurfaceState, fontScale: Float? = 1f): Rendered {
        val controller = Robolectric.buildActivity(Activity::class.java)
        controller.get().setTheme(android.R.style.Theme_Black_NoTitleBar_Fullscreen)
        val activity = controller.setup().get()
        val device = DeviceParametersBuilders.DeviceParameters.Builder()
            .setScreenWidthDp(dp).setScreenHeightDp(dp).setScreenDensity(2f)
            .setScreenShape(DeviceParametersBuilders.SCREEN_SHAPE_ROUND)
            .setDevicePlatform(DeviceParametersBuilders.DEVICE_PLATFORM_WEAR_OS)
            .setRendererSchemaVersion(
                androidx.wear.protolayout.expression.VersionBuilders.VersionInfo.Builder().setMajor(1).setMinor(500).build(),
            ).apply { if (fontScale != null) setFontScale(fontScale) }.build()
        val scope = ProtoLayoutScope()
        val element = materialScopeWithResources(
            activity, scope, device, allowDynamicTheme = false, defaultColorScheme = TILE_COLORS,
        ) {
            layout(state, mapOf("a" to avatar()), "token")
        }
        val px = dp * 2
        val parent = FrameLayout(activity).apply { setBackgroundColor(Color.BLACK) }
        activity.setContentView(parent, ViewGroup.LayoutParams(px, px))
        val inflated = TileRenderer(activity, Runnable::run) { }
            .inflateAsync(Layout.fromLayoutElement(element), scope.collectResources(), parent)
        repeat(20) { if (!inflated.isDone) { ShadowLooper.idleMainLooper(); Thread.sleep(20) } }
        assertNotNull(inflated.get(1, TimeUnit.SECONDS))
        ShadowLooper.idleMainLooper()
        assertEquals(px, parent.width)
        assertEquals(px, parent.height)

        // Not parent.draw(Canvas): a software canvas leaves out the outline
        // clipping that makes avatars and rows round.
        val at = IntArray(2).also(parent::getLocationInWindow)
        val picture = Bitmap.createBitmap(px, px, Bitmap.Config.ARGB_8888)
        PixelCopy.request(
            activity.window, Rect(at[0], at[1], at[0] + px, at[1] + px), picture,
            { assertEquals(PixelCopy.SUCCESS, it) }, Handler(Looper.getMainLooper()),
        )
        ShadowLooper.idleMainLooper()
        File("build/surfaces").apply { mkdirs() }.resolve("$name.png").outputStream().use {
            assertTrue(picture.compress(Bitmap.CompressFormat.PNG, 100, it))
        }
        return Rendered(parent, picture)
    }

    /** A head and shoulders; square, as the service hands them over. */
    private fun avatar(): ByteArray {
        val picture = Bitmap.createBitmap(88, 88, Bitmap.Config.ARGB_8888)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        Canvas(picture).run {
            drawColor(0xFF9DB2A6.toInt())
            drawCircle(44f, 94f, 36f, paint.apply { color = 0xFF3D4F5C.toInt() })
            drawCircle(44f, 38f, 18f, paint.apply { color = FACE })
        }
        return ByteArrayOutputStream().also { picture.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
    }

    private fun descriptions(view: View): List<String> =
        listOfNotNull(view.createAccessibilityNodeInfo()?.contentDescription?.toString()) +
            ((view as? ViewGroup)?.let { group -> (0 until group.childCount).flatMap { descriptions(group.getChildAt(it)) } }.orEmpty())

    @Test
    fun theComplicationOffersShortTextOnly() {
        val service = Robolectric.setupService(UnreadComplicationService::class.java)
        val data = service.getPreviewData(ComplicationType.SHORT_TEXT)!!
        val token = shadowOf(data.tapAction!!).savedIntent.getStringExtra(Surfaces.EXTRA_LAUNCH_TOKEN)
        assertEquals(WatchGraph.launchToken(service), token)
        assertNull(service.getPreviewData(ComplicationType.RANGED_VALUE))
    }

    private companion object { const val FACE = 0xFFE8C39E.toInt() }
}
