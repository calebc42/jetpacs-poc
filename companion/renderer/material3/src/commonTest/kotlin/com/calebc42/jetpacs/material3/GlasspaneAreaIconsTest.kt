// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.material3

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.HelpOutline
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Verifies every Material icon offered in Glasspane's visual Area Icon Picker
 * (`glasspane-ui-area-icon-catalog` in `glasspane-ui.el`) resolves to a real
 * Material glyph in both Outlined and Filled variants rather than falling back
 * to `HelpOutline`.
 */
class GlasspaneAreaIconsTest {
    private fun findGlasspaneUiEl(): File? {
        var dir: File? = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir != null) {
            val sibling = File(dir, "glasspane/glasspane-ui.el")
            if (sibling.isFile) return sibling
            dir = dir.parentFile
        }
        return null
    }

    @Test
    fun areaPickerCatalogIconsResolveInOutlinedAndFilledVariants() {
        val uiFile = findGlasspaneUiEl() ?: return
        val source = uiFile.readText()
        val start = source.indexOf("(defconst glasspane-ui-area-icon-catalog")
        assertTrue("glasspane-ui-area-icon-catalog found in glasspane-ui.el", start >= 0)
        val end = source.indexOf("\"Categorized Material icon catalog", start)
        assertTrue("catalog docstring found", end > start)
        val block = source.substring(start, end)

        // Match triple entries `("icon_name" "Label" "keywords")`.
        val entryRegex = Regex("""\(\s*"([a-z0-9_]+)"\s+"[^"]+"\s+"[^"]+"\s*\)""")
        val icons = entryRegex.findAll(block).map { it.groupValues[1] }.toList()
        assertTrue("expected at least 80 icons in catalog, got ${icons.size}", icons.size >= 80)

        for (icon in icons + listOf(
            "format_color_reset", "search_off", "restart_alt", "upload_file",
            "rocket_launch", "star", "star_filled", "event_repeat", "bookmarks",
            "manage_search", "inventory_2", "folder_open", "archive", "tune",
        )) {
            assertNotEquals(
                "Catalog icon `$icon` fell back to HelpOutline",
                Icons.Outlined.HelpOutline,
                IconMap.get(icon),
            )
        }
        for (icon in icons) {
            assertNotEquals(
                "Filled catalog icon `${icon}_filled` fell back to HelpOutline",
                Icons.Outlined.HelpOutline,
                IconMap.get("${icon}_filled"),
            )
        }
    }
}
