// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion

import android.Manifest
import android.app.AlarmManager
import android.app.AppOpsManager
import android.app.NotificationManager
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.ActivityNotFoundException
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.health.connect.AggregateRecordsRequest
import android.health.connect.AggregateRecordsResponse
import android.health.connect.HealthConnectException
import android.health.connect.HealthConnectManager
import android.health.connect.TimeInstantRangeFilter
import android.health.connect.datatypes.StepsRecord
import android.media.AudioManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.OutcomeReceiver
import android.os.Process
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.VibratorManager
import android.provider.CalendarContract
import android.provider.Settings
import android.speech.tts.TextToSpeech
import android.view.KeyEvent
import com.calebc42.ebp.wire.CapabilityHandler
import com.calebc42.ebp.wire.CapabilityOutcome
import com.calebc42.jetpacs.companion.host.AppCapabilityBindings
import com.calebc42.jetpacs.companion.host.DeviceLocale
import com.calebc42.jetpacs.companion.host.DeviceStateAccess
import com.calebc42.jetpacs.companion.host.HostLimits
import com.calebc42.jetpacs.companion.host.arrOrNull
import com.calebc42.jetpacs.companion.host.boolOr
import com.calebc42.jetpacs.companion.host.integralLongOrNull
import com.calebc42.jetpacs.companion.host.localeAdvice
import com.calebc42.jetpacs.companion.host.objOrNull
import com.calebc42.jetpacs.companion.host.stringOr
import com.calebc42.jetpacs.companion.host.stringOrNull
import java.net.URI
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * Android host implementation of the complete optional SPEC 20.3 catalog.
 *
 * The wire library validates closed argument/result shapes. This object owns
 * the second, invocation-time gate: permission checks, the exact intent
 * allowlist, positive launchable-package knowledge, platform bounds, and the
 * actual Android handoff. No string from EBP is executed as code.
 */
internal object AppCapabilities {
    const val MAX_SHORTCUT_ICON_BYTES = HostLimits.MAX_SHORTCUT_ICON_BYTES
    const val MAX_SHORTCUTS = HostLimits.MAX_SHORTCUTS
    const val MAX_DEVICE_REPORT_BYTES = HostLimits.MAX_DEVICE_REPORT_BYTES
    private const val MAX_REPORTED_LAUNCHABLE_PACKAGES = 32

    private val CAPS = listOf(
        "settings.open", "intent.start", "app.launch", "apps.list", "usage.stats",
        "calendar.events", "health.steps", "file.stage", "file.open",
        "shortcut.pin", "shortcuts.set", "vibrate", "tts.speak",
        "volume.set", "ringer.mode", "flashlight", "media.key",
        "clipboard.read", "screen.keep_on", "brightness.set", "dnd.set",
        "state.get", "trigger.fire",
    )

    /** Bounded, non-interactive operations accepted inside trigger `on_fire`. */
    private val TRIGGER_CAPS = listOf(
        "vibrate", "tts.speak", "ringer.mode", "flashlight",
        "media.key", "screen.keep_on", "brightness.set", "dnd.set",
    )

    val TRIGGER_TYPES = listOf(
        "time", "power", "battery.level", "screen", "headset", "airplane",
        "boot", "timezone.changed", "package", "manual", "state.edge",
        "network", "wifi.enabled", "bluetooth.enabled", "calendar.event",
        "sms.received", "call.state",
    )

    val STATE_TYPES = listOf(
        "power", "battery.level", "screen", "airplane", "network", "headset",
        "wifi.enabled", "bluetooth.enabled", "calendar.event", "call.state",
    )

    private val SETTINGS_PANELS = listOf(
        "app-details", "notifications", "battery-optimization", "accessibility",
        "usage-access", "overlay", "health-connect", "wireless", "bluetooth", "location", "sound", "dnd",
    )

    private const val PERMISSION_CAMERA = "camera"
    private const val PERMISSION_WRITE_SETTINGS = "write_settings"
    private const val PERMISSION_DRAW_OVERLAYS = "draw_overlays"
    private const val PERMISSION_NOTIFICATION_POLICY = "notification_policy"
    private const val PERMISSION_POST_NOTIFICATIONS = "post_notifications"
    private const val PERMISSION_EXACT_ALARMS = "exact_alarms"
    private const val PERMISSION_READ_CALENDAR = "read_calendar"
    private const val PERMISSION_RECEIVE_SMS = "receive_sms"
    private const val PERMISSION_READ_PHONE_STATE = "read_phone_state"
    private const val PERMISSION_READ_CALL_LOG = "read_call_log"
    private const val PERMISSION_BLUETOOTH_CONNECT = "bluetooth_connect"
    private const val PERMISSION_USAGE_STATS = "usage_stats"
    private const val PERMISSION_ACTIVITY_RECOGNITION = "activity_recognition"
    private const val PERMISSION_HEALTH_READ_STEPS = "health_read_steps"
    private const val ANDROID_PERMISSION_HEALTH_READ_STEPS =
        "android.permission.health.READ_STEPS"

    internal data class IntentRule(
        val action: String,
        val mode: String = "activity",
        val packageName: String? = null,
        val className: String? = null,
        val schemes: Set<String> = emptySet(),
        val authorities: Set<String> = emptySet(),
        val mimeTypes: Set<String> = emptySet(),
        val extraKeys: Set<String> = emptySet(),
        val trigger: Boolean = false,
    )

    // Exact, wildcard-free host policy. The same rows are projected into the
    // welcome and consulted again immediately before the Android handoff.
    private val INTENT_RULES = listOf(
        IntentRule(
            action = Intent.ACTION_SEND,
            mimeTypes = setOf("text/plain"),
            extraKeys = setOf(Intent.EXTRA_TEXT, Intent.EXTRA_TITLE),
        ),
        IntentRule(action = Intent.ACTION_DIAL, schemes = setOf("tel")),
        IntentRule(action = Intent.ACTION_VIEW, schemes = setOf("geo")),
    )

    private class Refusal(
        val code: Int,
        val reason: String,
        val permission: String? = null,
    ) : Exception(reason)

    /** Read the platform's current locale advice (SPEC 20.1.2). */
    fun deviceLocale(context: Context): DeviceLocale = localeAdvice(
        java.util.Locale.getDefault().toLanguageTag(),
        android.text.format.DateFormat.is24HourFormat(context),
        java.util.TimeZone.getDefault().id,
    )

    /** Build the complete, deterministic welcome projection for this host. */
    fun deviceReport(context: Context): JsonObject {
        val permissions = permissionMap(context)
        val unavailable = buildJsonObject {
            if (!permissions.boolOr(PERMISSION_READ_CALENDAR)) {
                put("calendar.event", strings(listOf(PERMISSION_READ_CALENDAR)))
            }
            if (!permissions.boolOr(PERMISSION_RECEIVE_SMS)) {
                put("sms.received", strings(listOf(PERMISSION_RECEIVE_SMS)))
            }
            if (!permissions.boolOr(PERMISSION_READ_PHONE_STATE)) {
                put("call.state", strings(listOf(PERMISSION_READ_PHONE_STATE)))
            }
            if (!permissions.boolOr(PERMISSION_BLUETOOTH_CONNECT)) {
                put("bluetooth.enabled", strings(listOf(PERMISSION_BLUETOOTH_CONNECT)))
            }
        }
        fun report(launchablePackages: List<String>) = buildJsonObject {
                put("caps", strings(CAPS))
                put("trigger_caps", strings(TRIGGER_CAPS))
                put("permissions", permissions)
                put("settings_panels", strings(SETTINGS_PANELS))
                put("intent_allowlist", intentAllowlistJson())
                put("launchable_packages", strings(launchablePackages))
                put("trigger_types", strings(TRIGGER_TYPES))
                put("state_types", strings(STATE_TYPES))
                put("trackable_state_types", strings(STATE_TYPES))
                put("trigger_unavailable", unavailable)
            }
        var bounded = report(emptyList())
        check(encodedBytes(bounded) <= MAX_DEVICE_REPORT_BYTES) {
            "static device report exceeds max_device_report_bytes"
        }
        val included = ArrayList<String>()
        advertisedLaunchablePackages(context).forEach { packageName ->
            val candidate = report(included + packageName)
            if (encodedBytes(candidate) <= MAX_DEVICE_REPORT_BYTES) {
                included += packageName
                bounded = candidate
            }
        }
        return bounded
    }

    /** The executor installed into both direct invocation and trigger `on_fire`. */
    fun handler(
        context: Context,
        maxFieldBytes: Long,
        bindings: AppCapabilityBindings,
    ) = CapabilityHandler { cap, args ->
        try {
            val result = when (cap) {
                "settings.open" -> settingsOpen(context, args)
                "intent.start" -> intentStart(context, args)
                "app.launch" -> appLaunch(context, args)
                "apps.list" -> appsList(context, args)
                "usage.stats" -> usageStats(context, args)
                "calendar.events" -> calendarEvents(context, args)
                "health.steps" -> healthSteps(context, args)
                "file.stage" -> emptyResult().also { ExternalFileSharing.stageChunk(context, args) }
                "file.open" -> emptyResult().also { ExternalFileSharing.openExternal(context, args) }
                "shortcut.pin" -> PlatformShortcuts.pin(
                    context, bindings.pairingIdentity, args, MAX_SHORTCUT_ICON_BYTES)
                "shortcuts.set" -> PlatformShortcuts.replaceDynamic(
                    context, bindings.pairingIdentity, args,
                    MAX_SHORTCUT_ICON_BYTES, MAX_SHORTCUTS.toInt())
                "vibrate" -> vibrate(context, args)
                "tts.speak" -> ttsSpeak(context, args)
                "volume.set" -> volumeSet(context, args)
                "ringer.mode" -> ringerMode(context, args)
                "flashlight" -> flashlight(context, args)
                "media.key" -> mediaKey(context, args)
                "clipboard.read" -> clipboardRead(context, maxFieldBytes)
                "screen.keep_on" -> emptyResult().also {
                    bindings.setKeepScreenOn(args.boolOr("on"))
                }
                "brightness.set" -> brightnessSet(context, args)
                "dnd.set" -> dndSet(context, args)
                "state.get" -> stateGet(args, bindings.state)
                "trigger.fire" -> triggerFire(args, bindings.fireManual)
                else -> throw Refusal(1003, "unimplemented")
            }
            CapabilityOutcome.Ok(result)
        } catch (failure: Refusal) {
            CapabilityOutcome.Fail(failure.code, failure.reason, failure.permission)
        } catch (failure: ExternalFileSharing.Failure) {
            CapabilityOutcome.Fail(1003, failure.reason)
        } catch (_: SecurityException) {
            CapabilityOutcome.Fail(1002, "permission-denied")
        } catch (_: ActivityNotFoundException) {
            CapabilityOutcome.Fail(1003, "activity-unavailable")
        } catch (_: Exception) {
            CapabilityOutcome.Fail(1003, "platform-error")
        }
    }

    private fun settingsOpen(context: Context, args: JsonObject): JsonObject {
        val intent = when (args.stringOr("panel")) {
            "app-details" -> Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.parse("package:${context.packageName}"))
            "notifications" -> Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            "battery-optimization" -> Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
            "accessibility" -> Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
            "usage-access" -> Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS)
            "overlay" -> Intent(
                Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                Uri.parse("package:${context.packageName}"),
            )
            "health-connect" -> Intent(HealthConnectManager.ACTION_MANAGE_HEALTH_PERMISSIONS)
                .putExtra(Intent.EXTRA_PACKAGE_NAME, context.packageName)
            "wireless" -> Intent(Settings.ACTION_WIRELESS_SETTINGS)
            "bluetooth" -> Intent(Settings.ACTION_BLUETOOTH_SETTINGS)
            "location" -> Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS)
            "sound" -> Intent(Settings.ACTION_SOUND_SETTINGS)
            "dnd" -> Intent(Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS)
            else -> throw Refusal(1003, "settings-panel-denied")
        }
        context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        return emptyResult()
    }

    private fun intentStart(context: Context, args: JsonObject): JsonObject {
        val rule = matchingIntentRule(args) ?: throw Refusal(1003, "intent-denied")
        val data = args.stringOrNull("data")
        val mime = args.stringOrNull("mime")
        val intent = Intent(args.stringOr("action"))
        when {
            data != null && mime != null -> intent.setDataAndType(Uri.parse(data), mime)
            data != null -> intent.data = Uri.parse(data)
            mime != null -> intent.type = mime
        }
        when {
            rule.className != null -> intent.component = ComponentName(
                requireNotNull(rule.packageName), rule.className)
            rule.packageName != null -> intent.setPackage(rule.packageName)
        }
        args.objOrNull("extras")?.forEach { (key, value) ->
            putPlainExtra(intent, key, value)
        }
        when (rule.mode) {
            "activity" -> context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            "broadcast" -> context.sendBroadcast(intent)
            "service" -> if (context.startService(intent) == null) {
                throw Refusal(1003, "service-unavailable")
            }
            else -> throw Refusal(1003, "intent-denied")
        }
        return emptyResult()
    }

    /** Pure exact-match policy, separated so host tests can pin every absence rule. */
    internal fun matchingIntentRule(args: JsonObject): IntentRule? {
        val action = args.stringOrNull("action") ?: return null
        val mode = args.stringOr("mode", "activity")
        val packageName = args.stringOrNull("package")
        val className = args.stringOrNull("class_name")
        val mime = args.stringOrNull("mime")
        val uri = args.stringOrNull("data")?.let {
            runCatching { URI(it) }.getOrNull() ?: return null
        }
        if (uri != null && (!uri.isAbsolute || uri.rawUserInfo != null)) return null
        val extraKeys = args.objOrNull("extras")?.keys.orEmpty()
        return INTENT_RULES.firstOrNull { rule ->
            rule.action == action && rule.mode == mode &&
                rule.packageName == packageName && rule.className == className &&
                (uri == null || uri.scheme in rule.schemes) &&
                (uri?.rawAuthority == null || uri.rawAuthority in rule.authorities) &&
                (mime == null || mime in rule.mimeTypes) &&
                extraKeys.all(rule.extraKeys::contains) &&
                (uri != null || rule.schemes.isEmpty()) &&
                (mime != null || rule.mimeTypes.isEmpty())
        }
    }

    private fun putPlainExtra(intent: Intent, key: String, value: JsonElement) {
        if (value !is JsonArray) {
            putScalarExtra(intent, key, value)
            return
        }
        val values = value.map { element ->
            element as? JsonPrimitive ?: throw Refusal(1003, "intent-extra-invalid")
        }
        // Never cross the Android boundary through Serializable or Parcelable.
        // These arrays are constructed from wire-validated scalar primitives;
        // a heterogeneous array has no safe native Bundle representation and
        // therefore fails as a platform operation instead of being serialized.
        when {
            values.isEmpty() || values.all { it.isString } ->
                intent.putExtra(key, values.map { it.content }.toTypedArray())
            values.all { !it.isString && it.content.toBooleanStrictOrNull() != null } ->
                intent.putExtra(
                    key,
                    values.map { it.content.toBooleanStrict() }.toBooleanArray(),
                )
            values.all { !it.isString && it.content.toLongOrNull() != null } ->
                intent.putExtra(key, values.map { it.content.toLong() }.toLongArray())
            values.all {
                !it.isString && it.content.toDoubleOrNull()?.isFinite() == true
            } -> intent.putExtra(
                key,
                values.map { it.content.toDouble() }.toDoubleArray(),
            )
            else -> throw Refusal(1003, "intent-extra-invalid")
        }
    }

    private fun putScalarExtra(intent: Intent, key: String, value: JsonElement) {
        val primitive = value as? JsonPrimitive
            ?: throw Refusal(1003, "intent-extra-invalid")
        when {
            primitive.isString -> intent.putExtra(key, primitive.content)
            primitive.content.toBooleanStrictOrNull() != null ->
                intent.putExtra(key, primitive.content.toBooleanStrict())
            primitive.content.toLongOrNull() != null ->
                intent.putExtra(key, primitive.content.toLong())
            primitive.content.toDoubleOrNull()?.isFinite() == true ->
                intent.putExtra(key, primitive.content.toDouble())
            else -> throw Refusal(1003, "intent-extra-invalid")
        }
    }

    private fun appLaunch(context: Context, args: JsonObject): JsonObject {
        val packageName = args.stringOr("package")
        if (packageName !in advertisedLaunchablePackages(context))
            throw Refusal(1003, "package-denied")
        val launch = context.packageManager.getLaunchIntentForPackage(packageName)
            ?: throw Refusal(1003, "package-unavailable")
        context.startActivity(launch.addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED))
        return emptyResult()
    }

    private data class LaunchableApp(val label: String, val packageName: String)

    private fun launchableApps(context: Context): List<LaunchableApp> {
        val manager = context.packageManager
        val launcher = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        return manager.queryIntentActivities(
            launcher, PackageManager.ResolveInfoFlags.of(0))
            .groupBy { it.activityInfo.packageName }
            .map { (packageName, rows) ->
                val label = rows.asSequence()
                    .map { it.loadLabel(manager).toString() }
                    .filter(String::isNotEmpty)
                    .firstOrNull { jcsStringBytes(it) <= 1024 }
                    ?: packageName
                LaunchableApp(label, packageName)
            }
            .sortedBy(LaunchableApp::packageName)
    }

    private fun advertisedLaunchablePackages(context: Context): List<String> =
        launchableApps(context).asSequence()
            .map(LaunchableApp::packageName)
            .take(MAX_REPORTED_LAUNCHABLE_PACKAGES)
            .toList()

    private fun appsList(context: Context, args: JsonObject): JsonObject {
        val cursor = args.stringOrNull("cursor")
        val limit = integralLongOrNull(args["limit"])?.toInt() ?: 100
        val remaining = launchableApps(context).filter { app ->
            cursor == null || app.packageName > cursor
        }
        val page = remaining.take(limit)
        return buildJsonObject {
            put("apps", buildJsonArray {
                page.forEach { app -> add(buildJsonObject {
                    put("label", app.label)
                    put("package", app.packageName)
                }) }
            })
            if (remaining.size > page.size) put("next_cursor", page.last().packageName)
        }
    }

    internal data class UsageIntervalEvent(
        val packageName: String,
        val timeMs: Long,
        val eventType: Int,
    )

    internal data class PackageUsageSummary(
        val foregroundMs: Long,
        val launchCount: Int,
    )

    internal data class AppUsageRow(
        val packageName: String,
        val label: String,
        val foregroundMs: Long,
        val launchCount: Int,
    )

    private const val INTRA_APP_TRANSITION_MS = 2_000L

    /**
     * Aggregate foreground durations and app-open (launch) counts per package
     * within `[startMs, endMs]` from an ordered stream of [UsageEvents.Event]
     * records. Screen-off and device shutdown events close any active foreground
     * intervals so non-interactive display time is never counted as foreground
     * usage, and intra-package activity-to-activity transitions within
     * [INTRA_APP_TRANSITION_MS] are coalesced into a single app open.
     */
    internal fun aggregateUsageMetrics(
        startMs: Long,
        endMs: Long,
        events: List<UsageIntervalEvent>,
    ): Map<String, PackageUsageSummary> {
        if (endMs <= startMs || events.isEmpty()) return emptyMap()
        val totals = LinkedHashMap<String, Long>()
        val launches = LinkedHashMap<String, Int>()
        val activeStart = LinkedHashMap<String, Long>()
        var lastForegroundPkg: String? = null
        var lastPausedTimeMs: Long = Long.MIN_VALUE

        fun closeInterval(pkg: String, rawEndMs: Long) {
            val started = activeStart.remove(pkg) ?: return
            val clampedEnd = rawEndMs.coerceIn(startMs, endMs)
            if (clampedEnd > started) {
                totals[pkg] = (totals[pkg] ?: 0L) + (clampedEnd - started)
            }
        }
        fun closeAll(rawEndMs: Long) {
            val openPackages = activeStart.keys.toList()
            openPackages.forEach { pkg -> closeInterval(pkg, rawEndMs) }
        }
        events.forEach { ev ->
            val t = ev.timeMs.coerceIn(startMs, endMs)
            when (ev.eventType) {
                UsageEvents.Event.ACTIVITY_RESUMED -> {
                    val pkg = ev.packageName
                    if (pkg.isNotEmpty()) {
                        val alreadyActive = activeStart.containsKey(pkg)
                        val intraAppTransition =
                            pkg == lastForegroundPkg &&
                                lastPausedTimeMs != Long.MIN_VALUE &&
                                (t - lastPausedTimeMs) in 0L..INTRA_APP_TRANSITION_MS
                        if (!alreadyActive && !intraAppTransition) {
                            launches[pkg] = (launches[pkg] ?: 0) + 1
                        }
                        lastForegroundPkg = pkg
                        lastPausedTimeMs = Long.MIN_VALUE
                        activeStart.putIfAbsent(pkg, t)
                    }
                }
                UsageEvents.Event.ACTIVITY_PAUSED,
                UsageEvents.Event.ACTIVITY_STOPPED -> {
                    val pkg = ev.packageName
                    if (pkg.isNotEmpty()) {
                        closeInterval(pkg, t)
                        if (pkg == lastForegroundPkg) {
                            lastPausedTimeMs = t
                        }
                    }
                }
                UsageEvents.Event.SCREEN_NON_INTERACTIVE,
                UsageEvents.Event.KEYGUARD_SHOWN,
                UsageEvents.Event.DEVICE_SHUTDOWN -> {
                    closeAll(t)
                    lastForegroundPkg = null
                    lastPausedTimeMs = Long.MIN_VALUE
                }
            }
        }
        closeAll(endMs)
        return totals
            .filterValues { it > 0L }
            .mapValues { (pkg, ms) ->
                PackageUsageSummary(
                    foregroundMs = ms,
                    launchCount = (launches[pkg] ?: 1).coerceAtLeast(1),
                )
            }
    }

    internal fun aggregateUsageDurations(
        startMs: Long,
        endMs: Long,
        events: List<UsageIntervalEvent>,
    ): Map<String, Long> =
        aggregateUsageMetrics(startMs, endMs, events).mapValues { it.value.foregroundMs }

    private fun usageStats(context: Context, args: JsonObject): JsonObject {
        if (!usageAccessGranted(context)) {
            throw Refusal(1002, "permission-denied", PERMISSION_USAGE_STATS)
        }
        val startMs = requireNotNull(integralLongOrNull(args["start_ms"]))
        val endMs = requireNotNull(integralLongOrNull(args["end_ms"]))
        val limit = (integralLongOrNull(args["limit"])?.toInt() ?: 25).coerceIn(1, 100)
        val usm = context.getSystemService(UsageStatsManager::class.java)
            ?: throw Refusal(1003, "usage-stats-unavailable")

        val rawEvents = ArrayList<UsageIntervalEvent>()
        val usageEvents = usm.queryEvents(startMs, endMs)
        if (usageEvents != null) {
            val event = UsageEvents.Event()
            while (usageEvents.hasNextEvent()) {
                usageEvents.getNextEvent(event)
                val pkg = event.packageName ?: ""
                rawEvents.add(UsageIntervalEvent(pkg, event.timeStamp, event.eventType))
            }
        }
        var metrics = aggregateUsageMetrics(startMs, endMs, rawEvents)
        if (metrics.isEmpty()) {
            val aggregated = usm.queryAndAggregateUsageStats(startMs, endMs)
            if (!aggregated.isNullOrEmpty()) {
                val windowMs = (endMs - startMs).coerceAtLeast(1L)
                metrics = aggregated.values
                    .filter { it.totalTimeInForeground > 0L && !it.packageName.isNullOrEmpty() }
                    .associate { stats ->
                        stats.packageName to PackageUsageSummary(
                            foregroundMs = stats.totalTimeInForeground.coerceAtMost(windowMs),
                            launchCount = 1,
                        )
                    }
            }
        }

        val pm = context.packageManager
        val launchableLabels = launchableApps(context).associate { it.packageName to it.label }
        fun resolveLabel(packageName: String): String {
            launchableLabels[packageName]?.let { return it }
            val resolved = runCatching {
                val info = pm.getApplicationInfo(
                    packageName,
                    PackageManager.ApplicationInfoFlags.of(0),
                )
                pm.getApplicationLabel(info).toString()
            }.getOrNull()?.takeIf { it.isNotEmpty() && jcsStringBytes(it) <= 1024 }
            return resolved ?: packageName
        }

        val allRows = metrics.entries
            .asSequence()
            .filter { (pkg, summary) ->
                summary.foregroundMs > 0L &&
                    pkg.isNotEmpty() &&
                    pkg.toByteArray(Charsets.UTF_8).size <= 512
            }
            .map { (pkg, summary) ->
                AppUsageRow(
                    packageName = pkg,
                    label = resolveLabel(pkg),
                    foregroundMs = summary.foregroundMs,
                    launchCount = summary.launchCount,
                )
            }
            .sortedWith { left, right ->
                val byTime = right.foregroundMs.compareTo(left.foregroundMs)
                if (byTime != 0) byTime
                else compareCodePoints(left.packageName, right.packageName)
            }
            .toList()
        val totalMs = allRows.sumOf { it.foregroundMs }
        val totalLaunches = allRows.sumOf { it.launchCount }
        val topRows = allRows.take(limit)
        return buildJsonObject {
            put("total_ms", totalMs)
            put("total_launches", totalLaunches)
            put("apps", buildJsonArray {
                topRows.forEach { row ->
                    add(buildJsonObject {
                        put("package", row.packageName)
                        put("label", row.label)
                        put("foreground_ms", row.foregroundMs)
                        put("launch_count", row.launchCount)
                    })
                }
            })
        }
    }

    internal data class CalendarEventRow(
        val eventId: Long,
        val title: String,
        val calendarId: String,
        val calendarName: String,
        val beginMs: Long,
        val endMs: Long,
        val allDay: Boolean,
        val location: String?,
    )

    private fun boundedTextOrDefault(raw: String?, fallback: String): String {
        val trimmed = raw?.trim().orEmpty()
        return if (trimmed.isNotEmpty() && jcsStringBytes(trimmed) <= 1024) {
            trimmed
        } else {
            fallback
        }
    }

    private fun calendarEvents(context: Context, args: JsonObject): JsonObject {
        if (!granted(context, Manifest.permission.READ_CALENDAR)) {
            throw Refusal(1002, "permission-denied", PERMISSION_READ_CALENDAR)
        }
        val startMs = requireNotNull(integralLongOrNull(args["start_ms"]))
        val endMs = requireNotNull(integralLongOrNull(args["end_ms"]))
        val limit = (integralLongOrNull(args["limit"])?.toInt() ?: 50).coerceIn(1, 100)
        val projection = arrayOf(
            CalendarContract.Instances.EVENT_ID,
            CalendarContract.Instances.BEGIN,
            CalendarContract.Instances.END,
            CalendarContract.Instances.TITLE,
            CalendarContract.Instances.CALENDAR_ID,
            CalendarContract.Instances.CALENDAR_DISPLAY_NAME,
            CalendarContract.Instances.ALL_DAY,
            CalendarContract.Instances.EVENT_LOCATION,
        )
        val rows = ArrayList<CalendarEventRow>()
        val cursor = CalendarContract.Instances.query(
            context.contentResolver,
            projection,
            startMs,
            endMs,
        ) ?: throw Refusal(1003, "calendar-provider-unavailable")
        cursor.use { c ->
            var scanned = 0
            while (c.moveToNext() && scanned < 2048) {
                scanned++
                val eventId = c.getLong(0).coerceAtLeast(0L)
                val beginMs = c.getLong(1).coerceAtLeast(0L)
                val instanceEndMs = c.getLong(2).coerceAtLeast(beginMs)
                val calIdNum = c.getLong(4)
                val calIdStr = calIdNum.toString()
                val title = boundedTextOrDefault(c.getString(3), "Untitled Event")
                val calName = boundedTextOrDefault(c.getString(5), "Calendar $calIdStr")
                val allDay = c.getInt(6) != 0
                val rawLoc = c.getString(7)?.trim().orEmpty()
                val location = rawLoc.takeIf { it.isNotEmpty() && jcsStringBytes(it) <= 1024 }
                rows.add(
                    CalendarEventRow(
                        eventId = eventId,
                        title = title,
                        calendarId = calIdStr,
                        calendarName = calName,
                        beginMs = beginMs,
                        endMs = instanceEndMs,
                        allDay = allDay,
                        location = location,
                    ),
                )
            }
        }
        val sorted = rows.sortedWith(
            compareBy<CalendarEventRow> { it.beginMs }
                .thenBy { it.endMs }
                .thenBy { it.eventId },
        ).take(limit)
        return buildJsonObject {
            put("events", buildJsonArray {
                sorted.forEach { ev ->
                    add(buildJsonObject {
                        put("event_id", ev.eventId)
                        put("title", ev.title)
                        put("calendar_id", ev.calendarId)
                        put("calendar_name", ev.calendarName)
                        put("begin_ms", ev.beginMs)
                        put("end_ms", ev.endMs)
                        put("all_day", ev.allDay)
                        ev.location?.let { put("location", it) }
                    })
                }
            })
        }
    }

    @Volatile
    private var latestHardwareStepCount: Long? = null
    private var stepListenerRegistered = false
    private val healthExecutor by lazy { Executors.newSingleThreadExecutor() }

    private fun sampleHardwareSteps(context: Context): Long? {
        if (!granted(context, Manifest.permission.ACTIVITY_RECOGNITION)) return null
        val sm = context.getSystemService(SensorManager::class.java) ?: return null
        val sensor = sm.getDefaultSensor(Sensor.TYPE_STEP_COUNTER) ?: return null
        val latch = CountDownLatch(1)
        val oneShot = object : SensorEventListener {
            override fun onSensorChanged(event: SensorEvent?) {
                val value = event?.values?.firstOrNull()?.toLong()?.coerceAtLeast(0L)
                if (value != null) {
                    latestHardwareStepCount = value
                    latch.countDown()
                }
            }
            override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
        }
        synchronized(this) {
            if (!stepListenerRegistered) {
                stepListenerRegistered = runCatching {
                    sm.registerListener(
                        object : SensorEventListener {
                            override fun onSensorChanged(event: SensorEvent?) {
                                val v = event?.values?.firstOrNull()?.toLong()?.coerceAtLeast(0L)
                                if (v != null) latestHardwareStepCount = v
                            }
                            override fun onAccuracyChanged(s: Sensor?, a: Int) = Unit
                        },
                        sensor,
                        SensorManager.SENSOR_DELAY_NORMAL,
                        mainHandler,
                    )
                }.getOrDefault(false)
            }
        }
        val registeredOneShot = runCatching {
            sm.registerListener(oneShot, sensor, SensorManager.SENSOR_DELAY_FASTEST, mainHandler)
        }.getOrDefault(false)
        if (registeredOneShot) {
            try {
                latch.await(500, TimeUnit.MILLISECONDS)
            } finally {
                runCatching { sm.unregisterListener(oneShot) }
            }
        }
        return latestHardwareStepCount
    }

    private fun computeDailySensorSteps(context: Context, sensorSteps: Long): Long {
        val prefs = context.getSharedPreferences("jetpacs_health_steps", Context.MODE_PRIVATE)
        val today = LocalDate.now().toString()
        val savedDay = prefs.getString("baseline_day", null)
        val prevLatest = prefs.getLong("latest_sensor_steps", -1L)
        val savedBaseline = prefs.getLong("baseline_steps", -1L)
        val baseline = when {
            savedDay == today && savedBaseline in 0L until sensorSteps -> savedBaseline
            else -> {
                val uptimeMs = SystemClock.elapsedRealtime().coerceAtLeast(1L)
                val bootEpochMs = System.currentTimeMillis() - uptimeMs
                val startOfTodayMs = LocalDate.now()
                    .atStartOfDay(ZoneId.systemDefault())
                    .toInstant()
                    .toEpochMilli()
                val newBaseline = when {
                    bootEpochMs >= startOfTodayMs -> 0L
                    savedDay != null && savedDay != today && prevLatest in 0L..sensorSteps ->
                        prevLatest
                    else -> {
                        val preTodayFraction =
                            ((startOfTodayMs - bootEpochMs).toDouble() / uptimeMs.toDouble())
                                .coerceIn(0.0, 0.85)
                        (sensorSteps.toDouble() * preTodayFraction).toLong()
                    }
                }
                prefs.edit()
                    .putString("baseline_day", today)
                    .putLong("baseline_steps", newBaseline)
                    .putLong("latest_sensor_steps", sensorSteps)
                    .apply()
                newBaseline
            }
        }
        if (sensorSteps != prevLatest) {
            prefs.edit().putLong("latest_sensor_steps", sensorSteps).apply()
        }
        return (sensorSteps - baseline).coerceAtLeast(0L)
    }

    private fun queryHealthConnectSteps(context: Context, startMs: Long, endMs: Long): Long? {
        if (!granted(context, ANDROID_PERMISSION_HEALTH_READ_STEPS)) return null
        val hcm = context.getSystemService(HealthConnectManager::class.java) ?: return null
        val latch = CountDownLatch(1)
        var total: Long? = null
        val request = AggregateRecordsRequest.Builder<Long>(
            TimeInstantRangeFilter.Builder()
                .setStartTime(Instant.ofEpochMilli(startMs))
                .setEndTime(Instant.ofEpochMilli(endMs))
                .build(),
        ).addAggregationType(StepsRecord.STEPS_COUNT_TOTAL).build()
        runCatching {
            hcm.aggregate(
                request,
                healthExecutor,
                object : OutcomeReceiver<AggregateRecordsResponse<Long>, HealthConnectException> {
                    override fun onResult(result: AggregateRecordsResponse<Long>) {
                        total = (result.get(StepsRecord.STEPS_COUNT_TOTAL) ?: 0L).coerceAtLeast(0L)
                        latch.countDown()
                    }
                    override fun onError(error: HealthConnectException) {
                        latch.countDown()
                    }
                },
            )
            latch.await(1500, TimeUnit.MILLISECONDS)
        }
        return total
    }

    private fun healthSteps(context: Context, args: JsonObject): JsonObject {
        val hasActivityPerm = granted(context, Manifest.permission.ACTIVITY_RECOGNITION)
        val hasHealthPerm = granted(context, ANDROID_PERMISSION_HEALTH_READ_STEPS)
        if (!hasActivityPerm && !hasHealthPerm) {
            throw Refusal(1002, "permission-denied", PERMISSION_ACTIVITY_RECOGNITION)
        }
        val startMs = requireNotNull(integralLongOrNull(args["start_ms"]))
        val endMs = requireNotNull(integralLongOrNull(args["end_ms"]))
        val hcSteps = queryHealthConnectSteps(context, startMs, endMs)
        val rawSensor = sampleHardwareSteps(context)
        val sensorDaily = rawSensor?.let { computeDailySensorSteps(context, it) }
        val steps = when {
            hcSteps != null && sensorDaily != null -> maxOf(hcSteps, sensorDaily)
            hcSteps != null -> hcSteps
            sensorDaily != null -> sensorDaily
            else -> 0L
        }
        val source = when {
            hcSteps != null && rawSensor != null -> "combined"
            hcSteps != null -> "health_connect"
            else -> "sensor"
        }
        return buildJsonObject {
            put("steps", steps)
            put("sensor_steps", rawSensor ?: 0L)
            put("source", source)
        }
    }

    private fun compareCodePoints(left: String, right: String): Int {
        var i = 0
        var j = 0
        while (i < left.length && j < right.length) {
            val cpLeft = Character.codePointAt(left, i)
            val cpRight = Character.codePointAt(right, j)
            if (cpLeft != cpRight) return cpLeft.compareTo(cpRight)
            i += Character.charCount(cpLeft)
            j += Character.charCount(cpRight)
        }
        return left.length.compareTo(right.length)
    }

    private fun vibrate(context: Context, args: JsonObject): JsonObject {
        val vibrator = context.getSystemService(VibratorManager::class.java).defaultVibrator
        if (!vibrator.hasVibrator()) throw Refusal(1003, "vibrator-unavailable")
        if ("ms" in args) {
            vibrator.vibrate(VibrationEffect.createOneShot(
                requireNotNull(integralLongOrNull(args["ms"])),
                VibrationEffect.DEFAULT_AMPLITUDE))
        } else {
            val pattern = requireNotNull(args.arrOrNull("pattern"))
                .map { requireNotNull(integralLongOrNull(it)) }.toLongArray()
            vibrator.vibrate(VibrationEffect.createWaveform(pattern, -1))
        }
        return emptyResult()
    }

    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }
    private var tts: TextToSpeech? = null
    private var ttsReady = false
    private val pendingSpeech = mutableListOf<SpeechRequest>()

    /** One bounded admission waiting on Android's asynchronous TTS setup. */
    private class SpeechRequest(val args: JsonObject) {
        private val latch = CountDownLatch(1)
        private var state = 0 // 0 pending, 1 completed, 2 cancelled
        private var accepted = false

        @Synchronized
        fun execute(operation: () -> Boolean) {
            if (state != 0) return
            accepted = operation()
            state = 1
            latch.countDown()
        }

        fun await(timeout: Long, unit: TimeUnit): Boolean? {
            if (latch.await(timeout, unit)) return synchronized(this) { accepted }
            return synchronized(this) {
                if (state == 1) accepted else {
                    state = 2
                    null
                }
            }
        }
    }

    private fun ttsSpeak(context: Context, args: JsonObject): JsonObject {
        // The EBP command actor is off-main. Blocking main here would prevent
        // TextToSpeech.onInit from ever concluding the admission.
        if (Looper.myLooper() == Looper.getMainLooper())
            throw Refusal(1003, "tts-main-thread")
        val request = SpeechRequest(args)
        if (!mainHandler.post { ttsSpeakOnMain(context.applicationContext, request) })
            throw Refusal(1003, "tts-unavailable")
        val accepted = request.await(5, TimeUnit.SECONDS)
        if (accepted != true) {
            // A timed-out request is cancelled before it can reach speak().
            mainHandler.post { pendingSpeech.remove(request) }
            throw Refusal(1003, if (accepted == null) "tts-timeout" else "tts-rejected")
        }
        return emptyResult()
    }

    private fun ttsSpeakOnMain(context: Context, request: SpeechRequest) {
        val current = tts
        when {
            current != null && ttsReady ->
                request.execute { speakNow(current, request.args) }
            current != null -> pendingSpeech.add(request)
            else -> {
                pendingSpeech.add(request)
                tts = TextToSpeech(context) { status -> mainHandler.post {
                    val ready = status == TextToSpeech.SUCCESS
                    ttsReady = ready
                    if (ready) tts?.let { engine ->
                        pendingSpeech.forEach { pending ->
                            pending.execute { speakNow(engine, pending.args) }
                        }
                    } else {
                        pendingSpeech.forEach { pending -> pending.execute { false } }
                        tts?.shutdown()
                        tts = null
                    }
                    pendingSpeech.clear()
                } }
            }
        }
    }

    private fun speakNow(engine: TextToSpeech, args: JsonObject): Boolean =
        engine.setPitch(
            args["pitch"]?.let { (it as JsonPrimitive).content.toFloat() } ?: 1f,
        ) == TextToSpeech.SUCCESS &&
            engine.setSpeechRate(
                args["rate"]?.let { (it as JsonPrimitive).content.toFloat() } ?: 1f,
            ) == TextToSpeech.SUCCESS &&
            engine.speak(
                args.stringOr("text"),
                TextToSpeech.QUEUE_ADD,
                null,
                "jetpacs-${System.nanoTime()}",
            ) == TextToSpeech.SUCCESS

    private fun volumeSet(context: Context, args: JsonObject): JsonObject {
        val audio = context.getSystemService(AudioManager::class.java)
        val stream = when (args.stringOr("stream")) {
            "music" -> AudioManager.STREAM_MUSIC
            "ring" -> AudioManager.STREAM_RING
            "alarm" -> AudioManager.STREAM_ALARM
            "notification" -> AudioManager.STREAM_NOTIFICATION
            "call" -> AudioManager.STREAM_VOICE_CALL
            "system" -> AudioManager.STREAM_SYSTEM
            else -> throw Refusal(1003, "stream-unavailable")
        }
        val max = audio.getStreamMaxVolume(stream)
        val level = requireNotNull(integralLongOrNull(args["level"]))
            .coerceIn(0, max.toLong()).toInt()
        try {
            audio.setStreamVolume(stream, level, 0)
        } catch (_: SecurityException) {
            throw Refusal(1002, "permission-denied", PERMISSION_NOTIFICATION_POLICY)
        }
        return buildJsonObject { put("max", max) }
    }

    private fun ringerMode(context: Context, args: JsonObject): JsonObject {
        val manager = context.getSystemService(AudioManager::class.java)
        val mode = when (args.stringOr("mode")) {
            "normal" -> AudioManager.RINGER_MODE_NORMAL
            "vibrate" -> AudioManager.RINGER_MODE_VIBRATE
            "silent" -> AudioManager.RINGER_MODE_SILENT
            else -> throw Refusal(1003, "ringer-mode-unavailable")
        }
        if (mode == AudioManager.RINGER_MODE_SILENT &&
            !context.getSystemService(NotificationManager::class.java)
                .isNotificationPolicyAccessGranted) {
            throw Refusal(1002, "permission-denied", PERMISSION_NOTIFICATION_POLICY)
        }
        manager.ringerMode = mode
        return emptyResult()
    }

    private fun flashlight(context: Context, args: JsonObject): JsonObject {
        if (!granted(context, Manifest.permission.CAMERA))
            throw Refusal(1002, "permission-denied", PERMISSION_CAMERA)
        val manager = context.getSystemService(CameraManager::class.java)
        val camera = manager.cameraIdList.firstOrNull { id ->
            manager.getCameraCharacteristics(id)
                .get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
        } ?: throw Refusal(1003, "flashlight-unavailable")
        manager.setTorchMode(camera, args.boolOr("on"))
        return emptyResult()
    }

    private fun mediaKey(context: Context, args: JsonObject): JsonObject {
        val key = when (args.stringOr("key")) {
            "play_pause" -> KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE
            "play" -> KeyEvent.KEYCODE_MEDIA_PLAY
            "pause" -> KeyEvent.KEYCODE_MEDIA_PAUSE
            "next" -> KeyEvent.KEYCODE_MEDIA_NEXT
            "previous" -> KeyEvent.KEYCODE_MEDIA_PREVIOUS
            "stop" -> KeyEvent.KEYCODE_MEDIA_STOP
            "fast_forward" -> KeyEvent.KEYCODE_MEDIA_FAST_FORWARD
            "rewind" -> KeyEvent.KEYCODE_MEDIA_REWIND
            else -> throw Refusal(1003, "media-key-unavailable")
        }
        context.getSystemService(AudioManager::class.java).apply {
            dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, key))
            dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, key))
        }
        return emptyResult()
    }

    private fun clipboardRead(context: Context, maxFieldBytes: Long): JsonObject =
        onMainBlocking("clipboard.read") {
            val manager = context.getSystemService(ClipboardManager::class.java)
            val clip = manager.primaryClip
            val text = if (clip == null || clip.itemCount == 0) ""
            else clip.getItemAt(0).text?.toString()
                ?: throw Refusal(1003, "clipboard-too-large")
            if (jcsStringBytes(text) > maxFieldBytes)
                throw Refusal(1003, "clipboard-too-large")
            buildJsonObject { put("text", text) }
        }

    private fun brightnessSet(context: Context, args: JsonObject): JsonObject {
        if (!Settings.System.canWrite(context))
            throw Refusal(1002, "permission-denied", PERMISSION_WRITE_SETTINGS)
        val level = requireNotNull(integralLongOrNull(args["level"])).toInt()
        Settings.System.putInt(context.contentResolver,
            Settings.System.SCREEN_BRIGHTNESS_MODE,
            Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL)
        if (!Settings.System.putInt(context.contentResolver,
                Settings.System.SCREEN_BRIGHTNESS, level)) {
            throw Refusal(1003, "brightness-write-failed")
        }
        return emptyResult()
    }

    private fun dndSet(context: Context, args: JsonObject): JsonObject {
        val manager = context.getSystemService(NotificationManager::class.java)
        if (!manager.isNotificationPolicyAccessGranted)
            throw Refusal(1002, "permission-denied", PERMISSION_NOTIFICATION_POLICY)
        val filter = when (args.stringOr("mode")) {
            "on" -> NotificationManager.INTERRUPTION_FILTER_NONE
            "off" -> NotificationManager.INTERRUPTION_FILTER_ALL
            "priority" -> NotificationManager.INTERRUPTION_FILTER_PRIORITY
            else -> throw Refusal(1003, "dnd-mode-unavailable")
        }
        manager.setInterruptionFilter(filter)
        return emptyResult()
    }

    private fun stateGet(args: JsonObject, state: DeviceStateAccess): JsonObject {
        val requested = args.arrOrNull("types")?.map { (it as JsonPrimitive).content }
            ?: state.stateTypes.sorted()
        val unavailable = LinkedHashMap<String, String>()
        val samples = LinkedHashMap<String, JsonObject>()
        requested.forEach { type ->
            state.sample(type)?.let { samples[type] = it }
                ?: run { unavailable[type] = state.unavailableReason(type) }
        }
        return buildJsonObject {
            put("states", JsonObject(samples))
            if (unavailable.isNotEmpty()) put("unavailable", buildJsonObject {
                unavailable.forEach { (type, reason) -> put(type, reason) }
            })
            args.arrOrNull("when")?.let { put("holds", state.predicatesHold(it)) }
        }
    }

    private fun triggerFire(args: JsonObject, fire: (String) -> Boolean): JsonObject {
        if (!fire(args.stringOr("id"))) throw Refusal(1003, "trigger-unavailable")
        return emptyResult()
    }

    private fun permissionMap(context: Context): JsonObject = buildJsonObject {
        put(PERMISSION_CAMERA, granted(context, Manifest.permission.CAMERA))
        put(PERMISSION_WRITE_SETTINGS, Settings.System.canWrite(context))
        put(PERMISSION_DRAW_OVERLAYS, Settings.canDrawOverlays(context))
        put(PERMISSION_NOTIFICATION_POLICY,
            context.getSystemService(NotificationManager::class.java)
                .isNotificationPolicyAccessGranted)
        put(PERMISSION_POST_NOTIFICATIONS,
            granted(context, Manifest.permission.POST_NOTIFICATIONS))
        put(PERMISSION_EXACT_ALARMS,
            context.getSystemService(AlarmManager::class.java).canScheduleExactAlarms())
        put(PERMISSION_READ_CALENDAR, granted(context, Manifest.permission.READ_CALENDAR))
        put(PERMISSION_RECEIVE_SMS, granted(context, Manifest.permission.RECEIVE_SMS))
        put(PERMISSION_READ_PHONE_STATE, granted(context, Manifest.permission.READ_PHONE_STATE))
        put(PERMISSION_READ_CALL_LOG, granted(context, Manifest.permission.READ_CALL_LOG))
        put(PERMISSION_BLUETOOTH_CONNECT,
            granted(context, Manifest.permission.BLUETOOTH_CONNECT))
        put(PERMISSION_USAGE_STATS, usageAccessGranted(context))
        put(PERMISSION_ACTIVITY_RECOGNITION,
            granted(context, Manifest.permission.ACTIVITY_RECOGNITION))
        put(PERMISSION_HEALTH_READ_STEPS,
            granted(context, ANDROID_PERMISSION_HEALTH_READ_STEPS))
    }

    private fun usageAccessGranted(context: Context): Boolean {
        val appOps = context.getSystemService(AppOpsManager::class.java) ?: return false
        val mode = appOps.unsafeCheckOpNoThrow(
            AppOpsManager.OPSTR_GET_USAGE_STATS,
            Process.myUid(),
            context.packageName,
        )
        return if (mode == AppOpsManager.MODE_DEFAULT) {
            granted(context, Manifest.permission.PACKAGE_USAGE_STATS)
        } else {
            mode == AppOpsManager.MODE_ALLOWED
        }
    }

    private fun intentAllowlistJson(): JsonArray = buildJsonArray {
        INTENT_RULES.forEach { rule -> add(buildJsonObject {
            put("action", rule.action)
            put("mode", rule.mode)
            rule.packageName?.let { put("package", it) }
            rule.className?.let { put("class_name", it) }
            if (rule.schemes.isNotEmpty()) put("schemes", strings(rule.schemes.sorted()))
            if (rule.authorities.isNotEmpty())
                put("authorities", strings(rule.authorities.sorted()))
            if (rule.mimeTypes.isNotEmpty())
                put("mime_types", strings(rule.mimeTypes.sorted()))
            if (rule.extraKeys.isNotEmpty())
                put("extra_keys", strings(rule.extraKeys.sorted()))
            if (rule.trigger) put("trigger", true)
        }) }
    }

    private fun granted(context: Context, permission: String): Boolean =
        context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    private fun strings(values: Iterable<String>): JsonArray =
        JsonArray(values.map(::JsonPrimitive))

    private fun jcsStringBytes(value: String): Long =
        JsonPrimitive(value).toString().toByteArray(Charsets.UTF_8).size.toLong()

    // Object member order does not affect encoded length; kotlinx uses the
    // same JSON string escaping as the wire serializer for these scalars.
    private fun encodedBytes(value: JsonObject): Long =
        value.toString().toByteArray(Charsets.UTF_8).size.toLong()

    private fun emptyResult() = JsonObject(emptyMap())

    private fun onMainBlocking(capability: String, block: () -> JsonObject): JsonObject {
        if (Looper.myLooper() == Looper.getMainLooper()) return block()
        val latch = CountDownLatch(1)
        var result: JsonObject? = null
        var failure: Throwable? = null
        mainHandler.post {
            try {
                result = block()
            } catch (caught: Throwable) {
                failure = caught
            } finally {
                latch.countDown()
            }
        }
        if (!latch.await(2, TimeUnit.SECONDS))
            throw Refusal(1003, "$capability-timeout")
        failure?.let { throw it }
        return result ?: throw Refusal(1003, "$capability-no-result")
    }
}
