// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion

import android.content.Context
import android.content.Intent
import android.graphics.PixelFormat
import android.net.Uri
import android.provider.Settings
import android.view.Gravity
import android.view.KeyEvent
import android.view.WindowManager
import android.widget.FrameLayout
import androidx.activity.OnBackPressedDispatcher
import androidx.activity.OnBackPressedDispatcherOwner
import androidx.activity.setViewTreeOnBackPressedDispatcherOwner
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.ViewModelStore
import androidx.lifecycle.ViewModelStoreOwner
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.setViewTreeLifecycleOwner
import androidx.lifecycle.setViewTreeViewModelStoreOwner
import androidx.savedstate.SavedStateRegistry
import androidx.savedstate.SavedStateRegistryController
import androidx.savedstate.SavedStateRegistryOwner
import androidx.savedstate.setViewTreeSavedStateRegistryOwner
import com.calebc42.ebp.renderer.compose.ComposeIconResolver
import com.calebc42.ebp.renderer.compose.LocalComposeIconResolver
import com.calebc42.jetpacs.companion.host.ui.LocalCompanionRendererConfiguration
import com.calebc42.jetpacs.companion.host.ui.LocalHostUiPlatform
import com.calebc42.jetpacs.companion.host.ui.PlatformDesignRipple
import com.calebc42.jetpacs.companion.host.ui.SystemOverlayHost
import com.calebc42.jetpacs.companion.host.ui.rememberEbpFontFamilies
import com.calebc42.jetpacs.material3.EbpTheme
import com.calebc42.jetpacs.material3.IconMap
import com.calebc42.jetpacs.renderer.jetpacs.LocalDesignRippleFactory
import com.calebc42.jetpacs.renderer.jetpacs.ProvideJetpacsTheme
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch

/**
 * Pure gating predicate for the `TYPE_APPLICATION_OVERLAY` popup window.
 *
 * Background popups appear strictly when `MainActivity` is not visible, the
 * user has not turned off the Jetpacs toggle (which defaults to `true` once
 * Android's overlay permission is granted), `Settings.canDrawOverlays` holds,
 * and at least one transient EBP presentation (`dialog`, `pie_menu`, or
 * `confirm`) is active.
 */
internal fun shouldShowSystemOverlay(
    activityVisible: Boolean,
    overlayEnabled: Boolean,
    canDrawOverlays: Boolean,
    hasDialog: Boolean,
    hasPieMenu: Boolean,
    hasConfirm: Boolean,
): Boolean =
    !activityVisible &&
        overlayEnabled &&
        canDrawOverlays &&
        (hasDialog || hasPieMenu || hasConfirm)

/**
 * Process-owned `TYPE_APPLICATION_OVERLAY` host for background EBP popups.
 *
 * When `MainActivity` is stopped (for example, triggered from a Quick Settings
 * tile, launcher shortcut, notification action, or background automation) and
 * the user has granted Android's "Display over other apps" permission, this
 * controller attaches a temporary `ComposeView` window to `WindowManager` and
 * tears it down immediately as soon as the popup concludes or `MainActivity`
 * returns to the foreground.
 */
internal class OverlayWindowController(private val app: JetpacsApplication) {
    companion object {
        internal const val PREFS_NAME = "jetpacs_overlay"
        internal const val KEY_ENABLED = "enabled"
    }

    private val prefs = app.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private val _overlayEnabled = MutableStateFlow(prefs.getBoolean(KEY_ENABLED, true))
    val overlayEnabled: StateFlow<Boolean> = _overlayEnabled.asStateFlow()

    private val activityVisibleCount = MutableStateFlow(0)
    private var activeWindow: AttachedOverlayWindow? = null

    fun setOverlayEnabled(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_ENABLED, enabled).apply()
        _overlayEnabled.value = enabled
        reconcile()
    }

    fun onActivityVisible() {
        activityVisibleCount.value = activityVisibleCount.value + 1
        reconcile()
    }

    fun onActivityHidden() {
        activityVisibleCount.value = (activityVisibleCount.value - 1).coerceAtLeast(0)
        reconcile()
    }

    fun start() {
        scope.launch {
            combine(
                activityVisibleCount,
                _overlayEnabled,
                app.dialogs,
                app.currentPieMenu,
                app.bridge.pendingConfirm,
            ) { visibleCount, enabled, dialogs, pieMenu, confirm ->
                shouldShowSystemOverlay(
                    activityVisible = visibleCount > 0,
                    overlayEnabled = enabled,
                    canDrawOverlays = Settings.canDrawOverlays(app),
                    hasDialog = dialogs.isNotEmpty(),
                    hasPieMenu = pieMenu != null,
                    hasConfirm = confirm != null,
                )
            }.collect { wantOverlay ->
                if (wantOverlay) ensureAttached() else ensureDetached()
            }
        }
    }

    fun reconcile() {
        val wantOverlay = shouldShowSystemOverlay(
            activityVisible = activityVisibleCount.value > 0,
            overlayEnabled = _overlayEnabled.value,
            canDrawOverlays = Settings.canDrawOverlays(app),
            hasDialog = app.dialogs.value.isNotEmpty(),
            hasPieMenu = app.currentPieMenu.value != null,
            hasConfirm = app.bridge.pendingConfirm.value != null,
        )
        if (wantOverlay) ensureAttached() else ensureDetached()
    }

    private fun ensureAttached() {
        if (activeWindow != null) return
        if (!Settings.canDrawOverlays(app)) return
        val windowManager = app.getSystemService(WindowManager::class.java) ?: return
        val owner = OverlayViewTreeOwner()
        val hostUi = AndroidHostUi(app)
        val container = object : FrameLayout(app) {
            override fun dispatchKeyEvent(event: KeyEvent): Boolean {
                if (event.keyCode == KeyEvent.KEYCODE_BACK &&
                    event.action == KeyEvent.ACTION_UP &&
                    !event.isCanceled) {
                    if (owner.onBackPressedDispatcher.hasEnabledCallbacks()) {
                        owner.onBackPressedDispatcher.onBackPressed()
                        return true
                    }
                }
                return super.dispatchKeyEvent(event)
            }
        }
        owner.attachTo(container)
        val composeView = ComposeView(app).apply {
            setContent {
                val themePayload by app.theme.collectAsState()
                val rendererInstallation by app.bridge.rendererInstallation.collectAsState()
                CompositionLocalProvider(
                    LocalHostUiPlatform provides hostUi,
                    LocalCompanionRendererConfiguration provides
                        rendererInstallation.composeConfiguration,
                    LocalComposeIconResolver provides ComposeIconResolver(IconMap::get),
                    LocalDesignRippleFactory provides PlatformDesignRipple,
                ) {
                    EbpTheme(themePayload, rememberEbpFontFamilies()) {
                        ProvideJetpacsTheme(themePayload) {
                            SystemOverlayHost(
                                dialogsFlow = app.dialogs,
                                pieMenuFlow = app.currentPieMenu,
                                bridge = app.bridge,
                            )
                        }
                    }
                }
            }
        }
        container.addView(
            composeView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.CENTER
            softInputMode = WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE
            title = "Jetpacs Popup"
        }
        runCatching {
            windowManager.addView(container, params)
            owner.moveToResumed()
            activeWindow = AttachedOverlayWindow(windowManager, container, composeView, owner)
        }.onFailure {
            owner.destroy()
        }
    }

    private fun ensureDetached() {
        val current = activeWindow ?: return
        activeWindow = null
        current.composeView.disposeComposition()
        runCatching { current.windowManager.removeViewImmediate(current.rootView) }
        current.owner.destroy()
    }

    private class AttachedOverlayWindow(
        val windowManager: WindowManager,
        val rootView: FrameLayout,
        val composeView: ComposeView,
        val owner: OverlayViewTreeOwner,
    )

    private class OverlayViewTreeOwner :
        LifecycleOwner,
        ViewModelStoreOwner,
        SavedStateRegistryOwner,
        OnBackPressedDispatcherOwner {

        private val lifecycleRegistry = LifecycleRegistry(this)
        private val store = ViewModelStore()
        private val savedStateController = SavedStateRegistryController.create(this)
        override val onBackPressedDispatcher = OnBackPressedDispatcher()

        override val lifecycle: Lifecycle get() = lifecycleRegistry
        override val viewModelStore: ViewModelStore get() = store
        override val savedStateRegistry: SavedStateRegistry
            get() = savedStateController.savedStateRegistry

        init {
            savedStateController.performAttach()
            savedStateController.performRestore(null)
            lifecycleRegistry.currentState = Lifecycle.State.CREATED
        }

        fun attachTo(view: FrameLayout) {
            view.setViewTreeLifecycleOwner(this)
            view.setViewTreeViewModelStoreOwner(this)
            view.setViewTreeSavedStateRegistryOwner(this)
            view.setViewTreeOnBackPressedDispatcherOwner(this)
        }

        fun moveToResumed() {
            lifecycleRegistry.currentState = Lifecycle.State.STARTED
            lifecycleRegistry.currentState = Lifecycle.State.RESUMED
        }

        fun destroy() {
            if (lifecycleRegistry.currentState != Lifecycle.State.DESTROYED) {
                lifecycleRegistry.currentState = Lifecycle.State.DESTROYED
            }
            store.clear()
        }
    }
}

/**
 * Settings section for Tasker-style background popup overlays ("Display over other apps").
 */
@Composable
internal fun OverlaySettingsSection(app: JetpacsApplication?) {
    val controller = app?.overlayController ?: return
    val enabled by controller.overlayEnabled.collectAsState()
    var permissionGranted by remember { mutableStateOf(Settings.canDrawOverlays(app)) }
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                permissionGranted = Settings.canDrawOverlays(app)
                controller.reconcile()
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    Column(Modifier.fillMaxWidth()) {
        Text("Display over other apps", style = MaterialTheme.typography.titleSmall)
        Text(
            if (permissionGranted) {
                "Android permission granted. Jetpacs can present capture dialogs, sheets, and pie menus even when it is in the background."
            } else {
                "Allow Jetpacs to present capture dialogs, sheets, and pie menus over other apps when triggered from shortcuts, tiles, or automations."
            },
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Spacer(Modifier.height(8.dp))
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Column(Modifier.weight(1f)) {
                Text("Show popups over other apps")
                Text(
                    if (permissionGranted) "Enabled by default once permission is granted"
                    else "Requires Android's Display over other apps permission",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            Switch(
                checked = enabled,
                onCheckedChange = controller::setOverlayEnabled,
            )
        }
        Spacer(Modifier.height(8.dp))
        OutlinedButton(
            onClick = {
                val intent = Intent(
                    Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                    Uri.parse("package:${app.packageName}"),
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                runCatching { app.startActivity(intent) }
            },
        ) {
            Text(
                if (permissionGranted) "Manage overlay permission"
                else "Grant Display over other apps",
            )
        }
        HorizontalDivider(Modifier.padding(vertical = 16.dp))
    }
}
