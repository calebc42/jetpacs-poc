// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion

import android.content.Context
import com.calebc42.jetpacs.companion.host.DesignRuntime

/** Device-global, receiver-owned persistence for the Elisp design runtime. */
internal object ElispDesignRuntime {
    const val LABEL = DesignRuntime.LABEL
    // Keep the original storage names so explicit choices survive promotion.
    private const val PREFERENCES = "jetpacs_experiments"
    private const val ENABLED = "elisp_design_runtime_enabled"

    fun isEnabled(context: Context): Boolean = context.applicationContext
        .getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
        .getBoolean(ENABLED, DesignRuntime.DEFAULT_ENABLED)

    /** Synchronous persistence is intentional: publication and reconnect follow it. */
    fun persist(context: Context, enabled: Boolean): Boolean =
        context.applicationContext
            .getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(ENABLED, enabled)
            .commit()
}
