// SPDX-License-Identifier: GPL-3.0-or-later
@file:OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)

package com.calebc42.jetpacs.renderer.jetpacs

import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.style.MutableStyleState
import androidx.compose.foundation.style.Style
import androidx.compose.foundation.style.StyleState
import androidx.compose.foundation.style.rememberUpdatedStyleState
import androidx.compose.foundation.style.styleable
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.KeyboardActionHandler
import androidx.compose.foundation.text.input.OutputTransformation
import androidx.compose.foundation.text.input.TextFieldDecorator
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.remember
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.constrainHeight
import androidx.compose.ui.unit.constrainWidth
import androidx.compose.ui.unit.dp
import com.calebc42.ebp.renderer.compose.EditorFoldGutterItem
import com.calebc42.ebp.renderer.compose.VisibleLineNumberItem
import kotlinx.coroutines.yield
import kotlin.math.abs

/**
 * Jetpacs' state-based Foundation editor.
 *
 * The incoming [modifier] remains on the sole editable semantics owner.
 * [style] changes only the work-surface visuals, and [lineNumbers] draws one
 * semantics-free logical-line gutter using the editor's own layout and scroll
 * state so wrapped lines never create false line numbers.
 */
@Composable
fun JetpacsEditor(
    state: TextFieldState,
    modifier: Modifier = Modifier,
    style: Style = Style,
    enabled: Boolean = true,
    readOnly: Boolean = false,
    lineNumbers: Boolean = false,
    chromeless: Boolean = false,
    useBodyTypography: Boolean = false,
    placeholder: String? = null,
    inputTransformation: InputTransformation? = null,
    outputTransformation: OutputTransformation? = null,
    keyboardOptions: KeyboardOptions = KeyboardOptions.Default,
    onKeyboardAction: KeyboardActionHandler? = null,
    lineLimits: TextFieldLineLimits = TextFieldLineLimits.MultiLine(3, Int.MAX_VALUE),
    interactionSource: MutableInteractionSource? = null,
    inputStyle: Style = Style,
    foldGutterItems: List<EditorFoldGutterItem> = emptyList(),
    visibleLineItems: List<VisibleLineNumberItem>? = null,
    onToggleFold: ((String) -> Unit)? = null,
    scrollToSelectionTrigger: Long = 0L,
    selectionDisplayOffset: Int? = null,
) {
    val source = interactionSource ?: remember { MutableInteractionSource() }
    val styleState = rememberUpdatedStyleState(source) {
        it.isEnabled = enabled
        it.isEditorReadOnly = readOnly
    }
    val baseStyle = if (chromeless) {
        JetpacsTheme.styles.editorChromeless
    } else {
        JetpacsTheme.styles.editor
    }
    val scrollState = rememberScrollState()
    val textLayoutState = remember { EditorTextLayoutState() }
    LaunchedEffect(scrollToSelectionTrigger) {
        if (scrollToSelectionTrigger <= 0L) return@LaunchedEffect
        yield()
        val layout = textLayoutState.result() ?: return@LaunchedEffect
        val displayLen = layout.layoutInput.text.length
        val targetOffset = (selectionDisplayOffset ?: state.selection.min).coerceIn(0, displayLen)
        val cursorRect = layout.getCursorRect(targetOffset)
        val desired = (cursorRect.top - scrollState.viewportSize * 0.18f)
            .toInt()
            .coerceIn(0, scrollState.maxValue)
        scrollState.scrollTo(desired)
    }
    val decorator = TextFieldDecorator { innerTextField ->
        JetpacsEditorDecoration(
            text = state.text.toString(),
            placeholder = placeholder,
            lineNumbers = lineNumbers,
            foldGutterItems = foldGutterItems,
            visibleLineItems = visibleLineItems,
            onToggleFold = onToggleFold,
            textLayoutState = textLayoutState,
            scrollState = scrollState,
            styleState = styleState,
            baseStyle = baseStyle,
            designSurfaceStyle = designComponentStyle(
                if (chromeless) {
                    DesignComponentStyleSlot.EditorChromeless
                } else {
                    DesignComponentStyleSlot.EditorSurface
                },
            ),
            callerStyle = style,
            innerTextField = innerTextField,
        )
    }
    BasicTextField(
        state = state,
        modifier = modifier
            .heightIn(min = editorMinHeight())
            .styleable(
                styleState,
                designComponentNonTextStyle(DesignComponentStyleSlot.EditorText),
                inputStyle,
            ),
        enabled = enabled,
        readOnly = readOnly,
        inputTransformation = inputTransformation,
        textStyle = resolvedDesignTextStyle(
            DesignComponentStyleSlot.EditorText,
            (if (useBodyTypography) JetpacsTheme.typography.body else JetpacsTheme.typography.code)
                .copy(color = JetpacsTheme.colors.content),
            styleState,
        ),
        keyboardOptions = keyboardOptions,
        onKeyboardAction = onKeyboardAction,
        lineLimits = lineLimits,
        onTextLayout = { result -> textLayoutState.result = result },
        interactionSource = source,
        cursorBrush = SolidColor(JetpacsTheme.colors.focus),
        outputTransformation = outputTransformation,
        decorator = decorator,
        scrollState = scrollState,
    )
}

/**
 * The editor's floor: 48dp, unless the design scope's `editor.text` style
 * authors a size — a chromeless form field shaped like a TextView sizes
 * itself, as `textFieldMinHeight` lets a text field do.
 */
@Composable
@ReadOnlyComposable
private fun editorMinHeight(): androidx.compose.ui.unit.Dp =
    if (LocalDesignScope.current?.componentStyle(DesignComponentStyleSlot.EditorText)
            ?.authoredSize()?.second == true
    ) 0.dp else 48.dp

@Composable
private fun JetpacsEditorDecoration(
    text: String,
    placeholder: String?,
    lineNumbers: Boolean,
    textLayoutState: EditorTextLayoutState?,
    scrollState: ScrollState,
    styleState: StyleState,
    baseStyle: Style,
    designSurfaceStyle: Style,
    callerStyle: Style,
    innerTextField: @Composable () -> Unit,
    foldGutterItems: List<EditorFoldGutterItem> = emptyList(),
    visibleLineItems: List<VisibleLineNumberItem>? = null,
    onToggleFold: ((String) -> Unit)? = null,
) {
    val lineStarts = remember(text) { logicalLineStarts(text) }
    val hasFoldGutter = foldGutterItems.isNotEmpty() && onToggleFold != null
    val gutterStyle = resolvedDesignTextStyle(
        DesignComponentStyleSlot.EditorGutter,
        JetpacsTheme.typography.code.copy(
            color = JetpacsTheme.colors.mutedContent,
        ),
        styleState,
    )
    val gutterDivider = JetpacsTheme.colors.outline.copy(alpha = 0.24f)
    val chevronExpandedColor = JetpacsTheme.colors.mutedContent.copy(alpha = 0.80f)
    val chevronFoldedColor = JetpacsTheme.colors.accent
    val measurer = rememberTextMeasurer()
    val maxLineNumber = visibleLineItems?.lastOrNull()?.canonicalLine ?: lineStarts.size
    val widest = remember(measurer, maxLineNumber, gutterStyle) {
        measurer.measure(
            AnnotatedString(maxLineNumber.coerceAtLeast(1).toString()),
            style = gutterStyle,
        )
    }
    val chevronZoneWidth = if (hasFoldGutter) 24.dp else 0.dp
    val numberZoneWidth = if (lineNumbers) {
        with(androidx.compose.ui.platform.LocalDensity.current) {
            widest.size.width.toDp()
        } + (if (hasFoldGutter) 12.dp else 20.dp)
    } else {
        0.dp
    }
    val gutterWidth = numberZoneWidth + chevronZoneWidth
    if (!lineNumbers && !hasFoldGutter) {
        Box(
            modifier = Modifier.styleable(
                styleState, baseStyle, designSurfaceStyle, callerStyle,
            ),
        ) {
            // SPEC 17.4 (#206) `hint`: drawn under the empty field, outside
            // its semantics, in the `editor.placeholder` slot's style.
            if (placeholder != null && text.isEmpty()) {
                Box(
                    modifier = Modifier
                        .clearAndSetSemantics { }
                        .styleable(
                            styleState,
                            designComponentNonTextStyle(
                                DesignComponentStyleSlot.EditorPlaceholder,
                            ),
                        ),
                ) {
                    BasicText(
                        placeholder,
                        style = resolvedDesignTextStyle(
                            DesignComponentStyleSlot.EditorPlaceholder,
                            JetpacsTheme.typography.code.copy(
                                color = JetpacsTheme.colors.mutedContent,
                            ),
                            styleState,
                        ),
                    )
                }
            }
            innerTextField()
        }
        return
    }
    Layout(
        modifier = Modifier
            .styleable(styleState, baseStyle, designSurfaceStyle, callerStyle)
            .drawWithContent {
                drawContent()
                val gutterWidthPx = gutterWidth.toPx()
                val chevronZonePx = chevronZoneWidth.toPx()
                val separator = if (layoutDirection == LayoutDirection.Ltr) {
                    gutterWidthPx - 1.dp.toPx()
                } else {
                    size.width - gutterWidthPx + 1.dp.toPx()
                }
                drawLine(
                    color = gutterDivider,
                    start = Offset(separator, 0f),
                    end = Offset(separator, size.height),
                    strokeWidth = 1.dp.toPx(),
                )
                val layoutResult = textLayoutState?.result?.invoke()
                if (lineNumbers) {
                    val items = visibleLineItems
                        ?: lineStarts.mapIndexed { idx, offset ->
                            VisibleLineNumberItem(idx + 1, offset)
                        }
                    items.forEachIndexed { index, item ->
                        val baseline = if (layoutResult == null) {
                            widest.firstBaseline + index * widest.size.height.toFloat()
                        } else {
                            val visualLine = layoutResult.getLineForOffset(
                                item.displayOffset.coerceIn(0, layoutResult.layoutInput.text.length),
                            )
                            layoutResult.getLineBaseline(visualLine)
                        } - scrollState.value
                        val top = baseline - widest.firstBaseline
                        if (top + widest.size.height < 0f || top > size.height) {
                            return@forEachIndexed
                        }
                        val number = measurer.measure(
                            AnnotatedString(item.canonicalLine.toString()),
                            style = gutterStyle,
                        )
                        val x = if (layoutDirection == LayoutDirection.Ltr) {
                            gutterWidthPx - chevronZonePx - 6.dp.toPx() - number.size.width
                        } else {
                            size.width - gutterWidthPx + chevronZonePx + 6.dp.toPx()
                        }
                        drawText(
                            number,
                            topLeft = Offset(x, baseline - number.firstBaseline),
                        )
                    }
                }
                if (hasFoldGutter && layoutResult != null) {
                    val triSize = 9.dp.toPx()
                    val half = triSize / 2f
                    val displayLen = layoutResult.layoutInput.text.length
                    val centerX = if (layoutDirection == LayoutDirection.Ltr) {
                        gutterWidthPx - chevronZonePx / 2f
                    } else {
                        size.width - gutterWidthPx + chevronZonePx / 2f
                    }
                    for (foldItem in foldGutterItems) {
                        val visualLine = layoutResult.getLineForOffset(
                            foldItem.displayOffset.coerceIn(0, displayLen),
                        )
                        val lineTop = layoutResult.getLineTop(visualLine) - scrollState.value
                        val lineBottom = layoutResult.getLineBottom(visualLine) - scrollState.value
                        if (lineBottom < 0f || lineTop > size.height) continue
                        val centerY = (lineTop + lineBottom) / 2f
                        val path = Path().apply {
                            if (foldItem.folded) {
                                if (layoutDirection == LayoutDirection.Rtl) {
                                    moveTo(centerX + half * 0.75f, centerY - half)
                                    lineTo(centerX + half * 0.75f, centerY + half)
                                    lineTo(centerX - half * 0.75f, centerY)
                                } else {
                                    moveTo(centerX - half * 0.75f, centerY - half)
                                    lineTo(centerX - half * 0.75f, centerY + half)
                                    lineTo(centerX + half * 0.75f, centerY)
                                }
                            } else {
                                moveTo(centerX - half, centerY - half * 0.65f)
                                lineTo(centerX + half, centerY - half * 0.65f)
                                lineTo(centerX, centerY + half * 0.75f)
                            }
                            close()
                        }
                        drawPath(
                            path = path,
                            color = if (foldItem.folded) chevronFoldedColor else chevronExpandedColor,
                        )
                    }
                }
            },
        content = {
            Box { innerTextField() }
            if (hasFoldGutter) {
                Box(
                    modifier = Modifier
                        .clearAndSetSemantics { }
                        .pointerInput(foldGutterItems, onToggleFold, scrollState) {
                            detectTapGestures { tapOffset ->
                                val layout = textLayoutState?.result?.invoke()
                                    ?: return@detectTapGestures
                                val displayLen = layout.layoutInput.text.length
                                val yInText = tapOffset.y + scrollState.value
                                val tolerancePx = 24.dp.toPx()
                                var bestKey: String? = null
                                var bestDist = Float.MAX_VALUE
                                for (item in foldGutterItems) {
                                    val line = layout.getLineForOffset(
                                        item.displayOffset.coerceIn(0, displayLen),
                                    )
                                    val top = layout.getLineTop(line)
                                    val bottom = layout.getLineBottom(line)
                                    val dist = when {
                                        yInText < top -> top - yInText
                                        yInText > bottom -> yInText - bottom
                                        else -> 0f
                                    }
                                    val centerDist = abs(yInText - (top + bottom) / 2f)
                                    if (dist <= tolerancePx && centerDist < bestDist) {
                                        bestDist = centerDist
                                        bestKey = item.key
                                    }
                                }
                                bestKey?.let { onToggleFold(it) }
                            }
                        },
                )
            }
        },
    ) { measurables, constraints ->
        val gutterWidthPx = gutterWidth.roundToPx()
        val textGapPx = 8.dp.roundToPx()
        val totalGutterPx = gutterWidthPx + textGapPx
        val maxInnerWidth = if (constraints.maxWidth == Constraints.Infinity) {
            Constraints.Infinity
        } else {
            (constraints.maxWidth - totalGutterPx).coerceAtLeast(0)
        }
        val inner = measurables.first().measure(
            constraints.copy(
                minWidth = (constraints.minWidth - totalGutterPx).coerceAtLeast(0),
                maxWidth = maxInnerWidth,
            ),
        )
        val width = constraints.constrainWidth(inner.width + totalGutterPx)
        val height = constraints.constrainHeight(inner.height)
        val gutterTapTarget = measurables.getOrNull(1)?.measure(
            Constraints.fixed(gutterWidthPx.coerceAtLeast(0), height.coerceAtLeast(0)),
        )
        layout(width, height) {
            if (layoutDirection == LayoutDirection.Ltr) {
                inner.place(totalGutterPx, 0)
                gutterTapTarget?.place(0, 0)
            } else {
                inner.place(0, 0)
                gutterTapTarget?.place(width - gutterWidthPx, 0)
            }
        }
    }
}

/** UTF-16 starts of logical lines, including an empty trailing line. */
internal fun logicalLineStarts(text: String): IntArray {
    val starts = ArrayList<Int>()
    starts += 0
    text.forEachIndexed { index, char ->
        if (char == '\n') starts += index + 1
    }
    return starts.toIntArray()
}

/** Stable read-only visual state used only by deterministic screenshot tests. */
@Composable
internal fun JetpacsEditorReadOnlyFixture(
    state: TextFieldState,
    lineNumbers: Boolean,
) {
    val styleState = remember {
        MutableStyleState(null).apply {
            isEnabled = true
            isEditorReadOnly = true
        }
    }
    JetpacsEditorDecoration(
        text = state.text.toString(),
        placeholder = null,
        lineNumbers = lineNumbers,
        textLayoutState = null,
        scrollState = rememberScrollState(),
        styleState = styleState,
        baseStyle = JetpacsTheme.styles.editor,
        designSurfaceStyle = Style,
        callerStyle = Style,
        innerTextField = {
            BasicText(
                state.text.toString(),
                style = JetpacsTheme.typography.code.copy(
                    color = JetpacsTheme.colors.content,
                ),
            )
        },
    )
}

/** Stable focused visual state used only by deterministic screenshot tests. */
@Composable
@InternalJetpacsRendererApi
fun JetpacsEditorFocusFixture(state: TextFieldState) {
    val styleState = remember {
        MutableStyleState(null).apply {
            isEnabled = true
            isFocused = true
            isEditorReadOnly = false
        }
    }
    JetpacsEditorDecoration(
        text = state.text.toString(),
        placeholder = null,
        lineNumbers = false,
        textLayoutState = null,
        scrollState = rememberScrollState(),
        styleState = styleState,
        baseStyle = JetpacsTheme.styles.editor,
        designSurfaceStyle = Style,
        callerStyle = Style,
        innerTextField = {
            BasicText(
                state.text.toString(),
                style = JetpacsTheme.typography.code.copy(
                    color = JetpacsTheme.colors.content,
                ),
            )
        },
    )
}

/** Measure-to-draw handoff; the getter is sampled only after field layout. */
private class EditorTextLayoutState {
    var result: () -> TextLayoutResult? = { null }
}
