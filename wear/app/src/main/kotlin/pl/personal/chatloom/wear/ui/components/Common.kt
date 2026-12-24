// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.components

import android.app.Activity
import android.app.RemoteInput
import android.content.ActivityNotFoundException
import android.content.Intent
import android.speech.RecognizerIntent
import android.view.inputmethod.EditorInfo
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.repeatable
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.wear.compose.foundation.LocalReduceMotion
import androidx.wear.compose.material3.Button
import androidx.wear.compose.material3.ButtonDefaults
import androidx.wear.compose.material3.CircularProgressIndicator
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.SurfaceTransformation
import androidx.wear.compose.material3.Text
import androidx.wear.input.RemoteInputIntentHelper
import androidx.wear.input.wearableExtender
import kotlinx.coroutines.delay
import pl.personal.chatloom.wear.ui.AppViewModel
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.LocalPalette
import pl.personal.chatloom.wear.ui.theme.Radius
import pl.personal.chatloom.wear.ui.theme.Type

/** A full-width action: icon, words, optional second line. Grows with the font. [tinted]: set apart from its plain neighbours. */
@Composable
fun ActionButton(
    label: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    icon: ImageVector? = null,
    secondary: String? = null,
    filled: Boolean = false,
    danger: Boolean = false,
    enabled: Boolean = true,
    centered: Boolean = false,
    tinted: Boolean = false,
    transformation: SurfaceTransformation? = null,
) {
    val foreground = when {
        danger -> Ink.Danger
        else -> Ink.Text
    }
    Button(
        onClick = onClick,
        modifier = modifier.fillMaxWidth(),
        enabled = enabled,
        shape = Radius.Row,
        colors = if (filled) {
            ButtonDefaults.buttonColors()
        } else {
            ButtonDefaults.buttonColors(
                containerColor = if (tinted) LocalPalette.current.accentTint else Ink.Surface, contentColor = foreground, iconColor = if (danger) Ink.Danger else Ink.TextSecondary,
                secondaryContentColor = Ink.TextSecondary,
                disabledContainerColor = Ink.Surface, disabledContentColor = Ink.TextTertiary,
                disabledIconColor = Ink.TextTertiary, disabledSecondaryContentColor = Ink.TextTertiary,
            )
        },
        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 8.dp),
        transformation = transformation,
        secondaryLabel = secondary?.let { { Text(it, style = Type.Meta, maxLines = 2, overflow = TextOverflow.Ellipsis) } },
        icon = icon?.let { { Icon(it, null, Modifier.size(22.dp)) } },
        label = {
            Text(
                label, if (centered) Modifier.fillMaxWidth() else Modifier, style = Type.Label, maxLines = 3, overflow = TextOverflow.Ellipsis,
                textAlign = if (centered) TextAlign.Center else TextAlign.Start,
            )
        },
    )
}

@Composable
fun ScreenTitle(text: String, modifier: Modifier = Modifier) {
    Text(
        text,
        modifier.fillMaxWidth().padding(horizontal = 20.dp).semantics { heading() },
        style = Type.Title,
        color = Ink.Text,
        textAlign = TextAlign.Center,
        maxLines = 2,
        overflow = TextOverflow.Ellipsis,
    )
}

/** Opens the watch's own keyboard or dictation and hands back what was entered. */
@Composable
fun rememberTextInput(label: String, onText: (String) -> Unit): () -> Unit = rememberInput(
    "No keyboard on this watch",
    intent = {
        val input = RemoteInput.Builder(InputKey).setLabel(label).wearableExtender {
            setEmojisAllowed(true)
            // "Done", not "Send": the text is shown once more before it goes out.
            setInputActionType(EditorInfo.IME_ACTION_DONE)
        }.build()
        RemoteInputIntentHelper.createActionRemoteInputIntent().also {
            RemoteInputIntentHelper.putRemoteInputsExtra(it, listOf(input))
            RemoteInputIntentHelper.putTitleExtra(it, label)
        }
    },
    read = { RemoteInput.getResultsFromIntent(it)?.getCharSequence(InputKey)?.toString() },
    onText,
)

/** Dictation alone, without any keyboard in between. */
@Composable
fun rememberDictation(label: String, onText: (String) -> Unit): () -> Unit = rememberInput(
    "No dictation on this watch",
    intent = {
        Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
            .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            .putExtra(RecognizerIntent.EXTRA_PROMPT, label)
    },
    read = { it.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)?.firstOrNull() },
    onText,
)

@Composable
private fun rememberInput(missing: String, intent: () -> Intent, read: (Intent) -> String?, onText: (String) -> Unit): () -> Unit {
    val app = LocalApp.current
    val deliver by rememberUpdatedState(onText)
    val launcher = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (result.resultCode != Activity.RESULT_OK) return@rememberLauncherForActivityResult
        val text = result.data?.let(read)?.trim()
        if (!text.isNullOrEmpty()) deliver(text)
    }
    return remember(launcher, app) {
        {
            try {
                launcher.launch(intent())
            } catch (_: ActivityNotFoundException) {
                app.say(missing, error = true)
            }
        }
    }
}

const val InputKey = "chatloom_text"

/** One short line over the bottom edge. Errors also vibrate. */
@Composable
fun NoticeOverlay(app: AppViewModel, modifier: Modifier = Modifier) {
    val notice = app.notice ?: return
    val haptics = LocalHapticFeedback.current
    LaunchedEffect(notice.id) {
        if (notice.error) haptics.performHapticFeedback(HapticFeedbackType.Reject)
        delay(if (notice.error) 4_500 else 2_500)
        app.clearNotice(notice)
    }
    Row(
        modifier.padding(bottom = 22.dp, start = 22.dp, end = 22.dp)
            .clip(Radius.Card).background(Ink.Border).background(if (notice.error) Ink.Danger.copy(alpha = .18f) else Color.Transparent)
            .padding(horizontal = 14.dp, vertical = 9.dp)
            .semantics { liveRegion = LiveRegionMode.Assertive },
    ) {
        Text(notice.text, style = Type.Preview, color = Ink.Text, textAlign = TextAlign.Center, maxLines = 4, overflow = TextOverflow.Ellipsis)
    }
}

const val WakingPhone = "Waking up your phone…"
private const val SlowAfterMs = 5_000L

/** True once something has been [waiting] for longer than an awake phone needs. */
@Composable
fun rememberSlow(waiting: Boolean): Boolean = rememberWaited(waiting, SlowAfterMs)

/** True once [waiting] has lasted for [ms]. What comes sooner than that never flashes a placeholder. */
@Composable
fun rememberWaited(waiting: Boolean, ms: Long): Boolean {
    var passed by remember(waiting) { mutableStateOf(false) }
    LaunchedEffect(waiting) {
        if (waiting) {
            delay(ms)
            passed = true
        }
    }
    return waiting && passed
}

/** Stored content is on the screen well before this; only a wait for the phone gets a skeleton. */
const val SkeletonAfterMs = 300L

/** Takes the place of the skeleton: a long wait needs words, and nothing that moves. */
@Composable
fun WakingText(modifier: Modifier = Modifier) {
    Column(modifier.padding(horizontal = 16.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(3.dp)) {
        // Two short lines sit clear of the round edge in every place this is shown.
        val room = LocalConfiguration.current.screenWidthDp.dp * .64f
        Text(WakingPhone, Modifier.widthIn(max = room).semantics { liveRegion = LiveRegionMode.Polite }, style = Type.Label, color = Ink.Text, textAlign = TextAlign.Center)
        Text("This can take a minute", style = Type.Meta, color = Ink.TextSecondary, textAlign = TextAlign.Center)
    }
}

/** Turns only while somebody can see it; an endless animation under the dimmed clock would draw all day. */
@Composable
fun Spinner(modifier: Modifier = Modifier, stroke: Dp = 2.dp) {
    if (LocalAmbient.current) Box(modifier) else CircularProgressIndicator(modifier, strokeWidth = stroke)
}

/** Rows in the shape of the list to come. Breathes for a while, then rests; still under reduced motion. */
@Composable
fun SkeletonRow(modifier: Modifier = Modifier) {
    val alpha = remember { Animatable(1f) }
    val still = LocalReduceMotion.current || LocalAmbient.current
    LaunchedEffect(still) {
        if (!still) alpha.animateTo(.45f, repeatable(4, tween(900, easing = LinearEasing), RepeatMode.Reverse))
        alpha.snapTo(1f)
    }
    Row(
        modifier.fillMaxWidth().heightIn(min = 58.dp).graphicsLayer {
            compositingStrategy = CompositingStrategy.ModulateAlpha
            this.alpha = alpha.value
        }.clip(Radius.Row).background(Ink.Surface).padding(horizontal = 10.dp, vertical = 9.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(Modifier.size(38.dp).clip(Radius.Pill).background(Ink.Border))
        Spacer(Modifier.width(12.dp))
        Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
            Box(Modifier.size(72.dp, 10.dp).clip(Radius.Pill).background(Ink.Border))
            Box(Modifier.size(96.dp, 8.dp).clip(Radius.Pill).background(Ink.Selected))
        }
    }
}

/** Count of unread messages, or a plain dot for a chat marked by hand. */
@Composable
fun UnreadMark(count: Int, muted: Boolean, modifier: Modifier = Modifier) {
    val fill = if (muted) Ink.TextTertiary else LocalPalette.current.accentFill
    if (count <= 0) {
        Box(modifier.size(10.dp).clip(Radius.Pill).background(fill))
        return
    }
    Box(modifier.heightIn(min = 18.dp).widthIn(min = 18.dp).clip(Radius.Pill).background(fill).padding(horizontal = 5.dp), Alignment.Center) {
        Text(if (count > 99) "99+" else "$count", style = Type.Micro, color = if (muted) Ink.Background else Color.White, maxLines = 1)
    }
}
