// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.material3

import androidx.activity.ComponentActivity
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import com.calebc42.jetpacs.material3.testing.RecordingMaterialHost
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ListContinuationTest {
    @get:Rule val compose = createAndroidComposeRule(ComponentActivity::class.java)

    private fun window(first: Int, last: Int, cursor: Int = last, label: String = "", mark: Int? = null) = buildJsonObject {
        put("t", "lazy_column"); put("key", "reader")
        putJsonArray("children") {
            for (i in first..last) add(buildJsonObject {
                put("t", "text"); put("key", "row-$i"); put("text", "Row $i$label"); put("height", 60)
                if (mark == i) put("scroll_here", true)
            })
        }
        putJsonObject("on_start_reached") { put("action", "previous"); put("when_offline", "drop") }
        putJsonObject("on_end_reached") {
            put("action", "next"); put("when_offline", "drop")
            putJsonObject("args") { put("cursor", cursor) }
        }
    }

    @Test fun shortListLoadsOnlyOnUserEdgeAndDeduplicatesAcrossUpdates() {
        val host = RecordingMaterialHost()
        var node by mutableStateOf(window(0, 0))
        val root = RenderCtx(surface = "app:edge-test", bridge = host)
        compose.setContent { RenderNode(node, root.child(node, 0)) }
        compose.waitForIdle()
        assertTrue(host.dispatched.isEmpty())
        val list = compose.onNode(hasScrollAction())
        list.performTouchInput { swipeUp() }
        compose.runOnIdle { assertEquals(listOf("next"), host.dispatched.map { it.name }) }
        list.performTouchInput { swipeUp() }
        compose.runOnIdle { node = window(0, 0, label = " refreshed") }
        list.performTouchInput { swipeUp() }
        compose.runOnIdle { assertEquals(1, host.dispatched.size); node = window(0, 0, cursor = 1) }
        compose.waitForIdle()
        assertEquals(1, host.dispatched.size)
        list.performTouchInput { swipeUp() }
        list.performTouchInput { swipeDown() }
        compose.runOnIdle { assertEquals(listOf("next", "next", "previous"), host.dispatched.map { it.name }) }
    }

    @Test fun programmaticScrollDoesNotLoadAndOverlappingWindowRetainsRow() {
        val host = RecordingMaterialHost()
        var node by mutableStateOf(window(0, 39, mark = 39))
        val root = RenderCtx(surface = "app:edge-anchor", bridge = host)
        compose.setContent { RenderNode(node, root.child(node, 0)) }
        val list = compose.onNode(hasScrollAction())
        compose.waitForIdle()
        compose.runOnIdle { assertTrue(host.dispatched.isEmpty()) }
        list.performTouchInput { swipeUp() }
        compose.runOnIdle { assertEquals(1, host.dispatched.size) }
        val before = compose.onNodeWithText("Row 39").fetchSemanticsNode().boundsInRoot.top
        compose.runOnIdle { node = window(20, 59) }
        compose.waitForIdle()
        val after = compose.onNodeWithText("Row 39").fetchSemanticsNode().boundsInRoot.top
        assertEquals(before, after, 1f)
        assertEquals(1, host.dispatched.size)
    }
    @Test fun saveableRestorationDoesNotRearmOrDispatchAnUnchangedEdge() {
        val host = RecordingMaterialHost()
        val node = window(0, 0)
        val root = RenderCtx(surface = "app:edge-restore", bridge = host)
        val restoration = StateRestorationTester(compose)
        restoration.setContent { RenderNode(node, root.child(node, 0)) }
        compose.onNode(hasScrollAction()).performTouchInput { swipeUp() }
        compose.runOnIdle { assertEquals(1, host.dispatched.size) }
        restoration.emulateSavedInstanceStateRestore()
        compose.waitForIdle()
        assertEquals(1, host.dispatched.size)
        compose.onNode(hasScrollAction()).performTouchInput { swipeUp() }
        compose.runOnIdle { assertEquals(1, host.dispatched.size) }
    }

    @Test fun nestedListGestureDoesNotTriggerTheAncestorEdge() {
        val host = RecordingMaterialHost()
        val inner = JsonObject(window(0, 0, cursor = 111) + ("height" to JsonPrimitive(180)))
        val node = JsonObject(window(0, 0, cursor = 222) +
            ("children" to JsonArray(listOf(inner))))
        val root = RenderCtx(surface = "app:edge-nested", bridge = host)
        compose.setContent { RenderNode(node, root.child(node, 0)) }
        compose.onAllNodes(hasScrollAction())[1].performTouchInput { swipeUp() }
        compose.runOnIdle {
            assertEquals(1, host.dispatched.size)
            assertEquals(JsonPrimitive(111), host.dispatched.single().request.descriptor["args"]!!.jsonObject["cursor"])
        }
    }

    @Test fun richTextInThemedScaffoldContinuesAtTheEdge() {
        val host = RecordingMaterialHost()
        val list = window(0, 39, mark = 39)
        val richChildren = (list.getValue("children") as JsonArray).map { raw ->
            val row = raw as JsonObject
            JsonObject(row - "text" + mapOf(
                "t" to JsonPrimitive("rich_text"),
                "spans" to buildJsonArray { add(buildJsonObject { put("text", row.getValue("text")) }) }
            ))
        }
        val node = buildJsonObject {
            put("t", "scaffold")
            put("body", JsonObject(list + ("children" to JsonArray(richChildren))))
        }
        val root = RenderCtx(surface = "app:edge-chrome", bridge = host)
        compose.setContent {
            androidx.compose.material3.MaterialTheme { RenderNode(node, root.child(node, 0)) }
        }
        val scrolling = compose.onNode(hasScrollAction())
        compose.runOnIdle { assertTrue(host.dispatched.isEmpty()) }
        scrolling.performTouchInput { swipeUp() }
        compose.runOnIdle { assertEquals(1, host.dispatched.count { it.name == "next" }) }
    }

}
