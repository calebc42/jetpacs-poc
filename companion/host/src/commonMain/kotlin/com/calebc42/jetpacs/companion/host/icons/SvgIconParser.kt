// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion.host.icons

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.PathNode
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.unit.dp
import java.io.StringReader
import javax.xml.parsers.DocumentBuilderFactory
import kotlin.math.min
import org.w3c.dom.Element
import org.w3c.dom.Node
import org.xml.sax.InputSource

/**
 * Monochrome SVG -> Compose [ImageVector] parser for user-supplied icons.
 *
 * Handles both filled icon packs (Material Symbols, SimpleIcons, FontAwesome)
 * and stroked icon packs (Lucide, Tabler, Feather, Heroicons), including
 * non-zero `viewBox` origins (such as Material Symbols' `0 -960 960 960`),
 * nested `<g>` inheritance, inline `style="..."` overrides, basic SVG
 * `transform` lists (`translate`, `scale`, `rotate`), and primitive shapes
 * (`<path>`, `<circle>`, `<ellipse>`, `<rect>`, `<line>`, `<polyline>`,
 * `<polygon>`).
 *
 * Every visible fill and stroke is emitted as `SolidColor(Color.Black)` with
 * its effective SVG opacity so Compose's `Icon(..., tint = ...)` tints custom
 * icons to any Area color or theme role identically to built-in glyphs.
 */
object SvgIconParser {

    private const val DEFAULT_VIEWPORT = 24f
    private const val MAX_DEPTH = 32
    private const val MAX_PATHS = 512

    private val DOCTYPE_OR_ENTITY = Regex("<!\\s*(DOCTYPE|ENTITY)\\b", RegexOption.IGNORE_CASE)
    private val NUMBER_TOKEN = Regex("[-+]?(?:\\d+\\.?\\d*|\\.\\d+)(?:[eE][-+]?\\d+)?")
    private val TRANSFORM_FN = Regex("([a-zA-Z]+)\\s*\\(([^)]*)\\)")

    private val SKIPPED_TAGS = setOf(
        "defs", "clippath", "mask", "symbol", "pattern",
        "lineargradient", "radialgradient", "filter",
        "style", "script", "title", "desc", "metadata", "text", "image", "foreignobject",
    )

    private data class PaintState(
        val fill: String = "black",
        val stroke: String = "none",
        val strokeWidth: Float = 1f,
        val strokeCap: StrokeCap = StrokeCap.Butt,
        val strokeJoin: StrokeJoin = StrokeJoin.Miter,
        val strokeMiterLimit: Float = 4f,
        val fillType: PathFillType = PathFillType.NonZero,
        val opacity: Float = 1f,
        val fillOpacity: Float = 1f,
        val strokeOpacity: Float = 1f,
        val displayNone: Boolean = false,
    )

    private data class GroupTransform(
        val rotate: Float = 0f,
        val pivotX: Float = 0f,
        val pivotY: Float = 0f,
        val scaleX: Float = 1f,
        val scaleY: Float = 1f,
        val translationX: Float = 0f,
        val translationY: Float = 0f,
    )

    /** Parse UTF-8 SVG [bytes] into a 24dp monochrome [ImageVector] named [name]. */
    fun parse(bytes: ByteArray, name: String = "user_icon"): ImageVector {
        require(bytes.isNotEmpty()) { "the SVG file is empty" }
        val raw = bytes.toString(Charsets.UTF_8).removePrefix("\uFEFF").trim()
        require(raw.isNotEmpty()) { "the SVG file is empty" }
        require(!DOCTYPE_OR_ENTITY.containsMatchIn(raw)) {
            "SVG files with DOCTYPE or XML entity declarations are not supported"
        }

        val root = parseXmlRoot(raw)
        require(localTag(root) == "svg") { "the file is not an <svg> document" }

        val viewBoxNums = parseNumbers(root.getAttribute("viewBox"))
        val minX: Float
        val minY: Float
        val viewportWidth: Float
        val viewportHeight: Float
        if (viewBoxNums.size == 4 && viewBoxNums[2] > 0f && viewBoxNums[3] > 0f) {
            minX = viewBoxNums[0]
            minY = viewBoxNums[1]
            viewportWidth = viewBoxNums[2]
            viewportHeight = viewBoxNums[3]
        } else {
            minX = 0f
            minY = 0f
            viewportWidth = parsePositiveDimension(root.getAttribute("width")) ?: DEFAULT_VIEWPORT
            viewportHeight = parsePositiveDimension(root.getAttribute("height")) ?: DEFAULT_VIEWPORT
        }

        val builder = ImageVector.Builder(
            name = name,
            defaultWidth = 24.dp,
            defaultHeight = 24.dp,
            viewportWidth = viewportWidth,
            viewportHeight = viewportHeight,
        )

        var pathCount = 0
        val hasViewBoxOffset = minX != 0f || minY != 0f
        if (hasViewBoxOffset) {
            builder.addGroup(translationX = -minX, translationY = -minY)
        }

        fun walk(element: Element, inherited: PaintState, depth: Int, isRoot: Boolean) {
            if (depth > MAX_DEPTH || pathCount >= MAX_PATHS) return
            val tag = localTag(element)
            if (!isRoot && tag in SKIPPED_TAGS) return

            val state = resolvePaintState(element, inherited)
            if (state.displayNone) return

            val transforms = if (isRoot) emptyList() else parseTransforms(element.getAttribute("transform"))
            for (t in transforms) {
                builder.addGroup(
                    rotate = t.rotate,
                    pivotX = t.pivotX,
                    pivotY = t.pivotY,
                    scaleX = t.scaleX,
                    scaleY = t.scaleY,
                    translationX = t.translationX,
                    translationY = t.translationY,
                )
            }

            try {
                when (tag) {
                    "svg", "g", "a" -> {
                        val children = element.childNodes
                        for (i in 0 until children.length) {
                            val child = children.item(i)
                            if (child.nodeType == Node.ELEMENT_NODE) {
                                walk(child as Element, state, depth + 1, isRoot = false)
                            }
                        }
                    }
                    "path" -> {
                        val d = element.getAttribute("d").trim()
                        if (d.isNotEmpty()) {
                            val nodes = runCatching { addPathNodes(d) }.getOrDefault(emptyList())
                            if (emitShape(builder, nodes, state, allowsFill = true)) pathCount++
                        }
                    }
                    "circle" -> {
                        val cx = parseFloatAttr(element, "cx", 0f)
                        val cy = parseFloatAttr(element, "cy", 0f)
                        val r = parseFloatAttr(element, "r", 0f)
                        if (r > 0f && emitShape(builder, ellipseNodes(cx, cy, r, r), state, allowsFill = true)) {
                            pathCount++
                        }
                    }
                    "ellipse" -> {
                        val cx = parseFloatAttr(element, "cx", 0f)
                        val cy = parseFloatAttr(element, "cy", 0f)
                        val rx = parseFloatAttr(element, "rx", 0f)
                        val ry = parseFloatAttr(element, "ry", 0f)
                        if (rx > 0f && ry > 0f &&
                            emitShape(builder, ellipseNodes(cx, cy, rx, ry), state, allowsFill = true)
                        ) {
                            pathCount++
                        }
                    }
                    "rect" -> {
                        val x = parseFloatAttr(element, "x", 0f)
                        val y = parseFloatAttr(element, "y", 0f)
                        val w = parseFloatAttr(element, "width", 0f)
                        val h = parseFloatAttr(element, "height", 0f)
                        val rawRx = parseOptionalFloatAttr(element, "rx")
                        val rawRy = parseOptionalFloatAttr(element, "ry")
                        val rx = min((rawRx ?: rawRy ?: 0f).coerceAtLeast(0f), w / 2f)
                        val ry = min((rawRy ?: rawRx ?: 0f).coerceAtLeast(0f), h / 2f)
                        if (w > 0f && h > 0f &&
                            emitShape(builder, rectNodes(x, y, w, h, rx, ry), state, allowsFill = true)
                        ) {
                            pathCount++
                        }
                    }
                    "line" -> {
                        val x1 = parseFloatAttr(element, "x1", 0f)
                        val y1 = parseFloatAttr(element, "y1", 0f)
                        val x2 = parseFloatAttr(element, "x2", 0f)
                        val y2 = parseFloatAttr(element, "y2", 0f)
                        val nodes = listOf(PathNode.MoveTo(x1, y1), PathNode.LineTo(x2, y2))
                        if (emitShape(builder, nodes, state, allowsFill = false)) pathCount++
                    }
                    "polyline" -> {
                        val nodes = polyNodes(element.getAttribute("points"), close = false)
                        if (emitShape(builder, nodes, state, allowsFill = true)) pathCount++
                    }
                    "polygon" -> {
                        val nodes = polyNodes(element.getAttribute("points"), close = true)
                        if (emitShape(builder, nodes, state, allowsFill = true)) pathCount++
                    }
                }
            } finally {
                repeat(transforms.size) { builder.clearGroup() }
            }
        }

        walk(root, PaintState(), depth = 0, isRoot = true)
        if (hasViewBoxOffset) {
            builder.clearGroup()
        }

        require(pathCount > 0) { "the file has no drawable SVG vector paths" }
        return builder.build()
    }

    private fun emitShape(
        builder: ImageVector.Builder,
        nodes: List<PathNode>,
        state: PaintState,
        allowsFill: Boolean,
    ): Boolean {
        if (nodes.isEmpty()) return false
        val effectiveFillAlpha = (state.opacity * state.fillOpacity).coerceIn(0f, 1f)
        val effectiveStrokeAlpha = (state.opacity * state.strokeOpacity).coerceIn(0f, 1f)
        val hasFill = allowsFill && isPainted(state.fill) && effectiveFillAlpha > 0f
        val hasStroke = isPainted(state.stroke) && effectiveStrokeAlpha > 0f && state.strokeWidth > 0f
        if (!hasFill && !hasStroke) return false

        builder.addPath(
            pathData = nodes,
            pathFillType = state.fillType,
            fill = if (hasFill) SolidColor(Color.Black) else null,
            fillAlpha = effectiveFillAlpha,
            stroke = if (hasStroke) SolidColor(Color.Black) else null,
            strokeAlpha = effectiveStrokeAlpha,
            strokeLineWidth = if (hasStroke) state.strokeWidth else 0f,
            strokeLineCap = state.strokeCap,
            strokeLineJoin = state.strokeJoin,
            strokeLineMiter = state.strokeMiterLimit,
        )
        return true
    }

    private fun isPainted(paint: String): Boolean {
        val clean = paint.trim().lowercase()
        return clean.isNotEmpty() && clean != "none" && clean != "transparent"
    }

    private fun resolvePaintState(element: Element, inherited: PaintState): PaintState {
        val inlineStyles = parseStyleMap(element.getAttribute("style"))
        fun prop(key: String): String? =
            inlineStyles[key] ?: element.getAttribute(key).trim().takeIf { it.isNotEmpty() }

        val display = prop("display")?.lowercase()
        val visibility = prop("visibility")?.lowercase()
        val displayNone = inherited.displayNone || display == "none" || visibility == "hidden"

        val fill = prop("fill")?.takeIf { it.lowercase() != "inherit" } ?: inherited.fill
        val stroke = prop("stroke")?.takeIf { it.lowercase() != "inherit" } ?: inherited.stroke
        val strokeWidth = prop("stroke-width")?.let(::parsePositiveOrZeroFloat) ?: inherited.strokeWidth
        val strokeCap = when (prop("stroke-linecap")?.lowercase()) {
            "round" -> StrokeCap.Round
            "square" -> StrokeCap.Square
            "butt" -> StrokeCap.Butt
            else -> inherited.strokeCap
        }
        val strokeJoin = when (prop("stroke-linejoin")?.lowercase()) {
            "round" -> StrokeJoin.Round
            "bevel" -> StrokeJoin.Bevel
            "miter" -> StrokeJoin.Miter
            else -> inherited.strokeJoin
        }
        val miter = prop("stroke-miterlimit")?.let(::parsePositiveOrZeroFloat)?.coerceAtLeast(1f)
            ?: inherited.strokeMiterLimit
        val fillType = when (prop("fill-rule")?.lowercase()) {
            "evenodd" -> PathFillType.EvenOdd
            "nonzero" -> PathFillType.NonZero
            else -> inherited.fillType
        }
        val ownOpacity = prop("opacity")?.let(::parseUnitAlpha) ?: 1f
        val fillOpacity = prop("fill-opacity")?.let(::parseUnitAlpha) ?: inherited.fillOpacity
        val strokeOpacity = prop("stroke-opacity")?.let(::parseUnitAlpha) ?: inherited.strokeOpacity

        return PaintState(
            fill = fill,
            stroke = stroke,
            strokeWidth = strokeWidth,
            strokeCap = strokeCap,
            strokeJoin = strokeJoin,
            strokeMiterLimit = miter,
            fillType = fillType,
            opacity = (inherited.opacity * ownOpacity).coerceIn(0f, 1f),
            fillOpacity = fillOpacity,
            strokeOpacity = strokeOpacity,
            displayNone = displayNone,
        )
    }

    private fun parseStyleMap(style: String): Map<String, String> {
        if (style.isBlank()) return emptyMap()
        val out = LinkedHashMap<String, String>()
        for (part in style.split(';')) {
            val colon = part.indexOf(':')
            if (colon <= 0) continue
            val key = part.substring(0, colon).trim().lowercase()
            val value = part.substring(colon + 1).trim()
            if (key.isNotEmpty() && value.isNotEmpty()) out[key] = value
        }
        return out
    }

    private fun parseTransforms(raw: String): List<GroupTransform> {
        if (raw.isBlank()) return emptyList()
        val result = ArrayList<GroupTransform>()
        for (match in TRANSFORM_FN.findAll(raw)) {
            val fn = match.groupValues[1].lowercase()
            val args = parseNumbers(match.groupValues[2])
            when (fn) {
                "translate" -> if (args.isNotEmpty()) {
                    result += GroupTransform(
                        translationX = args[0],
                        translationY = args.getOrElse(1) { 0f },
                    )
                }
                "scale" -> if (args.isNotEmpty()) {
                    val sx = args[0]
                    result += GroupTransform(
                        scaleX = sx,
                        scaleY = args.getOrElse(1) { sx },
                    )
                }
                "rotate" -> if (args.isNotEmpty()) {
                    result += GroupTransform(
                        rotate = args[0],
                        pivotX = args.getOrElse(1) { 0f },
                        pivotY = args.getOrElse(2) { 0f },
                    )
                }
            }
        }
        return result
    }

    private fun ellipseNodes(cx: Float, cy: Float, rx: Float, ry: Float): List<PathNode> = listOf(
        PathNode.MoveTo(cx - rx, cy),
        PathNode.ArcTo(rx, ry, 0f, isMoreThanHalf = true, isPositiveArc = true, cx + rx, cy),
        PathNode.ArcTo(rx, ry, 0f, isMoreThanHalf = true, isPositiveArc = true, cx - rx, cy),
        PathNode.Close,
    )

    private fun rectNodes(
        x: Float,
        y: Float,
        w: Float,
        h: Float,
        rx: Float,
        ry: Float,
    ): List<PathNode> {
        if (rx <= 0f || ry <= 0f) {
            return listOf(
                PathNode.MoveTo(x, y),
                PathNode.LineTo(x + w, y),
                PathNode.LineTo(x + w, y + h),
                PathNode.LineTo(x, y + h),
                PathNode.Close,
            )
        }
        return listOf(
            PathNode.MoveTo(x + rx, y),
            PathNode.LineTo(x + w - rx, y),
            PathNode.ArcTo(rx, ry, 0f, isMoreThanHalf = false, isPositiveArc = true, x + w, y + ry),
            PathNode.LineTo(x + w, y + h - ry),
            PathNode.ArcTo(rx, ry, 0f, isMoreThanHalf = false, isPositiveArc = true, x + w - rx, y + h),
            PathNode.LineTo(x + rx, y + h),
            PathNode.ArcTo(rx, ry, 0f, isMoreThanHalf = false, isPositiveArc = true, x, y + h - ry),
            PathNode.LineTo(x, y + ry),
            PathNode.ArcTo(rx, ry, 0f, isMoreThanHalf = false, isPositiveArc = true, x + rx, y),
            PathNode.Close,
        )
    }

    private fun polyNodes(pointsAttr: String, close: Boolean): List<PathNode> {
        val coords = parseNumbers(pointsAttr)
        if (coords.size < 4) return emptyList()
        val pairCount = coords.size / 2
        val out = ArrayList<PathNode>(pairCount + if (close) 1 else 0)
        out += PathNode.MoveTo(coords[0], coords[1])
        for (i in 1 until pairCount) {
            out += PathNode.LineTo(coords[i * 2], coords[i * 2 + 1])
        }
        if (close) out += PathNode.Close
        return out
    }

    private fun parseXmlRoot(xml: String): Element {
        val factory = DocumentBuilderFactory.newInstance().apply {
            isNamespaceAware = false
            isValidating = false
            isExpandEntityReferences = false
            runCatching { isXIncludeAware = false }
            runCatching { setFeature("http://apache.org/xml/features/disallow-doctype-decl", true) }
            runCatching { setFeature("http://xml.org/sax/features/external-general-entities", false) }
            runCatching { setFeature("http://xml.org/sax/features/external-parameter-entities", false) }
            runCatching { setFeature("http://apache.org/xml/features/nonvalidating/load-external-dtd", false) }
        }
        val doc = runCatching {
            val builder = factory.newDocumentBuilder()
            builder.setEntityResolver { _, _ -> InputSource(StringReader("")) }
            builder.parse(InputSource(StringReader(xml)))
        }.getOrElse { err ->
            throw IllegalArgumentException("the file is not valid SVG XML (${err.message ?: "parse error"})", err)
        }
        return doc.documentElement ?: throw IllegalArgumentException("the SVG file has no root element")
    }

    private fun localTag(element: Element): String =
        element.tagName.substringAfterLast(':').lowercase()

    private fun parseNumbers(raw: String): List<Float> {
        if (raw.isBlank()) return emptyList()
        return NUMBER_TOKEN.findAll(raw).mapNotNull { it.value.toFloatOrNull() }.toList()
    }

    private fun parsePositiveDimension(raw: String): Float? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() || trimmed.endsWith("%")) return null
        return NUMBER_TOKEN.find(trimmed)?.value?.toFloatOrNull()?.takeIf { it > 0f }
    }

    private fun parsePositiveOrZeroFloat(raw: String): Float? =
        NUMBER_TOKEN.find(raw.trim())?.value?.toFloatOrNull()?.takeIf { it >= 0f }

    private fun parseUnitAlpha(raw: String): Float? {
        val trimmed = raw.trim()
        val num = NUMBER_TOKEN.find(trimmed)?.value?.toFloatOrNull() ?: return null
        return (if (trimmed.endsWith("%")) num / 100f else num).coerceIn(0f, 1f)
    }

    private fun parseFloatAttr(element: Element, attr: String, default: Float): Float =
        parseOptionalFloatAttr(element, attr) ?: default

    private fun parseOptionalFloatAttr(element: Element, attr: String): Float? {
        val raw = element.getAttribute(attr).trim()
        if (raw.isEmpty()) return null
        return NUMBER_TOKEN.find(raw)?.value?.toFloatOrNull()
    }
}
