// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion

import com.calebc42.ebp.wire.SpecValidator
import java.io.ByteArrayInputStream
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ShareIntakeTest {
    @Test
    fun descriptorPassesContextlessRemoteActionValidation() {
        val descriptor = ShareIntake.descriptor()
        SpecValidator.validateContextlessRemoteAction(
            descriptor,
            "share.action",
            injectedMembers = setOf("mime", "text", "subject", "filename"),
        )
        assertEquals("jetpacs.share.intake", descriptor["action"]?.jsonPrimitive?.content)
        assertEquals("queue", descriptor["when_offline"]?.jsonPrimitive?.content)
    }

    @Test
    fun extractTextShareSanitizesNulsNormalizesNewlinesAndCapsMultiByteUtf8() {
        val payload = ShareIntake.extractTextShare(
            rawText = "Check this recipe:\r\nhttps://example.com/pancakes\u0000",
            rawSubject = "Classic\nButtermilk\tPancakes\u0000",
        )
        assertNotNull(payload)
        assertEquals("text/plain", payload!!.mime)
        assertEquals("Check this recipe:\nhttps://example.com/pancakes", payload.text)
        assertEquals("Classic Buttermilk Pancakes", payload.subject)

        // Multi-byte emoji (4 UTF-8 bytes each) must truncate strictly <= 32 KiB
        // without leaving broken surrogate halves.
        val repeatedEmoji = "🥞".repeat(10_000) // 40,000 UTF-8 bytes
        val capped = ShareIntake.extractTextShare(
            rawText = repeatedEmoji,
            rawSubject = "S".repeat(800),
        )
        assertNotNull(capped)
        val utf8Bytes = capped!!.text.toByteArray(Charsets.UTF_8)
        assertTrue(utf8Bytes.size <= ShareIntake.MAX_TEXT_BYTES)
        assertEquals(ShareIntake.MAX_TEXT_BYTES, utf8Bytes.size)
        assertFalse(Character.isHighSurrogate(capped.text.last()))
        assertEquals(ShareIntake.MAX_SUBJECT_CHARS, capped.subject?.length)

        assertNull(ShareIntake.extractTextShare("   \r\n\u0000  "))
        assertNull(ShareIntake.extractTextShare(null))
    }

    @Test
    fun normalizeMimeAcceptsOnlyAllowlistedShareTypes() {
        assertEquals("text/plain", ShareIntake.normalizeMime("text/plain; charset=utf-8"))
        assertEquals("text/x-vcard", ShareIntake.normalizeMime("TEXT/X-VCARD"))
        assertEquals("text/x-vcard", ShareIntake.normalizeMime("text/vcard;charset=UTF-8"))
        assertNull(ShareIntake.normalizeMime("*/*"))
        assertNull(ShareIntake.normalizeMime("text/*"))
        assertNull(ShareIntake.normalizeMime("application/octet-stream"))
        assertNull(ShareIntake.normalizeMime(null))
    }

    @Test
    fun uriGuardBlocksFileSchemeSelfProvidersAndDataDirSymlinks() {
        val ownPkg = "com.calebc42.jetpacs.companion"
        val ownUid = 10234
        val ownDataDir = "/data/user/0/com.calebc42.jetpacs.companion"

        // Valid external Contacts provider URI
        assertTrue(
            ShareIntake.isUriSafeForExternalRead(
                uriScheme = "content",
                uriAuthority = "com.android.contacts",
                ownPackageName = ownPkg,
                ownUid = ownUid,
                resolvedProviderPackage = "com.android.providers.contacts",
                resolvedProviderUid = 10012,
                resolvedFdCanonicalPath = "/data/user/0/com.android.providers.contacts/cache/share.vcf",
                ownDataDirCanonicalPath = ownDataDir,
            ),
        )

        // Reject file:// scheme (symlink file theft vector)
        assertFalse(
            ShareIntake.isUriSafeForExternalRead(
                uriScheme = "file",
                uriAuthority = "",
                ownPackageName = ownPkg,
                ownUid = ownUid,
                resolvedProviderPackage = null,
                resolvedProviderUid = null,
            ),
        )

        // Reject own FileProvider authority (confused-deputy vector)
        assertFalse(
            ShareIntake.isUriSafeForExternalRead(
                uriScheme = "content",
                uriAuthority = "$ownPkg.fileprovider",
                ownPackageName = ownPkg,
                ownUid = ownUid,
                resolvedProviderPackage = ownPkg,
                resolvedProviderUid = ownUid,
            ),
        )

        // Reject any custom authority resolving to our own UID
        assertFalse(
            ShareIntake.isUriSafeForExternalRead(
                uriScheme = "content",
                uriAuthority = "unusual.authority.name",
                ownPackageName = ownPkg,
                ownUid = ownUid,
                resolvedProviderPackage = "other.pkg.same.uid",
                resolvedProviderUid = ownUid,
            ),
        )

        // Reject authority with userinfo spoofing
        assertFalse(
            ShareIntake.isUriSafeForExternalRead(
                uriScheme = "content",
                uriAuthority = "attacker@com.android.contacts",
                ownPackageName = ownPkg,
                ownUid = ownUid,
                resolvedProviderPackage = null,
                resolvedProviderUid = null,
            ),
        )

        // Reject /proc/self/fd canonical path resolving inside our private dataDir
        assertFalse(
            ShareIntake.isUriSafeForExternalRead(
                uriScheme = "content",
                uriAuthority = "com.external.malicious.provider",
                ownPackageName = ownPkg,
                ownUid = ownUid,
                resolvedProviderPackage = "com.external.malicious",
                resolvedProviderUid = 10999,
                resolvedFdCanonicalPath = "$ownDataDir/databases/jetpacs.db",
                ownDataDirCanonicalPath = ownDataDir,
            ),
        )
    }

    @Test
    fun readBoundedVcardStreamValidatesFramingAndEnforcesSizeCap() {
        val validVcf = """
            BEGIN:VCARD
            VERSION:3.0
            FN:Ada Lovelace
            EMAIL:ada@example.org
            END:VCARD
        """.trimIndent()
        val parsed = ShareIntake.readBoundedVcardStream(
            ByteArrayInputStream(validVcf.toByteArray(Charsets.UTF_8)),
        )
        assertEquals(validVcf, parsed)

        // Reject arbitrary non-vCard file exfiltration content
        val sqliteBytes = "SQLite format 3\u0000secret token".toByteArray(Charsets.UTF_8)
        assertNull(ShareIntake.readBoundedVcardStream(ByteArrayInputStream(sqliteBytes)))

        // Reject oversized stream (> maxBytes)
        val oversized = "BEGIN:VCARD\nNOTE:" + "A".repeat(1024) + "\nEND:VCARD"
        assertNull(
            ShareIntake.readBoundedVcardStream(
                ByteArrayInputStream(oversized.toByteArray(Charsets.UTF_8)),
                maxBytes = 256,
            ),
        )
    }

    @Test
    fun overlayPresentationRequiresBothPermissionAndUserToggle() {
        assertTrue(ShareIntake.shouldPresentAsOverlay(canDrawOverlays = true, overlayEnabled = true))
        assertFalse(ShareIntake.shouldPresentAsOverlay(canDrawOverlays = false, overlayEnabled = true))
        assertFalse(ShareIntake.shouldPresentAsOverlay(canDrawOverlays = true, overlayEnabled = false))
    }
}
