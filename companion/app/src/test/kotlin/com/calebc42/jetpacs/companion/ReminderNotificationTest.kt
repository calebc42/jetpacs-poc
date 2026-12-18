// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion

import com.calebc42.jetpacs.companion.host.PlatformEffectReconciler
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ReminderNotificationTest {
    @Test
    fun platformEffectRetainsTheAcceptedReminderDocument() {
        val actions = JsonArray(
            listOf(
                JsonObject(
                    mapOf(
                        "label" to JsonPrimitive("Complete"),
                        "on_tap" to JsonObject(
                            mapOf("action" to JsonPrimitive("grove.complete")),
                        ),
                    ),
                ),
            ),
        )
        val reminder = JsonObject(
            mapOf(
                "id" to JsonPrimitive("r1"),
                "title" to JsonPrimitive("Task"),
                "at_ms" to JsonPrimitive(42),
                "actions" to actions,
            ),
        )

        val effect = PlatformEffectReconciler.reminderNotification(
            owner = "grove",
            reminderId = "r1",
            atMs = 42,
            reminder = reminder,
            createdAtMs = 40,
        )

        assertEquals(PlatformEffectReconciler.REMINDER_NOTIFICATION_KIND, effect.kind)
        assertEquals(JsonPrimitive("grove"), effect.payload["owner"])
        assertEquals(reminder, effect.payload["reminder"])
        assertTrue(effect.effectId.startsWith("reminder-"))
        assertEquals(effect.dedupeKey, "reminder:${effect.effectId.removePrefix("reminder-")}")
    }

    @Test
    fun ownerAndActionCoordinatesHaveIndependentPendingIntentKeys() {
        assertNotEquals(
            Notifications.reminderKey("grove", "same"),
            Notifications.reminderKey("org-mode", "same"),
        )
        assertNotEquals(
            Notifications.reminderKey("grove", "same"),
            Notifications.reminderKey("grove", "same/action/0"),
        )
        assertNotEquals(
            Notifications.reminderKey("grove", "same/action/0"),
            Notifications.reminderKey("grove", "same/action/1"),
        )
    }

    @Test
    fun eachAppletGetsItsOwnGroupChannelAndShadeGroup() {
        assertEquals("applet:orgzly", Notifications.appletGroupId("orgzly"))
        assertEquals("reminders:orgzly", Notifications.reminderChannelId("orgzly"))
        assertNotEquals(
            Notifications.reminderChannelId("orgzly"),
            Notifications.reminderChannelId("bloom"),
        )
        assertEquals("reminders:bloom", Notifications.reminderGroupKey("bloom"))
        // The summary can never collide with a reminder of the same owner.
        assertNotEquals(
            Notifications.reminderSummaryKey("orgzly"),
            Notifications.reminderKey("orgzly", "summary"),
        )
        assertNotEquals(
            Notifications.reminderSummaryKey("orgzly"),
            Notifications.reminderSummaryKey("bloom"),
        )
    }

    @Test
    fun appletLabelsAndSummaryTextReadAsWords() {
        assertEquals("Orgzly", Notifications.appletLabel("orgzly"))
        assertEquals("Org Mode", Notifications.appletLabel("org-mode"))
        assertEquals("Jetpacs Files", Notifications.appletLabel("jetpacs.files"))
        assertEquals("1 reminder", Notifications.reminderSummaryText(1))
        assertEquals("3 reminders", Notifications.reminderSummaryText(3))
    }

    @Test
    fun notificationCreationTimestampPreservesRecordedEffectTime() {
        assertEquals(1_795_103_000_000L, Notifications.notificationWhenMs(1_795_103_000_000L, nowMs = 1_795_103_005_000L))
        assertEquals(1_795_103_005_000L, Notifications.notificationWhenMs(0L, nowMs = 1_795_103_005_000L))
        assertEquals(1L, Notifications.notificationWhenMs(0L, nowMs = 0L))
    }

    @Test
    fun surfaceContentExtractsSingleAndMultiLineBigTextCleanly() {
        val shortSpec = JsonObject(
            mapOf(
                "body" to JsonObject(
                    mapOf(
                        "t" to JsonPrimitive("column"),
                        "children" to JsonArray(
                            listOf(
                                JsonObject(
                                    mapOf(
                                        "t" to JsonPrimitive("text"),
                                        "style" to JsonPrimitive("title"),
                                        "text" to JsonPrimitive("Pomodoro · Focus"),
                                    ),
                                ),
                                JsonObject(
                                    mapOf(
                                        "t" to JsonPrimitive("text"),
                                        "style" to JsonPrimitive("body"),
                                        "text" to JsonPrimitive("Session 2 of 4"),
                                    ),
                                ),
                            ),
                        ),
                    ),
                ),
            ),
        )
        val shortContent = Notifications.extractSurfaceContent("notification:timer", shortSpec)
        assertEquals("Pomodoro · Focus", shortContent.title)
        assertEquals("Session 2 of 4", shortContent.summaryText)
        assertNull(shortContent.bigText)

        val multiLineSpec = JsonObject(
            mapOf(
                "body" to JsonObject(
                    mapOf(
                        "t" to JsonPrimitive("column"),
                        "children" to JsonArray(
                            listOf(
                                JsonObject(
                                    mapOf(
                                        "t" to JsonPrimitive("text"),
                                        "style" to JsonPrimitive("title"),
                                        "text" to JsonPrimitive("Morning Fortune"),
                                    ),
                                ),
                                JsonObject(
                                    mapOf(
                                        "t" to JsonPrimitive("text"),
                                        "style" to JsonPrimitive("body"),
                                        "text" to JsonPrimitive("The impediment to action advances action."),
                                    ),
                                ),
                                JsonObject(
                                    mapOf(
                                        "t" to JsonPrimitive("text"),
                                        "style" to JsonPrimitive("body"),
                                        "text" to JsonPrimitive("— Marcus Aurelius, Meditations V.20"),
                                    ),
                                ),
                            ),
                        ),
                    ),
                ),
            ),
        )
        val multiContent = Notifications.extractSurfaceContent("notification:fortune", multiLineSpec)
        assertEquals("Morning Fortune", multiContent.title)
        assertEquals(
            "The impediment to action advances action.  — Marcus Aurelius, Meditations V.20",
            multiContent.summaryText,
        )
        assertEquals(
            "The impediment to action advances action.\n— Marcus Aurelius, Meditations V.20",
            multiContent.bigText,
        )

        val fallbackSpec = JsonObject(
            mapOf(
                "body" to JsonObject(
                    mapOf(
                        "t" to JsonPrimitive("text"),
                        "text" to JsonPrimitive("Line one\nLine two"),
                    ),
                ),
            ),
        )
        val fallbackContent = Notifications.extractSurfaceContent("notification:org-clock", fallbackSpec)
        assertEquals("org-clock", fallbackContent.title)
        assertEquals("Line one\nLine two", fallbackContent.bigText)
        assertTrue(Notifications.needsBigTextStyle("Line one\nLine two"))
        assertFalse(Notifications.needsBigTextStyle("Short copy"))
    }

    @Test
    fun notifIconResMapsExtendedShadeActionIcons() {
        assertEquals(android.R.drawable.btn_star_big_on, Notifications.notifIconRes("star"))
        assertEquals(android.R.drawable.ic_popup_sync, Notifications.notifIconRes("refresh"))
        assertEquals(android.R.drawable.ic_menu_view, Notifications.notifIconRes("open"))
        assertEquals(android.R.drawable.ic_media_pause, Notifications.notifIconRes("pause"))
        assertEquals(android.R.drawable.ic_menu_close_clear_cancel, Notifications.notifIconRes("stop"))
    }
}
