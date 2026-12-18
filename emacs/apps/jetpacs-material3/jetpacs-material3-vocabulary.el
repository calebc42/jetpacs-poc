;;; jetpacs-material3-vocabulary.el --- generated renderer vocabulary -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; GENERATED from renderer-extensions/jetpacs-material3.json (format
;; 2) by tools/gen-renderer-extension-vocabulary.py.
;; DO NOT EDIT.  This is Jetpacs authority, not an EBP registry.

;;; Code:

(defconst jetpacs-material3-extension "jetpacs.material3"
  "Renderer extension implemented by Jetpacs' Material design layer.")

(defconst jetpacs-material3-node-schema
  '(
    ("material3.assist_chip" ("label") ("enabled" "icon" "on_tap" "variant"))
    ("material3.split_button" ("on_tap") ("checked" "enabled" "icon" "items" "label" "on_change" "on_trailing_tap" "size" "trailing_description" "trailing_icon" "trailing_label" "variant"))
    ("material3.app_bar_row" ("items") ("max_items" "overflow_icon"))
    ("material3.app_bar_column" ("items") ("max_items" "overflow_icon"))
    ("material3.fab_menu" ("items") ("close_icon" "icon"))
    ("material3.fab" ("icon" "on_tap") ("collapse_on_scroll" "color" "content_description" "label" "menu" "menu_icon" "size"))
    ("material3.chronometer" ("base_ms") ("color" "content_description" "count_down" "duration_ms" "label" "paused_ms" "ring" "style"))
    ("material3.stepper" ("id" "value") ("enabled" "is_error" "label" "max" "min" "on_change" "step" "supporting_text" "unit"))
    ("material3.rating_bar" ("id" "value") ("allow_half" "allow_zero" "enabled" "icon" "is_error" "label" "max" "on_change" "supporting_text"))
    ("material3.chip_input" ("id" "values") ("allow_add" "enabled" "hint" "is_error" "label" "on_change" "options" "single_select" "supporting_text"))
    ("material3.color_swatches" ("id" "swatches" "value") ("allow_clear" "enabled" "is_error" "label" "on_change" "supporting_text")))
  "Jetpacs Material node schemas as (TYPE REQUIRED OPTIONAL).")

(defconst jetpacs-material3-target-node-types
  '(
    (app . ("material3.assist_chip" "material3.split_button" "material3.app_bar_row" "material3.app_bar_column" "material3.fab_menu" "material3.fab" "material3.chronometer" "material3.stepper" "material3.rating_bar" "material3.chip_input" "material3.color_swatches"))
    (dialog . ("material3.assist_chip" "material3.split_button" "material3.chronometer" "material3.stepper" "material3.rating_bar" "material3.chip_input" "material3.color_swatches"))
    (notification . ()))
  "Jetpacs Material node types supported by each renderer target.")

(defconst jetpacs-material3-typed-node-schema
  '(
    ("material3.assist_chip" . (:required (("label" . (:type string :min-length 0 :max-length 4096))) :optional (("enabled" . (:type boolean)) ("icon" . (:type string :min-length 1 :max-length 128)) ("on_tap" . (:type action)) ("variant" . (:type enum :values ("elevated" "elevated_suggestion" "flat" "suggestion"))))))
    ("material3.split_button" . (:required (("on_tap" . (:type action))) :optional (("checked" . (:type boolean)) ("enabled" . (:type boolean)) ("icon" . (:type string :min-length 1 :max-length 128)) ("items" . (:type array :items (:type object :required (("label" . (:type string :min-length 0 :max-length 4096)) ("on_tap" . (:type action))) :optional (("enabled" . (:type boolean)) ("icon" . (:type string :min-length 1 :max-length 128)))) :min-items 0 :max-items 64)) ("label" . (:type string :min-length 0 :max-length 4096)) ("on_change" . (:type action)) ("on_trailing_tap" . (:type action)) ("size" . (:type enum :values ("large" "medium" "small" "xlarge" "xsmall"))) ("trailing_description" . (:type string :min-length 0 :max-length 4096)) ("trailing_icon" . (:type string :min-length 1 :max-length 128)) ("trailing_label" . (:type string :min-length 0 :max-length 4096)) ("variant" . (:type enum :values ("elevated" "filled" "outlined" "tonal"))))))
    ("material3.app_bar_row" . (:required (("items" . (:type array :items (:type object :required (("icon" . (:type string :min-length 1 :max-length 128)) ("label" . (:type string :min-length 0 :max-length 4096)) ("on_tap" . (:type action))) :optional (("enabled" . (:type boolean)))) :min-items 1 :max-items 64))) :optional (("max_items" . (:type integer :minimum 1 :maximum 64)) ("overflow_icon" . (:type string :min-length 1 :max-length 128)))))
    ("material3.app_bar_column" . (:required (("items" . (:type array :items (:type object :required (("icon" . (:type string :min-length 1 :max-length 128)) ("label" . (:type string :min-length 0 :max-length 4096)) ("on_tap" . (:type action))) :optional (("enabled" . (:type boolean)))) :min-items 1 :max-items 64))) :optional (("max_items" . (:type integer :minimum 1 :maximum 64)) ("overflow_icon" . (:type string :min-length 1 :max-length 128)))))
    ("material3.fab_menu" . (:required (("items" . (:type array :items (:type object :required (("icon" . (:type string :min-length 1 :max-length 128)) ("label" . (:type string :min-length 0 :max-length 4096)) ("on_tap" . (:type action))) :optional nil) :min-items 1 :max-items 64))) :optional (("close_icon" . (:type string :min-length 1 :max-length 128)) ("icon" . (:type string :min-length 1 :max-length 128)))))
    ("material3.fab" . (:required (("icon" . (:type string :min-length 1 :max-length 128)) ("on_tap" . (:type action))) :optional (("collapse_on_scroll" . (:type boolean)) ("color" . (:type enum :values ("primary" "secondary" "surface" "tertiary"))) ("content_description" . (:type string :min-length 0 :max-length 4096)) ("label" . (:type string :min-length 0 :max-length 4096)) ("menu" . (:type array :items (:type object :required (("icon" . (:type string :min-length 1 :max-length 128)) ("label" . (:type string :min-length 0 :max-length 4096)) ("on_tap" . (:type action))) :optional nil) :min-items 1 :max-items 32)) ("menu_icon" . (:type string :min-length 1 :max-length 128)) ("size" . (:type enum :values ("large" "medium" "small"))))))
    ("material3.chronometer" . (:required (("base_ms" . (:type number :minimum 0 :maximum 253402300799999))) :optional (("color" . (:type string :min-length 1 :max-length 128)) ("content_description" . (:type string :min-length 0 :max-length 4096)) ("count_down" . (:type boolean)) ("duration_ms" . (:type number :minimum 1 :maximum 253402300799999)) ("label" . (:type string :min-length 0 :max-length 4096)) ("paused_ms" . (:type number :minimum 0 :maximum 253402300799999)) ("ring" . (:type boolean)) ("style" . (:type enum :values ("body" "caption" "display" "headline" "mono" "title"))))))
    ("material3.stepper" . (:required (("id" . (:type string :min-length 1 :max-length 128)) ("value" . (:type number :minimum -1000000000 :maximum 1000000000))) :optional (("enabled" . (:type boolean)) ("is_error" . (:type boolean)) ("label" . (:type string :min-length 0 :max-length 4096)) ("max" . (:type number :minimum -1000000000 :maximum 1000000000)) ("min" . (:type number :minimum -1000000000 :maximum 1000000000)) ("on_change" . (:type action)) ("step" . (:type number :minimum 0.001 :maximum 1000000)) ("supporting_text" . (:type string :min-length 0 :max-length 4096)) ("unit" . (:type string :min-length 0 :max-length 64)))))
    ("material3.rating_bar" . (:required (("id" . (:type string :min-length 1 :max-length 128)) ("value" . (:type number :minimum 0 :maximum 10))) :optional (("allow_half" . (:type boolean)) ("allow_zero" . (:type boolean)) ("enabled" . (:type boolean)) ("icon" . (:type string :min-length 1 :max-length 128)) ("is_error" . (:type boolean)) ("label" . (:type string :min-length 0 :max-length 4096)) ("max" . (:type integer :minimum 1 :maximum 10)) ("on_change" . (:type action)) ("supporting_text" . (:type string :min-length 0 :max-length 4096)))))
    ("material3.chip_input" . (:required (("id" . (:type string :min-length 1 :max-length 128)) ("values" . (:type array :items (:type string :min-length 1 :max-length 256) :min-items 0 :max-items 256))) :optional (("allow_add" . (:type boolean)) ("enabled" . (:type boolean)) ("hint" . (:type string :min-length 0 :max-length 4096)) ("is_error" . (:type boolean)) ("label" . (:type string :min-length 0 :max-length 4096)) ("on_change" . (:type action)) ("options" . (:type array :items (:type object :required (("value" . (:type string :min-length 1 :max-length 256))) :optional (("color" . (:type string :min-length 1 :max-length 64)) ("icon" . (:type string :min-length 1 :max-length 128)) ("label" . (:type string :min-length 0 :max-length 4096)))) :min-items 0 :max-items 256)) ("single_select" . (:type boolean)) ("supporting_text" . (:type string :min-length 0 :max-length 4096)))))
    ("material3.color_swatches" . (:required (("id" . (:type string :min-length 1 :max-length 128)) ("swatches" . (:type array :items (:type object :required (("color" . (:type string :min-length 1 :max-length 64)) ("value" . (:type string :min-length 1 :max-length 128))) :optional (("label" . (:type string :min-length 0 :max-length 4096)))) :min-items 1 :max-items 64)) ("value" . (:type string :min-length 0 :max-length 128))) :optional (("allow_clear" . (:type boolean)) ("enabled" . (:type boolean)) ("is_error" . (:type boolean)) ("label" . (:type string :min-length 0 :max-length 4096)) ("on_change" . (:type action)) ("supporting_text" . (:type string :min-length 0 :max-length 4096))))))
  "Jetpacs Material closed typed node schemas.")

(defconst jetpacs-material3-schema-sha256 "864ae1d94a35ef97daba7f511135464977e2f7e0ab19c62d1a5babf110af6ea8"
  "SHA-256 of the canonical resolved typed schema projection.")

(provide 'jetpacs-material3-vocabulary)
;;; jetpacs-material3-vocabulary.el ends here
