// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion.host.icons

import androidx.compose.ui.graphics.vector.ImageVector
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

/**
 * The user's own SVG icon files on this device: a private directory the host
 * owns holding one copy of each picked `.svg` file and a `manifest.json`
 * mapping clean `snake_case` slugs to display names and stored files.
 *
 * Receiver-owned presentation state, twin to `UserFontStore`: an Area icon
 * preference or design names an icon by its slug (`icon: obsidian`), and this
 * store says what that slug draws on this device. Naming an icon after a
 * built-in Material icon (`home`, `work`) replaces that glyph device-wide
 * until the custom icon is renamed or removed. Every write lands in a
 * temporary file and moves atomically into place, and every read is bounded.
 */
class UserIconStore(private val directory: Path) {
    @Serializable
    data class Entry(
        /** The bounded `snake_case` identifier designs and pickers name this icon by. */
        val slug: String,
        /** Friendly display label shown in settings and icon pickers. */
        val name: String,
        /** Stored `.svg` file name under [directory]. */
        val file: String,
    )

    /** Everything the manifest says, sorted by slug so two reads compare equal. */
    data class Catalog(
        val icons: List<Entry> = emptyList(),
    ) {
        fun icon(slug: String): Entry? = icons.firstOrNull { it.slug == slug }

        companion object {
            val Empty = Catalog()
        }
    }

    @Serializable
    private data class Manifest(
        val format: Int = FORMAT,
        val icons: List<Entry> = emptyList(),
    )

    private val lock = Any()
    private val json = Json { ignoreUnknownKeys = true; prettyPrint = true }

    /** The current catalog; an absent or unreadable manifest is empty, never an error. */
    fun catalog(): Catalog = synchronized(lock) { load().toCatalog() }

    /** Where [entry]'s SVG file lives. */
    fun fileOf(entry: Entry): Path = directory.resolve(entry.file)

    /**
     * Validate and store the SVG in [bytes]. Parses the vector up front so
     * malformed, empty, or non-vector files are refused before anything is
     * written to disk. Adding an icon whose slug already exists replaces its
     * stored SVG file cleanly.
     */
    fun add(
        bytes: ByteArray,
        sourceName: String?,
        explicitSlug: String? = null,
        explicitName: String? = null,
    ): Pair<Entry, ImageVector> {
        require(bytes.size <= MAX_FILE_BYTES) {
            "the file is larger than ${MAX_FILE_BYTES / 1024} KiB"
        }
        val stem = sourceStem(sourceName)
        val slug = normalizeSlug(explicitSlug ?: stem)
        val displayName = explicitName?.trim()?.takeIf { it.isNotEmpty() }?.take(MAX_NAME_CHARS)
            ?: humanizeStem(stem, slug)
        val vector = SvgIconParser.parse(bytes, slug)
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
            .take(6).joinToString("") { "%02x".format(it) }
        val fileName = "$slug-$digest.svg"

        synchronized(lock) {
            val manifest = load()
            val existing = manifest.icons.firstOrNull { it.slug == slug }
            require(existing != null || manifest.icons.size < MAX_ICONS) {
                "no room for another icon; remove one first ($MAX_ICONS at most)"
            }
            Files.createDirectories(directory)
            val temporary = directory.resolve("$fileName.tmp")
            Files.write(temporary, bytes)
            Files.move(
                temporary,
                directory.resolve(fileName),
                StandardCopyOption.REPLACE_EXISTING,
                StandardCopyOption.ATOMIC_MOVE,
            )
            val entry = Entry(
                slug = slug,
                name = if (explicitName != null) displayName else (existing?.name ?: displayName),
                file = fileName,
            )
            val updated = manifest.icons.filterNot { it.slug == slug } + entry
            save(manifest.copy(icons = updated.sortedBy { it.slug }))
            if (existing != null && existing.file != fileName) {
                deleteQuietly(directory.resolve(existing.file))
            }
            return entry to vector
        }
    }

    /**
     * Rename [oldSlug] to [newSlugRaw] (and optionally [newNameRaw]), keeping
     * its SVG file intact. Refuses collisions with a different installed icon.
     */
    fun rename(oldSlug: String, newSlugRaw: String, newNameRaw: String? = null): Entry =
        synchronized(lock) {
            val manifest = load()
            val current = manifest.icons.firstOrNull { it.slug == oldSlug }
                ?: throw IllegalArgumentException("no installed icon named $oldSlug")
            val newSlug = normalizeSlug(newSlugRaw)
            require(newSlug == oldSlug || manifest.icons.none { it.slug == newSlug }) {
                "an icon with identifier $newSlug is already installed"
            }
            val newName = newNameRaw?.trim()?.takeIf { it.isNotEmpty() }?.take(MAX_NAME_CHARS)
                ?: current.name
            val updatedEntry = current.copy(slug = newSlug, name = newName)
            val updatedList = manifest.icons.filterNot { it.slug == oldSlug } + updatedEntry
            save(manifest.copy(icons = updatedList.sortedBy { it.slug }))
            updatedEntry
        }

    /** Remove the icon [slug] and delete its stored SVG file. */
    fun remove(slug: String): Boolean = synchronized(lock) {
        val manifest = load()
        val entry = manifest.icons.firstOrNull { it.slug == slug } ?: return false
        save(manifest.copy(icons = manifest.icons - entry))
        deleteQuietly(directory.resolve(entry.file))
        true
    }

    private fun load(): Manifest {
        val file = directory.resolve(MANIFEST)
        if (!Files.isRegularFile(file) || Files.size(file) > MAX_MANIFEST_BYTES) return Manifest()
        return runCatching { json.decodeFromString<Manifest>(Files.readString(file)) }
            .getOrDefault(Manifest())
            .let { manifest ->
                if (manifest.format > FORMAT) return Manifest()
                manifest.copy(
                    icons = manifest.icons.filter { entry ->
                        isValidSlug(entry.slug) &&
                            entry.file.isNotBlank() &&
                            !entry.file.contains('/') &&
                            !entry.file.contains('\\') &&
                            Files.isRegularFile(directory.resolve(entry.file))
                    },
                )
            }
    }

    private fun save(manifest: Manifest) {
        Files.createDirectories(directory)
        val file = directory.resolve(MANIFEST)
        val temporary = directory.resolve("$MANIFEST.tmp")
        Files.writeString(temporary, json.encodeToString(manifest.copy(format = FORMAT)))
        Files.move(temporary, file, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
    }

    private fun Manifest.toCatalog(): Catalog = Catalog(
        icons = icons.sortedBy { it.slug },
    )

    private fun deleteQuietly(path: Path) {
        runCatching { Files.deleteIfExists(path) }
    }

    companion object {
        const val MANIFEST = "manifest.json"
        const val FORMAT = 1
        const val MAX_FILE_BYTES = 512 * 1024
        const val MAX_ICONS = 256
        const val MAX_SLUG_CHARS = 64
        const val MAX_NAME_CHARS = 64
        private const val MAX_MANIFEST_BYTES = 256 * 1024

        private val SLUG_SPLIT = Regex("[^a-z0-9]+")
        private val VALID_SLUG = Regex("^[a-z][a-z0-9_]*$")

        fun isValidSlug(slug: String): Boolean =
            slug.isNotEmpty() && slug.length <= MAX_SLUG_CHARS && VALID_SLUG.matches(slug)

        /** Normalize a file stem or user-typed identifier into `[a-z][a-z0-9_]*`. */
        fun normalizeSlug(raw: String): String {
            var cleaned = raw.trim().lowercase()
                .replace(SLUG_SPLIT, "_")
                .trim('_')
            require(cleaned.isNotEmpty()) { "icon identifier must contain letters or digits" }
            if (cleaned[0].isDigit()) {
                cleaned = "icon_$cleaned"
            }
            cleaned = cleaned.take(MAX_SLUG_CHARS).trimEnd('_')
            require(isValidSlug(cleaned)) { "invalid icon identifier: $raw" }
            return cleaned
        }

        private fun sourceStem(sourceName: String?): String {
            val base = sourceName?.substringAfterLast('/')?.substringAfterLast('\\')?.trim().orEmpty()
            val stem = if (base.contains('.')) base.substringBeforeLast('.') else base
            return stem.ifBlank { "custom_icon" }
        }

        private fun humanizeStem(stem: String, fallbackSlug: String): String {
            val words = stem.trim()
                .replace(Regex("[_\\-]+"), " ")
                .split(Regex("\\s+"))
                .filter { it.isNotEmpty() }
            if (words.isEmpty()) {
                return fallbackSlug.replace('_', ' ').replaceFirstChar { it.uppercase() }
            }
            return words.joinToString(" ") { word ->
                word.replaceFirstChar { if (it.isLowerCase()) it.titlecase() else it.toString() }
            }.take(MAX_NAME_CHARS)
        }
    }
}
