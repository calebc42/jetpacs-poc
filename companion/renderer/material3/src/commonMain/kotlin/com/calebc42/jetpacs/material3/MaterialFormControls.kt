// SPDX-License-Identifier: GPL-3.0-or-later
// Material 3 form-building extension components (`material3.stepper`,
// `material3.rating_bar`, `material3.chip_input`, `material3.color_swatches`).
// Each control reads through its generated NodeMemberSet, seeds from
// ctx.storeValue(id) before falling back to the authored value, and publishes
// ctx.state(id, next) prior to dispatching on_change (§14.6).
package com.calebc42.jetpacs.material3

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.FilterChip
import androidx.compose.material3.FilterChipDefaults
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.InputChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.calebc42.ebp.renderer.model.arrOrNull
import com.calebc42.ebp.renderer.model.stringOr
import com.calebc42.ebp.renderer.model.stringOrNull
import com.calebc42.ebp.renderer.model.vocabulary.NodeProperties
import kotlin.math.abs
import kotlin.math.roundToLong
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** Format a finite stepper or rating value cleanly without trailing `.0`. */
internal fun formatCleanNumber(value: Double): String {
    if (!value.isFinite()) return "0"
    val rounded = value.roundToLong()
    if (abs(value - rounded.toDouble()) < 1e-6) return rounded.toString()
    val scaled = (value * 1000.0).roundToLong() / 1000.0
    return scaled.toString().trimEnd('0').trimEnd('.')
}

internal fun jsonNumberToJsonPrimitive(value: Double): JsonPrimitive {
    val rounded = value.roundToLong()
    return if (abs(value - rounded.toDouble()) < 1e-6) {
        JsonPrimitive(rounded)
    } else {
        val clean = (value * 1000.0).roundToLong() / 1000.0
        JsonPrimitive(clean)
    }
}

private fun jsonElementDoubleOrNull(element: JsonElement?): Double? =
    (element as? JsonPrimitive)?.takeIf { !it.isString }?.content?.toDoubleOrNull()
        ?.takeIf(Double::isFinite)

@Composable
private fun SupportingCaption(text: String?, isError: Boolean) {
    if (!text.isNullOrEmpty()) {
        Text(
            text = text,
            style = MaterialTheme.typography.bodySmall,
            color = if (isError) MaterialTheme.colorScheme.error
            else MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(top = 4.dp),
        )
    }
}

/** `material3.stepper`: numeric `[ − ] value unit [ + ]` form control. */
@Composable
internal fun RenderMaterialStepper(node: JsonObject, ctx: RenderCtx, modifier: Modifier) {
    val p = NodeProperties(node, Material3StepperMembers)
    val id = p[Material3StepperMembers.Id] ?: return
    val authored = p.getOr(Material3StepperMembers.Value, 0.0)
    val min = p[Material3StepperMembers.Min] ?: -1_000_000_000.0
    val max = (p[Material3StepperMembers.Max] ?: 1_000_000_000.0).coerceAtLeast(min)
    val step = (p[Material3StepperMembers.Step] ?: 1.0).coerceAtLeast(0.001)
    val enabled = p.getOr(Material3StepperMembers.Enabled, true)
    val isError = p.getOr(Material3StepperMembers.IsError, false)
    val label = p[Material3StepperMembers.Label]
    val unit = p[Material3StepperMembers.Unit].orEmpty()
    val supporting = p[Material3StepperMembers.SupportingText]
    val onChange = p[Material3StepperMembers.OnChange]
    val epoch = ctx.epochOf(id)

    var current by rememberSaveable(ctx.surface, id, epoch) {
        val initial = jsonElementDoubleOrNull(ctx.storeValue(id)) ?: authored
        mutableStateOf(initial.coerceIn(min, max))
    }

    fun commit(nextRaw: Double) {
        val clamped = nextRaw.coerceIn(min, max)
        val normalized = ((clamped * 1000.0).roundToLong() / 1000.0).coerceIn(min, max)
        current = normalized
        val wireVal = jsonNumberToJsonPrimitive(normalized)
        ctx.state(id, wireVal)
        if (onChange != null) ctx.action(onChange, wireVal)
    }

    val borderColor = when {
        isError -> MaterialTheme.colorScheme.error
        !enabled -> MaterialTheme.colorScheme.outline.copy(alpha = 0.38f)
        else -> MaterialTheme.colorScheme.outlineVariant
    }

    Column(modifier = modifier.fillMaxWidth().alpha(if (enabled) 1f else 0.6f)) {
        Surface(
            shape = RoundedCornerShape(12.dp),
            border = BorderStroke(1.dp, borderColor),
            color = MaterialTheme.colorScheme.surfaceContainerLowest,
        ) {
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                if (!label.isNullOrEmpty()) {
                    Text(
                        text = label,
                        style = MaterialTheme.typography.bodyMedium,
                        color = if (isError) MaterialTheme.colorScheme.error
                        else MaterialTheme.colorScheme.onSurface,
                        modifier = Modifier.weight(1f),
                    )
                } else {
                    Spacer(Modifier.weight(1f))
                }
                FilledTonalIconButton(
                    onClick = { commit(current - step) },
                    enabled = enabled && current > min + 1e-9,
                    modifier = Modifier.size(36.dp),
                ) {
                    Icon(
                        IconMap.get("remove"),
                        contentDescription = if (!label.isNullOrEmpty()) "Decrease $label" else "Decrease",
                    )
                }
                val readout = if (unit.isNotEmpty()) {
                    "${formatCleanNumber(current)} $unit"
                } else {
                    formatCleanNumber(current)
                }
                Text(
                    text = readout,
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                    textAlign = TextAlign.Center,
                    color = if (isError) MaterialTheme.colorScheme.error
                    else MaterialTheme.colorScheme.onSurface,
                    modifier = Modifier.widthIn(min = 56.dp),
                )
                FilledTonalIconButton(
                    onClick = { commit(current + step) },
                    enabled = enabled && current < max - 1e-9,
                    modifier = Modifier.size(36.dp),
                ) {
                    Icon(
                        IconMap.get("add"),
                        contentDescription = if (!label.isNullOrEmpty()) "Increase $label" else "Increase",
                    )
                }
            }
        }
        SupportingCaption(supporting, isError)
    }
}

/** `material3.rating_bar`: interactive glyph rating selector (1..10, optional 0.5 steps & clear). */
@Composable
internal fun RenderMaterialRatingBar(node: JsonObject, ctx: RenderCtx, modifier: Modifier) {
    val p = NodeProperties(node, Material3RatingBarMembers)
    val id = p[Material3RatingBarMembers.Id] ?: return
    val maxStars = (p[Material3RatingBarMembers.Max] ?: 5L).toInt().coerceIn(1, 10)
    val allowHalf = p.getOr(Material3RatingBarMembers.AllowHalf, false)
    val allowZero = p.getOr(Material3RatingBarMembers.AllowZero, true)
    val enabled = p.getOr(Material3RatingBarMembers.Enabled, true)
    val isError = p.getOr(Material3RatingBarMembers.IsError, false)
    val iconBase = p[Material3RatingBarMembers.Icon]?.takeIf(String::isNotEmpty) ?: "star"
    val label = p[Material3RatingBarMembers.Label]
    val supporting = p[Material3RatingBarMembers.SupportingText]
    val onChange = p[Material3RatingBarMembers.OnChange]
    val authored = p.getOr(Material3RatingBarMembers.Value, 0.0)
    val epoch = ctx.epochOf(id)

    var rating by rememberSaveable(ctx.surface, id, epoch) {
        val initial = jsonElementDoubleOrNull(ctx.storeValue(id)) ?: authored
        mutableStateOf(initial.coerceIn(0.0, maxStars.toDouble()))
    }

    fun commit(nextRaw: Double) {
        val clamped = nextRaw.coerceIn(if (allowZero) 0.0 else (if (allowHalf) 0.5 else 1.0), maxStars.toDouble())
        rating = clamped
        val wireVal = jsonNumberToJsonPrimitive(clamped)
        ctx.state(id, wireVal)
        if (onChange != null) ctx.action(onChange, wireVal)
    }

    Column(modifier = modifier.fillMaxWidth().alpha(if (enabled) 1f else 0.6f)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            if (!label.isNullOrEmpty()) {
                Text(
                    text = label,
                    style = MaterialTheme.typography.labelLarge,
                    color = if (isError) MaterialTheme.colorScheme.error
                    else MaterialTheme.colorScheme.onSurface,
                )
            }
            Text(
                text = "${formatCleanNumber(rating)} / $maxStars",
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.primary,
            )
        }
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            for (index in 1..maxStars) {
                val full = rating >= index.toDouble() - 1e-6
                val half = !full && allowHalf && rating >= index.toDouble() - 0.5 - 1e-6
                val glyphName = when {
                    full -> if (iconBase == "star") "star_filled" else iconBase
                    half -> if (iconBase == "star") "star_half" else iconBase
                    else -> if (iconBase == "star") "star_border" else iconBase
                }
                val tint = if (full || half) MaterialTheme.colorScheme.primary
                else MaterialTheme.colorScheme.outline
                IconButton(
                    onClick = {
                        val next = when {
                            allowHalf && full -> index.toDouble() - 0.5
                            allowZero && (full || half) && abs(rating - (if (half) index - 0.5 else index.toDouble())) < 1e-6 -> 0.0
                            else -> index.toDouble()
                        }
                        commit(next)
                    },
                    enabled = enabled,
                    modifier = Modifier.size(36.dp),
                ) {
                    Icon(
                        imageVector = IconMap.get(glyphName),
                        contentDescription = "Rate $index of $maxStars",
                        tint = tint,
                    )
                }
            }
            if (allowZero && rating > 0.0 && enabled) {
                TextButton(onClick = { commit(0.0) }) {
                    Text("Clear", style = MaterialTheme.typography.labelSmall)
                }
            }
        }
        SupportingCaption(supporting, isError)
    }
}

private data class ChipOpt(
    val value: String,
    val label: String,
    val icon: String?,
    val color: String?,
)

/** `material3.chip_input`: multi-token chip selector and tag/value entry control. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun RenderMaterialChipInput(node: JsonObject, ctx: RenderCtx, modifier: Modifier) {
    val p = NodeProperties(node, Material3ChipInputMembers)
    val id = p[Material3ChipInputMembers.Id] ?: return
    val allowAdd = p.getOr(Material3ChipInputMembers.AllowAdd, false)
    val singleSelect = p.getOr(Material3ChipInputMembers.SingleSelect, false)
    val enabled = p.getOr(Material3ChipInputMembers.Enabled, true)
    val isError = p.getOr(Material3ChipInputMembers.IsError, false)
    val label = p[Material3ChipInputMembers.Label]
    val hint = p[Material3ChipInputMembers.Hint]
    val supporting = p[Material3ChipInputMembers.SupportingText]
    val onChange = p[Material3ChipInputMembers.OnChange]
    val epoch = ctx.epochOf(id)

    val authoredValues: List<String> = remember(node) {
        p[Material3ChipInputMembers.Values]
            ?.mapNotNull { (it as? JsonPrimitive)?.takeIf(JsonPrimitive::isString)?.content }
            ?.filter(String::isNotEmpty)
            .orEmpty()
    }
    val options: List<ChipOpt> = remember(node) {
        p[Material3ChipInputMembers.Options]?.mapNotNull { elem ->
            val obj = elem as? JsonObject ?: return@mapNotNull null
            val v = obj.stringOrNull("value")?.takeIf(String::isNotEmpty) ?: return@mapNotNull null
            ChipOpt(
                value = v,
                label = obj.stringOr("label").ifEmpty { v },
                icon = obj.stringOrNull("icon")?.takeIf(String::isNotEmpty),
                color = obj.stringOrNull("color")?.takeIf(String::isNotEmpty),
            )
        }.orEmpty()
    }

    var selected by rememberSaveable(ctx.surface, id, epoch) {
        val stored = (ctx.storeValue(id) as? JsonArray)
            ?.mapNotNull { (it as? JsonPrimitive)?.takeIf(JsonPrimitive::isString)?.content }
            ?.filter(String::isNotEmpty)
        val seed = stored ?: authoredValues
        mutableStateOf(if (singleSelect) seed.take(1) else seed.distinct())
    }
    var draftText by rememberSaveable(ctx.surface, id, epoch) { mutableStateOf("") }

    fun commit(nextList: List<String>) {
        val normalized = (if (singleSelect) nextList.takeLast(1) else nextList.distinct())
            .filter { it.isNotEmpty() && it.length <= 256 }
            .take(256)
        selected = normalized
        val wireVal = JsonArray(normalized.map(::JsonPrimitive))
        ctx.state(id, wireVal)
        if (onChange != null) ctx.action(onChange, wireVal)
    }

    fun addDraftTokens() {
        val parts = draftText.split(',', '\n')
            .map(String::trim)
            .filter(String::isNotEmpty)
        if (parts.isEmpty()) return
        draftText = ""
        commit(if (singleSelect) listOf(parts.last()) else selected + parts)
    }

    val optionByValue = remember(options) { options.associateBy(ChipOpt::value) }
    val customSelected = selected.filter { it !in optionByValue }

    Column(modifier = modifier.fillMaxWidth().alpha(if (enabled) 1f else 0.6f)) {
        if (!label.isNullOrEmpty()) {
            Text(
                text = label,
                style = MaterialTheme.typography.labelLarge,
                color = if (isError) MaterialTheme.colorScheme.error
                else MaterialTheme.colorScheme.onSurface,
                modifier = Modifier.padding(bottom = 4.dp),
            )
        }
        if (options.isNotEmpty() || customSelected.isNotEmpty()) {
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                for (opt in options) {
                    val isSelected = opt.value in selected
                    val accent = resolveColor(opt.color)
                    FilterChip(
                        selected = isSelected,
                        onClick = {
                            val next = if (isSelected) {
                                selected.filterNot { it == opt.value }
                            } else if (singleSelect) {
                                listOf(opt.value)
                            } else {
                                selected + opt.value
                            }
                            commit(next)
                        },
                        enabled = enabled,
                        label = { Text(opt.label) },
                        leadingIcon = when {
                            opt.icon != null -> ({
                                Icon(
                                    IconMap.get(opt.icon),
                                    contentDescription = null,
                                    modifier = Modifier.size(FilterChipDefaults.IconSize),
                                    tint = accent ?: MaterialTheme.colorScheme.primary,
                                )
                            })
                            isSelected -> ({
                                Icon(
                                    IconMap.get("check"),
                                    contentDescription = null,
                                    modifier = Modifier.size(FilterChipDefaults.IconSize),
                                )
                            })
                            else -> null
                        },
                    )
                }
                for (custom in customSelected) {
                    InputChip(
                        selected = true,
                        onClick = { commit(selected.filterNot { it == custom }) },
                        enabled = enabled,
                        label = { Text(custom) },
                        trailingIcon = {
                            Icon(
                                IconMap.get("close"),
                                contentDescription = "Remove $custom",
                                modifier = Modifier.size(16.dp),
                            )
                        },
                    )
                }
            }
        }
        if (allowAdd) {
            Row(
                modifier = Modifier.fillMaxWidth().padding(top = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                OutlinedTextField(
                    value = draftText,
                    onValueChange = { draftText = it },
                    enabled = enabled,
                    singleLine = true,
                    isError = isError,
                    placeholder = hint?.takeIf(String::isNotEmpty)?.let { h -> { Text(h) } },
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                    keyboardActions = KeyboardActions(onDone = { addDraftTokens() }),
                    modifier = Modifier.weight(1f),
                )
                FilledTonalIconButton(
                    onClick = { addDraftTokens() },
                    enabled = enabled && draftText.isNotBlank(),
                ) {
                    Icon(IconMap.get("add"), contentDescription = "Add item")
                }
            }
        }
        SupportingCaption(supporting, isError)
    }
}

private data class SwatchSpec(
    val value: String,
    val color: String,
    val label: String,
)

/** `material3.color_swatches`: visual Material 3 color-swatch selector. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun RenderMaterialColorSwatches(node: JsonObject, ctx: RenderCtx, modifier: Modifier) {
    val p = NodeProperties(node, Material3ColorSwatchesMembers)
    val id = p[Material3ColorSwatchesMembers.Id] ?: return
    val authored = p.getOr(Material3ColorSwatchesMembers.Value, "")
    val allowClear = p.getOr(Material3ColorSwatchesMembers.AllowClear, true)
    val enabled = p.getOr(Material3ColorSwatchesMembers.Enabled, true)
    val isError = p.getOr(Material3ColorSwatchesMembers.IsError, false)
    val label = p[Material3ColorSwatchesMembers.Label]
    val supporting = p[Material3ColorSwatchesMembers.SupportingText]
    val onChange = p[Material3ColorSwatchesMembers.OnChange]
    val epoch = ctx.epochOf(id)

    val swatches: List<SwatchSpec> = remember(node) {
        p[Material3ColorSwatchesMembers.Swatches]?.mapNotNull { elem ->
            val obj = elem as? JsonObject ?: return@mapNotNull null
            val v = obj.stringOrNull("value")?.takeIf(String::isNotEmpty) ?: return@mapNotNull null
            val col = obj.stringOrNull("color")?.takeIf(String::isNotEmpty) ?: return@mapNotNull null
            SwatchSpec(
                value = v,
                color = col,
                label = obj.stringOr("label").ifEmpty { v },
            )
        }.orEmpty()
    }

    var current by rememberSaveable(ctx.surface, id, epoch) {
        val stored = (ctx.storeValue(id) as? JsonPrimitive)
            ?.takeIf(JsonPrimitive::isString)?.content
        mutableStateOf(stored ?: authored)
    }

    fun commit(next: String) {
        current = next
        val wireVal = JsonPrimitive(next)
        ctx.state(id, wireVal)
        if (onChange != null) ctx.action(onChange, wireVal)
    }

    val activeLabel = swatches.firstOrNull { it.value == current }?.label

    Column(modifier = modifier.fillMaxWidth().alpha(if (enabled) 1f else 0.6f)) {
        if (!label.isNullOrEmpty() || !activeLabel.isNullOrEmpty()) {
            Row(
                modifier = Modifier.fillMaxWidth().padding(bottom = 6.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (!label.isNullOrEmpty()) {
                    Text(
                        text = label,
                        style = MaterialTheme.typography.labelLarge,
                        color = if (isError) MaterialTheme.colorScheme.error
                        else MaterialTheme.colorScheme.onSurface,
                    )
                }
                if (!activeLabel.isNullOrEmpty()) {
                    Text(
                        text = activeLabel,
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        }
        FlowRow(
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
            modifier = Modifier.fillMaxWidth(),
        ) {
            for (swatch in swatches) {
                val fill = resolveColor(swatch.color) ?: MaterialTheme.colorScheme.primary
                val isSelected = current == swatch.value
                val checkTint = if (fill.luminance() > 0.55f) Color.Black else Color.White
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier
                        .size(36.dp)
                        .clip(CircleShape)
                        .background(fill)
                        .border(
                            width = if (isSelected) 2.5.dp else 1.dp,
                            color = if (isSelected) MaterialTheme.colorScheme.onSurface
                            else MaterialTheme.colorScheme.outlineVariant,
                            shape = CircleShape,
                        )
                        .semantics { contentDescription = swatch.label }
                        .clickable(enabled = enabled) {
                            commit(if (isSelected && allowClear) "" else swatch.value)
                        },
                ) {
                    if (isSelected) {
                        Icon(
                            imageVector = IconMap.get("check"),
                            contentDescription = "Selected ${swatch.label}",
                            tint = checkTint,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }
            }
            if (allowClear && current.isNotEmpty() && enabled) {
                FilterChip(
                    selected = false,
                    onClick = { commit("") },
                    label = { Text("Default") },
                )
            }
        }
        SupportingCaption(supporting, isError)
    }
}
