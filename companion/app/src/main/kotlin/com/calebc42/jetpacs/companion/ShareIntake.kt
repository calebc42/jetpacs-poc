// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Process
import android.provider.OpenableColumns
import android.provider.Settings
import android.system.Os
import androidx.activity.ComponentActivity
import androidx.core.content.IntentCompat
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.InputStream
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * Sanitized scalar payload extracted from an inbound Android Share Sheet
 * `ACTION_SEND` intent, ready for contextless EBP delivery (`jetpacs.share.intake`).
 */
internal data class SanitizedSharePayload(
    val mime: String,
    val text: String,
    val subject: String? = null,
    val filename: String? = null,
) {
    fun toInjectedJson(): JsonObject = buildJsonObject {
        put("mime", mime)
        put("text", text)
        subject?.takeIf { it.isNotEmpty() }?.let { put("subject", it) }
        filename?.takeIf { it.isNotEmpty() }?.let { put("filename", it) }
    }
}

/**
 * Hardened trust-boundary validator and extractor for inbound Android Share
 * Sheet (`android.intent.action.SEND`) intents.
 *
 * Security invariants:
 * 1. Accepts strictly `Intent.ACTION_SEND` and narrow allowlisted MIME types
 *    (`text/plain`, `text/x-vcard`, `text/vcard`).
 * 2. Never extracts or forwards nested `Intent` parcelables (prevents Intent
 *    Redirection / confused-deputy privilege escalation).
 * 3. Bounds scalar `EXTRA_TEXT` to 32 KiB UTF-8 and `EXTRA_SUBJECT` to 512
 *    characters at valid Unicode code-point boundaries, stripping NULs.
 * 4. For `text/x-vcard` stream URIs: requires `content://` scheme, rejects
 *    authorities owned by this package or UID (including `${packageName}.fileprovider`),
 *    verifies `/proc/self/fd` canonical target when available lies outside
 *    `applicationInfo.dataDir`, bounds reads to 256 KiB, and requires valid
 *    `BEGIN:VCARD`..`END:VCARD` framing.
 */
internal object ShareIntake {
    const val ACTION_SHARE_INTAKE = "jetpacs.share.intake"
    const val MIME_TEXT_PLAIN = "text/plain"
    const val MIME_VCARD = "text/x-vcard"
    const val MIME_VCARD_ALT = "text/vcard"

    const val MAX_TEXT_BYTES = 32 * 1024
    const val MAX_VCARD_BYTES = 256 * 1024
    const val MAX_SUBJECT_CHARS = 512
    const val MAX_FILENAME_CHARS = 128
    const val SHARE_TTL_SECONDS = 86_400

    val SUPPORTED_MIMES = setOf(MIME_TEXT_PLAIN, MIME_VCARD, MIME_VCARD_ALT)

    fun descriptor(): JsonObject = buildJsonObject {
        put("action", ACTION_SHARE_INTAKE)
        put("when_offline", "queue")
        put("ttl_s", SHARE_TTL_SECONDS)
    }

    fun shouldPresentAsOverlay(
        canDrawOverlays: Boolean,
        overlayEnabled: Boolean,
    ): Boolean = canDrawOverlays && overlayEnabled

    fun normalizeMime(rawMime: String?): String? {
        val base = rawMime
            ?.substringBefore(';')
            ?.trim()
            ?.lowercase()
            ?.takeIf { it.isNotEmpty() }
            ?: return null
        return when (base) {
            MIME_TEXT_PLAIN -> MIME_TEXT_PLAIN
            MIME_VCARD, MIME_VCARD_ALT -> MIME_VCARD
            else -> null
        }
    }

    fun sanitizeScalar(input: CharSequence?): String =
        input?.toString()
            ?.replace("\u0000", "")
            ?.replace("\r\n", "\n")
            ?.replace('\r', '\n')
            .orEmpty()

    fun sanitizeSingleLine(input: CharSequence?, maxChars: Int): String? {
        val cleaned = sanitizeScalar(input)
            .replace('\n', ' ')
            .replace('\t', ' ')
            .trim()
        if (cleaned.isEmpty()) return null
        if (cleaned.length <= maxChars) return cleaned
        var end = maxChars
        if (end > 0 && Character.isHighSurrogate(cleaned[end - 1])) {
            end -= 1
        }
        return cleaned.substring(0, end).trimEnd()
    }

    /**
     * Truncate [input] to at most [maxBytes] UTF-8 bytes without splitting a
     * Unicode surrogate pair or multi-byte code point.
     */
    fun truncateUtf8(input: String, maxBytes: Int): String {
        if (maxBytes <= 0 || input.isEmpty()) return ""
        val encoded = input.toByteArray(Charsets.UTF_8)
        if (encoded.size <= maxBytes) return input
        var used = 0
        var idx = 0
        while (idx < input.length) {
            val cp = input.codePointAt(idx)
            val cpBytes = when {
                cp <= 0x7F -> 1
                cp <= 0x7FF -> 2
                cp <= 0xFFFF -> 3
                else -> 4
            }
            if (used + cpBytes > maxBytes) break
            used += cpBytes
            idx += Character.charCount(cp)
        }
        return input.substring(0, idx)
    }

    fun extractTextShare(
        rawText: CharSequence?,
        rawSubject: CharSequence? = null,
    ): SanitizedSharePayload? {
        val cleaned = sanitizeScalar(rawText).trim()
        if (cleaned.isEmpty()) return null
        val bounded = truncateUtf8(cleaned, MAX_TEXT_BYTES)
        if (bounded.isBlank()) return null
        val subject = sanitizeSingleLine(rawSubject, MAX_SUBJECT_CHARS)
        return SanitizedSharePayload(
            mime = MIME_TEXT_PLAIN,
            text = bounded,
            subject = subject,
        )
    }

    /**
     * Pure confused-deputy & file-exfiltration guard for inbound `content://` URIs.
     */
    fun isUriSafeForExternalRead(
        uriScheme: String?,
        uriAuthority: String?,
        ownPackageName: String,
        ownUid: Int,
        resolvedProviderPackage: String?,
        resolvedProviderUid: Int?,
        resolvedFdCanonicalPath: String? = null,
        ownDataDirCanonicalPath: String? = null,
    ): Boolean {
        if (uriScheme?.lowercase() != "content") return false
        val authority = uriAuthority?.trim()?.takeIf { it.isNotEmpty() } ?: return false
        if ('@' in authority || '/' in authority || '\\' in authority || '\u0000' in authority) {
            return false
        }
        if (authority.equals(ownPackageName, ignoreCase = true) ||
            authority.equals("$ownPackageName.fileprovider", ignoreCase = true) ||
            authority.startsWith("$ownPackageName.", ignoreCase = true)
        ) {
            return false
        }
        if (resolvedProviderPackage != null &&
            resolvedProviderPackage.equals(ownPackageName, ignoreCase = true)
        ) {
            return false
        }
        if (resolvedProviderUid != null && resolvedProviderUid == ownUid) {
            return false
        }
        if (resolvedFdCanonicalPath != null && ownDataDirCanonicalPath != null) {
            val normDataDir = ownDataDirCanonicalPath.trimEnd('/')
            if (resolvedFdCanonicalPath == normDataDir ||
                resolvedFdCanonicalPath.startsWith("$normDataDir/")
            ) {
                return false
            }
        }
        return true
    }

    /**
     * Read at most [maxBytes] UTF-8 bytes from [stream] and verify vCard framing.
     */
    fun readBoundedVcardStream(
        stream: InputStream,
        maxBytes: Int = MAX_VCARD_BYTES,
    ): String? {
        if (maxBytes <= 0) return null
        val out = ByteArrayOutputStream(minOf(maxBytes, 8192))
        val buffer = ByteArray(4096)
        var total = 0
        while (true) {
            val read = stream.read(buffer)
            if (read < 0) break
            total += read
            if (total > maxBytes) return null
            out.write(buffer, 0, read)
        }
        val decoded = sanitizeScalar(out.toString(Charsets.UTF_8.name())).trim()
        return decoded.takeIf(::looksLikeVcard)
    }

    internal fun looksLikeVcard(text: String): Boolean {
        if (text.isEmpty()) return false
        val upper = text.uppercase()
        return upper.contains("BEGIN:VCARD") && upper.contains("END:VCARD")
    }

    fun consume(context: Context, intent: Intent?): SanitizedSharePayload? {
        if (intent?.action != Intent.ACTION_SEND) return null
        val mime = normalizeMime(intent.type) ?: return null
        val subject = runCatching {
            intent.getCharSequenceExtra(Intent.EXTRA_SUBJECT)
                ?: intent.getCharSequenceExtra(Intent.EXTRA_TITLE)
        }.getOrNull()

        return when (mime) {
            MIME_TEXT_PLAIN -> {
                val rawText = runCatching {
                    intent.getCharSequenceExtra(Intent.EXTRA_TEXT)
                }.getOrNull()
                extractTextShare(rawText, subject)
            }
            MIME_VCARD -> consumeVcard(context, intent, subject)
            else -> null
        }
    }

    private fun consumeVcard(
        context: Context,
        intent: Intent,
        rawSubject: CharSequence?,
    ): SanitizedSharePayload? {
        val subject = sanitizeSingleLine(rawSubject, MAX_SUBJECT_CHARS)
        val inlineText = runCatching {
            intent.getCharSequenceExtra(Intent.EXTRA_TEXT)
        }.getOrNull()?.let(::sanitizeScalar)?.trim()
        if (inlineText != null &&
            inlineText.toByteArray(Charsets.UTF_8).size <= MAX_VCARD_BYTES &&
            looksLikeVcard(inlineText)
        ) {
            return SanitizedSharePayload(
                mime = MIME_VCARD,
                text = inlineText,
                subject = subject,
            )
        }

        val uri = extractSharedUri(intent) ?: return null
        val authority = uri.authority ?: return null
        val ownPkg = context.packageName
        val ownUid = Process.myUid()
        val providerInfo = runCatching {
            context.packageManager.resolveContentProvider(authority, 0)
        }.getOrNull()

        if (!isUriSafeForExternalRead(
                uriScheme = uri.scheme,
                uriAuthority = authority,
                ownPackageName = ownPkg,
                ownUid = ownUid,
                resolvedProviderPackage = providerInfo?.packageName,
                resolvedProviderUid = providerInfo?.applicationInfo?.uid,
            )
        ) {
            return null
        }

        val ownDataDirCanonical = runCatching {
            File(context.applicationInfo.dataDir).canonicalPath
        }.getOrNull()

        val text = runCatching {
            context.contentResolver.openFileDescriptor(uri, "r")?.use { pfd ->
                val fdTarget = runCatching {
                    File(Os.readlink("/proc/self/fd/${pfd.fd}")).canonicalPath
                }.getOrNull()
                if (!isUriSafeForExternalRead(
                        uriScheme = uri.scheme,
                        uriAuthority = authority,
                        ownPackageName = ownPkg,
                        ownUid = ownUid,
                        resolvedProviderPackage = providerInfo?.packageName,
                        resolvedProviderUid = providerInfo?.applicationInfo?.uid,
                        resolvedFdCanonicalPath = fdTarget,
                        ownDataDirCanonicalPath = ownDataDirCanonical,
                    )
                ) {
                    return@use null
                }
                FileInputStream(pfd.fileDescriptor).use { input ->
                    readBoundedVcardStream(input, MAX_VCARD_BYTES)
                }
            }
        }.getOrNull() ?: return null

        val displayName = queryDisplayName(context, uri)
        return SanitizedSharePayload(
            mime = MIME_VCARD,
            text = text,
            subject = subject,
            filename = displayName,
        )
    }

    private fun extractSharedUri(intent: Intent): Uri? = runCatching {
        intent.clipData
            ?.takeIf { it.itemCount > 0 }
            ?.getItemAt(0)
            ?.uri
            ?: IntentCompat.getParcelableExtra(intent, Intent.EXTRA_STREAM, Uri::class.java)
    }.getOrNull()

    private fun queryDisplayName(context: Context, uri: Uri): String? = runCatching {
        context.contentResolver.query(
            uri,
            arrayOf(OpenableColumns.DISPLAY_NAME),
            null,
            null,
            null,
        )?.use { cursor ->
            if (!cursor.moveToFirst()) return@use null
            val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            if (idx < 0) return@use null
            sanitizeSingleLine(cursor.getString(idx), MAX_FILENAME_CHARS)
        }
    }.getOrNull()
}

/**
 * Narrow, single-purpose Android Share Sheet entrypoint (`ACTION_SEND`).
 *
 * Extracts a sanitized scalar payload via [ShareIntake], dispatches
 * `jetpacs.share.intake` through [JetpacsApplication.bridge], and finishes
 * immediately so background overlay sheets (`SYSTEM_ALERT_WINDOW`) can appear
 * right over the sharing app when granted — or foregrounds [MainActivity] when
 * overlay popups are unavailable.
 */
class ShareIntakeActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        handleShareIntent(intent)
        setIntent(Intent())
        finish()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleShareIntent(intent)
        setIntent(Intent())
        finish()
    }

    private fun handleShareIntent(incoming: Intent?) {
        val app = application as? JetpacsApplication ?: return
        val payload = ShareIntake.consume(this, incoming) ?: return
        EngineFlavor.enableBridge(this)
        EngineFlavor.onCompanionLaunched(this)
        app.bridge.dispatchPlatformAction(
            ShareIntake.descriptor(),
            payload.toInjectedJson(),
        )
        val overlayReady = ShareIntake.shouldPresentAsOverlay(
            canDrawOverlays = Settings.canDrawOverlays(this),
            overlayEnabled = app.overlayController?.overlayEnabled?.value == true,
        )
        if (!overlayReady) {
            startActivity(
                Intent(this, MainActivity::class.java).addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP or
                        Intent.FLAG_ACTIVITY_CLEAR_TOP,
                ),
            )
        }
    }
}
