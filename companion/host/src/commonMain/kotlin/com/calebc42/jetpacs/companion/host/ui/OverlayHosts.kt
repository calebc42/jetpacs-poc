// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion.host.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.key
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.calebc42.jetpacs.companion.host.CompanionPresentation
import com.calebc42.jetpacs.companion.host.DeviceBridge
import com.calebc42.jetpacs.material3.IconMap
import com.calebc42.jetpacs.material3.LocalInSystemOverlay
import com.calebc42.jetpacs.material3.PieMenuSurface
import com.calebc42.jetpacs.material3.RenderDialogRoot
import com.calebc42.jetpacs.material3.RenderPieMenu
import com.calebc42.jetpacs.renderer.jetpacs.jetpacsDialogChrome
import kotlinx.coroutines.flow.StateFlow
import kotlinx.serialization.json.JsonObject

/**
 * SPEC 14.1 `confirm`: the user confirms BEFORE the event is created.
 * Its own host for the same reason the others have theirs — a parked
 * confirmation must not recompose the surface tree.  A dismissal (scrim
 * or back) is a REFUSAL: the event is never created, which is the whole
 * point of a guarded destructive verb.
 */
@Composable
fun ConfirmHost(bridge: DeviceBridge) {
    val pending by bridge.pendingConfirm.collectAsState()
    pending?.let { p ->
        AlertDialog(
            onDismissRequest = { bridge.resolveConfirm(false) },
            // §14.1 object form: the face is authored; a bare string keeps
            // exactly the dialog this host always drew.
            icon = p.icon?.let {
                {
                    Icon(IconMap.get(it), contentDescription = null)
                }
            },
            title = p.title?.let { { Text(it) } },
            text = { Text(p.prompt) },
            confirmButton = {
                TextButton(onClick = { bridge.resolveConfirm(true) }) {
                    Text(p.confirmLabel ?: "OK")
                }
            },
            dismissButton = {
                TextButton(onClick = { bridge.resolveConfirm(false) }) {
                    Text(p.dismissLabel ?: "Cancel")
                }
            },
        )
    }
}

/** SPEC 18.3: the one pie menu the process presents, over any screen. */
@Composable
fun PieMenuHost(
    flow: StateFlow<Pair<String, JsonObject>?>,
    bridge: DeviceBridge,
) {
    val pie by flow.collectAsState()
    pie?.let { (id, spec) -> RenderPieMenu(id, spec, bridge) }
}

/** SPEC 18.1: every outstanding dialog, each in its own platform dialog
 * window, a later one over the ones before it. */
@Composable
fun DialogHost(
    flow: StateFlow<List<CompanionPresentation.DialogShow>>,
    bridge: DeviceBridge,
) {
    val dialogs by flow.collectAsState()
    for (dialog in dialogs) key(dialog.id, dialog.epoch) { PresentedDialog(dialog, bridge) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun PresentedDialog(dialog: CompanionPresentation.DialogShow, bridge: DeviceBridge) {
    val (id, dspec, epoch, style) = dialog
    val chrome = remember(dspec) { jetpacsDialogChrome(dspec) }
    val windowHeight = LocalHostUiPlatform.current.windowSizeDp().height
    when (style) {
        "sheet" -> {
            val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
            ModalBottomSheet(
                onDismissRequest = { bridge.dismissDialog(id) },
                sheetState = sheetState,
                containerColor = chrome?.container ?: MaterialTheme.colorScheme.surfaceContainerLow,
                shape = chrome?.corner?.let { RoundedCornerShape(topStart = it, topEnd = it) }
                    ?: MaterialTheme.shapes.extraLarge,
            ) {
                Column(
                    Modifier
                        .fillMaxWidth()
                        .heightIn(max = windowHeight * 0.88f)
                        .verticalScroll(rememberScrollState())
                        .padding(chrome?.padding ?: 24.dp),
                ) {
                    RenderDialogRoot(
                        id,
                        dspec,
                        bridge,
                        epoch,
                        LocalCompanionRendererConfiguration.current,
                    )
                }
            }
        }
        "sheet_full" -> {
            Dialog(
                onDismissRequest = { bridge.dismissDialog(id) },
                properties = DialogProperties(usePlatformDefaultWidth = false),
            ) {
                chrome?.dim?.let { LocalHostUiPlatform.current.DialogDim(it) }
                Surface(
                    modifier = Modifier.fillMaxSize(),
                    color = chrome?.container ?: MaterialTheme.colorScheme.surface,
                ) {
                    Column(
                        Modifier
                            .fillMaxSize()
                            .verticalScroll(rememberScrollState())
                            .padding(chrome?.padding ?: 24.dp),
                    ) {
                        RenderDialogRoot(
                            id,
                            dspec,
                            bridge,
                            epoch,
                            LocalCompanionRendererConfiguration.current,
                        )
                    }
                }
            }
        }
        else -> {
            // A dialog whose root is a design scope sizes and colors this
            // surface through its chrome.dialog slot; otherwise Material's.
            Dialog(
                // SPEC 18.1: a platform dismissal is a dismiss.
                onDismissRequest = { bridge.dismissDialog(id) },
                properties = DialogProperties(usePlatformDefaultWidth = chrome?.width == null),
            ) {
                chrome?.dim?.let { LocalHostUiPlatform.current.DialogDim(it) }
                Surface(
                    modifier = chrome?.width?.let { Modifier.width(it) } ?: Modifier,
                    shape = chrome?.corner?.let { RoundedCornerShape(it) }
                        ?: MaterialTheme.shapes.extraLarge,
                    color = chrome?.container ?: MaterialTheme.colorScheme.surfaceContainerHigh,
                    shadowElevation = chrome?.elevation ?: 0.dp,
                ) {
                    // The HOST container scrolls. SPEC 18.1 forbids lazy_column
                    // NODES in a dialog spec, not the window scrolling — and
                    // without this, any dialog taller than the window (a long
                    // enum_list picker, stacked context cards) has UNREACHABLE
                    // content below the fold. JC-4 prerequisite.
                    val maxDialogHeight = windowHeight * 0.8f
                    Column(
                        Modifier
                            .heightIn(max = maxDialogHeight)
                            .verticalScroll(rememberScrollState())
                            .padding(chrome?.padding ?: 24.dp),
                    ) {
                        RenderDialogRoot(
                            id,
                            dspec,
                            bridge,
                            epoch,
                            LocalCompanionRendererConfiguration.current,
                        )
                    }
                }
            }
        }
    }
}

/**
 * In-window overlay host for an Android `TYPE_APPLICATION_OVERLAY` ComposeView.
 *
 * When `MainActivity` is stopped, no `Activity` window token exists, so nested
 * `android.app.Dialog` windows (`Dialog`, `ModalBottomSheet`, `AlertDialog`)
 * cannot attach. This host renders the active dialogs (`dialog`, `sheet`,
 * `sheet_full`), radial pie menu, and `confirm` prompt directly inside the
 * translucent system overlay window with scrim dismissal and back handling.
 */
@Composable
fun SystemOverlayHost(
    dialogsFlow: StateFlow<List<CompanionPresentation.DialogShow>>,
    pieMenuFlow: StateFlow<Pair<String, JsonObject>?>,
    bridge: DeviceBridge,
) {
    val dialogs by dialogsFlow.collectAsState()
    val pie by pieMenuFlow.collectAsState()
    val pendingConfirm by bridge.pendingConfirm.collectAsState()
    val windowSize = LocalHostUiPlatform.current.windowSizeDp()
    val windowHeight = windowSize.height
    val dismissTopmost: () -> Unit = {
        when {
            pendingConfirm != null -> bridge.resolveConfirm(false)
            pie != null -> bridge.pieMenuDismiss(pie!!.first)
            dialogs.isNotEmpty() -> bridge.dismissDialog(dialogs.last().id)
        }
    }
    LocalHostUiPlatform.current.BackHandler(
        enabled = pendingConfirm != null || pie != null || dialogs.isNotEmpty(),
        onBack = dismissTopmost,
    )
    CompositionLocalProvider(LocalInSystemOverlay provides true) {
        Box(Modifier.fillMaxSize().imePadding()) {
            Box(
                Modifier
                    .fillMaxSize()
                    .background(Color.Black.copy(alpha = 0.52f))
                    .clickable(
                        interactionSource = remember { MutableInteractionSource() },
                        indication = null,
                        onClick = dismissTopmost,
                    ),
            )
            for (dialog in dialogs) {
                key(dialog.id, dialog.epoch) {
                    val (id, dspec, epoch, style) = dialog
                    val chrome = remember(dspec) { jetpacsDialogChrome(dspec) }
                    when (style) {
                        "sheet" -> {
                            Surface(
                                modifier = Modifier
                                    .align(Alignment.BottomCenter)
                                    .widthIn(max = 640.dp)
                                    .fillMaxWidth()
                                    .navigationBarsPadding(),
                                shape = chrome?.corner?.let {
                                    RoundedCornerShape(topStart = it, topEnd = it)
                                } ?: RoundedCornerShape(topStart = 28.dp, topEnd = 28.dp),
                                color = chrome?.container
                                    ?: MaterialTheme.colorScheme.surfaceContainerLow,
                                shadowElevation = chrome?.elevation ?: 8.dp,
                            ) {
                                Column(
                                    Modifier
                                        .fillMaxWidth()
                                        .heightIn(max = windowHeight * 0.88f)
                                        .verticalScroll(rememberScrollState())
                                        .padding(chrome?.padding ?: 24.dp),
                                ) {
                                    RenderDialogRoot(
                                        id,
                                        dspec,
                                        bridge,
                                        epoch,
                                        LocalCompanionRendererConfiguration.current,
                                    )
                                }
                            }
                        }
                        "sheet_full" -> {
                            Surface(
                                modifier = Modifier.fillMaxSize(),
                                color = chrome?.container ?: MaterialTheme.colorScheme.surface,
                            ) {
                                Column(
                                    Modifier
                                        .fillMaxSize()
                                        .statusBarsPadding()
                                        .navigationBarsPadding()
                                        .verticalScroll(rememberScrollState())
                                        .padding(chrome?.padding ?: 24.dp),
                                ) {
                                    RenderDialogRoot(
                                        id,
                                        dspec,
                                        bridge,
                                        epoch,
                                        LocalCompanionRendererConfiguration.current,
                                    )
                                }
                            }
                        }
                        else -> {
                            Surface(
                                modifier = Modifier
                                    .align(Alignment.Center)
                                    .padding(horizontal = 24.dp, vertical = 32.dp)
                                    .then(
                                        chrome?.width?.let { Modifier.width(it) }
                                            ?: Modifier.widthIn(min = 280.dp, max = 560.dp).fillMaxWidth(),
                                    ),
                                shape = chrome?.corner?.let { RoundedCornerShape(it) }
                                    ?: MaterialTheme.shapes.extraLarge,
                                color = chrome?.container
                                    ?: MaterialTheme.colorScheme.surfaceContainerHigh,
                                shadowElevation = chrome?.elevation ?: 6.dp,
                            ) {
                                Column(
                                    Modifier
                                        .heightIn(max = windowHeight * 0.8f)
                                        .verticalScroll(rememberScrollState())
                                        .padding(chrome?.padding ?: 24.dp),
                                ) {
                                    RenderDialogRoot(
                                        id,
                                        dspec,
                                        bridge,
                                        epoch,
                                        LocalCompanionRendererConfiguration.current,
                                    )
                                }
                            }
                        }
                    }
                }
            }
            pie?.let { (menuId, spec) ->
                Box(Modifier.align(Alignment.Center)) {
                    PieMenuSurface(menuId, spec, bridge)
                }
            }
            pendingConfirm?.let { p ->
                Surface(
                    modifier = Modifier
                        .align(Alignment.Center)
                        .padding(24.dp)
                        .widthIn(min = 280.dp, max = 420.dp),
                    shape = MaterialTheme.shapes.extraLarge,
                    color = MaterialTheme.colorScheme.surfaceContainerHigh,
                    shadowElevation = 8.dp,
                ) {
                    Column(Modifier.padding(24.dp)) {
                        p.icon?.let { iconName ->
                            Icon(
                                IconMap.get(iconName),
                                contentDescription = null,
                                tint = MaterialTheme.colorScheme.secondary,
                                modifier = Modifier.align(Alignment.CenterHorizontally),
                            )
                            Spacer(Modifier.height(16.dp))
                        }
                        p.title?.let { titleText ->
                            Text(titleText, style = MaterialTheme.typography.headlineSmall)
                            Spacer(Modifier.height(16.dp))
                        }
                        Text(
                            p.prompt,
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        Spacer(Modifier.height(24.dp))
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.End,
                        ) {
                            TextButton(onClick = { bridge.resolveConfirm(false) }) {
                                Text(p.dismissLabel ?: "Cancel")
                            }
                            TextButton(onClick = { bridge.resolveConfirm(true) }) {
                                Text(p.confirmLabel ?: "OK")
                            }
                        }
                    }
                }
            }
        }
    }
}
