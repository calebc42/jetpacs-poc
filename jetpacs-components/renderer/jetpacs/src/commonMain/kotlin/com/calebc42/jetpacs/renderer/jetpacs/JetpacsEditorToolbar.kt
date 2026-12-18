// SPDX-License-Identifier: GPL-3.0-or-later
@file:OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)

package com.calebc42.jetpacs.renderer.jetpacs

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.style.MutableStyleState
import androidx.compose.foundation.style.rememberUpdatedStyleState
import androidx.compose.foundation.style.styleable
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.rememberTextFieldState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties
import com.calebc42.ebp.renderer.compose.EditorController
import com.calebc42.ebp.renderer.compose.LocalComposeIconResolver
import com.calebc42.ebp.wire.ToolbarEdit
import com.calebc42.ebp.wire.ToolbarEdits
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.util.Calendar

/**
 * Partition and filter [items] for [bar] (`"top"` default, or `"bottom"`)
 * against the live cursor/selection [edit]. Nested menu entries also honor
 * `context` so heading-only commands hide when the cursor leaves a heading.
 */
internal fun filterEditorToolbarItems(
    items: JsonArray,
    bar: String,
    edit: ToolbarEdit,
): List<JsonObject> = buildList {
    for (element in items) {
        val item = element as? JsonObject ?: continue
        val itemBar = item.editorToolbarString("bar").ifEmpty { "top" }
        if (itemBar != bar) continue
        if (!ToolbarEdits.matchesContext(item.editorToolbarString("context"), edit)) continue
        val filtered = item.filterMenuChildren(edit) ?: continue
        add(filtered)
    }
}

private fun JsonObject.filterMenuChildren(edit: ToolbarEdit): JsonObject? {
    val menu = this["menu"] as? JsonArray
    if (menu != null) {
        if (menu.isEmpty()) return this
        val kept = menu.mapNotNull { child ->
            (child as? JsonObject)?.takeIf {
                ToolbarEdits.matchesContext(it.editorToolbarString("context"), edit)
            }
        }
        if (kept.isEmpty()) return null
        if (kept.size == menu.size) return this
        return JsonObject(toMutableMap().apply {
            put("menu", buildJsonArray { kept.forEach(::add) })
        })
    }
    val lp = editorToolbarObject("long_press") ?: return this
    val lpMenu = lp["menu"] as? JsonArray ?: return this
    if (lpMenu.isEmpty()) return this
    val kept = lpMenu.mapNotNull { child ->
        (child as? JsonObject)?.takeIf {
            ToolbarEdits.matchesContext(it.editorToolbarString("context"), edit)
        }
    }
    if (kept.size == lpMenu.size) return this
    val nextLp = JsonObject(lp.toMutableMap().apply {
        put("menu", buildJsonArray { kept.forEach(::add) })
    })
    return JsonObject(toMutableMap().apply { put("long_press", nextLp) })
}

/**
 * Jetpacs presentation of one inline EBP editor toolbar rail (`top` or `bottom`).
 *
 * [leading] and [trailing] remain pinned outside the rail's horizontal scroll
 * for renderer-owned session controls (Undo/Redo, Fold, Rich/Source, Save).
 */
@Composable
internal fun JetpacsEditorToolbar(
    items: List<JsonObject>,
    controller: EditorController,
    dispatch: (JsonObject) -> Unit,
    onCommand: (String) -> Unit,
    enabled: Boolean,
    bar: String = "top",
    leading: (@Composable () -> Unit)? = null,
    trailing: (@Composable () -> Unit)? = null,
    localDate: () -> String = ::localEditorDateStamp,
    localTime: () -> String = ::localEditorTimeStamp,
) {
    var pendingInput by remember { mutableStateOf<JsonObject?>(null) }
    val styleState = rememberUpdatedStyleState(null) { it.isEnabled = enabled }
    val preferPopupAbove = bar == "bottom"

    fun applySnippet(snippet: String, placement: String, input: String?) {
        val value = controller.snapshot()
        val result = ToolbarEdits.applySnippet(
            ToolbarEdit(
                value.text,
                value.selectionStartUtf16,
                value.selectionEndUtf16,
            ),
            snippet,
            placement,
            input,
            localDate(),
            localTime(),
        )
        controller.applyPresentationEdit(result.text, result.selStart, result.selEnd)
    }

    val runOperation: (JsonObject) -> Unit = run@{ operation ->
        if (!enabled) return@run
        val onTap = operation.editorToolbarObject("on_tap")
        val line = operation.editorToolbarString("line")
        when {
            onTap != null -> dispatch(onTap)
            line.isNotEmpty() -> {
                val value = controller.snapshot()
                ToolbarEdits.lineOp(
                    line,
                    ToolbarEdit(
                        value.text,
                        value.selectionStartUtf16,
                        value.selectionEndUtf16,
                    ),
                )?.let {
                    controller.applyPresentationEdit(it.text, it.selStart, it.selEnd)
                }
            }
            "snippet" in operation -> {
                val snippet = operation.editorToolbarString("snippet")
                if (ToolbarEdits.needsInput(snippet)) {
                    pendingInput = operation
                } else {
                    applySnippet(
                        snippet,
                        operation.editorToolbarString("placement"),
                        null,
                    )
                }
            }
            "command" in operation -> operation.editorToolbarString("command")
                .takeIf { it.isNotEmpty() }
                ?.let(onCommand)
        }
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .styleable(
                styleState,
                JetpacsTheme.styles.editorToolbar,
                designComponentStyle(DesignComponentStyleSlot.EditorToolbar),
            ),
        horizontalArrangement = Arrangement.spacedBy(2.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (leading != null) {
            leading()
            if (items.isNotEmpty()) {
                JetpacsToolbarSeparator()
            }
        }
        Row(
            modifier = Modifier
                .weight(1f)
                .horizontalScroll(rememberScrollState()),
            horizontalArrangement = Arrangement.spacedBy(2.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            items.forEach { item ->
                JetpacsEditorToolbarItem(
                    item = item,
                    enabled = enabled,
                    preferPopupAbove = preferPopupAbove,
                    runOperation = runOperation,
                )
            }
        }
        if (trailing != null) {
            if (items.isNotEmpty() || leading != null) {
                JetpacsToolbarSeparator()
            }
            trailing()
        }
    }

    pendingInput?.let { operation ->
        val snippet = operation.editorToolbarString("snippet")
        JetpacsSnippetInputDialog(
            prompt = ToolbarEdits.inputPrompt(snippet),
            onDismiss = { pendingInput = null },
            onConfirm = { entry ->
                pendingInput = null
                applySnippet(
                    snippet,
                    operation.editorToolbarString("placement"),
                    entry,
                )
            },
        )
    }
}

@Composable
private fun JetpacsToolbarSeparator() {
    Box(
        modifier = Modifier
            .padding(horizontal = 2.dp)
            .width(1.dp)
            .height(20.dp)
            .background(JetpacsTheme.colors.outline.copy(alpha = 0.24f)),
    )
}

/** Renderer-owned toolbar button (Undo, Redo, Save, Fold, Rich/Source, Keyboard toggle). */
@Composable
internal fun JetpacsEditorIconAction(
    icon: String,
    label: String,
    enabled: Boolean,
    showLabel: Boolean = false,
    active: Boolean = false,
    accented: Boolean = false,
    hasMenuIndicator: Boolean = false,
    onClick: () -> Unit,
    onLongClick: (() -> Unit)? = null,
) {
    val item = remember(icon, label, showLabel) {
        buildJsonObject {
            put("icon", icon)
            if (showLabel) put("label", label)
        }
    }
    JetpacsEditorToolbarButton(
        item = item,
        enabled = enabled,
        accessibleOverride = label,
        active = active,
        accented = accented,
        hasMenuIndicator = hasMenuIndicator,
        onClick = onClick,
        onLongClick = onLongClick,
    )
}

/**
 * Renderer-owned Org fold button: tap toggles fold at cursor (headings,
 * `:PROPERTIES:`, `:LOGBOOK:`, blocks); long-press opens bulk fold actions.
 */
@Composable
internal fun JetpacsEditorFoldAction(
    enabled: Boolean,
    onToggleAtCursor: () -> Unit,
    onToggleDrawers: () -> Unit,
    onFoldAllHeadings: () -> Unit,
    onUnfoldAll: () -> Unit,
) {
    var expanded by remember { mutableStateOf(false) }
    val menu = remember {
        buildJsonArray {
            add(buildJsonObject { put("icon", "tune"); put("label", "Toggle drawers") })
            add(buildJsonObject { put("icon", "unfold_less"); put("label", "Fold all headings") })
            add(buildJsonObject { put("icon", "unfold_more"); put("label", "Unfold all") })
        }
    }
    Box {
        JetpacsEditorIconAction(
            icon = "unfold_less",
            label = "Toggle fold",
            enabled = enabled,
            hasMenuIndicator = true,
            onClick = onToggleAtCursor,
            onLongClick = { expanded = true },
        )
        if (expanded) {
            JetpacsToolbarMenuPopup(
                menu = menu,
                enabled = enabled,
                preferAbove = false,
                onDismiss = { expanded = false },
                onPick = { picked ->
                    expanded = false
                    when (picked.editorToolbarString("label")) {
                        "Toggle drawers" -> onToggleDrawers()
                        "Fold all headings" -> onFoldAllHeadings()
                        "Unfold all" -> onUnfoldAll()
                    }
                },
            )
        }
    }
}

@Composable
private fun JetpacsEditorToolbarItem(
    item: JsonObject,
    enabled: Boolean,
    preferPopupAbove: Boolean,
    runOperation: (JsonObject) -> Unit,
) {
    val menu = item["menu"] as? JsonArray
    if (menu != null) {
        var expanded by remember { mutableStateOf(false) }
        Box {
            JetpacsEditorToolbarButton(
                item = item,
                enabled = enabled,
                hasMenuIndicator = true,
                onClick = { expanded = true },
            )
            if (expanded) {
                JetpacsToolbarMenuPopup(
                    menu = menu,
                    enabled = enabled,
                    preferAbove = preferPopupAbove,
                    onDismiss = { expanded = false },
                    onPick = { operation ->
                        expanded = false
                        runOperation(operation)
                    },
                )
            }
        }
        return
    }
    val longPress = item.editorToolbarObject("long_press")
    val longPressMenu = longPress?.get("menu") as? JsonArray
    if (longPressMenu != null) {
        var expanded by remember { mutableStateOf(false) }
        Box {
            JetpacsEditorToolbarButton(
                item = item,
                enabled = enabled,
                hasMenuIndicator = true,
                onClick = { runOperation(item) },
                onLongClick = { expanded = true },
            )
            if (expanded) {
                JetpacsToolbarMenuPopup(
                    menu = longPressMenu,
                    enabled = enabled,
                    preferAbove = preferPopupAbove,
                    onDismiss = { expanded = false },
                    onPick = { operation ->
                        expanded = false
                        runOperation(operation)
                    },
                )
            }
        }
        return
    }
    JetpacsEditorToolbarButton(
        item = item,
        enabled = enabled,
        onClick = { runOperation(item) },
        onLongClick = longPress?.let { operation ->
            { runOperation(operation) }
        },
    )
}

private class ToolbarPopupPositionProvider(
    private val preferAbove: Boolean,
    private val gapPx: Int,
    private val edgeMarginPx: Int,
) : PopupPositionProvider {
    override fun calculatePosition(
        anchorBounds: IntRect,
        windowSize: IntSize,
        layoutDirection: LayoutDirection,
        popupContentSize: IntSize,
    ): IntOffset {
        val rawX = if (layoutDirection == LayoutDirection.Ltr) {
            anchorBounds.left
        } else {
            anchorBounds.right - popupContentSize.width
        }
        val maxX = (windowSize.width - popupContentSize.width - edgeMarginPx)
            .coerceAtLeast(edgeMarginPx)
        val x = rawX.coerceIn(edgeMarginPx, maxX)
        val yAbove = anchorBounds.top - popupContentSize.height - gapPx
        val yBelow = anchorBounds.bottom + gapPx
        val maxY = (windowSize.height - popupContentSize.height - edgeMarginPx)
            .coerceAtLeast(0)
        val y = if (preferAbove) {
            if (yAbove >= edgeMarginPx) yAbove else yBelow.coerceAtMost(maxY)
        } else {
            if (yBelow + popupContentSize.height <= windowSize.height - edgeMarginPx) yBelow
            else yAbove.coerceAtLeast(edgeMarginPx)
        }
        return IntOffset(x, y)
    }
}

@Composable
private fun JetpacsToolbarMenuPopup(
    menu: JsonArray,
    enabled: Boolean,
    preferAbove: Boolean,
    onDismiss: () -> Unit,
    onPick: (JsonObject) -> Unit,
) {
    val density = LocalDensity.current
    val positionProvider = remember(preferAbove, density) {
        with(density) {
            ToolbarPopupPositionProvider(
                preferAbove = preferAbove,
                gapPx = 6.dp.roundToPx(),
                edgeMarginPx = 8.dp.roundToPx(),
            )
        }
    }
    val colors = JetpacsTheme.colors
    val popupShape = RoundedCornerShape(10.dp)
    Popup(
        popupPositionProvider = positionProvider,
        onDismissRequest = onDismiss,
        properties = PopupProperties(focusable = true),
    ) {
        Column(
            modifier = Modifier
                .shadow(8.dp, popupShape)
                .clip(popupShape)
                .background(colors.raisedSurface, popupShape)
                .border(1.dp, colors.outline.copy(alpha = 0.35f), popupShape)
                .width(IntrinsicSize.Max)
                .widthIn(min = 168.dp, max = 264.dp)
                .heightIn(max = 280.dp)
                .verticalScroll(rememberScrollState())
                .padding(vertical = 4.dp),
        ) {
            menu.forEach { child ->
                (child as? JsonObject)?.let { operation ->
                    JetpacsToolbarMenuRow(
                        item = operation,
                        enabled = enabled,
                        onClick = { onPick(operation) },
                    )
                }
            }
        }
    }
}

@Composable
private fun JetpacsToolbarMenuRow(
    item: JsonObject,
    enabled: Boolean,
    onClick: () -> Unit,
) {
    val label = item.editorToolbarString("label")
    val icon = item.editorToolbarString("icon")
    val displayLabel = label.ifEmpty { friendlyEditorToolbarLabel("", icon) }
    val colors = JetpacsTheme.colors
    val contentColor = if (enabled) colors.content else colors.mutedContent
    val hasIconResolver = LocalComposeIconResolver.current != null
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 40.dp)
            .clickable(
                enabled = enabled,
                role = Role.Button,
                onClick = onClick,
            )
            .padding(horizontal = 12.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        if (icon.isNotEmpty()) {
            if (hasIconResolver) {
                DesignGlyph(icon, tint = contentColor, size = 18.dp)
            } else {
                JetpacsFieldGlyph(icon, Modifier.size(18.dp))
            }
        }
        BasicText(
            text = displayLabel,
            style = JetpacsTheme.typography.choice.copy(color = contentColor),
        )
    }
}

@Composable
private fun JetpacsEditorToolbarButton(
    item: JsonObject,
    enabled: Boolean,
    accessibleOverride: String? = null,
    active: Boolean = false,
    accented: Boolean = false,
    hasMenuIndicator: Boolean = false,
    onClick: () -> Unit,
    onLongClick: (() -> Unit)? = null,
) {
    val label = item.editorToolbarString("label")
    val icon = item.editorToolbarString("icon")
    val accessibleLabel = accessibleOverride ?: friendlyEditorToolbarLabel(label, icon)
    val source = remember { MutableInteractionSource() }
    val styleState = rememberUpdatedStyleState(source) {
        it.isEnabled = enabled
        it.isSelected = active
    }
    val colors = JetpacsTheme.colors
    val baseLabelStyle = resolvedDesignTextStyle(
        DesignComponentStyleSlot.EditorToolbarItem,
        JetpacsTheme.typography.fieldLabel,
        styleState,
    )
    val effectiveTint = when {
        !enabled -> colors.mutedContent.copy(alpha = 0.5f)
        accented -> colors.accent
        active -> colors.accent
        else -> baseLabelStyle.color
    }
    val labelStyle = if (accented) {
        baseLabelStyle.copy(color = effectiveTint, fontWeight = FontWeight.SemiBold)
    } else {
        baseLabelStyle.copy(color = effectiveTint)
    }
    val pillShape = RoundedCornerShape(8.dp)
    val containerBg = when {
        accented && enabled -> colors.accent.copy(alpha = 0.14f)
        active && enabled -> colors.selectedSurface
        else -> Color.Transparent
    }
    val haptic = LocalHapticFeedback.current
    val hasIconResolver = LocalComposeIconResolver.current != null
    Row(
        modifier = Modifier
            .sizeIn(minWidth = 36.dp, minHeight = 36.dp)
            .clip(pillShape)
            .background(containerBg, pillShape)
            .semantics { contentDescription = accessibleLabel }
            .combinedClickable(
                interactionSource = source,
                indication = null,
                enabled = enabled,
                role = Role.Button,
                onLongClickLabel = onLongClick?.let { "Alternate $accessibleLabel" },
                onLongClick = onLongClick?.let { action ->
                    {
                        haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                        action()
                    }
                },
                onClick = onClick,
            )
            .styleable(
                styleState,
                JetpacsTheme.styles.editorToolbarItem,
                designComponentStyle(DesignComponentStyleSlot.EditorToolbarItem),
            ),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.Center,
    ) {
        if (icon.isNotEmpty()) {
            if (hasIconResolver) {
                DesignGlyph(icon, tint = effectiveTint, size = 18.dp)
            } else {
                JetpacsFieldGlyph(icon, Modifier.size(18.dp))
            }
            if (label.isNotEmpty()) Spacer(Modifier.width(4.dp))
        }
        if (label.isNotEmpty()) {
            BasicText(
                label,
                style = labelStyle,
            )
        }
        if (hasMenuIndicator) {
            Spacer(Modifier.width(2.dp))
            BasicText(
                "▾",
                style = labelStyle.copy(
                    fontSize = 9.sp,
                    color = effectiveTint.copy(alpha = 0.72f),
                ),
            )
        }
    }
}

private fun friendlyEditorToolbarLabel(label: String, icon: String): String {
    if (label.isNotEmpty()) return label
    return when (icon) {
        "format_bold" -> "Bold"
        "format_italic" -> "Italic"
        "format_underlined" -> "Underline"
        "format_strikethrough" -> "Strikethrough"
        "code" -> "Inline code"
        "link" -> "Link"
        "calendar_today" -> "Date"
        "format_indent_decrease" -> "Promote"
        "format_indent_increase" -> "Demote"
        "arrow_upward" -> "Move up"
        "arrow_downward" -> "Move down"
        "checklist" -> "Checkbox"
        "format_list_bulleted" -> "Bullet list"
        "format_list_numbered" -> "Numbered list"
        "subscript" -> "Subscript"
        "superscript" -> "Superscript"
        "horizontal_rule" -> "Horizontal rule"
        else -> icon.replace('_', ' ').replace('-', ' ')
    }
}

/** The one receiver-local free-text prompt used by `${input:Prompt}`. */
@Composable
private fun JetpacsSnippetInputDialog(
    prompt: String,
    onDismiss: () -> Unit,
    onConfirm: (String) -> Unit,
) {
    val state = rememberTextFieldState()
    Dialog(onDismissRequest = onDismiss) {
        JetpacsPanel("SNIPPET INPUT") {
            BasicText(
                prompt,
                modifier = Modifier.semantics { heading() },
                style = JetpacsTheme.typography.choice,
            )
            JetpacsTextField(
                state = state,
                modifier = Modifier
                    .fillMaxWidth()
                    .semantics { contentDescription = "Input" },
                label = "Input",
                lineLimits = TextFieldLineLimits.SingleLine,
            )
            JetpacsAction("Insert", onClick = { onConfirm(state.text.toString()) })
            JetpacsAction("Cancel", onClick = onDismiss)
        }
    }
}

/** SPEC 17.7 `${date}`: local `YYYY-MM-DD Day`. */
private fun localEditorDateStamp(): String {
    val calendar = Calendar.getInstance()
    val days = arrayOf("Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat")
    return "%04d-%02d-%02d %s".format(
        calendar.get(Calendar.YEAR),
        calendar.get(Calendar.MONTH) + 1,
        calendar.get(Calendar.DAY_OF_MONTH),
        days[calendar.get(Calendar.DAY_OF_WEEK) - 1],
    )
}

/** SPEC 17.7 `${time}`: local `HH:MM`. */
private fun localEditorTimeStamp(): String {
    val calendar = Calendar.getInstance()
    return "%02d:%02d".format(
        calendar.get(Calendar.HOUR_OF_DAY),
        calendar.get(Calendar.MINUTE),
    )
}

private fun JsonObject.editorToolbarString(name: String): String =
    (get(name) as? JsonPrimitive)?.takeIf { it.isString }?.content.orEmpty()

private fun JsonObject.editorToolbarObject(name: String): JsonObject? = get(name) as? JsonObject

/** Stable toolbar chrome used only by deterministic screenshot tests. */
@Composable
@InternalJetpacsRendererApi
fun JetpacsEditorToolbarFixture() {
    val styleState = remember {
        MutableStyleState(null).apply { isEnabled = true }
    }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .styleable(
                styleState,
                JetpacsTheme.styles.editorToolbar,
                designComponentStyle(DesignComponentStyleSlot.EditorToolbar),
            ),
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        listOf(
            buildJsonObject {
                put("label", "Heading")
                put("icon", "format-title")
            },
            buildJsonObject {
                put("label", "Link")
                put("icon", "link")
            },
            buildJsonObject {
                put("label", "More")
                put("icon", "more")
            },
        ).forEach { item ->
            JetpacsEditorToolbarButton(item, enabled = true, onClick = {})
        }
    }
}
