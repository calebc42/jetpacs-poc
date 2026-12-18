// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion.host.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.unit.dp
import com.calebc42.jetpacs.companion.host.icons.UserIconStore
import com.calebc42.jetpacs.companion.host.icons.UserIcons
import com.calebc42.jetpacs.material3.IconMap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * The Icons section of the Jetpacs Settings screen: twin to [FontSettings]
 * for bringing your own monochrome `.svg` icons (Lucide, Tabler, SimpleIcons,
 * Material Symbols, custom vectors). Installed icons appear immediately in
 * Area icon pickers and custom designs, and can be renamed to clean
 * `snake_case` identifiers (or to a built-in Material icon name to override it
 * device-wide).
 */
@Composable
fun IconSettings(icons: UserIcons, platform: HostUiPlatform) {
    val catalog by icons.catalog.collectAsState()
    val vectors by icons.vectors.collectAsState()
    val scope = rememberCoroutineScope()
    var notice by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    var editing by remember { mutableStateOf<UserIconStore.Entry?>(null) }

    val launchPicker = platform.rememberIconFilePicker { picked ->
        if (picked.isEmpty()) return@rememberIconFilePicker
        busy = true
        scope.launch {
            val batch = withContext(Dispatchers.IO) { icons.addAll(picked) }
            notice = iconBatchNotice(batch)
            busy = false
        }
    }

    Text("Icons", style = MaterialTheme.typography.titleSmall)
    Text(
        "Your own monochrome .svg icons, kept on this device. Pickers show them " +
            "under Your Icons, and designs name them by identifier; matching a " +
            "built-in icon's identifier replaces it everywhere.",
        style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )

    for (entry in catalog.icons) {
        val glyph = vectors[entry.slug] ?: IconMap.get(entry.slug)
        Row(
            modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Box(
                modifier = Modifier
                    .size(40.dp)
                    .clip(RoundedCornerShape(10.dp))
                    .background(MaterialTheme.colorScheme.secondaryContainer),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    imageVector = glyph,
                    contentDescription = entry.name,
                    modifier = Modifier.size(22.dp),
                    tint = MaterialTheme.colorScheme.onSecondaryContainer,
                )
            }
            Column(Modifier.weight(1f)) {
                Text(entry.name, style = MaterialTheme.typography.bodyLarge)
                Text(
                    "icon: ${entry.slug}",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            IconButton(
                enabled = !busy,
                onClick = { editing = entry },
            ) {
                Icon(Icons.Outlined.Edit, contentDescription = "Rename ${entry.name}")
            }
            IconButton(
                enabled = !busy,
                onClick = {
                    busy = true
                    scope.launch {
                        withContext(Dispatchers.IO) { icons.remove(entry.slug) }
                        notice = "Removed ${entry.name}"
                        busy = false
                    }
                },
            ) {
                Icon(Icons.Filled.Delete, contentDescription = "Remove ${entry.name}")
            }
        }
    }

    if (launchPicker != null) {
        TextButton(enabled = !busy, onClick = launchPicker) {
            Text("Add SVG icons (.svg)")
        }
    }
    notice?.let {
        Text(
            it,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }

    editing?.let { target ->
        RenameIconDialog(
            entry = target,
            busy = busy,
            onDismiss = { if (!busy) editing = null },
            onConfirm = { newName, newSlug ->
                busy = true
                scope.launch {
                    val result = withContext(Dispatchers.IO) {
                        icons.rename(target.slug, newSlug, newName)
                    }
                    result.fold(
                        onSuccess = { updated ->
                            notice = "Saved ${updated.name} (icon: ${updated.slug})"
                            editing = null
                        },
                        onFailure = { err ->
                            notice = "Could not rename: ${err.message ?: "invalid identifier"}"
                        },
                    )
                    busy = false
                }
            },
        )
    }
}

@Composable
private fun RenameIconDialog(
    entry: UserIconStore.Entry,
    busy: Boolean,
    onDismiss: () -> Unit,
    onConfirm: (newName: String, newSlug: String) -> Unit,
) {
    var name by remember(entry) { mutableStateOf(entry.name) }
    var slug by remember(entry) { mutableStateOf(entry.slug) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Edit icon") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                OutlinedTextField(
                    value = name,
                    onValueChange = { name = it },
                    label = { Text("Display name") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = slug,
                    onValueChange = { slug = it },
                    label = { Text("Identifier (snake_case)") },
                    supportingText = {
                        Text("Used in Area settings and designs (e.g. obsidian, guitar, home)")
                    },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(
                enabled = !busy && slug.isNotBlank(),
                onClick = { onConfirm(name, slug) },
            ) {
                Text("Save")
            }
        },
        dismissButton = {
            TextButton(enabled = !busy, onClick = onDismiss) {
                Text("Cancel")
            }
        },
    )
}

internal fun iconBatchNotice(batch: UserIcons.BatchResult): String = when {
    batch.added.size == 1 && batch.failures.isEmpty() -> {
        val entry = batch.added.single()
        "Added ${entry.name} (icon: ${entry.slug})."
    }
    batch.added.isNotEmpty() && batch.failures.isEmpty() -> {
        "Added ${batch.added.size} icons: " +
            batch.added.take(4).joinToString(", ") { it.slug } +
            if (batch.added.size > 4) "…" else "."
    }
    batch.added.isEmpty() && batch.failures.size == 1 -> {
        val (name, reason) = batch.failures.single()
        "Not added ($name): $reason"
    }
    batch.added.isEmpty() -> {
        val (firstName, firstReason) = batch.failures.first()
        "None added (${batch.failures.size} failed; $firstName: $firstReason)"
    }
    else -> {
        val (firstName, firstReason) = batch.failures.first()
        "Added ${batch.added.size}, skipped ${batch.failures.size} ($firstName: $firstReason)"
    }
}
