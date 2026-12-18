// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class OverlayWindowPolicyTest {

    @Test
    fun overlayShowsOnlyWhenBackgroundedPermittedEnabledAndPresenting() {
        assertTrue(
            shouldShowSystemOverlay(
                activityVisible = false,
                overlayEnabled = true,
                canDrawOverlays = true,
                hasDialog = true,
                hasPieMenu = false,
                hasConfirm = false,
            ),
        )
        assertTrue(
            shouldShowSystemOverlay(
                activityVisible = false,
                overlayEnabled = true,
                canDrawOverlays = true,
                hasDialog = false,
                hasPieMenu = true,
                hasConfirm = false,
            ),
        )
        assertTrue(
            shouldShowSystemOverlay(
                activityVisible = false,
                overlayEnabled = true,
                canDrawOverlays = true,
                hasDialog = false,
                hasPieMenu = false,
                hasConfirm = true,
            ),
        )
    }

    @Test
    fun overlayHidesImmediatelyWhenActivityVisibleOrToggleOffOrPermissionMissingOrIdle() {
        // Activity visible -> MainActivity renders overlays directly; system overlay must detach.
        assertFalse(
            shouldShowSystemOverlay(
                activityVisible = true,
                overlayEnabled = true,
                canDrawOverlays = true,
                hasDialog = true,
                hasPieMenu = true,
                hasConfirm = true,
            ),
        )
        // User toggled off in Jetpacs Settings -> suppressed even when permission is granted.
        assertFalse(
            shouldShowSystemOverlay(
                activityVisible = false,
                overlayEnabled = false,
                canDrawOverlays = true,
                hasDialog = true,
                hasPieMenu = false,
                hasConfirm = false,
            ),
        )
        // OS permission not granted -> never attempt WindowManager addView.
        assertFalse(
            shouldShowSystemOverlay(
                activityVisible = false,
                overlayEnabled = true,
                canDrawOverlays = false,
                hasDialog = true,
                hasPieMenu = false,
                hasConfirm = false,
            ),
        )
        // Nothing active -> no persistent HUD window ever remains attached.
        assertFalse(
            shouldShowSystemOverlay(
                activityVisible = false,
                overlayEnabled = true,
                canDrawOverlays = true,
                hasDialog = false,
                hasPieMenu = false,
                hasConfirm = false,
            ),
        )
    }
}
