// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion.host

/** The receiver setting that installs the Elisp design runtime. */
object DesignRuntime {
    const val LABEL = "Elisp design runtime"

    /** Used only when no receiver preference has been saved. */
    const val DEFAULT_ENABLED = true
}

/** Ordered toggle transaction, split out so failure and reconnect are unit-testable. */
fun applyDesignRuntimeChange(
    current: Boolean,
    requested: Boolean,
    persist: (Boolean) -> Boolean,
    publish: (Boolean) -> Unit,
    closeActiveSession: () -> Unit,
): Boolean {
    if (current == requested) return true
    if (!persist(requested)) return false
    publish(requested)
    closeActiveSession()
    return true
}
