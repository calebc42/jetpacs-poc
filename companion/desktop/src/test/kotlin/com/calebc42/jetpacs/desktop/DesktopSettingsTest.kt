// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.desktop

import java.nio.file.Files
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class DesktopSettingsTest {
    @get:Rule
    val temporary = TemporaryFolder()

    @Test
    fun designDefaultsOnAndPreservesLegacyChoicesAcrossRecreation() {
        val file = temporary.root.toPath().resolve("settings.properties")
        assertTrue(DesktopSettings(file).designRuntimeEnabled)
        Files.writeString(file, "completion_narrowing=contains\n")
        assertTrue(DesktopSettings(file).designRuntimeEnabled)
        Files.writeString(file, "elisp_design_runtime_enabled=false\n")
        assertFalse(DesktopSettings(file).designRuntimeEnabled)
        assertTrue(DesktopSettings(file).persistDesignRuntimeEnabled(true))
        assertTrue(DesktopSettings(file).designRuntimeEnabled)
        assertTrue(DesktopSettings(file).persistDesignRuntimeEnabled(false))
        assertFalse(DesktopSettings(file).designRuntimeEnabled)
    }
}
