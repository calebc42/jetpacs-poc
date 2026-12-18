// SPDX-License-Identifier: GPL-3.0-or-later
// `material3.chronometer`: a running timer the Companion ticks itself, so a
// clock on screen counts every second with no traffic from Emacs.  Elapsed
// time since base_ms (with optional "Ready · Ns" lead-in when base_ms is in
// the future), time left until base_ms when counting down (held at zero past
// the end), or a frozen paused_ms span while paused.  Optional ring +
// duration_ms renders a centered Material 3 circular dial around tabular
// digits.  Formatting and progress math are pure and JVM-tested.
package com.calebc42.jetpacs.material3

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.calebc42.ebp.renderer.model.vocabulary.NodeProperties
import kotlinx.coroutines.delay
import kotlinx.serialization.json.JsonObject

/** H:MM:SS from an hour on, else M:SS; negative spans read as zero. */
fun formatChronometer(spanMs: Long): String {
    val total = (spanMs.coerceAtLeast(0L)) / 1000L
    val hours = total / 3600L
    val minutes = (total % 3600L) / 60L
    val seconds = total % 60L
    return if (hours > 0) "%d:%02d:%02d".format(hours, minutes, seconds)
    else "%d:%02d".format(minutes, seconds)
}

/** The span a chronometer shows at NOW: elapsed, or remaining when counting down. */
fun chronometerSpan(baseMs: Long, countDown: Boolean, nowMs: Long): Long =
    if (countDown) baseMs - nowMs else nowMs - baseMs

/** Display string including count-up prep lead-in ("Ready · 5s") when baseMs > nowMs. */
fun formatChronometerDisplay(spanMs: Long, countDown: Boolean): String {
    if (!countDown && spanMs < 0L) {
        val prepSecs = ((-spanMs + 999L) / 1000L).coerceAtLeast(1L)
        return "Ready · ${prepSecs}s"
    }
    return formatChronometer(spanMs)
}

/** Normalized [0f..1f] dial progress for countdown drain or count-up target fill. */
fun chronometerProgress(spanMs: Long, durationMs: Long, countDown: Boolean): Float {
    if (durationMs <= 0L) return 0f
    return if (countDown) {
        (spanMs.coerceAtLeast(0L).toDouble() / durationMs.toDouble()).toFloat().coerceIn(0f, 1f)
    } else {
        if (spanMs < 0L) 0f
        else (spanMs.toDouble() / durationMs.toDouble()).toFloat().coerceIn(0f, 1f)
    }
}

@Composable
internal fun RenderChronometer(node: JsonObject, m: Modifier) {
    val p = NodeProperties(node, Material3ChronometerMembers)
    // Epoch milliseconds: a manifest `number`, exact in a Double.
    val base = p[Material3ChronometerMembers.BaseMs]?.toLong() ?: return
    val countDown = p.getOr(Material3ChronometerMembers.CountDown, false)
    val pausedMs = p[Material3ChronometerMembers.PausedMs]?.toLong()
    val durationMs = p[Material3ChronometerMembers.DurationMs]?.toLong()
    val ring = p.getOr(Material3ChronometerMembers.Ring, false)
    val subLabel = p[Material3ChronometerMembers.Label]?.takeIf { it.isNotEmpty() }
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    if (pausedMs == null) {
        LaunchedEffect(base, countDown) {
            while (true) {
                now = System.currentTimeMillis()
                // Wake on the next whole second of the span so digits change together.
                val phase = Math.floorMod(chronometerSpan(base, countDown, now), 1000L)
                delay(if (countDown) phase.coerceAtLeast(1L) else (1000L - phase).coerceAtLeast(1L))
            }
        }
    }
    val rawSpan = pausedMs ?: chronometerSpan(base, countDown, now)
    val inPrep = pausedMs == null && !countDown && rawSpan < 0L
    val text = formatChronometerDisplay(rawSpan, countDown)
    val styleWire = p[Material3ChronometerMembers.Style]?.wire ?: "body"
    val baseStyle = when {
        styleWire == "display" && inPrep ->
            MaterialTheme.typography.displaySmall.copy(fontWeight = FontWeight.SemiBold)
        styleWire == "display" ->
            MaterialTheme.typography.displayLarge.copy(fontWeight = FontWeight.SemiBold)
        else -> textStyleForName(styleWire)
    }
    val style = baseStyle.copy(fontFeatureSettings = "tnum")
    val explicitColor = resolveColor(p[Material3ChronometerMembers.Color])
    val resolvedColor = when {
        inPrep && explicitColor == null -> MaterialTheme.colorScheme.tertiary
        explicitColor != null -> explicitColor
        else -> Color.Unspecified
    }
    val spoken = p[Material3ChronometerMembers.ContentDescription]?.takeIf { it.isNotEmpty() }
    val semMod = if (spoken != null) {
        m.semantics { contentDescription = "$spoken $text" }
    } else {
        m
    }
    if (ring) {
        val effectiveDuration = (durationMs ?: 60_000L).coerceAtLeast(1_000L)
        val progress = if (inPrep) {
            1f
        } else {
            chronometerProgress(rawSpan, effectiveDuration, countDown)
        }
        val arcColor = when {
            inPrep -> MaterialTheme.colorScheme.tertiary
            explicitColor != null -> explicitColor
            pausedMs != null -> MaterialTheme.colorScheme.outline
            else -> MaterialTheme.colorScheme.primary
        }
        Box(
            contentAlignment = Alignment.Center,
            modifier = semMod.fillMaxWidth().padding(vertical = 8.dp),
        ) {
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier.size(228.dp),
            ) {
                CircularProgressIndicator(
                    progress = { progress },
                    modifier = Modifier.size(228.dp),
                    color = arcColor,
                    trackColor = MaterialTheme.colorScheme.surfaceVariant,
                    strokeWidth = 10.dp,
                    strokeCap = StrokeCap.Round,
                )
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                    modifier = Modifier.padding(horizontal = 20.dp),
                ) {
                    Text(
                        text = text,
                        style = style,
                        color = resolvedColor,
                        textAlign = TextAlign.Center,
                    )
                    if (subLabel != null) {
                        Text(
                            text = subLabel,
                            style = MaterialTheme.typography.labelLarge,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            textAlign = TextAlign.Center,
                            maxLines = 2,
                        )
                    }
                }
            }
        }
    } else if (subLabel != null) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(2.dp),
            modifier = semMod,
        ) {
            Text(text = text, style = style, color = resolvedColor)
            Text(
                text = subLabel,
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    } else {
        Text(
            text = text,
            modifier = semMod,
            style = style,
            color = resolvedColor,
        )
    }
}
