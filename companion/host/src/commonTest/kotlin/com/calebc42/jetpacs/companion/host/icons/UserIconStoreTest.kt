// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion.host.icons

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.HelpOutline
import androidx.compose.material.icons.outlined.Home
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.VectorGroup
import androidx.compose.ui.graphics.vector.VectorPath
import com.calebc42.jetpacs.material3.IconMap
import java.nio.file.Files
import java.nio.file.Path
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class UserIconStoreTest {
    private val directory: Path = Files.createTempDirectory("jetpacs-icons")
    private val store = UserIconStore(directory)

    @After
    fun cleanUp() {
        IconMap.installUserIcons(emptyMap())
        Files.walk(directory).sorted(Comparator.reverseOrder()).forEach(Files::delete)
    }

    @Test
    fun parsesFilledAndMaterialSymbolsNegativeViewBoxSvgs() {
        val materialSymbolSvg = """
            <svg xmlns="http://www.w3.org/2000/svg" height="24px" viewBox="0 -960 960 960" width="24px" fill="#e8eaed">
              <path fill-rule="evenodd" d="M240-200h120v-240h240v240h120v-360L480-740 240-560v360Z"/>
            </svg>
        """.trimIndent().toByteArray()

        val vector = SvgIconParser.parse(materialSymbolSvg, "cabin_symbol")
        assertEquals(960f, vector.viewportWidth, 0.01f)
        assertEquals(960f, vector.viewportHeight, 0.01f)

        // Non-zero viewBox minY (-960) wraps content in a translating VectorGroup (+960).
        val translatedGroup = vector.root.single() as VectorGroup
        assertEquals(0f, translatedGroup.translationX, 0.01f)
        assertEquals(960f, translatedGroup.translationY, 0.01f)
        val path = translatedGroup.single() as VectorPath
        assertEquals(PathFillType.EvenOdd, path.pathFillType)
        assertTrue(path.fill != null)
        assertNull(path.stroke)
    }

    @Test
    fun parsesStrokedLucideAndTablerSvgsSkippingInvisibleBoundingBoxes() {
        val strokedSvg = """
            <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24"
                 fill="none" stroke="currentColor" stroke-width="2"
                 stroke-linecap="round" stroke-linejoin="round">
              <path stroke="none" d="M0 0h24v24H0z" fill="none"/>
              <g transform="translate(1, 2)">
                <circle cx="11" cy="10" r="8"/>
                <rect x="4" y="4" width="6" height="4" rx="1"/>
                <line x1="20" y1="20" x2="16.65" y2="16.65" style="stroke-width:2.5;opacity:0.8"/>
                <polyline points="8 10 11 13 15 9"/>
              </g>
            </svg>
        """.trimIndent().toByteArray()

        val vector = SvgIconParser.parse(strokedSvg, "search_custom")
        // Invisible Tabler bounding-box path is skipped; only the <g> with 4 shapes is emitted.
        val group = vector.root.single() as VectorGroup
        assertEquals(1f, group.translationX, 0.01f)
        assertEquals(2f, group.translationY, 0.01f)
        assertEquals(4, group.size)
        val circlePath = group.first() as VectorPath
        assertNull(circlePath.fill)
        assertTrue(circlePath.stroke != null)
        assertEquals(2f, circlePath.strokeLineWidth, 0.01f)
        assertEquals(StrokeCap.Round, circlePath.strokeLineCap)
        assertEquals(StrokeJoin.Round, circlePath.strokeLineJoin)
    }

    @Test
    fun refusesDoctypeEntitiesMalformedAndEmptySvgsBeforeWriting() {
        val xxeSvg = """
            <!DOCTYPE svg [<!ENTITY xxe SYSTEM "file:///etc/passwd">]>
            <svg viewBox="0 0 24 24"><path d="M0 0h10v10z"/></svg>
        """.trimIndent().toByteArray()
        assertThrows(IllegalArgumentException::class.java) {
            store.add(xxeSvg, "evil.svg")
        }
        assertThrows(IllegalArgumentException::class.java) {
            store.add("<svg viewBox='0 0 24 24'></svg>".toByteArray(), "empty.svg")
        }
        assertThrows(IllegalArgumentException::class.java) {
            store.add("not xml".toByteArray(), "junk.svg")
        }
        assertThrows(IllegalArgumentException::class.java) {
            store.add(ByteArray(UserIconStore.MAX_FILE_BYTES + 1), "huge.svg")
        }
        assertFalse(Files.exists(directory.resolve(UserIconStore.MANIFEST)))
    }

    @Test
    fun storePersistsRenamesReplacesAndInstallsIntoIconMap() {
        var synced: UserIconStore.Catalog? = null
        val userIcons = UserIcons(store, onSync = { synced = it })

        val added = userIcons.add(
            PickedIconFile(
                "Obsidian-Vault.svg",
                "<svg viewBox='0 0 24 24'><polygon points='12,2 20,9 16,22 6,20 4,8'/></svg>".toByteArray(),
            ),
        ).getOrThrow()
        assertEquals("obsidian_vault", added.slug)
        assertEquals("Obsidian Vault", added.name)

        // Installed in IconMap under both `slug` and `${slug}_filled` fallback!
        val vector = IconMap.get("obsidian_vault")
        assertNotSame(Icons.Outlined.HelpOutline, vector)
        assertSame(vector, IconMap.get("obsidian_vault_filled"))

        // Sync payload carries slug + name for Emacs pickers.
        val payload = UserIcons.syncPayload(synced!!)
        val item = payload["icons"]!!.jsonArray.single().jsonObject
        assertEquals("obsidian_vault", item["slug"]!!.jsonPrimitive.content)
        assertEquals("Obsidian Vault", item["name"]!!.jsonPrimitive.content)

        // Rename to override built-in `home`, then remove to restore built-in `Icons.Outlined.Home`!
        val renamed = userIcons.rename("obsidian_vault", "home", "Custom Home").getOrThrow()
        assertEquals("home", renamed.slug)
        assertEquals("Custom Home", renamed.name)
        assertSame(userIcons.vectors.value["home"], IconMap.get("home"))
        assertNotSame(Icons.Outlined.Home, IconMap.get("home"))

        // Reloading from disk preserves the renamed catalog.
        assertEquals(store.catalog(), UserIconStore(directory).catalog())

        userIcons.remove("home")
        assertTrue(userIcons.catalog.value.icons.isEmpty())
        assertSame(Icons.Outlined.Home, IconMap.get("home"))
    }
}
