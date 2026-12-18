// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion

import android.app.usage.UsageEvents
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class IntentAllowlistPolicyTest {
    @Test
    fun sendRuleRequiresItsExactMimeAndExtraKeys() {
        assertNotNull(AppCapabilities.matchingIntentRule(buildJsonObject {
            put("action", "android.intent.action.SEND")
            put("mime", "text/plain")
            putJsonObject("extras") { put("android.intent.extra.TEXT", "hello") }
        }))
        assertNull(AppCapabilities.matchingIntentRule(buildJsonObject {
            put("action", "android.intent.action.SEND")
        }))
        assertNull(AppCapabilities.matchingIntentRule(buildJsonObject {
            put("action", "android.intent.action.SEND")
            put("mime", "text/plain")
            putJsonObject("extras") { put("attacker.extra", "hello") }
        }))
        assertNull(AppCapabilities.matchingIntentRule(buildJsonObject {
            put("action", "android.intent.action.SEND")
            put("mime", "text/plain")
            put("package", "example.attacker")
        }))
    }

    @Test
    fun uriRulesRequireExactSchemeAndRejectAuthorityOrUserInfo() {
        assertNotNull(AppCapabilities.matchingIntentRule(buildJsonObject {
            put("action", "android.intent.action.DIAL")
            put("data", "tel:+15551212")
        }))
        assertNull(AppCapabilities.matchingIntentRule(buildJsonObject {
            put("action", "android.intent.action.DIAL")
            put("data", "sms:+15551212")
        }))
        assertNull(AppCapabilities.matchingIntentRule(buildJsonObject {
            put("action", "android.intent.action.DIAL")
            put("data", "tel://user@example.test")
        }))
        assertNotNull(AppCapabilities.matchingIntentRule(buildJsonObject {
            put("action", "android.intent.action.VIEW")
            put("data", "geo:39.7,-104.9")
        }))
        assertNull(AppCapabilities.matchingIntentRule(buildJsonObject {
            put("action", "android.intent.action.VIEW")
            put("data", "geo://example.test/39.7,-104.9")
        }))
    }

    @Test
    fun aggregateUsageDurationsPairsResumesAndClosesOnScreenOff() {
        val durations = AppCapabilities.aggregateUsageDurations(
            startMs = 1_000L,
            endMs = 10_000L,
            events = listOf(
                AppCapabilities.UsageIntervalEvent("org.gnu.emacs", 2_000L, UsageEvents.Event.ACTIVITY_RESUMED),
                AppCapabilities.UsageIntervalEvent("org.gnu.emacs", 5_000L, UsageEvents.Event.ACTIVITY_PAUSED),
                AppCapabilities.UsageIntervalEvent("com.calebc42.jetpacs.companion", 5_000L, UsageEvents.Event.ACTIVITY_RESUMED),
                AppCapabilities.UsageIntervalEvent("", 7_000L, UsageEvents.Event.SCREEN_NON_INTERACTIVE),
                AppCapabilities.UsageIntervalEvent("org.gnu.emacs", 8_500L, UsageEvents.Event.ACTIVITY_RESUMED),
            ),
        )
        assertEquals(
            mapOf(
                "org.gnu.emacs" to 4_500L,
                "com.calebc42.jetpacs.companion" to 2_000L,
            ),
            durations,
        )
    }

    @Test
    fun aggregateUsageMetricsCountsDistinctAppOpensAndCoalescesIntraAppTransitions() {
        val metrics = AppCapabilities.aggregateUsageMetrics(
            startMs = 0L,
            endMs = 20_000L,
            events = listOf(
                // Open #1 of Emacs (Activity A -> Activity B within 50ms = still Open #1)
                AppCapabilities.UsageIntervalEvent("org.gnu.emacs", 1_000L, UsageEvents.Event.ACTIVITY_RESUMED),
                AppCapabilities.UsageIntervalEvent("org.gnu.emacs", 3_000L, UsageEvents.Event.ACTIVITY_PAUSED),
                AppCapabilities.UsageIntervalEvent("org.gnu.emacs", 3_050L, UsageEvents.Event.ACTIVITY_RESUMED),
                AppCapabilities.UsageIntervalEvent("org.gnu.emacs", 5_000L, UsageEvents.Event.ACTIVITY_PAUSED),
                // Switch to Jetpacs (Open #1 of Jetpacs)
                AppCapabilities.UsageIntervalEvent("com.calebc42.jetpacs.companion", 5_000L, UsageEvents.Event.ACTIVITY_RESUMED),
                AppCapabilities.UsageIntervalEvent("com.calebc42.jetpacs.companion", 8_000L, UsageEvents.Event.ACTIVITY_PAUSED),
                // Switch back to Emacs (Open #2 of Emacs)
                AppCapabilities.UsageIntervalEvent("org.gnu.emacs", 8_000L, UsageEvents.Event.ACTIVITY_RESUMED),
                // Screen turns off at 10_000L, then unlocks back into Emacs at 15_000L (Open #3 of Emacs)
                AppCapabilities.UsageIntervalEvent("", 10_000L, UsageEvents.Event.SCREEN_NON_INTERACTIVE),
                AppCapabilities.UsageIntervalEvent("org.gnu.emacs", 15_000L, UsageEvents.Event.ACTIVITY_RESUMED),
            ),
        )
        assertEquals(
            mapOf(
                "org.gnu.emacs" to AppCapabilities.PackageUsageSummary(foregroundMs = 10_950L, launchCount = 3),
                "com.calebc42.jetpacs.companion" to AppCapabilities.PackageUsageSummary(foregroundMs = 3_000L, launchCount = 1),
            ),
            metrics,
        )
    }
}
