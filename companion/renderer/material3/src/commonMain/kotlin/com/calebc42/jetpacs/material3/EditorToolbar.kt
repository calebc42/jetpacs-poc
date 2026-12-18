// SPDX-License-Identifier: GPL-3.0-or-later
// SPEC 17.7 editor toolbar chrome: horizontally-scrolling rails of ToolbarItems
// above (`bar: "top"`, default) and below (`bar: "bottom"`, above the keyboard)
// the editor. Each item runs one primary operation plus an optional `long_press`
// secondary (including a one-level `menu`) and honors receiver-local `context`
// visibility (`heading`, `list`, `outline`, `table`, `selection`).
package com.calebc42.jetpacs.material3

import com.calebc42.ebp.renderer.model.*

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import com.calebc42.ebp.wire.ToolbarEdit
import com.calebc42.ebp.wire.ToolbarEdits
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonArray

/** Partition and filter [items] for [bar] (`"top"` default, or `"bottom"`) against [edit]. */
internal fun filterToolbarItems(
    items: JsonArray,
    bar: String,
    edit: ToolbarEdit,
): List<JsonObject> = buildList {
    for (i in 0 until items.size) {
        val item = items[i] as? JsonObject ?: continue
        val itemBar = item.stringOr("bar").ifEmpty { "top" }
        if (itemBar != bar) continue
        if (!ToolbarEdits.matchesContext(item.stringOr("context"), edit)) continue
        val filtered = item.filterMaterialMenuChildren(edit) ?: continue
        add(filtered)
    }
}

private fun JsonObject.filterMaterialMenuChildren(edit: ToolbarEdit): JsonObject? {
    val menu = arrOrNull("menu")
    if (menu != null) {
        if (menu.isEmpty()) return this
        val kept = (0 until menu.size).mapNotNull { idx ->
            (menu[idx] as? JsonObject)?.takeIf {
                ToolbarEdits.matchesContext(it.stringOr("context"), edit)
            }
        }
        if (kept.isEmpty()) return null
        if (kept.size == menu.size) return this
        return JsonObject(toMutableMap().apply {
            put("menu", buildJsonArray { kept.forEach(::add) })
        })
    }
    val lp = objOrNull("long_press") ?: return this
    val lpMenu = lp.arrOrNull("menu") ?: return this
    if (lpMenu.isEmpty()) return this
    val kept = (0 until lpMenu.size).mapNotNull { idx ->
        (lpMenu[idx] as? JsonObject)?.takeIf {
            ToolbarEdits.matchesContext(it.stringOr("context"), edit)
        }
    }
    if (kept.size == lpMenu.size) return this
    val nextLp = JsonObject(lp.toMutableMap().apply {
        put("menu", buildJsonArray { kept.forEach(::add) })
    })
    return JsonObject(toMutableMap().apply { put("long_press", nextLp) })
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun EditorToolbar(
    items: List<JsonObject>,
    value: () -> TextFieldValue,
    onValueChange: (TextFieldValue) -> Unit,
    dispatch: (JsonObject) -> Unit,
    onCommand: (String) -> Unit,
    localDate: () -> String,
    localTime: () -> String,
    enabled: Boolean = true,
    /** A renderer-owned control pinned at the rail's start, outside its scroll. */
    leading: (@Composable () -> Unit)? = null,
    /** A renderer-owned control pinned at the rail's end, outside its scroll. */
    trailing: (@Composable () -> Unit)? = null,
) {
    // The op whose snippet carries ${input:...} parks here while its dialog shows.
    var pendingInput by remember { mutableStateOf<JsonObject?>(null) }

    fun applyEdit(snippet: String, placement: String, input: String?) {
        val v = value()
        val edit = ToolbarEdit(v.text, v.selection.start, v.selection.end)
        val r = ToolbarEdits.applySnippet(
            edit, snippet, placement, input, localDate(), localTime())
        onValueChange(TextFieldValue(r.text, TextRange(r.selStart, r.selEnd)))
    }

    val runOp: (JsonObject) -> Unit = runOp@{ op ->
        // SPEC 17.4: a disabled/read-only editor's toolbar dispatches nothing.
        if (!enabled) return@runOp
        val tap = op.objOrNull("on_tap")
        val line = op.stringOr("line")
        when {
            tap != null -> dispatch(tap)
            line.isNotEmpty() -> {
                val v = value()
                ToolbarEdits.lineOp(line, ToolbarEdit(v.text, v.selection.start, v.selection.end))
                    ?.let { onValueChange(TextFieldValue(it.text, TextRange(it.selStart, it.selEnd))) }
            }
            "snippet" in op -> {
                val snippet = op.stringOr("snippet")
                if (ToolbarEdits.needsInput(snippet)) pendingInput = op
                else applyEdit(snippet, op.stringOr("placement"), null)
            }
            // §17.7: the nested command is passed verbatim; Emacs allowlists it.
            "command" in op -> op.stringOr("command").takeIf { it.isNotEmpty() }?.let(onCommand)
        }
    }

    Surface(tonalElevation = 1.dp, shadowElevation = 0.dp, modifier = Modifier.fillMaxWidth()) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            leading?.invoke()
            Row(
                modifier = Modifier.weight(1f).horizontalScroll(rememberScrollState())
                    .padding(horizontal = 4.dp, vertical = 2.dp),
                horizontalArrangement = Arrangement.spacedBy(2.dp),
                verticalAlignment = Alignment.CenterVertically) {
                for (item in items) ToolbarItem(item, enabled, runOp)
            }
            trailing?.invoke()
        }
    }

    pendingInput?.let { op ->
        val snippet = op.stringOr("snippet")
        SnippetInputDialog(
            prompt = ToolbarEdits.inputPrompt(snippet),
            onDismiss = { pendingInput = null },
            onConfirm = { entry ->
                pendingInput = null
                applyEdit(snippet, op.stringOr("placement"), entry)
            })
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ToolbarItem(item: JsonObject, enabled: Boolean, runOp: (JsonObject) -> Unit) {
    val icon = item.stringOr("icon")
    val label = item.stringOr("label")
    val accessible = friendlyMaterialToolbarLabel(label, icon)
    val menu = item.arrOrNull("menu")
    val longPress = item.objOrNull("long_press")
    val longPressMenu = longPress?.arrOrNull("menu")
    when {
        menu != null -> {
            var expanded by remember { mutableStateOf(false) }
            Box {
                ToolbarChip(icon, label, accessible, enabled) { expanded = true }
                ToolbarDropdownMenu(menu, expanded, onDismiss = { expanded = false }, runOp = runOp)
            }
        }
        longPressMenu != null -> {
            val haptic = LocalHapticFeedback.current
            var expanded by remember { mutableStateOf(false) }
            Box {
                Surface(
                    shape = MaterialTheme.shapes.small,
                    tonalElevation = 1.dp,
                    modifier = Modifier
                        .semantics { contentDescription = accessible }
                        .combinedClickable(
                            enabled = enabled,
                            onLongClickLabel = "Alternate $accessible",
                            onClick = { runOp(item) },
                            onLongClick = {
                                haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                                expanded = true
                            })) {
                    ToolbarInner(icon, label)
                }
                ToolbarDropdownMenu(longPressMenu, expanded, onDismiss = { expanded = false }, runOp = runOp)
            }
        }
        longPress != null -> {
            val haptic = LocalHapticFeedback.current
            Surface(
                shape = MaterialTheme.shapes.small,
                tonalElevation = 1.dp,
                modifier = Modifier
                    .semantics { contentDescription = accessible }
                    .combinedClickable(
                        enabled = enabled,
                        onLongClickLabel = "Alternate $accessible",
                        onClick = { runOp(item) },
                        onLongClick = {
                            haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                            runOp(longPress)
                        })) {
                ToolbarInner(icon, label)
            }
        }
        else -> ToolbarChip(icon, label, accessible, enabled) { runOp(item) }
    }
}

@Composable
private fun ToolbarDropdownMenu(
    menu: JsonArray,
    expanded: Boolean,
    onDismiss: () -> Unit,
    runOp: (JsonObject) -> Unit,
) {
    DropdownMenu(expanded = expanded, onDismissRequest = onDismiss) {
        for (i in 0 until menu.size) {
            val sub = menu[i] as? JsonObject ?: continue
            val subIcon = sub.stringOr("icon")
            val subLabel = sub.stringOr("label")
            DropdownMenuItem(
                leadingIcon = subIcon.takeIf { it.isNotEmpty() }?.let { name ->
                    { Icon(IconMap.get(name), contentDescription = null, modifier = Modifier.size(18.dp)) }
                },
                text = { Text(subLabel.ifEmpty { friendlyMaterialToolbarLabel("", subIcon) }) },
                onClick = { onDismiss(); runOp(sub) })
        }
    }
}

@Composable
private fun ToolbarChip(
    icon: String,
    label: String,
    accessible: String,
    enabled: Boolean,
    onClick: () -> Unit,
) {
    Surface(
        shape = MaterialTheme.shapes.small,
        tonalElevation = 1.dp,
        modifier = Modifier
            .semantics { contentDescription = accessible }
            .clickable(enabled = enabled, onClick = onClick)) {
        ToolbarInner(icon, label)
    }
}

@Composable
private fun ToolbarInner(icon: String, label: String) {
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier.padding(horizontal = if (label.isEmpty()) 10.dp else 12.dp, vertical = 8.dp)) {
        if (icon.isNotEmpty()) {
            Icon(IconMap.get(icon), contentDescription = null,
                modifier = Modifier.size(18.dp))
            if (label.isNotEmpty()) Spacer(Modifier.width(4.dp))
        }
        if (label.isNotEmpty()) Text(label, style = MaterialTheme.typography.labelSmall)
    }
}

private fun friendlyMaterialToolbarLabel(label: String, icon: String): String {
    if (label.isNotEmpty()) return label
    return when (icon) {
        "format_bold" -> "Bold"
        "format_italic" -> "Italic"
        "format_underlined" -> "Underline"
        "format_strikethrough" -> "Strikethrough"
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

/** SPEC 17.7: the one Companion-local dialog behind ${input:Prompt} — free
 * text only (preset choices are the app's `menu` items, not this). */
@Composable
private fun SnippetInputDialog(prompt: String, onDismiss: () -> Unit, onConfirm: (String) -> Unit) {
    var entry by remember { mutableStateOf("") }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(prompt) },
        text = {
            OutlinedTextField(
                value = entry, onValueChange = { entry = it },
                singleLine = true, modifier = Modifier.fillMaxWidth())
        },
        confirmButton = {
            TextButton(onClick = { if (entry.isNotBlank()) onConfirm(entry.trim()) },
                enabled = entry.isNotBlank()) { Text("OK") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } })
}
