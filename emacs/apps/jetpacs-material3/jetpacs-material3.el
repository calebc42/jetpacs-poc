;;; jetpacs-material3.el --- optional Material design layer for Jetpacs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; Jetpacs's Material 3 implementation over the Jetpacs Compose-shaped
;; surface API.  Loading this file registers the renderer-owned wire nodes and
;; their builders.  Jetpacs and EBP do not require this feature: applications
;; that choose this design layer require it explicitly and declare the matching
;; `jetpacs.material3' renderer extension.

;;; Code:

(require 'cl-lib)
(require 'jetpacs-material3-vocabulary)
(require 'jetpacs-widgets)

(defvar jetpacs-chrome-fab-menu-function nil
  "Optional Jetpacs chrome FAB-menu builder installed by a design layer.")

(jetpacs-register-renderer-extension
 jetpacs-material3-extension
 jetpacs-material3-node-schema
 jetpacs-material3-target-node-types
 '(("material3.split_button" . "checked")
   ("material3.stepper" . "value")
   ("material3.rating_bar" . "value")
   ("material3.chip_input" . "values")
   ("material3.color_swatches" . "value")))

(defun jetpacs-material3--enum-values (node-type member)
  "Return the enum domain of MEMBER on NODE-TYPE from the typed manifest.
The values are generated into `jetpacs-material3-typed-node-schema' from
renderer-extensions/jetpacs-material3.json, so the authoring checks and the
Companion's admission read one definition."
  (let* ((row (cdr (assoc node-type jetpacs-material3-typed-node-schema)))
         (schema (or (cdr (assoc member (plist-get row :optional)))
                     (cdr (assoc member (plist-get row :required))))))
    (unless (eq (plist-get schema :type) 'enum)
      (error "jetpacs-material3: %s.%s is not an enum member"
             node-type member))
    (plist-get schema :values)))

(defconst jetpacs--material3-assist-chip-variants
  (jetpacs-material3--enum-values "material3.assist_chip" "variant"))

(defconst jetpacs--material3-split-button-variants
  (jetpacs-material3--enum-values "material3.split_button" "variant"))

(defconst jetpacs--material3-split-button-sizes
  (jetpacs-material3--enum-values "material3.split_button" "size"))

(cl-defun jetpacs-material3-assist-chip
    (label &key on-tap icon variant enabled)
  "Build Jetpacs's Material assist chip labeled LABEL.
ON-TAP is its optional action descriptor, ICON is an icon identifier, VARIANT
is flat, elevated, suggestion, or elevated_suggestion, and ENABLED controls
interaction.  The node requires `jetpacs.material3'."
  (jetpacs-require-string label ":label")
  (when on-tap (jetpacs-check-descriptor on-tap ":on-tap"))
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when variant
    (setq variant
          (jetpacs-check-enum variant
                              jetpacs--material3-assist-chip-variants
                              ":variant")))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node "material3.assist_chip"
                     :label label :on_tap on-tap :icon icon
                     :variant variant :enabled enabled))

(cl-defun jetpacs-material3-split-button
    (label on-tap &key icon variant size trailing-icon trailing-label
           trailing-description checked on-change on-trailing-tap items enabled)
  "Build one Jetpacs Material split control with LABEL and ON-TAP.
ICON may replace a missing LABEL.  VARIANT and SIZE select the Material face.
TRAILING-ICON, TRAILING-LABEL, and TRAILING-DESCRIPTION describe the trailing
half.  ITEMS, CHECKED with ON-CHANGE, or ON-TRAILING-TAP choose its behavior.
ENABLED controls both halves.  A checked node is stateful and therefore needs
an `:id' attached through `jetpacs-with-attrs'."
  (if label
      (jetpacs-require-string label ":label")
    (unless icon
      (error "jetpacs-material3-split-button: the leading half needs a :label, an icon, or both")))
  (jetpacs-check-descriptor on-tap ":on-tap")
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when variant
    (setq variant
          (jetpacs-check-enum variant
                              jetpacs--material3-split-button-variants
                              ":variant")))
  (when size
    (setq size
          (jetpacs-check-enum size jetpacs--material3-split-button-sizes
                              ":size")))
  (when trailing-icon
    (jetpacs-check-identifier trailing-icon ":trailing-icon"))
  (when trailing-label
    (jetpacs-require-string trailing-label ":trailing-label"))
  (when trailing-description
    (jetpacs-require-string trailing-description ":trailing-description"))
  (when checked (jetpacs-check-bool checked ":checked"))
  (when on-change (jetpacs-check-descriptor on-change ":on-change"))
  (when on-trailing-tap
    (jetpacs-check-descriptor on-trailing-tap ":on-trailing-tap"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node "material3.split_button"
                     :label label :on_tap on-tap :icon icon
                     :variant variant :size size
                     :trailing_icon trailing-icon
                     :trailing_label trailing-label
                     :trailing_description trailing-description
                     :checked checked :on_change on-change
                     :on_trailing_tap on-trailing-tap
                     :items (and items (vconcat items))
                     :enabled enabled))

(cl-defun jetpacs-app-bar-item (label icon on-tap &key enabled)
  "Build a Jetpacs app-bar item with LABEL, ICON, and ON-TAP.
ENABLED controls both its inline and overflow presentations."
  (jetpacs-require-string label ":label")
  (jetpacs-check-identifier icon ":icon")
  (jetpacs-check-descriptor on-tap ":on-tap")
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node nil :label label :icon icon
                     :on_tap on-tap :enabled enabled))

(defun jetpacs-material3--app-bar-strip (type items opts)
  "Build Jetpacs app-bar TYPE over ITEMS according to OPTS."
  (let ((overflow-icon (plist-get opts :overflow-icon))
        (max-items (plist-get opts :max-items)))
    (unless items
      (error "jetpacs-%s: items must be non-empty"
             (string-replace "_" "-" type)))
    (when overflow-icon
      (jetpacs-check-identifier overflow-icon ":overflow-icon"))
    (when max-items (jetpacs-check-integer max-items ":max-items" 1 nil))
    (jetpacs-make-node type :items (vconcat items)
                       :overflow_icon overflow-icon :max_items max-items)))

(cl-defun jetpacs-material3-app-bar-row
    (items &key overflow-icon max-items)
  "Build a horizontal Jetpacs app bar over ITEMS.
OVERFLOW-ICON names the overflow affordance; MAX-ITEMS caps inline actions."
  (jetpacs-material3--app-bar-strip
   "material3.app_bar_row" items
   (list :overflow-icon overflow-icon :max-items max-items)))

(cl-defun jetpacs-material3-app-bar-column
    (items &key overflow-icon max-items)
  "Build a vertical Jetpacs app bar over ITEMS.
OVERFLOW-ICON names the overflow affordance; MAX-ITEMS caps inline actions."
  (jetpacs-material3--app-bar-strip
   "material3.app_bar_column" items
   (list :overflow-icon overflow-icon :max-items max-items)))

(cl-defun jetpacs-material3-fab-menu-item (label icon on-tap)
  "Build one Material FAB-menu item with LABEL, ICON, and ON-TAP."
  (jetpacs-require-string label ":label")
  (jetpacs-check-identifier icon ":icon")
  (jetpacs-check-descriptor on-tap ":on-tap")
  (jetpacs-make-node nil :label label :icon icon :on_tap on-tap))

(cl-defun jetpacs-material3-fab-menu (items &key icon close-icon)
  "Build Jetpacs's Material FAB menu over non-empty ITEMS.
ICON and CLOSE-ICON select its collapsed and expanded toggle glyphs."
  (unless items
    (error "jetpacs-material3-fab-menu: items must be non-empty"))
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when close-icon (jetpacs-check-identifier close-icon ":close-icon"))
  (jetpacs-make-node "material3.fab_menu" :items (vconcat items)
                     :icon icon :close_icon close-icon))

(defconst jetpacs-material3--fab-sizes '("small" "medium" "large")
  "The icon FAB container sizes `jetpacs-material3-fab' accepts.")

(defconst jetpacs-material3--fab-colors '("primary" "secondary" "tertiary" "surface")
  "The container color families `jetpacs-material3-fab' accepts.")

(cl-defun jetpacs-material3-fab (icon on-tap &key label collapse-on-scroll size
                                      color content-description menu menu-icon)
  "Build Jetpacs's Material floating action button showing ICON, running ON-TAP.
LABEL makes it the extended FAB; COLLAPSE-ON-SCROLL folds that to its icon
while the body is scrolled away from its start.  SIZE (small, medium, large)
sizes an icon-only FAB; COLOR (primary, secondary, tertiary, surface) picks
the container family.  CONTENT-DESCRIPTION names it for assistive
technology (default: LABEL).  MENU, a list of
`jetpacs-material3-fab-menu-item', stacks a small toggle above the FAB that
fans those actions out; MENU-ICON is that toggle's glyph."
  (jetpacs-check-identifier icon ":icon")
  (jetpacs-check-descriptor on-tap ":on-tap")
  (when label (jetpacs-require-string label ":label"))
  (when collapse-on-scroll (jetpacs-check-bool collapse-on-scroll ":collapse-on-scroll"))
  (when size (setq size (jetpacs-check-enum size jetpacs-material3--fab-sizes ":size")))
  (when color (setq color (jetpacs-check-enum color jetpacs-material3--fab-colors ":color")))
  (when content-description
    (jetpacs-require-string content-description ":content-description"))
  (when menu-icon (jetpacs-check-identifier menu-icon ":menu-icon"))
  (when (and menu (> (length menu) 32))
    (error "jetpacs-material3-fab: at most 32 menu items, got %d" (length menu)))
  (jetpacs-make-node "material3.fab" :icon icon :on_tap on-tap :label label
                     :collapse_on_scroll collapse-on-scroll :size size :color color
                     :content_description content-description
                     :menu (and menu (vconcat menu)) :menu_icon menu-icon))

(defconst jetpacs-material3--chronometer-styles
  '("caption" "body" "title" "headline" "display" "mono")
  "The text styles a chronometer takes.")

(cl-defun jetpacs-material3-chronometer (base &key count-down style color
                                              content-description duration-ms
                                              paused-ms ring label)
  "Build a timer the Companion ticks itself from BASE, with no per-tick push.
BASE is a Lisp time value or epoch milliseconds: the start of an elapsed
timer, or with COUNT-DOWN the end it counts down to (held at zero past
it).  STYLE is a text style (caption, body, title, headline, display,
mono); COLOR a role or #hex, as text takes.  DURATION-MS is the optional
phase/target duration in ms; RING draws a circular progress dial around
the readout; PAUSED-MS freezes the displayed span while paused; LABEL
adds a subtitle inside the dial.  CONTENT-DESCRIPTION is spoken before
the time."
  (let ((ms (if (integerp base)
                base
              (truncate (* 1000 (float-time base)))))
        (dur (and duration-ms
                  (if (integerp duration-ms)
                      duration-ms
                    (truncate duration-ms))))
        (paused (and paused-ms
                     (if (integerp paused-ms)
                         paused-ms
                       (truncate paused-ms)))))
    (unless (<= 0 ms 253402300799999)
      (error "jetpacs-material3-chronometer: base out of range: %S" base))
    (when dur
      (unless (<= 1 dur 253402300799999)
        (error "jetpacs-material3-chronometer: duration-ms out of range: %S"
               duration-ms)))
    (when paused
      (unless (<= 0 paused 253402300799999)
        (error "jetpacs-material3-chronometer: paused-ms out of range: %S"
               paused-ms)))
    (when count-down (jetpacs-check-bool count-down ":count-down"))
    (when ring (jetpacs-check-bool ring ":ring"))
    (when style
      (setq style (jetpacs-check-enum style jetpacs-material3--chronometer-styles
                                      ":style")))
    (when color (jetpacs-require-string color ":color"))
    (when label (jetpacs-require-string label ":label"))
    (when content-description
      (jetpacs-require-string content-description ":content-description"))
    (jetpacs-make-node "material3.chronometer" :base_ms ms
                       :count_down count-down :style style :color color
                       :duration_ms dur :paused_ms paused :ring ring
                       :label label
                       :content_description content-description)))

(defun jetpacs-material3--check-number (v what min max)
  "Signal unless V is a finite number within inclusive [MIN, MAX].
WHAT names the checked member for diagnostics.  A `jetpacs-ref' passes."
  (if (jetpacs-ref-p v)
      v
    (unless (and (numberp v)
                 (not (and (floatp v) (isnan v)))
                 (< -1.0e+INF v 1.0e+INF))
      (error "jetpacs-material3: %s must be a finite number, got %S" what v))
    (when (and min (< v min))
      (error "jetpacs-material3: %s must be >= %s, got %S" what min v))
    (when (and max (> v max))
      (error "jetpacs-material3: %s must be <= %s, got %S" what max v))
    v))

(cl-defun jetpacs-material3-stepper
    (id value &key min max step label unit supporting-text is-error on-change enabled)
  "Build a stateful Material 3 numeric stepper with ID and initial VALUE.
MIN and MAX bound the value; STEP (default 1) sets each increment/decrement.
LABEL names the field, UNIT appends a short suffix, SUPPORTING-TEXT and
IS-ERROR show helper or validation feedback, ON-CHANGE dispatches with the
updated number as `args.value', and ENABLED controls interaction."
  (jetpacs-check-identifier id ":id")
  (jetpacs-material3--check-number value ":value" -1000000000 1000000000)
  (when min (jetpacs-material3--check-number min ":min" -1000000000 1000000000))
  (when max (jetpacs-material3--check-number max ":max" -1000000000 1000000000))
  (when step (jetpacs-material3--check-number step ":step" 0.001 1000000))
  (when label (jetpacs-require-string label ":label"))
  (when unit (jetpacs-require-string unit ":unit"))
  (when supporting-text (jetpacs-require-string supporting-text ":supporting-text"))
  (when is-error (jetpacs-check-bool is-error ":is-error"))
  (when on-change (jetpacs-check-descriptor on-change ":on-change"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node "material3.stepper"
                     :id id :value value :min min :max max :step step
                     :label label :unit unit :supporting_text supporting-text
                     :is_error is-error :on_change on-change :enabled enabled))

(cl-defun jetpacs-material3-rating-bar
    (id value &key max allow-half allow-zero icon label supporting-text
        is-error on-change enabled)
  "Build a stateful Material 3 rating bar with ID and initial numeric VALUE.
MAX (1..10, default 5) sets the glyph count; ALLOW-HALF permits 0.5 steps;
ALLOW-ZERO permits clearing to 0; ICON overrides the default `star' glyph.
LABEL, SUPPORTING-TEXT, IS-ERROR, ON-CHANGE, and ENABLED configure field UX."
  (jetpacs-check-identifier id ":id")
  (jetpacs-material3--check-number value ":value" 0 10)
  (when max (jetpacs-check-integer max ":max" 1 10))
  (when allow-half (jetpacs-check-bool allow-half ":allow-half"))
  (when allow-zero (jetpacs-check-bool allow-zero ":allow-zero"))
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when label (jetpacs-require-string label ":label"))
  (when supporting-text (jetpacs-require-string supporting-text ":supporting-text"))
  (when is-error (jetpacs-check-bool is-error ":is-error"))
  (when on-change (jetpacs-check-descriptor on-change ":on-change"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node "material3.rating_bar"
                     :id id :value value :max max
                     :allow_half allow-half :allow_zero allow-zero
                     :icon icon :label label :supporting_text supporting-text
                     :is_error is-error :on_change on-change :enabled enabled))

(cl-defun jetpacs-material3-chip-option (value &key label icon color)
  "Build one curated suggestion option for `jetpacs-material3-chip-input'.
VALUE is the non-empty token string; LABEL, ICON, and COLOR customize display."
  (jetpacs-require-string value ":value")
  (when (string-empty-p value)
    (error "jetpacs-material3-chip-option: :value must be non-empty"))
  (when label (jetpacs-require-string label ":label"))
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when color (jetpacs-require-string color ":color"))
  (jetpacs-make-node nil :value value :label label :icon icon :color color))

(cl-defun jetpacs-material3-chip-input
    (id values &key options allow-add single-select label hint supporting-text
        is-error on-change enabled)
  "Build a stateful Material 3 multi-token chip field with ID and VALUES.
VALUES is a sequence or list of selected non-empty strings.  OPTIONS supplies
`jetpacs-material3-chip-option' entries; ALLOW-ADD enables custom token entry;
SINGLE-SELECT restricts selection to at most one chip.  LABEL, HINT,
SUPPORTING-TEXT, IS-ERROR, ON-CHANGE, and ENABLED configure field UX."
  (jetpacs-check-identifier id ":id")
  (let ((vec (vconcat values)))
    (mapc (lambda (tok)
            (unless (and (stringp tok) (not (string-empty-p tok)))
              (error "jetpacs-material3-chip-input: every value must be a non-empty string, got %S"
                     tok)))
          vec)
    (when allow-add (jetpacs-check-bool allow-add ":allow-add"))
    (when single-select (jetpacs-check-bool single-select ":single-select"))
    (when label (jetpacs-require-string label ":label"))
    (when hint (jetpacs-require-string hint ":hint"))
    (when supporting-text (jetpacs-require-string supporting-text ":supporting-text"))
    (when is-error (jetpacs-check-bool is-error ":is-error"))
    (when on-change (jetpacs-check-descriptor on-change ":on-change"))
    (when enabled (jetpacs-check-bool enabled ":enabled"))
    (jetpacs-make-node "material3.chip_input"
                       :id id :values vec
                       :options (and options (vconcat options))
                       :allow_add allow-add :single_select single-select
                       :label label :hint hint :supporting_text supporting-text
                       :is_error is-error :on_change on-change :enabled enabled)))

(cl-defun jetpacs-material3-color-swatch (value color &key label)
  "Build one swatch item for `jetpacs-material3-color-swatches'.
VALUE is the swatch identifier; COLOR is a role or `#hex' token; LABEL names
the swatch for accessibility and tooltips."
  (jetpacs-check-identifier value ":value")
  (jetpacs-require-string color ":color")
  (when (string-empty-p color)
    (error "jetpacs-material3-color-swatch: :color must be non-empty"))
  (when label (jetpacs-require-string label ":label"))
  (jetpacs-make-node nil :value value :color color :label label))

(cl-defun jetpacs-material3-color-swatches
    (id value swatches &key allow-clear label supporting-text is-error
        on-change enabled)
  "Build a stateful Material 3 color-swatch picker with ID, VALUE, and SWATCHES.
VALUE is the selected swatch identifier (or empty string when cleared);
SWATCHES is a non-empty list of `jetpacs-material3-color-swatch' items.
ALLOW-CLEAR permits deselecting to empty string.  LABEL, SUPPORTING-TEXT,
IS-ERROR, ON-CHANGE, and ENABLED configure field UX."
  (jetpacs-check-identifier id ":id")
  (unless (stringp value)
    (error "jetpacs-material3-color-swatches: :value must be a string, got %S" value))
  (unless swatches
    (error "jetpacs-material3-color-swatches: swatches must be non-empty"))
  (when allow-clear (jetpacs-check-bool allow-clear ":allow-clear"))
  (when label (jetpacs-require-string label ":label"))
  (when supporting-text (jetpacs-require-string supporting-text ":supporting-text"))
  (when is-error (jetpacs-check-bool is-error ":is-error"))
  (when on-change (jetpacs-check-descriptor on-change ":on-change"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node "material3.color_swatches"
                     :id id :value value :swatches (vconcat swatches)
                     :allow_clear allow-clear :label label
                     :supporting_text supporting-text :is_error is-error
                     :on_change on-change :enabled enabled))

(defun jetpacs-material3-chrome-fab-menu (items)
  "Build the shell FAB menu from normalized chrome ITEMS."
  (jetpacs-material3-fab-menu
   (mapcar (lambda (item)
             (jetpacs-material3-fab-menu-item
              (plist-get item :label)
              (plist-get item :icon)
              (plist-get item :on-tap)))
           items)
   :icon "more_vert"))

(with-eval-after-load 'jetpacs-chrome
  (setq jetpacs-chrome-fab-menu-function
        #'jetpacs-material3-chrome-fab-menu))

(provide 'jetpacs-material3)
;;; jetpacs-material3.el ends here
