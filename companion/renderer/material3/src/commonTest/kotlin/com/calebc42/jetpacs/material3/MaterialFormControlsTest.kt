// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.material3

import com.calebc42.ebp.wire.SurfaceStore
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class MaterialFormControlsTest {

    @Test
    fun dialogProfileAdmitsFormLayoutAndMaterial3FormControls() {
        val expectedDialogNodes = setOf(
            "flow_row",
            "card",
            "collapsible",
            "button_group",
            "tabs",
            "tab_selector",
            "material3.stepper",
            "material3.rating_bar",
            "material3.chip_input",
            "material3.color_swatches",
        )
        assertTrue(
            "missing dialog nodes: ${expectedDialogNodes - NodeSupport.DIALOG_NODE_TYPES}",
            NodeSupport.DIALOG_NODE_TYPES.containsAll(expectedDialogNodes),
        )
    }

    @Test
    fun statefulExtensionControlsPublishAuthoredDefaultsAndPreserveCompatibleDrafts() {
        val vocab = NodeSupport.NODE_VOCABULARY
        val stepper = Json.parseToJsonElement(
            """{"t":"material3.stepper","id":"qty","value":3,"min":0,"max":10}""",
        ) as JsonObject
        val rating = Json.parseToJsonElement(
            """{"t":"material3.rating_bar","id":"score","value":4.5,"max":5,"allow_half":true}""",
        ) as JsonObject
        val chips = Json.parseToJsonElement(
            """{"t":"material3.chip_input","id":"tags","values":["org","mobile"]}""",
        ) as JsonObject
        val swatches = Json.parseToJsonElement(
            """{"t":"material3.color_swatches","id":"accent","value":"teal","swatches":[{"value":"teal","color":"#00897B"}]}""",
        ) as JsonObject

        assertEquals(JsonPrimitive(3), SurfaceStore.authoredValueOf(stepper, vocab))
        assertEquals(JsonPrimitive(4.5), SurfaceStore.authoredValueOf(rating, vocab))
        assertEquals(
            JsonArray(listOf(JsonPrimitive("org"), JsonPrimitive("mobile"))),
            SurfaceStore.authoredValueOf(chips, vocab),
        )
        assertEquals(JsonPrimitive("teal"), SurfaceStore.authoredValueOf(swatches, vocab))

        val store = SurfaceStore(maxSurfaces = 16L, maxSurfaceIds = 64L, nodeVocabulary = vocab)
        val doc = Json.parseToJsonElement(
            """{"t":"column","children":[
                {"t":"material3.stepper","id":"qty","value":3,"min":0,"max":10},
                {"t":"material3.chip_input","id":"tags","values":["org"]}
            ]}""",
        ) as JsonObject
        store.update("app:forms", 1L, doc, null, null, null)
        assertTrue(store.tryPutDraft("app:forms", "qty", JsonPrimitive(7), 65_536L))
        assertTrue(
            store.tryPutDraft(
                "app:forms",
                "tags",
                JsonArray(listOf(JsonPrimitive("org"), JsonPrimitive("forms"))),
                65_536L,
            ),
        )
        // Re-pushing a compatible snapshot preserves both extension drafts.
        store.update("app:forms", 2L, doc, null, null, null)
        val displays = store.inputDisplays()
        assertEquals(JsonPrimitive(7), displays["app:forms" to "qty"]?.value)
        assertEquals(
            JsonArray(listOf(JsonPrimitive("org"), JsonPrimitive("forms"))),
            displays["app:forms" to "tags"]?.value,
        )
    }
}
