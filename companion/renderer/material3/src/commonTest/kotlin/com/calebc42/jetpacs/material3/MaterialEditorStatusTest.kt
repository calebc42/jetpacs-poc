// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.material3

import com.calebc42.ebp.renderer.model.EditorSyncPhase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class MaterialEditorStatusTest {
    @Test
    fun readyAndComposingProduceNoBlockingBannerToPreventTypingJitter() {
        assertNull(materialEditorBlockingStatusText(null, 0, 262_144))
        assertNull(materialEditorBlockingStatusText(EditorSyncPhase.READY, 0, 262_144))
        assertNull(materialEditorBlockingStatusText(EditorSyncPhase.COMPOSING, 0, 262_144))
    }

    @Test
    fun blockingPhasesAndByteLimitOverflowSurfaceExplicitUserCopy() {
        assertEquals(
            "Opening synchronized editor…",
            materialEditorBlockingStatusText(EditorSyncPhase.OPENING, 0, 262_144),
        )
        assertEquals(
            "Reconciling with Emacs…",
            materialEditorBlockingStatusText(EditorSyncPhase.AWAITING_RECONCILIATION, 0, 262_144),
        )
        assertEquals(
            "Editor changed remotely; restoring synchronized text…",
            materialEditorBlockingStatusText(EditorSyncPhase.STALE, 0, 262_144),
        )
        assertEquals(
            "Emacs is offline — synchronized editor is read-only",
            materialEditorBlockingStatusText(EditorSyncPhase.OFFLINE_READ_ONLY, 0, 262_144),
        )
        assertEquals(
            "Document reached maximum editor size (256 KB)",
            materialEditorBlockingStatusText(EditorSyncPhase.READY, 1, 262_144),
        )
    }
}
