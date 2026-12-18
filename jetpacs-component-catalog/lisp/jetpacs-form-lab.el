;;; jetpacs-form-lab.el --- Interactive Form Builder & Lab for Jetpacs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; Interactive Form Builder & Design Lab (`app:jpforms') for inspecting,
;; customizing, testing, and authoring typed `jetpacs-forms' dialogs and
;; bottom sheets.
;;
;; All form definitions and user overrides are inert `:schema-version 1' Lisp
;; plists.  Source editing parses exclusively through `jetpacs-authoring-read-one'
;; and a closed symbol normalizer — user-authored forms are never evaluated.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'jetpacs-authoring)
(require 'jetpacs-components)
(require 'jetpacs-forms)
(require 'jetpacs-widgets)
(require 'jetpacs-apps)
(require 'jetpacs-chrome)
(require 'jetpacs-shell)
(require 'jetpacs-surfaces)

(defconst jetpacs-form-lab-owner "jpforms"
  "Owner of the Jetpacs Form Lab surface, test dialog slot, and actions.")

(defconst jetpacs-form-lab-title "Jetpacs Form Lab"
  "User-facing title for the Form Builder & Lab app.")

(defconst jetpacs-form-lab--sections
  '(("Forms" . "forms")
    ("Fields" . "fields")
    ("Inspector" . "inspector")
    ("Preview & Test" . "preview")
    ("Source" . "source"))
  "Top-level Form Lab navigation tabs.")

(defconst jetpacs-form-lab--source-symbols
  '(":schema-version" ":id" ":owner" ":title" ":subtitle" ":style"
    ":submit-label" ":cancel-label" ":fields" ":type" ":label"
    ":required" ":hidden" ":advanced" ":default" ":hint" ":help"
    ":prefix" ":suffix" ":unit" ":min" ":max" ":step" ":min-length"
    ":max-length" ":pattern" ":pattern-message" ":options" ":value"
    ":icon" ":color" ":allow-add" ":allow-half" ":allow-zero"
    ":allow-clear" ":single-select" ":variant" ":keyboard"
    ":org-property" ":when" ":field" ":eq" ":neq" ":in" ":truthy"
    ":json-false")
  "Closed vocabulary of symbols permitted in inert Form Lab source text.")

(defconst jetpacs-form-lab--starter-preset
  '(:schema-version 1
    :id "jetpacs:showcase.capture"
    :owner "jetpacs"
    :title "Typed Capture Showcase"
    :subtitle "Demonstrates custom Material 3 form controls, conditional fields, and validation"
    :style "sheet"
    :submit-label "Capture"
    :fields
    ((:id "title" :type "text" :label "Headline" :required t
          :hint "What are you capturing?")
     (:id "kind" :type "segmented" :label "Kind" :default "task"
          :options ((:value "task" :label "Task")
                    (:value "media" :label "Media")
                    (:value "contact" :label "Contact")))
     (:id "due" :type "date" :label "Target Date"
          :when (:field "kind" :eq "task"))
     (:id "effort" :type "stepper" :label "Estimate" :default 25
          :min 5 :max 240 :step 5 :unit "min"
          :when (:field "kind" :eq "task"))
     (:id "rating" :type "rating" :label "Rating" :default 4
          :max 5 :allow-half t :allow-zero t
          :when (:field "kind" :eq "media"))
     (:id "email" :type "email" :label "Email"
          :when (:field "kind" :eq "contact"))
     (:id "tags" :type "chips" :label "Tags" :allow-add t
          :options ((:value "inbox" :label "inbox")
                    (:value "urgent" :label "urgent")
                    (:value "review" :label "review")))
     (:id "accent" :type "color" :label "Color Accent" :default "teal"
          :options ((:value "teal" :color "#00897B" :label "Teal")
                    (:value "amber" :color "#FFB300" :label "Amber")
                    (:value "coral" :color "#E53935" :label "Coral")
                    (:value "indigo" :color "#3949AB" :label "Indigo")))
     (:id "notes" :type "multiline" :label "Notes" :advanced t
          :org-property "NOTES")))
  "Built-in showcase form preset registered by Form Lab.")

;;;; Process-local Authoring State

(defvar jetpacs-form-lab--section "forms"
  "Currently selected Form Lab tab.")

(defvar jetpacs-form-lab--selected-id "jetpacs:showcase.capture"
  "Currently selected preset or user form ID.")

(defvar jetpacs-form-lab--selected-field-id "title"
  "Field ID currently focused in the Inspector tab.")

(defvar jetpacs-form-lab--draft nil
  "Current validated process-local form plist draft.")

(defvar jetpacs-form-lab--draft-error nil
  "Bounded error string for the latest rejected edit, or nil.")

(defvar jetpacs-form-lab--last-test-result nil
  "Pretty-printed result plist from the most recent Live Dialog dry run.")

(defvar jetpacs-form-lab--new-form-id "user:quick-note"
  "Scratch ID for creating or cloning a standalone user form.")

(defvar jetpacs-form-lab--new-form-title "Quick Note"
  "Scratch title for creating or cloning a standalone user form.")

(defvar jetpacs-form-lab--add-field-id "custom_field"
  "Scratch ID for adding a new field in the Fields tab.")

(defvar jetpacs-form-lab--add-field-label "Custom Field"
  "Scratch label for adding a new field in the Fields tab.")

(defvar jetpacs-form-lab--add-field-type "text"
  "Scratch type for adding a new field in the Fields tab.")

(defvar jetpacs-form-lab--add-field-org-prop ""
  "Scratch `:org-property' for adding a new field in the Fields tab.")

;;;; Draft, Digest & Inert Source Helpers

(defun jetpacs-form-lab--clean-copy (form)
  "Return a deep inert copy of FORM stripped of function hooks."
  (copy-tree (jetpacs-forms--strip-runtime-fns form)))

(defun jetpacs-form-lab--ensure-draft ()
  "Return the active validated form draft, initializing it if needed."
  (unless jetpacs-form-lab--draft
    (let ((resolved
           (or (ignore-errors (jetpacs-forms-resolve jetpacs-form-lab--selected-id))
               jetpacs-form-lab--starter-preset)))
      (setq jetpacs-form-lab--selected-id (plist-get resolved :id)
            jetpacs-form-lab--draft (jetpacs-form-lab--clean-copy resolved))))
  (let* ((fields (plist-get jetpacs-form-lab--draft :fields))
         (fids (mapcar (lambda (f) (plist-get f :id)) fields)))
    (unless (member jetpacs-form-lab--selected-field-id fids)
      (setq jetpacs-form-lab--selected-field-id (or (car fids) ""))))
  jetpacs-form-lab--draft)

(defun jetpacs-form-lab--digest ()
  "Return canonical SHA-256 digest of the active inert draft."
  (jetpacs-authoring-digest (jetpacs-form-lab--ensure-draft) (* 256 1024)))

(defun jetpacs-form-lab--normalize-source (value)
  "Normalize inert reader VALUE onto `jetpacs-form-lab--source-symbols'."
  (cond
   ((null value) nil)
   ((vectorp value)
    (mapcar #'jetpacs-form-lab--normalize-source (append value nil)))
   ((consp value)
    (cons (jetpacs-form-lab--normalize-source (car value))
          (jetpacs-form-lab--normalize-source (cdr value))))
   ((symbolp value)
    (let ((name (symbol-name value)))
      (cond
       ((equal name "t") t)
       ((member name jetpacs-form-lab--source-symbols) (intern name))
       (t (error "Form Lab: Source contains unsupported symbol %s" name)))))
   (t value)))

(defun jetpacs-form-lab-parse-source (source)
  "Parse and validate one inert form plist from SOURCE string without `eval'."
  (jetpacs-forms-validate-form
   (jetpacs-form-lab--normalize-source
    (jetpacs-authoring-read-one source (* 256 1024)))))

(defun jetpacs-form-lab--options-to-text (options)
  "Format normalized OPTIONS list as `value | label | color' lines."
  (mapconcat
   (lambda (o)
     (let ((v (plist-get o :value))
           (l (plist-get o :label))
           (c (plist-get o :color)))
       (cond
        (c (format "%s | %s | %s" v (or l v) c))
        ((and l (not (equal l v))) (format "%s | %s" v l))
        (t v))))
   options
   "\n"))

(defun jetpacs-form-lab--text-to-options (text)
  "Parse `value | label | color' lines or comma items in TEXT to option plists."
  (let* ((lines (if (string-match-p "\n" text)
                    (split-string text "\n" t "[ \t\r]+")
                  (split-string text "," t "[ \t\r]+")))
         (opts nil))
    (dolist (line lines)
      (let* ((parts (mapcar #'string-trim (split-string line "|")))
             (val (nth 0 parts))
             (lbl (or (and (nth 1 parts) (not (string-empty-p (nth 1 parts)))
                           (nth 1 parts))
                      val))
             (col (and (nth 2 parts) (not (string-empty-p (nth 2 parts)))
                       (nth 2 parts))))
        (when (and val (not (string-empty-p val)))
          (push (append (list :value val :label lbl)
                        (when col (list :color col)))
                opts))))
    (nreverse opts)))

;;;; Action Helpers

(defun jetpacs-form-lab--action (name &rest args)
  "Build Form Lab remote action NAME with ARGS."
  (jetpacs-action name :args args))

(defun jetpacs-form-lab--live-p (params)
  "Return non-nil when PARAMS originates from the live Form Lab surface."
  (and (equal (plist-get params :surface) "app:jpforms")
       (not (jetpacs-event-stale-p params))))

(defun jetpacs-form-lab--refresh (params)
  "Schedule a UI refresh for Form Lab event PARAMS."
  (jetpacs-app-defer-refresh params))

(defun jetpacs-form-lab--set-error (err)
  "Record bounded error message for ERR."
  (setq jetpacs-form-lab--draft-error
        (truncate-string-to-width (jetpacs-error-label err) 180)))

(defun jetpacs-form-lab--commit-draft (candidate)
  "Validate CANDIDATE form plist and install it as the active draft."
  (setq jetpacs-form-lab--draft
        (jetpacs-form-lab--clean-copy (jetpacs-forms-validate-form candidate))
        jetpacs-form-lab--draft-error nil))

(defun jetpacs-form-lab--update-field (field-id updater)
  "Apply UPDATER to FIELD-ID in the current draft and validate."
  (let* ((draft (jetpacs-form-lab--clean-copy (jetpacs-form-lab--ensure-draft)))
         (fields (mapcar (lambda (f)
                           (if (equal (plist-get f :id) field-id)
                               (funcall updater (copy-sequence f))
                             f))
                         (plist-get draft :fields))))
    (jetpacs-form-lab--commit-draft (plist-put draft :fields fields))))

;;;; UI Builders per Section

(defun jetpacs-form-lab--preset-p (id)
  "Return non-nil when ID names a registered code preset."
  (and (jetpacs-forms-preset id) t))

(defun jetpacs-form-lab--overridden-p (id)
  "Return non-nil when preset ID currently has a saved user override."
  (and (assoc id jetpacs-forms-user-overrides) t))

(defun jetpacs-form-lab--forms-section ()
  "Render the Forms browser, form-level settings, and Save/Reset/Clone bar."
  (let* ((draft (jetpacs-form-lab--ensure-draft))
         (digest (jetpacs-form-lab--digest))
         (cur-id (plist-get draft :id))
         (preset-p (jetpacs-form-lab--preset-p cur-id))
         (overridden-p (jetpacs-form-lab--overridden-p cur-id))
         (presets (jetpacs-forms-presets))
         (user-forms (mapcar #'cdr jetpacs-forms-user-forms)))
    (list
     (jetpacs-component-panel
      "ACTIVE FORM SETTINGS"
      (list
       (jetpacs-text
        (format "ID: %s · %s%s"
                cur-id
                (if preset-p
                    (format "Preset (%s)" (or (plist-get draft :owner) "jetpacs"))
                  "Standalone User Form")
                (if overridden-p " · Customized" ""))
        :style "caption")
       (jetpacs-text-input
        (jetpacs-wire-id "jpfl-meta" (concat cur-id ":title"))
        :label "Dialog / Sheet Title"
        :value (or (plist-get draft :title) "")
        :on-change (jetpacs-form-lab--action
                    "jpforms.form-meta" :digest digest :key "title"))
       (jetpacs-text-input
        (jetpacs-wire-id "jpfl-meta" (concat cur-id ":subtitle"))
        :label "Subtitle (optional)"
        :value (or (plist-get draft :subtitle) "")
        :on-change (jetpacs-form-lab--action
                    "jpforms.form-meta" :digest digest :key "subtitle"))
       (jetpacs-text-input
        (jetpacs-wire-id "jpfl-meta" (concat cur-id ":submit"))
        :label "Submit Button Label"
        :value (or (plist-get draft :submit-label) "Save")
        :on-change (jetpacs-form-lab--action
                    "jpforms.form-meta" :digest digest :key "submit-label"))
       (jetpacs-dropdown
        (jetpacs-wire-id "jpfl-meta" (concat cur-id ":style"))
        (list (jetpacs-enum-option "Centered Dialog" "dialog")
              (jetpacs-enum-option "Bottom Sheet" "sheet")
              (jetpacs-enum-option "Full-Screen Sheet" "sheet_full"))
        :value (or (plist-get draft :style) "dialog")
        :label "Presentation Style"
        :on-change (jetpacs-form-lab--action
                    "jpforms.form-meta" :digest digest :key "style"))
       (apply #'jetpacs-flow-row
              (delq nil
                    (list
                     (jetpacs-button
                      (if preset-p "Save Preset Override" "Save User Form")
                      (jetpacs-form-lab--action "jpforms.save" :digest digest)
                      :variant "filled")
                     (jetpacs-button
                      "Test Live Dialog"
                      (jetpacs-form-lab--action "jpforms.test-live")
                      :variant "tonal")
                     (when (and preset-p overridden-p)
                       (jetpacs-button
                        "Reset to Default Preset"
                        (jetpacs-form-lab--action "jpforms.reset-preset")
                        :variant "outlined"))
                     (unless preset-p
                       (jetpacs-button
                        "Delete User Form"
                        (jetpacs-form-lab--action "jpforms.delete-user-form")
                        :variant "text"))
                     :spacing 8 :run-spacing 8)))))
     (jetpacs-component-panel
      "CREATE OR CLONE USER FORM"
      (list
       (jetpacs-text-input
        "jpfl-new-id"
        :label "New Form ID"
        :value jetpacs-form-lab--new-form-id
        :on-change (jetpacs-form-lab--action "jpforms.scratch" :slot "new-id"))
       (jetpacs-text-input
        "jpfl-new-title"
        :label "New Form Title"
        :value jetpacs-form-lab--new-form-title
        :on-change (jetpacs-form-lab--action "jpforms.scratch" :slot "new-title"))
       (jetpacs-row
        (jetpacs-button
         "Clone Current Draft"
         (jetpacs-form-lab--action "jpforms.clone")
         :variant "tonal")
        (jetpacs-button
         "New Blank Form"
         (jetpacs-form-lab--action "jpforms.new-blank")
         :variant "outlined")
        :spacing 8)))
     (jetpacs-component-panel
      (format "REGISTERED PRESETS (%d)" (length presets))
      (mapcar
       (lambda (p)
         (let* ((pid (plist-get p :id))
                (active (equal pid cur-id))
                (ov (jetpacs-form-lab--overridden-p pid)))
           (jetpacs-card
            (jetpacs-row
             (jetpacs-with-attrs
              (jetpacs-column
               (jetpacs-text (plist-get p :title)
                             :style "body"
                             :font-weight (if active "bold" "normal"))
               (jetpacs-text
                (format "%s · %d fields · %s%s"
                        pid
                        (length (plist-get p :fields))
                        (or (plist-get p :style) "dialog")
                        (if ov " · CUSTOMIZED" ""))
                :style "caption"
                :color (if ov "primary" "on_surface_variant"))
               :spacing 2)
              :weight 1)
             (jetpacs-button
              (if active "Selected" "Edit")
              (jetpacs-form-lab--action "jpforms.select-form" :id pid)
              :variant (if active "tonal" "text"))
             :spacing 8 :align "center"))))
       presets))
     (jetpacs-component-panel
      (format "USER FORMS (%d)" (length user-forms))
      (if (null user-forms)
          (list (jetpacs-text "No standalone user forms saved yet."
                              :style "caption"))
        (mapcar
         (lambda (uf)
           (let* ((uid (plist-get uf :id))
                  (active (equal uid cur-id)))
             (jetpacs-card
              (jetpacs-row
               (jetpacs-with-attrs
                (jetpacs-column
                 (jetpacs-text (plist-get uf :title) :style "body")
                 (jetpacs-text (format "%s · %d fields"
                                       uid (length (plist-get uf :fields)))
                               :style "caption")
                 :spacing 2)
                :weight 1)
               (jetpacs-button
                (if active "Selected" "Edit")
                (jetpacs-form-lab--action "jpforms.select-form" :id uid)
                :variant (if active "tonal" "text"))
               :spacing 8 :align "center"))))
         user-forms))))))

(defun jetpacs-form-lab--field-summary (field)
  "Build compact summary string for FIELD disclosure header."
  (let ((parts (list (or (plist-get field :type) "text"))))
    (when (plist-get field :required) (push "required" parts))
    (when (plist-get field :hidden) (push "hidden" parts))
    (when (plist-get field :advanced) (push "more-drawer" parts))
    (when-let* ((op (plist-get field :org-property)))
      (push (format ":PROPERTIES: %s" op) parts))
    (when-let* ((w (plist-get field :when)))
      (push (format "when %s" (plist-get w :field)) parts))
    (string-join (nreverse parts) " · ")))

(defun jetpacs-form-lab--fields-section ()
  "Render field ordering, quick flags, and the Add Custom Field panel."
  (let* ((draft (jetpacs-form-lab--ensure-draft))
         (digest (jetpacs-form-lab--digest))
         (cur-id (plist-get draft :id))
         (preset (jetpacs-forms-preset cur-id))
         (preset-fids (and preset
                           (mapcar (lambda (f) (plist-get f :id))
                                   (plist-get preset :fields))))
         (fields (plist-get draft :fields))
         (total (length fields))
         (idx -1))
    (append
     (list
      (jetpacs-component-panel
       (format "FIELDS IN %s (%d)" (upcase cur-id) total)
       (mapcar
        (lambda (f)
          (cl-incf idx)
          (let* ((fid (plist-get f :id))
                 (from-preset (member fid preset-fids))
                 (focused (equal fid jetpacs-form-lab--selected-field-id)))
            (jetpacs-collapsible
             (jetpacs-wire-id "jpfl-fld" (concat cur-id ":" fid))
             (jetpacs-column
              (jetpacs-text (format "%d. %s (%s)"
                                    (1+ idx)
                                    (or (plist-get f :label) fid)
                                    fid)
                            :style "body")
              (jetpacs-text (jetpacs-form-lab--field-summary f)
                            :style "caption"
                            :color "on_surface_variant")
              :spacing 2)
             (apply #'jetpacs-flow-row
                    (delq nil
                          (list
                           (jetpacs-button
                            "Inspect & Configure"
                            (jetpacs-form-lab--action "jpforms.inspect-field" :field fid)
                            :variant "filled")
                           (when (> idx 0)
                             (jetpacs-button
                              "Move Up"
                              (jetpacs-form-lab--action
                               "jpforms.move-field" :digest digest :field fid :dir -1)
                              :variant "tonal"))
                           (when (< idx (1- total))
                             (jetpacs-button
                              "Move Down"
                              (jetpacs-form-lab--action
                               "jpforms.move-field" :digest digest :field fid :dir 1)
                              :variant "tonal"))
                           (jetpacs-button
                            (if (plist-get f :required) "Make Optional" "Make Required")
                            (jetpacs-form-lab--action
                             "jpforms.toggle-field" :digest digest :field fid :flag "required")
                            :variant "outlined")
                           (jetpacs-button
                            (if (plist-get f :advanced) "Promote to Main" "Move to More")
                            (jetpacs-form-lab--action
                             "jpforms.toggle-field" :digest digest :field fid :flag "advanced")
                            :variant "outlined")
                           (jetpacs-button
                            (if (plist-get f :hidden) "Unhide" "Hide")
                            (jetpacs-form-lab--action
                             "jpforms.toggle-field" :digest digest :field fid :flag "hidden")
                            :variant "text")
                           (unless from-preset
                             (jetpacs-button
                              "Delete Field"
                              (jetpacs-form-lab--action
                               "jpforms.delete-field" :digest digest :field fid)
                              :variant "text"))
                           :spacing 8 :run-spacing 8)))
             :collapsed (if focused :json-false t))))
        fields))
      (jetpacs-component-panel
       "ADD CUSTOM FIELD"
       (list
        (jetpacs-text
         "Add typed fields to any preset or user form. Setting an Org Property automatically reads and writes that :PROPERTIES: drawer entry on Org headings."
         :style "caption")
        (jetpacs-text-input
         "jpfl-add-id"
         :label "Field ID (slug)"
         :value jetpacs-form-lab--add-field-id
         :on-change (jetpacs-form-lab--action "jpforms.scratch" :slot "add-id"))
        (jetpacs-text-input
         "jpfl-add-label"
         :label "Field Label"
         :value jetpacs-form-lab--add-field-label
         :on-change (jetpacs-form-lab--action "jpforms.scratch" :slot "add-label"))
        (jetpacs-dropdown
         "jpfl-add-type"
         (mapcar (lambda (tname) (jetpacs-enum-option tname tname))
                 (jetpacs-forms-available-types))
         :value jetpacs-form-lab--add-field-type
         :label "Field Type"
         :on-change (jetpacs-form-lab--action "jpforms.scratch" :slot "add-type"))
        (jetpacs-text-input
         "jpfl-add-org-prop"
         :label "Org :PROPERTIES: Drawer Key (optional, e.g. STEAM_ID)"
         :value jetpacs-form-lab--add-field-org-prop
         :on-change (jetpacs-form-lab--action "jpforms.scratch" :slot "add-org-prop"))
        (jetpacs-button
         "Add Field to Draft"
         (jetpacs-form-lab--action "jpforms.add-field" :digest digest)
         :variant "filled")))))))

(defun jetpacs-form-lab--inspector-section ()
  "Render deep property inspector for `jetpacs-form-lab--selected-field-id'."
  (let* ((draft (jetpacs-form-lab--ensure-draft))
         (digest (jetpacs-form-lab--digest))
         (fields (plist-get draft :fields))
         (field (or (cl-find jetpacs-form-lab--selected-field-id fields
                             :key (lambda (f) (plist-get f :id))
                             :test #'equal)
                    (car fields)))
         (fid (plist-get field :id))
         (other-fids (cl-remove fid (mapcar (lambda (f) (plist-get f :id)) fields)
                                :test #'equal))
         (when-clause (plist-get field :when))
         (when-dep (or (plist-get when-clause :field) ""))
         (when-op (cond ((plist-member when-clause :neq) "neq")
                        ((plist-member when-clause :truthy) "truthy")
                        (t "eq")))
         (when-val (cond ((plist-member when-clause :eq)
                          (format "%s" (plist-get when-clause :eq)))
                         ((plist-member when-clause :neq)
                          (format "%s" (plist-get when-clause :neq)))
                         (t "")))
         (wkey (lambda (prop)
                 (jetpacs-wire-id "jpfl-ins"
                                  (concat (plist-get draft :id) ":" fid ":" prop)))))
    (list
     (jetpacs-component-panel
      "SELECT FIELD TO INSPECT"
      (list
       (jetpacs-dropdown
        "jpfl-ins-picker"
        (mapcar (lambda (f)
                  (jetpacs-enum-option
                   (format "%s (%s)" (or (plist-get f :label) (plist-get f :id))
                           (plist-get f :id))
                   (plist-get f :id)))
                fields)
        :value fid
        :label "Editing Field"
        :on-change (jetpacs-form-lab--action "jpforms.select-field"))))
     (jetpacs-component-panel
      (format "FIELD PROPERTIES · %s" fid)
      (list
       (jetpacs-dropdown
        (funcall wkey "type")
        (mapcar (lambda (tname) (jetpacs-enum-option tname tname))
                (jetpacs-forms-available-types))
        :value (or (plist-get field :type) "text")
        :label "Field Type"
        :on-change (jetpacs-form-lab--action
                    "jpforms.field-prop" :digest digest :field fid :prop "type"))
       (jetpacs-text-input
        (funcall wkey "label")
        :label "Label"
        :value (or (plist-get field :label) "")
        :on-change (jetpacs-form-lab--action
                    "jpforms.field-prop" :digest digest :field fid :prop "label"))
       (jetpacs-text-input
        (funcall wkey "default")
        :label "Default Value"
        :value (if (plist-get field :default)
                   (format "%s" (plist-get field :default))
                 "")
        :on-change (jetpacs-form-lab--action
                    "jpforms.field-prop" :digest digest :field fid :prop "default"))
       (jetpacs-text-input
        (funcall wkey "hint")
        :label "Placeholder / Hint"
        :value (or (plist-get field :hint) "")
        :on-change (jetpacs-form-lab--action
                    "jpforms.field-prop" :digest digest :field fid :prop "hint"))
       (jetpacs-text-input
        (funcall wkey "help")
        :label "Helper Text (:help)"
        :value (or (plist-get field :help) "")
        :on-change (jetpacs-form-lab--action
                    "jpforms.field-prop" :digest digest :field fid :prop "help"))
       (jetpacs-text-input
        (funcall wkey "org-property")
        :label "Org :PROPERTIES: Drawer Key"
        :value (or (plist-get field :org-property) "")
        :on-change (jetpacs-form-lab--action
                    "jpforms.field-prop" :digest digest :field fid :prop "org-property"))
       (jetpacs-row
        (jetpacs-with-attrs
         (jetpacs-text-input
          (funcall wkey "prefix")
          :label "Prefix"
          :value (or (plist-get field :prefix) "")
          :on-change (jetpacs-form-lab--action
                      "jpforms.field-prop" :digest digest :field fid :prop "prefix"))
         :weight 1)
        (jetpacs-with-attrs
         (jetpacs-text-input
          (funcall wkey "unit")
          :label "Unit / Suffix"
          :value (or (plist-get field :unit) (plist-get field :suffix) "")
          :on-change (jetpacs-form-lab--action
                      "jpforms.field-prop" :digest digest :field fid :prop "unit"))
         :weight 1)
        :spacing 8)
       (jetpacs-row
        (jetpacs-with-attrs
         (jetpacs-text-input
          (funcall wkey "min")
          :label "Min"
          :keyboard "decimal"
          :value (if (numberp (plist-get field :min))
                     (number-to-string (plist-get field :min))
                   "")
          :on-change (jetpacs-form-lab--action
                      "jpforms.field-prop" :digest digest :field fid :prop "min"))
         :weight 1)
        (jetpacs-with-attrs
         (jetpacs-text-input
          (funcall wkey "max")
          :label "Max"
          :keyboard "decimal"
          :value (if (numberp (plist-get field :max))
                     (number-to-string (plist-get field :max))
                   "")
          :on-change (jetpacs-form-lab--action
                      "jpforms.field-prop" :digest digest :field fid :prop "max"))
         :weight 1)
        (jetpacs-with-attrs
         (jetpacs-text-input
          (funcall wkey "step")
          :label "Step"
          :keyboard "decimal"
          :value (if (numberp (plist-get field :step))
                     (number-to-string (plist-get field :step))
                   "")
          :on-change (jetpacs-form-lab--action
                      "jpforms.field-prop" :digest digest :field fid :prop "step"))
         :weight 1)
        :spacing 8)
       (jetpacs-text-input
        (funcall wkey "pattern")
        :label "Validation Regexp (:pattern)"
        :value (or (plist-get field :pattern) "")
        :on-change (jetpacs-form-lab--action
                    "jpforms.field-prop" :digest digest :field fid :prop "pattern"))
       (jetpacs-text-input
        (funcall wkey "options")
        :label "Options / Swatches (one `value | label | #hex' per line)"
        :single-line :json-false
        :min-lines 3
        :value (jetpacs-form-lab--options-to-text (plist-get field :options))
        :on-change (jetpacs-form-lab--action
                    "jpforms.field-prop" :digest digest :field fid :prop "options"))))
     (jetpacs-component-panel
      "CONDITIONAL VISIBILITY (:WHEN)"
      (if (null other-fids)
          (list (jetpacs-text "Add at least two fields to configure conditional visibility."
                              :style "caption"))
        (list
         (jetpacs-dropdown
          (funcall wkey "when-dep")
          (cons (jetpacs-enum-option "Always visible" "")
                (mapcar (lambda (id) (jetpacs-enum-option id id)) other-fids))
          :value when-dep
          :label "Show Only When Field"
          :on-change (jetpacs-form-lab--action
                      "jpforms.field-when" :digest digest :field fid :part "dep"))
         (jetpacs-dropdown
          (funcall wkey "when-op")
          (list (jetpacs-enum-option "Equals (:eq)" "eq")
                (jetpacs-enum-option "Does not equal (:neq)" "neq")
                (jetpacs-enum-option "Is non-empty / checked (:truthy)" "truthy"))
          :value when-op
          :label "Condition"
          :on-change (jetpacs-form-lab--action
                      "jpforms.field-when" :digest digest :field fid :part "op"))
         (jetpacs-text-input
          (funcall wkey "when-val")
          :label "Comparison Value"
          :value when-val
          :on-change (jetpacs-form-lab--action
                      "jpforms.field-when" :digest digest :field fid :part "val"))))))))

(defun jetpacs-form-lab--preview-section ()
  "Render inline live preview plus real modal Dialog / Sheet dry-run tester."
  (let ((draft (jetpacs-form-lab--ensure-draft)))
    (append
     (list
      (jetpacs-component-panel
       "INTERACTIVE DRY-RUN TESTER"
       (append
        (list
         (jetpacs-text
          (format "Launch `%s' in its configured `%s' container to test non-destructive error re-shows, `:when' conditional fields, and typed coercion."
                  (plist-get draft :title)
                  (or (plist-get draft :style) "dialog"))
          :style "caption")
         (jetpacs-button
          (format "Open Live %s"
                  (pcase (plist-get draft :style)
                    ("sheet" "Bottom Sheet")
                    ("sheet_full" "Full-Screen Sheet")
                    (_ "Dialog")))
          (jetpacs-form-lab--action "jpforms.test-live")
          :variant "filled"))
        (when jetpacs-form-lab--last-test-result
          (list
           (jetpacs-text "Last Validated Submission:" :style "label")
           (jetpacs-card
            (jetpacs-text jetpacs-form-lab--last-test-result :style "mono")))))))
     (list
      (jetpacs-component-panel
       "INLINE SURFACE PREVIEW"
       (list (jetpacs-forms-render-preview draft)))))))

(defun jetpacs-form-lab--source-section ()
  "Render the inert canonical plist editor for the active form draft."
  (let ((source (jetpacs-authoring-print
                 (jetpacs-form-lab--ensure-draft) (* 256 1024))))
    (list
     (jetpacs-component-panel
      "INERT FORM SCHEMA (:SCHEMA-VERSION 1)"
      (list
       (jetpacs-text
        "Edit the form plist directly. Saving parses via `jetpacs-authoring-read-one' and validates against the closed `jetpacs-forms' schema; no Lisp form is ever evaluated."
        :style "caption")
       (jetpacs-editor
        "jpfl-source-editor"
        :value source
        :syntax "elisp"
        :line-numbers t
        :on-save (jetpacs-form-lab--action
                  "jpforms.source" :digest (jetpacs-form-lab--digest))))))))

;;;; Screen Composition

(defun jetpacs-form-lab--section-tabs ()
  "Render top navigation tabs for Form Lab."
  (let ((tabs (mapcar (lambda (cell)
                        (jetpacs-component-tab (car cell) (cdr cell)))
                      jetpacs-form-lab--sections)))
    (jetpacs-component-scope
     (list
      (jetpacs-component-tabs
       "jpforms-sections" tabs jetpacs-form-lab--section
       (jetpacs-form-lab--action "jpforms.section")
       :scrollable t)))))

(defun jetpacs-form-lab--screen (back)
  "Build the Jetpacs Form Lab screen with BACK navigation."
  (let* ((draft (jetpacs-form-lab--ensure-draft))
         (status-node
          (if jetpacs-form-lab--draft-error
              (jetpacs-component-panel
               "EDIT REJECTED"
               (list (jetpacs-text jetpacs-form-lab--draft-error :color "error")))
            (jetpacs-text
             (format "Editing %s (%s) · %d fields · style: %s"
                     (plist-get draft :title)
                     (plist-get draft :id)
                     (length (plist-get draft :fields))
                     (or (plist-get draft :style) "dialog"))
             :style "caption")))
         (body-nodes
          (pcase jetpacs-form-lab--section
            ("forms" (jetpacs-form-lab--forms-section))
            ("fields" (jetpacs-form-lab--fields-section))
            ("inspector" (jetpacs-form-lab--inspector-section))
            ("preview" (jetpacs-form-lab--preview-section))
            ("source" (jetpacs-form-lab--source-section))
            (_ (jetpacs-form-lab--forms-section)))))
    (jetpacs-chrome-screen
     jetpacs-form-lab-title
     (apply #'jetpacs-lazy-column
            (append (list (jetpacs-form-lab--section-tabs) status-node)
                    body-nodes
                    (list :spacing 12 :content-padding 12)))
     :back back)))

(defun jetpacs-form-lab--dock-items (surface)
  "Return Form Lab dock destination for SURFACE."
  (let ((home (jetpacs-shell-surface-for jetpacs-form-lab-owner)))
    (list (list :label jetpacs-form-lab-title
                :icon "tune"
                :on-tap (jetpacs-shell-open-surface-action home)
                :selected (equal surface home)))))

;;;; Action Handlers

(defun jetpacs-form-lab--on-section (args params)
  "Switch active Form Lab tab according to ARGS in PARAMS."
  (when (jetpacs-form-lab--live-p params)
    (let ((val (plist-get args :value)))
      (when (rassoc val jetpacs-form-lab--sections)
        (setq jetpacs-form-lab--section val)
        (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-select-form (args params)
  "Load preset or user form `:id' from ARGS into Form Lab on PARAMS."
  (when (jetpacs-form-lab--live-p params)
    (condition-case err
        (let* ((id (plist-get args :id))
               (resolved (jetpacs-forms-resolve id)))
          (setq jetpacs-form-lab--selected-id id
                jetpacs-form-lab--draft (jetpacs-form-lab--clean-copy resolved)
                jetpacs-form-lab--draft-error nil
                jetpacs-form-lab--last-test-result nil)
          (jetpacs-form-lab--refresh params))
      (error (jetpacs-form-lab--set-error err)
             (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-form-meta (args params)
  "Update top-level form metadata from ARGS and refresh PARAMS."
  (when (and (jetpacs-form-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-form-lab--digest)))
    (condition-case err
        (let* ((draft (jetpacs-form-lab--clean-copy (jetpacs-form-lab--ensure-draft)))
               (key (plist-get args :key))
               (val (or (plist-get args :value) "")))
          (pcase key
            ("title" (setq draft (plist-put draft :title val)))
            ("subtitle" (setq draft (plist-put draft :subtitle
                                               (if (string-empty-p (string-trim val))
                                                   nil val))))
            ("submit-label" (setq draft (plist-put draft :submit-label val)))
            ("style" (setq draft (plist-put draft :style val))))
          (jetpacs-form-lab--commit-draft draft)
          (jetpacs-form-lab--refresh params))
      (error (jetpacs-form-lab--set-error err)
             (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-save (args params)
  "Persist active draft verified by ARGS and refresh PARAMS."
  (when (and (jetpacs-form-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-form-lab--digest)))
    (condition-case err
        (let* ((draft (jetpacs-form-lab--ensure-draft))
               (id (plist-get draft :id)))
          (if (jetpacs-form-lab--preset-p id)
              (progn
                (jetpacs-forms-save-override id draft)
                (jetpacs-shell-notify "Saved preset override" "app:jpforms"))
            (jetpacs-forms-save-user-form draft)
            (jetpacs-shell-notify "Saved user form" "app:jpforms"))
          (setq jetpacs-form-lab--draft-error nil)
          (jetpacs-form-lab--refresh params))
      (error (jetpacs-form-lab--set-error err)
             (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-reset-preset (_args params)
  "Clear saved override for the active preset and refresh PARAMS."
  (when (jetpacs-form-lab--live-p params)
    (let ((id jetpacs-form-lab--selected-id))
      (when (jetpacs-form-lab--preset-p id)
        (jetpacs-forms-reset-override id)
        (setq jetpacs-form-lab--draft
              (jetpacs-form-lab--clean-copy (jetpacs-forms-preset id))
              jetpacs-form-lab--draft-error nil)
        (jetpacs-shell-notify "Reset to default preset" "app:jpforms")
        (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-delete-user-form (_args params)
  "Delete active standalone user form and refresh PARAMS."
  (when (jetpacs-form-lab--live-p params)
    (let ((id jetpacs-form-lab--selected-id))
      (unless (jetpacs-form-lab--preset-p id)
        (jetpacs-forms-delete-user-form id)
        (setq jetpacs-form-lab--selected-id "jetpacs:showcase.capture"
              jetpacs-form-lab--draft nil
              jetpacs-form-lab--draft-error nil)
        (jetpacs-shell-notify "Deleted user form" "app:jpforms")
        (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-scratch (args params)
  "Update process-local scratch fields from ARGS when PARAMS is live."
  (when (jetpacs-form-lab--live-p params)
    (let ((slot (plist-get args :slot))
          (val (or (plist-get args :value) "")))
      (pcase slot
        ("new-id" (setq jetpacs-form-lab--new-form-id (string-trim val)))
        ("new-title" (setq jetpacs-form-lab--new-form-title val))
        ("add-id" (setq jetpacs-form-lab--add-field-id (string-trim val)))
        ("add-label" (setq jetpacs-form-lab--add-field-label val))
        ("add-type" (setq jetpacs-form-lab--add-field-type val))
        ("add-org-prop" (setq jetpacs-form-lab--add-field-org-prop (string-trim val)))))))

(defun jetpacs-form-lab--on-clone (_args params)
  "Clone the active draft into a standalone user form and refresh PARAMS."
  (when (jetpacs-form-lab--live-p params)
    (condition-case err
        (let* ((new-id (string-trim jetpacs-form-lab--new-form-id))
               (new-title (string-trim jetpacs-form-lab--new-form-title))
               (clone (jetpacs-form-lab--clean-copy (jetpacs-form-lab--ensure-draft))))
          (when (jetpacs-form-lab--preset-p new-id)
            (error "Choose an ID not already owned by a code preset"))
          (setq clone (plist-put clone :id new-id))
          (setq clone (plist-put clone :owner "user"))
          (setq clone (plist-put clone :title (if (string-empty-p new-title) new-id new-title)))
          (jetpacs-forms-save-user-form clone)
          (setq jetpacs-form-lab--selected-id new-id
                jetpacs-form-lab--draft clone
                jetpacs-form-lab--draft-error nil)
          (jetpacs-shell-notify "Cloned as user form" "app:jpforms")
          (jetpacs-form-lab--refresh params))
      (error (jetpacs-form-lab--set-error err)
             (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-new-blank (_args params)
  "Create a new standalone user form with one starter field and refresh PARAMS."
  (when (jetpacs-form-lab--live-p params)
    (condition-case err
        (let* ((new-id (string-trim jetpacs-form-lab--new-form-id))
               (new-title (string-trim jetpacs-form-lab--new-form-title))
               (blank (list :schema-version 1
                            :id new-id
                            :owner "user"
                            :title (if (string-empty-p new-title) "New Form" new-title)
                            :style "dialog"
                            :submit-label "Save"
                            :fields (list (list :id "title"
                                                :type "text"
                                                :label "Title"
                                                :required t)))))
          (when (jetpacs-form-lab--preset-p new-id)
            (error "Choose an ID not already owned by a code preset"))
          (jetpacs-forms-save-user-form blank)
          (setq jetpacs-form-lab--selected-id new-id
                jetpacs-form-lab--draft blank
                jetpacs-form-lab--selected-field-id "title"
                jetpacs-form-lab--draft-error nil)
          (jetpacs-shell-notify "Created user form" "app:jpforms")
          (jetpacs-form-lab--refresh params))
      (error (jetpacs-form-lab--set-error err)
             (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-inspect-field (args params)
  "Focus `:field' from ARGS, switch to Inspector, and refresh PARAMS."
  (when (jetpacs-form-lab--live-p params)
    (setq jetpacs-form-lab--selected-field-id (plist-get args :field)
          jetpacs-form-lab--section "inspector")
    (jetpacs-form-lab--refresh params)))

(defun jetpacs-form-lab--on-select-field (args params)
  "Select `:value' field ID from ARGS in Inspector and refresh PARAMS."
  (when (jetpacs-form-lab--live-p params)
    (setq jetpacs-form-lab--selected-field-id (plist-get args :value))
    (jetpacs-form-lab--refresh params)))

(defun jetpacs-form-lab--on-move-field (args params)
  "Move `:field' up or down per ARGS and refresh PARAMS."
  (when (and (jetpacs-form-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-form-lab--digest)))
    (let* ((draft (jetpacs-form-lab--clean-copy (jetpacs-form-lab--ensure-draft)))
           (vec (vconcat (plist-get draft :fields)))
           (fid (plist-get args :field))
           (dir (plist-get args :dir))
           (pos (cl-position fid vec :key (lambda (f) (plist-get f :id))
                             :test #'equal))
           (target (and pos (+ pos dir))))
      (when (and pos target (<= 0 target (1- (length vec))))
        (cl-rotatef (aref vec pos) (aref vec target))
        (jetpacs-form-lab--commit-draft (plist-put draft :fields (append vec nil)))
        (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-toggle-field (args params)
  "Toggle boolean `:flag' on `:field' from ARGS and refresh PARAMS."
  (when (and (jetpacs-form-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-form-lab--digest)))
    (condition-case err
        (let ((fid (plist-get args :field))
              (kw (intern (concat ":" (plist-get args :flag)))))
          (jetpacs-form-lab--update-field
           fid
           (lambda (f) (plist-put f kw (not (plist-get f kw)))))
          (jetpacs-form-lab--refresh params))
      (error (jetpacs-form-lab--set-error err)
             (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-delete-field (args params)
  "Remove non-preset `:field' in ARGS from draft and refresh PARAMS."
  (when (and (jetpacs-form-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-form-lab--digest)))
    (condition-case err
        (let* ((draft (jetpacs-form-lab--clean-copy (jetpacs-form-lab--ensure-draft)))
               (fid (plist-get args :field))
               (rem (cl-remove fid (plist-get draft :fields)
                               :key (lambda (f) (plist-get f :id))
                               :test #'equal)))
          (jetpacs-form-lab--commit-draft (plist-put draft :fields rem))
          (jetpacs-form-lab--refresh params))
      (error (jetpacs-form-lab--set-error err)
             (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-add-field (args params)
  "Append a new custom field verified by ARGS and refresh PARAMS."
  (when (and (jetpacs-form-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-form-lab--digest)))
    (condition-case err
        (let* ((draft (jetpacs-form-lab--clean-copy (jetpacs-form-lab--ensure-draft)))
               (fid (string-trim jetpacs-form-lab--add-field-id))
               (lbl (string-trim jetpacs-form-lab--add-field-label))
               (type jetpacs-form-lab--add-field-type)
               (oprop (string-trim jetpacs-form-lab--add-field-org-prop))
               (new-field
                (append
                 (list :id fid
                       :type type
                       :label (if (string-empty-p lbl) fid lbl))
                 (when (member type '("select" "segmented" "color"))
                   (list :options
                         (if (equal type "color")
                             '((:value "teal" :color "#00897B" :label "Teal")
                               (:value "amber" :color "#FFB300" :label "Amber"))
                           '((:value "one" :label "Option 1")
                             (:value "two" :label "Option 2")))))
                 (unless (string-empty-p oprop)
                   (list :org-property (upcase oprop))))))
          (jetpacs-form-lab--commit-draft
           (plist-put draft :fields (append (plist-get draft :fields)
                                            (list new-field))))
          (setq jetpacs-form-lab--selected-field-id fid)
          (jetpacs-shell-notify (format "Added field %s" fid) "app:jpforms")
          (jetpacs-form-lab--refresh params))
      (error (jetpacs-form-lab--set-error err)
             (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-field-prop (args params)
  "Apply Inspector property edit in ARGS to `:field' and refresh PARAMS."
  (when (and (jetpacs-form-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-form-lab--digest)))
    (condition-case err
        (let ((fid (plist-get args :field))
              (prop (plist-get args :prop))
              (val (or (plist-get args :value) "")))
          (jetpacs-form-lab--update-field
           fid
           (lambda (f)
             (pcase prop
               ("type" (plist-put f :type val))
               ("label" (plist-put f :label val))
               ("default"
                (plist-put f :default (if (string-empty-p val) nil val)))
               ("hint"
                (plist-put f :hint (if (string-empty-p val) nil val)))
               ("help"
                (plist-put f :help (if (string-empty-p val) nil val)))
               ("org-property"
                (plist-put f :org-property
                           (if (string-empty-p (string-trim val))
                               nil
                             (upcase (string-trim val)))))
               ("prefix"
                (plist-put f :prefix (if (string-empty-p val) nil val)))
               ("unit"
                (plist-put f :unit (if (string-empty-p val) nil val)))
               ((or "min" "max" "step")
                (let ((kw (intern (concat ":" prop)))
                      (trimmed (string-trim val)))
                  (if (string-empty-p trimmed)
                      (plist-put f kw nil)
                    (unless (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\'" trimmed)
                      (error "%s must be numeric" prop))
                    (plist-put f kw (string-to-number trimmed)))))
               ("pattern"
                (plist-put f :pattern (if (string-empty-p val) nil val)))
               ("options"
                (let ((parsed (jetpacs-form-lab--text-to-options val)))
                  (plist-put f :options parsed)))
               (_ f))))
          (jetpacs-form-lab--refresh params))
      (error (jetpacs-form-lab--set-error err)
             (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-field-when (args params)
  "Update `:when' conditional rule on `:field' from ARGS and refresh PARAMS."
  (when (and (jetpacs-form-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-form-lab--digest)))
    (condition-case err
        (let ((fid (plist-get args :field))
              (part (plist-get args :part))
              (val (or (plist-get args :value) "")))
          (jetpacs-form-lab--update-field
           fid
           (lambda (f)
             (let* ((cur (plist-get f :when))
                    (dep (if (equal part "dep") val (or (plist-get cur :field) "")))
                    (op (if (equal part "op")
                            val
                          (cond ((plist-member cur :neq) "neq")
                                ((plist-member cur :truthy) "truthy")
                                (t "eq"))))
                    (cmp (if (equal part "val")
                             val
                           (cond ((plist-member cur :eq)
                                  (format "%s" (plist-get cur :eq)))
                                 ((plist-member cur :neq)
                                  (format "%s" (plist-get cur :neq)))
                                 (t "")))))
               (if (string-empty-p dep)
                   (plist-put f :when nil)
                 (plist-put
                  f :when
                  (pcase op
                    ("neq" (list :field dep :neq cmp))
                    ("truthy" (list :field dep :truthy t))
                    (_ (list :field dep :eq cmp))))))))
          (jetpacs-form-lab--refresh params))
      (error (jetpacs-form-lab--set-error err)
             (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-source (args params)
  "Validate and apply inert plist source in ARGS and refresh PARAMS."
  (when (and (jetpacs-form-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-form-lab--digest)))
    (condition-case err
        (let ((parsed (jetpacs-form-lab-parse-source (plist-get args :value))))
          (setq jetpacs-form-lab--selected-id (plist-get parsed :id)
                jetpacs-form-lab--draft (jetpacs-form-lab--clean-copy parsed)
                jetpacs-form-lab--draft-error nil)
          (jetpacs-shell-notify "Source validated and applied" "app:jpforms")
          (jetpacs-form-lab--refresh params))
      (error (jetpacs-form-lab--set-error err)
             (jetpacs-form-lab--refresh params)))))

(defun jetpacs-form-lab--on-test-live (_args params)
  "Launch the current draft in a real modal Dialog or Sheet dry run on PARAMS."
  (when (jetpacs-form-lab--live-p params)
    (let ((draft (jetpacs-form-lab--ensure-draft)))
      (jetpacs-flow-continue
       (lambda ()
         (jetpacs-forms-open
          draft
          :owner jetpacs-form-lab-owner
          :params params
          :on-submit
          (lambda (validated open-params)
            (setq jetpacs-form-lab--last-test-result
                  (jetpacs-authoring-print validated 65536)
                  jetpacs-form-lab--section "preview")
            (jetpacs-shell-notify "Dry-run validated ✓" "app:jpforms")
            (jetpacs-form-lab--refresh open-params))))))))

;;;; Registration & Lifecycle

(defconst jetpacs-form-lab--verbs
  '("jpforms.section" "jpforms.select-form" "jpforms.form-meta"
    "jpforms.save" "jpforms.reset-preset" "jpforms.delete-user-form"
    "jpforms.scratch" "jpforms.clone" "jpforms.new-blank"
    "jpforms.inspect-field" "jpforms.select-field" "jpforms.move-field"
    "jpforms.toggle-field" "jpforms.delete-field" "jpforms.add-field"
    "jpforms.field-prop" "jpforms.field-when" "jpforms.source"
    "jpforms.test-live")
  "Wire actions owned by `jetpacs-form-lab'.")

(defun jetpacs-form-lab-register ()
  "Register Form Lab starter preset, actions, surface, and app identity."
  (jetpacs-forms-register-preset jetpacs-form-lab--starter-preset)
  (with-jetpacs-owner jetpacs-form-lab-owner
    (jetpacs-defaction
     "jpforms.section" #'jetpacs-form-lab--on-section
     :args '((:name value :type "text" :required t))
     :doc "Switch active Jetpacs Form Lab section tab")
    (jetpacs-defaction
     "jpforms.select-form" #'jetpacs-form-lab--on-select-form
     :args '((:name id :type "text" :required t))
     :doc "Load a registered preset or user form into Form Lab")
    (jetpacs-defaction
     "jpforms.form-meta" #'jetpacs-form-lab--on-form-meta
     :args '((:name digest :type "text" :required t)
             (:name key :type "text" :required t)
             (:name value :type "text" :required t))
     :doc "Update form-level title, subtitle, submit label, or dialog style")
    (jetpacs-defaction
     "jpforms.save" #'jetpacs-form-lab--on-save
     :args '((:name digest :type "text" :required t))
     :doc "Save the active Form Lab draft as an override or user form")
    (jetpacs-defaction
     "jpforms.reset-preset" #'jetpacs-form-lab--on-reset-preset
     :doc "Reset the selected preset form to its default definition")
    (jetpacs-defaction
     "jpforms.delete-user-form" #'jetpacs-form-lab--on-delete-user-form
     :doc "Delete the selected standalone user form")
    (jetpacs-defaction
     "jpforms.scratch" #'jetpacs-form-lab--on-scratch
     :args '((:name slot :type "text" :required t)
             (:name value :type "text" :required t))
     :doc "Update process-local scratch inputs in Form Lab")
    (jetpacs-defaction
     "jpforms.clone" #'jetpacs-form-lab--on-clone
     :doc "Clone the current Form Lab draft into a standalone user form")
    (jetpacs-defaction
     "jpforms.new-blank" #'jetpacs-form-lab--on-new-blank
     :doc "Create a new standalone user form")
    (jetpacs-defaction
     "jpforms.inspect-field" #'jetpacs-form-lab--on-inspect-field
     :args '((:name field :type "text" :required t))
     :doc "Open a field in the Form Lab Inspector tab")
    (jetpacs-defaction
     "jpforms.select-field" #'jetpacs-form-lab--on-select-field
     :args '((:name value :type "text" :required t))
     :doc "Switch the inspected field in Form Lab")
    (jetpacs-defaction
     "jpforms.move-field" #'jetpacs-form-lab--on-move-field
     :args '((:name digest :type "text" :required t)
             (:name field :type "text" :required t)
             (:name dir :type "number" :required t))
     :doc "Reorder one field up or down in the active form draft")
    (jetpacs-defaction
     "jpforms.toggle-field" #'jetpacs-form-lab--on-toggle-field
     :args '((:name digest :type "text" :required t)
             (:name field :type "text" :required t)
             (:name flag :type "text" :required t))
     :doc "Toggle required, hidden, or advanced placement on a field")
    (jetpacs-defaction
     "jpforms.delete-field" #'jetpacs-form-lab--on-delete-field
     :args '((:name digest :type "text" :required t)
             (:name field :type "text" :required t))
     :doc "Remove a user-added field from the active form draft")
    (jetpacs-defaction
     "jpforms.add-field" #'jetpacs-form-lab--on-add-field
     :args '((:name digest :type "text" :required t))
     :doc "Append a new typed field to the active form draft")
    (jetpacs-defaction
     "jpforms.field-prop" #'jetpacs-form-lab--on-field-prop
     :args '((:name digest :type "text" :required t)
             (:name field :type "text" :required t)
             (:name prop :type "text" :required t)
             (:name value :type "text" :required t))
     :doc "Update one field property in the Form Lab Inspector")
    (jetpacs-defaction
     "jpforms.field-when" #'jetpacs-form-lab--on-field-when
     :args '((:name digest :type "text" :required t)
             (:name field :type "text" :required t)
             (:name part :type "text" :required t)
             (:name value :type "text" :required t))
     :doc "Update a field's conditional :when visibility rule")
    (jetpacs-defaction
     "jpforms.source" #'jetpacs-form-lab--on-source
     :args '((:name digest :type "text" :required t)
             (:name value :type "text" :required t))
     :doc "Validate and apply an inert form plist from Source view")
    (jetpacs-defaction
     "jpforms.test-live" #'jetpacs-form-lab--on-test-live
     :doc "Open the active form draft in a live modal dialog or sheet")
    (jetpacs-chrome-define-root
     jetpacs-form-lab-owner "home" #'jetpacs-form-lab--screen :required t))
  (jetpacs-defapp
   jetpacs-form-lab-owner
   :label jetpacs-form-lab-title
   :icon "tune"
   :surfaces (list jetpacs-form-lab-owner)
   :dock #'jetpacs-form-lab--dock-items
   :requires-extensions '("jetpacs.components")
   :order 93))

(defun jetpacs-form-lab-unregister ()
  "Unregister Form Lab actions, dialog slot, surface, and app identity."
  (jetpacs-dialog-slot-close jetpacs-form-lab-owner)
  (dolist (v jetpacs-form-lab--verbs) (jetpacs-undefaction v))
  (jetpacs-apps-unregister jetpacs-form-lab-owner)
  (jetpacs-chrome-remove jetpacs-form-lab-owner)
  (setq jetpacs-form-lab--draft nil
        jetpacs-form-lab--draft-error nil
        jetpacs-form-lab--section "forms"
        jetpacs-form-lab--selected-id "jetpacs:showcase.capture"))

(jetpacs-form-lab-register)

;;;###autoload
(defun jetpacs-form-lab ()
  "Open Jetpacs Form Lab on the connected Companion."
  (interactive)
  (jetpacs-chrome-reset-screens jetpacs-form-lab-owner))

(defun jetpacs-form-lab-unload-function ()
  "Unload Form Lab cleanly."
  (jetpacs-form-lab-unregister)
  nil)

(provide 'jetpacs-form-lab)
;;; jetpacs-form-lab.el ends here
