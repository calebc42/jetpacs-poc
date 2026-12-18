// SPDX-License-Identifier: GPL-3.0-or-later
@file:OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)

package com.calebc42.jetpacs.renderer.jetpacs

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.style.MutableStyleState
import androidx.compose.foundation.style.styleable
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.text.input.OutputTransformation
import androidx.compose.foundation.text.input.TextFieldBuffer
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import com.calebc42.ebp.renderer.compose.ComposeCanonicalNodeOverride
import com.calebc42.ebp.renderer.compose.ComposeNodeRenderContext
import com.calebc42.ebp.renderer.compose.OrgEditorFoldController
import com.calebc42.ebp.renderer.compose.OrgFoldProjection
import com.calebc42.ebp.renderer.compose.RichBlock
import com.calebc42.ebp.renderer.compose.RichProjection
import com.calebc42.ebp.renderer.compose.RichRole
import com.calebc42.ebp.renderer.compose.RichSpan
import com.calebc42.ebp.renderer.compose.applyProjectedStylesAndFolds
import com.calebc42.ebp.renderer.compose.isRichSyntax
import com.calebc42.ebp.renderer.compose.projectRich
import com.calebc42.ebp.renderer.compose.rememberEditorBinding
import com.calebc42.ebp.renderer.compose.rememberOrgEditorFoldController
import com.calebc42.ebp.renderer.compose.scanOrgFoldRegions
import com.calebc42.ebp.renderer.model.ActionHandoff
import com.calebc42.ebp.renderer.model.EditorSyncPhase
import com.calebc42.ebp.renderer.model.currentDiagnostics
import com.calebc42.ebp.renderer.model.currentEldoc
import com.calebc42.ebp.renderer.model.diagnosticAt
import com.calebc42.ebp.wire.ToolbarEdit
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** Jetpacs-scoped presentation override for canonical local and synchronized editors. */
object JetpacsEditorRenderer : ComposeCanonicalNodeOverride {
    override val id: String = "jetpacs.components.editor.compose"
    override val designScope: String = JETPACS_COMPONENTS_EXTENSION
    override val nodeTypes: Set<String> = setOf("editor")

    @Composable
    override fun render(
        node: JsonObject,
        context: ComposeNodeRenderContext,
        modifier: Modifier,
    ) {
        val binding = rememberEditorBinding(node, context)
        val presentation = binding.presentation
        val document = presentation.document
        val editorKey = document?.let { it to presentation.id }
        val annotationMap by context.editorHost.editorAnnotations.collectAsState()
        val annotations = editorKey?.let(annotationMap::get)
        val mirrors by context.editorHost.editorMirrors.collectAsState()
        val mirror = editorKey?.let(mirrors::get)
        val offers by context.editorHost.completionOffers.collectAsState()
        val offerViews by context.editorHost.completionOfferViews.collectAsState()
        val candidateDocuments by context.editorHost.candidateDocuments.collectAsState()
        val offer = editorKey?.takeIf {
            presentation.complete && binding.actionsEnabled
        }?.let(offers::get)
        val offerView = editorKey?.let(offerViews::get)
        val candidateDocument = editorKey?.let(candidateDocuments::get)
        val syntaxColors = JetpacsTheme.syntax
        val componentColors = JetpacsTheme.colors
        val diagnosticColors = remember(componentColors, syntaxColors) {
            JetpacsDiagnosticColors(
                error = componentColors.error,
                warning = syntaxColors.number,
                info = componentColors.accent,
                hint = componentColors.mutedContent,
            )
        }
        val designScope = LocalDesignScope.current
        val themeRoles = JetpacsTheme.roles
        val syntaxOverrides = remember(designScope, themeRoles) {
            JetpacsSyntaxOverrides.from(designScope, themeRoles)
        }
        val language = presentation.syntax.orEmpty()
        val annotationTransformation = remember(
            document,
            language,
            syntaxColors,
            diagnosticColors,
            syntaxOverrides,
            annotations?.epoch,
        ) {
            if (document != null) {
                JetpacsAnnotationOutputTransformation(
                    annotations?.fontify,
                    annotations?.diagnostics,
                    language,
                    syntaxColors,
                    diagnosticColors,
                    syntaxOverrides,
                )
            } else {
                presentation.syntax?.let { JetpacsSyntaxOutputTransformation(it, syntaxColors) }
            }
        }
        // The field keeps ONE transformation for its whole life: a new
        // instance per annotation epoch restarted the keyboard after every
        // keystroke. The projection itself still changes through state.
        val latestTransformation = rememberUpdatedState(annotationTransformation)
        val richMode by context.editorHost.editorRichMode.collectAsState()
        val richCapable = isRichSyntax(language)
        val rich = richCapable && richMode
        val richStyle = rememberJetpacsRichEditorStyle()
        val latestRich = rememberUpdatedState(
            if (rich) JetpacsRichFieldStyle(language, richStyle) else null,
        )
        val orgFoldCapable = language.equals("org", ignoreCase = true) && !presentation.singleLine
        val foldController = rememberOrgEditorFoldController(
            enabled = orgFoldCapable,
            editorController = binding.controller,
        )
        val ellipsisStyle = remember(componentColors) {
            SpanStyle(
                color = componentColors.accent,
                background = componentColors.surface.copy(alpha = 0.72f),
                fontWeight = FontWeight.SemiBold,
            )
        }
        val latestFoldController = rememberUpdatedState(foldController)
        val latestEllipsisStyle = rememberUpdatedState(ellipsisStyle)
        val latestController = rememberUpdatedState(binding.controller)
        val outputTransformation = remember(document) {
            JetpacsRichOutputTransformation(
                base = { latestTransformation.value },
                rich = { latestRich.value },
                foldController = { latestFoldController.value },
                ellipsisStyle = { latestEllipsisStyle.value },
                selection = { latestController.value.state.selection },
            )
        }
        val value = binding.controller.snapshot()
        val orgRegions = remember(orgFoldCapable, value.text) {
            if (orgFoldCapable) scanOrgFoldRegions(value.text) else emptyList()
        }
        val foldProjection = if (foldController != null) {
            foldController.projectionFor(
                value.text,
                orgRegions,
                TextRange(value.selectionStartUtf16, value.selectionEndUtf16),
            )
        } else {
            OrgFoldProjection.Empty
        }
        val collapsedSelection = value.selectionStartUtf16 == value.selectionEndUtf16
        val caretDiagnostic = if (collapsedSelection) {
            diagnosticAt(
                annotations?.diagnostics,
                value.text,
                value.selectionEndUtf16,
            )
        } else {
            null
        }
        val applicableDiagnostics = currentDiagnostics(annotations?.diagnostics, value.text)
        val accessibleError = applicableDiagnostics
            ?.firstOrNull { it.severity == "error" }
            ?.message

        val currentEdit = ToolbarEdit(
            value.text,
            value.selectionStartUtf16,
            value.selectionEndUtf16,
        )
        val rawTopItems = presentation.toolbar
            ?.let { filterEditorToolbarItems(it, "top", currentEdit) }
            .orEmpty()
        val hoistedSaveAction = if (presentation.onSave == null) {
            rawTopItems.firstOrNull { item ->
                (item["icon"] as? JsonPrimitive)?.content == "save" &&
                    (item["label"] as? JsonPrimitive)?.content == "Save" &&
                    item["on_tap"] is JsonObject
            }
        } else {
            null
        }
        val topItems = if (hoistedSaveAction != null) {
            rawTopItems.filterNot { it === hoistedSaveAction }
        } else {
            rawTopItems
        }
        val bottomItems = presentation.toolbar
            ?.let { filterEditorToolbarItems(it, "bottom", currentEdit) }
            .orEmpty()
        val imeVisible = WindowInsets.ime.getBottom(LocalDensity.current) > 0
        var keyboardBarPinned by remember { mutableStateOf(false) }
        val showKeyboardToggle = !imeVisible && bottomItems.isNotEmpty()
        val showBottomBar = bottomItems.isNotEmpty() && (imeVisible || keyboardBarPinned)
        val hasAuthoredToolbar = presentation.toolbar != null
        val showUndoRedo = hasAuthoredToolbar && !presentation.readOnly && !presentation.singleLine
        val showToolbarSave = hasAuthoredToolbar && (presentation.onSave != null || hoistedSaveAction != null)
        val showFoldAction = foldController != null && orgRegions.isNotEmpty()
        val showRichToggle = richCapable && !presentation.singleLine
        val showTrailing = showKeyboardToggle || showToolbarSave || showFoldAction || showRichToggle
        val showTopBar = topItems.isNotEmpty() || showUndoRedo || showTrailing
        val barDividerColor = componentColors.outline.copy(alpha = 0.22f)

        val dispatchCommand: (String) -> Unit = { command ->
            if (document != null && binding.prepareAction()) {
                val occurrence = binding.controller.snapshot()
                context.editorHost.dispatchEditorCommand(
                    surface = context.surface,
                    document = document,
                    editorId = presentation.id,
                    command = command,
                    cursorUtf16 = occurrence.selectionEndUtf16,
                    selectionStartUtf16 = occurrence.selectionStartUtf16,
                    selectionEndUtf16 = occurrence.selectionEndUtf16,
                )
            }
        }

        val authoredValue = com.calebc42.ebp.renderer.model.vocabulary.NodeProperties(
            node,
            com.calebc42.ebp.renderer.model.vocabulary.generated.EditorMembers,
        )[com.calebc42.ebp.renderer.model.vocabulary.generated.EditorMembers.Value].orEmpty()
        val serverDirty = ((hoistedSaveAction?.get("on_tap") as? JsonObject)
            ?.get("args") as? JsonObject)
            ?.let { args -> (args["dirty"] as? JsonPrimitive)?.let { !it.isString && it.content == "true" } } == true
        var cleanBaselineText by remember(presentation.id, document) {
            mutableStateOf(if (serverDirty) null else authoredValue)
        }
        var lastObservedAuthored by remember(presentation.id, document) { mutableStateOf(authoredValue) }
        var lastObservedServerDirty by remember(presentation.id, document) { mutableStateOf(serverDirty) }
        if (authoredValue != lastObservedAuthored || serverDirty != lastObservedServerDirty) {
            lastObservedAuthored = authoredValue
            lastObservedServerDirty = serverDirty
            cleanBaselineText = if (serverDirty) null else authoredValue
        }
        val isDirty = !presentation.readOnly && (cleanBaselineText == null || value.text != cleanBaselineText)

        // The incoming modifier carries the parent's layout parent data (a
        // row or column weight); it belongs on this root, as with Material.
        BoxWithConstraints(modifier = modifier.fillMaxWidth()) {
            val boundedHeight = constraints.hasBoundedHeight && !presentation.singleLine
            val fillHeight = boundedHeight && (constraints.minHeight > 0 || bottomItems.isNotEmpty())
            val columnModifier = if (fillHeight) Modifier.fillMaxSize() else Modifier.fillMaxWidth()
            Column(
                modifier = columnModifier,
                verticalArrangement = Arrangement.spacedBy(0.dp),
            ) {
                if (showTopBar) {
                    JetpacsEditorToolbar(
                        items = topItems,
                        controller = binding.controller,
                        dispatch = { context.action(it) },
                        onCommand = dispatchCommand,
                        enabled = binding.actionsEnabled,
                        bar = "top",
                        leading = if (!showUndoRedo) null else {
                            {
                                Row(
                                    horizontalArrangement = Arrangement.spacedBy(2.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    JetpacsEditorIconAction(
                                        icon = "undo",
                                        label = "Undo",
                                        enabled = binding.actionsEnabled && binding.controller.canUndo,
                                        onClick = { binding.controller.undo() },
                                    )
                                    JetpacsEditorIconAction(
                                        icon = "redo",
                                        label = "Redo",
                                        enabled = binding.actionsEnabled && binding.controller.canRedo,
                                        onClick = { binding.controller.redo() },
                                    )
                                }
                            }
                        },
                        trailing = if (!showTrailing) null else {
                            {
                                Row(
                                    horizontalArrangement = Arrangement.spacedBy(2.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    if (showKeyboardToggle) {
                                        JetpacsEditorIconAction(
                                            icon = if (keyboardBarPinned) "keyboard_hide" else "keyboard",
                                            label = if (keyboardBarPinned) "Hide formatting bar" else "Show formatting bar",
                                            active = keyboardBarPinned,
                                            enabled = presentation.enabled,
                                            onClick = { keyboardBarPinned = !keyboardBarPinned },
                                        )
                                    }
                                    if (foldController != null && orgRegions.isNotEmpty()) {
                                        JetpacsEditorFoldAction(
                                            enabled = presentation.enabled,
                                            onToggleAtCursor = { foldController.toggleAtCursor(orgRegions) },
                                            onToggleDrawers = { foldController.toggleAllDrawers(orgRegions) },
                                            onFoldAllHeadings = { foldController.foldAllHeadings(orgRegions) },
                                            onUnfoldAll = { foldController.unfoldAll(orgRegions) },
                                        )
                                    }
                                    if (showRichToggle) {
                                        JetpacsEditorIconAction(
                                            icon = if (rich) "code" else "visibility",
                                            label = if (rich) "Show source" else "Show rich text",
                                            active = rich,
                                            enabled = presentation.enabled,
                                            onClick = { context.editorHost.setEditorRichMode(!richMode) },
                                        )
                                    }
                                    if (showToolbarSave) {
                                        JetpacsEditorIconAction(
                                            icon = "save",
                                            label = "Save",
                                            enabled = binding.actionsEnabled,
                                            showLabel = true,
                                            accented = isDirty,
                                            onClick = {
                                                if (binding.prepareAction()) {
                                                    val tap = hoistedSaveAction?.get("on_tap") as? JsonObject
                                                    if (tap != null) {
                                                        context.action(tap)
                                                    } else if (binding.save() == ActionHandoff.HandedOff) {
                                                        cleanBaselineText = binding.controller.snapshot().text
                                                    }
                                                }
                                            },
                                        )
                                    }
                                }
                            }
                        },
                    )
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(1.dp)
                            .background(barDividerColor),
                    )
                }
                val editorWeightModifier = if (boundedHeight) {
                    Modifier.weight(1f, fill = fillHeight)
                } else {
                    Modifier
                }
                JetpacsEditor(
                    state = binding.controller.state,
                    modifier = binding.fieldModifier(
                        editorWeightModifier.fillMaxWidth(),
                        errorMessage = accessibleError,
                    ),
                    enabled = presentation.enabled,
                    readOnly = binding.effectiveReadOnly,
                    lineNumbers = presentation.lineNumbers,
                    chromeless = presentation.chromeless,
                    useBodyTypography = rich,
                    placeholder = presentation.hint,
                    inputTransformation = binding.controller.inputTransformation,
                    outputTransformation = outputTransformation,
                    keyboardOptions = presentation.keyboardOptions,
                    onKeyboardAction = { binding.enter() },
                    lineLimits = presentation.lineLimits,
                    foldGutterItems = foldProjection.gutterItems,
                    visibleLineItems = foldProjection.visibleLines.takeIf { foldController != null },
                    onToggleFold = foldController?.let { fc -> { key -> fc.toggleFold(key, orgRegions) } },
                    scrollToSelectionTrigger = binding.controller.remoteJumpGeneration,
                    selectionDisplayOffset = foldProjection.mapStartOffset(value.selectionStartUtf16)
                        .takeIf { foldController != null },
                )
                if (document != null && collapsedSelection) {
                    JetpacsEditorToolingStatus(
                        diagnostic = caretDiagnostic,
                        eldoc = currentEldoc(annotations?.eldoc, mirror, value.text),
                        diagnosticColors = diagnosticColors,
                    )
                }
                binding.syncPhase?.let { phase ->
                    JetpacsEditorSyncStatus(phase)
                }
                if (offer != null && offerView != null) {
                    JetpacsEditorCompletion(
                        offer = offer,
                        view = offerView,
                        document = candidateDocument,
                        narrowing = context.editorHost.completionNarrowing,
                        onSelect = { candidate ->
                            context.editorHost.selectEditorCompletion(
                                document,
                                presentation.id,
                                candidate.label,
                                candidate.insert,
                            )
                        },
                        onRequestDocument = { wireIndex, offerEpoch ->
                            context.editorHost.requestCandidateDocument(
                                document,
                                presentation.id,
                                wireIndex,
                                offerEpoch,
                            )
                        },
                    )
                }
                if (showBottomBar) {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(1.dp)
                            .background(barDividerColor),
                    )
                    JetpacsEditorToolbar(
                        items = bottomItems,
                        controller = binding.controller,
                        dispatch = { context.action(it) },
                        onCommand = dispatchCommand,
                        enabled = binding.actionsEnabled,
                        bar = "bottom",
                    )
                }
                if (!hasAuthoredToolbar && presentation.onSave != null) {
                    JetpacsAction(
                        label = "Save",
                        onClick = { binding.save() },
                        enabled = binding.actionsEnabled,
                    )
                }
            }
        }
    }
}

@Immutable
private data class JetpacsRichEditorStyle(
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

@Composable
private fun rememberJetpacsRichEditorStyle(): JetpacsRichEditorStyle {
    val typography = JetpacsTheme.typography
    val colors = JetpacsTheme.colors
    val syntax = JetpacsTheme.syntax
    val mono = typography.code.fontFamily
    return remember(typography, colors, syntax, mono) {
        val body = typography.body.fontSize
        val large = typography.title.fontSize
        val heading = { size: Float -> SpanStyle(fontSize = size.sp, fontWeight = FontWeight.SemiBold) }
        JetpacsRichEditorStyle(
            headings = listOf(
                heading(typography.headline.fontSize.value),
                heading(large.value),
                heading((large.value + body.value) / 2f),
                heading(body.value),
            ),
            bold = SpanStyle(fontWeight = FontWeight.Bold),
            italic = SpanStyle(fontStyle = FontStyle.Italic),
            underline = SpanStyle(textDecoration = TextDecoration.Underline),
            strike = SpanStyle(textDecoration = TextDecoration.LineThrough),
            code = SpanStyle(fontFamily = mono, background = colors.surface.copy(alpha = 0.7f)),
            link = SpanStyle(color = syntax.link, textDecoration = TextDecoration.Underline),
            quote = SpanStyle(fontStyle = FontStyle.Italic, color = colors.mutedContent),
            listMarker = SpanStyle(color = colors.accent, fontWeight = FontWeight.Bold),
            todo = SpanStyle(color = syntax.todo, fontWeight = FontWeight.Bold),
            done = SpanStyle(color = syntax.done, fontWeight = FontWeight.Bold),
            tag = SpanStyle(color = syntax.tag, fontSize = typography.caption.fontSize),
            table = SpanStyle(fontFamily = mono),
            meta = SpanStyle(color = colors.mutedContent, fontSize = typography.caption.fontSize),
            hiddenMarkup = SpanStyle(fontSize = 0.01.em, color = Color.Transparent),
            revealedMarkup = SpanStyle(color = colors.mutedContent),
        )
    }
}

@Immutable
private data class JetpacsRichFieldStyle(val language: String, val style: JetpacsRichEditorStyle)

private class JetpacsRichOutputTransformation(
    private val base: () -> OutputTransformation?,
    private val rich: () -> JetpacsRichFieldStyle?,
    private val foldController: () -> OrgEditorFoldController?,
    private val ellipsisStyle: () -> SpanStyle,
    private val selection: () -> TextRange,
) : OutputTransformation {
    private var cachedKey: Pair<String, String>? = null
    private var cachedProjection = RichProjection.Empty
    private var cachedFoldSource: String? = null
    private var cachedFoldRegions = emptyList<com.calebc42.ebp.renderer.compose.OrgFoldRegion>()

    override fun TextFieldBuffer.transformOutput() {
        val source = asCharSequence().toString()
        val sel = selection()
        val fc = foldController()
        val foldProjection = if (fc != null) {
            fc.projectionFor(source, foldRegionsFor(source), sel)
        } else {
            OrgFoldProjection.Empty
        }
        val baseTx = base()
        val field = rich()
        applyProjectedStylesAndFolds(foldProjection, ellipsisStyle()) { emit ->
            when (baseTx) {
                is JetpacsAnnotationOutputTransformation -> baseTx.emitStyles(source, emit)
                is JetpacsSyntaxOutputTransformation -> baseTx.emitStyles(source, emit)
            }
            if (field != null) {
                val projection = projectionFor(field.language, source)
                val active = projection.activeBlocks(sel.min, sel.max)
                for (span in projection.spans) {
                    val revealed = active.containsRichSpan(span)
                    emit(span.start, span.end, field.style.styleFor(span, revealed))
                }
            }
        }
    }

    private fun foldRegionsFor(source: String): List<com.calebc42.ebp.renderer.compose.OrgFoldRegion> {
        if (source != cachedFoldSource) {
            cachedFoldRegions = scanOrgFoldRegions(source)
            cachedFoldSource = source
        }
        return cachedFoldRegions
    }

    private fun projectionFor(language: String, source: String): RichProjection {
        val key = language to source
        if (key != cachedKey) {
            cachedProjection = projectRich(language, source)
            cachedKey = key
        }
        return cachedProjection
    }
}

private fun List<RichBlock>.containsRichSpan(span: RichSpan): Boolean =
    any { span.start >= it.start && span.end <= it.end }

/** Visible lifecycle copy for every synchronized state except settled READY. */
internal fun editorSyncStatusText(phase: EditorSyncPhase): String? = when (phase) {
    EditorSyncPhase.OPENING -> "Opening synchronized editor…"
    EditorSyncPhase.READY -> null
    EditorSyncPhase.COMPOSING -> "Composing text…"
    EditorSyncPhase.AWAITING_RECONCILIATION -> "Reconciling with Emacs…"
    EditorSyncPhase.STALE -> "Editor changed remotely; restoring synchronized text…"
    EditorSyncPhase.OFFLINE_READ_ONLY ->
        "Emacs is offline — synchronized editor is read-only"
    EditorSyncPhase.CLOSED -> "Synchronized editor closed"
}

@Composable
@InternalJetpacsRendererApi
fun JetpacsEditorSyncStatus(phase: EditorSyncPhase) {
    val text = editorSyncStatusText(phase) ?: return
    val styleState = remember { MutableStyleState(null) }
    Box(
        modifier = Modifier
            .styleable(
                styleState,
                JetpacsTheme.styles.editorSyncStatus,
                designComponentNonTextStyle(
                    DesignComponentStyleSlot.EditorSyncStatus,
                ),
            )
            .semantics { liveRegion = LiveRegionMode.Polite },
    ) {
        BasicText(
            text = text,
            style = resolvedDesignTextStyle(
                DesignComponentStyleSlot.EditorSyncStatus,
                JetpacsTheme.typography.fieldSupporting.copy(
                    color = JetpacsTheme.colors.mutedContent,
                ),
                styleState,
            ),
        )
    }
}
