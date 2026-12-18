;;; jetpacs-notifications.el --- Typed, user-configurable notification & reminder engine -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; Application-neutral notification & reminder preset schema, validation,
;; `{{variable}}' template interpolation, user override store, inline simulated
;; Android shade / snackbar preview compiler, and runtime compilers for:
;;
;; 1. Live `notification:*' shade surfaces (EBP SPEC §13.4 & §18.5);
;; 2. Owner-scoped durable `reminders.set' alarms (EBP SPEC §18.6);
;; 3. In-app ephemeral snackbars and toasts (EBP SPEC §18).
;;
;; Key guarantees:
;; - Inert data only: notification specifications and user overrides are
;;   versioned Lisp plists (`:schema-version 1') and are never passed to `eval'.
;; - Safe template interpolation: `{{var}}' placeholders substitute scalar
;;   values without evaluating arbitrary Elisp expressions.
;; - Non-destructive overrides & muting: downstream presets remain resilient to
;;   upstream updates (newly added action slots merge cleanly), and setting
;;   `:enabled nil' on any preset cleanly suppresses live surfaces, projected
;;   reminders, or snackbars without code edits.
;; - Strict EBP conformance: compiled `notification:*' surfaces emit only
;;   `jetpacs-notification-node-types' and closed §18.5 `notification_meta'
;;   fields; compiled §18.6 reminders automatically omit `:actions' and
;;   `:open_surface' when `reminders.actions' is ungranted on the active session.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'jetpacs-widgets)
(require 'jetpacs-surfaces)
(require 'jetpacs-shell)
(require 'jetpacs-device)

(defgroup jetpacs-notifications nil
  "Typed, user-configurable notifications and reminders for Jetpacs."
  :group 'jetpacs)

(defconst jetpacs-notifications-owner "jetpacs.notifications"
  "Action owner for shared preview-only `jetpacs.notifications.*' verbs.")

(defconst jetpacs-notifications-schema-version 1
  "Current inert schema version for `jetpacs-notifications' specifications.")

(defconst jetpacs-notifications-kinds '("surface" "reminder" "snackbar")
  "Notification target kinds supported by `jetpacs-notifications'.")

(defconst jetpacs-notifications-priorities
  '("min" "low" "default" "high" "max")
  "Closed EBP §18.5 notification priority hints.")

(defconst jetpacs-notifications-categories
  '("" "alarm" "reminder" "stopwatch" "status" "progress"
    "message" "event" "recommendation" "social" "promo")
  "Standard EBP §18.5 notification category identifiers.")

(defconst jetpacs-notifications-chronometer-modes
  '("none" "count_up" "count_down")
  "Supported chronometer modes for `notification:*' surfaces.")

(defconst jetpacs-notifications-offline-policies
  '("auto" "wake" "queue" "drop")
  "Supported offline admission policy settings for notification actions.")

(defconst jetpacs-notifications-snackbar-variants
  '("snackbar" "toast")
  "Presentation variants for `:kind \"snackbar\"' presets.")

(defconst jetpacs-notifications-snackbar-durations
  '("short" "long" "indefinite")
  "Supported snackbar durations for `:kind \"snackbar\"' presets.")

(defconst jetpacs-notifications-action-icons
  '("" "check" "close" "reply" "send" "snooze" "alarm" "star"
    "refresh" "edit" "delete" "share" "add" "open_in_new"
    "pause" "play_arrow" "info" "search")
  "Curated Material & Android shade action icon identifiers.")

(defcustom jetpacs-notifications-user-overrides nil
  "Alist mapping preset notification ID strings to customized spec plists.
Edited interactively through Jetpacs Notification Lab or Emacs Customize."
  :type '(alist :key-type string :value-type sexp)
  :group 'jetpacs-notifications)

(defcustom jetpacs-notifications-user-notifications nil
  "Alist mapping user-authored notification ID strings to spec plists.
Created and edited through Jetpacs Notification Lab."
  :type '(alist :key-type string :value-type sexp)
  :group 'jetpacs-notifications)

(defcustom jetpacs-notifications-persist-via-custom nil
  "When non-nil, Notification Lab saves edits via `customize-save-variable'."
  :type 'boolean
  :group 'jetpacs-notifications)

;;;; Registries

(defvar jetpacs-notifications--presets (make-hash-table :test #'equal)
  "Map of registered preset notification ID string -> canonical spec plist.")

;;;; Scalar, Bool & Pair Normalization Helpers

(defun jetpacs-notifications--bool (val default)
  "Normalize Lisp or JSON boolean VAL to t or nil (DEFAULT if unset)."
  (cond
   ((eq val :unset) default)
   ((or (null val) (eq val :json-false) (equal val "false")) nil)
   (t t)))

(defun jetpacs-notifications--scalar-string (val)
  "Format scalar VAL into a clean interpolation string."
  (cond
   ((null val) "")
   ((eq val :json-false) "false")
   ((eq val t) "true")
   ((stringp val) val)
   ((numberp val) (number-to-string val))
   ((symbolp val) (symbol-name val))
   (t (format "%s" val))))

(defun jetpacs-notifications--normalize-vars (raw)
  "Normalize plist or alist RAW into a `((\"var\" . \"val\") ...)' alist."
  (cond
   ((null raw) nil)
   ;; Keyword or symbol plist `(:task "Write" :count 2)'
   ((and (consp raw) (or (keywordp (car raw)) (symbolp (car raw))))
    (let ((p raw) out)
      (while p
        (let* ((k0 (pop p))
               (v0 (pop p))
               (k (string-trim-left (symbol-name k0) ":"))
               (v (jetpacs-notifications--scalar-string v0)))
          (unless (string-empty-p k)
            (setf (alist-get k out nil nil #'equal) v))))
      (nreverse out)))
   ;; Alist `(("task" . "Write") (:count . 2))'
   ((listp raw)
    (let (out)
      (dolist (cell raw)
        (when (consp cell)
          (let* ((k0 (car cell))
                 (k (cond ((keywordp k0) (string-trim-left (symbol-name k0) ":"))
                          ((symbolp k0) (symbol-name k0))
                          ((stringp k0) (string-trim k0))
                          (t "")))
                 (v (jetpacs-notifications--scalar-string (cdr cell))))
            (unless (string-empty-p k)
              (unless (string-match-p "\\`[A-Za-z0-9_.-]+\\'" k)
                (error "Variable name %S must match [A-Za-z0-9_.-]+" k))
              (setf (alist-get k out nil nil #'equal) v)))))
      (nreverse out)))
   (t (error "Invalid sample-vars %S" raw))))

(defun jetpacs-notifications--normalize-static-args (raw)
  "Normalize static action args RAW into `((\"key\" . SCALAR) ...)' alist."
  (cond
   ((null raw) nil)
   ((and (consp raw) (keywordp (car raw)))
    (let ((p raw) out)
      (while p
        (let* ((k (string-trim-left (symbol-name (pop p)) ":"))
               (v (pop p)))
          (unless (and (stringp k) (jetpacs-identifier-p k))
            (error "Action arg key %S must be a valid identifier" k))
          (unless (or (stringp v) (numberp v) (booleanp v) (eq v :json-false))
            (error "Action arg %s must be a scalar value" k))
          (setf (alist-get k out nil nil #'equal) v)))
      (nreverse out)))
   ((listp raw)
    (let (out)
      (dolist (cell raw)
        (unless (and (consp cell) (stringp (car cell))
                     (jetpacs-identifier-p (car cell)))
          (error "Invalid static action arg entry %S" cell))
        (let ((v (cdr cell)))
          (unless (or (stringp v) (numberp v) (booleanp v) (eq v :json-false))
            (error "Action arg %s must be a scalar value" (car cell)))
          (setf (alist-get (car cell) out nil nil #'equal) v)))
      (nreverse out)))
   (t (error "Invalid static action :args %S" raw))))

(defun jetpacs-notifications--alist-to-plist (alist)
  "Convert `((\"key\" . VAL) ...)' ALIST to keyword plist `(:key VAL ...)'."
  (let (out)
    (dolist (cell alist)
      (when (and (consp cell) (stringp (car cell)) (not (string-empty-p (car cell))))
        (setq out (nconc out (list (intern (concat ":" (car cell))) (cdr cell))))))
    out))

(defun jetpacs-notifications--merge-plists (base override)
  "Return keyword plist merging OVERRIDE onto BASE."
  (let ((acc (copy-sequence base))
        (p override))
    (while p
      (let ((k (pop p))
            (v (pop p)))
        (setq acc (plist-put acc k v))))
    acc))

;;;; Safe `{{var}}' Template Interpolation

(defun jetpacs-notifications-interpolate (template &optional vars sample-vars)
  "Interpolate `{{name}}' tokens in TEMPLATE using VARS then SAMPLE-VARS.
TEMPLATE may be nil or a string.  Never evaluates Elisp forms."
  (if (not (stringp template))
      ""
    (let* ((primary (jetpacs-notifications--normalize-vars vars))
           (fallback (jetpacs-notifications--normalize-vars sample-vars))
           (lookup (lambda (name)
                     (cond
                      ((assoc name primary) (cdr (assoc name primary)))
                      ((assoc name fallback) (cdr (assoc name fallback)))
                      (t "")))))
      (replace-regexp-in-string
       "{{\\([A-Za-z0-9_.-]+\\)}}"
       (lambda (m)
         (funcall lookup (match-string 1 m)))
       template t t))))

(defun jetpacs-notifications-template-vars (spec)
  "Return sorted distinct `{{var}}' names referenced or seeded in SPEC."
  (let ((seen (make-hash-table :test #'equal))
        names)
    (cl-labels ((scan-str (s)
                  (when (stringp s)
                    (let ((pos 0))
                      (while (string-match "{{\\([A-Za-z0-9_.-]+\\)}}" s pos)
                        (let ((nm (match-string 1 s)))
                          (unless (gethash nm seen)
                            (puthash nm t seen)
                            (push nm names)))
                        (setq pos (match-end 0)))))))
      (scan-str (plist-get spec :title))
      (scan-str (plist-get spec :body))
      (dolist (ln (plist-get spec :extra-lines))
        (scan-str ln))
      (dolist (act (plist-get spec :actions))
        (scan-str (plist-get act :label)))
      (dolist (cell (jetpacs-notifications--normalize-vars
                     (plist-get spec :sample-vars)))
        (unless (gethash (car cell) seen)
          (puthash (car cell) t seen)
          (push (car cell) names))))
    (sort names #'string<)))

;;;; Schema Validation

(defun jetpacs-notifications--check-open-surface (val what)
  "Validate optional `app:<id>' surface target VAL for WHAT."
  (when (and val (not (equal val "")))
    (unless (and (stringp val)
                 (jetpacs-identifier-p val)
                 (string-match-p "\\`app:[[:alnum:]]" val))
      (error "%s must be an `app:<name>' surface identifier, got %S" what val))
    val))

(defun jetpacs-notifications-validate-action (action)
  "Validate inert notification ACTION plist and return a canonical copy."
  (unless (and (consp action) (keywordp (car action)))
    (error "Notification action must be a plist, got %S" action))
  (let* ((id (plist-get action :id))
         (label (plist-get action :label))
         (verb (or (plist-get action :action) "jetpacs.notifications.noop"))
         (icon (let ((ic (plist-get action :icon)))
                 (and (stringp ic) (not (string-empty-p (string-trim ic)))
                      (string-trim ic))))
         (enabled (jetpacs-notifications--bool
                   (if (plist-member action :enabled)
                       (plist-get action :enabled)
                     :unset)
                   t))
         (dismiss (jetpacs-notifications--bool
                   (if (plist-member action :dismiss)
                       (plist-get action :dismiss)
                     :unset)
                   nil))
         (open-surface (jetpacs-notifications--check-open-surface
                        (plist-get action :open-surface)
                        "Action :open-surface"))
         (static-args (jetpacs-notifications--normalize-static-args
                       (plist-get action :args)))
         (raw-input (plist-get action :input))
         (norm-input
          (when raw-input
            (unless (and (consp raw-input) (keywordp (car raw-input)))
              (error "Action :input must be a plist (:key ID :hint STR), got %S"
                     raw-input))
            (let ((ikey (let ((k (plist-get raw-input :key)))
                          (if (and (stringp k) (not (string-empty-p (string-trim k))))
                              (string-trim k)
                            "reply")))
                  (ihint (let ((h (plist-get raw-input :hint)))
                           (if (stringp h) h ""))))
              (unless (jetpacs-identifier-p ikey)
                (error "Action :input :key must be a valid EBP identifier, got %S" ikey))
              (list :key ikey :hint ihint)))))
    (unless (and (stringp id) (string-match-p "\\`[A-Za-z0-9_.-]+\\'" id))
      (error "Action :id must match [A-Za-z0-9_.-]+, got %S" id))
    (unless (and (stringp label) (not (string-empty-p (string-trim label))))
      (error "Action %s requires a non-empty :label string" id))
    (unless (and (stringp verb) (jetpacs-identifier-p verb))
      (error "Action %s :action must be a valid EBP action identifier, got %S"
             id verb))
    (when icon
      (unless (jetpacs-identifier-p icon)
        (error "Action %s :icon must be a valid EBP identifier, got %S" id icon)))
    (append (list :id id
                  :label (string-trim label)
                  :action verb
                  :enabled enabled
                  :dismiss dismiss)
            (when icon (list :icon icon))
            (when open-surface (list :open-surface open-surface))
            (when static-args (list :args static-args))
            (when norm-input (list :input norm-input)))))

(defun jetpacs-notifications-validate-spec (spec)
  "Validate inert notification SPEC plist and return a canonical copy."
  (unless (and (consp spec) (keywordp (car spec)))
    (error "Notification spec must be a plist, got %S" spec))
  (let* ((version (or (plist-get spec :schema-version)
                      jetpacs-notifications-schema-version))
         (id (plist-get spec :id))
         (owner (or (plist-get spec :owner) "user"))
         (kind (or (plist-get spec :kind) "surface"))
         (label (or (and (stringp (plist-get spec :label))
                         (not (string-empty-p (string-trim (plist-get spec :label))))
                         (string-trim (plist-get spec :label)))
                    id))
         (enabled (jetpacs-notifications--bool
                   (if (plist-member spec :enabled)
                       (plist-get spec :enabled)
                     :unset)
                   t))
         (surface-name
          (let ((sn (plist-get spec :surface-name)))
            (cond
             ((and (stringp sn) (not (string-empty-p (string-trim sn))))
              (string-trim-left (string-trim sn) "notification:"))
             ((stringp id)
              (replace-regexp-in-string "[^A-Za-z0-9_.-]" "-" id))
             (t "default"))))
         (channel (let ((ch (plist-get spec :channel)))
                    (if (and (stringp ch) (not (string-empty-p (string-trim ch))))
                        (string-trim ch)
                      "default")))
         (priority (or (plist-get spec :priority) "default"))
         (category (let ((cat (plist-get spec :category)))
                     (if (and (stringp cat) (not (string-empty-p (string-trim cat))))
                         (string-trim cat)
                       "")))
         (ongoing (jetpacs-notifications--bool
                   (if (plist-member spec :ongoing)
                       (plist-get spec :ongoing)
                     :unset)
                   nil))
         (chrono (or (plist-get spec :chronometer) "none"))
         (title (if (stringp (plist-get spec :title))
                    (plist-get spec :title)
                  ""))
         (body (if (stringp (plist-get spec :body))
                   (plist-get spec :body)
                 ""))
         (extra-lines
          (let ((raw (plist-get spec :extra-lines)))
            (when raw
              (unless (or (listp raw) (vectorp raw))
                (error "Property :extra-lines must be a list of strings"))
              (seq-filter (lambda (s) (and (stringp s) (not (string-empty-p s))))
                          (append raw nil)))))
         (variant (or (plist-get spec :variant) "snackbar"))
         (duration (or (plist-get spec :duration) "short"))
         (open-surface (jetpacs-notifications--check-open-surface
                        (plist-get spec :open-surface)
                        "Spec :open-surface"))
         (when-offline (let ((wo (plist-get spec :when-offline)))
                         (cond ((null wo) "auto")
                               ((symbolp wo) (symbol-name wo))
                               ((stringp wo) wo)
                               (t (error "Invalid :when-offline %S" wo)))))
         (ttl-s (if (plist-member spec :ttl-s) (plist-get spec :ttl-s) 3600))
         (sample-vars (jetpacs-notifications--normalize-vars
                       (plist-get spec :sample-vars)))
         (seen-aids (make-hash-table :test #'equal))
         (norm-actions
          (mapcar (lambda (a)
                    (let* ((na (jetpacs-notifications-validate-action a))
                           (aid (plist-get na :id)))
                      (when (gethash aid seen-aids)
                        (error "Duplicate action :id %S in %s" aid id))
                      (puthash aid t seen-aids)
                      na))
                  (append (plist-get spec :actions) nil))))
    (unless (eql version jetpacs-notifications-schema-version)
      (error "Unsupported :schema-version %S" version))
    (unless (and (stringp id) (not (string-empty-p (string-trim id))))
      (error "Notification :id must be a non-empty string"))
    (unless (and (stringp owner) (not (string-empty-p (string-trim owner))))
      (error "Notification :owner must be a non-empty string"))
    (unless (member kind jetpacs-notifications-kinds)
      (error "Notification :kind must be one of %S, got %S"
             jetpacs-notifications-kinds kind))
    (unless (jetpacs-identifier-p surface-name)
      (error "Notification :surface-name must be a valid identifier, got %S"
             surface-name))
    (unless (jetpacs-identifier-p channel)
      (error "Notification :channel must be a valid EBP identifier, got %S"
             channel))
    (unless (member priority jetpacs-notifications-priorities)
      (error "Notification :priority must be one of %S, got %S"
             jetpacs-notifications-priorities priority))
    (when (not (string-empty-p category))
      (unless (jetpacs-identifier-p category)
        (error "Notification :category must be a valid EBP identifier, got %S"
               category)))
    (unless (member chrono jetpacs-notifications-chronometer-modes)
      (error "Notification :chronometer must be one of %S, got %S"
             jetpacs-notifications-chronometer-modes chrono))
    (unless (member variant jetpacs-notifications-snackbar-variants)
      (error "Notification :variant must be one of %S, got %S"
             jetpacs-notifications-snackbar-variants variant))
    (unless (member duration jetpacs-notifications-snackbar-durations)
      (error "Notification :duration must be one of %S, got %S"
             jetpacs-notifications-snackbar-durations duration))
    (unless (member when-offline jetpacs-notifications-offline-policies)
      (error "Notification :when-offline must be one of %S, got %S"
             jetpacs-notifications-offline-policies when-offline))
    (unless (and (integerp ttl-s) (> ttl-s 0))
      (error "Notification :ttl-s must be a positive integer, got %S" ttl-s))
    (if (equal kind "snackbar")
        (when (and (string-empty-p (string-trim body))
                   (string-empty-p (string-trim title)))
          (error "Snackbar notification %s requires :body or :title text" id))
      (when (string-empty-p (string-trim title))
        (error "Notification %s (:kind %s) requires a non-empty :title" id kind)))
    (append
     (list :schema-version jetpacs-notifications-schema-version
           :id (string-trim id)
           :owner (string-trim owner)
           :kind kind
           :label label
           :enabled enabled
           :surface-name surface-name
           :channel channel
           :priority priority
           :category category
           :ongoing ongoing
           :chronometer chrono
           :title title
           :body body
           :variant variant
           :duration duration
           :when-offline when-offline
           :ttl-s ttl-s)
     (when open-surface (list :open-surface open-surface))
     (when extra-lines (list :extra-lines extra-lines))
     (when sample-vars (list :sample-vars sample-vars))
     (when norm-actions (list :actions norm-actions)))))

;;;; Preset, User Override & Standalone Notification Store

(defun jetpacs-notifications-register-preset (spec)
  "Register canonical notification preset SPEC (`:schema-version 1' plist).
Returns SPEC's normalized `:id'."
  (let* ((valid (jetpacs-notifications-validate-spec spec))
         (id (plist-get valid :id)))
    (puthash id valid jetpacs-notifications--presets)
    id))

(defun jetpacs-notifications-preset (id)
  "Return registered preset notification plist for ID, or nil."
  (gethash id jetpacs-notifications--presets))

(defun jetpacs-notifications-presets (&optional owner)
  "Return registered presets sorted by `:id', optionally for OWNER."
  (let (acc)
    (maphash (lambda (_id spec)
               (when (or (null owner)
                         (equal (plist-get spec :owner) owner))
                 (push spec acc)))
             jetpacs-notifications--presets)
    (sort acc (lambda (a b)
                (string< (plist-get a :id) (plist-get b :id))))))

(defun jetpacs-notifications--persist-custom-var (sym val)
  "Update customization variable SYM to VAL, saving when configured."
  (set-default sym val)
  (set sym val)
  (when (and jetpacs-notifications-persist-via-custom
             (or custom-file user-init-file))
    (ignore-errors (customize-save-variable sym val))))

(defun jetpacs-notifications-save-override (id spec)
  "Save validated user override SPEC for preset ID."
  (let* ((clean (jetpacs-notifications-validate-spec
                 (plist-put (copy-sequence spec) :id id)))
         (next (cons (cons id clean)
                     (cl-remove id jetpacs-notifications-user-overrides
                                :key #'car :test #'equal))))
    (jetpacs-notifications--persist-custom-var
     'jetpacs-notifications-user-overrides next)
    clean))

(defun jetpacs-notifications-reset-override (id)
  "Remove any saved user override for preset ID, restoring its default."
  (let ((next (cl-remove id jetpacs-notifications-user-overrides
                         :key #'car :test #'equal)))
    (jetpacs-notifications--persist-custom-var
     'jetpacs-notifications-user-overrides next)))

(defun jetpacs-notifications-save-user-notification (spec)
  "Save standalone user-authored notification SPEC."
  (let* ((clean (jetpacs-notifications-validate-spec spec))
         (id (plist-get clean :id))
         (next (cons (cons id clean)
                     (cl-remove id jetpacs-notifications-user-notifications
                                :key #'car :test #'equal))))
    (jetpacs-notifications--persist-custom-var
     'jetpacs-notifications-user-notifications next)
    clean))

(defun jetpacs-notifications-delete-user-notification (id)
  "Delete standalone user-authored notification ID."
  (let ((next (cl-remove id jetpacs-notifications-user-notifications
                         :key #'car :test #'equal)))
    (jetpacs-notifications--persist-custom-var
     'jetpacs-notifications-user-notifications next)))

(defun jetpacs-notifications-resolve (spec-or-id)
  "Resolve SPEC-OR-ID (preset ID, user notification ID, or inline spec plist).
Merges any matching entry in `jetpacs-notifications-user-overrides' while
appending newly introduced preset `:actions' so upstream capabilities stay
discoverable."
  (let* ((base (if (stringp spec-or-id)
                   (or (gethash spec-or-id jetpacs-notifications--presets)
                       (cdr (assoc spec-or-id jetpacs-notifications-user-notifications))
                       (error "Unknown notification %S" spec-or-id))
                 (jetpacs-notifications-validate-spec spec-or-id)))
         (id (plist-get base :id))
         (override (cdr (assoc id jetpacs-notifications-user-overrides))))
    (if (null override)
        base
      (let* ((ov-raw (jetpacs-notifications--merge-plists base override))
             (ov (jetpacs-notifications-validate-spec ov-raw))
             (ov-actions (plist-get ov :actions))
             (ov-aids (mapcar (lambda (a) (plist-get a :id)) ov-actions))
             (missing-preset-actions
              (cl-remove-if (lambda (pa)
                              (member (plist-get pa :id) ov-aids))
                            (plist-get base :actions)))
             (merged (copy-sequence ov)))
        (when (or ov-actions missing-preset-actions)
          (setq merged (plist-put merged :actions
                                  (append ov-actions missing-preset-actions))))
        (when (plist-get base :owner)
          (setq merged (plist-put merged :owner (plist-get base :owner))))
        merged))))

(defun jetpacs-notifications-enabled-p (spec-or-id)
  "Return non-nil when resolved SPEC-OR-ID has `:enabled' set to non-nil."
  (let ((resolved (jetpacs-notifications-resolve spec-or-id)))
    (and (plist-get resolved :enabled) t)))

(defun jetpacs-notifications-surface-id (spec-or-id)
  "Return full `notification:<name>' surface ID for SPEC-OR-ID."
  (let ((resolved (jetpacs-notifications-resolve spec-or-id)))
    (concat "notification:" (plist-get resolved :surface-name))))

;;;; Runtime Offline Policy & Action Compilation

(defun jetpacs-notifications-effective-offline-policy (policy-setting)
  "Resolve POLICY-SETTING (`auto', `wake', `queue', `drop') for this session."
  (pcase policy-setting
    ("drop" "drop")
    ("wake" (if (jetpacs-granted-p "offline.wake") "wake" "queue"))
    ("queue" "queue")
    (_ (if (jetpacs-granted-p "offline.wake") "wake" "queue"))))

(defun jetpacs-notifications--action-label-overridden-p (spec-id action-id)
  "Return non-nil if user customized `:label' on ACTION-ID of SPEC-ID."
  (when-let* ((ov (cdr (assoc spec-id jetpacs-notifications-user-overrides)))
              (ov-act (cl-find action-id (plist-get ov :actions)
                               :key (lambda (a) (plist-get a :id))
                               :test #'equal))
              (preset (jetpacs-notifications-preset spec-id))
              (pr-act (cl-find action-id (plist-get preset :actions)
                               :key (lambda (a) (plist-get a :id))
                               :test #'equal)))
    (not (equal (plist-get ov-act :label) (plist-get pr-act :label)))))

(defun jetpacs-notifications--compile-actions
    (spec vars sample-vars action-bindings allow-open-surface)
  "Compile enabled `:actions' of SPEC into EBP §18.5 / §18.6 action nodes.
VARS and SAMPLE-VARS interpolate labels; ACTION-BINDINGS maps action IDs to
runtime plists (`:label', `:action', `:args', `:ttl-s', `:dedupe').
ALLOW-OPEN-SURFACE selects reminder actions over surface actions."
  (let* ((spec-id (plist-get spec :id))
         (default-policy (jetpacs-notifications-effective-offline-policy
                          (plist-get spec :when-offline)))
         (default-ttl (or (plist-get spec :ttl-s) 3600))
         out)
    (dolist (act (plist-get spec :actions))
      (when (plist-get act :enabled)
        (let* ((aid (plist-get act :id))
               (bind (cdr (assoc aid action-bindings)))
               (raw-lbl (if (and (plist-get bind :label)
                                 (not (jetpacs-notifications--action-label-overridden-p
                                       spec-id aid)))
                            (plist-get bind :label)
                          (plist-get act :label)))
               (lbl (string-trim
                     (jetpacs-notifications-interpolate raw-lbl vars sample-vars)))
               (verb (or (plist-get bind :action) (plist-get act :action)))
               (merged-args (jetpacs-notifications--merge-plists
                             (jetpacs-notifications--alist-to-plist
                              (plist-get act :args))
                             (plist-get bind :args)))
               (policy (if (plist-get bind :when-offline)
                           (jetpacs-notifications-effective-offline-policy
                            (jetpacs-notifications--scalar-string
                             (plist-get bind :when-offline)))
                         default-policy))
               (ttl (or (plist-get bind :ttl-s) default-ttl))
               (dedupe (plist-get bind :dedupe))
               (open-surf (and allow-open-surface
                               (or (plist-get act :open-surface)
                                   (plist-get bind :open-surface))))
               (descriptor
                (apply #'jetpacs-action verb
                       (append
                        (when merged-args (list :args merged-args))
                        (list :when-offline policy)
                        (unless (equal policy "drop") (list :ttl-s ttl))
                        (when dedupe (list :dedupe dedupe))
                        (when open-surf (list :open-surface open-surf)))))
               (icon (or (plist-get bind :icon) (plist-get act :icon)))
               (dismiss (and (plist-get act :dismiss) t))
               (input (plist-get act :input)))
          (unless (string-empty-p lbl)
            (push (if allow-open-surface
                      (jetpacs-reminder-action
                       lbl descriptor
                       :icon icon :dismiss dismiss :input input)
                    (jetpacs-notification-action
                     lbl descriptor
                     :icon icon :dismiss dismiss :input input))
                  out)))))
    (and out (vconcat (nreverse out)))))

;;;; Public Compilers & Senders

(cl-defun jetpacs-notifications-compile-surface
    (spec-or-id &key vars use-samples base-ms count-down action-bindings)
  "Compile SPEC-OR-ID into a validated EBP `notification:*' SurfaceSpec.
VARS supplies runtime `{{var}}' values; USE-SAMPLES enables `:sample-vars'
fallback.  BASE-MS and COUNT-DOWN override chronometer timing, while
ACTION-BINDINGS supplies per-action runtime `:args', `:dedupe', or `:label'."
  (let* ((spec (jetpacs-notifications-resolve spec-or-id))
         (samples (and use-samples (plist-get spec :sample-vars)))
         (title (string-trim
                 (jetpacs-notifications-interpolate
                  (plist-get spec :title) vars samples)))
         (body-str (string-trim
                    (jetpacs-notifications-interpolate
                     (plist-get spec :body) vars samples)))
         (extra-strs (delq nil
                           (mapcar (lambda (ln)
                                     (let ((s (string-trim
                                               (jetpacs-notifications-interpolate
                                                ln vars samples))))
                                       (and (not (string-empty-p s)) s)))
                                   (plist-get spec :extra-lines))))
         (text-nodes
          (append
           (when (not (string-empty-p title))
             (list (jetpacs-text title :style "title")))
           (when (not (string-empty-p body-str))
             (list (jetpacs-text body-str :style "body")))
           (mapcar (lambda (s) (jetpacs-text s :style "body")) extra-strs)))
         (root-body
          (cond
           ((null text-nodes)
            (jetpacs-text (plist-get spec :label) :style "title"))
           ((= (length text-nodes) 1)
            (car text-nodes))
           (t
            (apply #'jetpacs-column (append text-nodes (list :spacing 4))))))
         (chrono-mode (plist-get spec :chronometer))
         (eff-count-down (if (or count-down (eq count-down :json-false))
                             (and count-down (not (eq count-down :json-false)) t)
                           (equal chrono-mode "count_down")))
         (eff-base-ms
          (cond
           ((and (integerp base-ms) (> base-ms 0)) base-ms)
           ((and use-samples (not (equal chrono-mode "none")))
            (let ((now (truncate (* 1000 (float-time (current-time))))))
              (if eff-count-down (+ now (* 25 60 1000)) (- now (* 5 60 1000)))))
           (t nil)))
         (actions-vec
          (jetpacs-notifications--compile-actions
           spec vars samples action-bindings nil))
         (priority (plist-get spec :priority))
         (category (plist-get spec :category))
         (meta
          (append
           (list :channel (plist-get spec :channel))
           (when (plist-get spec :ongoing)
             (list :ongoing t))
           (when (and (stringp category) (not (string-empty-p category)))
             (list :category category))
           (when (and (stringp priority) (not (equal priority "default")))
             (list :priority priority))
           (when (and (not (equal chrono-mode "none")) eff-base-ms)
             (list :chronometer
                   (if eff-count-down
                       (list :base_ms eff-base-ms :count_down t)
                     (list :base_ms eff-base-ms))))
           (when actions-vec
             (list :actions actions-vec)))))
    (jetpacs-notification-surface root-body :meta meta)))

(cl-defun jetpacs-notifications-compile-reminder
    (spec-or-id &key reminder-id at-ms vars use-samples tap-action action-bindings)
  "Compile SPEC-OR-ID into a validated EBP §18.6 reminder plist, or nil.
REMINDER-ID and AT-MS are required for `reminders.set'.  VARS interpolates
`{{var}}' tokens (with `:sample-vars' fallback when USE-SAMPLES is non-nil).
TAP-ACTION configures the body tap; ACTION-BINDINGS customizes shade actions.
Omits `:actions' and `:open_surface' when `reminders.actions' is ungranted."
  (let ((spec (jetpacs-notifications-resolve spec-or-id)))
    (when (plist-get spec :enabled)
      (unless (and (stringp reminder-id) (jetpacs-identifier-p reminder-id))
        (error "Reminder compilation requires a valid :reminder-id, got %S"
               reminder-id))
      (unless (and (integerp at-ms) (>= at-ms 0))
        (error "Reminder compilation requires a non-negative integer :at-ms, got %S"
               at-ms))
      (let* ((samples (and use-samples (plist-get spec :sample-vars)))
             (title (let ((s (string-trim
                              (jetpacs-notifications-interpolate
                               (plist-get spec :title) vars samples))))
                      (if (string-empty-p s) (plist-get spec :label) s)))
             (body-main (string-trim
                         (jetpacs-notifications-interpolate
                          (plist-get spec :body) vars samples)))
             (extra-strs (delq nil
                               (mapcar (lambda (ln)
                                         (let ((s (string-trim
                                                   (jetpacs-notifications-interpolate
                                                    ln vars samples))))
                                           (and (not (string-empty-p s)) s)))
                                       (plist-get spec :extra-lines))))
             (full-body (string-join
                         (delq nil (cons (and (not (string-empty-p body-main))
                                              body-main)
                                         extra-strs))
                         "\n"))
             (rich (jetpacs-granted-p "reminders.actions"))
             (default-policy (jetpacs-notifications-effective-offline-policy
                              (plist-get spec :when-offline)))
             (default-ttl (or (plist-get spec :ttl-s) 86400))
             (on-tap
              (when tap-action
                (if (plist-member tap-action :action)
                    (let* ((verb (plist-get tap-action :action))
                           (targs (plist-get tap-action :args))
                           (pol (if (plist-get tap-action :when-offline)
                                    (jetpacs-notifications-effective-offline-policy
                                     (jetpacs-notifications--scalar-string
                                      (plist-get tap-action :when-offline)))
                                  default-policy))
                           (ttl (or (plist-get tap-action :ttl-s) default-ttl))
                           (dedupe (plist-get tap-action :dedupe))
                           (osurf (and rich
                                       (or (plist-get spec :open-surface)
                                           (plist-get tap-action :open-surface)))))
                      (apply #'jetpacs-action verb
                             (append
                              (when targs (list :args targs))
                              (list :when-offline pol)
                              (unless (equal pol "drop") (list :ttl-s ttl))
                              (when dedupe (list :dedupe dedupe))
                              (when osurf (list :open-surface osurf)))))
                  tap-action)))
             (actions-vec
              (and rich
                   (jetpacs-notifications--compile-actions
                    spec vars samples action-bindings t))))
        (jetpacs-make-node
         nil
         :id reminder-id
         :at_ms at-ms
         :title title
         :body (and (not (string-empty-p full-body)) full-body)
         :on_tap on-tap
         :actions actions-vec)))))

(cl-defun jetpacs-notifications-send-snackbar
    (spec-or-id &key vars use-samples surface on-action)
  "Present SPEC-OR-ID as a snackbar or toast when `:enabled' is non-nil.
VARS interpolates `{{var}}' tokens (with `:sample-vars' fallback when
USE-SAMPLES is non-nil).  SURFACE names the target surface or owner;
ON-ACTION is an optional nullary callback for the snackbar button."
  (let ((spec (jetpacs-notifications-resolve spec-or-id)))
    (when (plist-get spec :enabled)
      (let* ((samples (and use-samples (plist-get spec :sample-vars)))
             (body (string-trim
                    (jetpacs-notifications-interpolate
                     (plist-get spec :body) vars samples)))
             (title (string-trim
                     (jetpacs-notifications-interpolate
                      (plist-get spec :title) vars samples)))
             (message-text (cond
                            ((and (not (string-empty-p title))
                                  (not (string-empty-p body)))
                             (format "%s — %s" title body))
                            ((not (string-empty-p body)) body)
                            (t title)))
             (first-act (cl-find-if (lambda (a) (plist-get a :enabled))
                                    (plist-get spec :actions)))
             (act-lbl (and first-act
                           (string-trim
                            (jetpacs-notifications-interpolate
                             (plist-get first-act :label) vars samples)))))
        (if (equal (plist-get spec :variant) "toast")
            (jetpacs-toast message-text
                           :duration-s (if (equal (plist-get spec :duration) "long")
                                           5 3))
          (apply #'jetpacs-shell-notify
                 message-text surface
                 (append
                  (list :duration (or (plist-get spec :duration) "short"))
                  (when (and act-lbl (not (string-empty-p act-lbl)))
                    (list :action-label act-lbl))
                  (when on-action
                    (list :on-action on-action)))))
        message-text))))

;;;; Simulated Android Shade & Snackbar Preview Compiler

(cl-defun jetpacs-notifications-render-preview
    (spec-or-id &key vars (expanded t) toggle-expand-action
                action-tap-builder reply-input-id reply-value reply-submit-action)
  "Render SPEC-OR-ID as an inline `:app' preview simulating Android shade UI.
VARS overrides `:sample-vars'.  EXPANDED controls whether multi-line body and
actions render expanded.  TOGGLE-EXPAND-ACTION wires the chevron;
ACTION-TAP-BUILDER maps an action plist to an ActionDescriptor; REPLY-INPUT-ID,
REPLY-VALUE, and REPLY-SUBMIT-ACTION wire the `RemoteInput' reply box."
  (let* ((spec (jetpacs-notifications-resolve spec-or-id))
         (samples (plist-get spec :sample-vars))
         (kind (plist-get spec :kind))
         (enabled (plist-get spec :enabled))
         (noop (jetpacs-action "jetpacs.notifications.noop"))
         (title (string-trim
                 (jetpacs-notifications-interpolate
                  (plist-get spec :title) vars samples)))
         (body (string-trim
                (jetpacs-notifications-interpolate
                 (plist-get spec :body) vars samples)))
         (extra-strs (delq nil
                           (mapcar (lambda (ln)
                                     (let ((s (string-trim
                                               (jetpacs-notifications-interpolate
                                                ln vars samples))))
                                       (and (not (string-empty-p s)) s)))
                                   (plist-get spec :extra-lines))))
         (enabled-actions (seq-filter (lambda (a) (plist-get a :enabled))
                                      (plist-get spec :actions)))
         (visible-actions (seq-take enabled-actions 3))
         (overflow-count (max 0 (- (length enabled-actions) 3)))
         (reply-act (cl-find-if (lambda (a) (plist-get a :input)) visible-actions)))
    (if (equal kind "snackbar")
        (let* ((msg (cond
                     ((and (not (string-empty-p title))
                           (not (string-empty-p body)))
                      (format "%s — %s" title body))
                     ((not (string-empty-p body)) body)
                     (t title)))
               (act1 (car visible-actions)))
          (jetpacs-column
           (unless enabled
             (jetpacs-row
              (jetpacs-icon "notifications_off" :size 16 :color "error")
              (jetpacs-text "Preset is currently muted (:enabled nil) — will not display at runtime."
                            :style "caption" :color "error")
              :spacing 6 :align "center"))
           (jetpacs-card
            (jetpacs-row
             (jetpacs-icon "notifications" :size 18 :color "primary")
             (jetpacs-with-attrs
              (jetpacs-column
               (jetpacs-text msg :style "body")
               (jetpacs-text
                (format "%s · duration: %s"
                        (upcase (or (plist-get spec :variant) "snackbar"))
                        (or (plist-get spec :duration) "short"))
                :style "caption" :color "on_surface_variant")
               :spacing 2)
              :weight 1)
             (when act1
               (jetpacs-button
                (jetpacs-notifications-interpolate
                 (plist-get act1 :label) vars samples)
                (if action-tap-builder
                    (funcall action-tap-builder act1)
                  noop)
                :variant "text"))
             :spacing 10 :align "center")
            :variant "filled")
           :spacing 8))
      (let* ((chrono (plist-get spec :chronometer))
             (header-icon (cond
                           ((not enabled) "notifications_off")
                           ((equal kind "reminder") "alarm")
                           ((not (equal chrono "none")) "timer")
                           (t "notifications_active")))
             (meta-badge
              (string-join
               (delq nil
                     (list (or (plist-get spec :owner) "jetpacs")
                           (plist-get spec :channel)
                           (unless (equal (plist-get spec :priority) "default")
                             (format "prio:%s" (plist-get spec :priority)))
                           (when (plist-get spec :ongoing) "ongoing")
                           (pcase chrono
                             ("count_down" "24:59 ▼")
                             ("count_up" "00:42 ▲")
                             (_ "now"))))
               " · "))
             (collapsed-line
              (string-join
               (delq nil (cons (and (not (string-empty-p body)) body) extra-strs))
               "  "))
             (expanded-lines
              (append (when (not (string-empty-p body))
                        (split-string body "\n" t))
                      extra-strs)))
        (jetpacs-column
         (unless enabled
           (jetpacs-row
            (jetpacs-icon "notifications_off" :size 16 :color "error")
            (jetpacs-text "Preset is currently muted (:enabled nil) — suppressed at runtime."
                          :style "caption" :color "error")
            :spacing 6 :align "center"))
         (jetpacs-card
          (apply
           #'jetpacs-column
           (delq
            nil
            (list
             ;; Android Shade Header Row
             (jetpacs-row
              (jetpacs-icon header-icon :size 16
                            :color (if enabled "primary" "error"))
              (jetpacs-with-attrs
               (jetpacs-text meta-badge
                             :style "caption"
                             :color "on_surface_variant"
                             :max-lines 1)
               :weight 1)
              (when toggle-expand-action
                (jetpacs-icon-button
                 (if expanded "expand_less" "expand_more")
                 toggle-expand-action
                 :content-description
                 (if expanded "Collapse shade preview" "Expand shade preview")))
              :spacing 6 :align "center")
             ;; Title
             (jetpacs-text (if (string-empty-p title)
                               (plist-get spec :label)
                             title)
                           :style "title"
                           :max-lines (if expanded 3 1))
             ;; Collapsed vs Expanded BigText Body
             (if expanded
                 (when expanded-lines
                   (apply #'jetpacs-column
                          (append
                           (mapcar (lambda (ln)
                                     (jetpacs-text ln :style "body"))
                                   expanded-lines)
                           (list :spacing 3))))
               (when (not (string-empty-p collapsed-line))
                 (jetpacs-text collapsed-line
                               :style "body"
                               :color "on_surface_variant"
                               :max-lines 1)))
             ;; Reminder foreground launch hint
             (when (and expanded
                        (equal kind "reminder")
                        (plist-get spec :open-surface))
               (jetpacs-row
                (jetpacs-icon "open_in_new" :size 14 :color "on_surface_variant")
                (jetpacs-text
                 (format "Body tap opens %s (%s)"
                         (plist-get spec :open-surface)
                         (jetpacs-notifications-effective-offline-policy
                          (plist-get spec :when-offline)))
                 :style "caption" :color "on_surface_variant")
                :spacing 4 :align "center"))
             ;; Action Buttons Row (Android shows up to 3 actions)
             (when (and expanded visible-actions)
               (jetpacs-divider))
             (when (and expanded visible-actions)
               (apply
                #'jetpacs-flow-row
                (append
                 (mapcar
                  (lambda (a)
                    (let ((albl (jetpacs-notifications-interpolate
                                 (plist-get a :label) vars samples))
                          (aic (plist-get a :icon)))
                      (apply #'jetpacs-button
                             albl
                             (if action-tap-builder
                                 (funcall action-tap-builder a)
                               noop)
                             (append
                              (list :variant (if (plist-get a :input)
                                                 "tonal" "text"))
                              (when (and aic (member aic jetpacs-notifications-action-icons)
                                         (not (string-empty-p aic)))
                                (list :icon aic))))))
                  visible-actions)
                 (list :spacing 6 :run-spacing 6))))
             (when (and expanded (> overflow-count 0))
               (jetpacs-text
                (format "+%d additional action(s) omitted in Android shade (max 3 visible)"
                        overflow-count)
                :style "caption" :color "on_surface_variant"))
             ;; Simulated Android RemoteInput Inline Reply Bar
             (when (and expanded reply-act)
               (let* ((inp (plist-get reply-act :input))
                      (rkey (or (plist-get inp :key) "reply"))
                      (rhint (or (plist-get inp :hint) "Type inline reply…"))
                      (in-id (or reply-input-id
                                 (jetpacs-wire-id "jpnprev-reply"
                                                  (concat (plist-get spec :id) ":" rkey)))))
                 (jetpacs-row
                  (jetpacs-with-attrs
                   (jetpacs-text-input
                    in-id
                    :label (format "Inline Reply (%s)" rkey)
                    :hint rhint
                    :value (or reply-value "")
                    :on-change (or reply-submit-action noop))
                   :weight 1)
                  (jetpacs-icon-button
                   "send"
                   (if action-tap-builder
                       (funcall action-tap-builder reply-act)
                     noop)
                   :content-description "Send inline reply")
                  :spacing 8 :align "center")))
             :spacing 8)))
          :variant "elevated")
         :spacing 8)))))

;;;; Lifecycle & Shared No-Op Verb

(defun jetpacs-notifications-unregister-owner (owner)
  "Remove all dynamically registered notification presets owned by OWNER."
  (let (drop-ids)
    (maphash (lambda (k v)
               (when (equal (plist-get v :owner) owner)
                 (push k drop-ids)))
             jetpacs-notifications--presets)
    (dolist (k drop-ids)
      (remhash k jetpacs-notifications--presets))))

(defun jetpacs-notifications--on-noop (_args _params)
  "Accept preview-only interactions on simulated notification cards."
  'accepted)

(defconst jetpacs-notifications--verbs
  '("jetpacs.notifications.noop")
  "Wire actions owned by `jetpacs-notifications'.")

(defun jetpacs-notifications-register ()
  "Register shared `jetpacs.notifications.*' preview actions."
  (with-jetpacs-owner jetpacs-notifications-owner
    (jetpacs-defaction
     "jetpacs.notifications.noop" #'jetpacs-notifications--on-noop
     :args '((:name value :type "any"))
     :doc "Accept preview-only interactions in inline notification previews")))

(defun jetpacs-notifications-reset ()
  "Re-register core `jetpacs.notifications.*' actions after reset."
  (jetpacs-notifications-register))

(add-hook 'jetpacs-reset-functions #'jetpacs-notifications-reset)

(jetpacs-notifications-register)

(defun jetpacs-notifications-unload-function ()
  "Unload hygiene for `jetpacs-notifications'."
  (remove-hook 'jetpacs-reset-functions #'jetpacs-notifications-reset)
  (dolist (v jetpacs-notifications--verbs)
    (jetpacs-undefaction v))
  nil)

(provide 'jetpacs-notifications)
;;; jetpacs-notifications.el ends here
