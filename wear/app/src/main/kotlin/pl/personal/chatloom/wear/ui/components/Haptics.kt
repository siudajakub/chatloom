// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.components

import androidx.compose.ui.hapticfeedback.HapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType

// The oldest light effects: the newer segment ticks do nothing before Wear OS 5.
private val StepTick = HapticFeedbackType.TextHandleMove
private val BackTick = HapticFeedbackType.GestureEnd

/** One step of something the finger or the bezel turns: volume, speed, a reaction. */
fun HapticFeedback.step() = performHapticFeedback(StepTick)

/** A screen was swiped away. */
fun HapticFeedback.back() = performHapticFeedback(BackTick)

/**
 * The watch vibrates for what the user must not miss (sent, failed) and ticks
 * lightly for a swipe back and a step. What the library adds for its own
 * controls stays silent, and scrolling has the ticks of the system.
 */
class SparingHaptics(private val inner: HapticFeedback) : HapticFeedback {
    override fun performHapticFeedback(hapticFeedbackType: HapticFeedbackType) {
        if (hapticFeedbackType in Allowed) inner.performHapticFeedback(hapticFeedbackType)
    }

    private companion object {
        val Allowed = setOf(HapticFeedbackType.Confirm, HapticFeedbackType.Reject, StepTick, BackTick)
    }
}
