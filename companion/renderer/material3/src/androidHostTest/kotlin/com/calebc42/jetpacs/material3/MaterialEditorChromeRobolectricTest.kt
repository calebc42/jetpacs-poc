// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.material3

import androidx.activity.ComponentActivity
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.calebc42.ebp.renderer.model.EditorMirror
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class MaterialEditorChromeRobolectricTest {
    @get:Rule
    val compose = createAndroidComposeRule(ComponentActivity::class.java)

    private val host = SpikeHost()

    private fun spec(json: String): JsonObject = Json.parseToJsonElement(json) as JsonObject

    @Test
    fun synchronizedSaveHoistsWithUnsavedStateAndDispatches() {
        host.editorMirrors.value = mapOf(
            ("doc:notes.org" to "fedit") to EditorMirror(
                text = "* Inbox\nUnsaved\n",
                cursorUtf16 = 16,
                selectionStartUtf16 = 16,
                selectionEndUtf16 = 16,
                sequence = 1,
                epoch = 1,
            ),
        )
        compose.setContent {
            EbpTheme(null) {
                RenderNode(
                    spec(
                        """
                        {
                          "t": "editor",
                          "id": "fedit",
                          "document": "doc:notes.org",
                          "syntax": "org",
                          "value": "* Inbox\nUnsaved\n",
                          "toolbar": [
                            {
                              "label": "Save",
                              "icon": "save",
                              "bar": "top",
                              "on_tap": {
                                "action": "jetpacs.files.save-buffer",
                                "args": {"path": "/tmp/notes.org", "dirty": true}
                              }
                            },
                            {"label": "Rule", "snippet": "-----", "bar": "top"}
                          ]
                        }
                        """.trimIndent(),
                    ),
                    "app:jetpacs.files",
                    host,
                )
            }
        }

        val saveButton = compose.onNodeWithContentDescription("Save")
        saveButton.assertIsDisplayed()
        saveButton.assert(
            SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Unsaved changes"),
        )
        saveButton.performClick()

        compose.runOnIdle {
            assertEquals(1, host.dispatched.size)
            assertEquals(
                "jetpacs.files.save-buffer",
                host.dispatched.single().descriptor["action"]?.jsonPrimitive?.content,
            )
        }
    }

    @Test
    fun bottomFormattingBarAutoHidesWithoutKeyboardAndPinsViaTopToggle() {
        compose.setContent {
            EbpTheme(null) {
                RenderNode(
                    spec(
                        """
                        {
                          "t": "editor",
                          "id": "local",
                          "syntax": "org",
                          "value": "* Note\n",
                          "toolbar": [
                            {"label": "Cite", "snippet": "[cite:@x]", "bar": "bottom"}
                          ]
                        }
                        """.trimIndent(),
                    ),
                    "app:test",
                    host,
                )
            }
        }

        compose.onNodeWithText("Cite").assertDoesNotExist()
        compose.onNodeWithContentDescription("Show formatting bar").assertIsDisplayed().performClick()
        compose.onNodeWithText("Cite").assertIsDisplayed()
        compose.onNodeWithContentDescription("Hide formatting bar").assertIsDisplayed()
    }
}
