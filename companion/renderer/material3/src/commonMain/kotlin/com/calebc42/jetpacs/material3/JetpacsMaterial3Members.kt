// SPDX-License-Identifier: GPL-3.0-or-later
// GENERATED from renderer-extensions/jetpacs-material3.json (format 2) by
// tools/gen-renderer-extension-vocabulary.py. DO NOT EDIT: JetpacsMaterial3VocabularyTest pins this projection.
package com.calebc42.jetpacs.material3

import com.calebc42.ebp.renderer.model.vocabulary.ActionMember
import com.calebc42.ebp.renderer.model.vocabulary.ArrayMember
import com.calebc42.ebp.renderer.model.vocabulary.BooleanMember
import com.calebc42.ebp.renderer.model.vocabulary.EnumMember
import com.calebc42.ebp.renderer.model.vocabulary.IntMember
import com.calebc42.ebp.renderer.model.vocabulary.NodeMember
import com.calebc42.ebp.renderer.model.vocabulary.NodeMemberSet
import com.calebc42.ebp.renderer.model.vocabulary.NumberMember
import com.calebc42.ebp.renderer.model.vocabulary.StringMember

/** Typed members of the `material3.assist_chip` node. */
object Material3AssistChipMembers : NodeMemberSet("material3.assist_chip") {
    val Label: StringMember = StringMember("label", required = true)
    val Enabled: BooleanMember = BooleanMember("enabled", required = false)
    val Icon: StringMember = StringMember("icon", required = false)
    val OnTap: ActionMember = ActionMember("on_tap", required = false)
    val Variant: EnumMember<Material3AssistChipVariant> = EnumMember("variant", required = false, domain = com.calebc42.jetpacs.material3.Material3AssistChipVariant)
    override val required: List<NodeMember<*>> = listOf(Label)
    override val optional: List<NodeMember<*>> = listOf(Enabled, Icon, OnTap, Variant)
}

/** Typed members of the `material3.split_button` node. */
object Material3SplitButtonMembers : NodeMemberSet("material3.split_button") {
    val OnTap: ActionMember = ActionMember("on_tap", required = true)
    val Checked: BooleanMember = BooleanMember("checked", required = false)
    val Enabled: BooleanMember = BooleanMember("enabled", required = false)
    val Icon: StringMember = StringMember("icon", required = false)
    val Items: ArrayMember = ArrayMember("items", required = false, tag = "array")
    val Label: StringMember = StringMember("label", required = false)
    val OnChange: ActionMember = ActionMember("on_change", required = false)
    val OnTrailingTap: ActionMember = ActionMember("on_trailing_tap", required = false)
    val Size: EnumMember<Material3SplitButtonSize> = EnumMember("size", required = false, domain = com.calebc42.jetpacs.material3.Material3SplitButtonSize)
    val TrailingDescription: StringMember = StringMember("trailing_description", required = false)
    val TrailingIcon: StringMember = StringMember("trailing_icon", required = false)
    val TrailingLabel: StringMember = StringMember("trailing_label", required = false)
    val Variant: EnumMember<Material3SplitButtonVariant> = EnumMember("variant", required = false, domain = com.calebc42.jetpacs.material3.Material3SplitButtonVariant)
    override val required: List<NodeMember<*>> = listOf(OnTap)
    override val optional: List<NodeMember<*>> = listOf(Checked, Enabled, Icon, Items, Label, OnChange, OnTrailingTap, Size, TrailingDescription, TrailingIcon, TrailingLabel, Variant)
}

/** Typed members of the `material3.app_bar_row` node. */
object Material3AppBarRowMembers : NodeMemberSet("material3.app_bar_row") {
    val Items: ArrayMember = ArrayMember("items", required = true, tag = "array")
    val MaxItems: IntMember = IntMember("max_items", required = false, tag = "integer", minimum = 1L, maximum = 64L)
    val OverflowIcon: StringMember = StringMember("overflow_icon", required = false)
    override val required: List<NodeMember<*>> = listOf(Items)
    override val optional: List<NodeMember<*>> = listOf(MaxItems, OverflowIcon)
}

/** Typed members of the `material3.app_bar_column` node. */
object Material3AppBarColumnMembers : NodeMemberSet("material3.app_bar_column") {
    val Items: ArrayMember = ArrayMember("items", required = true, tag = "array")
    val MaxItems: IntMember = IntMember("max_items", required = false, tag = "integer", minimum = 1L, maximum = 64L)
    val OverflowIcon: StringMember = StringMember("overflow_icon", required = false)
    override val required: List<NodeMember<*>> = listOf(Items)
    override val optional: List<NodeMember<*>> = listOf(MaxItems, OverflowIcon)
}

/** Typed members of the `material3.fab_menu` node. */
object Material3FabMenuMembers : NodeMemberSet("material3.fab_menu") {
    val Items: ArrayMember = ArrayMember("items", required = true, tag = "array")
    val CloseIcon: StringMember = StringMember("close_icon", required = false)
    val Icon: StringMember = StringMember("icon", required = false)
    override val required: List<NodeMember<*>> = listOf(Items)
    override val optional: List<NodeMember<*>> = listOf(CloseIcon, Icon)
}

/** Typed members of the `material3.fab` node. */
object Material3FabMembers : NodeMemberSet("material3.fab") {
    val Icon: StringMember = StringMember("icon", required = true)
    val OnTap: ActionMember = ActionMember("on_tap", required = true)
    val CollapseOnScroll: BooleanMember = BooleanMember("collapse_on_scroll", required = false)
    val Color: EnumMember<Material3FabColor> = EnumMember("color", required = false, domain = com.calebc42.jetpacs.material3.Material3FabColor)
    val ContentDescription: StringMember = StringMember("content_description", required = false)
    val Label: StringMember = StringMember("label", required = false)
    val Menu: ArrayMember = ArrayMember("menu", required = false, tag = "array")
    val MenuIcon: StringMember = StringMember("menu_icon", required = false)
    val Size: EnumMember<Material3FabSize> = EnumMember("size", required = false, domain = com.calebc42.jetpacs.material3.Material3FabSize)
    override val required: List<NodeMember<*>> = listOf(Icon, OnTap)
    override val optional: List<NodeMember<*>> = listOf(CollapseOnScroll, Color, ContentDescription, Label, Menu, MenuIcon, Size)
}

/** Typed members of the `material3.chronometer` node. */
object Material3ChronometerMembers : NodeMemberSet("material3.chronometer") {
    val BaseMs: NumberMember = NumberMember("base_ms", required = true)
    val Color: StringMember = StringMember("color", required = false)
    val ContentDescription: StringMember = StringMember("content_description", required = false)
    val CountDown: BooleanMember = BooleanMember("count_down", required = false)
    val DurationMs: NumberMember = NumberMember("duration_ms", required = false)
    val Label: StringMember = StringMember("label", required = false)
    val PausedMs: NumberMember = NumberMember("paused_ms", required = false)
    val Ring: BooleanMember = BooleanMember("ring", required = false)
    val Style: EnumMember<Material3ChronometerStyle> = EnumMember("style", required = false, domain = com.calebc42.jetpacs.material3.Material3ChronometerStyle)
    override val required: List<NodeMember<*>> = listOf(BaseMs)
    override val optional: List<NodeMember<*>> = listOf(Color, ContentDescription, CountDown, DurationMs, Label, PausedMs, Ring, Style)
}

/** Typed members of the `material3.stepper` node. */
object Material3StepperMembers : NodeMemberSet("material3.stepper") {
    val Id: StringMember = StringMember("id", required = true)
    val Value: NumberMember = NumberMember("value", required = true)
    val Enabled: BooleanMember = BooleanMember("enabled", required = false)
    val IsError: BooleanMember = BooleanMember("is_error", required = false)
    val Label: StringMember = StringMember("label", required = false)
    val Max: NumberMember = NumberMember("max", required = false)
    val Min: NumberMember = NumberMember("min", required = false)
    val OnChange: ActionMember = ActionMember("on_change", required = false)
    val Step: NumberMember = NumberMember("step", required = false)
    val SupportingText: StringMember = StringMember("supporting_text", required = false)
    val Unit: StringMember = StringMember("unit", required = false)
    override val required: List<NodeMember<*>> = listOf(Id, Value)
    override val optional: List<NodeMember<*>> = listOf(Enabled, IsError, Label, Max, Min, OnChange, Step, SupportingText, Unit)
}

/** Typed members of the `material3.rating_bar` node. */
object Material3RatingBarMembers : NodeMemberSet("material3.rating_bar") {
    val Id: StringMember = StringMember("id", required = true)
    val Value: NumberMember = NumberMember("value", required = true)
    val AllowHalf: BooleanMember = BooleanMember("allow_half", required = false)
    val AllowZero: BooleanMember = BooleanMember("allow_zero", required = false)
    val Enabled: BooleanMember = BooleanMember("enabled", required = false)
    val Icon: StringMember = StringMember("icon", required = false)
    val IsError: BooleanMember = BooleanMember("is_error", required = false)
    val Label: StringMember = StringMember("label", required = false)
    val Max: IntMember = IntMember("max", required = false, tag = "integer", minimum = 1L, maximum = 10L)
    val OnChange: ActionMember = ActionMember("on_change", required = false)
    val SupportingText: StringMember = StringMember("supporting_text", required = false)
    override val required: List<NodeMember<*>> = listOf(Id, Value)
    override val optional: List<NodeMember<*>> = listOf(AllowHalf, AllowZero, Enabled, Icon, IsError, Label, Max, OnChange, SupportingText)
}

/** Typed members of the `material3.chip_input` node. */
object Material3ChipInputMembers : NodeMemberSet("material3.chip_input") {
    val Id: StringMember = StringMember("id", required = true)
    val Values: ArrayMember = ArrayMember("values", required = true, tag = "array")
    val AllowAdd: BooleanMember = BooleanMember("allow_add", required = false)
    val Enabled: BooleanMember = BooleanMember("enabled", required = false)
    val Hint: StringMember = StringMember("hint", required = false)
    val IsError: BooleanMember = BooleanMember("is_error", required = false)
    val Label: StringMember = StringMember("label", required = false)
    val OnChange: ActionMember = ActionMember("on_change", required = false)
    val Options: ArrayMember = ArrayMember("options", required = false, tag = "array")
    val SingleSelect: BooleanMember = BooleanMember("single_select", required = false)
    val SupportingText: StringMember = StringMember("supporting_text", required = false)
    override val required: List<NodeMember<*>> = listOf(Id, Values)
    override val optional: List<NodeMember<*>> = listOf(AllowAdd, Enabled, Hint, IsError, Label, OnChange, Options, SingleSelect, SupportingText)
}

/** Typed members of the `material3.color_swatches` node. */
object Material3ColorSwatchesMembers : NodeMemberSet("material3.color_swatches") {
    val Id: StringMember = StringMember("id", required = true)
    val Swatches: ArrayMember = ArrayMember("swatches", required = true, tag = "array")
    val Value: StringMember = StringMember("value", required = true)
    val AllowClear: BooleanMember = BooleanMember("allow_clear", required = false)
    val Enabled: BooleanMember = BooleanMember("enabled", required = false)
    val IsError: BooleanMember = BooleanMember("is_error", required = false)
    val Label: StringMember = StringMember("label", required = false)
    val OnChange: ActionMember = ActionMember("on_change", required = false)
    val SupportingText: StringMember = StringMember("supporting_text", required = false)
    override val required: List<NodeMember<*>> = listOf(Id, Swatches, Value)
    override val optional: List<NodeMember<*>> = listOf(AllowClear, Enabled, IsError, Label, OnChange, SupportingText)
}

/** Every generated member set, keyed by node type. */
val JETPACS_MATERIAL3_NODE_MEMBERS: Map<String, NodeMemberSet> = mapOf(
    "material3.assist_chip" to Material3AssistChipMembers,
    "material3.split_button" to Material3SplitButtonMembers,
    "material3.app_bar_row" to Material3AppBarRowMembers,
    "material3.app_bar_column" to Material3AppBarColumnMembers,
    "material3.fab_menu" to Material3FabMenuMembers,
    "material3.fab" to Material3FabMembers,
    "material3.chronometer" to Material3ChronometerMembers,
    "material3.stepper" to Material3StepperMembers,
    "material3.rating_bar" to Material3RatingBarMembers,
    "material3.chip_input" to Material3ChipInputMembers,
    "material3.color_swatches" to Material3ColorSwatchesMembers,
)
