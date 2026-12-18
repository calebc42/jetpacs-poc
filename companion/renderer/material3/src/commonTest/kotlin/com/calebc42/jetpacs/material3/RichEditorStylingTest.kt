// SPDX-License-Identifier: GPL-3.0-or-later
// Rich live preview: the caret's block shows its markup, every other block
// hides it, and the styles never reach outside the unchanged source.
package com.calebc42.jetpacs.material3

import androidx.compose.foundation.text.input.OutputTransformation
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import com.calebc42.ebp.renderer.compose.projectRich
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class RichEditorStylingTest {
    private val hidden = SpanStyle(fontSize = 0.01.em, color = Color.Transparent)
    private val revealed = SpanStyle(color = Color.Gray)
    private val plain = SpanStyle()
    private val style = RichEditorStyle(
        headings = listOf(
            SpanStyle(fontSize = 24.sp, fontWeight = FontWeight.SemiBold),
            SpanStyle(fontSize = 22.sp, fontWeight = FontWeight.SemiBold),
        ),
        bold = SpanStyle(fontWeight = FontWeight.Bold),
        italic = plain, underline = plain, strike = plain, code = plain, link = plain,
        quote = plain, listMarker = plain, todo = plain, done = plain, tag = plain,
        table = plain, meta = plain,
        hiddenMarkup = hidden,
        revealedMarkup = revealed,
    )

    private val source = "* Plan\nShip the *fix* today."

    private fun markupStyles(caret: Int): Map<String, SpanStyle> =
        richSpanStyles(projectRich("org", source), TextRange(caret), style)
            .filter { it.item == hidden || it.item == revealed }
            .associate { source.substring(it.start, it.end).let { text -> "$text@${it.start}" } to it.item }

    @Test
    fun theCaretLineRevealsItsMarkupAndOtherLinesHideTheirs() {
        // Caret on the paragraph: the heading's stars hide, the bold
        // delimiters on the caret's own line show.
        val onParagraph = markupStyles(caret = source.indexOf("fix"))
        assertEquals(hidden, onParagraph["* @0"])
        assertEquals(revealed, onParagraph["*@16"])
        assertEquals(revealed, onParagraph["*@20"])

        // Caret on the heading: the reverse.
        val onHeading = markupStyles(caret = 3)
        assertEquals(revealed, onHeading["* @0"])
        assertEquals(hidden, onHeading["*@16"])
        assertEquals(hidden, onHeading["*@20"])
    }

    @Test
    fun headingLevelsAndContentKeepTheirStylesWhereverTheCaretIs() {
        for (caret in listOf(0, source.length)) {
            val styles = richSpanStyles(projectRich("org", source), TextRange(caret), style)
            val heading = styles.single { it.item == style.headings[0] }
            assertEquals("Plan", source.substring(heading.start, heading.end))
            val bold = styles.single { it.item == style.bold }
            assertEquals("fix", source.substring(bold.start, bold.end))
        }
    }

    @Test
    fun everyStyleStaysInsideTheUnchangedSource() {
        val text = "#+title: T\n** TODO [[https://x.io][site]] :a:\n#+begin_src\n*x*\n#+end_src\n| a |"
        for (caret in text.indices) {
            for (range in richSpanStyles(projectRich("org", text), TextRange(caret), style)) {
                assertTrue(range.start in 0..text.length && range.end in range.start..text.length)
            }
        }
    }

    @Test
    fun theProjectionIsParsedOncePerText() {
        val transformation = RichOutputTransformation(
            base = OutputTransformation { },
            rich = { null },
            selection = { TextRange.Zero },
        )
        val first = transformation.projectionFor("org", source)
        assertSame(first, transformation.projectionFor("org", source))
        assertTrue(first !== transformation.projectionFor("org", "$source!"))
    }
}
