// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion.host.icons

import androidx.compose.ui.graphics.vector.ImageVector
import com.calebc42.jetpacs.companion.host.HostLog
import com.calebc42.jetpacs.material3.IconMap
import java.nio.file.Files
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** A `.svg` file the platform's picker returned: its display name and bounded bytes. */
class PickedIconFile(val name: String, val bytes: ByteArray)

/**
 * The user's own SVG icons as both renderers see them: every change to [store]
 * parses the stored `.svg` files into [ImageVector]s and installs them in
 * [IconMap], so open surfaces and pickers recompose with the new glyphs
 * immediately. [onSync] notifies a READY Emacs session so pickers (such as
 * Glasspane's Area Icon Picker) can display a live "Your Icons" section.
 */
class UserIcons(
    val store: UserIconStore,
    private val log: HostLog? = null,
    var onSync: ((UserIconStore.Catalog) -> Unit)? = null,
) {
    data class BatchResult(
        val added: List<UserIconStore.Entry>,
        val failures: List<Pair<String, String>>,
    )

    private val _catalog = MutableStateFlow(UserIconStore.Catalog.Empty)
    val catalog: StateFlow<UserIconStore.Catalog> get() = _catalog

    private val _vectors = MutableStateFlow<Map<String, ImageVector>>(emptyMap())
    val vectors: StateFlow<Map<String, ImageVector>> get() = _vectors

    /** Read the store, install every valid vector in [IconMap], and notify [onSync]. */
    fun install(): Map<String, ImageVector> {
        val catalog = store.catalog()
        val loaded = LinkedHashMap<String, ImageVector>(catalog.icons.size)
        for (entry in catalog.icons) {
            val path = store.fileOf(entry)
            runCatching {
                val bytes = Files.readAllBytes(path)
                require(bytes.size <= UserIconStore.MAX_FILE_BYTES) { "exceeds size limit" }
                SvgIconParser.parse(bytes, entry.slug)
            }.onSuccess { vector ->
                loaded[entry.slug] = vector
            }.onFailure { err ->
                log?.w(TAG, "icon ${entry.file} did not load: ${err.message}")
            }
        }
        IconMap.installUserIcons(loaded)
        _vectors.value = loaded
        _catalog.value = catalog
        onSync?.invoke(catalog)
        return loaded
    }

    /** Add a single picked `.svg` file and refresh installed icons. */
    fun add(file: PickedIconFile): Result<UserIconStore.Entry> =
        runCatching { store.add(file.bytes, file.name).first }.also {
            if (it.isSuccess) install()
        }

    /** Add a batch of picked `.svg` files, installing once at the end. */
    fun addAll(files: List<PickedIconFile>): BatchResult {
        val added = ArrayList<UserIconStore.Entry>(files.size)
        val failures = ArrayList<Pair<String, String>>()
        for (file in files) {
            runCatching { store.add(file.bytes, file.name).first }
                .onSuccess { added += it }
                .onFailure { failures += file.name to (it.message ?: "could not read SVG") }
        }
        if (added.isNotEmpty()) install()
        return BatchResult(added = added, failures = failures)
    }

    /** Rename an installed icon's identifier (`slug`) and/or display name. */
    fun rename(oldSlug: String, newSlug: String, newName: String? = null): Result<UserIconStore.Entry> =
        runCatching { store.rename(oldSlug, newSlug, newName) }.also {
            if (it.isSuccess) install()
        }

    /** Remove [slug] from disk and [IconMap]. */
    fun remove(slug: String) {
        if (store.remove(slug)) install()
    }

    companion object {
        private const val TAG = "JetpacsIcons"

        /** Wire payload for `jetpacs.icons.sync`: `{"icons": [{"slug": ..., "name": ...}, ...]}`. */
        fun syncPayload(catalog: UserIconStore.Catalog): JsonObject = buildJsonObject {
            put(
                "icons",
                buildJsonArray {
                    for (entry in catalog.icons) {
                        add(
                            buildJsonObject {
                                put("slug", entry.slug)
                                put("name", entry.name)
                            },
                        )
                    }
                },
            )
        }
    }
}
