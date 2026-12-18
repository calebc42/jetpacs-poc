// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.material3

import androidx.compose.foundation.text.input.OutputTransformation
import androidx.compose.foundation.text.input.TextFieldBuffer
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.remember
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import com.calebc42.ebp.renderer.compose.OrgEditorFoldController
import com.calebc42.ebp.renderer.compose.OrgFoldProjection
import com.calebc42.ebp.renderer.compose.OrgFoldRegion
import com.calebc42.ebp.renderer.compose.RichBlock
import com.calebc42.ebp.renderer.compose.RichProjection
import com.calebc42.ebp.renderer.compose.RichRole
import com.calebc42.ebp.renderer.compose.RichSpan
import com.calebc42.ebp.renderer.compose.applyProjectedStylesAndFolds
import com.calebc42.ebp.renderer.compose.projectRich
import com.calebc42.ebp.renderer.compose.scanOrgFoldRegions

/**
 * Span styles for a rich live-preview prose editor, one per [RichRole].
 *
 * Markup has two looks: [hiddenMarkup] shrinks it to nothing outside the
 * block being edited, and [revealedMarkup] shows it, receding, inside that
 * block. Neither changes a character, so offsets stay the identity.
 */
@Immutable
internal data class RichEditorStyle(
    val headings: List<SpanStyle>,
    val bold: SpanStyle,
    val italic: SpanStyle,
    val underline: SpanStyle,
    val strike: SpanStyle,
    val code: SpanStyle,
    val link: SpanStyle,
    val quote: SpanStyle,
    val listMarker: SpanStyle,
    val todo: SpanStyle,
    val done: SpanStyle,
    val tag: SpanStyle,
    val table: SpanStyle,
    val meta: SpanStyle,
    val hiddenMarkup: SpanStyle,
    val revealedMarkup: SpanStyle,
) {
    fun styleFor(span: RichSpan, revealed: Boolean): SpanStyle = when (span.role) {
        RichRole.Heading -> headings[(span.level - 1).coerceIn(0, headings.lastIndex)]
        RichRole.Bold -> bold
        RichRole.Italic -> italic
        RichRole.Underline -> underline
        RichRole.Strike -> strike
        RichRole.Code -> code
        RichRole.Link -> link
        RichRole.Quote -> quote
        RichRole.ListMarker -> listMarker
        RichRole.Todo -> todo
        RichRole.Done -> done
        RichRole.Tag -> tag
        RichRole.Table -> table
        RichRole.Meta -> meta
        RichRole.Markup -> if (revealed) revealedMarkup else hiddenMarkup
    }
}

/** The theme's rich editor styles. */
@Composable
internal fun rememberRichEditorStyle(): RichEditorStyle {
    val typography = MaterialTheme.typography
    val colors = MaterialTheme.colorScheme
    val syntax = LocalSyntaxColors.current
    val mono = LocalEbpFontFamilies.current.monospace
    return remember(typography, colors, syntax, mono) {
        val body = typography.bodyLarge.fontSize
        val large = typography.titleLarge.fontSize
        val heading = { size: Float -> SpanStyle(fontSize = size.sp, fontWeight = FontWeight.SemiBold) }
        RichEditorStyle(
            headings = listOf(
                heading(typography.headlineSmall.fontSize.value),
                heading(large.value),
                heading((large.value + body.value) / 2f),
                heading(body.value),
            ),
            bold = SpanStyle(fontWeight = FontWeight.Bold),
            italic = SpanStyle(fontStyle = FontStyle.Italic),
            underline = SpanStyle(textDecoration = TextDecoration.Underline),
            strike = SpanStyle(textDecoration = TextDecoration.LineThrough),
            code = SpanStyle(fontFamily = mono, background = colors.surfaceVariant),
            link = SpanStyle(color = colors.primary, textDecoration = TextDecoration.Underline),
            quote = SpanStyle(fontStyle = FontStyle.Italic, color = colors.onSurfaceVariant),
            listMarker = SpanStyle(color = colors.primary, fontWeight = FontWeight.Bold),
            todo = SpanStyle(color = syntax.todo, fontWeight = FontWeight.Bold),
            done = SpanStyle(color = syntax.done, fontWeight = FontWeight.Bold),
            tag = SpanStyle(color = syntax.tag, fontSize = typography.labelMedium.fontSize),
            table = SpanStyle(fontFamily = mono),
            meta = SpanStyle(color = colors.outline, fontSize = typography.labelMedium.fontSize),
            hiddenMarkup = SpanStyle(fontSize = 0.01.em, color = Color.Transparent),
            revealedMarkup = SpanStyle(color = colors.outline),
        )
    }
}

/** What a rich field needs to draw: its language and theme styles. */
@Immutable
internal data class RichFieldStyle(val language: String, val style: RichEditorStyle)

/**
 * The field's one stable output transformation, rich or not.
 *
 * [base] (the editor's syntax and Emacs fontify styling) always applies.
 * When [rich] answers a style, the rich projection layers on top: the
 * blocks the [selection] touches keep their markup visible, every other
 * block hides it. Both lambdas read snapshot state, so a toggle, a theme
 * change or a caret move re-styles the field WITHOUT a new transformation
 * instance — a new instance restarts the input session and flickers the
 * keyboard (see [LiveAnnotationOutputTransformation]).
 */
internal class RichOutputTransformation(
    private val base: OutputTransformation,
    private val rich: () -> RichFieldStyle?,
    private val selection: () -> TextRange,
    private val baseSpans: ((String) -> List<AnnotatedString.Range<SpanStyle>>)? = null,
    private val foldController: () -> OrgEditorFoldController? = { null },
    private val ellipsisStyle: () -> SpanStyle = { SpanStyle() },
) : OutputTransformation {
    private var cachedKey: Pair<String, String>? = null
    private var cachedProjection = RichProjection.Empty
    private var cachedFoldSource: String? = null
    private var cachedFoldRegions = emptyList<OrgFoldRegion>()

    override fun TextFieldBuffer.transformOutput() {
        val source = asCharSequence().toString()
        val sel = selection()
        val fc = foldController()
        val foldProjection = if (fc != null) {
            fc.projectionFor(source, foldRegionsFor(source), sel)
        } else {
            OrgFoldProjection.Empty
        }
        val field = rich()
        if (!foldProjection.hasActiveFolds && baseSpans == null) {
            base.applyRichBase(this)
            if (field != null) {
                richSpanStyles(projectionFor(field.language, source), sel, field.style)
                    .forEach { addStyle(it.item, it.start, it.end) }
            }
            return
        }
        applyProjectedStylesAndFolds(foldProjection, ellipsisStyle()) { emit ->
            baseSpans?.invoke(source)?.forEach { emit(it.start, it.end, it.item) }
            if (field != null) {
                richSpanStyles(projectionFor(field.language, source), sel, field.style)
                    .forEach { emit(it.start, it.end, it.item) }
            }
        }
    }

    private fun foldRegionsFor(source: String): List<OrgFoldRegion> {
        if (source != cachedFoldSource) {
            cachedFoldRegions = scanOrgFoldRegions(source)
            cachedFoldSource = source
        }
        return cachedFoldRegions
    }

    /** Parse once per text: a caret move re-styles from the cached projection. */
    internal fun projectionFor(language: String, source: String): RichProjection {
        val key = language to source
        if (key != cachedKey) {
            cachedProjection = projectRich(language, source)
            cachedKey = key
        }
        return cachedProjection
    }
}

/**
 * The span styles a rich field draws for [projection] with the caret or
 * selection at [selection]: markup inside the touched blocks is revealed,
 * all other markup hidden.
 */
internal fun richSpanStyles(
    projection: RichProjection,
    selection: TextRange,
    style: RichEditorStyle,
): List<AnnotatedString.Range<SpanStyle>> {
    val active = projection.activeBlocks(selection.min, selection.max)
    return projection.spans.map { span ->
        AnnotatedString.Range(style.styleFor(span, revealed = active.containsSpan(span)), span.start, span.end)
    }
}

private fun List<RichBlock>.containsSpan(span: RichSpan): Boolean =
    any { span.start >= it.start && span.end <= it.end }

/** Run [this] on [buffer] outside any transformation class, so the call cannot
 * resolve to the caller's own member extension. */
private fun OutputTransformation.applyRichBase(buffer: TextFieldBuffer) {
    with(buffer) { transformOutput() }
}
