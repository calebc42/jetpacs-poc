// SPDX-License-Identifier: GPL-3.0-or-later
// GENERATED from renderer-extensions/jetpacs-material3.json (format
// 2) by tools/gen-renderer-extension-vocabulary.py.
// DO NOT EDIT: JetpacsMaterial3VocabularyTest pins this projection.
package com.calebc42.jetpacs.material3

import com.calebc42.ebp.wire.NodeRow
import com.calebc42.ebp.wire.ExtensionNodeSchema
import com.calebc42.ebp.wire.ExtensionValueSchema

const val JETPACS_MATERIAL3_EXTENSION = "jetpacs.material3"

val JETPACS_MATERIAL3_NODE_SCHEMA: Map<String, NodeRow> = mapOf(
    "material3.assist_chip" to NodeRow(setOf("label"), setOf("on_tap", "icon", "enabled", "variant")),
    "material3.split_button" to NodeRow(setOf("on_tap"), setOf("label", "icon", "variant", "size", "trailing_icon", "trailing_label", "trailing_description", "checked", "on_change", "on_trailing_tap", "items", "enabled")),
    "material3.app_bar_row" to NodeRow(setOf("items"), setOf("overflow_icon", "max_items")),
    "material3.app_bar_column" to NodeRow(setOf("items"), setOf("overflow_icon", "max_items")),
    "material3.fab_menu" to NodeRow(setOf("items"), setOf("icon", "close_icon")),
    "material3.fab" to NodeRow(setOf("icon", "on_tap"), setOf("label", "collapse_on_scroll", "size", "color", "content_description", "menu", "menu_icon")),
    "material3.chronometer" to NodeRow(setOf("base_ms"), setOf("count_down", "duration_ms", "paused_ms", "ring", "label", "style", "color", "content_description")),
    "material3.stepper" to NodeRow(setOf("id", "value"), setOf("min", "max", "step", "label", "unit", "supporting_text", "is_error", "on_change", "enabled")),
    "material3.rating_bar" to NodeRow(setOf("id", "value"), setOf("max", "allow_half", "allow_zero", "icon", "label", "supporting_text", "is_error", "on_change", "enabled")),
    "material3.chip_input" to NodeRow(setOf("id", "values"), setOf("options", "allow_add", "single_select", "label", "hint", "supporting_text", "is_error", "on_change", "enabled")),
    "material3.color_swatches" to NodeRow(setOf("id", "value", "swatches"), setOf("allow_clear", "label", "supporting_text", "is_error", "on_change", "enabled")),
)

val JETPACS_MATERIAL3_TARGET_NODE_TYPES: Map<String, Set<String>> = mapOf(
    "app" to setOf("material3.assist_chip", "material3.split_button", "material3.app_bar_row", "material3.app_bar_column", "material3.fab_menu", "material3.fab", "material3.chronometer", "material3.stepper", "material3.rating_bar", "material3.chip_input", "material3.color_swatches"),
    "dialog" to setOf("material3.assist_chip", "material3.split_button", "material3.chronometer", "material3.stepper", "material3.rating_bar", "material3.chip_input", "material3.color_swatches"),
    "notification" to setOf(),
)

val JETPACS_MATERIAL3_STATEFUL_WHEN_PRESENT: Map<String, String> = mapOf(
    "material3.split_button" to "checked",
    "material3.stepper" to "value",
    "material3.rating_bar" to "value",
    "material3.chip_input" to "values",
    "material3.color_swatches" to "value",
)

val JETPACS_MATERIAL3_AT_LEAST_ONE_NON_EMPTY: Map<String, Set<String>> = mapOf(
    "material3.split_button" to setOf("label", "icon"),
)

val JETPACS_MATERIAL3_TYPED_NODE_SCHEMA: Map<String, ExtensionNodeSchema> = mapOf(
    "material3.assist_chip" to ExtensionNodeSchema(mapOf("label" to ExtensionValueSchema.StringValue(0, 4096)), mapOf("enabled" to ExtensionValueSchema.BooleanValue, "icon" to ExtensionValueSchema.StringValue(1, 128), "on_tap" to ExtensionValueSchema.ActionDescriptorValue, "variant" to ExtensionValueSchema.EnumValue(setOf("elevated", "elevated_suggestion", "flat", "suggestion")))),
    "material3.split_button" to ExtensionNodeSchema(mapOf("on_tap" to ExtensionValueSchema.ActionDescriptorValue), mapOf("checked" to ExtensionValueSchema.BooleanValue, "enabled" to ExtensionValueSchema.BooleanValue, "icon" to ExtensionValueSchema.StringValue(1, 128), "items" to ExtensionValueSchema.ArrayValue(ExtensionValueSchema.ObjectValue(mapOf("label" to ExtensionValueSchema.StringValue(0, 4096), "on_tap" to ExtensionValueSchema.ActionDescriptorValue), mapOf("enabled" to ExtensionValueSchema.BooleanValue, "icon" to ExtensionValueSchema.StringValue(1, 128))), 0, 64), "label" to ExtensionValueSchema.StringValue(0, 4096), "on_change" to ExtensionValueSchema.ActionDescriptorValue, "on_trailing_tap" to ExtensionValueSchema.ActionDescriptorValue, "size" to ExtensionValueSchema.EnumValue(setOf("large", "medium", "small", "xlarge", "xsmall")), "trailing_description" to ExtensionValueSchema.StringValue(0, 4096), "trailing_icon" to ExtensionValueSchema.StringValue(1, 128), "trailing_label" to ExtensionValueSchema.StringValue(0, 4096), "variant" to ExtensionValueSchema.EnumValue(setOf("elevated", "filled", "outlined", "tonal")))),
    "material3.app_bar_row" to ExtensionNodeSchema(mapOf("items" to ExtensionValueSchema.ArrayValue(ExtensionValueSchema.ObjectValue(mapOf("icon" to ExtensionValueSchema.StringValue(1, 128), "label" to ExtensionValueSchema.StringValue(0, 4096), "on_tap" to ExtensionValueSchema.ActionDescriptorValue), mapOf("enabled" to ExtensionValueSchema.BooleanValue)), 1, 64)), mapOf("max_items" to ExtensionValueSchema.IntegerValue(1L, 64L), "overflow_icon" to ExtensionValueSchema.StringValue(1, 128))),
    "material3.app_bar_column" to ExtensionNodeSchema(mapOf("items" to ExtensionValueSchema.ArrayValue(ExtensionValueSchema.ObjectValue(mapOf("icon" to ExtensionValueSchema.StringValue(1, 128), "label" to ExtensionValueSchema.StringValue(0, 4096), "on_tap" to ExtensionValueSchema.ActionDescriptorValue), mapOf("enabled" to ExtensionValueSchema.BooleanValue)), 1, 64)), mapOf("max_items" to ExtensionValueSchema.IntegerValue(1L, 64L), "overflow_icon" to ExtensionValueSchema.StringValue(1, 128))),
    "material3.fab_menu" to ExtensionNodeSchema(mapOf("items" to ExtensionValueSchema.ArrayValue(ExtensionValueSchema.ObjectValue(mapOf("icon" to ExtensionValueSchema.StringValue(1, 128), "label" to ExtensionValueSchema.StringValue(0, 4096), "on_tap" to ExtensionValueSchema.ActionDescriptorValue), mapOf()), 1, 64)), mapOf("close_icon" to ExtensionValueSchema.StringValue(1, 128), "icon" to ExtensionValueSchema.StringValue(1, 128))),
    "material3.fab" to ExtensionNodeSchema(mapOf("icon" to ExtensionValueSchema.StringValue(1, 128), "on_tap" to ExtensionValueSchema.ActionDescriptorValue), mapOf("collapse_on_scroll" to ExtensionValueSchema.BooleanValue, "color" to ExtensionValueSchema.EnumValue(setOf("primary", "secondary", "surface", "tertiary")), "content_description" to ExtensionValueSchema.StringValue(0, 4096), "label" to ExtensionValueSchema.StringValue(0, 4096), "menu" to ExtensionValueSchema.ArrayValue(ExtensionValueSchema.ObjectValue(mapOf("icon" to ExtensionValueSchema.StringValue(1, 128), "label" to ExtensionValueSchema.StringValue(0, 4096), "on_tap" to ExtensionValueSchema.ActionDescriptorValue), mapOf()), 1, 32), "menu_icon" to ExtensionValueSchema.StringValue(1, 128), "size" to ExtensionValueSchema.EnumValue(setOf("large", "medium", "small")))),
    "material3.chronometer" to ExtensionNodeSchema(mapOf("base_ms" to ExtensionValueSchema.NumberValue(0.0, 253402300799999.0)), mapOf("color" to ExtensionValueSchema.StringValue(1, 128), "content_description" to ExtensionValueSchema.StringValue(0, 4096), "count_down" to ExtensionValueSchema.BooleanValue, "duration_ms" to ExtensionValueSchema.NumberValue(1.0, 253402300799999.0), "label" to ExtensionValueSchema.StringValue(0, 4096), "paused_ms" to ExtensionValueSchema.NumberValue(0.0, 253402300799999.0), "ring" to ExtensionValueSchema.BooleanValue, "style" to ExtensionValueSchema.EnumValue(setOf("body", "caption", "display", "headline", "mono", "title")))),
    "material3.stepper" to ExtensionNodeSchema(mapOf("id" to ExtensionValueSchema.StringValue(1, 128), "value" to ExtensionValueSchema.NumberValue(-1000000000.0, 1000000000.0)), mapOf("enabled" to ExtensionValueSchema.BooleanValue, "is_error" to ExtensionValueSchema.BooleanValue, "label" to ExtensionValueSchema.StringValue(0, 4096), "max" to ExtensionValueSchema.NumberValue(-1000000000.0, 1000000000.0), "min" to ExtensionValueSchema.NumberValue(-1000000000.0, 1000000000.0), "on_change" to ExtensionValueSchema.ActionDescriptorValue, "step" to ExtensionValueSchema.NumberValue(0.001, 1000000.0), "supporting_text" to ExtensionValueSchema.StringValue(0, 4096), "unit" to ExtensionValueSchema.StringValue(0, 64))),
    "material3.rating_bar" to ExtensionNodeSchema(mapOf("id" to ExtensionValueSchema.StringValue(1, 128), "value" to ExtensionValueSchema.NumberValue(0.0, 10.0)), mapOf("allow_half" to ExtensionValueSchema.BooleanValue, "allow_zero" to ExtensionValueSchema.BooleanValue, "enabled" to ExtensionValueSchema.BooleanValue, "icon" to ExtensionValueSchema.StringValue(1, 128), "is_error" to ExtensionValueSchema.BooleanValue, "label" to ExtensionValueSchema.StringValue(0, 4096), "max" to ExtensionValueSchema.IntegerValue(1L, 10L), "on_change" to ExtensionValueSchema.ActionDescriptorValue, "supporting_text" to ExtensionValueSchema.StringValue(0, 4096))),
    "material3.chip_input" to ExtensionNodeSchema(mapOf("id" to ExtensionValueSchema.StringValue(1, 128), "values" to ExtensionValueSchema.ArrayValue(ExtensionValueSchema.StringValue(1, 256), 0, 256)), mapOf("allow_add" to ExtensionValueSchema.BooleanValue, "enabled" to ExtensionValueSchema.BooleanValue, "hint" to ExtensionValueSchema.StringValue(0, 4096), "is_error" to ExtensionValueSchema.BooleanValue, "label" to ExtensionValueSchema.StringValue(0, 4096), "on_change" to ExtensionValueSchema.ActionDescriptorValue, "options" to ExtensionValueSchema.ArrayValue(ExtensionValueSchema.ObjectValue(mapOf("value" to ExtensionValueSchema.StringValue(1, 256)), mapOf("color" to ExtensionValueSchema.StringValue(1, 64), "icon" to ExtensionValueSchema.StringValue(1, 128), "label" to ExtensionValueSchema.StringValue(0, 4096))), 0, 256), "single_select" to ExtensionValueSchema.BooleanValue, "supporting_text" to ExtensionValueSchema.StringValue(0, 4096))),
    "material3.color_swatches" to ExtensionNodeSchema(mapOf("id" to ExtensionValueSchema.StringValue(1, 128), "swatches" to ExtensionValueSchema.ArrayValue(ExtensionValueSchema.ObjectValue(mapOf("color" to ExtensionValueSchema.StringValue(1, 64), "value" to ExtensionValueSchema.StringValue(1, 128)), mapOf("label" to ExtensionValueSchema.StringValue(0, 4096))), 1, 64), "value" to ExtensionValueSchema.StringValue(0, 128)), mapOf("allow_clear" to ExtensionValueSchema.BooleanValue, "enabled" to ExtensionValueSchema.BooleanValue, "is_error" to ExtensionValueSchema.BooleanValue, "label" to ExtensionValueSchema.StringValue(0, 4096), "on_change" to ExtensionValueSchema.ActionDescriptorValue, "supporting_text" to ExtensionValueSchema.StringValue(0, 4096))),
)

const val JETPACS_MATERIAL3_SCHEMA_SHA256 = "864ae1d94a35ef97daba7f511135464977e2f7e0ab19c62d1a5babf110af6ea8"
