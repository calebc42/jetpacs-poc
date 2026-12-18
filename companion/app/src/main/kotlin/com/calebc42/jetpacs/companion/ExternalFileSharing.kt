// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion

import android.content.ClipData
import android.content.Context
import android.content.Intent
import androidx.core.content.FileProvider
import com.calebc42.ebp.wire.CapabilityCatalog
import com.calebc42.jetpacs.companion.host.integralLongOrNull
import com.calebc42.jetpacs.companion.host.stringOr
import com.calebc42.jetpacs.companion.host.stringOrNull
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.atomic.AtomicLong
import kotlinx.serialization.json.JsonObject

/**
 * Bounded staging and native Android chooser handoff for `file.stage` and
 * `file.open` capabilities.
 *
 * Files are written strictly inside `cacheDir/shared_files/`, which is the
 * sole subtree exposed by the unexported AndroidX [FileProvider]. Staged slots
 * older than 24 hours or pushing total cache usage above 128 MiB are pruned
 * automatically before each open.
 */
internal object ExternalFileSharing {
    private const val SHARED_SUBDIR = "shared_files"
    private const val STAGING_SUBDIR = ".staging"
    private const val MAX_CACHE_TOTAL_BYTES = 128L * 1024L * 1024L
    private const val STALE_AGE_MS = 24L * 60L * 60L * 1000L

    private val lock = Any()
    private val slotCounter = AtomicLong(0L)

    class Failure(val reason: String) : Exception(reason)

    fun stageChunk(context: Context, args: JsonObject) {
        stageChunkInRoot(sharedRoot(context), args)
    }

    internal fun stageChunkInRoot(
        root: File,
        args: JsonObject,
        nowMs: Long = System.currentTimeMillis(),
    ) {
        val id = args.stringOr("id")
        val offset = integralLongOrNull(args["offset"])
            ?: throw Failure("stage-offset-invalid")
        val chunk = decodeBase64(args.stringOr("data_base64"))
        if (offset < 0L || offset + chunk.size.toLong() > CapabilityCatalog.MAX_STAGED_FILE_BYTES) {
            throw Failure("file-too-large")
        }
        synchronized(lock) {
            pruneCacheLocked(root, nowMs)
            val stagingDir = File(root, STAGING_SUBDIR).apply { mkdirs() }
            val partFile = File(stagingDir, "${sha256Hex(id)}.part")
            if (offset == 0L) {
                FileOutputStream(partFile, false).use { it.write(chunk) }
            } else {
                if (!partFile.isFile || partFile.length() != offset) {
                    throw Failure("stage-offset-mismatch")
                }
                FileOutputStream(partFile, true).use { it.write(chunk) }
            }
            partFile.setLastModified(nowMs)
        }
    }

    fun openExternal(context: Context, args: JsonObject) {
        val name = sanitizeFileName(args.stringOr("name"))
        val mime = args.stringOr("mime")
        val mode = args.stringOr("mode", "view")
        val title = args.stringOrNull("title")?.takeIf { it.isNotEmpty() }
        val targetFile = materializeTargetFile(sharedRoot(context), name, args)
        val uri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            targetFile,
        )
        val clip = ClipData.newRawUri(name, uri)
        val inner = when (mode) {
            "view" -> Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime)
                clipData = clip
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            "send" -> Intent(Intent.ACTION_SEND).apply {
                type = mime
                putExtra(Intent.EXTRA_STREAM, uri)
                title?.let { putExtra(Intent.EXTRA_TITLE, it) }
                clipData = clip
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            else -> throw Failure("mode-invalid")
        }
        val chooser = Intent.createChooser(inner, title).apply {
            clipData = clip
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        context.startActivity(chooser)
    }

    internal fun materializeTargetFile(
        root: File,
        rawName: String,
        args: JsonObject,
        nowMs: Long = System.currentTimeMillis(),
    ): File {
        val name = sanitizeFileName(rawName)
        val inlineBase64 = args.stringOrNull("data_base64")
        val stagedId = args.stringOrNull("staged_id")
        if ((inlineBase64 != null) == (stagedId != null)) {
            throw Failure("source-ambiguous")
        }
        synchronized(lock) {
            pruneCacheLocked(root, nowMs)
            val slotDir = File(root, "slot-$nowMs-${slotCounter.incrementAndGet()}").apply {
                mkdirs()
            }
            val target = File(slotDir, name)
            if (target.canonicalFile.parentFile != slotDir.canonicalFile) {
                slotDir.deleteRecursively()
                throw Failure("invalid-filename")
            }
            if (inlineBase64 != null) {
                val bytes = decodeBase64(inlineBase64)
                FileOutputStream(target, false).use { it.write(bytes) }
            } else {
                val stagingDir = File(root, STAGING_SUBDIR)
                val partFile = File(stagingDir, "${sha256Hex(requireNotNull(stagedId))}.part")
                if (!partFile.isFile) {
                    slotDir.deleteRecursively()
                    throw Failure("staged-file-missing")
                }
                if (!partFile.renameTo(target)) {
                    partFile.copyTo(target, overwrite = true)
                    partFile.delete()
                }
            }
            target.setLastModified(nowMs)
            slotDir.setLastModified(nowMs)
            pruneCacheLocked(root, nowMs, preserve = slotDir)
            return target
        }
    }

    internal fun sanitizeFileName(name: String): String {
        if (name.isEmpty() ||
            name.toByteArray(Charsets.UTF_8).size > 255 ||
            name == "." ||
            name == ".." ||
            '/' in name ||
            '\\' in name ||
            '\u0000' in name
        ) {
            throw Failure("invalid-filename")
        }
        return name
    }

    private fun decodeBase64(encoded: String): ByteArray = try {
        Base64.getDecoder().decode(encoded)
    } catch (_: IllegalArgumentException) {
        throw Failure("invalid-base64")
    }

    private fun sharedRoot(context: Context): File =
        File(context.cacheDir, SHARED_SUBDIR).apply { mkdirs() }

    private fun sha256Hex(input: String): String =
        MessageDigest.getInstance("SHA-256")
            .digest(input.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }

    internal fun pruneCacheLocked(
        root: File,
        nowMs: Long = System.currentTimeMillis(),
        maxTotalBytes: Long = MAX_CACHE_TOTAL_BYTES,
        preserve: File? = null,
    ) {
        if (!root.isDirectory) return
        val stagingDir = File(root, STAGING_SUBDIR)
        stagingDir.listFiles()?.forEach { part ->
            if (nowMs - part.lastModified() > STALE_AGE_MS) {
                part.delete()
            }
        }
        val slots = root.listFiles()
            ?.filter { it.name != STAGING_SUBDIR }
            .orEmpty()
        val surviving = ArrayList<Pair<File, Long>>()
        for (slot in slots) {
            if (preserve != null && slot == preserve) {
                surviving += slot to treeBytes(slot)
                continue
            }
            if (nowMs - slot.lastModified() > STALE_AGE_MS) {
                slot.deleteRecursively()
            } else {
                surviving += slot to treeBytes(slot)
            }
        }
        var total = surviving.sumOf { it.second } + treeBytes(stagingDir)
        if (total <= maxTotalBytes) return
        val evictable = surviving
            .filter { preserve == null || it.first != preserve }
            .sortedBy { it.first.lastModified() }
        for ((slot, bytes) in evictable) {
            if (total <= maxTotalBytes) break
            if (slot.deleteRecursively()) {
                total -= bytes
            }
        }
    }

    private fun treeBytes(file: File): Long {
        if (!file.exists()) return 0L
        if (file.isFile) return file.length()
        return file.walkTopDown().filter(File::isFile).sumOf(File::length)
    }
}
