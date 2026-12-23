// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.surface

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.view.View
import android.widget.FrameLayout
import androidx.wear.protolayout.DeviceParametersBuilders
import androidx.wear.protolayout.LayoutElementBuilders.Layout
import androidx.wear.protolayout.ProtoLayoutScope
import androidx.wear.protolayout.material3.materialScopeWithResources
import androidx.wear.tiles.renderer.TileRenderer
import androidx.wear.watchface.complications.data.ComplicationType
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.TimeUnit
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
            Chat("c", "Ola", unread = 1, ephemeral = true),
        ),
    )

    @Test
    @Config(qualifiers = "w198dp-h198dp-small-notlong-round-watch-320dpi")
    fun small() = check("small", 198, 2)

    @Test
    @Config(qualifiers = "w225dp-h225dp-small-notlong-round-watch-320dpi")
    fun large() = check("large", 225, 3)

    private fun check(name: String, dp: Int, rows: Int) {
        assertEquals(rows, descriptions(render("$name-chats", dp, chats)).count { "Anna" in it || "Marek" in it || "Ola" in it })
        assertNotNull(render("$name-hidden", dp, SurfaceState.Hidden(3)))
        val count = render("$name-count", dp, SurfaceState.CountOnly(3))
        assertTrue(descriptions(count).none { "Anna" in it })
        assertNotNull(render("$name-empty", dp, SurfaceState.Empty))
    }

    private fun render(name: String, dp: Int, state: SurfaceState): View {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val device = DeviceParametersBuilders.DeviceParameters.Builder()
            .setScreenWidthDp(dp).setScreenHeightDp(dp).setScreenDensity(2f)
            .setScreenShape(DeviceParametersBuilders.SCREEN_SHAPE_ROUND)
            .setDevicePlatform(DeviceParametersBuilders.DEVICE_PLATFORM_WEAR_OS)
            .setRendererSchemaVersion(
                androidx.wear.protolayout.expression.VersionBuilders.VersionInfo.Builder().setMajor(1).setMinor(500).build(),
            ).build()
        val scope = ProtoLayoutScope()
        val avatar = ByteArrayOutputStream().also {
            Bitmap.createBitmap(72, 72, Bitmap.Config.ARGB_8888).apply { eraseColor(Color.MAGENTA) }
                .compress(Bitmap.CompressFormat.PNG, 100, it)
        }.toByteArray()
        val element = materialScopeWithResources(activity, scope, device, allowDynamicTheme = false) {
            layout(state, mapOf("a" to avatar), "token")
        }
        val parent = FrameLayout(activity).apply { setBackgroundColor(Color.BLACK) }
        activity.setContentView(parent)
        val inflated = TileRenderer(activity, Runnable::run) { }
            .inflateAsync(Layout.fromLayoutElement(element), scope.collectResources(), parent)
        repeat(20) { if (!inflated.isDone) { ShadowLooper.idleMainLooper(); Thread.sleep(20) } }
        assertNotNull(inflated.get(1, TimeUnit.SECONDS))
        ShadowLooper.idleMainLooper()
        val px = dp * 2
        val exact = View.MeasureSpec.makeMeasureSpec(px, View.MeasureSpec.EXACTLY)
        parent.measure(exact, exact)
        parent.layout(0, 0, px, px)
        val picture = Bitmap.createBitmap(px, px, Bitmap.Config.ARGB_8888)
        parent.draw(Canvas(picture))
        File("build/surfaces").apply { mkdirs() }.resolve("$name.png").outputStream().use {
            assertTrue(picture.compress(Bitmap.CompressFormat.PNG, 100, it))
        }
        return parent
    }

    private fun descriptions(view: View): List<String> =
        listOfNotNull(view.createAccessibilityNodeInfo()?.contentDescription?.toString()) +
            ((view as? android.view.ViewGroup)?.let { group -> (0 until group.childCount).flatMap { descriptions(group.getChildAt(it)) } }.orEmpty())

    @Test
    fun theComplicationOffersShortTextOnly() {
        val service = Robolectric.setupService(UnreadComplicationService::class.java)
        val data = service.getPreviewData(ComplicationType.SHORT_TEXT)!!
        val token = shadowOf(data.tapAction!!).savedIntent.getStringExtra(Surfaces.EXTRA_LAUNCH_TOKEN)
        assertEquals(WatchGraph.launchToken(service), token)
        assertNull(service.getPreviewData(ComplicationType.RANGED_VALUE))
    }
}
