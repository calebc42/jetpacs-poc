// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import com.calebc42.jetpacs.companion.host.HostLog
import com.calebc42.jetpacs.companion.host.icons.PickedIconFile
import com.calebc42.jetpacs.companion.host.icons.UserIconStore
import com.calebc42.jetpacs.companion.host.icons.UserIcons
import java.io.File

/**
 * The Android half of the user's SVG icons: stored under the app's private
 * files directory (`icons/`), never on shared storage. Picked through the
 * system multi-document picker and bounded to one byte over [UserIconStore]'s
 * limit so oversized files are refused cleanly.
 */
internal object AndroidUserIcons {
    fun create(context: Context, log: HostLog): UserIcons =
        UserIcons(UserIconStore(File(context.applicationContext.filesDir, "icons").toPath()), log)

    /** MIME types Android providers report for `.svg` documents. */
    val pickerMimeTypes = arrayOf(
        "image/svg+xml",
        "text/xml",
        "application/xml",
        "application/octet-stream",
    )

    /** Read a picked document, bounded; null when it cannot be opened. */
    fun read(context: Context, uri: Uri): PickedIconFile? {
        val resolver = context.contentResolver
        val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0) else null
        } ?: uri.lastPathSegment ?: "icon.svg"
        val bytes = resolver.openInputStream(uri)?.use { it.readNBytes(UserIconStore.MAX_FILE_BYTES + 1) }
            ?: return null
        return PickedIconFile(name, bytes)
    }
}
