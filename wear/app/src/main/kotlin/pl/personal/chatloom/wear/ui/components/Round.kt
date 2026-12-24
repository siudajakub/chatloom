// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.components

import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.GraphicsLayerScope
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathOperation
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.wear.compose.foundation.LocalReduceMotion
import androidx.wear.compose.foundation.lazy.TransformingLazyColumnItemScope
import androidx.wear.compose.foundation.lazy.TransformingLazyColumnItemScrollProgress
import androidx.wear.compose.foundation.lazy.TransformingLazyColumnState
import androidx.wear.compose.material3.SurfaceTransformation
import androidx.wear.compose.material3.Text
import androidx.wear.compose.material3.lazy.TransformationSpec
import androidx.wear.compose.material3.lazy.rememberTransformationSpec
import androidx.wear.compose.material3.lazy.transformedHeight
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.sqrt
import kotlinx.coroutines.flow.drop

/** Room for the clock above a list, also in a large font, and as much below. */
@Composable
fun listPadding(extraTop: Dp = 0.dp): PaddingValues {
    val width = LocalConfiguration.current.screenWidthDp.dp
    val clock = with(LocalDensity.current) { 17.sp.toDp() }
    return PaddingValues(start = width * .052f, end = width * .052f, top = 5.dp + clock + extraTop, bottom = width * .12f)
}

/**
 * How rows follow the round edge: each shrinks to keep its words inside, but
 * never so far that they are hard to read; the edge may cut the rest. Other
 * than the library's own it needs no offscreen buffer, which would cost two
 * per row in every frame.
 */
@Composable
fun rememberRowSpec(): TransformationSpec {
    val base = rememberTransformationSpec()
    val still = LocalReduceMotion.current
    return remember(base, still) { if (still) base else RoundSpec(base) }
}

private class RoundSpec(private val base: TransformationSpec) : TransformationSpec by base {
    override fun getTransformedHeight(measuredHeight: Int, scrollProgress: TransformingLazyColumnItemScrollProgress): Int =
        if (scrollProgress.isUnspecified) measuredHeight
        else ceil(rowScale(scrollProgress.topOffsetFraction, scrollProgress.bottomOffsetFraction) * measuredHeight).toInt()

    override fun GraphicsLayerScope.applyContentTransformation(scrollProgress: TransformingLazyColumnItemScrollProgress) {
        if (scrollProgress.isUnspecified) return
        with(base) { applyContentTransformation(scrollProgress) }
        dim()
    }

    override fun GraphicsLayerScope.applyContainerTransformation(scrollProgress: TransformingLazyColumnItemScrollProgress) {
        if (scrollProgress.isUnspecified) return
        with(base) { applyContainerTransformation(scrollProgress) }
        dim()
        val scale = rowScale(scrollProgress.topOffsetFraction, scrollProgress.bottomOffsetFraction)
        scaleX = scale
        scaleY = scale
        translationY = -size.height * (1 - scale) / 2
    }

    /** A third of the library's fading: the row at the edge is the next one to read. */
    private fun GraphicsLayerScope.dim() {
        alpha = 1f - (1f - alpha) * .33f
        compositingStrategy = if (alpha < 1f) CompositingStrategy.ModulateAlpha else CompositingStrategy.Auto
    }
}

/** [top] and [bottom] as fractions of the screen; 1 while the row's words fit the circle. */
internal fun rowScale(top: Float, bottom: Float): Float {
    // What counts is the line farther from the middle; of a tall row, which scrolls, its near end.
    val reach = ((bottom - top) / 2).coerceIn(0f, .14f) * 1.5f
    val distance = maxOf(top + reach - .5f, .5f - (bottom - reach), 0f) * 2
    if (distance >= 1f) return SmallestRow
    return (sqrt(1 - distance * distance) / WidestLine).coerceIn(SmallestRow, 1f)
}

/** The words of a full row, as a part of the screen's width. */
private const val WidestLine = .79f
private const val SmallestRow = .8f

/** Rows above that grow must not push a list off its start, unless the reader has already moved it. [content]: what they depend on. */
@Composable
fun StayAtTop(list: TransformingLazyColumnState, content: Any?) {
    // Saved with the list: coming back to a list left in the middle must not send it to the top.
    var atTop by rememberSaveable { mutableStateOf(true) }
    LaunchedEffect(list) {
        // Before the first layout the list cannot tell where it is, so only a finished scroll counts.
        snapshotFlow { list.isScrollInProgress }.drop(1).collect { moving -> if (!moving) atTop = !list.canScrollBackward }
    }
    LaunchedEffect(content) { if (atTop) list.scrollToItem(0) }
}

/** Smaller than this a line is no longer read, so the edge cuts it until it is scrolled up. */
private const val SmallestLine = .75f

/** For a Material row, which takes a [SurfaceTransformation] for the rest. Remembered, so that an unchanged row is skipped. */
@Composable
fun TransformingLazyColumnItemScope.rowHeight(spec: TransformationSpec): Modifier =
    remember(this, spec) { Modifier.transformedHeight(this, spec) }

/** The same movement for a row that is not a Material surface. */
@Composable
fun TransformingLazyColumnItemScope.roundRow(spec: TransformationSpec): Modifier = remember(this, spec) {
    val transformation = SurfaceTransformation(spec)
    Modifier.transformedHeight(this, spec).graphicsLayer { with(transformation) { applyContainerTransformation() } }
}

/**
 * Running text on a round screen: each line that would lose letters at the
 * edge is drawn smaller, and grows as it moves towards the middle.
 */
@Composable
fun RoundText(text: String, modifier: Modifier = Modifier, style: TextStyle, color: Color, textAlign: TextAlign = TextAlign.Start) {
    var lines by remember { mutableStateOf<TextLayoutResult?>(null) }
    var top by remember { mutableFloatStateOf(Float.NaN) }
    val radius = with(LocalDensity.current) { LocalConfiguration.current.screenHeightDp.dp.toPx() } / 2
    Text(
        text,
        modifier.onGloballyPositioned { top = it.positionInRoot().y }.drawWithContent {
            val layout = lines
            if (layout == null || top.isNaN()) drawContent() else drawRound(layout, top, radius) { drawContent() }
        },
        style = style, color = color, textAlign = textAlign, onTextLayout = { lines = it },
    )
}

private fun DrawScope.drawRound(layout: TextLayoutResult, top: Float, radius: Float, draw: () -> Unit) {
    val middle = size.width / 2
    // Lines at full size are drawn together: [plain] is where the current run of them starts.
    var plain = Float.NaN
    fun flush(end: Float) {
        if (!plain.isNaN()) clipRect(-radius, plain, size.width + radius, end) { draw() }
        plain = Float.NaN
    }
    for (line in 0 until layout.lineCount) {
        val from = layout.getLineTop(line)
        val to = layout.getLineBottom(line)
        if (top + to < 0 || top + from > radius * 2) {
            flush(from)
            continue
        }
        val far = maxOf(abs(top + from - radius), abs(top + to - radius)).coerceAtMost(radius)
        val room = sqrt(radius * radius - far * far)
        val need = maxOf(middle - layout.getLineLeft(line), layout.getLineRight(line) - middle)
        if (need <= room) {
            if (plain.isNaN()) plain = from
            continue
        }
        flush(from)
        val shrunk = (room / need).coerceAtLeast(SmallestLine)
        withTransform({
            scale(shrunk, shrunk, Offset(middle, (from + to) / 2))
            clipRect(-radius, from, size.width + radius, to)
        }) { draw() }
    }
    flush(size.height)
}

/**
 * Darkens the ring behind a curved text at the top, [halfDegrees] to each
 * side, and fades out towards the middle and both ends. Drawn over the
 * content as plain strokes: a mask would need the whole list in a buffer.
 */
internal fun Modifier.ringScrim(halfDegrees: Float, solid: Dp, fade: Dp) = drawWithCache {
    val full = halfDegrees / 360
    val none = (halfDegrees + ScrimEnds) / 360
    // A sweep starts at three o'clock, which puts the top at three quarters.
    val brush = Brush.sweepGradient(
        .75f - none to Color.Transparent, .75f - full to Color.Black, .75f + full to Color.Black, .75f + none to Color.Transparent,
    )
    val strokes = List(ScrimSteps + 1) { Stroke(solid.toPx() + fade.toPx() * it / ScrimSteps) }
    onDrawBehind {
        strokes.forEachIndexed { index, stroke ->
            drawArc(
                brush, startAngle = 270 - halfDegrees - ScrimEnds, sweepAngle = 2 * (halfDegrees + ScrimEnds), useCenter = false,
                topLeft = Offset(stroke.width / 2, stroke.width / 2), size = Size(size.width - stroke.width, size.height - stroke.width),
                alpha = ScrimAlphas[index], style = stroke,
            )
        }
    }
}

private const val ScrimEnds = 7f
private const val ScrimSteps = 10

/**
 * Every wider stroke lies over the narrower ones. These are the strengths
 * that add up to a soft fall from black to nothing, without a visible ring.
 */
private val ScrimAlphas = FloatArray(ScrimSteps + 1).also { alphas ->
    fun cover(step: Int): Float {
        val left = 1f - step / (ScrimSteps + 1f)
        return left * left * (3 - 2 * left)
    }
    for (step in 0..ScrimSteps) alphas[step] = 1f - (1f - cover(step)) / (1f - cover(step + 1))
}

/** Fills the lower edge of the watch: round corners above, the glass itself below. [screen]: its diameter. */
fun Modifier.lowerEdge(fill: Color, screen: Dp): Modifier = drawWithCache {
    val radius = screen.toPx() / 2
    val edge = radius - 3.dp.toPx()
    val top = CornerRadius(22.dp.toPx())
    val middle = Offset(size.width / 2, size.height - radius)
    val shape = Path().apply { addRoundRect(RoundRect(0f, 0f, size.width, size.height, topLeftCornerRadius = top, topRightCornerRadius = top)) }
    val glass = Path().apply { addOval(Rect(middle, edge)) }
    val path = Path.combine(PathOperation.Intersect, shape, glass)
    onDrawBehind { drawPath(path, fill) }
}
