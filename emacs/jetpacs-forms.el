;;; jetpacs-forms.el --- Typed, user-configurable form engine for Jetpacs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; Application-neutral typed form schema, validation, domain-type registry,
;; user override store, inline preview compiler, and non-destructive dialog /
;; bottom-sheet session runner for Jetpacs.
;;
;; Key guarantees:
;; - Inert data only: form definitions and user overrides are versioned Lisp
;;   plists (`:schema-version 1') and are never passed to `eval'.
;; - Non-destructive validation: form dialogs submit through a remote action
;;   (`jetpacs.forms.submit') rather than `dialog.submit'.  Invalid input
;;   re-shows the dialog under a fresh monotonic `dialog_id' with `:is-error t'
;;   and `:supporting-text' on offending fields while preserving every value
;;   the user already typed.
;; - Graceful profile negotiation: rich `jetpacs.material3' controls
;;   (`material3.stepper', `material3.rating_bar', `material3.chip_input',
;;   `material3.color_swatches') are emitted when advertised on the target
;;   surface profile and degrade cleanly to Core Node Set controls otherwise.
;; - Layering & delineation: downstream packages register domain field types
;;   and form presets dynamically and tear them down symmetrically via
;;   `jetpacs-forms-unregister-owner'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'jetpacs-dates)
(require 'jetpacs-widgets)
(require 'jetpacs-surfaces)
(require 'jetpacs-shell)
(require 'jetpacs-dialog-slot)
(require 'jetpacs-material3 nil t)

(declare-function jetpacs-material3-assist-chip "jetpacs-material3")
(declare-function jetpacs-material3-stepper "jetpacs-material3")
(declare-function jetpacs-material3-rating-bar "jetpacs-material3")
(declare-function jetpacs-material3-chip-option "jetpacs-material3")
(declare-function jetpacs-material3-chip-input "jetpacs-material3")
(declare-function jetpacs-material3-color-swatch "jetpacs-material3")
(declare-function jetpacs-material3-color-swatches "jetpacs-material3")

(defgroup jetpacs-forms nil
  "Typed, user-configurable dialogs and sheets for Jetpacs."
  :group 'jetpacs)

(defconst jetpacs-forms-owner "jetpacs.forms"
  "Action owner for the shared Jetpacs form session runner.")

(defconst jetpacs-forms-schema-version 1
  "Current inert schema version for `jetpacs-forms' specifications.")

(defconst jetpacs-forms-styles '("dialog" "sheet" "sheet_full")
  "Presentation styles supported by `jetpacs-forms'.")

(defconst jetpacs-forms-builtin-types
  '("text" "multiline" "password" "integer" "decimal" "currency" "percent"
    "stepper" "rating" "duration" "email" "phone" "url" "slug" "boolean"
    "select" "segmented" "chips" "color" "date" "time" "time-list" "month-day")
  "Built-in field types available in every Jetpacs installation.")

(defcustom jetpacs-forms-user-overrides nil
  "Alist mapping preset form ID strings to user-customized form plists.
Edited interactively through Jetpacs Form Lab or Emacs Customize."
  :type '(alist :key-type string :value-type sexp)
  :group 'jetpacs-forms)

(defcustom jetpacs-forms-user-forms nil
  "Alist mapping user-authored form ID strings to form plists.
Created and edited through Jetpacs Form Lab."
  :type '(alist :key-type string :value-type sexp)
  :group 'jetpacs-forms)

(defcustom jetpacs-forms-persist-via-custom nil
  "When non-nil, Form Lab saves user overrides via `customize-save-variable'.
When nil, overrides update the session variables in memory (and via Custom
when a `custom-file' or user init target is configured)."
  :type 'boolean
  :group 'jetpacs-forms)

;;;; Registries

(defvar jetpacs-forms--types (make-hash-table :test #'equal)
  "Map of registered domain type name string -> type descriptor plist.")

(defvar jetpacs-forms--presets (make-hash-table :test #'equal)
  "Map of registered preset form ID string -> canonical form plist.")

(defvar jetpacs-forms--sessions (make-hash-table :test #'equal)
  "Map of dialog-slot owner string -> active form session plist.")

(defvar jetpacs-forms--seq 0
  "Monotonic counter for fresh `dialog_id' and session tokens.")

;;;; Domain type and preset registration

(cl-defun jetpacs-forms-register-type
    (name &key owner label base-type options-fn parse-fn format-fn default-props)
  "Register domain field type NAME for OWNER.
BASE-TYPE names one of `jetpacs-forms-builtin-types' (default \"select\").
LABEL is the human-facing name shown in Form Lab.  OPTIONS-FN, when non-nil,
is a zero-argument function returning option plists or strings at render and
validation time.  PARSE-FN and FORMAT-FN optionally transform between wire
and domain Lisp values.  DEFAULT-PROPS supplies default field properties."
  (unless (and (stringp name) (not (string-empty-p name)))
    (error "Type NAME must be a non-empty string"))
  (let ((base (or base-type "select")))
    (unless (member base jetpacs-forms-builtin-types)
      (error "Unknown base-type %S" base))
    (puthash name
             (list :name name
                   :owner (or owner "jetpacs")
                   :label (or label name)
                   :base-type base
                   :options-fn options-fn
                   :parse-fn parse-fn
                   :format-fn format-fn
                   :default-props default-props)
             jetpacs-forms--types)
    name))

(defun jetpacs-forms-type-descriptor (type-name)
  "Return the registered descriptor plist for TYPE-NAME, or nil."
  (gethash type-name jetpacs-forms--types))

(defun jetpacs-forms-available-types ()
  "Return sorted list of all available field type names (built-in + domain)."
  (let ((acc (copy-sequence jetpacs-forms-builtin-types)))
    (maphash (lambda (k _v) (cl-pushnew k acc :test #'equal))
             jetpacs-forms--types)
    (sort acc #'string<)))

(defun jetpacs-forms--effective-field (field)
  "Expand domain-typed FIELD onto its effective built-in properties."
  (let* ((raw-type (or (plist-get field :type) "text"))
         (desc (jetpacs-forms-type-descriptor raw-type)))
    (if (not desc)
        field
      (let* ((defaults (plist-get desc :default-props))
             (merged (copy-sequence defaults))
             (p field))
        (while p
          (let ((k (pop p)) (v (pop p)))
            (setq merged (plist-put merged k v))))
        (setq merged (plist-put merged :domain-type raw-type))
        (setq merged (plist-put merged :type (plist-get desc :base-type)))
        (when-let* ((opt-fn (plist-get desc :options-fn)))
          (unless (plist-member field :options)
            (setq merged (plist-put merged :options
                                    (ignore-errors (funcall opt-fn))))))
        (when-let* ((parse-fn (plist-get desc :parse-fn)))
          (setq merged (plist-put merged :parse-fn parse-fn)))
        (when-let* ((fmt-fn (plist-get desc :format-fn)))
          (setq merged (plist-put merged :format-fn fmt-fn)))
        merged))))

;;;; Normalization & Schema Validation

(defun jetpacs-forms--normalize-option (opt)
  "Normalize option OPT (string or plist) into `(:value V :label L ...)'."
  (cond
   ((stringp opt)
    (list :value opt :label opt))
   ((and (consp opt) (keywordp (car opt)))
    (let ((val (plist-get opt :value)))
      (unless (and (stringp val) (not (string-empty-p val)))
        (error "Option :value must be a non-empty string, got %S" opt))
      (let ((out (list :value val
                       :label (if (stringp (plist-get opt :label))
                                  (plist-get opt :label)
                                val))))
        (when (and (stringp (plist-get opt :icon))
                   (not (string-empty-p (plist-get opt :icon))))
          (setq out (nconc out (list :icon (plist-get opt :icon)))))
        (when (and (stringp (plist-get opt :color))
                   (not (string-empty-p (plist-get opt :color))))
          (setq out (nconc out (list :color (plist-get opt :color)))))
        out)))
   (t (error "Invalid option %S" opt))))

(defun jetpacs-forms-validate-when (clause)
  "Validate conditional visibility CLAUSE and return normalized plist."
  (when clause
    (unless (and (consp clause) (keywordp (car clause)))
      (error "Clause :when must be a plist, got %S" clause))
    (let ((dep (plist-get clause :field)))
      (unless (and (stringp dep) (not (string-empty-p dep)))
        (error "Clause :when requires non-empty :field string"))
      (unless (or (plist-member clause :eq)
                  (plist-member clause :neq)
                  (plist-member clause :in)
                  (plist-member clause :truthy))
        (error "Clause :when on %S needs :eq, :neq, :in, or :truthy" dep))
      clause)))

(defun jetpacs-forms-validate-field (field)
  "Validate inert FIELD plist and return a canonical copy."
  (unless (and (consp field) (keywordp (car field)))
    (error "Field must be a plist, got %S" field))
  (let ((id (plist-get field :id))
        (type (or (plist-get field :type) "text"))
        (label (plist-get field :label)))
    (unless (and (stringp id)
                 (string-match-p "\\`[A-Za-z0-9_.-]+\\'" id))
      (error "Field :id must match [A-Za-z0-9_.-]+, got %S" id))
    (unless (or (member type jetpacs-forms-builtin-types)
                (jetpacs-forms-type-descriptor type))
      ;; Unknown domain types from unloaded owners still stay valid if string-named
      ;; with a dot prefix, falling back to `text' at runtime.
      (unless (and (stringp type) (string-match-p "\\`[A-Za-z0-9_]+\\.[A-Za-z0-9_.-]+\\'" type))
        (error "Unknown field :type %S on %s" type id)))
    (when (and label (not (stringp label)))
      (error "Field :label must be a string on %s" id))
    (dolist (num-key '(:min :max :step))
      (when-let* ((n (plist-get field num-key)))
        (unless (numberp n)
          (error "Property %s on %s must be a number, got %S" num-key id n))))
    (when (and (numberp (plist-get field :min))
               (numberp (plist-get field :max))
               (> (plist-get field :min) (plist-get field :max)))
      (error "Property :min exceeds :max on field %s" id))
    (dolist (len-key '(:min-length :max-length))
      (when-let* ((n (plist-get field len-key)))
        (unless (and (integerp n) (>= n 0))
          (error "Property %s on %s must be a non-negative integer" len-key id))))
    (when-let* ((pat (plist-get field :pattern)))
      (unless (stringp pat)
        (error "Property :pattern on %s must be a regexp string" id))
      (condition-case _err
          (string-match-p pat "")
        (invalid-regexp
         (error "Invalid :pattern regexp on %s" id))))
    (when-let* ((org-prop (plist-get field :org-property)))
      (unless (and (stringp org-prop)
                   (string-match-p "\\`[A-Za-z][A-Za-z0-9_-]*\\'" org-prop))
        (error "Property :org-property on %s must be a valid Org property name" id)))
    (when (plist-member field :when)
      (jetpacs-forms-validate-when (plist-get field :when)))
    (let ((copy (copy-sequence field)))
      (setq copy (plist-put copy :type type))
      (unless label
        (setq copy (plist-put copy :label (capitalize (string-replace "_" " " id)))))
      (when (plist-member copy :options)
        (setq copy (plist-put copy :options
                              (mapcar #'jetpacs-forms--normalize-option
                                      (append (plist-get copy :options) nil)))))
      copy)))

(defun jetpacs-forms-validate-form (form)
  "Validate inert FORM plist and return a normalized copy."
  (unless (and (consp form) (keywordp (car form)))
    (error "Form must be a plist, got %S" form))
  (let ((version (or (plist-get form :schema-version) jetpacs-forms-schema-version))
        (id (plist-get form :id))
        (title (plist-get form :title))
        (style (or (plist-get form :style) "dialog"))
        (fields (plist-get form :fields))
        (seen (make-hash-table :test #'equal)))
    (unless (eql version jetpacs-forms-schema-version)
      (error "Unsupported :schema-version %S" version))
    (unless (and (stringp id) (not (string-empty-p id)))
      (error "Form :id must be a non-empty string"))
    (unless (and (stringp title) (not (string-empty-p title)))
      (error "Form :title must be a non-empty string"))
    (unless (member style jetpacs-forms-styles)
      (error "Form :style must be one of %S, got %S"
             jetpacs-forms-styles style))
    (unless (and (listp fields) fields)
      (error "Form %s must declare at least one field" id))
    (let ((norm-fields
           (mapcar (lambda (f)
                     (let* ((nf (jetpacs-forms-validate-field f))
                            (fid (plist-get nf :id)))
                       (when (gethash fid seen)
                         (error "Duplicate field :id %S in %s" fid id))
                       (puthash fid t seen)
                       nf))
                   fields))
          (out (copy-sequence form)))
      (setq out (plist-put out :schema-version jetpacs-forms-schema-version))
      (setq out (plist-put out :style style))
      (setq out (plist-put out :fields norm-fields))
      out)))

(defun jetpacs-forms-register-preset (form)
  "Register canonical preset FORM (a `:schema-version 1' plist).
Returns FORM's `:id'."
  (let* ((valid (jetpacs-forms-validate-form form))
         (id (plist-get valid :id)))
    (puthash id valid jetpacs-forms--presets)
    id))

(defun jetpacs-forms-preset (id)
  "Return registered preset form plist for ID, or nil."
  (gethash id jetpacs-forms--presets))

(defun jetpacs-forms-presets (&optional owner)
  "Return all registered preset forms sorted by `:id', optionally for OWNER."
  (let (acc)
    (maphash (lambda (_id form)
               (when (or (null owner)
                         (equal (plist-get form :owner) owner))
                 (push form acc)))
             jetpacs-forms--presets)
    (sort acc (lambda (a b)
                (string< (plist-get a :id) (plist-get b :id))))))

(defun jetpacs-forms--persist-custom-var (sym val)
  "Update user variable SYM to VAL, saving when configured."
  (set-default sym val)
  (set sym val)
  (when (and jetpacs-forms-persist-via-custom
             (or custom-file user-init-file))
    (ignore-errors (customize-save-variable sym val))))

(defun jetpacs-forms-save-override (id form)
  "Save validated user override FORM for preset ID."
  (let* (( clean (jetpacs-forms--strip-runtime-fns
                  (jetpacs-forms-validate-form (plist-put (copy-sequence form) :id id))))
         (next (cons (cons id clean)
                     (cl-remove id jetpacs-forms-user-overrides
                                :key #'car :test #'equal))))
    (jetpacs-forms--persist-custom-var 'jetpacs-forms-user-overrides next)
    clean))

(defun jetpacs-forms-reset-override (id)
  "Remove any user override for preset ID, restoring the preset."
  (let ((next (cl-remove id jetpacs-forms-user-overrides
                         :key #'car :test #'equal)))
    (jetpacs-forms--persist-custom-var 'jetpacs-forms-user-overrides next)))

(defun jetpacs-forms-save-user-form (form)
  "Save standalone user-authored FORM in `jetpacs-forms-user-forms'."
  (let* ((clean (jetpacs-forms--strip-runtime-fns
                 (jetpacs-forms-validate-form form)))
         (id (plist-get clean :id))
         (next (cons (cons id clean)
                     (cl-remove id jetpacs-forms-user-forms
                                :key #'car :test #'equal))))
    (jetpacs-forms--persist-custom-var 'jetpacs-forms-user-forms next)
    clean))

(defun jetpacs-forms-delete-user-form (id)
  "Delete standalone user-authored form ID from `jetpacs-forms-user-forms'."
  (let ((next (cl-remove id jetpacs-forms-user-forms
                         :key #'car :test #'equal)))
    (jetpacs-forms--persist-custom-var 'jetpacs-forms-user-forms next)))

(defun jetpacs-forms--strip-runtime-fns (form)
  "Strip function-valued runtime hooks from FORM before persisting as data."
  (let ((out nil)
        (p form))
    (while p
      (let ((k (pop p)) (v (pop p)))
        (unless (memq k '(:validate-fn))
          (push k out)
          (push (if (eq k :fields)
                    (mapcar (lambda (f)
                              (let ((fp f) (fout nil))
                                (while fp
                                  (let ((fk (pop fp)) (fv (pop fp)))
                                    (unless (memq fk '(:parse-fn :format-fn :options-fn))
                                      (push fk fout)
                                      (push fv fout))))
                                (nreverse fout)))
                            v)
                  v)
                out))))
    (nreverse out)))

(defun jetpacs-forms-resolve (form-or-id)
  "Resolve FORM-OR-ID (preset ID, user form ID, or inline form plist).
Merges any matching entry in `jetpacs-forms-user-overrides' while preserving
preset `:validate-fn' hooks and appending any newly added preset fields."
  (let* ((base (if (stringp form-or-id)
                   (or (gethash form-or-id jetpacs-forms--presets)
                       (cdr (assoc form-or-id jetpacs-forms-user-forms))
                       (error "Unknown form %S" form-or-id))
                 (jetpacs-forms-validate-form form-or-id)))
         (id (plist-get base :id))
         (override (cdr (assoc id jetpacs-forms-user-overrides))))
    (if (null override)
        base
      (let* ((ov-raw (let ((acc (copy-sequence base))
                           (p override))
                       (while p
                         (let ((k (pop p)) (v (pop p)))
                           (setq acc (plist-put acc k v))))
                       acc))
             (ov (jetpacs-forms-validate-form ov-raw))
             (ov-fields (plist-get ov :fields))
             (ov-ids (mapcar (lambda (f) (plist-get f :id)) ov-fields))
             ;; Preserve any preset field the override omitted so code updates
             ;; and required action arguments never silently disappear.
             (missing-preset-fields
              (cl-remove-if (lambda (pf)
                              (member (plist-get pf :id) ov-ids))
                            (plist-get base :fields)))
             (merged-fields
              (mapcar (lambda (of)
                        (let ((pf (cl-find (plist-get of :id)
                                           (plist-get base :fields)
                                           :key (lambda (x) (plist-get x :id))
                                           :test #'equal)))
                          ;; Required preset fields without a default cannot be hidden.
                          (if (and pf
                                   (plist-get pf :required)
                                   (plist-get of :hidden)
                                   (null (plist-get of :default))
                                   (null (plist-get pf :default)))
                              (plist-put (copy-sequence of) :hidden nil)
                            of)))
                      (append ov-fields missing-preset-fields)))
             (merged (copy-sequence ov)))
        (setq merged (plist-put merged :fields merged-fields))
        (when (plist-get base :owner)
          (setq merged (plist-put merged :owner (plist-get base :owner))))
        (when (plist-get base :validate-fn)
          (setq merged (plist-put merged :validate-fn (plist-get base :validate-fn))))
        merged))))

;;;; Duration & Formatting Helpers

(defun jetpacs-forms-parse-duration (raw)
  "Parse duration string or number RAW into integer minutes, or nil if invalid.
Accepts `\"25\"', `\"25m\"', `\"1h 30m\"', `\"1.5h\"', or `\"01:30\"'."
  (cond
   ((integerp raw) raw)
   ((numberp raw) (round raw))
   ((not (stringp raw)) nil)
   (t
    (let ((s (string-trim (downcase raw))))
      (cond
       ((string-empty-p s) nil)
       ((string-match "\\`\\([0-9]+\\)\\s-*\\(?:m\\(?:in\\(?:s\\|utes?\\)?\\)?\\)?\\'" s)
        (string-to-number (match-string 1 s)))
       ((string-match "\\`\\([0-9]+\\):\\([0-9]\\{2\\}\\)\\'" s)
        (+ (* 60 (string-to-number (match-string 1 s)))
           (string-to-number (match-string 2 s))))
       ((string-match
         "\\`\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\s-*h\\(?:ours?\\|rs?\\)?\\(?:\\s-*\\([0-9]+\\)\\s-*m\\(?:in\\(?:s\\|utes?\\)?\\)?\\)?\\'"
         s)
        (let ((hrs (string-to-number (match-string 1 s)))
              (mins (if (match-string 2 s)
                        (string-to-number (match-string 2 s))
                      0)))
          (round (+ (* 60.0 hrs) mins))))
       (t nil))))))

(defun jetpacs-forms-format-duration (minutes)
  "Format integer MINUTES as a compact human duration string."
  (cond
   ((not (numberp minutes)) "")
   ((< minutes 60) (format "%dm" (round minutes)))
   ((zerop (% (round minutes) 60)) (format "%dh" (/ (round minutes) 60)))
   (t (format "%dh %dm" (/ (round minutes) 60) (% (round minutes) 60)))))

;;;; Conditional Visibility (`:when')

(defun jetpacs-forms--scalar-string (val)
  "Convert scalar VAL into a comparison string."
  (cond
   ((null val) "")
   ((eq val :json-false) "")
   ((eq val t) "true")
   ((stringp val) val)
   ((numberp val) (number-to-string val))
   ((symbolp val) (symbol-name val))
   (t (format "%s" val))))

(defun jetpacs-forms-field-visible-p (field values-table)
  "Return non-nil when FIELD is visible given current VALUES-TABLE."
  (and (not (plist-get field :hidden))
       (let ((clause (plist-get field :when)))
         (if (null clause)
             t
           (let* ((dep (plist-get clause :field))
                  (actual (gethash dep values-table))
                  (actual-str (jetpacs-forms--scalar-string actual)))
             (cond
              ((plist-member clause :eq)
               (equal actual-str
                      (jetpacs-forms--scalar-string (plist-get clause :eq))))
              ((plist-member clause :neq)
               (not (equal actual-str
                           (jetpacs-forms--scalar-string (plist-get clause :neq)))))
              ((plist-member clause :in)
               (member actual-str
                       (mapcar #'jetpacs-forms--scalar-string
                               (append (plist-get clause :in) nil))))
              ((plist-member clause :truthy)
               (let ((truthy (and actual
                                  (not (eq actual :json-false))
                                  (not (and (stringp actual)
                                            (string-empty-p (string-trim actual))))
                                  (not (and (sequencep actual)
                                            (zerop (length actual)))))))
                 (if (plist-get clause :truthy) truthy (not truthy))))
              (t t)))))))

(defun jetpacs-forms--controlling-fields (fields)
  "Return list of field IDs referenced by any `:when' clause in FIELDS."
  (let (ids)
    (dolist (f fields)
      (when-let* ((w (plist-get f :when))
                  (dep (plist-get w :field)))
        (cl-pushnew dep ids :test #'equal)))
    ids))

;;;; Value Seed, Coercion, and Field Validation

(defun jetpacs-forms--default-wire-value (efield)
  "Return initial wire/display value for effective EFIELD."
  (let ((type (plist-get efield :type))
        (def (plist-get efield :default)))
    (when (and def (plist-get efield :format-fn))
      (setq def (funcall (plist-get efield :format-fn) def)))
    (pcase type
      ("boolean" (and def (not (eq def :json-false)) t))
      ((or "stepper" "percent")
       (cond ((numberp def) def)
             ((and (stringp def) (not (string-empty-p def)))
              (string-to-number def))
             ((numberp (plist-get efield :min)) (plist-get efield :min))
             (t 0)))
      ("rating"
       (cond ((numberp def) def)
             ((and (stringp def) (not (string-empty-p def)))
              (string-to-number def))
             (t 0)))
      ((or "chips" "time-list")
       (cond ((null def) '())
             ((stringp def)
              (split-string def "[,;]" t "[ \t\n\r]+"))
             ((or (listp def) (vectorp def))
              (seq-filter (lambda (s) (and (stringp s) (not (string-empty-p s))))
                          (mapcar (lambda (x) (format "%s" x)) (append def nil))))
             (t '())))
      ("duration"
       (cond ((integerp def) (jetpacs-forms-format-duration def))
             ((stringp def) def)
             (t "")))
      (_
       (cond ((null def) "")
             ((stringp def) def)
             ((numberp def) (number-to-string def))
             ((symbolp def) (symbol-name def))
             (t (format "%s" def)))))))

(defun jetpacs-forms--seed-values (form initial)
  "Create values hash-table for FORM seeded with `:default' and INITIAL plist."
  (let ((tbl (make-hash-table :test #'equal)))
    (dolist (raw-field (plist-get form :fields))
      (let* ((ef (jetpacs-forms--effective-field raw-field))
             (fid (plist-get ef :id))
             (kw (intern (concat ":" fid)))
             (alist-p (and (consp initial) (consp (car initial))))
             (supplied-p (if alist-p
                             (assoc fid initial)
                           (plist-member initial kw)))
             (supplied (cond
                        (alist-p (cdr (assoc fid initial)))
                        ((plist-member initial kw) (plist-get initial kw))
                        (t nil))))
        (puthash fid
                 (if supplied-p
                     (jetpacs-forms--default-wire-value
                      (plist-put (copy-sequence ef) :default supplied))
                   (jetpacs-forms--default-wire-value ef))
                 tbl)))
    tbl))

(defun jetpacs-forms--check-number-bounds (num efield label)
  "Return error string if NUM violates `:min' or `:max' on EFIELD titled LABEL."
  (let ((lo (plist-get efield :min))
        (hi (plist-get efield :max)))
    (cond
     ((and (numberp lo) (< num lo))
      (format "%s must be at least %s" label lo))
     ((and (numberp hi) (> num hi))
      (format "%s must be at most %s" label hi))
     (t nil))))

(defun jetpacs-forms--check-string-rules (str efield label)
  "Return error string if STR violates length or `:pattern' on EFIELD (LABEL)."
  (let ((min-len (plist-get efield :min-length))
        (max-len (plist-get efield :max-length))
        (pat (plist-get efield :pattern)))
    (cond
     ((and (integerp min-len) (< (length str) min-len))
      (format "%s must be at least %d characters" label min-len))
     ((and (integerp max-len) (> (length str) max-len))
      (format "%s must be at most %d characters" label max-len))
     ((and (stringp pat) (not (string-match-p pat str)))
      (or (plist-get efield :pattern-message)
          (format "%s does not match expected format" label)))
     (t nil))))

(defun jetpacs-forms-validate-value (field raw-val)
  "Validate RAW-VAL against FIELD.
Returns `(ok . TYPED-VALUE)' or `(error . MESSAGE)'."
  (let* ((ef (jetpacs-forms--effective-field field))
         (type (plist-get ef :type))
         (label (or (plist-get ef :label) (plist-get ef :id)))
         (req (plist-get ef :required))
         (parse-fn (plist-get ef :parse-fn)))
    (let ((result
           (pcase type
             ((or "text" "multiline" "password")
              (let* ((s (if (stringp raw-val) raw-val
                          (jetpacs-forms--scalar-string raw-val)))
                     (trimmed (if (equal type "password") s (string-trim s))))
                (cond
                 ((and req (string-empty-p trimmed))
                  (cons 'error (format "%s is required" label)))
                 ((string-empty-p trimmed)
                  (cons 'ok ""))
                 (t
                  (let ((err (jetpacs-forms--check-string-rules
                              (if (equal type "multiline") s trimmed) ef label)))
                    (if err
                        (cons 'error err)
                      (cons 'ok (if (equal type "multiline")
                                    (string-trim-right s)
                                  trimmed))))))))
             ("integer"
              (let ((s (if (numberp raw-val) (number-to-string raw-val)
                         (string-trim (jetpacs-forms--scalar-string raw-val)))))
                (cond
                 ((string-empty-p s)
                  (if req (cons 'error (format "%s is required" label))
                    (cons 'ok nil)))
                 ((not (string-match-p "\\`-?[0-9]+\\'" s))
                  (cons 'error (format "%s must be a whole number" label)))
                 (t
                  (let ((n (string-to-number s)))
                    (if-let* ((err (jetpacs-forms--check-number-bounds n ef label)))
                        (cons 'error err)
                      (cons 'ok n)))))))
             ("decimal"
              (let ((s (if (numberp raw-val) (number-to-string raw-val)
                         (string-trim (jetpacs-forms--scalar-string raw-val)))))
                (cond
                 ((string-empty-p s)
                  (if req (cons 'error (format "%s is required" label))
                    (cons 'ok nil)))
                 ((not (string-match-p "\\`-?\\(?:[0-9]+\\(?:\\.[0-9]+\\)?\\|\\.[0-9]+\\)\\'" s))
                  (cons 'error (format "%s must be a valid number" label)))
                 (t
                  (let ((n (string-to-number s)))
                    (if-let* ((err (jetpacs-forms--check-number-bounds n ef label)))
                        (cons 'error err)
                      (cons 'ok n)))))))
             ("currency"
              (let* ((s0 (if (numberp raw-val) (format "%.2f" raw-val)
                           (string-trim (jetpacs-forms--scalar-string raw-val))))
                     (s (replace-regexp-in-string "\\`[$€£¥ ]+" ""
                                                  (string-replace "," "" s0))))
                (cond
                 ((string-empty-p s)
                  (if req (cons 'error (format "%s is required" label))
                    (cons 'ok "")))
                 ((not (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]\\{1,4\\}\\)?\\'" s))
                  (cons 'error (format "Enter a valid amount for %s (e.g. 19.99)" label)))
                 (t
                  (let* ((n (string-to-number s))
                         (ef-min (if (plist-member ef :min) ef
                                   (plist-put (copy-sequence ef) :min 0))))
                    (if-let* ((err (jetpacs-forms--check-number-bounds n ef-min label)))
                        (cons 'error err)
                      (cons 'ok (if (string-match-p "\\." s)
                                    (format "%.2f" n)
                                  (number-to-string (truncate n))))))))))
             ((or "stepper" "percent")
              (let* ((ef-bounds (if (equal type "percent")
                                    (let ((c (copy-sequence ef)))
                                      (unless (plist-member c :min) (setq c (plist-put c :min 0)))
                                      (unless (plist-member c :max) (setq c (plist-put c :max 100)))
                                      c)
                                  ef))
                     (s (cond ((numberp raw-val) (number-to-string raw-val))
                              ((stringp raw-val) (string-trim (string-replace "%" "" raw-val)))
                              (t ""))))
                (cond
                 ((string-empty-p s)
                  (if req (cons 'error (format "%s is required" label))
                    (cons 'ok nil)))
                 ((not (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\'" s))
                  (cons 'error (format "%s must be a number" label)))
                 (t
                  (let* ((n0 (string-to-number s))
                         (n (if (and (floatp n0) (= n0 (truncate n0)))
                                (truncate n0)
                              n0)))
                    (if-let* ((err (jetpacs-forms--check-number-bounds n ef-bounds label)))
                        (cons 'error err)
                      (cons 'ok n)))))))
             ("rating"
              (let* ((hi (or (plist-get ef :max) 5))
                     (n (cond ((numberp raw-val) raw-val)
                              ((and (stringp raw-val)
                                    (string-match-p "\\`[0-9]+\\(?:\\.[0-9]+\\)?\\'"
                                                    (string-trim raw-val)))
                               (string-to-number (string-trim raw-val)))
                              ((or (null raw-val)
                                   (and (stringp raw-val) (string-empty-p (string-trim raw-val))))
                               0)
                              (t nil))))
                (cond
                 ((null n) (cons 'error (format "%s must be a number between 0 and %d" label hi)))
                 ((or (< n 0) (> n hi))
                  (cons 'error (format "%s must be between 0 and %d" label hi)))
                 ((and req (<= n 0))
                  (cons 'error (format "Please choose a %s" label)))
                 (t
                  (cons 'ok (if (and (floatp n) (= n (truncate n))) (truncate n) n))))))
             ("duration"
              (let ((s (if (stringp raw-val) (string-trim raw-val)
                         (jetpacs-forms--scalar-string raw-val))))
                (if (string-empty-p s)
                    (if req (cons 'error (format "%s is required" label))
                      (cons 'ok nil))
                  (let ((mins (jetpacs-forms-parse-duration s)))
                    (cond
                     ((null mins)
                      (cons 'error (format "Enter %s like 25m, 1h 30m, or 01:30" label)))
                     ((<= mins 0)
                      (cons 'error (format "%s must be greater than 0 minutes" label)))
                     (t
                      (let ((err (jetpacs-forms--check-number-bounds mins ef label)))
                        (if err (cons 'error err) (cons 'ok mins)))))))))
             ("email"
              (let ((s (string-trim (jetpacs-forms--scalar-string raw-val))))
                (cond
                 ((string-empty-p s)
                  (if req (cons 'error (format "%s is required" label))
                    (cons 'ok "")))
                 ((not (string-match-p "\\`[^@ \t\n]+@[^@ \t\n]+\\.[^@ \t\n]+\\'" s))
                  (cons 'error (format "Enter a valid email address for %s" label)))
                 (t (cons 'ok s)))))
             ("phone"
              (let* ((s (string-trim (jetpacs-forms--scalar-string raw-val)))
                     (digits (replace-regexp-in-string "[^0-9]" "" s)))
                (cond
                 ((string-empty-p s)
                  (if req (cons 'error (format "%s is required" label))
                    (cons 'ok "")))
                 ((or (< (length digits) 7)
                      (not (string-match-p "\\`[+0-9(). -]+\\'" s)))
                  (cons 'error (format "Enter a valid phone number for %s" label)))
                 (t (cons 'ok s)))))
             ("url"
              (let ((s (string-trim (jetpacs-forms--scalar-string raw-val))))
                (cond
                 ((string-empty-p s)
                  (if req (cons 'error (format "%s is required" label))
                    (cons 'ok "")))
                 ((not (string-match-p "\\`\\(?:https?\\|mailto\\|org-protocol\\)://?[^ \t\n]+\\'" s))
                  (cons 'error (format "Enter a valid http:// or https:// URL for %s" label)))
                 (t (cons 'ok s)))))
             ("slug"
              (let ((s (string-trim (jetpacs-forms--scalar-string raw-val))))
                (cond
                 ((string-empty-p s)
                  (if req (cons 'error (format "%s is required" label))
                    (cons 'ok "")))
                 ((not (string-match-p "\\`[a-z0-9][a-z0-9_-]*\\'" s))
                  (cons 'error (format "%s must use lowercase letters, digits, hyphens, or underscores" label)))
                 (t (cons 'ok s)))))
             ("boolean"
              (cons 'ok (and raw-val (not (eq raw-val :json-false))
                             (not (equal raw-val "false"))
                             t)))
             ((or "select" "segmented" "color")
              (let* ((s (string-trim (jetpacs-forms--scalar-string raw-val)))
                     (opts (mapcar #'jetpacs-forms--normalize-option
                                   (append (plist-get ef :options) nil)))
                     (allowed (mapcar (lambda (o) (plist-get o :value)) opts))
                     (allow-custom (plist-get ef :allow-add)))
                (cond
                 ((string-empty-p s)
                  (if req (cons 'error (format "Please select %s" label))
                    (cons 'ok "")))
                 ((and opts (not allow-custom) (not (member s allowed)))
                  (cons 'error (format "Choose a valid option for %s" label)))
                 (t (cons 'ok s)))))
             ("chips"
              (let* ((tokens
                      (delete-dups
                       (seq-filter
                        (lambda (x) (not (string-empty-p x)))
                        (mapcar #'string-trim
                                (cond
                                 ((null raw-val) nil)
                                 ((stringp raw-val) (split-string raw-val "[,;]" t))
                                 ((or (listp raw-val) (vectorp raw-val))
                                  (mapcar #'jetpacs-forms--scalar-string
                                          (append raw-val nil)))
                                 (t nil))))))
                     (opts (mapcar #'jetpacs-forms--normalize-option
                                   (append (plist-get ef :options) nil)))
                     (allowed (mapcar (lambda (o) (plist-get o :value)) opts))
                     (allow-add (if (plist-member ef :allow-add)
                                    (plist-get ef :allow-add)
                                  (null opts))))
                (cond
                 ((and req (null tokens))
                  (cons 'error (format "Select at least one item for %s" label)))
                 ((and opts (not allow-add)
                       (cl-some (lambda (tok) (not (member tok allowed))) tokens))
                  (cons 'error (format "Unknown selection in %s" label)))
                 (t (cons 'ok tokens)))))
             ("date"
              (let ((s (string-trim (jetpacs-forms--scalar-string raw-val))))
                (cond
                 ((string-empty-p s)
                  (if req (cons 'error (format "%s is required" label))
                    (cons 'ok "")))
                 ((not (jetpacs-dates-valid-p s))
                  (cons 'error (format "%s must be a valid YYYY-MM-DD date" label)))
                 (t (cons 'ok s)))))
             ("time"
              (let ((s (string-trim (jetpacs-forms--scalar-string raw-val))))
                (cond
                 ((string-empty-p s)
                  (if req (cons 'error (format "%s is required" label))
                    (cons 'ok "")))
                 ((not (and (string-match "\\`\\([0-9]\\{1,2\\}\\):\\([0-9]\\{2\\}\\)\\'" s)
                            (<= 0 (string-to-number (match-string 1 s)) 23)
                            (<= 0 (string-to-number (match-string 2 s)) 59)))
                  (cons 'error (format "%s must be HH:MM (00:00–23:59)" label)))
                 (t
                  (string-match "\\`\\([0-9]\\{1,2\\}\\):\\([0-9]\\{2\\}\\)\\'" s)
                  (cons 'ok (format "%02d:%02d"
                                    (string-to-number (match-string 1 s))
                                    (string-to-number (match-string 2 s))))))))
             ("time-list"
              (let* ((raw-list
                      (cond ((null raw-val) nil)
                            ((stringp raw-val) (split-string raw-val "[,; \t]+" t))
                            ((or (listp raw-val) (vectorp raw-val))
                             (mapcar #'jetpacs-forms--scalar-string
                                     (append raw-val nil)))
                            (t nil)))
                     (bad nil)
                     (norm nil))
                (dolist (item raw-list)
                  (let ((trimmed (string-trim item)))
                    (unless (string-empty-p trimmed)
                      (if (and (string-match "\\`\\([0-9]\\{1,2\\}\\):\\([0-9]\\{2\\}\\)\\'" trimmed)
                               (<= 0 (string-to-number (match-string 1 trimmed)) 23)
                               (<= 0 (string-to-number (match-string 2 trimmed)) 59))
                          (push (format "%02d:%02d"
                                        (string-to-number (match-string 1 trimmed))
                                        (string-to-number (match-string 2 trimmed)))
                                norm)
                        (push trimmed bad)))))
                (cond
                 (bad (cons 'error (format "Invalid HH:MM time in %s: %s"
                                           label (car (nreverse bad)))))
                 ((and req (null norm))
                  (cons 'error (format "Add at least one HH:MM time for %s" label)))
                 (t (cons 'ok (sort (delete-dups norm) #'string<))))))
             ("month-day"
              (let ((s (string-trim (jetpacs-forms--scalar-string raw-val))))
                (cond
                 ((string-empty-p s)
                  (if req (cons 'error (format "%s is required" label))
                    (cons 'ok "")))
                 ((jetpacs-dates-valid-p s)
                  (cons 'ok s))
                 ((and (string-match "\\`\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)\\'" s)
                       (jetpacs-dates-valid-p (concat "2000-" s)))
                  (cons 'ok s))
                 (t (cons 'error (format "%s must be MM-DD or YYYY-MM-DD" label))))))
             (_
              (let ((s (string-trim (jetpacs-forms--scalar-string raw-val))))
                (if (and req (string-empty-p s))
                    (cons 'error (format "%s is required" label))
                  (cons 'ok s)))))))
      (if (and (eq (car result) 'ok) parse-fn)
          (condition-case err
              (cons 'ok (funcall parse-fn (cdr result)))
            (error (cons 'error (error-message-string err))))
        result))))

;;;; Node Compilation (Dialog & Preview Targets)

(defun jetpacs-forms--wire-id (prefix field-id)
  "Return deterministic stateful node ID for FIELD-ID under PREFIX."
  (jetpacs-wire-id prefix field-id))

(defun jetpacs-forms--node-advertised-p (node-type target)
  "Return non-nil when NODE-TYPE is advertised on TARGET, degrading safely."
  (condition-case nil
      (jetpacs-node-advertised-p node-type target)
    (error nil)))

(defun jetpacs-forms--m3-available-p (node-type target)
  "Non-nil when Material 3 extension NODE-TYPE is loaded and advertised on TARGET."
  (and (featurep 'jetpacs-material3)
       (jetpacs-forms--node-advertised-p node-type target)))

(defun jetpacs-forms--compile-field
    (raw-field values-table errors-table target id-prefix
               controlling-ids capture-ids session-ctx)
  "Compile RAW-FIELD to `(NODES . STATEFUL-WIRE-ID-OR-NIL)' for TARGET.
Reads VALUES-TABLE and ERRORS-TABLE under ID-PREFIX, wiring CONTROLLING-IDS
and CAPTURE-IDS into SESSION-CTX (`(:owner O :session-id S)' or `(:noop A)')."
  (let* ((ef (jetpacs-forms--effective-field raw-field))
         (fid (plist-get ef :id))
         (wid (jetpacs-forms--wire-id id-prefix fid))
         (type (plist-get ef :type))
         (label-base (or (plist-get ef :label) fid))
         (req (plist-get ef :required))
         (label (if req (concat label-base " *") label-base))
         (err (and errors-table (gethash fid errors-table)))
         (help (or err (plist-get ef :help)))
         (is-err (and err t))
         (val (gethash fid values-table))
         (on-change
          (when (member fid controlling-ids)
            (if-let* ((noop (plist-get session-ctx :noop)))
                noop
              (jetpacs-action
               "jetpacs.forms.change"
               :args (list :owner (plist-get session-ctx :owner)
                           :session (plist-get session-ctx :session-id)
                           :field fid)
               :capture-fields capture-ids)))))
    (pcase type
      ("boolean"
       (let* ((checked (if (and val (not (eq val :json-false))) t :json-false))
              (control (if (equal (plist-get ef :variant) "switch")
                           (jetpacs-switch wid :checked checked :label label
                                           :on-change on-change)
                         (jetpacs-checkbox wid :checked checked :label label
                                           :on-change on-change))))
         (cons (if help
                   (list control
                         (jetpacs-text help :style "caption"
                                       :color (if is-err "error" "on_surface_variant")))
                 (list control))
               wid)))
      ((or "stepper" "percent")
       (let ((num (if (numberp val) val
                    (string-to-number (jetpacs-forms--scalar-string val))))
             (lo (or (plist-get ef :min) (and (equal type "percent") 0)))
             (hi (or (plist-get ef :max) (and (equal type "percent") 100)))
             (step (or (plist-get ef :step) 1))
             (unit (or (plist-get ef :unit)
                       (plist-get ef :suffix)
                       (and (equal type "percent") "%"))))
         (if (jetpacs-forms--m3-available-p "material3.stepper" target)
             (cons (list (jetpacs-material3-stepper
                          wid num :min lo :max hi :step step
                          :label label :unit unit
                          :supporting-text help :is-error is-err
                          :on-change on-change))
                   wid)
           (cons (list (jetpacs-text-input
                        wid :value (number-to-string num)
                        :label label :keyboard "number"
                        :suffix unit :supporting-text help :is-error is-err
                        :on-change on-change))
                 wid))))
      ("rating"
       (let ((num (if (numberp val) val
                    (string-to-number (jetpacs-forms--scalar-string val))))
             (hi (or (plist-get ef :max) 5))
             (half (and (plist-get ef :allow-half) t))
             (zero (if (plist-member ef :allow-zero)
                       (and (plist-get ef :allow-zero) t)
                     (not req))))
         (if (jetpacs-forms--m3-available-p "material3.rating_bar" target)
             (cons (list (jetpacs-material3-rating-bar
                          wid (max 0 (min hi num))
                          :max (min 10 (max 1 (truncate hi)))
                          :allow-half half :allow-zero zero
                          :icon (plist-get ef :icon)
                          :label label :supporting-text help :is-error is-err
                          :on-change on-change))
                   wid)
           (cons (list (jetpacs-text-input
                        wid :value (if (<= num 0) "" (number-to-string num))
                        :label (format "%s (0–%s)" label hi)
                        :keyboard "decimal"
                        :supporting-text help :is-error is-err
                        :on-change on-change))
                 wid))))
      ("color"
       (let* ((opts (mapcar #'jetpacs-forms--normalize-option
                            (append (plist-get ef :options) nil)))
              (sval (jetpacs-forms--scalar-string val)))
         (if (and opts (jetpacs-forms--m3-available-p "material3.color_swatches" target))
             (cons (list (jetpacs-material3-color-swatches
                          wid sval
                          (mapcar (lambda (o)
                                    (jetpacs-material3-color-swatch
                                     (plist-get o :value)
                                     (or (plist-get o :color) (plist-get o :value))
                                     :label (plist-get o :label)))
                                  opts)
                          :allow-clear (not req)
                          :label label :supporting-text help :is-error is-err
                          :on-change on-change))
                   wid)
           (let ((dd-opts (mapcar (lambda (o)
                                    (jetpacs-enum-option (plist-get o :label)
                                                         (plist-get o :value)))
                                  opts)))
             (cons (if dd-opts
                       (list (jetpacs-dropdown
                              wid dd-opts
                              :value (if (member sval (mapcar (lambda (o) (plist-get o :value)) opts))
                                         sval
                                       (plist-get (car opts) :value))
                              :label label :on-change on-change))
                     (list (jetpacs-text-input
                            wid :value (string-replace "\n" " " sval)
                            :single-line t :label label
                            :hint "#RRGGBB" :supporting-text help :is-error is-err)))
                   wid)))))
      ((or "chips" "time-list")
       (let* ((vals (cond ((null val) '())
                          ((stringp val) (split-string val "[,;]" t "[ \t]+"))
                          ((or (listp val) (vectorp val))
                           (seq-filter (lambda (s) (not (string-empty-p s)))
                                       (mapcar #'jetpacs-forms--scalar-string
                                               (append val nil))))
                          (t '())))
              (opts (if (equal type "time-list")
                        (or (and (plist-get ef :options)
                                 (mapcar #'jetpacs-forms--normalize-option
                                         (append (plist-get ef :options) nil)))
                            (mapcar #'jetpacs-forms--normalize-option
                                    '("08:00" "12:00" "17:00" "21:00")))
                      (mapcar #'jetpacs-forms--normalize-option
                              (append (plist-get ef :options) nil))))
              (allow-add (if (equal type "time-list")
                             t
                           (if (plist-member ef :allow-add)
                               (and (plist-get ef :allow-add) t)
                             (null opts)))))
         (cond
          ((jetpacs-forms--m3-available-p "material3.chip_input" target)
           (cons (list (jetpacs-material3-chip-input
                        wid vals
                        :options (and opts
                                      (mapcar (lambda (o)
                                                (jetpacs-material3-chip-option
                                                 (plist-get o :value)
                                                 :label (plist-get o :label)
                                                 :icon (plist-get o :icon)
                                                 :color (plist-get o :color)))
                                              opts))
                        :allow-add allow-add
                        :single-select (and (plist-get ef :single-select) t)
                        :label label
                        :hint (or (plist-get ef :hint)
                                  (if (equal type "time-list") "HH:MM" "Add item…"))
                        :supporting-text help :is-error is-err
                        :on-change on-change))
                 wid))
          ((and opts (not allow-add))
           (cons (append
                  (list (jetpacs-text label :style "label")
                        (jetpacs-enum-list
                         wid
                         (mapcar (lambda (o)
                                   (jetpacs-enum-option (plist-get o :label)
                                                        (plist-get o :value)))
                                 opts)
                         :multi-select t
                         :value vals
                         :on-change on-change))
                  (when help
                    (list (jetpacs-text help :style "caption"
                                        :color (if is-err "error" "on_surface_variant")))))
                 wid))
          (t
           (cons (list (jetpacs-text-input
                        wid :value (string-join vals ", ")
                        :single-line t
                        :label label
                        :hint (or (plist-get ef :hint) "Comma-separated values")
                        :supporting-text help :is-error is-err
                        :on-change on-change))
                 wid)))))
      ((or "select" "segmented")
       (let* ((opts (mapcar #'jetpacs-forms--normalize-option
                            (append (plist-get ef :options) nil)))
              (sval (jetpacs-forms--scalar-string val))
              (opt-vals (mapcar (lambda (o) (plist-get o :value)) opts))
              (effective-val (cond ((member sval opt-vals) sval)
                                   ((not req) "")
                                   (opt-vals (car opt-vals))
                                   (t sval))))
         (cond
          ((null opts)
           (cons (list (jetpacs-text-input
                        wid :value (string-replace "\n" " " sval)
                        :single-line t :label label
                        :hint (plist-get ef :hint)
                        :supporting-text help :is-error is-err
                        :on-change on-change))
                 wid))
          ((and (equal type "segmented")
                (<= 2 (length opts) 5)
                (jetpacs-forms--node-advertised-p "segmented_button" target))
           (cons (append
                  (list (jetpacs-text label :style "label")
                        (jetpacs-segmented-button
                         wid
                         (mapcar (lambda (o)
                                   (jetpacs-enum-option (plist-get o :label)
                                                        (plist-get o :value)
                                                        :icon (plist-get o :icon)))
                                 opts)
                         :value (if (member effective-val opt-vals)
                                    effective-val
                                  (car opt-vals))
                         :on-change on-change))
                  (when help
                    (list (jetpacs-text help :style "caption"
                                        :color (if is-err "error" "on_surface_variant")))))
                 wid))
          ((and (<= (length opts) 15)
                (jetpacs-forms--node-advertised-p "dropdown" target))
           (let ((full-opts
                  (if (and (not req) (not (member "" opt-vals)))
                      (cons (jetpacs-enum-option "None" "")
                            (mapcar (lambda (o)
                                      (jetpacs-enum-option (plist-get o :label)
                                                           (plist-get o :value)))
                                    opts))
                    (mapcar (lambda (o)
                              (jetpacs-enum-option (plist-get o :label)
                                                   (plist-get o :value)))
                            opts))))
             (cons (append
                    (list (jetpacs-dropdown
                           wid full-opts
                           :value effective-val
                           :label label
                           :on-change on-change))
                    (when help
                      (list (jetpacs-text help :style "caption"
                                          :color (if is-err "error" "on_surface_variant")))))
                   wid)))
          (t
           (cons (append
                  (list (jetpacs-text label :style "label")
                        (jetpacs-enum-list
                         wid
                         (mapcar (lambda (o)
                                   (jetpacs-enum-option (plist-get o :label)
                                                        (plist-get o :value)))
                                 opts)
                         :value (and (member effective-val opt-vals) effective-val)
                         :allow-add (and (plist-get ef :allow-add) t)
                         :on-change on-change))
                  (when help
                    (list (jetpacs-text help :style "caption"
                                        :color (if is-err "error" "on_surface_variant")))))
                 wid)))))
      ("date"
       (let* ((sval (string-trim (jetpacs-forms--scalar-string val)))
              (today (jetpacs-dates-today
                      (condition-case nil (jetpacs-device-time-zone) (error nil))))
              (valid-date (if (jetpacs-dates-valid-p sval) sval today))
              (pick-action
               (lambda (preset-val)
                 (if-let* ((noop (plist-get session-ctx :noop)))
                     noop
                   (jetpacs-action
                    "jetpacs.forms.pick"
                    :args (append
                           (list :owner (plist-get session-ctx :owner)
                                 :session (plist-get session-ctx :session-id)
                                 :field fid)
                           (when preset-val (list :preset preset-val)))
                    :capture-fields capture-ids)))))
         ;; Non-stateful `date_button' updates session state via `on_pick',
         ;; while quick chips offer 1-tap Today / +1d / +1w / Clear!
         (if (jetpacs-forms--node-advertised-p "date_button" target)
             (cons (append
                    (list
                     (jetpacs-text
                      (format "%s: %s" label (if (string-empty-p sval) "Not set" sval))
                      :style "label")
                     (jetpacs-date-button
                      (if (string-empty-p sval) "Pick date…" sval)
                      (funcall pick-action nil)
                      :value valid-date))
                    (when (jetpacs-forms--node-advertised-p "flow_row" target)
                      (list
                       (apply #'jetpacs-flow-row
                              (append
                               (list
                                (jetpacs-button "Today" (funcall pick-action today)
                                                :variant "tonal")
                                (jetpacs-button "+1d"
                                                (funcall pick-action
                                                         (jetpacs-dates-shift today 1 'day))
                                                :variant "tonal")
                                (jetpacs-button "+1w"
                                                (funcall pick-action
                                                         (jetpacs-dates-shift today 1 'week))
                                                :variant "tonal"))
                               (unless (or req (string-empty-p sval))
                                 (list (jetpacs-button "Clear" (funcall pick-action "")
                                                       :variant "text")))
                               (list :spacing 6 :run-spacing 6)))))
                    (when help
                      (list (jetpacs-text help :style "caption"
                                          :color (if is-err "error" "on_surface_variant")))))
                   nil)
           (cons (list (jetpacs-text-input
                        wid :value (string-replace "\n" " " sval)
                        :single-line t :label label :hint "YYYY-MM-DD"
                        :supporting-text help :is-error is-err
                        :on-change on-change))
                 wid))))
      ("time"
       (let* ((sval (string-trim (jetpacs-forms--scalar-string val)))
              (valid-hm (if (string-match-p "\\`[0-9]\\{2\\}:[0-9]\\{2\\}\\'" sval)
                            sval
                          "09:00"))
              (pick-action
               (lambda (preset-val)
                 (if-let* ((noop (plist-get session-ctx :noop)))
                     noop
                   (jetpacs-action
                    "jetpacs.forms.pick"
                    :args (append
                           (list :owner (plist-get session-ctx :owner)
                                 :session (plist-get session-ctx :session-id)
                                 :field fid)
                           (when preset-val (list :preset preset-val)))
                    :capture-fields capture-ids)))))
         (if (jetpacs-forms--node-advertised-p "time_button" target)
             (cons (append
                    (list
                     (jetpacs-text
                      (format "%s: %s" label (if (string-empty-p sval) "Not set" sval))
                      :style "label")
                     (apply #'jetpacs-row
                            (delq nil
                                  (list
                                   (jetpacs-time-button
                                    (if (string-empty-p sval) "Pick time…" sval)
                                    (funcall pick-action nil)
                                    :value valid-hm)
                                   (when (and (not req) (not (string-empty-p sval)))
                                     (jetpacs-button "Clear" (funcall pick-action "")
                                                     :variant "text"))
                                   :spacing 8))))
                    (when help
                      (list (jetpacs-text help :style "caption"
                                          :color (if is-err "error" "on_surface_variant")))))
                   nil)
           (cons (list (jetpacs-text-input
                        wid :value (string-replace "\n" " " sval)
                        :single-line t :label label :hint "HH:MM"
                        :supporting-text help :is-error is-err
                        :on-change on-change))
                 wid))))
      (_
       (let* ((multiline-p (equal type "multiline"))
              (sval0 (jetpacs-forms--scalar-string val))
              (sval (if multiline-p sval0 (string-replace "\n" " " sval0)))
              (kbd (pcase type
                     ("integer" "number")
                     ((or "decimal" "currency") "decimal")
                     ("email" "email")
                     ("phone" "phone")
                     ("url" "uri")
                     (_ (plist-get ef :keyboard))))
              (pfx (or (plist-get ef :prefix)
                       (and (equal type "currency") "$")))
              (sfx (or (plist-get ef :suffix) (plist-get ef :unit)))
              (hint (or (plist-get ef :hint)
                        (pcase type
                          ("duration" "e.g. 25m or 1h 30m")
                          ("month-day" "MM-DD or YYYY-MM-DD")
                          ("currency" "0.00")
                          (_ nil)))))
         (cons (list (jetpacs-text-input
                      wid :value sval :label label
                      :hint hint
                      :single-line (if multiline-p :json-false t)
                      :min-lines (and multiline-p 3)
                      :password (and (equal type "password") t)
                      :keyboard kbd
                      :prefix pfx :suffix sfx
                      :supporting-text help :is-error is-err
                      :on-change on-change))
               wid))))))

(defun jetpacs-forms--stateful-wire-ids (visible-fields target id-prefix)
  "Pre-compute stateful wire IDs for VISIBLE-FIELDS on TARGET under ID-PREFIX."
  (let (wids)
    (dolist (raw-field visible-fields)
      (let* ((ef (jetpacs-forms--effective-field raw-field))
             (type (plist-get ef :type))
             (fid (plist-get ef :id))
             (wid (jetpacs-forms--wire-id id-prefix fid)))
        (unless (or (and (equal type "date")
                         (jetpacs-forms--node-advertised-p "date_button" target))
                    (and (equal type "time")
                         (jetpacs-forms--node-advertised-p "time_button" target)))
          (push wid wids))))
    (nreverse wids)))

(cl-defun jetpacs-forms--compile-tree
    (form values-table errors-table &key target id-prefix session-ctx
          title-override subtitle-override submit-label-override
          extra-nodes form-error)
  "Compile FORM into a root `column' node for TARGET (`:dialog' or `:app').
Uses VALUES-TABLE, ERRORS-TABLE, ID-PREFIX, SESSION-CTX, TITLE-OVERRIDE,
SUBTITLE-OVERRIDE, SUBMIT-LABEL-OVERRIDE, EXTRA-NODES, and FORM-ERROR."
  (let* ((target (or target :dialog))
         (id-prefix (or id-prefix "jpf"))
         (all-fields (plist-get form :fields))
         (controlling (jetpacs-forms--controlling-fields all-fields))
         (visible (cl-remove-if-not
                   (lambda (f) (jetpacs-forms-field-visible-p f values-table))
                   all-fields))
         (capture-ids (jetpacs-forms--stateful-wire-ids visible target id-prefix))
         (primary-nodes nil)
         (advanced-nodes nil)
         (advanced-has-error nil))
    (dolist (f visible)
      (let* ((compiled (jetpacs-forms--compile-field
                        f values-table errors-table target id-prefix
                        controlling capture-ids session-ctx))
             (nodes (car compiled)))
        (if (plist-get f :advanced)
            (progn
              (when (and errors-table (gethash (plist-get f :id) errors-table))
                (setq advanced-has-error t))
              (setq advanced-nodes (append advanced-nodes nodes)))
          (setq primary-nodes (append primary-nodes nodes)))))
    (let* ((title (or title-override (plist-get form :title)))
           (subtitle (or subtitle-override (plist-get form :subtitle)))
           (submit-lbl (or submit-label-override
                           (plist-get form :submit-label)
                           "Save"))
           (cancel-lbl (or (plist-get form :cancel-label) "Cancel"))
           (noop (plist-get session-ctx :noop))
           (submit-act
            (or noop
                (jetpacs-action
                 "jetpacs.forms.submit"
                 :args (list :owner (plist-get session-ctx :owner)
                             :session (plist-get session-ctx :session-id))
                 :capture-fields capture-ids)))
           (cancel-act (or noop (jetpacs-dialog-dismiss)))
           (more-block
            (when advanced-nodes
              (if (jetpacs-forms--node-advertised-p "collapsible" target)
                  (list (apply #'jetpacs-collapsible
                               (jetpacs-forms--wire-id id-prefix "more")
                               (jetpacs-text "More fields" :style "label")
                               (append advanced-nodes
                                       (list :collapsed
                                             (if advanced-has-error :json-false t)))))
                advanced-nodes))))
      (apply #'jetpacs-column
             (append
              (list (jetpacs-text title :style "title"))
              (when (and (stringp subtitle) (not (string-empty-p subtitle)))
                (list (jetpacs-text subtitle :style "caption"
                                    :color "on_surface_variant")))
              (when (and (stringp form-error) (not (string-empty-p form-error)))
                (list (jetpacs-text form-error :style "caption" :color "error")))
              extra-nodes
              primary-nodes
              more-block
              (list
               (jetpacs-row
                (jetpacs-spacer :weight 1)
                (jetpacs-button cancel-lbl cancel-act :variant "text")
                (jetpacs-button submit-lbl submit-act :variant "filled")
                :spacing 8)
               :spacing 10))))))

(defun jetpacs-forms-render-preview (form &optional initial noop-action)
  "Render FORM as an inline `:app' preview node with optional INITIAL values.
NOOP-ACTION is used for preview buttons and change hooks."
  (let* ((valid (jetpacs-forms-validate-form form))
         (values (jetpacs-forms--seed-values valid initial))
         (noop (or noop-action (jetpacs-action "jetpacs.forms.noop"))))
    (jetpacs-forms--compile-tree
     valid values nil
     :target :app
     :id-prefix "jpfprev"
     :session-ctx (list :noop noop))))

;;;; Live Non-Destructive Dialog Session Runner

(defun jetpacs-forms--merge-captured (session captured-fields)
  "Merge CAPTURED-FIELDS plist from a dialog event into SESSION's `:values'.
Accepts both wire-prefixed field keys (`:jpf-...') and direct field IDs."
  (when captured-fields
    (let ((values (plist-get session :values))
          (id-prefix (plist-get session :id-prefix)))
      (dolist (f (plist-get (plist-get session :form) :fields))
        (let* ((fid (plist-get f :id))
               (wid (jetpacs-forms--wire-id id-prefix fid))
               (wkw (intern (concat ":" wid)))
               (fkw (intern (concat ":" fid))))
          (cond
           ((plist-member captured-fields wkw)
            (puthash fid (plist-get captured-fields wkw) values))
           ((plist-member captured-fields fkw)
            (puthash fid (plist-get captured-fields fkw) values))))))))

(defun jetpacs-forms--show-session (session)
  "Present or re-present SESSION under a fresh monotonic `dialog_id'."
  (let* ((owner (plist-get session :owner))
         (form (plist-get session :form))
         (style (or (plist-get session :style)
                    (plist-get form :style)
                    "dialog"))
         (spec (jetpacs-forms--compile-tree
                form
                (plist-get session :values)
                (plist-get session :errors)
                :target :dialog
                :id-prefix (plist-get session :id-prefix)
                :session-ctx (list :owner owner
                                   :session-id (plist-get session :session-id))
                :title-override (plist-get session :title)
                :subtitle-override (plist-get session :subtitle)
                :submit-label-override (plist-get session :submit-label)
                :extra-nodes (plist-get session :extra-nodes)
                :form-error (plist-get session :form-error)))
         (dialog-id (format "jpform-%s-%d"
                            (replace-regexp-in-string "[^A-Za-z0-9_-]" "-" owner)
                            (cl-incf jetpacs-forms--seq)))
         (session-id (plist-get session :session-id)))
    (puthash owner session jetpacs-forms--sessions)
    (jetpacs-dialog-slot-show
     dialog-id spec
     :owner owner
     :params (plist-get session :params)
     :style style
     :on-submit
     (lambda (captured-fields)
       (jetpacs-forms--on-submit
        (list :args (list :owner owner :session session-id)
              :fields captured-fields)))
     :on-conclude
     (lambda (status _result _error)
       ;; Only a user dismissal clears the session; re-shows replace `:session'
       ;; or keep the same `:session-id' while abandoning the prior request.
       (let ((live (gethash owner jetpacs-forms--sessions)))
         (when (and live
                    (equal (plist-get live :session-id) session-id)
                    (equal status "dismissed"))
           (remhash owner jetpacs-forms--sessions)
           (when-let* ((on-cancel (plist-get live :on-cancel)))
             (funcall on-cancel))))))))

(cl-defun jetpacs-forms-open
    (form-or-id &key owner params initial title subtitle style submit-label
                extra-nodes validate-fn on-submit on-cancel)
  "Open resolved FORM-OR-ID as a non-destructively validated dialog or sheet.
OWNER defaults to the form's `:owner' or `jetpacs-current-owner'.
PARAMS stores opening event parameters, INITIAL seeds values, and TITLE,
SUBTITLE, STYLE, SUBMIT-LABEL, and EXTRA-NODES customize presentation.
VALIDATE-FN receives the validated plist before closing; ON-SUBMIT receives
`(VALUES-PLIST PARAMS)' on commit; ON-CANCEL runs on user dismissal."
  (let* ((form (jetpacs-forms-resolve form-or-id))
         (eff-owner (or owner
                        (plist-get form :owner)
                        jetpacs-current-owner
                        "jetpacs"))
         (session-id (format "s-%d" (cl-incf jetpacs-forms--seq)))
         (session
          (list :session-id session-id
                :owner eff-owner
                :params params
                :form form
                :id-prefix "jpf"
                :values (jetpacs-forms--seed-values form initial)
                :errors (make-hash-table :test #'equal)
                :form-error nil
                :title title
                :subtitle subtitle
                :style style
                :submit-label submit-label
                :extra-nodes extra-nodes
                :validate-fn (or validate-fn (plist-get form :validate-fn))
                :on-submit on-submit
                :on-cancel on-cancel)))
    (jetpacs-forms--show-session session)))

(defun jetpacs-forms-evaluate-submission (form values-table &optional validate-fn)
  "Validate visible fields of FORM against VALUES-TABLE and optional VALIDATE-FN.
Returns `(:ok t :values PLIST :extra-org-properties ALIST)' on success, or
`(:ok nil :errors HASH-TABLE :form-error STRING-OR-NIL)' when invalid."
  (let ((errors (make-hash-table :test #'equal))
        (out nil)
        (extra-props nil)
        (form-error nil))
    (dolist (f (plist-get form :fields))
      (when (jetpacs-forms-field-visible-p f values-table)
        (let* ((fid (plist-get f :id))
               (raw (gethash fid values-table))
               (res (jetpacs-forms-validate-value f raw)))
          (if (eq (car res) 'error)
              (puthash fid (cdr res) errors)
            (let ((typed (cdr res)))
              (setq out (plist-put out (intern (concat ":" fid)) typed))
              (when-let* ((prop (plist-get f :org-property)))
                (let ((prop-str
                       (cond
                        ((null typed) "")
                        ((eq typed t) "yes")
                        ((listp typed) (string-join (mapcar #'jetpacs-forms--scalar-string typed) ", "))
                        (t (jetpacs-forms--scalar-string typed)))))
                  (push (cons (upcase prop) prop-str) extra-props))))))))
    (when (and (zerop (hash-table-count errors)) validate-fn)
      (condition-case err
          (let (( verdict (funcall validate-fn out)))
            (cond
             ((stringp verdict) (setq form-error verdict))
             ((consp verdict)
              (dolist (cell verdict)
                (if (and (consp cell) (stringp (car cell)) (stringp (cdr cell)))
                    (puthash (car cell) (cdr cell) errors)
                  (when (stringp cell) (setq form-error cell)))))))
        (error (setq form-error (error-message-string err)))))
    (if (and (zerop (hash-table-count errors)) (null form-error))
        (list :ok t
              :values (plist-put out :extra-org-properties (nreverse extra-props))
              :extra-org-properties (nreverse extra-props))
      (list :ok nil :errors errors :form-error form-error))))

;;;; Action Handlers

(defun jetpacs-forms--live-session (args)
  "Return active session matching `:owner' and `:session' in ARGS, or nil."
  (let* ((owner (plist-get args :owner))
         (sid (plist-get args :session))
         (session (and (stringp owner) (gethash owner jetpacs-forms--sessions))))
    (and session
         (equal (plist-get session :session-id) sid)
         session)))

(defun jetpacs-forms--on-change (params)
  "Handle live `:when'-controlling field change in PARAMS."
  (let ((args (plist-get params :args)))
    (when-let* ((session (jetpacs-forms--live-session args)))
      (jetpacs-forms--merge-captured session (plist-get params :fields))
      (when-let* ((fid (plist-get args :field)))
        ;; `on_change' injects the fresh value in `args.value' too.
        (when (plist-member args :value)
          (puthash fid (plist-get args :value) (plist-get session :values)))
        (remhash fid (plist-get session :errors)))
      (plist-put session :form-error nil)
      ;; Advance session-id before re-show so the abandoned predecessor's
      ;; 1301 callback cannot touch the active session.
      (plist-put session :session-id (format "s-%d" (cl-incf jetpacs-forms--seq)))
      (jetpacs-forms--show-session session))))

(defun jetpacs-forms--on-pick (params)
  "Handle `date_button', `time_button', or quick-date chip pick in PARAMS."
  (let ((args (plist-get params :args)))
    (when-let* ((session (jetpacs-forms--live-session args))
                (fid (plist-get args :field)))
      (jetpacs-forms--merge-captured session (plist-get params :fields))
      (let ((picked (if (plist-member args :preset)
                        (plist-get args :preset)
                      (plist-get args :value))))
        (when (stringp picked)
          (puthash fid picked (plist-get session :values))
          (remhash fid (plist-get session :errors))))
      (plist-put session :form-error nil)
      (plist-put session :session-id (format "s-%d" (cl-incf jetpacs-forms--seq)))
      (jetpacs-forms--show-session session))))

(defun jetpacs-forms--on-submit (params)
  "Validate and either commit or non-destructively re-show the form in PARAMS."
  (let ((args (plist-get params :args)))
    (when-let* ((session (jetpacs-forms--live-session args)))
      (jetpacs-forms--merge-captured session (plist-get params :fields))
      (let ((eval-res (jetpacs-forms-evaluate-submission
                       (plist-get session :form)
                       (plist-get session :values)
                       (plist-get session :validate-fn))))
        (if (not (plist-get eval-res :ok))
            (progn
              (plist-put session :errors (plist-get eval-res :errors))
              (plist-put session :form-error (plist-get eval-res :form-error))
              (plist-put session :session-id
                         (format "s-%d" (cl-incf jetpacs-forms--seq)))
              (jetpacs-forms--show-session session))
          (let ((owner (plist-get session :owner))
                (on-submit (plist-get session :on-submit))
                (open-params (plist-get session :params))
                (validated (plist-get eval-res :values)))
            ;; Detach session and close the form dialog BEFORE running
            ;; `on-submit', so `on-submit' may freely open a follow-up dialog
            ;; on the same owner's slot without being cancelled.
            (remhash owner jetpacs-forms--sessions)
            (jetpacs-dialog-slot-close owner)
            (when on-submit
              (condition-case err
                  (funcall on-submit validated open-params)
                (error
                 (message "jetpacs-forms: submit handler failed for %s: %s"
                          owner (jetpacs-error-label err))
                 (jetpacs-toast (jetpacs-error-label err)))))))))))

(defun jetpacs-forms--on-noop (_params)
  "Ignore preview-only form interactions."
  nil)

;;;; Lifecycle & Registration

(defun jetpacs-forms-unregister-owner (owner)
  "Remove dynamically registered types, presets, and live sessions for OWNER."
  (remhash owner jetpacs-forms--sessions)
  (let (drop-types drop-presets)
    (maphash (lambda (k v)
               (when (equal (plist-get v :owner) owner)
                 (push k drop-types)))
             jetpacs-forms--types)
    (dolist (k drop-types) (remhash k jetpacs-forms--types))
    (maphash (lambda (k v)
               (when (equal (plist-get v :owner) owner)
                 (push k drop-presets)))
             jetpacs-forms--presets)
    (dolist (k drop-presets) (remhash k jetpacs-forms--presets))))

(defun jetpacs-forms--on-teardown (owner)
  "Clean up live form sessions for torn-down OWNER."
  (remhash owner jetpacs-forms--sessions))

(defun jetpacs-forms-reset ()
  "Clear live form sessions and re-register core form actions."
  (clrhash jetpacs-forms--sessions)
  (jetpacs-forms-register))

(defconst jetpacs-forms--verbs
  '("jetpacs.forms.submit" "jetpacs.forms.change"
    "jetpacs.forms.pick" "jetpacs.forms.noop")
  "Wire actions owned by `jetpacs-forms'.")

(defun jetpacs-forms-register ()
  "Register the shared `jetpacs.forms.*' wire actions."
  (with-jetpacs-owner jetpacs-forms-owner
    (jetpacs-defaction
     "jetpacs.forms.submit" #'jetpacs-forms--on-submit
     :args '((:name owner :type "text" :required t)
             (:name session :type "text" :required t))
     :doc "Validate and commit or re-render an active Jetpacs form dialog")
    (jetpacs-defaction
     "jetpacs.forms.change" #'jetpacs-forms--on-change
     :args '((:name owner :type "text" :required t)
             (:name session :type "text" :required t)
             (:name field :type "text" :required t)
             (:name value :type "any"))
     :doc "Re-evaluate conditional form visibility after a field change")
    (jetpacs-defaction
     "jetpacs.forms.pick" #'jetpacs-forms--on-pick
     :args '((:name owner :type "text" :required t)
             (:name session :type "text" :required t)
             (:name field :type "text" :required t)
             (:name preset :type "text")
             (:name value :type "text"))
     :doc "Apply a picked date or time value into an active Jetpacs form")
    (jetpacs-defaction
     "jetpacs.forms.noop" #'jetpacs-forms--on-noop
     :args '((:name value :type "any"))
     :doc "Accept preview-only interactions in inline form previews")))

(add-hook 'jetpacs-teardown-functions #'jetpacs-forms--on-teardown)
(add-hook 'jetpacs-reset-functions #'jetpacs-forms-reset)

(jetpacs-forms-register)

(defun jetpacs-forms-unload-function ()
  "Unload hygiene for `jetpacs-forms'."
  (remove-hook 'jetpacs-teardown-functions #'jetpacs-forms--on-teardown)
  (remove-hook 'jetpacs-reset-functions #'jetpacs-forms-reset)
  (dolist (v jetpacs-forms--verbs) (jetpacs-undefaction v))
  nil)

(provide 'jetpacs-forms)
;;; jetpacs-forms.el ends here
