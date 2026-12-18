// SPDX-License-Identifier: GPL-3.0-or-later
// The Companion host over a CompanionTransport: the loopback-tcp binder by
// default (SPEC 5.2), the desktop's emacs-unix dialer (SPEC 5.6). One
// client; a new authenticated session supersedes the old. Wraps
// CompanionEngine; the store outlives connections (SPEC 10.4). Platform
// neutral: every operating-system call goes through CompanionHostPlatform.
package com.calebc42.jetpacs.companion.host

import com.calebc42.ebp.renderer.model.ActionHandoff
import com.calebc42.ebp.renderer.model.CandidateDocument
import com.calebc42.ebp.renderer.model.CompletionCandidate
import com.calebc42.ebp.renderer.model.CompletionOffer
import com.calebc42.ebp.renderer.model.EditorAnnotationState
import com.calebc42.ebp.renderer.model.EditorConnectionPhase
import com.calebc42.ebp.renderer.model.EditorEditOutcome
import com.calebc42.ebp.renderer.model.EditorMirror
import com.calebc42.ebp.renderer.model.RendererActionContext
import com.calebc42.ebp.renderer.model.RendererActionOutcome
import com.calebc42.ebp.renderer.model.RendererActionRequest
import com.calebc42.ebp.renderer.model.RendererVolatileSecret
import com.calebc42.ebp.renderer.model.objOrNull
import com.calebc42.ebp.renderer.model.parseDiagnostics
import com.calebc42.ebp.renderer.model.parseEldoc
import com.calebc42.ebp.renderer.model.parseFontify
import com.calebc42.ebp.renderer.model.stringOr
import com.calebc42.ebp.wire.ActionAdmissionOutcome
import com.calebc42.ebp.wire.CompanionConfig
import com.calebc42.ebp.wire.CompanionEngine
import com.calebc42.ebp.wire.CompanionProofProvider
import com.calebc42.ebp.wire.CompletionNarrowing
import com.calebc42.ebp.wire.CompletionOfferView
import com.calebc42.ebp.wire.EditorSeed
import com.calebc42.ebp.wire.EditorSession
import com.calebc42.ebp.wire.InputDisplay
import com.calebc42.ebp.wire.SafeAdmissionEvidence
import com.calebc42.ebp.wire.ScalarPos
import com.calebc42.ebp.wire.SessionState
import com.calebc42.ebp.wire.SurfaceStore
import com.calebc42.ebp.wire.UnsafeAdmissionReason
import com.calebc42.ebp.wire.Utf16Pos
import com.calebc42.ebp.wire.VARIANT_SAVE_FAILURE_MESSAGE
import com.calebc42.ebp.wire.dispatchContextless
import com.calebc42.ebp.wire.utf16PosIn
import com.calebc42.jetpacs.material3.ImageCache
import com.calebc42.jetpacs.material3.MaterialRendererHost
import com.calebc42.jetpacs.material3.RetainedPresentationIncarnationTracker
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** CHALLENGED is only a pairing claim; authentication begins at SYNCING. */
internal fun isAuthenticatedConnectionState(state: SessionState): Boolean =
    state == SessionState.SYNCING || state == SessionState.READY

/** Project the wire session into the smaller lifecycle a renderer may trust. */
internal fun editorConnectionPhaseOf(state: SessionState?): EditorConnectionPhase =
    when (state) {
        SessionState.SYNCING -> EditorConnectionPhase.OPENING
        SessionState.READY -> EditorConnectionPhase.READY
        else -> EditorConnectionPhase.OFFLINE
    }

/** A cached surface can be interactive before a replacement engine exists.
 * Every non-closed engine remains the ordering authority, including its
 * pre-auth states; only process-local absence or terminal closure falls back
 * to a direct durable draft commit. */
internal fun shouldCommitVariantOffline(state: SessionState?): Boolean =
    state == null || state == SessionState.CLOSED

/** Serializes the one critical transition for cached receiver-local state:
 * either a local commit finishes before a successor engine is activated (so
 * its welcome sees the draft), or the fully-wired successor is visible and
 * owns the dispatch/syncingDirty ordering.  A candidate is deliberately not
 * exposed by [current]/[withCurrent] while its listeners are being installed.
 * Advancing the accepted generation retires both the live engine and any
 * half-built candidate, so a delayed older serve thread cannot regain the
 * route after a newer socket has superseded it. Ordinary reads stay lock-free. */
internal class VariantEngineRoute<T : Any> {
    @Volatile private var current: T? = null
    private var acceptedGeneration = 0L
    private var candidateGeneration = 0L
    private var candidate: T? = null

    fun current(): T? = current

    fun advanceTo(generation: Long, retire: (T) -> Unit = {}): Boolean =
        synchronized(this) {
            if (generation <= acceptedGeneration) return@synchronized false
            current?.let(retire)
            candidate?.let(retire)
            current = null
            candidate = null
            candidateGeneration = 0L
            acceptedGeneration = generation
            true
        }

    /** Construct under the route monitor so a concurrent generation advance
     * either precedes construction (and rejects it) or follows construction
     * and can retire the candidate before any receiver can dispatch to it. */
    fun prepare(generation: Long, create: () -> T): T? = synchronized(this) {
        if (generation != acceptedGeneration) return@synchronized null
        create().also {
            candidate = it
            candidateGeneration = generation
        }
    }

    /** Publish only the exact candidate for the still-current generation.
     * ON_ACTIVATE runs under the same gate, before UI dispatch can observe it. */
    fun activate(generation: Long, expected: T,
                 onActivate: (T) -> Unit = {}): Boolean = synchronized(this) {
        if (generation != acceptedGeneration ||
            candidateGeneration != generation || candidate !== expected) {
            return@synchronized false
        }
        onActivate(expected)
        candidate = null
        candidateGeneration = 0L
        current = expected
        true
    }

    fun <R> withCurrent(block: (T?) -> R): R = synchronized(this) {
        block(current)
    }
}

internal sealed interface OfflineVariantSwitchResult {
    data class Applied(val id: String, val value: String) : OfflineVariantSwitchResult
    data object NoChange : OfflineVariantSwitchResult
    data object StorageFailed : OfflineVariantSwitchResult
}

/** Receiver-local `variant.switch` path for a restored cached surface. It
 * deliberately performs no wire publication: the committed draft belongs in
 * the next authenticated welcome `input_state`. */
internal fun commitOfflineVariantSwitch(
    store: SurfaceStore,
    surface: String,
    descriptor: JsonObject,
    maxInputStateBytes: Long,
): OfflineVariantSwitchResult {
    val id = descriptor["id"]?.let { (it as? JsonPrimitive)?.content }
        ?: return OfflineVariantSwitchResult.NoChange
    val requested = descriptor["value"]?.let { (it as? JsonPrimitive)?.content }
    val next = store.resolveVariantSwitch(surface, id, requested)
        ?: return OfflineVariantSwitchResult.NoChange
    if (!store.tryPutDraft(surface, id, JsonPrimitive(next), maxInputStateBytes))
        return OfflineVariantSwitchResult.StorageFailed
    return OfflineVariantSwitchResult.Applied(id, next)
}

/**
 * The process-owned connection state shown by the Companion chrome.
 *
 * Session identity matters here: a superseded connection can finish tearing
 * down after its replacement has authenticated.  Only the current session may
 * turn the indicator off, otherwise that late teardown makes a live Emacs look
 * disconnected.  The synchronized pair also keeps the session slot and the
 * published StateFlow one atomic decision.
 */
internal class AuthenticatedConnectionTracker<T : Any> {
    private var current: T? = null
    private val _connected = MutableStateFlow(false)
    val connected: StateFlow<Boolean> get() = _connected

    @Synchronized
    fun authenticated(session: T) {
        current = session
        _connected.value = true
    }

    @Synchronized
    fun disconnected(session: T): Boolean {
        if (current !== session) return false
        current = null
        _connected.value = false
        return true
    }
}

/**
 * Generation-aware READY ownership. Accepting a newer transport ends the old
 * READY authority immediately, even while the replacement is still proving or
 * syncing; delayed teardown from an older socket can never end the successor.
 */
internal class ReadyConnectionTracker<T : Any> {
    private var generation: Long = 0
    private var current: T? = null

    @Synchronized
    fun supersede(newGeneration: Long): Boolean {
        if (newGeneration <= generation) return false
        val disconnected = current != null
        generation = newGeneration
        current = null
        return disconnected
    }

    @Synchronized
    fun ready(atGeneration: Long, session: T): Boolean {
        if (atGeneration != generation) return false
        current = session
        return true
    }

    @Synchronized
    fun disconnected(atGeneration: Long, session: T): Boolean {
        if (atGeneration != generation || current !== session) return false
        current = null
        return true
    }

    @Synchronized
    fun connected(): Boolean = current != null
}

class DeviceBridge(
    private val platform: CompanionHostPlatform,
    private val renderer: CompanionRenderer,
    private val stores: CompanionStores,
    private val proofProvider: CompanionProofProvider,
    /** SPEC 14.4: the shown surface's ID travels with its spec, so an
     * event names the surface the action actually occurred in. */
    private val onSurfaceChanged: (String, JsonObject?) -> Unit,
    /** A committed widget update/removal fans out to every bound host ID. */
    private val onWidgetSurfaceChanged: (String) -> Unit = {},
    /**
     * SPEC 13.5: null after a session reaches READY; otherwise the durable
     * wall-clock instant at which the current READY authority ended.
     */
    private val onReadyConnectionChanged: suspend (Long?) -> Unit = {},
    /** The durable app-surface cache has finished its initial projection.
     * Nav3 must not invalidate restored Surface keys before this barrier. */
    private val onAppSurfaceCacheLoaded: () -> Unit = {},
    /** SPEC 15.1: storage failure and queue exhaustion MUST reach the
     * user as a visible diagnostic. */
    private val onQueueProblem: (String) -> Unit = {},
    /** SPEC 18.1: (dialog_id, spec) to present; (dialog_id, null) to
     * dismiss. */
    private val onDialogChanged: (String?, JsonObject?) -> Unit = { _, _ -> },
    /** Optional style-aware dialog hook receiving normalized `dialog`, `sheet`, or `sheet_full`. */
    private val onDialogStyled: ((String?, JsonObject?, String) -> Unit)? = null,
    /** SPEC 18.2: best-effort toast text. */
    private val onToast: (String) -> Unit = {},
    /** SPEC 18.4: the accepted theme payload (`{dark, colors, syntax}`) to
     * mirror, or null for the native scheme. Persisted, so a cached theme is
     * delivered once at start before any session. */
    private val onTheme: (JsonObject?) -> Unit = {},
    /** SPEC 18.3: (menu_id, spec) to present; (menu_id, null) to dismiss. */
    private val onPieMenuChanged: (String, JsonObject?) -> Unit = { _, _ -> },
    /** SPEC 14.2 `surface.open`: select a present app surface in the
     * receiver-owned application shell. */
    private val onOpenSurface: (String) -> Unit = {},
    /** SPEC 14.2 `companion.settings.open`: present the Companion's own
     * settings (R4: the completion-narrowing row is its first tenant). */
    private val onOpenSettings: () -> Unit = {},
    /**
     * SPEC 5: where connections come from. The loopback-tcp listener on the
     * platform's port by default; the desktop passes its emacs-unix dialer.
     */
    val transport: CompanionTransport = LoopbackTcpTransport(platform.loopbackPort, platform.log),
    /**
     * SPEC 5.8: the platform's wake signal, invoked by an engine after a
     * durable `wake` admission while its session is not READY and
     * `offline.wake` was granted (the engine applies the 60 s bound). Null
     * where the platform defines no wake mechanism.
     */
    private val onWake: (() -> Unit)? = null,
) : MaterialRendererHost {

    private companion object {
        const val CONTEXTLESS_PLATFORM = "contextless:platform"

        /** Per-stage timing of every inbound surface frame (PLAN-responsiveness
         * M2), read once per connection: `adb shell setprop
         * log.tag.JetpacsStages DEBUG`, then reconnect. Off, nothing is timed. */
        const val STAGE_LOG_TAG = "JetpacsStages"

        /** PLAN-responsiveness C2d: how long typed drafts coalesce before one
         * durable write — inside SPEC 14.6's 500 ms ceiling. The engine still
         * flushes before any event (SPEC 15.1). */
        const val DRAFT_FLUSH_WINDOW_MS = 400L
    }

    // SPEC 13.1/15.1/18.6: the durable stores are process-wide singletons
    // (CompanionStores), shared with cold-started manifest receivers.
    // The composition root initializes these projections from Room on its IO
    // dispatcher before exposing this bridge, so these lookups cannot turn
    // Application.onCreate into a main-thread database read.
    val store by lazy { stores.surfaces() }
    val queue = stores.queue()
    private val reminders = stores.reminders()
    private val triggers = stores.triggers()
    // SPEC 21: the device-lifetime firing service (process-wide). This engine
    // attaches to it as the LiveSession in its constructor; cold receivers and
    // the FGS-owned sources feed it independently of any connection.
    private val firing = stores.firing()
    @Volatile private var current: CompanionConnection? = null
    /** Exact engine-to-socket ownership used by password deadline aborts. */
    private val engineTransports = ConcurrentHashMap<CompanionEngine, CompanionConnection>()
    private val acceptedConnectionGeneration = AtomicLong(0)
    // Unlike CompanionStores.liveSession (which preserves the existing
    // accept-time routing behavior), this tracker advances only after proof
    // verification. It makes both reconnect prompting and the UI indicator
    // immune to an unauthenticated probe displacing the live-session route.
    private val authenticatedConnection =
        AuthenticatedConnectionTracker<CompanionEngine>()
    private val readyConnection = ReadyConnectionTracker<CompanionEngine>()
    val connected: StateFlow<Boolean> get() = authenticatedConnection.connected
    private val _editorConnectionPhase = MutableStateFlow(EditorConnectionPhase.OFFLINE)
    override val editorConnectionPhase: StateFlow<EditorConnectionPhase>
        get() = _editorConnectionPhase

    private val _designRuntimeEnabled = MutableStateFlow(
        platform.settings.designRuntimeEnabled,
    )
    val designRuntimeEnabled: StateFlow<Boolean>
        get() = _designRuntimeEnabled
    private val _rendererInstallation = MutableStateFlow(
        renderer.installation(_designRuntimeEnabled.value),
    )
    val rendererInstallation: StateFlow<CompanionRendererInstallation>
        get() = _rendererInstallation

    private val _defaultAppSurface = MutableStateFlow(
        normalizeDefaultAppSurface(platform.settings.defaultAppSurface),
    )
    /** The user's chosen startup app surface (`app:*`), defaulting to `app:hub`. */
    val defaultAppSurface: StateFlow<String>
        get() = _defaultAppSurface

    fun setDefaultAppSurface(surfaceId: String?) {
        val normalized = normalizeDefaultAppSurface(surfaceId)
        platform.settings.defaultAppSurface = normalized
        _defaultAppSurface.value = normalized
    }

    private fun normalizeDefaultAppSurface(surfaceId: String?): String {
        val candidate = surfaceId?.trim().orEmpty()
        return if (
            candidate.startsWith("app:") &&
            candidate.length > 4 &&
            candidate != "app:jetpacs.app-store" &&
            candidate != "app:jetpacs.launcher"
        ) {
            candidate
        } else {
            "app:hub"
        }
    }

    private fun syncDefaultAppSurfaceOnAcceptedAction(surface: String, descriptor: JsonObject) {
        if (surface != "app:jetpacs.app-store") return
        when (descriptor.stringOr("action")) {
            "apps.default.set" -> {
                val target = descriptor.objOrNull("args")?.stringOr("surface")
                setDefaultAppSurface(target)
            }
            "apps.disable", "apps.uninstall" -> {
                val disabledSurface = descriptor.objOrNull("args")?.stringOr("surface")
                if (!disabledSurface.isNullOrEmpty() && disabledSurface == _defaultAppSurface.value) {
                    setDefaultAppSurface("app:hub")
                }
            }
        }
    }

    private val baseConfig = CompanionConfig(
        serverName = "jetpacs-companion",
        serverVersion = "0.1.0-w4",
        pairings = emptyMap(),
        proofProvider = proofProvider,
        // SPEC 22.1: what this host implements, and only that. The platform
        // adapter owns the set; `offline.wake` is never in it without an
        // exact, inert OS-local Emacs wake target rechecked at every send
        // (SPEC 5.3). A durable queue alone is not a wake grant.
        supportedCapabilities = platform.capabilities.supportedCapabilities,
        // SPEC 10.2: what this build's renderer actually honors — derived from
        // the renderer registries (the pin test holds the renderer's
        // dispatch to the same sets), never hand-kept here.
        surfaceProfiles = renderer.surfaceProfiles(platform.settings.designRuntimeEnabled),
        nodeVocabulary = renderer.NODE_VOCABULARY,
        // SPEC 4.5: the one limits object every host advertises (CompanionLimits.kt).
        limits = companionLimits(),
        // SPEC 20.1/20.2: advertise the device report and the platform executor.
        deviceReport = platform.capabilities.deviceReport(),
        // Permissions and the launchable-app inventory may change without a
        // process restart. Each connection gets one fresh welcome snapshot.
        deviceReportProvider = { platform.capabilities.deviceReport() },
        capabilityHandler = stores.capabilityHandler(),
        // SPEC 21.5: true only where the platform's keystore protects every
        // queued payload at rest; the platform adapter says so.
        sensitiveQueueEncrypted = platform.capabilities.sensitiveQueueEncrypted,
    )

    /**
     * Persist, publish, and then retire only the transport that was active
     * when the user changed the setting. A concurrently accepted replacement
     * sees the newly published installation and must not be torn down.
     */
    fun setDesignRuntimeEnabled(enabled: Boolean) {
        val activeTransport = current
        val applied = applyDesignRuntimeChange(
            current = _designRuntimeEnabled.value,
            requested = enabled,
            persist = platform.settings::persistDesignRuntimeEnabled,
            publish = {
                _designRuntimeEnabled.value = it
                _rendererInstallation.value = renderer.installation(it)
            },
            closeActiveSession = { activeTransport?.runCatching { abort("design runtime changed") } },
        )
        if (!applied) onToast("Could not save the design runtime setting")
    }

    /** Every accepted connection receives a setting-consistent welcome. */
    private fun sessionConfig(): CompanionConfig {
        val installation = _rendererInstallation.value
        return baseConfig.copy(
            surfaceProfiles = installation.surfaceProfiles,
            nodeVocabulary = installation.nodeVocabulary,
        )
    }

    private fun loadTheme(): JsonObject? = stores.theme().load()

    private fun saveTheme(payload: JsonObject) = stores.theme().replace(payload)

    /** Whether the newest transport generation has reached READY. */
    fun hasReadySession(): Boolean = readyConnection.connected()

    private fun persistReadyConnectionChange(disconnectedAtEpochMs: Long?) {
        // Queued on the process actor, which runs it in order behind
        // whatever is already there, rather than blocking the accept or
        // reader thread until it has: a new connection used to wait for
        // the old one's disconnect stamp to reach Room before it could be
        // read (PLAN-responsiveness C7a). The blocking path remains the
        // fallback for an actor that refuses the submission.
        if (stores.submit { onReadyConnectionChanged(disconnectedAtEpochMs) }) return
        try {
            kotlinx.coroutines.runBlocking {
                stores.commandActor.execute {
                    onReadyConnectionChanged(disconnectedAtEpochMs)
                }
            }
        } catch (failure: Throwable) {
            platform.log.e("EbpBridge", "Could not persist READY connection lifecycle", failure)
        }
    }

    private val running = AtomicBoolean(false)
    /** What the transport is doing: listening, dialing, connected, idle, or failed. */
    val transportStatus: StateFlow<TransportStatus> get() = transport.status
    @Volatile private var listenerThread: Thread? = null

    fun start() {
        // C2d: a keystroke marks the drafts dirty; the flush runs on the
        // actor (the store's guard) once the window closes, on the action
        // lane so it is never refused.
        store.draftFlushScheduler = { flush ->
            cacheScope.launch {
                kotlinx.coroutines.delay(DRAFT_FLUSH_WINDOW_MS)
                stores.submitAction { flush() }
            }
        }
        if (!running.compareAndSet(false, true)) return
        // SPEC 20.1.2 (#197): the platform says when the locale, the clock
        // cycle or the time zone changed; every live session hears it once.
        localeObserver = runCatching { platform.locale.observe { localeChanged() } }.getOrNull()
        // SPEC 20.1.3 (#205): and when the wallpaper or the system appearance did.
        colorsObserver = runCatching { platform.colors.observe { colorsChanged() } }.getOrNull()
        listenerThread = thread(name = "ebp-bridge", isDaemon = true) {
        // Deliver the cached theme before any session so a reconnecting device
        // renders in the mirrored palette immediately (§18.4 persistence).
        runCatching { loadTheme()?.let { onTheme(it) } }
        // SPEC 13.5: accepted app surfaces remain present while Emacs is
        // disconnected and across process death. Seed the receiver-owned
        // navigation catalog from the durable store before accepting a new
        // session; a surface.update is not required merely to rediscover it.
        try {
            // Retained presentation choices are ordinary durable drafts, but
            // they have their own narrow UI channel: seed it before projecting
            // cached surfaces so the first composition selects the saved
            // branch rather than flashing the authored default.
            _variantSelections.value = store.variantSelections()
            store.presentSurfaces()
                .asSequence()
                .filter { it.startsWith("app:") }
                .forEach {
                    publishPresentationIncarnations(it)
                    publishSurfaceViews(it, surfaceViewsOf(it))
                    onSurfaceChanged(it, resolveView(it))
                }
        } catch (e: Exception) {
            platform.log.e("EbpBridge", "Could not restore cached surfaces", e)
        } finally {
            onAppSurfaceCacheLoaded()
        }

        // The transport runs on this thread until stop(); each connection it
        // produces is admitted below and served on its own thread.
        transport.run({ running.get() && !Thread.currentThread().isInterrupted }, ::admit)
        }
    }

    /**
     * SPEC 5.2/5.6: one session at a time; the newcomer supersedes the prior
     * connection immediately. Runs on the transport's thread; the engine is
     * built and served on "ebp-conn", and the returned handle is what a
     * dialer waits on before it redials.
     */
    private fun admit(connection: CompanionConnection): ServeHandle {
        val generation = acceptedConnectionGeneration.incrementAndGet()
        if (readyConnection.supersede(generation)) {
            persistReadyConnectionChange(
                System.currentTimeMillis().coerceAtLeast(0),
            )
        }
        // Advance the receiver-local route first: this closes any installed
        // engine or half-built candidate under the same monitor used by
        // offline variant commits.
        variantEngineRoute.advanceTo(generation) { prior ->
            prior.close("superseded by newer connection")
        }
        // Newest-wins ends the prior READY authority at admission time,
        // before the replacement authenticates. Freeze synchronized fields
        // across that entire gap.
        _editorConnectionPhase.value = EditorConnectionPhase.OFFLINE
        current?.runCatching { abort("superseded by newer connection") }
        current = connection
        val outcome = CompletableFuture<ServeOutcome>()
        // The transport thread must not block either. `serve` sets up a
        // whole engine before it ever reads, and every line of that setup
        // runs on a connection a newcomer may already have closed.
        thread(name = "ebp-conn", isDaemon = true) {
            val served = runCatching { serve(connection, generation) }
                .onFailure { failure ->
                    if (failure !is java.io.IOException) {
                        platform.log.e("EbpBridge", "Connection setup failed", failure)
                    }
                }
                .getOrDefault(ServeOutcome(reachedReady = false))
            connection.runCatching { close() }
            outcome.complete(served)
        }
        return object : ServeHandle {
            override fun join(timeoutMs: Long): ServeOutcome? = try {
                if (timeoutMs == Long.MAX_VALUE) outcome.get() else outcome.get(timeoutMs, TimeUnit.MILLISECONDS)
            } catch (_: TimeoutException) {
                null
            } catch (_: ExecutionException) {
                ServeOutcome(reachedReady = false)
            }
        }
    }

    /** Stop the listener and current transport; the FGS owns restart policy. */
    fun stop() {
        if (!running.compareAndSet(true, false)) return
        localeObserver?.runCatching { close() }
        localeObserver = null
        colorsObserver?.runCatching { close() }
        colorsObserver = null
        transport.stop()
        current?.runCatching { abort("bridge stopped") }
        listenerThread?.interrupt()
        val generation = acceptedConnectionGeneration.incrementAndGet()
        variantEngineRoute.advanceTo(generation) { engine ->
            engine.close("background bridge disabled")
        }
        listenerThread = null
    }

    private val variantEngineRoute = VariantEngineRoute<CompanionEngine>()
    private val engine: CompanionEngine? get() = variantEngineRoute.current()

    // Renderer, receiver, trigger, and socket entry points all share the same
    // process actor — one writer. The Executor facade keeps the renderer host
    // API synchronous. What arrives here is what the user did, so it rides
    // the actor's action lane (PLAN-responsiveness C2b): ahead of queued
    // process work, never saturated, so it can no longer surface as the
    // "command actor overloaded" toast. A refusal now means the actor is
    // closed — the process is going away — and is reported once.
    private val dispatchExecutor = Executor { command ->
        if (!stores.submitAction { command.run() }) {
            onQueueProblem("command actor closed")
        }
    }


    // SPEC 14.1 `confirm`: the descriptor asks the Companion to have the user
    // confirm BEFORE the event is created.  Emacs relies on that: an action
    // carrying `confirm` never prompts on its side, because prompting inside
    // the dispatch extent is forbidden — so an unimplemented `confirm` turns
    // a guarded destructive verb into an immediate one.  (The JA-6 device
    // gate found exactly that: the member lived in the vocabulary and the
    // validator, and no chrome ever presented it, so a Delete tap deleted.)
    // The dispatch is PARKED here; `resolveConfirm' releases or drops it.
    data class PendingConfirm(
        val prompt: String, val surface: String, val descriptor: JsonObject,
        val value: JsonElement?, val injected: JsonObject?, val fields: JsonObject?,
        val secret: RendererVolatileSecret?,
        val sourceId: String?,
        val onOutcome: (RendererActionOutcome) -> Unit,
        /** Identity only; keeps the internal deadline type out of UI state. */
        val secretAttemptToken: Any? = null,
        /** SPEC 13.8.5/14.3: the source node's identity path, for the `item` injection. */
        val sourcePath: String? = null,
        // §14.1: the object form's optional face — a bare-string confirm
        // leaves all four null and the host draws what it always drew.
        val title: String? = null, val icon: String? = null,
        val confirmLabel: String? = null, val dismissLabel: String? = null)

    private val _pendingConfirm = MutableStateFlow<PendingConfirm?>(null)
    val pendingConfirm: StateFlow<PendingConfirm?> get() = _pendingConfirm

    /** Release (RUN true) or drop the parked confirmation. */
    fun resolveConfirm(run: Boolean) {
        val p = _pendingConfirm.value ?: return
        _pendingConfirm.value = null
        if (run) dispatch(
            p.surface, p.descriptor, p.value, p.injected, p.fields,
            p.secret, p.sourceId,
            p.secretAttemptToken as? SecretActionAttempt,
            p.onOutcome,
            p.sourcePath,
        ) else p.onOutcome(RendererActionOutcome.NotAdmitted(
            com.calebc42.ebp.wire.UnsafeAdmissionReason.Cancelled))
    }

    /** Shortcut/tile occurrence -> confirmation (when authored) -> §14 funnel. */
    fun dispatchPlatformAction(descriptor: JsonObject, injected: JsonObject) {
        val completion: (RendererActionOutcome) -> Unit = { outcome ->
            if (outcome is RendererActionOutcome.NotAdmitted) {
                outcome.error?.let { error ->
                    onQueueProblem(error.stringOr("message", "platform action was not admitted"))
                }
            }
        }
        if (parkIfConfirmed(
                CONTEXTLESS_PLATFORM,
                descriptor,
                null,
                injected,
                null,
                null,
                null,
                null,
                completion,
            )) return
        dispatch(
            CONTEXTLESS_PLATFORM,
            descriptor,
            null,
            injected,
            null,
            null,
            null,
            null,
            completion,
        )
    }

    /** Park when DESCRIPTOR carries `confirm`; true when parked. */
    private fun parkIfConfirmed(surface: String, descriptor: JsonObject,
                                value: JsonElement?, injected: JsonObject?,
                                fields: JsonObject?, secret: RendererVolatileSecret?,
                                sourceId: String?, secretAttempt: SecretActionAttempt?,
                                onOutcome: (RendererActionOutcome) -> Unit,
                                sourcePath: String? = null): Boolean {
        // §14.1: `confirm` is a bare string, or the object form
        // {text, title?, icon?, confirm_label?, dismiss_label?}.
        val obj = descriptor.objOrNull("confirm")
        val prompt = obj?.stringOr("text") ?: descriptor.stringOr("confirm")
        if (prompt.isEmpty()) return false
        // Preserve the first parked occurrence. Accessibility or a synthetic
        // input source can still race the modal even when touch cannot; such a
        // second handoff must conclude rather than overwrite the first one's
        // only terminal callback.
        if (_pendingConfirm.value != null) {
            onOutcome(
                RendererActionOutcome.NotAdmitted(
                    com.calebc42.ebp.wire.UnsafeAdmissionReason.Overloaded,
                ),
            )
            return true
        }
        _pendingConfirm.value = PendingConfirm(
            prompt, surface, descriptor, value, injected, fields, secret,
            sourceId, onOutcome, secretAttempt,
            sourcePath = sourcePath,
            title = obj?.stringOr("title")?.takeIf { it.isNotEmpty() },
            icon = obj?.stringOr("icon")?.takeIf { it.isNotEmpty() },
            confirmLabel = obj?.stringOr("confirm_label")?.takeIf { it.isNotEmpty() },
            dismissLabel = obj?.stringOr("dismiss_label")?.takeIf { it.isNotEmpty() })
        return true
    }

    private fun dispatch(surface: String, descriptor: JsonObject, value: JsonElement?,
                         injected: JsonObject?, fields: JsonObject?,
                         secret: RendererVolatileSecret?, sourceId: String?,
                         secretAttempt: SecretActionAttempt?,
                         onOutcome: (RendererActionOutcome) -> Unit,
                         sourcePath: String? = null) {
        val forwardedDescriptor =
            immediateRemoteSurfaceOpenTarget(surface, descriptor, secret, sourceId)
                ?.let { target ->
                    runCatching { onOpenSurface(target) }
                    JsonObject(descriptor - "open_surface")
                }
                ?: descriptor
        dispatchExecutor.execute {
            if (secret != null) {
                if (secretAttempt?.isPending() != true) return@execute
                val captured = secret.fieldsOrNull() ?: return@execute
                val activeEngine = secretAttempt.engine
                try {
                    if (surface.startsWith("dialog:")) {
                        activeEngine?.dispatchDialogSecretAction(
                            surface.removePrefix("dialog:"),
                            forwardedDescriptor,
                            captured,
                            secret.secretIds,
                            sourceId,
                        ) { outcome -> onOutcome(renderOutcome(outcome)) }
                            ?: onOutcome(rendererNotReadyOutcome())
                    } else {
                        activeEngine?.dispatchSecretAction(
                            surface,
                            forwardedDescriptor,
                            captured,
                            secret.secretIds,
                            sourceId,
                        ) { outcome -> onOutcome(renderOutcome(outcome)) }
                            ?: onOutcome(rendererNotReadyOutcome())
                    }
                } finally {
                    secretAttempt.releaseAfterDispatch()
                }
                return@execute
            }
            if (surface == CONTEXTLESS_PLATFORM) {
                val supplied = injected ?: JsonObject(emptyMap())
                val activeEngine = engine
                // Accepted platform-slot builtins are receiver-local and must
                // remain usable while a replacement connection is challenged
                // or syncing. The persisted slot was profile-validated when
                // accepted, so it does not need a transient session grant.
                if ("builtin" in forwardedDescriptor) {
                    deliverOutcome(onOutcome, executeColdPlatformBuiltin(forwardedDescriptor))
                } else if (activeEngine != null) {
                    activeEngine.dispatchContextlessAction(forwardedDescriptor, supplied) { outcome ->
                        completeOutcome(onOutcome, outcome)
                    }
                } else {
                    val args = buildJsonObject {
                        forwardedDescriptor.objOrNull("args")?.forEach { (key, item) -> put(key, item) }
                        supplied.forEach { (key, item) -> put(key, item) }
                    }
                    dispatchContextless(
                        queue,
                        CompanionStores.MAX_EVENT_BYTES,
                        forwardedDescriptor,
                        args,
                        stores.liveSession,
                        callback = { status, error ->
                        deliverOutcome(onOutcome, contextlessRendererOutcome(status, error))
                        },
                    )
                }
                return@execute
            }
            val traceVariant = forwardedDescriptor.stringOr("builtin") == "variant.switch"
            if (traceVariant) platform.trace.begin("EBP variant.switch")
            try {
                if (traceVariant && !surface.startsWith("dialog:")) {
                    variantEngineRoute.withCurrent { activeEngine ->
                        // Reading CLOSED under the engine monitor also makes
                        // the old reader's terminal work happen-before the
                        // direct SurfaceStore mutation.
                        val activeState = activeEngine?.let {
                            synchronized(it) { it.state }
                        }
                        if (shouldCommitVariantOffline(activeState)) {
                            when (val result = commitOfflineVariantSwitch(
                                store, surface, forwardedDescriptor,
                                MAX_INPUT_STATE_BYTES)) {
                                is OfflineVariantSwitchResult.Applied ->
                                    _variantSelections.update { selections ->
                                        selections +
                                            ((surface to result.id) to result.value)
                                    }.also {
                                        deliverOutcome(onOutcome,
                                            RendererActionOutcome.LocallyCompleted)
                                    }
                                OfflineVariantSwitchResult.NoChange ->
                                    deliverOutcome(onOutcome,
                                        RendererActionOutcome.LocallyCompleted)
                                OfflineVariantSwitchResult.StorageFailed -> {
                                    onQueueProblem(VARIANT_SAVE_FAILURE_MESSAGE)
                                    deliverOutcome(onOutcome,
                                        RendererActionOutcome.NotAdmitted(
                                            com.calebc42.ebp.wire.UnsafeAdmissionReason.StorageFailed))
                                }
                            }
                        } else {
                            // CONNECTED/CHALLENGED/SYNCING/READY all use the
                            // engine so a pre-READY occurrence is recorded in
                            // syncingDirty and READY ordering stays intact.
                            activeEngine?.dispatchAction(
                                surface, forwardedDescriptor, value, injected, sourceId, sourcePath,
                            ) { outcome -> completeOutcome(onOutcome, outcome) }
                                ?: deliverOutcome(onOutcome,
                                    rendererNotReadyOutcome())
                        }
                    }
                    return@execute
                }
                val activeEngine = engine
                // SPEC 18.1/14.4: a `dialog:` context dispatches in DIALOG
                // context — dialog_id, no surface/revision.  The generic path
                // resolved a revision for the pseudo-surface, got null, and
                // silently dropped every remote descriptor inside a dialog
                // (found by the JA-5 device gate).  Routed HERE so a parked
                // confirmation resumes through the same fork.
                if (surface.startsWith("dialog:"))
                    activeEngine?.dispatchDialogAction(
                        surface.removePrefix("dialog:"), forwardedDescriptor, value,
                        fields, sourceId,
                    ) { outcome -> completeOutcome(onOutcome, outcome) }
                        ?: deliverOutcome(onOutcome, rendererNotReadyOutcome())
                // SPEC 13.8.5/14.3: the engine injects `item` from the
                // source node's identity path when it sits in a template.
                else if (activeEngine != null) activeEngine.dispatchAction(
                    surface, forwardedDescriptor, value, injected, sourceId, sourcePath,
                ) { outcome ->
                    if (outcome is ActionAdmissionOutcome.SafelyAdmitted &&
                        outcome.evidence == SafeAdmissionEvidence.RemoteAccepted
                    ) {
                        syncDefaultAppSurfaceOnAcceptedAction(surface, forwardedDescriptor)
                    }
                    completeOutcome(onOutcome, outcome)
                }
                else {
                    val target = forwardedDescriptor.stringOr("open_surface")
                    if (target.isNotEmpty()) {
                        runCatching { onOpenSurface(target) }
                    }
                    deliverOutcome(onOutcome, rendererNotReadyOutcome())
                }
            } finally {
                if (traceVariant) platform.trace.end()
            }
        }
    }

    private fun executeColdPlatformBuiltin(descriptor: JsonObject): RendererActionOutcome =
        runCatching {
            when (descriptor.stringOr("builtin")) {
                "trigger.fire" -> {
                    if (!stores.fireManualFromHost(descriptor.stringOr("id"))) {
                        return RendererActionOutcome.NotAdmitted(
                            com.calebc42.ebp.wire.UnsafeAdmissionReason.InvalidContext,
                        )
                    }
                }
                "clipboard.copy" -> platform.clipboard.copy("EBP", descriptor.stringOr("text"))
                // Amendment #208: the engine validated the scheme at accept
                // time; the platform's own viewer opens it.
                "uri.open" -> platform.uriOpener?.open(descriptor.stringOr("uri"))
                    ?: platform.log.w("EbpBridge", "uri.open reached a host without a viewer")
                "surface.open" -> onOpenSurface(descriptor.stringOr("surface"))
                "companion.settings.open" -> onOpenSettings()
                else -> return RendererActionOutcome.NotAdmitted(
                    com.calebc42.ebp.wire.UnsafeAdmissionReason.InvalidContext,
                )
            }
            RendererActionOutcome.LocallyCompleted
        }.getOrElse {
            RendererActionOutcome.NotAdmitted(
                com.calebc42.ebp.wire.UnsafeAdmissionReason.Unknown,
            )
        }

    private fun contextlessRendererOutcome(
        status: String?,
        error: JsonObject?,
    ): RendererActionOutcome = when (status) {
        "queued" -> RendererActionOutcome.SafelyAdmitted(
            SafeAdmissionEvidence.DurableQueued)
        "accepted" -> RendererActionOutcome.SafelyAdmitted(
            SafeAdmissionEvidence.RemoteAccepted)
        "duplicate" -> RendererActionOutcome.SafelyAdmitted(
            SafeAdmissionEvidence.RemoteDuplicate)
        else -> RendererActionOutcome.NotAdmitted(
            com.calebc42.ebp.wire.UnsafeAdmissionReason.Unknown,
            error,
        )
    }

    /** Renderer occurrence -> the one confirmation/admission/delivery path. */
    override fun dispatch(
        request: RendererActionRequest,
        onOutcome: (RendererActionOutcome) -> Unit,
    ): ActionHandoff {
        val surface = when (val context = request.context) {
            is RendererActionContext.Surface -> context.surface
            is RendererActionContext.Dialog -> "dialog:${context.dialogId}"
        }
        val secret = request.secret
        val secretAttempt = secret?.let { capture ->
            val boundEngine = engine
            SecretActionAttempt(
                engine = boundEngine,
                capture = capture,
                scheduler = SystemSecretDeadlineScheduler,
                abortTransport = ::abortSecretTransport,
                beforeTimeout = { attempt ->
                    if (_pendingConfirm.value?.secretAttemptToken === attempt) {
                        _pendingConfirm.value = null
                    }
                },
                terminal = { outcome ->
                    deliverOutcome(
                        callback = { delivered ->
                            capture.erase()
                            onOutcome(delivered)
                        },
                        outcome = outcome,
                    )
                },
            )
        }
        val oneShot: (RendererActionOutcome) -> Unit = if (secretAttempt != null) {
            secretAttempt::complete
        } else {
            RendererOutcomeGate(onOutcome)::complete
        }
        val invalidUntypedFields =
            request.context is RendererActionContext.Surface &&
                request.fields?.isNotEmpty() == true
        if (invalidUntypedFields || (request.fields != null && secret != null)) {
            val invalid = RendererActionOutcome.NotAdmitted(
                com.calebc42.ebp.wire.UnsafeAdmissionReason.ContentInvalid,
            )
            if (secretAttempt != null) oneShot(invalid)
            else deliverOutcome(oneShot, invalid)
            return ActionHandoff.HandedOff
        }
        if (parkIfConfirmed(
                surface, request.descriptor, request.value, request.injected,
                request.fields, secret, request.sourceId, secretAttempt, oneShot,
                request.sourcePath,
            )) return ActionHandoff.HandedOff
        // SPEC 14.2 `surface.open` is receiver-local host-shell navigation
        // and moves no EBP state, so it is taken here, on the caller's
        // thread, instead of queueing behind every inbound chunk on the
        // process actor (PLAN-responsiveness C1). The descriptor came from
        // an accepted snapshot; an absent target is a safe no-op where the
        // host shell opens it.
        localSurfaceOpenTarget(request.context, request.descriptor, secret)?.let { target ->
            val outcome = runCatching { onOpenSurface(target) }.fold(
                onSuccess = { RendererActionOutcome.LocallyCompleted },
                onFailure = {
                    RendererActionOutcome.NotAdmitted(
                        com.calebc42.ebp.wire.UnsafeAdmissionReason.Unknown,
                    )
                },
            )
            deliverOutcome(oneShot, outcome)
            return ActionHandoff.HandedOff
        }
        dispatch(
            surface, request.descriptor, request.value, request.injected,
            request.fields, secret, request.sourceId, secretAttempt, oneShot,
            request.sourcePath,
        )
        return ActionHandoff.HandedOff
    }

    /** Close only the transport that owned the expiring secret occurrence. */
    private fun abortSecretTransport(boundEngine: CompanionEngine?) {
        if (boundEngine == null) return
        boundEngine.runCatching { close("password submission deadline") }
        engineTransports.remove(boundEngine)?.runCatching { abort("password submission deadline") }
    }

    /** SPEC 14.6: renderer edit -> draft + state.changed publication. */
    override fun publishState(surface: String, id: String, value: JsonElement?, caret: Int?) {
        dispatchExecutor.execute { engine?.publishState(surface, id, value, caret) }
    }

    private fun completeOutcome(
        callback: (RendererActionOutcome) -> Unit,
        outcome: ActionAdmissionOutcome,
    ) {
        deliverOutcome(callback, renderOutcome(outcome))
    }

    /** Convert at the session thread so a pre-deadline result cancels on time. */
    private fun renderOutcome(outcome: ActionAdmissionOutcome): RendererActionOutcome {
        val rendered = when (outcome) {
            is ActionAdmissionOutcome.SafelyAdmitted ->
                RendererActionOutcome.SafelyAdmitted(outcome.evidence)
            is ActionAdmissionOutcome.NotAdmitted ->
                RendererActionOutcome.NotAdmitted(outcome.reason, outcome.error)
            ActionAdmissionOutcome.LocallyCompleted ->
                RendererActionOutcome.LocallyCompleted
        }
        if (rendered is RendererActionOutcome.NotAdmitted) {
            rendered.error?.let {
                onQueueProblem(it.stringOr("message", "queue error"))
            }
        }
        return rendered
    }

    /** When the last offline-drop notice was shown, for throttling. */
    @Volatile private var lastOfflineDropNoticeMs = 0L

    /**
     * SPEC 15.1 discards a `drop` action while no READY session exists, and
     * with no engine at all nothing can even be queued, so a tap on Save or
     * any other control would otherwise do nothing at all.
     * Say so, at most once per [OFFLINE_DROP_NOTICE_INTERVAL_MS] so a run of
     * taps does not stack toasts.
     */
    private fun noticeOfflineDrop() {
        val now = System.currentTimeMillis()
        if (now - lastOfflineDropNoticeMs < OFFLINE_DROP_NOTICE_INTERVAL_MS) return
        lastOfflineDropNoticeMs = now
        onToast(platform.wording.offlineDropNotice)
    }

    private fun deliverOutcome(
        callback: (RendererActionOutcome) -> Unit,
        outcome: RendererActionOutcome,
    ) {
        if (outcome is RendererActionOutcome.NotAdmitted &&
            (outcome.reason == UnsafeAdmissionReason.OfflineDrop ||
                outcome.reason == UnsafeAdmissionReason.NotReady)
        ) {
            noticeOfflineDrop()
        }
        platform.uiExecutor.execute { callback(outcome) }
    }

    private fun rendererNotReadyOutcome() = RendererActionOutcome.NotAdmitted(
        com.calebc42.ebp.wire.UnsafeAdmissionReason.NotReady,
    )

    // A tiny scope for the fire-and-forget cache bind (SPEC 17.2 identity
    // scoping); the cache owns its own IO scope for the fetches themselves.
    private val cacheScope = kotlinx.coroutines.CoroutineScope(
        kotlinx.coroutines.SupervisorJob() + kotlinx.coroutines.Dispatchers.Default)

    // T3/LD-2: display generations for stateful nodes, keyed (surface, id).
    // Republished with every accepted snapshot; a widget's remember key
    // carries its epoch, so a value the SNAPSHOT decided reseeds the widget
    // while a value the user is still editing does not.
    private val _inputDisplays =
        MutableStateFlow<Map<Pair<String, String>, InputDisplay>>(emptyMap())
    override val inputDisplays: StateFlow<Map<Pair<String, String>, InputDisplay>>
        get() = _inputDisplays

    override val maxFieldBytes: Int = CompanionStores.MAX_FIELD_BYTES.toInt()
    override val maxEditorBytes: Int = CompanionStores.MAX_EDITOR_BYTES.toInt()

    // A variant switch changes which already-authored branch is placed. Keep
    // it out of the root inputDisplays subscription: invalidating the whole
    // surface would defeat the retained-presentation fast path.
    private val _variantSelections =
        MutableStateFlow<Map<Pair<String, String>, String>>(emptyMap())
    override val variantSelections: StateFlow<Map<Pair<String, String>, String>>
        get() = _variantSelections

    // Acceptance-time presentation incarnations. SurfaceSpec projection is a
    // conflated StateFlow, so remove -> byte-identical re-add may skip the
    // null on the UI thread. These latest-value tokens still change and force
    // both the surface root and re-added retained owners to start fresh.
    private val retainedPresentationTracker =
        RetainedPresentationIncarnationTracker()
    // C2c: one serial presentation thread; see SurfacePresenter.
    private val presenter = SurfacePresenter(
        onFailure = { surface, failure ->
            platform.log.e("EbpBridge", "presentation of $surface failed", failure)
        },
        onTiming = { surface, waitNanos, runNanos ->
            platform.log.d(
                STAGE_LOG_TAG,
                "present $surface wait=${waitNanos / 1000}us run=${runNanos / 1000}us",
            )
        },
    )
    private val _surfacePresentationIncarnations =
        MutableStateFlow<Map<String, Any>>(emptyMap())
    val surfacePresentationIncarnations: StateFlow<Map<String, Any>>
        get() = _surfacePresentationIncarnations
    // SPEC 13.4: the view each multi-view app surface shows, published
    // just before its node. The surface root keeps one saveable state per
    // view, so a pushed screen opens at its top and Back finds its parent
    // where the user left it.
    private val _surfaceViews = MutableStateFlow<Map<String, SurfaceViews>>(emptyMap())
    val surfaceViews: StateFlow<Map<String, SurfaceViews>>
        get() = _surfaceViews
    private val _retainedPresentationIncarnations =
        MutableStateFlow<Map<Pair<String, String>, Long>>(emptyMap())
    override val retainedPresentationIncarnations:
        StateFlow<Map<Pair<String, String>, Long>>
        get() = _retainedPresentationIncarnations

    /** Project from the complete stored spec, not resolveView(current): a
     * local view switch must not retire presentation identities that remain
     * authored in another view of the same accepted surface. */
    private fun publishPresentationIncarnations(
        surface: String,
        revision: Long? = store.revisionOf(surface),
        spec: JsonObject? = store.spec(surface),
    ) {
        val projection = retainedPresentationTracker.accept(surface, revision, spec)
        _surfacePresentationIncarnations.value = projection.surfaceRoots
        _retainedPresentationIncarnations.value = projection.saveableOwners
    }

    // T2/LD-5: the editor mirrors, keyed (document, editor_id). RenderEditor
    // collects this and adopts on epoch change; see EditorMirror above.
    private val mirrorEpoch = AtomicLong(0)
    private val _editorMirrors =
        MutableStateFlow<Map<Pair<String, String>, EditorMirror>>(emptyMap())
    override val editorMirrors: StateFlow<Map<Pair<String, String>, EditorMirror>>
        get() = _editorMirrors
    private val retainedEditorSeeds =
        ConcurrentHashMap<Pair<String, String>, EditorSeed>()

    /** Copy one serialized session into the process-volatile reconnect seed. */
    private fun rememberEditorSeed(s: EditorSession) {
        retainedEditorSeeds[s.document to s.editorId] = EditorSeed(
            s.shadow,
            ScalarPos(s.cursor),
            ScalarPos(s.selStart),
            ScalarPos(s.selEnd),
        )
    }

    /** Publish S as the display's text authority. Caret converts scalar ->
     * UTF-16 against the shadow through the one named conversion pair.
     * Called under the engine monitor (editorListener) or inside a
     * withEditor block — session reads are never torn. */
    private fun publishMirror(s: EditorSession) {
        val text = s.shadow
        rememberEditorSeed(s)
        val m = EditorMirror(
            text,
            utf16PosIn(text, ScalarPos(s.cursor)).v,
            utf16PosIn(text, ScalarPos(s.selStart)).v,
            utf16PosIn(text, ScalarPos(s.selEnd)).v,
            s.seq, mirrorEpoch.incrementAndGet())
        _editorMirrors.value =
            _editorMirrors.value + ((s.document to s.editorId) to m)
    }

    /** Return the latest surviving displayed session seed for reconnect. */
    private fun retainedEditorSeed(document: String, editorId: String): EditorSeed? =
        retainedEditorSeeds[document to editorId]

    /** Prune volatile display state that no accepted editor still owns. */
    private fun retainLiveEditors(keys: Set<Pair<String, String>>) {
        _editorMirrors.update { mirrors -> mirrors.filterKeys(keys::contains) }
        _editorAnnotations.update { values -> values.filterKeys(keys::contains) }
        _completionOffers.update { values -> values.filterKeys(keys::contains) }
        _offerViews.update { values -> values.filterKeys(keys::contains) }
        _candidateDocs.update { values -> values.filterKeys(keys::contains) }
        retainedEditorSeeds.keys.filter { it !in keys }.forEach(retainedEditorSeeds::remove)
        candidateDocSlots.keys.filter { it !in keys }.forEach { key ->
            candidateDocSlots.remove(key)?.retire()
        }
    }

    // SPEC 19.5: annotations, keyed (document, editor_id) exactly like the
    // mirrors beside them — which is why the wire listener carries the
    // document at all. RenderEditor collects this and rebuilds its
    // transformation on the epoch.
    private val annotationEpoch = AtomicLong(0)
    private val _editorAnnotations =
        MutableStateFlow<Map<Pair<String, String>, EditorAnnotationState>>(emptyMap())
    override val editorAnnotations: StateFlow<Map<Pair<String, String>, EditorAnnotationState>>
        get() = _editorAnnotations

    /**
     * Absorb one validated §19.5 batch. The engine has already refused
     * anything whose session or seq does not match the live editor and
     * range-checked every entry, so the remaining work is the domain change:
     * scalar offsets to UTF-16 against the SHADOW those offsets index.
     *
     * The shadow is read from the engine rather than from the mirror map,
     * because a mirror is only published when the text CHANGES — an editor
     * that has been open and idle has no mirror entry at all, and that is
     * exactly the state a first fontify push arrives in.
     */
    private fun absorbAnnotation(
        method: String, document: String, editorId: String, params: JsonObject,
    ) {
        val e = engine ?: return
        val text = e.withEditor(document, editorId) { it.shadow } ?: return
        val key = document to editorId
        val prior = _editorAnnotations.value[key] ?: EditorAnnotationState()
        val next = when (method) {
            "fontify.show" -> prior.copy(fontify = parseFontify(params, text))
            "diagnostics.show" -> prior.copy(
                diagnostics = parseDiagnostics(params, text),
            )
            "eldoc.show" -> prior.copy(eldoc = parseEldoc(params))
            else -> return
        }
        _editorAnnotations.value = _editorAnnotations.value +
            (key to next.copy(epoch = annotationEpoch.incrementAndGet()))
    }

    /** Drop every display-side trace of one editor. The engine's close hook is
     * the only event that ends a session short of transport loss. */
    private fun forgetEditor(document: String, editorId: String) {
        val key = document to editorId
        _editorMirrors.update { it - key }
        _completionOffers.update { it - key }
        _offerViews.update { it - key }
        _editorAnnotations.update { it - key }
        retainedEditorSeeds.remove(key)
        // The editor is gone for good: REMOVE the slot instance (the
        // in-place retire is for offer death under a live editor). A
        // conclusion still in flight lands on its captured instance,
        // now orphaned — harmless by construction.
        candidateDocSlots.remove(key)?.retire()
        _candidateDocs.update { it - key }
    }

    // SPEC 19.3 (JC-4b): completion offers, keyed (document, editor_id).
    // RenderEditor collects this and shows a dropdown; an offer is REPLACED
    // by the next one and cleared when its editor's text moves, so a stale
    // candidate list can never be tapped.
    private val offerEpoch = AtomicLong(0)
    private val _completionOffers =
        MutableStateFlow<Map<Pair<String, String>, CompletionOffer>>(emptyMap())
    override val completionOffers: StateFlow<Map<Pair<String, String>, CompletionOffer>>
        get() = _completionOffers

    /** SPEC 19.3: ask Emacs to complete at the caret. The (session, seq,
     * cursor) the request was issued against ride along so a later selection
     * is validated against THAT state, not against whatever the engine holds
     * when the user finally taps. */
    override fun requestEditorCompletion(document: String, editorId: String) {
        dispatchExecutor.execute {
            engine?.requestCompletion(document, editorId) {
                prefix, cands, session, seq, cursor ->
                val list = cands.mapNotNull { e ->
                    (e as? JsonObject)?.let { c ->
                        CompletionCandidate(
                            c.stringOr("label"),
                            c.stringOr("annotation").takeIf { it.isNotEmpty() },
                            // SPEC 19.3: `insert` defaults to `label` on
                            // ABSENCE only — an explicit "" is a selection
                            // that DELETES the prefix, and rewriting it to
                            // the label emitted a wrong edit on accept.
                            if ("insert" in c) c.stringOr("insert")
                            else c.stringOr("label"),
                            c.stringOr("kind").takeIf { it.isNotEmpty() })
                    }
                }
                // The engine invokes this only when the tracker armed, so
                // candidates and view publish as ONE event: rows shown are
                // rows the tracker will validate.
                _completionOffers.update {
                    it + ((document to editorId) to CompletionOffer(
                        prefix, list, session, seq, cursor,
                        offerEpoch.incrementAndGet()))
                }
                _offerViews.update {
                    it + ((document to editorId) to
                        CompletionOfferView(prefix, "", true))
                }
                // R5: a fresh offer is a new epoch — any published doc and
                // any in-flight fetch belong to the one it replaced.
                retireCandidateDoc(document to editorId)
            }
        }
    }

    /** SPEC 19.3: accept a candidate — a local edit replacing the prefix.
     * The engine refuses a selection whose session/seq/cursor have moved,
     * so a stale tap is a no-op rather than a wrong edit (SPEC 19.2). */
    override fun selectEditorCompletion(
        document: String,
        editorId: String,
        label: String,
        insert: String,
    ) {
        clearCompletions(document, editorId)
        dispatchExecutor.execute {
            val e = engine ?: return@execute
            // Amendments #170/#171: the engine validates membership and the
            // emission-time re-proof against the ACTIVE predicate, then
            // emits the accept-stamped delta through the funnel.
            e.selectCompletion(document, editorId, label, insert,
                completionNarrowing)
            // The mirror republishes on BOTH arms (R5 device gate finding,
            // pre-existing since JC-4b): a successful accept's splice
            // originates in the ENGINE, not the field — localEditorEdit
            // fires no display listener for local edits — so without this
            // the field keeps the PRE-TAP text until the next keystroke
            // bounces off the amendment-#100 stale-base gate and snaps
            // back, swallowing that keystroke. The engine caret already
            // follows the insertion (EditorSession.splice, Emacs's
            // SET_PT), so the adopted TextFieldValue lands complete.
            e.withEditor(document, editorId) { publishMirror(it) }
            publishOfferViewFor(document, editorId)
        }
    }

    /** Amendment #171: the ACTIVE narrowing predicate - receiver-local
     * presentation, user-settable, persisted; strict is the reference
     * default. No wire member anywhere: Emacs cannot tell the policies
     * apart, which is what made this a setting instead of a schism. */
    override var completionNarrowing: CompletionNarrowing = platform.settings.completionNarrowing
        set(value) {
            field = value
            platform.settings.completionNarrowing = value
        }

    /** Rich live preview for prose editors: receiver-local presentation,
     * device-wide and persisted, with no wire member. */
    private val editorRichModeState = MutableStateFlow(platform.settings.editorRichMode)
    override val editorRichMode: StateFlow<Boolean> = editorRichModeState.asStateFlow()

    override fun setEditorRichMode(enabled: Boolean) {
        editorRichModeState.value = enabled
        platform.settings.editorRichMode = enabled
    }

    // Amendment #171 (R4 review): the tracker's render-facing view as
    // OBSERVED state, keyed like the offers beside it. The composition
    // reads THIS — never the engine — for two structural reasons: the
    // engine monitor is held across blocking socket writes, so a
    // per-keystroke or per-recomposition @Synchronized read can stall the
    // main thread behind the transport; and a synchronous read races the
    // dispatch executor, showing pre-splice tracker state (a killed
    // offer's dropdown ghosting until the next reply). Published at every
    // tracker mutation: armed in the completion callback, refreshed after
    // every local splice ON the executor (ordered after the splice), and
    // by the editor listener for engine-internal advances (edit.apply,
    // edit.resync).
    private val _offerViews =
        MutableStateFlow<Map<Pair<String, String>, CompletionOfferView>>(emptyMap())
    override val completionOfferViews:
        StateFlow<Map<Pair<String, String>, CompletionOfferView>>
        get() = _offerViews

    /** Publish VIEW for KEY; a dead tracker retires the candidates with
     * it — the reconciliation that used to run synchronously in the
     * renderer, now ordered after the mutation it reflects. */
    private fun publishOfferView(key: Pair<String, String>,
                                 view: CompletionOfferView?) {
        if (view == null || !view.active) {
            _offerViews.update { it - key }
            _completionOffers.update { it - key }
            retireCandidateDoc(key)
        } else _offerViews.update { it + (key to view) }
    }

    /** Read the live tracker (off the main thread) and publish it. */
    private fun publishOfferViewFor(document: String, editorId: String) {
        publishOfferView(document to editorId,
            engine?.completionOfferView(document, editorId))
    }

    /** Drop any offer for this editor: the caret moved, or one was taken. */
    fun clearCompletions(document: String, editorId: String) {
        _completionOffers.update { it - (document to editorId) }
        _offerViews.update { it - (document to editorId) }
        retireCandidateDoc(document to editorId)
    }

    // SPEC 19.3 (amendment #172, R5): lazy candidate documentation. The
    // published doc is OBSERVED state like the offer views beside it;
    // the composition never reads the engine. One outstanding request
    // per editor (the SPEC's SHOULD) via CandidateDocSlot's latest-wins
    // arm; the frozen (session, seq) comparand comes from the PUBLISHED
    // offer — the engine tracker has no session field and its
    // expectedSeq mutates per qualifying splice, so only the offer holds
    // the retained reply's pair.
    private val candidateDocSlots =
        ConcurrentHashMap<Pair<String, String>, CandidateDocSlot>()
    private val _candidateDocs =
        MutableStateFlow<Map<Pair<String, String>, CandidateDocument>>(emptyMap())
    override val candidateDocuments:
        StateFlow<Map<Pair<String, String>, CandidateDocument>>
        get() = _candidateDocs

    /** A row was long-pressed. EPOCH is the epoch of the offer the row
     * was COMPOSED from, not whatever is published when the executor
     * runs: offer publication happens on the reader thread under the
     * engine monitor, so a fresh reply can land between the gesture and
     * this task — pairing the NEW offer's frozen (session, seq) with the
     * OLD index would pass every staleness gate on both endpoints and
     * document a candidate the user never highlighted (R5 review F11). */
    override fun requestCandidateDocument(
        document: String,
        editorId: String,
        index: Int,
        epoch: Long,
    ) {
        dispatchExecutor.execute {
            val key = document to editorId
            val offer = _completionOffers.value[key] ?: return@execute
            if (!offerEpochCurrent(offer.epoch, epoch)) return@execute
            val slot = candidateDocSlots.getOrPut(key) { CandidateDocSlot() }
            // Latest wins: null means the desired pair was recorded
            // behind the in-flight one and issues at its conclusion.
            val flight = slot.request(epoch, index) ?: return@execute
            issueCandidateDoc(key, offer, slot, flight)
        }
    }

    /** Issue one flight against SLOT — the INSTANCE the flight was
     * minted from, threaded through rather than re-resolved by key at
     * conclusion time (R5 review): per-instance tickets restart at 1,
     * so a stale conclusion for a discarded instance would otherwise
     * match a FRESH instance's first flight and disown it mid-air.
     * The conclusion (reader thread) publishes into a LIVE offer only —
     * re-checked at publish time, not just slot identity. */
    private fun issueCandidateDoc(key: Pair<String, String>,
                                  offer: CompletionOffer,
                                  slot: CandidateDocSlot,
                                  flight: CandidateDocSlot.Flight) {
        val e = engine
        val sent = e != null && e.requestCandidateDoc(
            key.first, key.second, offer.session, offer.sequence, flight.index) { doc ->
            // EVERY conclusion lands here — a doc, an explicit "", or
            // null for error/malformed/discarded (the engine split
            // conclusion from publication so a single 1201 can never
            // wedge this slot).
            if (doc != null) {
                val live = _completionOffers.value[key]
                if (offerEpochCurrent(live?.epoch, flight.epoch))
                    _candidateDocs.update {
                        it + (key to CandidateDocument(flight.index, doc,
                            flight.epoch))
                    }
            }
            concludeAndPump(key, slot, flight.ticket)
        }
        // Gate refusal (no engine, editor not OPEN, session not READY):
        // no conclusion will ever arrive for this flight — conclude it
        // here so the slot frees and any desired pair drains.
        if (!sent) concludeAndPump(key, slot, flight.ticket)
    }

    /** Conclude TICKET on SLOT, then issue whatever desired pair still
     * names the live offer — freeing dead ones as they surface, so no
     * armed flight is ever left unowned. */
    private fun concludeAndPump(key: Pair<String, String>,
                                slot: CandidateDocSlot, ticket: Long) {
        var next = slot.concluded(ticket)
        while (next != null) {
            val live = _completionOffers.value[key]
            if (live != null && offerEpochCurrent(live.epoch, next.epoch)) {
                issueCandidateDoc(key, live, slot, next)
                return
            }
            next = slot.concluded(next.ticket)
        }
    }

    /** Docs retire wherever the offer dies. The slot retires IN PLACE —
     * the instance stays in the map so an in-flight request keeps
     * occupying it and a long-press on the fresh offer QUEUES behind
     * the old flight's conclusion instead of double-issuing (the
     * one-outstanding SHOULD, R5 review); only [forgetEditor] and the
     * serve() teardown remove instances. */
    private fun retireCandidateDoc(key: Pair<String, String>) {
        candidateDocSlots[key]?.retire()
        _candidateDocs.update { it - key }
    }

    /** SPEC 19.3: a synchronized editor's local edit -> shadow + edit.delta.
     * BASE is the view's pre-edit text: the engine refuses a splice derived
     * from a superseded document (amendment #100), which is what makes a
     * keystroke racing an inbound edit.apply safe. Any refusal — stale base,
     * no OPEN session in READY, or past max_editor_bytes ("as if the editor
     * were read-only", SPEC 19.4) — publishes the unchanged shadow so the
     * field snaps back instead of silently diverging. */
    override fun publishEditorEdit(
        document: String,
        editorId: String,
        start: ScalarPos,
        deletedScalars: Int,
        inserted: String,
        base: String,
        onOutcome: (EditorEditOutcome) -> Unit,
    ) {
        dispatchExecutor.execute {
            val outcome = runCatching {
                val e = engine ?: return@runCatching EditorEditOutcome.CLOSED
                if (e.localEditorEdit(
                        document,
                        editorId,
                        start,
                        deletedScalars,
                        inserted,
                        base,
                    )
                ) {
                    e.withEditor(document, editorId, ::rememberEditorSeed)
                    EditorEditOutcome.ACCEPTED
                } else if (e.withEditor(document, editorId) { publishMirror(it) } != null) {
                    EditorEditOutcome.RECONCILE
                } else {
                    EditorEditOutcome.CLOSED
                }
            }.getOrDefault(EditorEditOutcome.CLOSED)
            if (outcome != EditorEditOutcome.CLOSED) {
                // Amendment #171: the splice extended or killed the tracker;
                // publish what it decided on the same serial executor.
                publishOfferViewFor(document, editorId)
            }
            platform.uiExecutor.execute { onOutcome(outcome) }
        }
    }

    override fun publishEditorComposition(
        document: String,
        editorId: String,
        active: Boolean,
    ) {
        dispatchExecutor.execute {
            engine?.setEditorComposing(document, editorId, active)
        }
    }

    // SPEC 19.3: the last caret REPORTED per editor, so a repeat costs
    // nothing. The spec puts throttling on the Companion, at the source, and
    // says an intermediate position never emitted is not §22.2 conflation —
    // a position already emitted is not a new one at all.
    private val lastCaret = ConcurrentHashMap<Pair<String, String>, Triple<Int, Int, Int>>()

    /** SPEC 19.3: report the caret for a synchronized editor. Best-effort
     * presentation context — never a text change — and the one signal that
     * lets an Emacs-side rider answer a POSITION rather than an edit: without
     * it every caret-keyed feature (eldoc, diagnostics targeting, completion
     * context) sees offset 0 for the life of the session. Positions are
     * Compose UTF-16; the engine converts against the shadow (LD-4). */
    override fun publishEditorCaret(
        document: String,
        editorId: String,
        cursorUtf16: Int,
        selectionStartUtf16: Int,
        selectionEndUtf16: Int,
    ) {
        val key = document to editorId
        val next = Triple(cursorUtf16, selectionStartUtf16, selectionEndUtf16)
        if (lastCaret.put(key, next) == next) return
        dispatchExecutor.execute {
            val e = engine ?: return@execute
            e.localEditorCaret(
                document,
                editorId,
                Utf16Pos(cursorUtf16),
                Utf16Pos(selectionStartUtf16),
                Utf16Pos(selectionEndUtf16),
            )
            e.withEditor(document, editorId, ::rememberEditorSeed)
        }
    }

    /** SPEC 17.7: a toolbar `command` -> non-durable edit.command
     * event.action. Positions are Compose UTF-16; the engine converts to
     * scalars against the shadow (LD-4). */
    override fun dispatchEditorCommand(
        surface: String,
        document: String,
        editorId: String,
        command: String,
        cursorUtf16: Int,
        selectionStartUtf16: Int,
        selectionEndUtf16: Int,
    ) {
        dispatchExecutor.execute {
            engine?.editorCommand(surface, document, editorId, command,
                Utf16Pos(cursorUtf16), Utf16Pos(selectionStartUtf16),
                Utf16Pos(selectionEndUtf16))
        }
    }

    /** SPEC 18.1: conclude only after the dialog response reaches the sink. */
    override fun submitDialog(
        dialogId: String,
        value: JsonElement?,
        fields: JsonObject,
        secret: RendererVolatileSecret?,
        onOutcome: (RendererActionOutcome) -> Unit,
    ): ActionHandoff {
        val boundEngine = engine
        val secretAttempt = secret?.let { capture ->
            SecretActionAttempt(
                engine = boundEngine,
                capture = capture,
                scheduler = SystemSecretDeadlineScheduler,
                abortTransport = ::abortSecretTransport,
                terminal = { outcome ->
                    deliverOutcome(
                        callback = { delivered ->
                            capture.erase()
                            onOutcome(delivered)
                        },
                        outcome = outcome,
                    )
                },
            )
        }
        val oneShot: (RendererActionOutcome) -> Unit = secretAttempt?.let {
            it::complete
        } ?: RendererOutcomeGate(onOutcome)::complete
        dispatchExecutor.execute {
            if (secret != null) {
                if (secretAttempt?.isPending() != true) return@execute
                val captured = secret.fieldsOrNull() ?: return@execute
                try {
                    boundEngine?.completeDialogSecretSubmit(
                        dialogId,
                        value,
                        captured,
                        secret.secretIds,
                    ) { outcome -> oneShot(renderOutcome(outcome)) }
                        ?: oneShot(rendererNotReadyOutcome())
                } finally {
                    secretAttempt.releaseAfterDispatch()
                }
            } else {
                boundEngine?.completeDialogSubmit(dialogId, value, fields) { outcome ->
                    completeOutcome(oneShot, outcome)
                } ?: deliverOutcome(oneShot, rendererNotReadyOutcome())
            }
        }
        return ActionHandoff.HandedOff
    }

    /** SPEC 14.1/18.1 (T3/LD-3): the authored values the engine computed for
     * this dialog's stateful nodes, so an untouched field captures its
     * logical value. Read once when the dialog is presented. */
    override fun dialogDefaults(dialogId: String): JsonObject? =
        engine?.dialogDefaults(dialogId)

    /** SPEC 18.1: dialog.dismiss builtin / platform dismissal. */
    override fun dismissDialog(dialogId: String) {
        dispatchExecutor.execute { engine?.completeDialogDismiss(dialogId) }
    }

    /** SPEC 18.3: a radial selection with its zero-based indices. */
    override fun pieMenuSelect(menuId: String, categoryIndex: Int, itemIndex: Int?) {
        dispatchExecutor.execute { engine?.selectPieMenu(menuId, categoryIndex, itemIndex) }
    }

    /** SPEC 18.3: dismiss the pie menu on an outside tap. */
    override fun pieMenuDismiss(menuId: String) {
        dispatchExecutor.execute {
            engine?.let { e ->
                // C6: the envelope comes from the wire's own SPEC 7.1 builder,
                // which emits `jsonrpc` itself — one spelling of the envelope
                // instead of a second hand-rolled one here.
                e.feed(com.calebc42.ebp.wire.encodeFrame(
                    com.calebc42.ebp.wire.notification("pie_menu.dismiss",
                        buildJsonObject { put("menu_id", menuId) }).toString()))
            }
        }
    }

    // SPEC 20.1.1: the last geometry the Activity reported, for seeding
    // sessions that begin before (or after) a recomposition.
    private var lastWindow: Pair<Int, Int>? = null

    /** SPEC 20.1.2 (#197): report the device's current locale advice to the
     * live session. The engine stores it for the welcome mirror and emits
     * `locale.changed` only when something changed, so calling this on every
     * platform broadcast is cheap and never chatty. The engine call marshals
     * through the dispatch executor like every other UI-originated call. */
    fun localeChanged() {
        val advice = runCatching { platform.locale.current() }.getOrNull() ?: return
        dispatchExecutor.execute {
            engine?.localeChanged(advice.tag, advice.hourCycle, advice.timeZone)
        }
    }

    /**
     * Send a drop-policy contextless action to the live session when READY,
     * silently dropping if offline or still syncing. Used for receiver-owned
     * metadata advice (such as the user's installed SVG icon catalog) so Emacs
     * pickers can surface custom icons without durable queue traffic.
     */
    fun notifyContextlessIfReady(action: String, args: JsonObject) {
        dispatchExecutor.execute {
            val active = engine ?: return@execute
            val state = synchronized(active) { active.state }
            if (state != SessionState.READY) return@execute
            active.dispatchContextlessAction(
                buildJsonObject {
                    put("action", action)
                    put("when_offline", "drop")
                },
                args,
            ) {}
        }
    }

    /** The platform's locale-change subscription for the life of [start] to [stop]. */
    @Volatile private var localeObserver: AutoCloseable? = null

    /** SPEC 20.1.3 (#205): report the device's current color scheme to the
     * live session. The engine stores it for the welcome mirror and emits
     * `colors.changed` only when something changed, so calling this on every
     * configuration change or wallpaper broadcast is cheap and never chatty. */
    fun colorsChanged() {
        val colors = runCatching { platform.colors.current() }.getOrNull() ?: return
        dispatchExecutor.execute {
            engine?.colorsChanged(colors.dark, colors.light, colors.darkScheme)
        }
    }

    /** The platform's colors-change subscription for the life of [start] to [stop]. */
    @Volatile private var colorsObserver: AutoCloseable? = null

    /** SPEC 20.1.1: the Activity reports window geometry here on first
     * composition and every configuration change. The caller is the COMPOSE
     * UI thread and windowChanged may emit a notification — a socket write —
     * so the engine call marshals through the dispatch executor exactly like
     * every other UI-originated engine call (NetworkOnMainThreadException
     * killed the whole process on rotation before it did). */
    fun windowChanged(widthDp: Int, heightDp: Int) {
        lastWindow = widthDp to heightDp
        dispatchExecutor.execute { engine?.windowChanged(widthDp, heightDp) }
    }

    /** The views of SURFACE's multi-view spec and the one shown; null for
     * a single-view spec or a removed surface. */
    private fun surfaceViewsOf(surface: String): SurfaceViews? {
        val spec = store.spec(surface) ?: return null
        val views = spec.objOrNull("views") ?: return null
        val name = store.currentView(surface) ?: spec.stringOr("initial_view")
        return SurfaceViews(name, views.keys)
    }

    private fun publishSurfaceViews(surface: String, views: SurfaceViews?) {
        _surfaceViews.update {
            if (views == null) it - surface else it + (surface to views)
        }
    }

    /** SPEC 13.4/14.2: resolve a multi-view spec to the view being shown;
     * a single-view spec passes through. */
    private fun resolveView(surface: String): JsonObject? {
        val spec = store.spec(surface) ?: return null
        val views = spec.objOrNull("views") ?: return spec
        val name = store.currentView(surface) ?: spec.stringOr("initial_view")
        return views.objOrNull(name)
    }

    private fun serve(connection: CompanionConnection, generation: Long): ServeOutcome {
        val out = connection.output
        val engine = variantEngineRoute.prepare(generation) {
            CompanionEngine(sessionConfig(), store, queue, reminders, triggers, firing) { bytes ->
                // The sink runs on whatever thread emits — the reader, the pump,
                // or the UI dispatch executor. A peer that went away mid-write
                // MUST NOT crash that thread (and with it the app): close the
                // socket so the reader loop unwinds through engine.close().
                try {
                    out.write(bytes)
                    out.flush()
                } catch (failure: java.io.IOException) {
                    connection.runCatching { close() }
                    throw failure
                }
            }
        } ?: return ServeOutcome(reachedReady = false)
        engine.wakeListener = onWake
        // Installed before activation, so every renderer-visible engine has
        // an exact transport the hard password deadline can abort.
        engineTransports[engine] = connection
        // SPEC 20.1.1: seed the new session with the last-known geometry so
        // the welcome can mirror it before the Activity recomposes.
        lastWindow?.let { (w, h) -> engine.windowChanged(w, h) }
        // SPEC 20.1.2: seed the locale advice too, so the welcome mirrors it.
        runCatching { platform.locale.current() }.getOrNull()
            ?.let { engine.localeChanged(it.tag, it.hourCycle, it.timeZone) }
        // SPEC 20.1.3 (#205): and the device colors, so the FIRST snapshot
        // can be authored in them.
        runCatching { platform.colors.current() }.getOrNull()
            ?.let { engine.colorsChanged(it.dark, it.light, it.darkScheme) }
        // SPEC 18.2.1: the event-driven snackbar routes to whichever
        // scaffold host is on screen.
        engine.snackbarListener = { message, action, duration, respond ->
            // The consumer answers from the COMPOSE UI thread when the
            // snackbar leaves the screen; the reply is a socket write, so it
            // marshals through the dispatch executor like every other
            // UI-originated engine call.
            com.calebc42.jetpacs.material3.SnackbarRaises.flow.value =
                com.calebc42.jetpacs.material3.SnackbarRaises.Raise(
                    message, action, duration) { outcome ->
                    dispatchExecutor.execute { respond(outcome) }
                }
        }
        // The stage timer: decode, apply, materialize, admit, commit, reply
        // and listener per surface frame, in microseconds, on the engine
        // thread. Installed only while the logcat tag is enabled, so the
        // measured path pays nothing otherwise.
        if (platform.log.isDebugEnabled(STAGE_LOG_TAG)) {
            engine.stageObserver = { method, surface, stages ->
                platform.log.d(
                    STAGE_LOG_TAG,
                    buildString {
                        append(method).append(' ').append(surface)
                        var total = 0L
                        for ((stage, nanos) in stages) {
                            total += nanos
                            append(' ').append(stage).append('=').append(nanos / 1000).append("us")
                        }
                        append(" total=").append(total / 1000).append("us")
                    },
                )
            }
        }
        engine.surfaceListener = { surface ->
            // SPEC 17.2/9.1: bind the image cache to THIS session's
            // authenticated pairing identity before any image can render.
            // A different identity erases what the previous one fetched —
            // the §9.1 empty state partition, enforced rather than trusted
            // to a revocation call that may never arrive.
            engine.pairingIdentity?.let { id ->
                cacheScope.launch { ImageCache.setIdentity(id) }
            }
            // PLAN-responsiveness C2c: the store is read HERE, under the
            // engine monitor that guards it; everything that only needs the
            // immutable snapshot — the incarnation walk, the publish into
            // Compose, a notification post — runs on the presenter's thread
            // in engine order, after this listener, the monitor and the
            // actor command have all returned. The `listener` stage is now
            // the reads and the hand-off; the presentation logs as `present`.
            val displays = store.inputDisplays()
            val selections = store.variantSelections()
            val revision = store.revisionOf(surface)
            val spec = store.spec(surface)
            val view = if (surface.startsWith("app:")) resolveView(surface) else null
            val views = if (surface.startsWith("app:")) surfaceViewsOf(surface) else null
            presenter.present(surface, timed = engine.stageObserver != null) {
                // T3/LD-2: publish display generations before the spec, so the
                // recomposition this push triggers already sees the new epoch.
                _inputDisplays.value = displays
                _variantSelections.value = selections
                if (surface.startsWith("app:")) {
                    // Lead the spec with its presentation identity just like the
                    // stateful display generations above.
                    publishPresentationIncarnations(surface, revision, spec)
                }
                when {
                    // SPEC 18.5: a notification:* surface is a system notification;
                    // its removal (tombstone -> null spec) cancels it.
                    surface.startsWith("notification:") ->
                        platform.presentation.surfaceNotification(surface, spec)
                    surface.startsWith("widget:") -> onWidgetSurfaceChanged(surface)
                    surface.startsWith("tile:") -> platform.presentation.tileChanged(surface)
                    surface.startsWith("app:") -> {
                        publishSurfaceViews(surface, views)
                        onSurfaceChanged(surface, view)
                    }
                }
            }
        }
        engine.variantListener = { surface, id, value ->
            // CompanionEngine invokes this only after the draft passed the
            // input-state size gate and committed durably. This publication
            // therefore can never expose a selection reconnect would lose.
            _variantSelections.update { selections ->
                selections + ((surface to id) to value)
            }
        }
        engine.localStateProblemListener = onQueueProblem
        // SPEC 14.2: host-platform builtins cross only their owning platform
        // seam; none is converted into a remote action or silently dropped.
        engine.hostBuiltinListener = { builtin, descriptor ->
            when (builtin) {
                // SPEC 14.2: no additional private copy, no logging.
                "clipboard.copy" -> platform.clipboard.copy("EBP", descriptor.stringOr("text"))
                "share.send" -> {
                    // Advertised only where the platform has a share sheet
                    // (PlatformRendererTargets.hostBuiltins); the engine admits
                    // nothing outside the profile, so this arm cannot miss.
                    platform.share?.send(
                        descriptor.stringOr("text"),
                        descriptor.stringOr("title").takeIf { t -> t.isNotEmpty() },
                    ) ?: platform.log.w("EbpBridge", "share.send reached a host without a share sheet")
                }
                // Amendment #208: the engine validated the scheme at accept
                // time; the platform's own viewer opens it.
                "uri.open" -> platform.uriOpener?.open(descriptor.stringOr("uri"))
                    ?: platform.log.w("EbpBridge", "uri.open reached a host without a viewer")
                "surface.open" -> onOpenSurface(descriptor.stringOr("surface"))
                "companion.settings.open" -> onOpenSettings()
            }
        }
        // SPEC 18.6: reconcile platform alarms with the accepted set (cancel
        // removed, arm new/changed non-fired).
        engine.reminderListener = { owner, newSet, priorSet ->
            platform.presentation.scheduleReminders(stores, owner, newSet, priorSet)
        }
        engine.dialogListener = { id, spec ->
            val style = if (spec != null) engine.dialogStyle(id) else "dialog"
            if (onDialogStyled != null) onDialogStyled.invoke(id, spec, style)
            else onDialogChanged(id, spec)
        }
        // SPEC 19.4 (T2/LD-5): every inbound edit.apply republishes the
        // shadow, so the on-screen text follows it — before this, s.shadow
        // moved and the display did not, and the next keystroke diffed
        // against a stale base. Fires under the engine monitor. The offer
        // view rides along (amendment #171): apply and resync are foreign
        // advances the executor never sees, and this is their one signal.
        engine.editorListener = { s ->
            publishMirror(s)
            publishOfferView(s.document to s.editorId,
                CompletionOfferView(s.offer.extendedPrefix(), s.offer.ext,
                    s.offer.active))
        }
        // A cached synchronized field remains visible across transport loss,
        // but never writable. If the reconnect carries no replacement
        // snapshot, its displayed process-volatile text and selection seed the
        // new §19 session; an explicit SYNCING snapshot wins in the engine.
        engine.editorSeedProvider = ::retainedEditorSeed
        engine.editorSetListener = ::retainLiveEditors
        // SPEC 19.5: diagnostics/fontify/eldoc have been validated, accepted
        // and then dropped into a null listener for the life of this tree —
        // no error, no log, no user-visible signal. They land here now.
        engine.annotationListener = { method, document, editorId, params ->
            absorbAnnotation(method, document, editorId, params)
        }
        // SPEC 19: the session ended (node removed, document changed, identity
        // changed). Drop the display's copy with it — a reopened editor must
        // not inherit the last one's text, offers, or squiggles.
        engine.editorClosedListener = { document, editorId ->
            forgetEditor(document, editorId)
        }
        // SPEC 18.1: an oversized submit keeps the dialog up; tell the user to
        // shorten the input (password erasure in the renderer is a follow-on).
        engine.dialogOverflowListener = { onToast("Input too large — please shorten it") }
        engine.toastListener = { text, _ -> onToast(text) }
        // SPEC 18.4: persist the accepted theme and mirror it. currentTheme()
        // is the normalized `{dark, colors, syntax}` payload after the merge.
        engine.themeListener = { _, _, _ ->
            val payload = engine.currentTheme()
            saveTheme(payload)
            onTheme(payload)
        }
        engine.pieMenuListener = { id, spec -> onPieMenuChanged(id, spec) }
        // Make the engine receiver-visible only after every callback is wired.
        // Activation shares the offline-commit gate, and generation equality
        // rejects a delayed serve() whose socket has already been superseded.
        // Install the cold-receiver live-session route inside that same gate,
        // before UI dispatch can observe this engine and before any welcome
        // bytes can be read from the peer.
        if (!variantEngineRoute.activate(generation, engine) {
                stores.setLiveSession(it)
            }) {
            engineTransports.remove(engine)
            engine.close("superseded before activation")
            return ServeOutcome(reachedReady = false)
        }
        var authenticated = false
        var reachedReady = false
        try {
            // INSIDE the try: SPEC 5.2's newest-wins supersession closes this
            // socket from the accept loop the instant a newcomer arrives, and
            // that can land before this thread ever reaches getInputStream().
            // Outside the try it threw SocketException("Socket is closed") out
            // of the thread and killed the process — which is what a retrying
            // `jetpacs-start' produced every time, since its second dial
            // superseded the first mid-setup.
            // PLAN-responsiveness C2a: frames are decoded here, on the
            // reader thread, and the process actor runs one command per
            // complete frame. The engine monitor never holds a partial
            // frame, so a UI action dispatched while a large snapshot is
            // still arriving is answered at once instead of waiting behind
            // every queued 8 KiB chunk of it.
            val reader = FrameReader(
                connection.input,
                timing = engine.stageObserver != null,
            )
            fun noteSessionState() {
                if (engine === variantEngineRoute.current()) {
                    _editorConnectionPhase.value = editorConnectionPhaseOf(engine.state)
                }
                if (!authenticated && isAuthenticatedConnectionState(engine.state)) {
                    authenticated = true
                    authenticatedConnection.authenticated(engine)
                    platform.presentation.reconnectNotification(false)
                }
                if (!reachedReady &&
                    engine.state == SessionState.READY &&
                    readyConnection.ready(generation, engine)
                ) {
                    reachedReady = true
                    persistReadyConnectionChange(null)
                }
            }
            reader.run(
                open = { engine.state != SessionState.CLOSED },
                onFrame = { message, decodeNanos ->
                    kotlinx.coroutines.runBlocking {
                        stores.commandActor.execute { engine.feedFrame(message, decodeNanos) }
                    }
                    noteSessionState()
                },
                onFault = { fault ->
                    kotlinx.coroutines.runBlocking {
                        stores.commandActor.execute { engine.feedFailure(fault) }
                    }
                },
            )
        } catch (_: Exception) {
            // transport loss: SPEC 10.1, any state may close
        } finally {
            engineTransports.remove(engine)
            // SPEC 15.3: the engine releases its in-flight marker so the
            // next session's replay is never wedged (review P0). LD-18:
            // best-effort — a throw here must not skip clearLiveSession and
            // socket.close(), which would leak the FD and park a dead engine.
            runCatching {
                kotlinx.coroutines.runBlocking {
                    stores.commandActor.execute { engine.close("transport closed") }
                }
            }
            // Atomic compare-and-clear FIRST: only if a newer connection
            // has not already superseded this one in the slot (SPEC 5.2
            // newest-wins) — and the shared display maps are wiped ONLY
            // on that same verdict (R5 review: they are process-wide,
            // so a superseded connection's delayed teardown was erasing
            // the successor session's mirrors, offers, and docs).
            val wasCurrentSession = stores.clearLiveSession(engine)
            if (wasCurrentSession) {
                // SPEC 19 closes the WIRE sessions. The rendered snapshot is
                // deliberately retained only in process memory so a cached
                // field neither blanks nor regresses to its authored seed on
                // reconnect; editorConnectionPhase makes it read-only before
                // any interaction can publish against the dead session.
                _editorConnectionPhase.value = EditorConnectionPhase.OFFLINE
                _editorAnnotations.value = emptyMap()
                // R5, a named pre-existing-gap fix: offers and their views
                // were NOT cleared here, so a dropdown could ghost across a
                // reconnect over state no session backs — its taps refused,
                // its rows a lie. Docs and slots die with the offers they
                // were fetched for.
                _completionOffers.value = emptyMap()
                _offerViews.value = emptyMap()
                _candidateDocs.value = emptyMap()
                candidateDocSlots.values.forEach { it.retire() }
                candidateDocSlots.clear()
                lastCaret.clear()
            }
            val wasCurrentAuthenticatedSession = authenticated &&
                authenticatedConnection.disconnected(engine)
            if (readyConnection.disconnected(generation, engine)) {
                persistReadyConnectionChange(
                    System.currentTimeMillis().coerceAtLeast(0),
                )
            }
            if (shouldPostReconnectNotification(
                    authenticated,
                    wasCurrentAuthenticatedSession,
                )) {
                platform.presentation.reconnectNotification(true)
            }
            connection.runCatching { close() }
        }
        return ServeOutcome(reachedReady = reachedReady)
    }
}

/**
 * The surface a renderer action opens locally, or null when it is not such
 * an action: a `surface.open` builtin (SPEC 14.2) dispatched from a surface
 * context with no volatile secret attached. The receiver-local host shell
 * takes it on the caller's thread; everything else rides the process actor.
 */
internal fun localSurfaceOpenTarget(
    context: RendererActionContext,
    descriptor: JsonObject,
    secret: RendererVolatileSecret?,
): String? {
    if (secret != null || context !is RendererActionContext.Surface) return null
    fun member(name: String): String? =
        (descriptor[name] as? kotlinx.serialization.json.JsonPrimitive)
            ?.takeIf { it.isString }?.content
    if (member("builtin") != "surface.open") return null
    return member("surface")?.takeIf { it.isNotEmpty() }
}

/**
 * The surface a remote action's `open_surface` adjunct should open on the
 * caller's thread before entering the process actor, or null when the engine
 * must gate admission first (secrets, field capture, editor hooks, dialogs, or
 * contextless platform actions).
 */
internal fun immediateRemoteSurfaceOpenTarget(
    surface: String,
    descriptor: JsonObject,
    secret: RendererVolatileSecret?,
    sourceId: String?,
): String? {
    if (secret != null || sourceId != null || !surface.startsWith("app:")) return null
    if ("builtin" in descriptor || "capture_fields" in descriptor) return null
    return descriptor.stringOr("open_surface").takeIf { it.isNotEmpty() }
}

/** The notice a dropped offline tap shows: nothing reached Emacs. */
/** The standalone wording of the dropped-tap toast; a platform names its host in [HostWording]. */
internal val OFFLINE_DROP_NOTICE = HostWording.Emacs.offlineDropNotice

/** The shortest gap between two offline-drop notices. */
internal const val OFFLINE_DROP_NOTICE_INTERVAL_MS = 2_000L

/** A multi-view surface's views (SPEC 13.4): the one shown and every one the
 * spec authors. */
data class SurfaceViews(val current: String, val all: Set<String>)
