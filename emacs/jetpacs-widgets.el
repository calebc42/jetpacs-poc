;;; jetpacs-widgets.el --- EBP node-vocabulary builders -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; The Emacs-side builders for the EBP widget vocabulary (SPEC §16 node
;; model + §16.6 colors + §17 families).  This is the *application* layer
;; in the ebp.el/jetpacs split (docs/REWRITE-PLAN.md "The ebp.el
;; boundary"): it constructs SurfaceSpec node trees and hands them to the
;; endpoint via `ebp-client-surface-update'.  It is an INDEPENDENT
;; implementation of the same `ebp/' spec as the Kotlin companion's W9
;; renderer -- verified against `ebp/goldens/', not ported from Kotlin.
;;
;; Rung JW-0 of docs/PLAN-jetpacs-widgets.md: the foundation the rest
;; tests against -- the node funnel, the canonical serializer, the
;; universal-attribute rider, the color helper, and the ActionDescriptor
;; and builtin constructors.  The 39 node-type constructors land in
;; JW-1..JW-6.
;;
;; Build-time validation policy: the device is the authoritative gate
;; (it returns applied/stale), but constructors fail fast on the
;; STATICALLY checkable spec constraints -- §4.4 identifiers, §4.2 finite
;; numbers and declared ranges, §14.1 descriptor rules -- so a malformed
;; call errors here instead of surfacing as a rejected device push.
;;
;; Representation: a node is a PLIST keyed by `:t' (type string) plus
;; keyword members; children are VECTORS of node plists; nested
;; descriptors (`:on_tap' ...) are plists.  JSON true is elisp `t', JSON
;; false is `:json-false', and an absent member is simply OMITTED.  This
;; is exactly what `ebp-client-surface-update' expects; on the live push
;; path jsonrpc.el serializes it (`:false-object :json-false').  For
;; golden byte-parity the test path uses `jetpacs-node->canonical-json'.

;;; Code:

(require 'cl-lib)
(require 'ebp)
(require 'jetpacs-vocabulary)
(require 'jetpacs-renderer-registry)

;;;; Catalogs (mirrors of ebp/contract.json, for gating and coverage tests)

(defconst jetpacs-node-types
  '("text" "rich_text" "icon" "image" "date_stamp" "section_header"
    "empty_state" "progress" "badge" "row" "column" "flow_row" "box"
    "surface" "lazy_column" "variant_host" "spacer" "divider" "card" "collapsible"
    "reorderable_list" "tabs" "tab_selector" "table" "button" "icon_button" "chip"
    "menu" "text_input" "editor" "checkbox" "switch"
    "enum_list" "date_button" "time_button" "slider" "chart" "canvas"
    "month_grid" "scaffold" "tooltip" "pane_scaffold"
    "navigation_rail" "search_bar" "dropdown" "segmented_button"
    "carousel" "button_group"
    "lazy_grid")
  "The 49 implementation-neutral EBP node types (`contract.json').")

(defun jetpacs-register-renderer-extension
    (extension schema targets &optional stateful-when-present)
  "Install renderer EXTENSION with SCHEMA and target-node TARGETS.
EXTENSION is a namespaced identifier.  SCHEMA contains rows of the same shape
as `jetpacs-node-schema'.  TARGETS is an alist from `app', `dialog', or
`notification' to node-type lists.  Optional STATEFUL-WHEN-PRESENT is an alist
mapping node-type strings to the member name that makes them stateful.
Registration replaces an older definition of the same extension and refuses
ownership or schema collisions."
  (jetpacs-check-identifier extension "renderer extension")
  (unless (string-search "." extension)
    (error "jetpacs: renderer extension %S must be namespaced" extension))
  (let ((node-types (mapcar #'car schema))
        (old-node-types (cdr (assoc extension jetpacs-renderer-extensions))))
    (unless (= (length node-types)
               (length (cl-remove-duplicates node-types :test #'equal)))
      (error "jetpacs: renderer extension %S repeats a node schema" extension))
    (dolist (node-type node-types)
      (when (or (assoc node-type jetpacs-node-schema)
                (cl-loop for (owner . owned) in jetpacs-renderer-extensions
                         thereis (and (not (equal owner extension))
                                      (member node-type owned))))
        (error "jetpacs: renderer node %S already has an owner" node-type)))
    (dolist (target targets)
      (unless (memq (car target) '(app dialog notification widget))
        (error "jetpacs: unknown renderer target %S" (car target)))
      (dolist (node-type (cdr target))
        (unless (member node-type node-types)
          (error "jetpacs: target %S names unknown renderer node %S"
                 (car target) node-type))))
    (setq jetpacs-renderer-extensions
          (cons (cons extension node-types)
                (assoc-delete-all extension jetpacs-renderer-extensions)))
    (dolist (node-type (append old-node-types node-types))
      (setq jetpacs-renderer-extension-node-schema
            (assoc-delete-all node-type
                             jetpacs-renderer-extension-node-schema)
            jetpacs-renderer-extension-stateful-when-present
            (assoc-delete-all node-type
                             jetpacs-renderer-extension-stateful-when-present)))
    (setq jetpacs-renderer-extension-node-schema
          (append schema jetpacs-renderer-extension-node-schema))
    (dolist (pair stateful-when-present)
      (when (and (stringp (car-safe pair)) (stringp (cdr-safe pair))
                 (member (car pair) node-types))
        (push pair jetpacs-renderer-extension-stateful-when-present)))
    (dolist (target targets)
      (let* ((name (car target))
             (existing (alist-get name jetpacs-renderer-extension-targets))
             (merged (delete-dups (append (cdr target) existing))))
        (setf (alist-get name jetpacs-renderer-extension-targets) merged))))
  extension)

(defun jetpacs-node-schema-row (type)
  "Return the EBP or installed renderer schema row for node TYPE."
  (or (assoc type jetpacs-node-schema)
      (assoc type jetpacs-renderer-extension-node-schema)))

(defun jetpacs-renderer-target-node-types (target)
  "Return installed renderer node types advertised for TARGET."
  (copy-sequence (alist-get target jetpacs-renderer-extension-targets)))

(defconst jetpacs-stateful-node-types
  '("text_input" "checkbox" "switch" "enum_list" "slider" "editor"
    "search_bar" "dropdown" "segmented_button" "variant_host"
    "button" "icon_button")
  "Node types which may participate in SPEC 14.6 input state.
`button' and `icon_button' do so only when they carry `checked'; an editor
does so only when it is a local draft with `publish_state'.")

(defconst jetpacs-max-variants-per-host 8
  "The fixed maximum number of alternatives in one `variant_host'.")

(defconst jetpacs-core-node-set
  '("text" "row" "column" "box" "spacer" "divider" "button" "text_input")
  "The mandatory Core Node Set (SPEC §16.2).")

(defconst jetpacs-theme-roles
  '("primary" "on_primary" "secondary" "on_secondary" "error" "on_error"
    "background" "on_background" "surface" "on_surface" "outline"
    "success" "warning")
  "The theme-role color tokens (contract.json `theme_roles'; §18.4).")

(defconst jetpacs-syntax-roles
  '("comment" "string" "keyword" "function" "constant" "variable" "type"
    "number" "operator" "preprocessor" "heading" "link" "todo" "done" "tag")
  "The syntax-role tokens (contract.json `syntax_roles'; §18.4).")

;;;; Validation helpers (SPEC §4.4 identifiers, §4.2 numbers, §16.5 attrs)

(defconst jetpacs--identifier-re
  (rx bos (any "A-Za-z0-9") (** 0 127 (any "A-Za-z0-9" "._:/-")) eos)
  "A SPEC §4.4 identifier: 1-128 ASCII, begins letter/digit, [A-Za-z0-9._:/-].")

;;;; Data-document references (SPEC 13.8)

(cl-defstruct (jetpacs-ref (:constructor jetpacs-ref (pointer))
                           (:copier nil))
  "A reference to a value in the surface data document (SPEC 13.8.3).
Pass one where a constructor takes a member value: `jetpacs-make-node'
hoists it into the node's `:bind' member and the Companion resolves it
against the document at materialization.  POINTER is an absolute RFC
6901 JSON Pointer string such as \"/planning/scheduled\", or — inside
a `jetpacs-template' body — a relative one such as \"title\" that
resolves from the template item (SPEC 13.8.5).  A ref is accepted by
every constructor check that only types its member; a constructor that
derives further members from a value treats it as absent there and
leaves the check to the Companion."
  (pointer nil :read-only t))

(defvar jetpacs--template-depth 0
  "How many `jetpacs-template' bodies enclose the node being built.
Positive while a template's root form is evaluated (SPEC 13.8.5): there a
relative `jetpacs-ref' is admitted and `:key' may be bound.")

(define-error 'jetpacs-data-error
              "jetpacs: the surface data document rejected this binding")

(defun jetpacs--literal (v)
  "V when it is an authored literal, nil when it is a `jetpacs-ref'."
  (and (not (jetpacs-ref-p v)) v))

(defun jetpacs-pointer-parse (pointer what &optional in-scope)
  "Parse POINTER, an RFC 6901 pointer, into (ABSOLUTE . TOKENS).
SPEC 13.8.2: outside a template item scope a non-empty pointer begins
with `/' and the empty pointer names the whole document.  With IN-SCOPE
non-nil (SPEC 13.8.5) a pointer without a leading `/' — the empty pointer
included — is relative and resolves from the item.  Signals
`jetpacs-data-error' with (WHAT REASON) on a non-string, a relative
pointer outside a scope, a bad `~' escape, or one over
`jetpacs-max-pointer-bytes' or `jetpacs-max-pointer-segments'."
  (unless (stringp pointer)
    (signal 'jetpacs-data-error (list what "pointer must be a string")))
  (when (> (string-bytes pointer) jetpacs-max-pointer-bytes)
    (signal 'jetpacs-data-error
            (list what "pointer exceeds max_pointer_bytes")))
  (let (absolute body)
    (cond
     ((string-empty-p pointer) (setq absolute (not in-scope) body nil))
     ((string-prefix-p "/" pointer)
      (setq absolute t body (substring pointer 1)))
     (in-scope (setq absolute nil body pointer))
     (t (signal 'jetpacs-data-error
                (list what "pointer must be absolute outside a template (SPEC 13.8.2)"))))
    (cons absolute
          (and body
               (let ((tokens (split-string body "/")))
                 (when (> (length tokens) jetpacs-max-pointer-segments)
                   (signal 'jetpacs-data-error
                           (list what "pointer exceeds max_pointer_segments")))
                 (mapcar (lambda (token)
                           (when (string-match-p "~\\([^01]\\|\\'\\)" token)
                             (signal 'jetpacs-data-error
                                     (list what "invalid ~ escape in pointer")))
                           (replace-regexp-in-string
                            "~0" "~" (replace-regexp-in-string "~1" "/" token t t) t t))
                         tokens))))))

(defun jetpacs-pointer-tokens (pointer what &optional in-scope)
  "The reference tokens of POINTER (SPEC 13.8.2); see `jetpacs-pointer-parse'.
Absolute unless IN-SCOPE; the empty absolute pointer has no tokens."
  (cdr (jetpacs-pointer-parse pointer what in-scope)))

(defun jetpacs-identifier-p (s)
  "Non-nil when S is a valid SPEC §4.4 identifier."
  (and (stringp s) (string-match-p jetpacs--identifier-re s)))

(defun jetpacs-check-identifier (s what)
  "Signal an error unless S is a §4.4 identifier; WHAT names the field.
Returns S.  A `jetpacs-ref' passes: the Companion types the resolved
value at materialization (SPEC 13.8.3)."
  (unless (or (jetpacs-ref-p s) (jetpacs-identifier-p s))
    (error "jetpacs: %s %S is not a valid identifier (SPEC 4.4)" what s))
  s)

(defun jetpacs-wire-id (prefix name)
  "A stable SPEC 4.4 identifier \"PREFIX-STEM-HASH\" for arbitrary NAME.
The B5 minter: buffer names, file paths, and host labels are routinely
INVALID identifiers (`*shell*', `*git-commit*', paths with spaces), and
a raw name signals inside a builder and takes the whole render down.
Out-of-charset chars collapse to `-', a leading alnum is guaranteed,
and a sha1 of the ORIGINAL name is appended because sanitizing is
lossy: `*shell*' and `-shell-' must not collide — a collision
cross-seeds SPEC 13.6 input drafts.  The readable stem keeps the id
debuggable; the result is always at most 128 chars.

STABLE across renders and sessions on purpose (draft preservation);
byte-identical to the JC-3c comint minter for PREFIX \"comint\", so live
comint drafts survive the promotion.  Callers: comint input rows, and
the coming files editor ids / witheditor state ids / hosts buffers."
  (jetpacs-check-identifier prefix "wire-id prefix")
  (when (> (length prefix) 100)
    (error "jetpacs: wire-id prefix longer than 100 chars"))
  (unless (stringp name)
    (error "jetpacs: wire-id NAME must be a string, got %S" name))
  (let* ((safe (replace-regexp-in-string "[^A-Za-z0-9._:/-]" "-" name))
         (head (if (string-match-p "\\`[A-Za-z0-9]" safe) safe
                 (concat "c" safe)))
         (hash (substring (sha1 name) 0 8))
         ;; 128-char ceiling with room for the prefix, two dashes, and
         ;; the hash: prefix + 1 + min(100, 118-prefix) + 1 + 8 <= 128.
         (stem (substring head 0 (min (length head) 100
                                      (max 0 (- 118 (length prefix)))))))
    (format "%s-%s-%s" prefix stem hash)))

(defun jetpacs-opaque-id (prefix identity &optional length)
  "PREFIX followed by LENGTH hex digits (default 32) of IDENTITY's SHA-256.
For ids that must not reveal what they name (paths, headings, queries)
yet stay stable across renders and sessions, so they can be persisted.
IDENTITY is a string, or any object, printed in full with
`prin1-to-string' (no length or level limits, shared structure marked)."
  (let ((text (if (stringp identity)
                  identity
                (let ((print-length nil)
                      (print-level nil)
                      (print-circle t))
                  (prin1-to-string identity)))))
    (concat prefix (substring (secure-hash 'sha256 text) 0 (or length 32)))))

(defun jetpacs-require-string (s what)
  "Signal an error unless S is a string; WHAT names the field.  Returns S.
A `jetpacs-ref' passes: the resolved value is typed at materialization."
  (unless (or (stringp s) (jetpacs-ref-p s))
    (error "jetpacs: %s must be a string, got %S" what s))
  s)

(defun jetpacs--finite-number-p (v)
  "Non-nil when V is a finite (non-NaN, non-infinite) number (SPEC §4.2)."
  (and (numberp v)
       (or (integerp v)
           (and (= v v) (< (abs v) 1.0e+INF)))))

(cl-defun jetpacs--check-number (v what min max &optional positive)
  "Signal an error unless V is a finite number within bounds; return V.
WHAT names the field.  MIN/MAX (nil = unbounded) are inclusive.  POSITIVE
non-nil additionally requires V > 0 (SPEC §16.5).
A `jetpacs-ref' passes: the resolved value is typed at materialization."
  (when (jetpacs-ref-p v) (cl-return-from jetpacs--check-number v))
  (unless (jetpacs--finite-number-p v)
    (error "jetpacs: %s must be a finite number (SPEC 4.2), got %S" what v))
  (when (and positive (<= v 0))
    (error "jetpacs: %s must be > 0 (SPEC 16.5), got %S" what v))
  (when (and min (< v min))
    (error "jetpacs: %s must be >= %s (SPEC 16.5), got %S" what min v))
  (when (and max (> v max))
    (error "jetpacs: %s must be <= %s (SPEC 16.5), got %S" what max v))
  v)

(defun jetpacs-check-bool (v what)
  "Signal an error unless V is `t' or `:json-false'; WHAT names the field.
A `jetpacs-ref' passes: the resolved value is typed at materialization."
  (unless (or (memq v '(t :json-false)) (jetpacs-ref-p v))
    (error "jetpacs: %s must be t or :json-false, got %S" what v))
  v)

(defconst jetpacs--hex-color-re
  (rx bos "#"
      (or (= 3 (any "0-9A-Fa-f")) (= 4 (any "0-9A-Fa-f"))
          (= 6 (any "0-9A-Fa-f")) (= 8 (any "0-9A-Fa-f")))
      eos)
  "A §16.6 hex color: #rgb, #rgba, #rrggbb, or #rrggbbaa (case-insensitive).")

(cl-defun jetpacs--check-color (v)
  "Signal an error unless V is a §16.6 Color on the wire; return V.
Accepts a hex form or any §4.4 identifier (a theme role -- KNOWN or
unknown, since an unknown role is legal and the Companion falls back).
A `jetpacs-ref' passes: the resolved value is typed at materialization."
  (when (jetpacs-ref-p v) (cl-return-from jetpacs--check-color v))
  (unless (and (stringp v)
               (or (string-match-p jetpacs--hex-color-re v)
                   (jetpacs-identifier-p v)))
    (error "jetpacs: color %S must be a theme role or #hex (SPEC 16.6)" v))
  v)

(defun jetpacs--check-obj (plist allowed what val-fn)
  "Signal an error unless PLIST is a keyword plist with keys in ALLOWED.
Runs VAL-FN on each (KEY VALUE); WHAT names the field."
  (unless (and (consp plist) (keywordp (car plist)))
    (error "jetpacs: %s must be an object (SPEC 16.5), got %S" what plist))
  (let ((p plist))
    (while p
      (let ((k (pop p)) (val (pop p)))
        (unless (memq k allowed)
          (error "jetpacs: %s has unknown member %S (SPEC 16.5)" what k))
        (funcall val-fn k val)))))

(defconst jetpacs--corner-keys '(:top_start :top_end :bottom_start :bottom_end))
(defconst jetpacs--pad-keys '(:start :top :end :bottom :horizontal :vertical))

(defun jetpacs--check-attr (k v)
  "Validate universal attribute K's value V (SPEC §16.5); signal on invalid."
  (pcase k
    ((or :key :id) (jetpacs-check-identifier v k))
    ((or :scroll_here :clip) (jetpacs-check-bool v k))
    ((or :fill_fraction :alpha) (jetpacs--check-number v k 0 1))
    ((or :aspect_ratio :weight) (jetpacs--check-number v k nil nil t))
    ((or :padding :width :height :min_width :max_width :min_height :max_height)
     (jetpacs--check-number v k 0 nil))
    (:bg (jetpacs--check-color v))
    (:corner
     (if (numberp v) (jetpacs--check-number v k 0 nil)
       (jetpacs--check-obj v jetpacs--corner-keys k
                           (lambda (ck cv) (jetpacs--check-number cv ck 0 nil)))))
    (:pad (jetpacs--check-obj v jetpacs--pad-keys k
                              (lambda (pk pv) (jetpacs--check-number pv pk 0 nil))))
    (:border (jetpacs--check-obj v '(:width :color) k
                                 (lambda (bk bv)
                                   (pcase bk
                                     (:width (jetpacs--check-number bv bk 0 nil))
                                     (:color (jetpacs--check-color bv))))))
    (:align_self
     (unless (member v '("start" "center" "end" "stretch"))
       (error "jetpacs: :align_self must be start/center/end/stretch (SPEC 16.5), got %S" v)))
    (:semantics (jetpacs--check-semantics-object v))
    (:bind (jetpacs--check-bind-plist v))
    (:template (jetpacs-check-template v ":template" (1+ jetpacs--template-depth)))
    (:visible_when (jetpacs-check-visible-when v ":visible_when"
                                               (> jetpacs--template-depth 0)))
    (_ nil)))

(defun jetpacs--check-bind-plist (v)
  "Signal unless V is a Bind object: a plist of member keyword to pointer."
  (unless (and (consp v) (keywordp (car v)))
    (error "jetpacs: :bind must be a plist of member to pointer (SPEC 13.8.3), got %S" v))
  (let ((p v))
    (while p
      (let ((k (pop p)) (pointer (pop p)))
        (unless (keywordp k)
          (error "jetpacs: :bind member %S must be a keyword" k))
        (condition-case err
            (jetpacs-pointer-tokens pointer (jetpacs--wire-name k)
                                    (> jetpacs--template-depth 0))
          (jetpacs-data-error
           (error "jetpacs: :bind %s: %s" (nth 1 err) (nth 2 err)))))))
  v)

(defun jetpacs--check-capture-fields (fields)
  "Signal an error unless FIELDS is a list of DISTINCT §4.4 identifiers (§14.1).
Interns each id's keyword twin as a side effect: the conclusion echoes
these ids back as `:fields' plist keys, and ebp's decode re-homes a
keyword onto the global obarray ONLY when a global twin already exists
\(`ebp--remap-decoded'; SPEC 23.5 keeps peer-invented names throwaway).
An id minted at runtime (`jetpacs-wire-id') has no source-literal
keyword, so without this the echoed key stays throwaway-interned and
`plist-get' can never find it.  Growth is bounded by ids the app itself
authors into specs — never by the peer."
  (unless (listp fields)
    (error "jetpacs: capture_fields must be a list of id strings (SPEC 14.1), got %S" fields))
  (dolist (f fields)
    (jetpacs-check-identifier f "capture field")
    (intern (concat ":" f)))
  (unless (= (length fields) (length (delete-dups (copy-sequence fields))))
    (error "jetpacs: capture_fields must be distinct (SPEC 14.1), got %S" fields)))

(defun jetpacs-check-descriptor (v what)
  "Signal unless V is an ActionDescriptor: a plist carrying exactly one of
:action or :builtin (SPEC §14).  WHAT names the field.  Returns V."
  (unless (and (consp v) (keywordp (car v))
               (let ((a (plist-member v :action)) (b (plist-member v :builtin)))
                 (and (or a b) (not (and a b)))))
    (error "jetpacs: %s must be an action/builtin descriptor (SPEC 14), got %S" what v))
  v)

(defun jetpacs--check-swipe-action (action what)
  "Validate one labeled swipe ACTION; WHAT identifies it in an error."
  (jetpacs--check-obj
   action '(:label :icon :color :on_trigger) what
   (lambda (key value)
     (pcase key
       (:label (jetpacs--require-non-empty-string value ":label"))
       (:icon (jetpacs-check-identifier value ":icon"))
       (:color (jetpacs--check-color value))
       (:on_trigger (jetpacs-check-descriptor value ":on-trigger")))))
  (unless (and (plist-member action :label)
               (plist-member action :on_trigger))
    (error "jetpacs: %s requires :label and :on_trigger (SPEC 17.3)" what))
  action)

(defconst jetpacs--contextless-builtins
  '("surface.open" "clipboard.copy" "share.send" "uri.open"
    "companion.settings.open" "trigger.fire")
  "Builtins valid without a surface node, view, or dialog (SPEC 14.2).")

(defun jetpacs--check-contextless-descriptor
    (descriptor what injected &optional allow-open-surface)
  "Validate context-less DESCRIPTOR for WHAT with INJECTED arg names.
Such an occurrence has no node tree from which to capture fields.  A platform
adapter supplies each string in INJECTED, so an authored conflicting argument
would make the descriptor ambiguous.  ALLOW-OPEN-SURFACE permits the
receiver-local app-surface adjunct used by negotiated reminder gestures."
  (jetpacs-check-descriptor descriptor what)
  (when (plist-member descriptor :capture_fields)
    (error "jetpacs: %s cannot capture fields without a surface (SPEC 13.4)" what))
  (when-let* ((surface (plist-get descriptor :open_surface)))
    (unless allow-open-surface
      (error "jetpacs: %s cannot open a surface outside an app surface (SPEC 14.1)" what))
    (unless (and (jetpacs-identifier-p surface)
                 (string-match-p (rx bos "app:" alnum) surface))
      (error "jetpacs: %s :open_surface must name an app Surface ID" what)))
  (let ((args (plist-get descriptor :args)))
    (dolist (member injected)
      (when (and (listp args) (plist-member args (intern (concat ":" member))))
        (error "jetpacs: %s :args.%s conflicts with the Companion-injected value"
               what member))))
  (when-let* ((builtin (plist-get descriptor :builtin)))
    (unless (member builtin jetpacs--contextless-builtins)
      (error "jetpacs: %s builtin %S requires a surface or dialog"
             what builtin)))
  descriptor)

(defun jetpacs--check-notification-action
    (action what &optional injected allow-open-surface)
  "Validate and normalize one Section 18.5 notification ACTION.
WHAT identifies the member in errors.  INJECTED and ALLOW-OPEN-SURFACE are
forwarded to the context-less descriptor validator for reminder reuse."
  (jetpacs--check-obj
   action '(:label :icon :dismiss :input :on_tap) what
   (lambda (key value)
     (pcase key
       (:label (jetpacs--require-non-empty-string value ":label"))
       (:icon (jetpacs-check-identifier value ":icon"))
       (:dismiss (jetpacs-check-bool value ":dismiss"))
       (:input
        (jetpacs--check-obj
         value '(:hint :key) ":input"
         (lambda (input-key input-value)
           (pcase input-key
             (:hint (jetpacs-require-string input-value ":hint"))
             (:key (jetpacs-check-identifier input-value ":key"))))))
       (:on_tap
        (jetpacs--check-contextless-descriptor
         value ":on_tap" injected allow-open-surface)
        (unless (plist-member value :action)
          (error "jetpacs: %s :on_tap must be a remote action (SPEC 18.5)"
                 what))))))
  (unless (and (plist-member action :label)
               (plist-member action :on_tap))
    (error "jetpacs: %s requires :label and :on_tap (SPEC 18.5)" what))
  (let ((input (plist-get action :input)))
    (jetpacs-make-node
     nil
     :label (plist-get action :label)
     :icon (plist-get action :icon)
     :dismiss (plist-get action :dismiss)
     :input (and input
                 (jetpacs-make-node nil
                                    :hint (plist-get input :hint)
                                    :key (plist-get input :key)))
     :on_tap (plist-get action :on_tap))))

(defun jetpacs--check-swipe (v what)
  "Validate legacy or reveal-first rich swipe side V; WHAT names the field."
  (unless (and (consp v) (keywordp (car v)))
    (error "jetpacs: %s must be a swipe object (SPEC 17.3), got %S" what v))
  (if (plist-member v :actions)
      (progn
        (jetpacs--check-obj
         v '(:actions :commit :presentation) what
         (lambda (key value)
           (pcase key
             (:actions
              (unless (vectorp value)
                (error "jetpacs: %s :actions must be an array (SPEC 17.3)" what)))
             (:commit (jetpacs-check-bool value ":commit"))
             (:presentation
              (jetpacs-check-enum value '("reveal" "popup") ":presentation")))))
        (let* ((actions (plist-get v :actions))
               (count (length actions))
               labels)
          (unless (<= 1 count jetpacs-max-swipe-actions-per-side)
            (error "jetpacs: %s requires 1..%d actions (SPEC 17.3), got %d"
                   what jetpacs-max-swipe-actions-per-side count))
          (dotimes (index count)
            (let ((action (aref actions index)))
              (jetpacs--check-swipe-action
               action (format "%s action %d" what index))
              (push (plist-get action :label) labels)))
          (unless (= count (length (delete-dups (copy-sequence labels))))
            (error "jetpacs: %s action labels must be distinct (SPEC 17.3)" what))
          (when (and (eq (plist-get v :commit) t) (> count 2))
            (error "jetpacs: %s :commit supports at most two actions (SPEC 17.3)" what))
          (when (and (eq (plist-get v :commit) t)
                     (equal (plist-get v :presentation) "popup"))
            (error "jetpacs: %s a popup side cannot :commit (SPEC 17.3)" what))))
    (jetpacs--check-swipe-action v what))
  v)

(defun jetpacs--flag (x)
  "Return t when X is non-nil (JSON true), else nil (member omitted).
Use for a boolean member whose false form is its default and is left off
the wire; use `:json-false' directly for a member that MUST emit false."
  (and x t))

(defconst jetpacs--text-styles
  '("body" "title" "headline" "caption" "label" "mono")
  "The §17.2 text `style' vocabulary (unknown falls back to `body').")

(defun jetpacs-check-enum (v allowed what)
  "Signal unless V (symbol or string) names a member of ALLOWED; WHAT names
the field.  Returns the normalized string form, or V itself when it is a
`jetpacs-ref' (the resolved value is typed at materialization)."
  (if (jetpacs-ref-p v) v
    (let ((s (format "%s" v)))
      (unless (member s allowed)
        (error "jetpacs: %s must be one of %S, got %S" what allowed v))
      s)))

(defconst jetpacs--max-safe-integer 9007199254740991
  "The §4.2 EBP integer ceiling (2^53 - 1); integers must lie in ±this.")

(cl-defun jetpacs-check-integer (v what min max)
  "Signal unless V is an integer within inclusive [MIN,MAX] (nil = unbounded);
WHAT names the field.  The §4.2 ceiling (`jetpacs--max-safe-integer') is
always enforced regardless of MAX.  Returns V.  A `jetpacs-ref' passes:
the resolved value is typed at materialization."
  (when (jetpacs-ref-p v) (cl-return-from jetpacs-check-integer v))
  (unless (integerp v)
    (error "jetpacs: %s must be an integer (SPEC 4.2), got %S" what v))
  (unless (<= (- jetpacs--max-safe-integer) v jetpacs--max-safe-integer)
    (error "jetpacs: %s exceeds the §4.2 integer range, got %S" what v))
  (when (and min (< v min)) (error "jetpacs: %s must be >= %s, got %S" what min v))
  (when (and max (> v max)) (error "jetpacs: %s must be <= %s, got %S" what max v))
  v)

(defun jetpacs--json-equal (a b)
  "SPEC §4.3 equality for scalar option/slider values.
Numbers compare by numeric value (so 1, 1.0, and 1e0 are equal and -0 equals
0); strings, booleans, and null compare by `equal'."
  (if (and (numberp a) (numberp b)) (= a b) (equal a b)))

(cl-defun jetpacs--check-date (value)
  "Signal unless VALUE is a §17.4 date `YYYY-MM-DD' with in-range fields.
A `jetpacs-ref' passes: the resolved value is typed at materialization."
  (when (jetpacs-ref-p value) (cl-return-from jetpacs--check-date value))
  (unless (and (stringp value)
               (string-match "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)\\'" value))
    (error "jetpacs: date value must be YYYY-MM-DD (SPEC 17.4), got %S" value))
  (let ((mo (string-to-number (match-string 2 value)))
        (dy (string-to-number (match-string 3 value))))
    (unless (<= 1 mo 12) (error "jetpacs: date month must be 01-12, got %S" value))
    (unless (<= 1 dy 31) (error "jetpacs: date day must be 01-31, got %S" value)))
  value)

(cl-defun jetpacs--check-time (value)
  "Signal unless VALUE is a §17.4 time `HH:MM' with in-range fields.
A `jetpacs-ref' passes: the resolved value is typed at materialization."
  (when (jetpacs-ref-p value) (cl-return-from jetpacs--check-time value))
  (unless (and (stringp value)
               (string-match "\\`\\([0-9]\\{2\\}\\):\\([0-9]\\{2\\}\\)\\'" value))
    (error "jetpacs: time value must be HH:MM (SPEC 17.4), got %S" value))
  (let ((hh (string-to-number (match-string 1 value)))
        (mm (string-to-number (match-string 2 value))))
    (unless (<= 0 hh 23) (error "jetpacs: time hour must be 00-23, got %S" value))
    (unless (<= 0 mm 59) (error "jetpacs: time minute must be 00-59, got %S" value)))
  value)

(cl-defun jetpacs--check-font-weight (v)
  "Signal unless V is a §17.1 font weight: the string \"normal\" or \"bold\",
or an integer multiple of 100 from 100 through 900.
A `jetpacs-ref' passes: the resolved value is typed at materialization."
  (when (jetpacs-ref-p v) (cl-return-from jetpacs--check-font-weight v))
  (unless (or (member v '("normal" "bold"))
              (and (integerp v) (<= 100 v 900) (zerop (mod v 100))))
    (error "jetpacs: font_weight must be \"normal\"/\"bold\" or an integer multiple of 100 in 100..900, got %S" v))
  v)

(defun jetpacs--check-badge (v)
  "Signal unless V is a §17.2 badge value (a string or a number); return V."
  (unless (or (stringp v) (numberp v))
    (error "jetpacs: badge must be a string or number, got %S" v))
  v)

(defun jetpacs--check-image-url (url)
  "Signal unless URL is an advertised §17.2 image form: https or data:image.
Only the URI FORM is checked here; per-target feature advertisement is a
runtime concern (JW-7)."
  (unless (and (stringp url)
               (or (string-prefix-p "https://" url)
                   (string-prefix-p "data:image/" url)))
    (error "jetpacs: image url must be https:// or data:image/ (SPEC 17.2), got %S" url))
  (when (string-prefix-p "data:image/svg+xml" url)
    (error "jetpacs: data:image/svg+xml is an active format, rejected before decode (SPEC 17.2)"))
  url)

;;;; The node funnel

(defun jetpacs-make-node (type &rest kvs)
  "Build a node plist of TYPE from KVS, alternating KEYWORD VALUE pairs.
Pairs whose VALUE is nil are omitted, so optional members read as plain
keyword arguments at the call site.  Emit JSON false as the value
`:json-false' (it survives the nil-drop); leave an absent member out.
TYPE nil builds a bare plist with no `:t' discriminator, used by
sub-specs (action descriptors, spans, table cells) that carry no type.

A `jetpacs-ref' VALUE is hoisted into the node's `:bind' member (SPEC
13.8.3) — the member itself stays absent and the Companion resolves it
from the surface data document — after checking that the member may be
bound and that the pointer is well formed.  Only a typed node may bind.
A `jetpacs-template' VALUE for `:children' becomes the node's
`:template' beside a `:children' binding (SPEC 13.8.5)."
  (let (body binds (in-template (> jetpacs--template-depth 0)))
    (while kvs
      (let ((k (pop kvs)) (v (pop kvs)))
        (cond
         ((null v))
         ((jetpacs-template-spec-p v)
          (unless (and type (eq k :children))
            (error "jetpacs: a template expands a node's :children, not %S (SPEC 13.8.5)" k))
          (push :children binds)
          (push (jetpacs-template-spec-pointer v) binds)
          (push :template body)
          (push (jetpacs-template-spec-root v) body))
         ((jetpacs-ref-p v)
          (unless type
            (error "jetpacs: %S binds a member of a sub-spec; only a node may bind (SPEC 13.8.3)" k))
          (let ((name (jetpacs--wire-name k)))
            ;; Inside a template `key' may be bound; `jetpacs-check-template'
            ;; then confirms it is the template node that binds it.
            (when-let* ((reason (jetpacs-unbindable-reason type name in-template)))
              (error "jetpacs: %s" reason))
            (jetpacs-pointer-tokens (jetpacs-ref-pointer v) name in-template)
            (push k binds)
            (push (jetpacs-ref-pointer v) binds)))
         (t (push k body) (push v body)))))
    (setq body (nreverse body))
    (when binds
      (setq body (append body (list :bind (nreverse binds)))))
    (if type (cons :t (cons type body)) body)))

(defun jetpacs-node-p (x)
  "Non-nil when X is a single node/sub-spec plist (car is a keyword).
A list *of* nodes has a cons as its car instead, which is what lets
`jetpacs--as-children' tell one node from a list of children."
  (and (consp x) (keywordp (car x))))

(defun jetpacs-root-node-p (x)
  "Non-nil when X is a typed Node: a plist whose head is `:t' (§16.1).
Stricter than `jetpacs-node-p', which also accepts `:t'-less sub-specs
\(action descriptors, spans, table cells).  Use where a root Node is required."
  (and (consp x) (eq (car x) :t)))

(defun jetpacs-stateful-node-p (node)
  "Whether typed NODE participates in SPEC 14.6 input state.
The button pair and editor are conditional exactly as on the receiver: a
button needs an authored `checked', and only a local editor explicitly
publishing state is a draft.  Installed renderer extensions may also mark
node types stateful when a named member is present."
  (let* ((type (and (jetpacs-root-node-p node) (plist-get node :t)))
         (ext-member (and type
                          (cdr (assoc type jetpacs-renderer-extension-stateful-when-present)))))
    (or (and ext-member
             (plist-member node (intern (concat ":" ext-member)))
             t)
        (and (member type jetpacs-stateful-node-types)
             (pcase type
               ((or "button" "icon_button") (plist-member node :checked))
               ("editor" (and (eq (plist-get node :publish_state) t)
                              (not (plist-member node :document))))
               (_ t))))))

(defun jetpacs-check-retained-content (content)
  "Signal unless CONTENT is a read-only retained-variant node tree.
Retained alternatives may carry ordinary remote actions, but no SPEC 14.6
stateful node, editor, or nested `variant_host'.  Opaque application data is
not interpreted as a node tree.  Return CONTENT."
  (unless (jetpacs-root-node-p content)
    (error "jetpacs: retained variant content must be a root node, got %S"
           content))
  (cl-labels
      ((walk (value)
         (cond
          ((vectorp value) (mapc #'walk value))
          ((hash-table-p value) (maphash (lambda (_key child) (walk child)) value))
          ((and (consp value) (keywordp (car value)))
           (when (jetpacs-root-node-p value)
             (let ((type (plist-get value :t)))
               (cond
                ((equal type "variant_host")
                 (error "jetpacs: nested variant_host is prohibited"))
                ((equal type "editor")
                 (error "jetpacs: editor is prohibited in retained variant content"))
                ((jetpacs-stateful-node-p value)
                 (error "jetpacs: stateful node %S is prohibited in retained variant content"
                        type)))))
           (cl-loop for (key child) on value by #'cddr
                    unless (memq key '(:args :meta :value))
                    do (walk child)))
          ((consp value)
           (walk (car value))
           (walk (cdr value))))))
    (walk content))
  content)

(defun jetpacs-check-variant-host (id value variants)
  "Validate one retained host over VARIANTS; return VARIANTS.
ID and VALUE are identifiers.  VARIANTS is a vector or list of exactly shaped
`{value, content}' plists.  The full retained subtree has document-global
node IDs, so duplicates among the host and all alternatives are rejected."
  (jetpacs-check-identifier id ":id")
  (jetpacs-check-identifier value ":value")
  (unless (or (vectorp variants) (proper-list-p variants))
    (error "jetpacs: variant_host variants must be an array"))
  (let ((entries (append variants nil)))
    (unless (<= 2 (length entries) jetpacs-max-variants-per-host)
      (error "jetpacs: variant_host must contain 2..%d variants"
             jetpacs-max-variants-per-host))
    (let (values (ids (list id)))
      (dolist (entry entries)
        (unless (and (consp entry) (keywordp (car entry))
                     (= (length entry) 4)
                     (plist-member entry :value)
                     (plist-member entry :content)
                     (cl-loop for (key _member) on entry by #'cddr
                              always (memq key '(:value :content))))
          (error "jetpacs: variant entry must contain exactly value and content, got %S"
                 entry))
        (let ((entry-value (plist-get entry :value))
              (content (plist-get entry :content)))
          (jetpacs-check-identifier entry-value "variant value")
          (push entry-value values)
          (jetpacs-check-retained-content content)
          (setq ids (jetpacs-collect-node-ids content ids))))
      (unless (= (length values)
                 (length (cl-remove-duplicates values :test #'equal)))
        (error "jetpacs: variant values must be distinct"))
      (unless (member value values)
        (error "jetpacs: variant_host value %S names no authored variant" value))
      (unless (= (length ids)
                 (length (cl-remove-duplicates ids :test #'equal)))
        (error "jetpacs: retained host node IDs must be globally unique")))
    variants))

(defun jetpacs--wire-name (key)
  "The contract member name the option keyword KEY addresses.
A constructor spells a multi-word member with a hyphen (`:content-padding'
for `content_padding'); the §16.5 universal attributes keep the wire
spelling (`:scroll_here'), so mapping hyphen to underscore is correct for
both and lossless (no contract member name contains a hyphen)."
  (string-replace "-" "_" (substring (symbol-name key) 1)))

(defconst jetpacs--universal-wire-names
  (mapcar #'jetpacs--wire-name jetpacs-universal-attributes)
  "`jetpacs-universal-attributes' as contract member names.")

(defun jetpacs-member-tag (type name)
  "The §17.1 field type of member NAME on node TYPE, or nil when untyped.
The amendment #192 order: the `node.member' field type, a node-scoped or
bare enum domain, the bare field type, the `on_' rule, the `children'
rule.  An unknown TYPE types only the universal attributes."
  (let ((row (and type (jetpacs-node-schema-row type)))
        (scoped (and type (concat type "." name))))
    (if (null row)
        (and (member name jetpacs--universal-wire-names)
             (cdr (assoc name jetpacs-field-types)))
      (or (cdr (assoc scoped jetpacs-field-types))
          (and (or (assoc scoped jetpacs-contract-enums)
                   (assoc name jetpacs-contract-enums))
               "enum")
          (let ((bare (cdr (assoc name jetpacs-field-types))))
            (and bare (not (equal bare "varies-per-node")) bare))
          (and (string-prefix-p "on_" name) "action-descriptor")
          (and (equal name "children") "node-array")))))

(defun jetpacs-unbindable-reason (type name &optional template-root beside-template)
  "Why member NAME of node TYPE may not be bound (SPEC 13.8.3), or nil.
Identity, dispatch, and every member whose type may carry a Node or an
ActionDescriptor stay authored; the lists come from the contract's
`data_model_schema' through `jetpacs-data-contract'.  SPEC 13.8.5 admits
exactly two exceptions: `key' on a template node (TEMPLATE-ROOT) and
`children' on the node carrying the template (BESIDE-TEMPLATE)."
  (let ((row (and type (jetpacs-node-schema-row type))))
    (cond
     ((or (and template-root (equal name "key"))
          (and beside-template (equal name "children")))
      nil)
     ((member name (plist-get jetpacs-data-contract :unbindable_members))
      (format "%s MUST NOT be bound (SPEC 13.8.3)" name))
     ((string-prefix-p "on_" name)
      (format "%s is an ActionDescriptor and MUST NOT be bound" name))
     ((and row
           (not (member name (append (nth 1 row) (nth 2 row))))
           (not (member name jetpacs--universal-wire-names)))
      (format "%s is not a member of %s" name type))
     ((member (jetpacs-member-tag type name)
              (plist-get jetpacs-data-contract :unbindable_tags))
      (format "%s (%s) MUST NOT be bound (SPEC 13.8.3)"
              name (jetpacs-member-tag type name)))
     (t nil))))

(defun jetpacs--check-options (type opts)
  "Signal unless every option keyword in OPTS is a member of node TYPE.
The `&rest'-children containers read their options with `plist-get', so
before this an unknown key was SILENTLY DROPPED — a typo (`:spacng') and,
far more often, a universal attribute passed where it does not belong
\(`(jetpacs-row … :padding 8)' emitted a row with no padding).  The
`cl-defun &key' constructors have always refused an unknown keyword; this
gives the containers the same guarantee, against the generated
`jetpacs-node-schema' so an amendment cannot leave it behind."
  (let* ((row (jetpacs-node-schema-row type))
         (allowed (append (nth 1 row) (nth 2 row)))
         (p opts))
    (unless row
      (error "jetpacs: no contract schema for node type %S" type))
    (while p
      (let* ((key (pop p))
             (name (jetpacs--wire-name key)))
        (pop p)                         ; the value
        (unless (member name allowed)
          (if (member name jetpacs--universal-wire-names)
              (error "jetpacs-%s: %S is a universal attribute (SPEC 16.5), not a `%s' member; attach it with `jetpacs-with-attrs'"
                     type key type)
            (error "jetpacs-%s: %S is not a member of `%s' (SPEC 16.1); members are %S"
                   type key type allowed)))))))

(defun jetpacs--children-and-opts (args &optional type)
  "Split container ARGS into (CHILDREN . OPTS) at the first keyword.
Child nodes are plists; the first bare keyword in ARGS marks the start of
the trailing options plist.  Lets a `&rest'-children constructor take
options: `(jetpacs-row a b :spacing 8)' separates cleanly.  A single LIST
of children works too — `(jetpacs-row (list a b) :spacing 8)' — which is
what to reach for when the children are computed.

TYPE, when given, names the node type whose contract members the trailing
options are validated against (`jetpacs--check-options')."
  (let* ((i (cl-position-if #'keywordp args))
         (split (if i (cons (cl-subseq args 0 i) (cl-subseq args i))
                  (cons args nil))))
    (when type (jetpacs--check-options type (cdr split)))
    split))

(defun jetpacs--as-children (args)
  "Normalize container ARGS to a child VECTOR (a JSON array), dropping nils.
Accepts nodes as `&rest' -- (NODE NODE ...) -- or as a single list
argument -- ((NODE NODE ...)) or a lone nil -- so `(jetpacs-row (list a
b))' and `(jetpacs-row a b)' mean the same."
  (if (and (consp args) (null (cdr args)) (jetpacs-template-spec-p (car args)))
      (car args)                        ; SPEC 13.8.5: expanded by the Companion
    (let ((kids (if (and (consp args) (null (cdr args))
                         (let ((only (car args)))
                           (or (null only)
                               (and (proper-list-p only)
                                    (cl-every #'jetpacs-node-p only)))))
                    (car args)
                  args)))
      (vconcat (remq nil kids)))))

;;;; Templates over bound arrays (SPEC 13.8.5)

(cl-defstruct (jetpacs-template-spec
               (:constructor jetpacs--make-template-spec (pointer root))
               (:copier nil))
  "A `jetpacs-template': the array POINTER and the ROOT node expanded per element."
  (pointer nil :read-only t) (root nil :read-only t))

(defconst jetpacs--template-contract (plist-get jetpacs-data-contract :template)
  "The contract's `data_model_schema.template' block (SPEC 13.8.5).")

(defconst jetpacs-template-max-nesting
  (plist-get jetpacs--template-contract :max_nesting)
  "How deep template item scopes may nest (SPEC 13.8.5).")

(defconst jetpacs-template-feature (plist-get jetpacs--template-contract :feature)
  "The SPEC 22.4 member-gating feature a templated snapshot needs.")

(defconst jetpacs--visible-contract (plist-get jetpacs-data-contract :visible)
  "The contract's `data_model_schema.visible' block (SPEC 13.8.6).")

(defconst jetpacs-visible-feature (plist-get jetpacs--visible-contract :feature)
  "The SPEC 22.4 member-gating feature a conditional node needs.")

(defun jetpacs-when (path op &rest value)
  "A SPEC 13.8.6 predicate: hold when what POINTER PATH reaches satisfies OP.
OP is one of the contract's `visible.op' values: `present', `absent',
`empty' and `non_empty' take no VALUE; `eq' and `neq' compare with a
string, number or boolean VALUE of the same JSON type; `lt', `lte', `gt'
and `gte' compare numbers.  VALUE is variadic so an explicit nil is never
mistaken for an omitted operand.  PATH is absolute, or relative inside a
`jetpacs-template' body where it resolves from the item.  Place the
predicates on a keyed child with `jetpacs-with-attrs' `:visible_when'.
Signals `jetpacs-data-error' on a malformed predicate."
  (let ((pred (list :path path :op op)))
    (when value (setq pred (append pred (list :value (car value)))))
    (jetpacs--check-predicate pred "visible_when[0]" (> jetpacs--template-depth 0))
    pred))

(defun jetpacs--check-predicate (pred path in-scope)
  "Signal `jetpacs-data-error' unless PRED is a SPEC 13.8.6 predicate at PATH.
IN-SCOPE admits a relative pointer (SPEC 13.8.5).  Returns PRED."
  (unless (and (consp pred) (keywordp (car pred)))
    (signal 'jetpacs-data-error (list path "a predicate must be an object")))
  (let ((p pred))
    (while p
      (let ((k (pop p)))
        (pop p)
        (unless (memq k '(:path :op :value))
          (signal 'jetpacs-data-error
                  (list (format "%s.%s" path (jetpacs--wire-name k))
                        "unknown predicate member"))))))
  (unless (plist-member pred :path)
    (signal 'jetpacs-data-error (list (concat path ".path") "a predicate requires path")))
  (let* ((ops (plist-get jetpacs--visible-contract :ops))
         (op (plist-get pred :op))
         (kind (cond ((member op (plist-get ops :no_value)) 'none)
                     ((member op (plist-get ops :scalar_value)) 'scalar)
                     ((member op (plist-get ops :number_value)) 'number)))
         (has-value (plist-member pred :value))
         (value (plist-get pred :value)))
    (unless kind
      (signal 'jetpacs-data-error (list (concat path ".op") "unregistered predicate op")))
    (pcase kind
      ('none (when has-value
               (signal 'jetpacs-data-error
                       (list (concat path ".value") (format "%s takes no value" op)))))
      ('number (unless (and has-value (numberp value) (jetpacs--finite-number-p value))
                 (signal 'jetpacs-data-error
                         (list (concat path ".value")
                               (format "%s requires a finite number" op)))))
      ('scalar (unless (and has-value
                            (or (stringp value) (memq value '(t :json-false))
                                (and (numberp value) (jetpacs--finite-number-p value))))
                 (signal 'jetpacs-data-error
                         (list (concat path ".value")
                               (format "%s requires a string, number or boolean" op)))))))
  (jetpacs-pointer-tokens (plist-get pred :path) (concat path ".path") in-scope)
  pred)

(defun jetpacs-check-visible-when (v path in-scope)
  "Signal `jetpacs-data-error' unless V is a SPEC 13.8.6 predicate array; return V.
PATH names the attribute (`spec.children[2].visible_when'); IN-SCOPE admits
relative pointers.  The structural rules — a keyed `children' element,
keyed siblings, nothing stateful beneath — are the walk's (`jetpacs-data.el')."
  (unless (and (vectorp v) (> (length v) 0))
    (signal 'jetpacs-data-error
            (list path "visible_when must be a non-empty array of predicates (SPEC 13.8.6)")))
  (when (> (length v) jetpacs-max-visible-predicates-per-node)
    (signal 'jetpacs-data-error (list path "exceeds max_visible_predicates_per_node")))
  (let ((i -1))
    (mapc (lambda (pred)
            (jetpacs--check-predicate pred (format "%s[%d]" path (cl-incf i)) in-scope))
          v))
  v)

(defmacro jetpacs-template (pointer &rest body)
  "Expand BODY's node once per element of the array POINTER reaches.
SPEC 13.8.5: pass the result where a container takes its children,
`(jetpacs-lazy-column (jetpacs-template \"/rows\" ROW))', and the node
carries the template beside a `:children' binding.  Inside
BODY a `jetpacs-ref' without a leading `/' resolves from the item; the
template node MUST bind `:key' (`(jetpacs-ref \"id\")'), may not author
`:key' or `:id', and nothing inside may carry `:id', input state, an
editor, a `variant_host', `capture_fields' or an authored `:item' arg,
which the Companion injects on every hook inside the item.  A Companion
without the `data.template' feature receives the expansion from Emacs."
  (declare (indent 1))
  `(jetpacs--template ,pointer
                      (let ((jetpacs--template-depth (1+ jetpacs--template-depth)))
                        ,@body)))

(defun jetpacs--template (pointer root)
  "Check ROOT as a template over POINTER and return the template spec."
  (jetpacs-pointer-tokens pointer "template" (> jetpacs--template-depth 0))
  (jetpacs-check-template root "template" (1+ jetpacs--template-depth))
  (jetpacs--make-template-spec pointer root))

(defun jetpacs--template-member-keywords (names)
  (mapcar (lambda (n) (intern (concat ":" n))) names))

(defun jetpacs--check-template-descriptor (descriptor path)
  "SPEC 13.8.5/14.3: what an ActionDescriptor inside a template may not carry."
  (when (jetpacs-node-p descriptor)
    (when (plist-member descriptor :capture_fields)
      (signal 'jetpacs-data-error
              (list (concat path ".capture_fields")
                    "capture_fields is prohibited inside a template (SPEC 13.8.5)")))
    (when (plist-member (plist-get descriptor :args) :item)
      (signal 'jetpacs-data-error
              (list (concat path ".args.item")
                    "conflicts with the item injection (SPEC 14.3)")))))

(defun jetpacs--check-templated-node (node path)
  "SPEC 13.8.5: a node carrying `:template' binds `:children' and authors none."
  (unless (plist-member (plist-get node :bind) :children)
    (signal 'jetpacs-data-error
            (list (concat path ".template") "template requires bind.children (SPEC 13.8.5)")))
  (when (plist-member node :children)
    (signal 'jetpacs-data-error
            (list (concat path ".children")
                  "children is both authored and templated (SPEC 13.8.5)"))))

(defun jetpacs-check-template (template path depth)
  "Signal `jetpacs-data-error' unless TEMPLATE obeys SPEC 13.8.5; return it.
PATH names the template (`spec.template'); DEPTH is its nesting, one for
an outermost template.  The structural rules are reported at the authored
template's path, as the Companion reports them: nesting, the bound `key',
no authored `key' or `id' on the template node, and nothing inside that
carries `id', input state, an editor, a `variant_host', a descriptor with
`capture_fields' or an authored `args.item'."
  (unless (and (jetpacs-node-p template) (plist-member template :t))
    (signal 'jetpacs-data-error (list path "must be a Node")))
  (when (> depth jetpacs-template-max-nesting)
    (signal 'jetpacs-data-error
            (list path (format "template scopes nest deeper than %d (SPEC 13.8.5)"
                               jetpacs-template-max-nesting))))
  (dolist (member (plist-get jetpacs--template-contract :root_forbidden_members))
    (when (plist-member template (intern (concat ":" member)))
      (signal 'jetpacs-data-error
              (list (format "%s.%s" path member)
                    (format "a template node MUST NOT author %s (SPEC 13.8.5)" member)))))
  (dolist (member (plist-get jetpacs--template-contract :root_must_bind))
    (unless (plist-member (plist-get template :bind) (intern (concat ":" member)))
      (signal 'jetpacs-data-error
              (list (format "%s.%s" path member)
                    (format "a template node MUST bind %s (SPEC 13.8.5)" member)))))
  ;; SPEC 13.8.6: Emacs filters arrays; a template root is never conditional.
  (when (plist-member template :visible_when)
    (signal 'jetpacs-data-error
            (list (concat path ".visible_when")
                  "a template node MUST NOT carry visible_when (SPEC 13.8.6)")))
  (let ((forbidden-types
         (plist-get (plist-get jetpacs--template-contract :forbidden_inside) :node_types))
        (hooks (jetpacs--template-member-keywords jetpacs-action-hook-keys)))
    (cl-labels
        ((scan (value vpath)
           (cond
            ((vectorp value)
             (let ((i -1))
               (mapc (lambda (child) (scan child (format "%s[%d]" vpath (cl-incf i))))
                     value)))
            ((hash-table-p value)
             (maphash (lambda (k child) (scan child (format "%s.%s" vpath k))) value))
            ((and (consp value) (keywordp (car value)))
             (let ((node-p (plist-member value :t)) (type (plist-get value :t)))
               (when node-p
                 (when (plist-member value :id)
                   (signal 'jetpacs-data-error
                           (list (concat vpath ".id")
                                 "id is prohibited inside a template (SPEC 13.8.5)")))
                 ;; `jetpacs-stateful-node-p' wants `:t' first; a parsed
                 ;; document orders members arbitrarily, so mirror it here.
                 (when (or (member type forbidden-types)
                           (when-let* ((ext-member
                                        (cdr (assoc type jetpacs-renderer-extension-stateful-when-present))))
                             (plist-member value (intern (concat ":" ext-member))))
                           (and (member type jetpacs-stateful-node-types)
                                (pcase type
                                  ((or "button" "icon_button") (plist-member value :checked))
                                  ("editor" t)
                                  (_ t))))
                   (signal 'jetpacs-data-error
                           (list vpath (format "%s is prohibited inside a template (SPEC 13.8.5)" type))))
                 (dolist (hook hooks)
                   (when-let* ((d (plist-get value hook)))
                     (jetpacs--check-template-descriptor
                      d (format "%s.%s" vpath (jetpacs--wire-name hook)))))
                 (dolist (side '(:swipe_start :swipe_end))
                   (when-let* ((swipe (plist-get value side)))
                     (let ((spath (format "%s.%s" vpath (jetpacs--wire-name side))))
                       (jetpacs--check-template-descriptor
                        (plist-get swipe :on_trigger) (concat spath ".on_trigger"))
                       (let ((i -1))
                         (mapc (lambda (action)
                                 (jetpacs--check-template-descriptor
                                  (plist-get action :on_trigger)
                                  (format "%s.actions[%d].on_trigger" spath (cl-incf i))))
                               (or (plist-get swipe :actions) []))))))
                 (when (plist-member value :template)
                   (jetpacs--check-templated-node value vpath)
                   (jetpacs-check-template (plist-get value :template)
                                           (concat vpath ".template") (1+ depth))))
               (let ((p value))
                 (while p
                   (let ((k (pop p)) (child (pop p)))
                     (unless (and node-p (memq k '(:bind :template :args :meta :value)))
                       (scan child (format "%s.%s" vpath (jetpacs--wire-name k))))))))))))
      (scan template path)))
  template)

;;;; Universal attributes (§16.5) and colors (§16.6)

(defun jetpacs-bool (value)
  "VALUE as a wire boolean: any non-nil is t, nil is `:json-false'.
The wire distinguishes ABSENT (elisp nil, which `jetpacs-make-node' drops)
from FALSE (`:json-false'), so a plain elisp boolean cannot ride a
member directly — every caller authoring live state wrote
\=`(if x t :json-false)' by hand.  This is that idiom with a name:

    :checked (jetpacs-bool (eq i selected))"
  (if value t :json-false))

(defun jetpacs--require-non-empty-string (value what)
  "Return VALUE when it is a non-empty plain string; WHAT names the member."
  (unless (and (stringp value) (> (length value) 0))
    (error "jetpacs: %s must be a non-empty plain string (SPEC 16.5.1), got %S"
           what value))
  value)

(defun jetpacs--semantic-object-exact-p (value keys)
  "Non-nil when VALUE is a keyword plist containing exactly KEYS."
  (and (consp value)
       (keywordp (car value))
       (zerop (% (length value) 2))
       (= (length value) (* 2 (length keys)))
       (cl-loop for (key _member) on value by #'cddr
                always (memq key keys))
       (cl-loop for key in keys always (plist-member value key))))

(defun jetpacs--semantic-object-keys (name)
  "Return contract-generated keyword members for nested semantic object NAME."
  (let ((row (cadr (assoc name jetpacs-semantic-object-schema))))
    (unless row
      (error "jetpacs: unknown generated semantic object schema %S" name))
    (mapcar (lambda (member) (intern (concat ":" member)))
            (append (plist-get row :required)
                    (plist-get row :optional)))))

(defun jetpacs--check-semantic-collection (value)
  "Validate and return a SemanticCollection VALUE."
  (unless (jetpacs--semantic-object-exact-p
           value (jetpacs--semantic-object-keys "collection"))
    (error "jetpacs: semantic collection must contain exactly row_count and column_count"))
  (jetpacs-check-integer (plist-get value :row_count)
                         "semantic collection row_count" 0 nil)
  (jetpacs-check-integer (plist-get value :column_count)
                         "semantic collection column_count" 1 nil)
  value)

(defun jetpacs--check-semantic-collection-item (value)
  "Validate and return a SemanticCollectionItem VALUE."
  (unless (jetpacs--semantic-object-exact-p
           value (jetpacs--semantic-object-keys "collection_item"))
    (error "jetpacs: semantic collection item must contain exactly row_index, row_span, column_index, and column_span"))
  (jetpacs-check-integer (plist-get value :row_index)
                         "semantic collection item row_index" 0 nil)
  (jetpacs-check-integer (plist-get value :row_span)
                         "semantic collection item row_span" 1 nil)
  (jetpacs-check-integer (plist-get value :column_index)
                         "semantic collection item column_index" 0 nil)
  (jetpacs-check-integer (plist-get value :column_span)
                         "semantic collection item column_span" 1 nil)
  value)

(defun jetpacs--check-semantic-action (value)
  "Validate and return one SemanticAction VALUE."
  (unless (jetpacs--semantic-object-exact-p
           value (jetpacs--semantic-object-keys "action"))
    (error "jetpacs: semantic action must contain exactly label and on_action"))
  (jetpacs--require-non-empty-string (plist-get value :label)
                                     "semantic action label")
  (jetpacs-check-descriptor (plist-get value :on_action)
                            "semantic action on_action")
  value)

(defun jetpacs--check-semantics-object (value)
  "Validate and return a closed authoring-layer Semantics VALUE.
Receivers ignore future members, but this current helper rejects unknown keys
so a misspelling cannot silently disappear."
  (unless (and (consp value) (keywordp (car value))
               (zerop (% (length value) 2)))
    (error "jetpacs: semantics must be a non-empty keyword plist, got %S"
           value))
  (let (labels seen)
    (cl-loop for (key member) on value by #'cddr do
             (unless (memq key jetpacs-semantic-members)
               (error "jetpacs: semantics has unknown member %S" key))
             (when (memq key seen)
               (error "jetpacs: semantics has duplicate member %S" key))
             (push key seen)
             (pcase (cdr (assoc (substring (symbol-name key) 1)
                                (plist-get jetpacs-semantics-schema
                                           :field-types)))
               ("non-empty-plain-string"
                (jetpacs--require-non-empty-string member key))
               ("integer-1-6"
                (jetpacs-check-integer member ":heading_level" 1 6))
               ("live-region-enum"
                (jetpacs-check-enum member jetpacs-semantic-live-regions
                                    ":live_region"))
               ("semantic-collection-object"
                (jetpacs--check-semantic-collection member))
               ("semantic-collection-item-object"
                (jetpacs--check-semantic-collection-item member))
               ("boolean" (jetpacs-check-bool member key))
               ("finite-number"
                (jetpacs--check-number member key nil nil))
               ("semantic-action-array"
                (unless (or (vectorp member) (proper-list-p member))
                  (error "jetpacs: semantics actions must be an array"))
                (when (> (length member)
                         jetpacs-max-semantic-actions-per-node)
                  (error "jetpacs: semantics actions exceed the fixed limit %d"
                         jetpacs-max-semantic-actions-per-node))
                (mapc (lambda (action)
                        (jetpacs--check-semantic-action action)
                        (push (plist-get action :label) labels))
                      member))
               (_ (error "jetpacs: generated semantics schema has no validator for %S"
                         key))))
    (unless (= (length labels)
               (length (cl-remove-duplicates labels :test #'equal)))
      (error "jetpacs: semantic action labels must be distinct")))
  value)

(defun jetpacs-semantic-collection (row-count column-count)
  "Return a SemanticCollection with ROW-COUNT rows and COLUMN-COUNT columns."
  (jetpacs--check-semantic-collection
   (list :row_count row-count :column_count column-count)))

(defun jetpacs-semantic-collection-item
    (row-index row-span column-index column-span)
  "Return a SemanticCollectionItem at ROW-INDEX/COLUMN-INDEX.
ROW-SPAN and COLUMN-SPAN are positive extents within the nearest authored
collection ancestor."
  (jetpacs--check-semantic-collection-item
   (list :row_index row-index :row_span row-span
         :column_index column-index :column_span column-span)))

(defun jetpacs-semantic-action (label on-action)
  "Return a SemanticAction named LABEL that invokes ON-ACTION.
ON-ACTION is an ordinary ActionDescriptor and therefore retains every normal
profile, confirmation, durability, capture, and byte-budget gate."
  (jetpacs--check-semantic-action
   (list :label label :on_action on-action)))

(cl-defun jetpacs-with-semantics
    (node &key name description state-description error pane-title
          heading-level live-region collection collection-item
          ((:traversal-group traversal-group) nil traversal-group-supplied-p)
          traversal-index actions)
  "Return NODE with a validated toolkit-neutral Semantics object.
NAME, DESCRIPTION, STATE-DESCRIPTION, ERROR, and PANE-TITLE are non-empty
plain strings.  HEADING-LEVEL is 1..6; LIVE-REGION is polite or assertive.
COLLECTION and COLLECTION-ITEM come from their public constructors.
TRAVERSAL-GROUP uses `t' or `:json-false' so JSON false remains distinct from
omission; TRAVERSAL-INDEX is finite.  ACTIONS is an array of at most the
contract-projected fixed limit of distinct-label SemanticActions.  NODE is not
mutated, and unknown keyword arguments are rejected by `cl-defun'."
  (unless (jetpacs-root-node-p node)
    (error "jetpacs-with-semantics: NODE must be a typed Node, got %S" node))
  (let ((semantics
         (jetpacs-make-node
          nil
          :name name
          :description description
          :state_description state-description
          :error error
          :pane_title pane-title
          :heading_level heading-level
          :live_region (and live-region (format "%s" live-region))
          :collection collection
          :collection_item collection-item
          :traversal_group (and traversal-group-supplied-p traversal-group)
          :traversal_index traversal-index
          :actions (and actions (vconcat actions)))))
    (unless semantics
      (error "jetpacs-with-semantics: at least one semantics member is required"))
    (when (and traversal-group-supplied-p (null traversal-group))
      (error "jetpacs-with-semantics: use :json-false for JSON false"))
    (jetpacs--check-semantics-object semantics)
    (plist-put (copy-sequence node) :semantics semantics)))

(defun jetpacs-with-attrs (node &rest attrs)
  "Return NODE (a node plist) with universal ATTRS merged in.
ATTRS is a plist of universal attribute keywords; nil-valued members are
dropped, and a supplied attribute OVERRIDES an existing one of the same
name (last wins, no duplicate member).  Each value is validated against
its §16.5 grammar.  Signals an error on a non-universal key or an invalid
value.  NODE is not mutated.  A `jetpacs-ref' value is hoisted into
`:bind' exactly as `jetpacs-make-node' hoists one (SPEC 13.8.3); inside a
`jetpacs-template' that is how the template node binds its `:key'."
  (let ((out (copy-sequence node))
        (in-template (> jetpacs--template-depth 0)))
    (while attrs
      (let ((k (pop attrs)) (v (pop attrs)))
        (when v
          (unless (memq k jetpacs-universal-attributes)
            (error "jetpacs-with-attrs: %S is not a universal attribute" k))
          (if (jetpacs-ref-p v)
              (let ((name (jetpacs--wire-name k)))
                (when-let* ((reason (jetpacs-unbindable-reason
                                     (plist-get node :t) name in-template)))
                  (error "jetpacs: %s" reason))
                (jetpacs-pointer-tokens (jetpacs-ref-pointer v) name in-template)
                (setq out (plist-put out :bind
                                     (plist-put (copy-sequence (plist-get out :bind))
                                                k (jetpacs-ref-pointer v)))))
            (jetpacs--check-attr k v)
            (setq out (plist-put out k v))))))
    out))

(defun jetpacs-color-valid-p (color)
  "Non-nil when COLOR is a KNOWN §16.6 color: a standard theme role or hex.
An unknown role is still legal on the wire (the Companion falls back to a
legible color); this predicate is a builder-side sanity check for standard
roles, not a gate.  Attribute validation uses the looser `jetpacs--check-color'
(any §4.4 identifier), which accepts unknown roles."
  (and (stringp color)
       (or (member color jetpacs-theme-roles)
           (string-match-p jetpacs--hex-color-re color))))

;;;; Live-wire and canonical serialization
;;
;; `jsonrpc.el' is the live encoder and, on Emacs 30, calls
;; `json-serialize' with exactly these false/null sentinels.  Keep the
;; compact helper here so sender-side byte budgets and frame gates measure
;; the representation that will actually be sent without paying the much
;; larger recursive key-sorting cost of the golden serializer below.

(defun jetpacs-node->wire-json (value)
  "Serialize VALUE as compact JSON using `jsonrpc.el' wire sentinels."
  (json-serialize value :false-object :json-false :null-object nil))

(defvar jetpacs--last-wire-bytes nil
  "One-slot `(VALUE . BYTES)' memo avoiding double serialization per push.")

(defun jetpacs-node-wire-bytes (value)
  "Return the live compact JSON size of VALUE in octets."
  (if (and jetpacs--last-wire-bytes
           (eq value (car jetpacs--last-wire-bytes)))
      (cdr jetpacs--last-wire-bytes)
    (let ((bytes (string-bytes (jetpacs-node->wire-json value))))
      (setq jetpacs--last-wire-bytes (cons value bytes))
      bytes)))

;;;; Canonical serialization
;;
;; Inspection / test / regeneration only -- NOT the live push path (that is
;; jsonrpc.el inside ebp.el).  Reproduces the goldens' own formula, `json.dumps(obj,
;; sort_keys=True, separators=(",",":"), ensure_ascii=False)'
;; (ebp/validate.py), so builder output can be compared byte-for-byte to
;; `ebp/goldens/'.  Emacs `json-serialize' is already compact and emits
;; raw UTF-8; the one thing it does not do is sort keys.

(defun jetpacs-node->canonical-json (value)
  "Serialize VALUE to canonical EBP JSON (keys sorted recursively, compact).
Objects are keyword-keyed plists; arrays are vectors; JSON true/false are
elisp `t'/`:json-false'; nil-valued object members are dropped; numbers
keep their elisp int/float type.  Leaf strings and numbers are escaped by
`json-serialize'."
  (cond
   ((eq value t) "true")
   ((eq value :json-false) "false")
   ((eq value :false) "false")           ; tolerate ebp.el's strict sentinel
   ((vectorp value)
    (concat "[" (mapconcat #'jetpacs-node->canonical-json value ",") "]"))
   ((hash-table-p value)                  ; a string-keyed JSON object (e.g. month_grid marks)
    (let (pairs)
      (maphash (lambda (k v) (push (cons k v) pairs)) value)
      (setq pairs (sort pairs (lambda (a b) (string< (car a) (car b)))))
      (concat "{"
              (mapconcat (lambda (p)
                           (concat (json-serialize (car p)) ":"
                                   (jetpacs-node->canonical-json (cdr p))))
                         pairs ",")
              "}")))
   ((and (consp value) (keywordp (car value)))
    (let (pairs (kvs value))
      (while kvs
        (let ((k (pop kvs)) (v (pop kvs)))
          (when v
            (push (cons (substring (symbol-name k) 1) v) pairs))))
      (setq pairs (sort pairs (lambda (a b) (string< (car a) (car b)))))
      (concat "{"
              (mapconcat (lambda (p)
                           (concat (json-serialize (car p)) ":"
                                   (jetpacs-node->canonical-json (cdr p))))
                         pairs ",")
              "}")))
   (t (json-serialize value))))

;;;; Action descriptors (§14)

(cl-defun jetpacs-action (name &key args when-offline dedupe ttl-s confirm
                               capture-fields open-surface)
  "Build a remote ActionDescriptor for action NAME (SPEC §14.1).
NAME MUST be a §4.4 namespaced identifier containing at least one dot.
WHEN-OFFLINE is `drop' (the default), `queue', or `wake' (symbol or
string); `queue'/`wake' require TTL-S to be an integer in 1..604800, and
`drop' forbids both TTL-S and DEDUPE.  DEDUPE is an identifier, CONFIRM a
non-empty string, ARGS a member plist, CAPTURE-FIELDS a list of distinct
field-id strings.  OPEN-SURFACE is the feature-gated app Surface ID the
Companion presents locally for the same occurrence.  Statically invalid input
signals an error at build time."
  (unless (and (jetpacs-identifier-p name) (string-search "." name))
    (error "jetpacs-action: action name %S must be a §4.4 namespaced identifier containing a dot (SPEC 14.1)" name))
  (let* ((policy (and when-offline (format "%s" when-offline)))
         (effective (or policy "drop")))
    (cond
     ((member effective '("queue" "wake"))
      (unless (and (integerp ttl-s) (<= 1 ttl-s 604800))
        (error "jetpacs-action: `%s' requires :ttl-s an integer 1..604800 (SPEC 14.1), got %S"
               effective ttl-s)))
     ((equal effective "drop")
      (when ttl-s (error "jetpacs-action: :ttl-s is invalid for `drop' (SPEC 14.1)"))
      (when dedupe (error "jetpacs-action: :dedupe is invalid for `drop' (SPEC 14.1)")))
     (t (error "jetpacs-action: unknown offline policy `%s' (SPEC 14.1)" effective)))
    (when dedupe (jetpacs-check-identifier dedupe ":dedupe"))
    (when confirm
      ;; §14.1: a bare string, or the object form
      ;; {:text REQ, :title, :icon, :confirm-label, :dismiss-label} — the
      ;; face of the AlertDialog the Companion parks the dispatch behind.
      (cond
       ((stringp confirm)
        (when (string-empty-p confirm)
          (error "jetpacs-action: :confirm must be a non-empty string (SPEC 14.1)")))
       ((and (consp confirm) (keywordp (car confirm)))
        (let ((text (plist-get confirm :text)))
          (unless (and (stringp text) (not (string-empty-p text)))
            (error "jetpacs-action: :confirm object needs a non-empty :text (SPEC 14.1)")))
        (cl-loop for (key value) on confirm by #'cddr
                 do (pcase key
                      (:text)
                      ((or :title :confirm-label :dismiss-label)
                       (jetpacs-require-string value (symbol-name key)))
                      (:icon (jetpacs-check-identifier value ":icon"))
                      (_ (error "jetpacs-action: unknown :confirm key %S (SPEC 14.1)" key))))
        (setq confirm (jetpacs-make-node nil
                                     :text (plist-get confirm :text)
                                     :title (plist-get confirm :title)
                                     :icon (plist-get confirm :icon)
                                     :confirm_label (plist-get confirm :confirm-label)
                                     :dismiss_label (plist-get confirm :dismiss-label))))
       (t (error "jetpacs-action: :confirm must be a string or a plist (SPEC 14.1), got %S" confirm))))
    (when capture-fields (jetpacs--check-capture-fields capture-fields))
    (when open-surface
      (unless (and (jetpacs-identifier-p open-surface)
                   (string-match-p (rx bos "app:" alnum) open-surface))
        (error "jetpacs-action: :open-surface %S must be an app Surface ID (SPEC 14.1)"
               open-surface)))
    (when args
      (unless (and (consp args) (keywordp (car args)))
        (error "jetpacs-action: :args must be a member plist, got %S" args)))
    (jetpacs-make-node nil
                   :action name
                   :args args
                   :when_offline policy
                   :dedupe dedupe
                   :ttl_s ttl-s
                   :confirm confirm
                   :open_surface open-surface
                   :capture_fields (and capture-fields (vconcat capture-fields)))))

(defun jetpacs-view-switch (view)
  "A `view.switch' builtin action selecting multi-view VIEW (SPEC §14.2).
VIEW is a §4.4 identifier."
  (jetpacs-check-identifier view ":view")
  (jetpacs-make-node nil :builtin "view.switch" :view view))

(cl-defun jetpacs-variant-switch (id &key value)
  "A local `variant.switch' builtin selecting retained host ID.
When VALUE is an identifier it selects that authored alternative; when it is
absent the receiver advances through the host's authored order."
  (jetpacs-check-identifier id ":id")
  (when value (jetpacs-check-identifier value ":value"))
  (jetpacs-make-node nil :builtin "variant.switch" :id id :value value))

(defun jetpacs-surface-open (surface)
  "A `surface.open' builtin selecting app Surface ID SURFACE (SPEC §14.2)."
  (unless (and (jetpacs-identifier-p surface)
               (string-match-p (rx bos (or "app:" "companion:") alnum) surface))
    (error "jetpacs-surface-open: %S must be an app or companion Surface ID (SPEC 14.2)"
           surface))
  (jetpacs-make-node nil :builtin "surface.open" :surface surface))

(defun jetpacs-clipboard-copy (text)
  "A `clipboard.copy' builtin action copying string TEXT (SPEC §14.2)."
  (jetpacs-require-string text ":text")
  (jetpacs-make-node nil :builtin "clipboard.copy" :text text))

(cl-defun jetpacs-share (text &key title)
  "A `share.send' builtin action sharing string TEXT with optional TITLE (§14.2)."
  (jetpacs-require-string text ":text")
  (when title (jetpacs-require-string title ":title"))
  (jetpacs-make-node nil :builtin "share.send" :text text :title title))

(defconst jetpacs-uri-open-schemes
  '("http" "https" "mailto" "tel" "voicemail" "geo" "sms" "smsto" "mms" "mmsto")
  "The schemes `uri.open' accepts (amendment #208, contract `uri.scheme').")

(defun jetpacs-uri-open-p (uri)
  "Non-nil when URI may travel in a `uri.open' builtin (amendment #208).
An absolute URI of at most 2048 octets in `jetpacs-uri-open-schemes',
with no user information before its host."
  (and (stringp uri)
       (<= (string-bytes uri) 2048)
       (string-match "\\`\\([A-Za-z][A-Za-z0-9+.-]*\\):\\(.*\\)\\'" uri)
       (member (downcase (match-string 1 uri)) jetpacs-uri-open-schemes)
       (let ((rest (match-string 2 uri)))
         (not (and (string-prefix-p "//" rest)
                   (string-search "@" (car (split-string (substring rest 2) "[/?#]"))))))))

(defun jetpacs-uri-open (uri)
  "A `uri.open' builtin opening URI with the device's own viewer (#208).
The Companion hands it to the platform: the browser, dialer, messaging,
mail or map application.  Signals unless `jetpacs-uri-open-p' holds."
  (unless (jetpacs-uri-open-p uri)
    (error "jetpacs-uri-open: %S is not a URI in `jetpacs-uri-open-schemes'" uri))
  (jetpacs-make-node nil :builtin "uri.open" :uri uri))

(defun jetpacs-settings-open ()
  "A `companion.settings.open' builtin action (SPEC §14.2)."
  (jetpacs-make-node nil :builtin "companion.settings.open"))

(defun jetpacs-trigger-fire (id)
  "A `trigger.fire' builtin action firing the manual trigger ID (SPEC §14.2).
ID is a §4.4 identifier."
  (jetpacs-check-identifier id ":id")
  (jetpacs-make-node nil :builtin "trigger.fire" :id id))

(cl-defun jetpacs-dialog-submit (&key value capture-fields)
  "A `dialog.submit' builtin action (SPEC §14.2).
VALUE is the submitted scalar (any non-secret JSON value); CAPTURE-FIELDS a
list of distinct field ids to gather."
  (when capture-fields (jetpacs--check-capture-fields capture-fields))
  (jetpacs-make-node nil :builtin "dialog.submit"
                 :value value
                 :capture_fields (and capture-fields (vconcat capture-fields))))

(defun jetpacs-dialog-dismiss ()
  "A `dialog.dismiss' builtin action (SPEC §14.2)."
  (jetpacs-make-node nil :builtin "dialog.dismiss"))

;;;; Content nodes (§17.2)
;;
;; Type-specific members only.  Attach universal §16.5 attributes (key,
;; padding, width, ...) with `jetpacs-with-attrs'.

(cl-defun jetpacs-text (text &key style font-weight color selectable max-lines syntax)
  "A text node showing plain string TEXT (SPEC §17.2).
STYLE is body/title/headline/caption/label/mono; FONT-WEIGHT a weight name
or a number 100..900; COLOR a §16.6 color; SELECTABLE non-nil to allow
selection; MAX-LINES a positive-integer clamp; SYNTAX a §4.4 identifier
naming a highlighter."
  (jetpacs-require-string text ":text")
  (when style (setq style (jetpacs-check-enum style jetpacs--text-styles ":style")))
  (when font-weight (jetpacs--check-font-weight font-weight))
  (when color (jetpacs--check-color color))
  (when max-lines (jetpacs-check-integer max-lines ":max_lines" 1 nil))
  (when syntax (jetpacs-check-identifier syntax ":syntax"))
  (jetpacs-make-node "text"
                 :text text
                 :style style
                 :font_weight font-weight
                 :color color
                 :selectable (jetpacs--flag selectable)
                 :max_lines max-lines
                 :syntax syntax))

(cl-defun jetpacs-span (text &key font-weight italic underline color bg mono scale on-tap)
  "A styled text run for `jetpacs-rich-text' (SPEC §17.2 RichSpan).
Plain-text TEXT; FONT-WEIGHT a name or 100..900; ITALIC/UNDERLINE/MONO
non-nil to enable; COLOR/BG §16.6 colors; SCALE a number 0.5..2.0
multiplying the run's font size relative to the text (amendment #201);
ON-TAP an ActionDescriptor that makes the run a link."
  (jetpacs-require-string text ":text")
  (when scale (jetpacs--check-number scale ":scale" 0.5 2.0))
  (when font-weight (jetpacs--check-font-weight font-weight))
  (when color (jetpacs--check-color color))
  (when bg (jetpacs--check-color bg))
  (when on-tap (jetpacs-check-descriptor on-tap ":on-tap"))
  (jetpacs-make-node nil
                 :text text
                 :font_weight font-weight
                 :italic (jetpacs--flag italic)
                 :underline (jetpacs--flag underline)
                 :color color
                 :bg bg
                 :mono (jetpacs--flag mono)
                 :scale scale
                 :on_tap on-tap))

(cl-defun jetpacs-rich-text (spans &key style)
  "A rich-text node rendering SPANS, a list from `jetpacs-span' (SPEC §17.2).
STYLE is the base text style."
  (when style (setq style (jetpacs-check-enum style jetpacs--text-styles ":style")))
  (jetpacs-make-node "rich_text" :spans (vconcat spans) :style style))

(cl-defun jetpacs-icon (name &key size color badge content-description)
  "An icon node named NAME, a string (SPEC §17.2; amendment 64).
An unresolved NAME renders a placeholder or nothing, so any string is
valid input.  SIZE a non-negative dp; COLOR a §16.6 color; BADGE a string
or number; CONTENT-DESCRIPTION an accessibility label."
  (jetpacs-require-string name ":name")
  (when size (jetpacs--check-number size ":size" 0 nil))
  (when color (jetpacs--check-color color))
  (when badge (jetpacs--check-badge badge))
  (when content-description (jetpacs-require-string content-description ":content_description"))
  (jetpacs-make-node "icon" :name name :size size :color color :badge badge
                 :content_description content-description))

(cl-defun jetpacs-image (url &key content-scale content-description)
  "An image node loading URL (SPEC §17.2).
URL MUST be an advertised form: an https URL or a data:image URI.
CONTENT-SCALE is fit/crop/fill; CONTENT-DESCRIPTION an accessibility label.
Size it with the universal `width'/`height'/`aspect_ratio' via
`jetpacs-with-attrs'."
  (jetpacs--check-image-url url)
  (when content-scale
    (setq content-scale (jetpacs-check-enum content-scale '("fit" "crop" "fill") ":content_scale")))
  (when content-description (jetpacs-require-string content-description ":content_description"))
  (jetpacs-make-node "image" :url url :content_scale content-scale
                 :content_description content-description))

(cl-defun jetpacs-date-stamp (&key day month month-index year time)
  "A date-stamp node (SPEC §17.2); at least one member SHOULD be present.
DAY is an integer 1..31, MONTH-INDEX 1..12, YEAR a non-negative integer;
MONTH and TIME are display strings."
  (when day (jetpacs-check-integer day ":day" 1 31))
  (when month (jetpacs-require-string month ":month"))
  (when month-index (jetpacs-check-integer month-index ":month_index" 1 12))
  (when year (jetpacs-check-integer year ":year" 0 nil))
  (when time (jetpacs-require-string time ":time"))
  (jetpacs-make-node "date_stamp" :day day :month month :month_index month-index
                 :year year :time time))

(cl-defun jetpacs-section-header (title &key trailing)
  "A section-header node titled TITLE (a string) (SPEC §17.2).
Optional TRAILING is a single node shown at the header's end."
  (jetpacs-require-string title ":title")
  (jetpacs-make-node "section_header" :title title :trailing trailing))

(cl-defun jetpacs-empty-state (&key icon title caption action-label on-tap)
  "An empty-state placeholder (SPEC §17.2).
ICON is a §4.4 identifier; TITLE/CAPTION/ACTION-LABEL are strings; ON-TAP
an ActionDescriptor.  ACTION-LABEL and ON-TAP are both-or-neither."
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when title (jetpacs-require-string title ":title"))
  (when caption (jetpacs-require-string caption ":caption"))
  (when action-label (jetpacs-require-string action-label ":action_label"))
  (unless (eq (null action-label) (null on-tap))
    (error "jetpacs-empty-state: :action-label and :on-tap are both-or-neither (SPEC 17.2)"))
  (when on-tap (jetpacs-check-descriptor on-tap ":on-tap"))
  (jetpacs-make-node "empty_state" :icon icon :title title :caption caption
                 :action_label action-label :on_tap on-tap))

(defconst jetpacs--progress-variants
  '("circular" "linear" "linear_wavy" "circular_wavy"
    "loading" "contained_loading")
  "SPEC §17.2 `progress.variant'.  The four expressive members draw M3's
wavy indicators and its LoadingIndicator; `value' still decides
determinate vs indeterminate for every one of them, so no second member
is needed.")

(cl-defun jetpacs-progress (&key variant value)
  "A progress node (SPEC §17.2).
VARIANT is one of `jetpacs--progress-variants' (circular by default);
VALUE a number 0..1 (omit for indeterminate)."
  (when variant (setq variant (jetpacs-check-enum variant jetpacs--progress-variants ":variant")))
  (when value (jetpacs--check-number value ":value" 0 1))
  (jetpacs-make-node "progress" :variant variant :value value))

(cl-defun jetpacs-badge (label &key icon color children)
  "A badge node showing string LABEL (SPEC §17.2).
An empty LABEL renders an attention dot.  ICON is a §4.4 identifier; COLOR
a §16.6 color; CHILDREN a list of nodes the badge annotates."
  (jetpacs-require-string label ":label")
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when color (jetpacs--check-color color))
  (jetpacs-make-node "badge" :label label :icon icon :color color
                 :children (and children (vconcat children))))

;;;; Layout nodes (§17.3)
;;
;; Containers take child nodes as `&rest' args followed by keyword options
;; (split by `jetpacs--children-and-opts').  Booleans that a golden emits
;; as explicit `false' (row/column `scroll', `tabs.pager_only') accept
;; `t' or `:json-false' and are validated by `jetpacs-check-bool'.

(defconst jetpacs--row-aligns '("top" "center" "bottom" "baseline"))
(defconst jetpacs--column-aligns '("start" "center" "end"))
(defconst jetpacs--flow-aligns '("top" "center" "bottom"))
(defconst jetpacs--arranges
  '("start" "center" "end" "space_between" "space_around" "space_evenly"))
(defconst jetpacs--box-alignments
  '("top_start" "top_center" "top_end" "center_start" "center" "center_end"
    "bottom_start" "bottom_center" "bottom_end"))
(defconst jetpacs--surface-shapes
  '("rounded" "rounded_small" "circle"
    ;; The M3 MaterialShapes polygon vocabulary — one wire name per
    ;; polygon, resolved on the Companion so bg/clip/border honor it.
    "square" "slanted" "arch" "fan" "arrow" "semi_circle" "oval" "pill"
    "triangle" "diamond" "clam_shell" "pentagon" "gem" "sunny"
    "very_sunny" "cookie_4_sided" "cookie_6_sided" "cookie_7_sided"
    "cookie_9_sided" "cookie_12_sided" "ghostish" "clover_4_leaf"
    "clover_8_leaf" "burst" "soft_burst" "boom" "soft_boom" "flower"
    "puffy" "puffy_diamond" "pixel_circle" "pixel_triangle" "bun"
    "heart"))
(defconst jetpacs--table-aligns '("start" "center" "end"))

(defun jetpacs-row (&rest args)
  "A horizontal row of child nodes (SPEC §17.3).
Trailing options: :spacing (dp), :align (top/center/bottom/baseline),
:arrange (start/center/end/space_between/space_around/space_evenly),
:scroll, :fill (booleans t or :json-false), :overlap -- a POSITIVE
dp by which the children interlock (spacing stays non-negative under
SPEC 16.5; overlap is the one door to a negative arrangement, and the
two are mutually exclusive) -- and :content-padding, a dp drawn INSIDE
the scroll viewport so the content scrolls under it (needs :scroll;
a static row wants universal padding instead)."
  (let* ((split (jetpacs--children-and-opts args "row"))
         (opts (cdr split))
         (spacing (plist-get opts :spacing))
         (overlap (plist-get opts :overlap))
         (content-padding (plist-get opts :content-padding))
         (align (plist-get opts :align))
         (arrange (plist-get opts :arrange))
         (scroll (plist-get opts :scroll))
         (fill (plist-get opts :fill)))
    (when spacing (jetpacs--check-number spacing ":spacing" 0 nil))
    (when overlap
      (jetpacs--check-number overlap ":overlap" 0 nil)
      (when spacing
        (error "jetpacs-row: :overlap and :spacing are mutually exclusive (SPEC 17.3)")))
    (when content-padding
      (jetpacs--check-number content-padding ":content-padding" 0 nil)
      (unless scroll
        (error "jetpacs-row: :content-padding needs :scroll (SPEC 17.3) — use universal padding on a static row")))
    (when align (setq align (jetpacs-check-enum align jetpacs--row-aligns ":align")))
    (when arrange (setq arrange (jetpacs-check-enum arrange jetpacs--arranges ":arrange")))
    (when scroll (jetpacs-check-bool scroll ":scroll"))
    (when fill (jetpacs-check-bool fill ":fill"))
    (jetpacs-make-node "row"
                   :children (jetpacs--as-children (car split))
                   :spacing spacing :overlap overlap
                   :content_padding content-padding
                   :align align :arrange arrange
                   :scroll scroll :fill fill)))

(defun jetpacs-column (&rest args)
  "A vertical column of child nodes (SPEC §17.3).
Trailing options: :spacing, :align (start/center/end), :arrange, :scroll,
:fill (booleans t or :json-false), and :overlap -- a POSITIVE dp by
which the children interlock, mutually exclusive with :spacing (see
`jetpacs-row')."
  (let* ((split (jetpacs--children-and-opts args "column"))
         (opts (cdr split))
         (spacing (plist-get opts :spacing))
         (overlap (plist-get opts :overlap))
         (align (plist-get opts :align))
         (arrange (plist-get opts :arrange))
         (scroll (plist-get opts :scroll))
         (reverse-scroll (plist-get opts :reverse-scroll))
         (fill (plist-get opts :fill)))
    (when spacing (jetpacs--check-number spacing ":spacing" 0 nil))
    (when overlap
      (jetpacs--check-number overlap ":overlap" 0 nil)
      (when spacing
        (error "jetpacs-column: :overlap and :spacing are mutually exclusive (SPEC 17.3)")))
    (when reverse-scroll (jetpacs-check-bool reverse-scroll ":reverse-scroll"))
    (when align (setq align (jetpacs-check-enum align jetpacs--column-aligns ":align")))
    (when arrange (setq arrange (jetpacs-check-enum arrange jetpacs--arranges ":arrange")))
    (when scroll (jetpacs-check-bool scroll ":scroll"))
    (when fill (jetpacs-check-bool fill ":fill"))
    (jetpacs-make-node "column"
                   :children (jetpacs--as-children (car split))
                   :reverse_scroll reverse-scroll
                   :spacing spacing :overlap overlap :align align :arrange arrange
                   :scroll scroll :fill fill)))

(defun jetpacs-flow-row (&rest args)
  "A flow row whose children wrap to later runs (SPEC §17.3).
Trailing options: :spacing, :run-spacing (dp), :align (top/center/bottom),
:arrange."
  (let* ((split (jetpacs--children-and-opts args "flow_row"))
         (opts (cdr split))
         (spacing (plist-get opts :spacing))
         (run-spacing (plist-get opts :run-spacing))
         (align (plist-get opts :align))
         (arrange (plist-get opts :arrange)))
    (when spacing (jetpacs--check-number spacing ":spacing" 0 nil))
    (when run-spacing (jetpacs--check-number run-spacing ":run_spacing" 0 nil))
    (when align (setq align (jetpacs-check-enum align jetpacs--flow-aligns ":align")))
    (when arrange (setq arrange (jetpacs-check-enum arrange jetpacs--arranges ":arrange")))
    (jetpacs-make-node "flow_row"
                   :children (jetpacs--as-children (car split))
                   :spacing spacing :run_spacing run-spacing
                   :align align :arrange arrange)))

(defun jetpacs-box (&rest args)
  "A box (z-stack, back-to-front) of child nodes (SPEC §17.3).
Trailing options: :alignment (top_start..bottom_end), :on-tap, and
:on-long-tap -- with both, a press dispatches :on-tap and a long press
:on-long-tap, the same split a card makes."
  (let* ((split (jetpacs--children-and-opts args "box"))
         (opts (cdr split))
         (alignment (plist-get opts :alignment))
         (on-tap (plist-get opts :on-tap))
         (on-long-tap (plist-get opts :on-long-tap)))
    (when alignment
      (setq alignment (jetpacs-check-enum alignment jetpacs--box-alignments ":alignment")))
    (when on-tap (jetpacs-check-descriptor on-tap ":on-tap"))
    (when on-long-tap (jetpacs-check-descriptor on-long-tap ":on-long-tap"))
    (jetpacs-make-node "box"
                   :children (jetpacs--as-children (car split))
                   :alignment alignment
                   :on_tap on-tap
                   :on_long_tap on-long-tap)))

(defun jetpacs-surface (&rest args)
  "A visual surface container (SPEC §17.3; distinct from a protocol Surface).
Options: :color, :shape (rounded/rounded_small/circle, or any name from
the M3 MaterialShapes polygon vocabulary in `jetpacs--surface-shapes' --
arch, sunny, ghostish, heart, ...), :elevation (a
dp of TONAL elevation) and :shadow-elevation (a dp of the cast shadow).
They are different things: M3 spends `elevation' on tonalElevation, which
recolors nothing unless the container is the surface role, so a floating
container needs :shadow-elevation to actually float."
  (let* ((split (jetpacs--children-and-opts args "surface"))
         (opts (cdr split))
         (color (plist-get opts :color))
         (shape (plist-get opts :shape))
         (elevation (plist-get opts :elevation))
         (shadow (plist-get opts :shadow-elevation)))
    (when color (jetpacs--check-color color))
    (when shape (setq shape (jetpacs-check-enum shape jetpacs--surface-shapes ":shape")))
    (when elevation (jetpacs--check-number elevation ":elevation" 0 nil))
    (when shadow (jetpacs--check-number shadow ":shadow_elevation" 0 nil))
    (jetpacs-make-node "surface"
                   :children (jetpacs--as-children (car split))
                   :color color :shape shape :elevation elevation
                   :shadow_elevation shadow)))

(defun jetpacs-lazy-column (&rest args)
  "A lazily-composed vertical list preserving array order (SPEC §17.3).
Trailing options: :spacing (dp), :content-padding (dp),
:on-start-reached and :on-end-reached (action descriptors).  Edge hooks
require explicit target advertisement; callers must gate them before authoring."
  (let* ((split (jetpacs--children-and-opts args "lazy_column"))
         (opts (cdr split))
         (spacing (plist-get opts :spacing))
         (content-padding (plist-get opts :content-padding))
         (on-start (plist-get opts :on-start-reached))
         (on-end (plist-get opts :on-end-reached)))
    (when on-start (jetpacs-check-descriptor on-start ":on-start-reached"))
    (when on-end (jetpacs-check-descriptor on-end ":on-end-reached"))
    (when spacing (jetpacs--check-number spacing ":spacing" 0 nil))
    (when content-padding (jetpacs--check-number content-padding ":content_padding" 0 nil))
    (jetpacs-make-node "lazy_column"
                   :children (jetpacs--as-children (car split))
                   :spacing spacing :content_padding content-padding
                   :on_start_reached on-start :on_end_reached on-end)))

(defun jetpacs-variant (value content)
  "One retained alternative `{value, content}' for `jetpacs-variant-host'."
  (jetpacs-check-identifier value "variant value")
  (jetpacs-check-retained-content content)
  (jetpacs-make-node nil :value value :content content))

(defun jetpacs-variant-host (id value variants)
  "A stateful retained host selecting VALUE from ordered VARIANTS.
VARIANTS is a list of `jetpacs-variant' entries.  Every alternative is a
complete Emacs-authored read-only node tree and all of them spend the normal
whole-SurfaceSpec budgets even while inactive."
  (jetpacs-check-variant-host id value variants)
  (jetpacs-make-node "variant_host" :id id :value value
                     :variants (vconcat variants)))

(cl-defun jetpacs-spacer (&key width height weight)
  "A spacer node (SPEC §17.3), sized by WIDTH/HEIGHT/WEIGHT.
The three ARE the §16.5 universal attributes — a spacer is nothing but
its size, so they ride here as keywords instead of demanding a
`jetpacs-with-attrs' wrap; any other universal still attaches the
usual way, and each value gets the same §16.5 validation."
  (apply #'jetpacs-with-attrs (jetpacs-make-node "spacer")
         (append (when width (list :width width))
                 (when height (list :height height))
                 (when weight (list :weight weight)))))

(cl-defun jetpacs-divider (&key color thickness)
  "A divider node (SPEC §17.3).
COLOR is a §16.6 color; THICKNESS a non-negative dp."
  (when color (jetpacs--check-color color))
  (when thickness (jetpacs--check-number thickness ":thickness" 0 nil))
  (jetpacs-make-node "divider" :color color :thickness thickness))

(cl-defun jetpacs-swipe-action (label &key icon color on-trigger)
  "One labeled action inside a rich reveal-first swipe side (SPEC §17.3)."
  (jetpacs--require-non-empty-string label ":label")
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when color (jetpacs--check-color color))
  (jetpacs-check-descriptor on-trigger ":on-trigger")   ; required (§17.3)
  (jetpacs-make-node nil :label label :icon icon :color color :on_trigger on-trigger))

(cl-defun jetpacs-swipe (label-or-actions &key icon color on-trigger commit
                                          presentation)
  "Build a legacy commit swipe or a rich reveal-first swipe side (SPEC §17.3).

When LABEL-OR-ACTIONS is a string, preserve the legacy one-action shape and
use ICON, COLOR, and ON-TRIGGER.  When it is a list or vector of one through
four `jetpacs-swipe-action' objects, ordinary swipes only reveal those actions.
COMMIT opts into the deliberately deeper first-action commit gesture and is
valid only for rich sides containing at most two actions.  PRESENTATION is
\"reveal\" (the default) or \"popup\" (amendment #207): a popup side never
displaces the item; a fling opens its actions as a floating row of icon
buttons beside the gesture, and it cannot COMMIT."
  (if (stringp label-or-actions)
      (progn
        (when (or commit presentation)
          (error "jetpacs: :commit and :presentation belong only to a rich swipe side (SPEC 17.3)"))
        (jetpacs-swipe-action label-or-actions
                              :icon icon :color color :on-trigger on-trigger))
    (when (or icon color on-trigger)
      (error "jetpacs: rich swipe styling/actions belong on each jetpacs-swipe-action"))
    (let* ((actions
            (cond
             ((vectorp label-or-actions) label-or-actions)
             ((listp label-or-actions) (vconcat label-or-actions))
             (t (error "jetpacs: rich swipe actions must be a list or vector"))))
           (side (jetpacs-make-node nil :actions actions :commit commit
                                    :presentation presentation)))
      (jetpacs--check-swipe side "rich swipe")
      side)))

(defconst jetpacs--card-variants '("filled" "elevated" "outlined"))

(defconst jetpacs--pane-scaffold-variants '("list_detail" "supporting"))

(cl-defun jetpacs-pane-scaffold (list detail &key extra variant)
  "An adaptive two- or three-pane layout (SPEC §17.3).

LIST and DETAIL are the two panes; EXTRA is an optional third.  The
Companion places them BY WINDOW SIZE — side by side where there is room,
one at a time where there is not — which is the whole point of the node,
and the reason a `row' of two columns is not a substitute: a row is the
wide layout always, on every screen.

VARIANT is list_detail (default) or supporting, which is M3's other pane
ROLE assignment (a main pane with a supporting one), not a different
layout engine."
  (unless (jetpacs-root-node-p list)
    (error "jetpacs-pane-scaffold: LIST must be a node, got %S" list))
  (unless (jetpacs-root-node-p detail)
    (error "jetpacs-pane-scaffold: DETAIL must be a node, got %S" detail))
  (when (and extra (not (jetpacs-root-node-p extra)))
    (error "jetpacs-pane-scaffold: :extra must be a node, got %S" extra))
  (when variant
    (setq variant (jetpacs-check-enum variant jetpacs--pane-scaffold-variants
                                       ":variant")))
  (jetpacs-make-node "pane_scaffold" :list list :detail detail
                 :extra extra :variant variant))

(defun jetpacs-card (&rest args)
  "A card container of child nodes (SPEC §17.3).
Trailing options: :on-tap, :on-long-tap (ActionDescriptors); :swipe-start,
:swipe-end (from `jetpacs-swipe'); :variant, one of
`jetpacs--card-variants' (elevated by default, which is what the
Companion has always drawn)."
  (let* ((split (jetpacs--children-and-opts args "card"))
         (opts (cdr split))
         (on-tap (plist-get opts :on-tap))
         (on-long-tap (plist-get opts :on-long-tap))
         (swipe-start (plist-get opts :swipe-start))
         (swipe-end (plist-get opts :swipe-end))
         (variant (plist-get opts :variant)))
    (when on-tap (jetpacs-check-descriptor on-tap ":on-tap"))
    (when on-long-tap (jetpacs-check-descriptor on-long-tap ":on-long-tap"))
    (when swipe-start (jetpacs--check-swipe swipe-start ":swipe-start"))
    (when swipe-end (jetpacs--check-swipe swipe-end ":swipe-end"))
    (when variant
      (setq variant (jetpacs-check-enum variant jetpacs--card-variants ":variant")))
    (jetpacs-make-node "card"
                   :children (jetpacs--as-children (car split))
                   :on_tap on-tap
                   :on_long_tap on-long-tap
                   :swipe_start swipe-start
                   :swipe_end swipe-end
                   :variant variant)))

(cl-defun jetpacs-list-item (&key leading title subtitle overline trailing
                                  on-tap on-long-tap swipe-start swipe-end
                                  padding key (spacing 12) (variant "outlined")
                                  (weighted t))
  "An elevated list-item card with a flexible middle and pinned edges.
The standard \"leading · title/subtitle · trailing\" list row, laid out
so the trailing controls are never pushed off-screen.

LEADING is an optional node at the start (an icon, checkbox, or avatar).
OVERLINE / TITLE / SUBTITLE build the flexible text column (any
subset).  They can be plain strings (which receive default styling) or
pre-built `jetpacs-text' nodes.
TRAILING is a single node, or a list of nodes, pinned at the end (a status
badge, icon buttons) — each keeps its intrinsic width.
ON-TAP makes the whole card tappable; ON-LONG-TAP fires on long-press;
SWIPE-START / SWIPE-END attach swipe actions; PADDING pads the card; SPACING
is the gap between the row's parts; VARIANT defaults to outlined, and nil
omits it.  WEIGHTED nil drops the middle column's flex weight; both are for a
target whose profile does not advertise `card.variant' or `column.weight'.
KEY rides the outer card as its stable `lazy_column' identity (see
`jetpacs-card') — give every dynamic list row one (the org id, the
file path) so reorders and inserts never smear state across rows.

The middle column carries the flex weight, so the trailing children keep
their width — the layout trap a bare `(jetpacs-row (jetpacs-column …) …)'
falls into, since a `column' renders `fillMaxWidth'.  Composes existing
nodes (`card' > `row' > weighted `column'); it is not a new wire node type."
  (let* ((ensure-text (lambda (node style)
                        (if (stringp node) (jetpacs-text node :style style) node)))
         (texts (delq nil
                      (list (and overline (funcall ensure-text overline "label"))
                            (and title    (funcall ensure-text title "body"))
                            (and subtitle (funcall ensure-text subtitle "caption")))))
         (column (apply #'jetpacs-column (append texts (list :spacing 2))))
         (middle (if weighted (jetpacs-with-attrs column :weight 1) column))
         (trailing-nodes (cond ((null trailing) nil)
                               ((jetpacs-node-p trailing) (list trailing))
                               (t (append trailing nil))))
         (children (delq nil (append (list leading middle) trailing-nodes)))
         (row (apply #'jetpacs-row (append children (list :align "center" :spacing spacing))))
         (card-args (delq nil (list row (when on-tap :on-tap) on-tap
                                    (when on-long-tap :on-long-tap) on-long-tap
                                    (when swipe-start :swipe-start) swipe-start
                                    (when swipe-end :swipe-end) swipe-end
                                    (when variant :variant) variant)))
         (card (apply #'jetpacs-card card-args)))
    (if (or key padding)
        (apply #'jetpacs-with-attrs card (delq nil (list (when key :key) key (when padding :padding) padding)))
      card)))


(cl-defun jetpacs-collapsible (id header &rest args)
  "A collapsible section with required ID and HEADER node, plus children (§17.3).
Trailing options: :collapsed (t or :json-false), :on-long-tap, :swipe-start,
:swipe-end."
  (jetpacs-check-identifier id ":id")
  (unless (jetpacs-node-p header)
    (error "jetpacs-collapsible: HEADER must be a node, got %S" header))
  (let* ((split (jetpacs--children-and-opts args "collapsible"))
         (opts (cdr split))
         (collapsed (plist-get opts :collapsed))
         (on-long-tap (plist-get opts :on-long-tap))
         (swipe-start (plist-get opts :swipe-start))
         (swipe-end (plist-get opts :swipe-end)))
    (when collapsed (jetpacs-check-bool collapsed ":collapsed"))
    (when on-long-tap (jetpacs-check-descriptor on-long-tap ":on-long-tap"))
    (when swipe-start (jetpacs--check-swipe swipe-start ":swipe-start"))
    (when swipe-end (jetpacs--check-swipe swipe-end ":swipe-end"))
    (jetpacs-make-node "collapsible"
                   :id id :header header
                   :children (jetpacs--as-children (car split))
                   :collapsed collapsed
                   :on_long_tap on-long-tap
                   :swipe_start swipe-start
                   :swipe_end swipe-end)))

(cl-defun jetpacs-reorderable-list (items &key on-reorder)
  "A reorderable list of ITEMS (SPEC §17.3).
Every item MUST carry a unique `key' or `id'; ON-REORDER is an
ActionDescriptor.  ITEMS is a list of node plists."
  (let (seen)
    (dolist (it items)
      (let ((k (or (plist-get it :key) (plist-get it :id))))
        (unless k
          (error "jetpacs-reorderable-list: every item needs a :key or :id (SPEC 17.3)"))
        (when (member k seen)
          (error "jetpacs-reorderable-list: duplicate item key/id %S (SPEC 17.3)" k))
        (push k seen))))
  (when on-reorder (jetpacs-check-descriptor on-reorder ":on-reorder"))
  (jetpacs-make-node "reorderable_list"
                 :items (vconcat items)
                 :on_reorder on-reorder))

(defconst jetpacs--tab-icon-positions '("above" "leading"))

(cl-defun jetpacs-tab-item (&optional label &key icon icon-position badge
                                      tooltip content selected-content)
  "A TabItem for `jetpacs-tabs' (SPEC §17.3).

LABEL may be omitted WHEN ICON is present, which is how M3 draws its
icon-only 48dp tab.  Passing the empty string is NOT the same thing: an
empty label still fills the text slot and forces the 72dp two-line tab
with a blank line in it.

ICON-POSITION is above (default) or leading — the latter is M3's
LeadingIconTab, a single row of icon then label.  CONTENT, a node,
replaces the drawn face entirely (LABEL stays required as the
accessibility name), and SELECTED-CONTENT is the face while this tab
is selected — the device swaps the two on its own live selection.
BADGE is a string or
number drawn over the tab, empty meaning the bare attention dot.
TOOLTIP is the plain tooltip M3 wants over an icon-only tab, anchored
above; a screen reader hears the icon's fallback name either way, so
the tooltip is the SIGHTED user's label, not a replacement for one."
  (when label (jetpacs-require-string label ":label"))
  (when icon (jetpacs-check-identifier icon ":icon"))
  (unless (or label icon)
    (error "jetpacs-tab-item: a tab needs a :label, an :icon, or both (SPEC 17.3)"))
  (when icon-position
    (setq icon-position (jetpacs-check-enum icon-position
                                             jetpacs--tab-icon-positions
                                             ":icon-position"))
    (unless icon
      (error "jetpacs-tab-item: :icon-position needs an :icon (SPEC 17.3)")))
  (when badge (jetpacs--check-badge badge))
  (when tooltip (jetpacs-require-string tooltip ":tooltip"))
  (when selected-content
    (unless content
      (error "jetpacs-tab-item: :selected-content needs :content (SPEC 17.3)")))
  (when content
    (unless label
      (error "jetpacs-tab-item: :content needs a :label as the accessibility name (SPEC 17.3)")))
  (dolist (pair (list (cons ":content" content)
                      (cons ":selected-content" selected-content)))
    (when (and (cdr pair) (not (jetpacs-root-node-p (cdr pair))))
      (error "jetpacs-tab-item: %s must be a node (SPEC 17.3)" (car pair))))
  (jetpacs-make-node nil :label label :icon icon
                 :icon_position icon-position :badge badge
                 :tooltip tooltip :content content
                 :selected_content selected-content))

(defconst jetpacs--tab-styles '("primary" "secondary"))

(cl-defun jetpacs-tabs (items children &key initial scrollable pager-only
                              on-change id style indicator)
  "A tab strip: parallel ITEMS (TabItems) and CHILDREN (Nodes) (SPEC §17.3).
The two lists MUST have equal non-zero length.  INITIAL is a 0-based index
below the count; SCROLLABLE/PAGER-ONLY are booleans (t or :json-false);
ON-CHANGE an ActionDescriptor; ID a §4.4 identifier.

STYLE is primary or secondary (default): M3's PrimaryTabRow draws the
content-width rounded indicator, SecondaryTabRow the full-width one the
Companion has always drawn.

INDICATOR restyles the secondary row's indicator: a plist (:kind
\"underline\"|\"outline\" :color COLOR :inset DP).  outline is the
bounded FancyIndicator picture -- a 2dp border in a 5dp-rounded
rectangle inset from the selected tab's bounds, still animated by the
standard offset."
  (let ((ni (length items)) (nc (length children)))
    (when (or (zerop ni) (/= ni nc))
      (error "jetpacs-tabs: items and children must be equal non-zero length (SPEC 17.3): %d vs %d"
             ni nc))
    (when initial (jetpacs-check-integer initial ":initial" 0 (1- ni)))
    (when scrollable (jetpacs-check-bool scrollable ":scrollable"))
    (when pager-only (jetpacs-check-bool pager-only ":pager-only"))
    (when id (jetpacs-check-identifier id ":id"))
    (when on-change (jetpacs-check-descriptor on-change ":on-change"))
    (when style (setq style (jetpacs-check-enum style jetpacs--tab-styles ":style")))
    (when indicator
      (let ((kind (plist-get indicator :kind))
            (color (plist-get indicator :color))
            (inset (plist-get indicator :inset)))
        (setq kind (jetpacs-check-enum kind '("underline" "outline")
                                        ":indicator :kind"))
        (when color (jetpacs--check-color color))
        (when inset (jetpacs--check-number inset ":indicator :inset" 0 nil))
        (setq indicator (jetpacs-make-node nil :kind kind :color color
                                       :inset inset))))
    (jetpacs-make-node "tabs"
                   :items (vconcat items)
                   :children (vconcat children)
                   :initial initial
                   :scrollable scrollable
                   :pager_only pager-only
                   :on_change on-change
                   :style style
                   :indicator indicator
                   :id id)))

(cl-defun jetpacs-tab-selector (items selected on-change &key scrollable id
                                      style indicator)
  "A controlled tab strip selecting externally authored content.
ITEMS are `jetpacs-tab-item' objects and must be non-empty.  SELECTED is
their authored zero-based selected index.  ON-CHANGE receives the activated
index as `args.value'; this node owns no page children and retains no hidden
content.  SCROLLABLE, ID, STYLE, and INDICATOR match `jetpacs-tabs'."
  (let ((count (length items)))
    (when (zerop count)
      (error "jetpacs-tab-selector: items must be non-empty (SPEC 17.3)"))
    (jetpacs-check-integer selected ":selected" 0 (1- count))
    (jetpacs-check-descriptor on-change ":on-change")
    (when scrollable (jetpacs-check-bool scrollable ":scrollable"))
    (when id (jetpacs-check-identifier id ":id"))
    (when style
      (setq style (jetpacs-check-enum style jetpacs--tab-styles ":style")))
    (when indicator
      (let ((kind (plist-get indicator :kind))
            (color (plist-get indicator :color))
            (inset (plist-get indicator :inset)))
        (setq kind (jetpacs-check-enum kind '("underline" "outline")
                                        ":indicator :kind"))
        (when color (jetpacs--check-color color))
        (when inset (jetpacs--check-number inset ":indicator :inset" 0 nil))
        (setq indicator (jetpacs-make-node nil :kind kind :color color
                                            :inset inset))))
    (jetpacs-make-node "tab_selector"
                       :items (vconcat items)
                       :selected selected
                       :on_change on-change
                       :scrollable scrollable
                       :id id
                       :style style
                       :indicator indicator)))

(cl-defun jetpacs-table-cell (spans &key on-tap on-long-tap)
  "A table cell {spans, on_tap?, on_long_tap?} (SPEC §17.3).
SPANS is a list from `jetpacs-span'."
  (when on-tap (jetpacs-check-descriptor on-tap ":on-tap"))
  (when on-long-tap (jetpacs-check-descriptor on-long-tap ":on-long-tap"))
  (jetpacs-make-node nil :spans (vconcat spans) :on_tap on-tap :on_long_tap on-long-tap))

(defun jetpacs-table-row (kind &rest cells)
  "A table row of KIND `data' or `header' with CELLS (SPEC §17.3).
CELLS are from `jetpacs-table-cell'.  For a rule row use `jetpacs-table-rule'."
  (jetpacs-make-node nil
                 :kind (jetpacs-check-enum kind '("data" "header") ":kind")
                 :cells (jetpacs--as-children cells)))

(defun jetpacs-table-rule ()
  "A table `rule' row, a horizontal separator with no cells (SPEC §17.3)."
  (jetpacs-make-node nil :kind "rule"))

(cl-defun jetpacs-table (rows &key aligns on-add-row on-add-col)
  "A table of ROWS (from `jetpacs-table-row'/`jetpacs-table-rule') (SPEC §17.3).
ALIGNS is a list of start/center/end (one per column); :on-add-row and
:on-add-col are ActionDescriptors."
  (when on-add-row (jetpacs-check-descriptor on-add-row ":on-add-row"))
  (when on-add-col (jetpacs-check-descriptor on-add-col ":on-add-col"))
  (jetpacs-make-node "table"
                 :rows (vconcat rows)
                 :aligns (and aligns
                              (vconcat (mapcar (lambda (a)
                                                 (jetpacs-check-enum a jetpacs--table-aligns ":aligns"))
                                               aligns)))
                 :on_add_row on-add-row
                 :on_add_col on-add-col))

;;;; Input nodes (§17.4)
;;
;; Every input has `enabled' (boolean, default true); pass `t' or
;; `:json-false' to emit it explicitly.  `on_*' fields are validated as
;; ActionDescriptors.  (The `editor' node lands with its toolbar in JW-4.)

(defconst jetpacs--button-variants
  '("filled" "tonal" "elevated" "outlined" "text"))
(defconst jetpacs--button-sizes
  '("xsmall" "small" "medium" "large" "xlarge")
  "The M3 button container scale.  A step is a COORDINATED token set —
container height, content padding, icon size, icon spacing and label
typography — never a height alone, so omitting it means the Companion's
unscaled default rather than any partial application.")
(defconst jetpacs--button-shapes '("round" "square"))
(defconst jetpacs--icon-button-variants '("filled" "tonal" "outlined"))
(defconst jetpacs--icon-button-sizes '("xsmall" "small" "medium" "large"))
(defconst jetpacs--icon-button-shapes '("round" "square"))
(defconst jetpacs--icon-button-width-modes '("narrow" "uniform" "wide")
  "How wide the container runs at a given size step: M3's
IconButtonWidthOption.  `uniform' is the default square-ish container;
`narrow' and `wide' change only the horizontal padding.")
(defconst jetpacs--chip-variants '("flat" "elevated" "input"))
(defconst jetpacs--keyboards '("text" "number" "decimal" "email" "phone" "uri"))

(defconst jetpacs--button-shape-roles
  '("leading" "middle" "trailing" "top" "bottom"))

(cl-defun jetpacs-button (label on-tap &key icon variant size shape
                                animate-shape checked on-change expanded
                                checked-shape shape-role checked-icon
                                color enabled)
  "A button labeled LABEL dispatching ON-TAP (SPEC §17.4).
ICON a §4.4 identifier; VARIANT filled(default)/tonal/elevated/outlined/text;
SIZE one of `jetpacs--button-sizes' (omit for the unscaled default);
SHAPE round(default)/square; ANIMATE-SHAPE a boolean asking for the M3
press-state shape morph; ENABLED a boolean (t or :json-false; default true).

EXPANDED is the Extended-FAB collapse: t (or absent) draws icon+label,
:json-false the icon-only form, and \"auto\" derives it from the
scaffold body's own scroll — expanded while the body rests at its
start, collapsing as it scrolls, with no per-scroll wire traffic.

CHECKED makes this a TOGGLE button — the Companion holds the flipped
value on the device, keyed on the node's `:id', and ON-CHANGE receives
it.  A button carrying CHECKED is stateful and so REQUIRES an `:id'
unique across the document (§16.1); a plain button carries neither.

Two more members exist only on a toggle.  CHECKED-ICON is the glyph
drawn while the LIVE checked value is true (append _filled to any icon
name for its Filled vector — the Outlined-at-rest/Filled-while-checked
swap).  SHAPE-ROLE names this toggle's position in a CONNECTED group —
leading/middle/trailing across, top/bottom down — selecting the M3
connected shape set with its caps and its press and checked morphs;
the group itself is a row or column of such toggles (:spacing 2 across,
:overlap 6 down), with the selection model in your own state.

COLOR is a §16.6 color recoloring a TEXT button\\='s content (needs
:variant \"text\"); the filled variants keep their role containers."
  (jetpacs-require-string label ":label")
  (jetpacs-check-descriptor on-tap ":on-tap")
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when variant (setq variant (jetpacs-check-enum variant jetpacs--button-variants ":variant")))
  (when size (setq size (jetpacs-check-enum size jetpacs--button-sizes ":size")))
  (when shape (setq shape (jetpacs-check-enum shape jetpacs--button-shapes ":shape")))
  (when animate-shape (jetpacs-check-bool animate-shape ":animate_shape"))
  (when checked (jetpacs-check-bool checked ":checked"))
  (when on-change (jetpacs-check-descriptor on-change ":on-change"))
  (when expanded
    ;; §17.4: t/absent is icon+label; :json-false the icon-only FAB;
    ;; "auto" derives from the scaffold body's own scroll — expanded
    ;; while it rests at its start, entirely device-local.
    (unless (or (memq expanded '(t :json-false)) (equal expanded "auto"))
      (error "jetpacs-button: :expanded must be t, :json-false, or \"auto\" (SPEC 17.4), got %S"
             expanded)))
  (when checked-shape
    ;; On a toggle, :shape is the RESTING shape and :checked-shape the
    ;; one it morphs to while checked.
    (unless checked
      (error "jetpacs-button: :checked-shape needs :checked (SPEC 17.4)"))
    (setq checked-shape (jetpacs-check-enum checked-shape
                                             jetpacs--button-shapes
                                             ":checked-shape")))
  (when shape-role
    (unless checked
      (error "jetpacs-button: :shape-role needs :checked (SPEC 17.4)"))
    (setq shape-role (jetpacs-check-enum shape-role
                                          jetpacs--button-shape-roles
                                          ":shape-role")))
  (when checked-icon
    (unless checked
      (error "jetpacs-button: :checked-icon needs :checked (SPEC 17.4)"))
    (jetpacs-check-identifier checked-icon ":checked-icon"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (when color
    ;; §17.4: color recolors a TEXT button's content (the custom-snackbar
    ;; action's error-vs-normal colors); the filled variants keep their
    ;; role-derived containers.
    (unless (equal variant "text")
      (error "jetpacs-button: :color needs :variant \"text\" (SPEC 17.4)"))
    (jetpacs--check-color color))
  (jetpacs-make-node "button" :label label :on_tap on-tap
                 :icon icon :variant variant :size size :shape shape
                 :animate_shape animate-shape
                 :checked checked :on_change on-change
                 :expanded expanded :checked_shape checked-shape
                 :shape_role shape-role :checked_icon checked-icon
                 :color color
                 :enabled enabled))

(cl-defun jetpacs-icon-button (icon on-tap &key content-description badge
                                    variant size shape width-mode
                                    checked checked-icon on-change
                                    color enabled)
  "An icon button showing ICON dispatching ON-TAP (SPEC §17.4).
ICON is a §4.4 identifier (§17.1); BADGE a string or number; VARIANT
filled/tonal/outlined (omit for the plain, container-less icon button).
COLOR is a §16.6 color tinting the glyph — the node draws its own Icon,
so no universal attribute could reach it.

CHECKED makes this a toggle (device-held, keyed on `:id', which such a
node then REQUIRES); CHECKED-ICON is the identifier drawn while checked,
and ON-CHANGE receives the flipped boolean."
  (jetpacs-check-identifier icon ":icon")
  (jetpacs-check-descriptor on-tap ":on-tap")
  (when content-description (jetpacs-require-string content-description ":content_description"))
  (when badge (jetpacs--check-badge badge))
  (when variant (setq variant (jetpacs-check-enum variant jetpacs--icon-button-variants ":variant")))
  (when size (setq size (jetpacs-check-enum size jetpacs--icon-button-sizes ":size")))
  (when shape (setq shape (jetpacs-check-enum shape jetpacs--icon-button-shapes ":shape")))
  (when width-mode
    (setq width-mode (jetpacs-check-enum width-mode
                                          jetpacs--icon-button-width-modes
                                          ":width-mode")))
  (when checked (jetpacs-check-bool checked ":checked"))
  (when checked-icon (jetpacs-check-identifier checked-icon ":checked_icon"))
  (when on-change (jetpacs-check-descriptor on-change ":on-change"))
  (when color (jetpacs--check-color color))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node "icon_button" :icon icon :on_tap on-tap
                 :content_description content-description :badge badge
                 :variant variant :size size :shape shape
                 :width_mode width-mode
                 :checked checked :checked_icon checked-icon
                 :on_change on-change :color color :enabled enabled))

(defconst jetpacs--search-bar-variants '("full_screen" "docked"))

(cl-defun jetpacs-search-bar (id &rest args)
  "A search bar identified by ID, with its results as children (§17.4).

The bar holds its QUERY on the device, keyed on ID, exactly as
`text_input' does — so ID is required and must be unique across the
document.  CHILDREN are what the bar reveals when it EXPANDS: the
suggestion list M3 shows over the screen, which is why they are the
node\='s children rather than a sibling the author places by hand.

Trailing options: :value (the seeded query), :hint (the placeholder),
:variant (full_screen, the default, or docked — the difference is where
the expanded results go, not what they are), :on-search (dispatched on
submit with the query injected), :on-change (per keystroke),
:leading-icon and :trailing-icon, :enabled."
  (jetpacs-check-identifier id ":id")
  (let* ((split (jetpacs--children-and-opts args "search_bar"))
         (opts (cdr split))
         (value (plist-get opts :value))
         (hint (plist-get opts :hint))
         (variant (plist-get opts :variant))
         (on-search (plist-get opts :on-search))
         (on-change (plist-get opts :on-change))
         (leading-icon (plist-get opts :leading-icon))
         (trailing-icon (plist-get opts :trailing-icon))
         (enabled (plist-get opts :enabled)))
    (when value (jetpacs-require-string value ":value"))
    (when hint (jetpacs-require-string hint ":hint"))
    (when variant
      (setq variant (jetpacs-check-enum variant jetpacs--search-bar-variants
                                         ":variant")))
    (when on-search (jetpacs-check-descriptor on-search ":on-search"))
    (when on-change (jetpacs-check-descriptor on-change ":on-change"))
    (when leading-icon (jetpacs-check-identifier leading-icon ":leading-icon"))
    (when trailing-icon (jetpacs-check-identifier trailing-icon ":trailing-icon"))
    (when enabled (jetpacs-check-bool enabled ":enabled"))
    (jetpacs-make-node "search_bar" :id id
                   :children (jetpacs--as-children (car split))
                   :value value :hint hint :variant variant
                   :on_search on-search :on_change on-change
                   :leading_icon leading-icon :trailing_icon trailing-icon
                   :enabled enabled)))

(cl-defun jetpacs-dropdown (id options &key value label hint editable
                               on-change report-caret enabled)
  "An exposed dropdown identified by ID over OPTIONS (SPEC §17.4).
M3's ExposedDropdownMenuBox: the popup anchored to a FIELD, which
`jetpacs-menu' (popup off its own icon) and `jetpacs-text-input' (no
menu anchor) cannot compose.  OPTIONS are from `jetpacs-enum-option'.

Plain (no EDITABLE): the field is read-only, shows the picked option's
label, and VALUE is an option value — enum_list's schema exactly.
EDITABLE: the field is a real text field whose TEXT is the value,
published per keystroke, and the popup filters the options to those
whose label contains it — locally, no round trip.  LABEL and HINT are
the field's own slots; ON-CHANGE dispatches on an option pick.

REPORT-CARET (editable only) is the SPEC 14.6.1 completion contract:
every state report carries the caret index and caret-only moves report
too; the local containment filter stands down (author OPTIONS from the
reported token instead); and an option pick dispatches ON-CHANGE
WITHOUT touching the field — splice the completed token yourself and
re-author VALUE."
  (jetpacs-check-identifier id ":id")
  (when value
    (unless (or (stringp value) (numberp value) (memq value '(t :json-false)))
      (error "jetpacs-dropdown: :value must be a string, number, or boolean, got %S" value))
    (unless (or (eq editable t)
                (cl-member value
                           (mapcar (lambda (o) (plist-get o :value)) options)
                           :test #'jetpacs--json-equal))
      (error "jetpacs-dropdown: value %S is not among options (SPEC 17.4)" value)))
  (when label (jetpacs-require-string label ":label"))
  (when hint (jetpacs-require-string hint ":hint"))
  (when editable (jetpacs-check-bool editable ":editable"))
  (when on-change (jetpacs-check-descriptor on-change ":on-change"))
  (when report-caret
    (unless editable
      (error "jetpacs-dropdown: :report-caret needs :editable (SPEC 14.6.1)"))
    (jetpacs-check-bool report-caret ":report-caret"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node "dropdown"
                 :id id :options (vconcat options) :value value
                 :label label :hint hint :editable editable
                 :on_change on-change :report_caret report-caret
                 :enabled enabled))

(cl-defun jetpacs-segmented-button (id options &key value multi-select
                                       on-change enabled)
  "A connected segmented track identified by ID over OPTIONS (SPEC §17.4).
M3's Single/MultiChoiceSegmentedButtonRow: per-segment
itemShape(index, count), the fused seam, and the checked crossfade are
the renderer's own, which is why this is a node and not a styling of
`jetpacs-enum-list'.  The value schema mirrors enum_list exactly: VALUE
is one option value, or (with MULTI-SELECT) a list/vector of distinct
option values.  An option's :icon draws before its label."
  (jetpacs-check-identifier id ":id")
  (when multi-select (jetpacs-check-bool multi-select ":multi-select"))
  (when on-change (jetpacs-check-descriptor on-change ":on-change"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (when (and (eq multi-select t) value)
    (cond ((listp value) (setq value (vconcat value)))
          ((vectorp value))
          (t (error "jetpacs-segmented-button: multi_select :value must be a list or vector, got %S" value)))
    (let ((elts (append value nil)))
      (unless (= (length elts)
                 (length (cl-remove-duplicates elts :test #'jetpacs--json-equal)))
        (error "jetpacs-segmented-button: multi_select :value must have distinct values (SPEC 17.4)"))))
  (let ((option-vals (mapcar (lambda (o) (plist-get o :value)) options)))
    (unless (= (length option-vals)
               (length (cl-remove-duplicates option-vals :test #'jetpacs--json-equal)))
      (error "jetpacs-segmented-button: option values must be distinct under SPEC 4.3 (17.4)"))
    (when value
      (dolist (s (if (vectorp value) (append value nil) (list value)))
        (unless (cl-member s option-vals :test #'jetpacs--json-equal)
          (error "jetpacs-segmented-button: value %S is not among options (SPEC 17.4)" s)))))
  (jetpacs-make-node "segmented_button"
                 :id id :options (vconcat options) :value value
                 :multi_select multi-select
                 :on_change on-change :enabled enabled))

(cl-defun jetpacs-button-group-item (label on-tap &key icon enabled)
  "One item of a `jetpacs-button-group' (SPEC §17.3).
LABEL is required — it is the button's text inline and its menu row when
it overflows; ICON is optional, unlike an app-bar item's."
  (jetpacs-require-string label ":label")
  (jetpacs-check-descriptor on-tap ":on-tap")
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node nil :label label :on_tap on-tap :icon icon
                 :enabled enabled))

(cl-defun jetpacs-button-group (items &key overflow-icon)
  "M3's ButtonGroup over ITEMS from `jetpacs-button-group-item' (SPEC §17.3).
The press animation couples neighbours, and what does not fit moves
into an overflow menu at MEASURE time — the same never-ask-Emacs width
rule as a width-aware action strip.  OVERFLOW-ICON renames the indicator."
  (unless items
    (error "jetpacs-button-group: items must be non-empty (SPEC 17.3)"))
  (when overflow-icon (jetpacs-check-identifier overflow-icon ":overflow-icon"))
  (jetpacs-make-node "button_group"
                 :items (vconcat items)
                 :overflow_icon overflow-icon))

(cl-defun jetpacs-lazy-grid (&rest args)
  "A LazyVerticalGrid over its CHILDREN, order preserved (SPEC §17.3).
Trailing options: :min-item-width (GridCells.Adaptive — outranks
:columns), :columns (GridCells.Fixed, default 2), :reverse (t or
:json-false — reverseLayout, the grid growing from the bottom),
:spacing and :content-padding.  Like `jetpacs-lazy-column' it needs a
bounded height: the scaffold body, or an explicit universal :height
inside a scrolling column."
  (let* ((split (jetpacs--children-and-opts args "lazy_grid"))
         (opts (cdr split))
         (columns (plist-get opts :columns))
         (min-item-width (plist-get opts :min-item-width))
         (reverse (plist-get opts :reverse))
         (spacing (plist-get opts :spacing))
         (content-padding (plist-get opts :content-padding)))
    (when columns (jetpacs-check-integer columns ":columns" 1 nil))
    (when min-item-width
      (jetpacs--check-number min-item-width ":min-item-width" 1 nil))
    (when (and columns min-item-width)
      (error "jetpacs-lazy-grid: :columns and :min-item-width are mutually exclusive (SPEC 17.3)"))
    (when reverse (jetpacs-check-bool reverse ":reverse"))
    (when spacing (jetpacs--check-number spacing ":spacing" 0 nil))
    (when content-padding
      (jetpacs--check-number content-padding ":content-padding" 0 nil))
    (jetpacs-make-node "lazy_grid"
                   :children (jetpacs--as-children (car split))
                   :columns columns
                   :min_item_width min-item-width
                   :reverse reverse
                   :spacing spacing
                   :content_padding content-padding)))

(defconst jetpacs--carousel-strategies
  '("multi_browse" "uncontained" "centered_hero"))

(cl-defun jetpacs-carousel (&rest args)
  "An M3 keyline carousel over its item CHILDREN (SPEC §17.3).
The Companion runs all the keyline math and the per-frame item mask;
Emacs supplies content only and never learns the width — the same
device-owns-presentation split as tabs and collapsible.

Trailing options: :strategy (multi_browse, the default; uncontained;
centered_hero), :item-width (multi_browse's preferredItemWidth or
uncontained's itemWidth — centered_hero sizes itself), :item-spacing,
:content-padding (inside the scroll viewport), and :item-corner (the
maskClip radius, applied to the item's LIVE mask rect so the clip
breathes with the keylines)."
  (let* ((split (jetpacs--children-and-opts args "carousel"))
         (opts (cdr split))
         (strategy (plist-get opts :strategy))
         (item-width (plist-get opts :item-width))
         (item-spacing (plist-get opts :item-spacing))
         (content-padding (plist-get opts :content-padding))
         (item-corner (plist-get opts :item-corner)))
    (when strategy
      (setq strategy (jetpacs-check-enum strategy
                                          jetpacs--carousel-strategies
                                          ":strategy")))
    (when item-width (jetpacs--check-number item-width ":item-width" 0 nil))
    (when item-spacing (jetpacs--check-number item-spacing ":item-spacing" 0 nil))
    (when content-padding
      (jetpacs--check-number content-padding ":content-padding" 0 nil))
    (when item-corner (jetpacs--check-number item-corner ":item-corner" 0 nil))
    (jetpacs-make-node "carousel"
                   :children (jetpacs--as-children (car split))
                   :strategy strategy
                   :item_width item-width
                   :item_spacing item-spacing
                   :content_padding content-padding
                   :item_corner item-corner)))

(defconst jetpacs--rail-variants '("standard" "wide" "modal"))
(defconst jetpacs--rail-arrangements '("top" "center" "bottom"))

(cl-defun jetpacs-rail-item (label icon on-tap &key selected badge enabled)
  "One destination of a `jetpacs-navigation-rail' (SPEC §17.4).
LABEL and ICON are required — a rail destination without both is not
navigable — and SELECTED marks the current one.  BADGE is a string or
number over the icon, empty meaning the bare attention dot."
  (jetpacs-require-string label ":label")
  (jetpacs-check-identifier icon ":icon")
  (jetpacs-check-descriptor on-tap ":on-tap")
  (when selected (jetpacs-check-bool selected ":selected"))
  (when badge (jetpacs--check-badge badge))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node nil :label label :icon icon :on_tap on-tap
                 :selected selected :badge badge :enabled enabled))

(cl-defun jetpacs-navigation-rail (items &key variant expanded arrangement
                                         header hide-on-collapse
                                         on-expand-change)
  "A vertical navigation rail of ITEMS (SPEC §17.4).

ITEMS come from `jetpacs-rail-item'.  VARIANT is standard (default),
wide — M3's WideNavigationRail, the only one that can EXPAND to show
its labels beside the icons — or modal: collapsed a narrow icon rail,
expanding in a MODAL overlay, with HIDE-ON-COLLAPSE keeping it
entirely offscreen until opened (the dismissible form).

EXPANDED is SYNCED authored state: a re-push whose value changed
animates the open rail, and a settle the author did not write (a modal
scrim dismissal) reports back through ON-EXPAND-CHANGE with the
flipped boolean — so a re-push cannot slam the rail back open.
ARRANGEMENT (top by default, center, bottom) is where the destinations
sit in the rail's height, and HEADER is a node above them, canonically
the menu button that toggles a wide rail."
  (unless items (error "jetpacs-navigation-rail: ITEMS must be non-empty (SPEC 17.4)"))
  (when variant
    (setq variant (jetpacs-check-enum variant jetpacs--rail-variants ":variant")))
  (when expanded
    (jetpacs-check-bool expanded ":expanded")
    (unless (member variant '("wide" "modal"))
      (error "jetpacs-navigation-rail: :expanded needs :variant \"wide\" or \"modal\" (SPEC 17.4)")))
  (when hide-on-collapse
    (jetpacs-check-bool hide-on-collapse ":hide-on-collapse")
    (unless (equal variant "modal")
      (error "jetpacs-navigation-rail: :hide-on-collapse needs :variant \"modal\" (SPEC 17.4)")))
  (when on-expand-change
    (jetpacs-check-descriptor on-expand-change ":on-expand-change"))
  (when arrangement
    (setq arrangement (jetpacs-check-enum arrangement jetpacs--rail-arrangements
                                           ":arrangement")))
  (when (and header (not (jetpacs-root-node-p header)))
    (error "jetpacs-navigation-rail: :header must be a node, got %S" header))
  (jetpacs-make-node "navigation_rail" :items (vconcat items)
                 :variant variant :expanded expanded
                 :hide_on_collapse hide-on-collapse
                 :on_expand_change on-expand-change
                 :arrangement arrangement :header header))

(cl-defun jetpacs-chip (label &key on-tap selected icon trailing-icon
                              variant avatar content-spacing enabled)
  "A chip labeled LABEL (SPEC §17.4).
ON-TAP an ActionDescriptor; SELECTED/ENABLED booleans; ICON and
TRAILING-ICON identifiers occupying the leading and trailing slots;
VARIANT flat(default)/elevated/input.

AVATAR is InputChip's 24dp circular slot — distinct from the 18dp
leading ICON — and needs `:variant \"input\"'.  CONTENT-SPACING is the
gap between a FilterChip's own slots, the interior arrangement no
modifier-level attribute could reach."
  (jetpacs-require-string label ":label")
  (when on-tap (jetpacs-check-descriptor on-tap ":on-tap"))
  (when selected (jetpacs-check-bool selected ":selected"))
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when trailing-icon (jetpacs-check-identifier trailing-icon ":trailing_icon"))
  (when variant (setq variant (jetpacs-check-enum variant jetpacs--chip-variants ":variant")))
  (when avatar
    (jetpacs-check-identifier avatar ":avatar")
    (unless (equal variant "input")
      (error "jetpacs-chip: :avatar needs :variant \"input\" (SPEC 17.4)")))
  (when content-spacing
    (jetpacs--check-number content-spacing ":content-spacing" 0 nil))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node "chip" :label label :on_tap on-tap
                 :selected selected :icon icon :trailing_icon trailing-icon
                 :variant variant :avatar avatar
                 :content_spacing content-spacing :enabled enabled))

(defconst jetpacs--tooltip-positions
  '("above" "below" "left" "right" "start" "end")
  "SPEC §17.2 `tooltip.position'.  `left'/`right' are ABSOLUTE sides, which
is why they are distinct from the direction-relative `start'/`end' the
alignment enums use.")

(cl-defun jetpacs-tooltip (text &rest args)
  "A tooltip carrying TEXT over its ANCHOR children (SPEC §17.2).
CHILDREN are the anchor the tooltip describes, wrapped exactly as `badge'
wraps its own; the anchor keeps its own `on_tap'.

Trailing options: :position (one of `jetpacs--tooltip-positions', above
by default), :caret (a boolean asking for the pointer aimed back at the
anchor), :caret-width and :caret-height (both-or-neither dp resizing
that pointer, valid only with :caret), :rich (M3's RichTooltip rather
than the plain one), :title and :action-label/:on-action (rich only),
and :shown, which asks the Companion to display the tooltip without the
long press."
  (jetpacs-require-string text ":text")
  (let* ((split (jetpacs--children-and-opts args "tooltip"))
         (opts (cdr split))
         (position (plist-get opts :position))
         (caret (plist-get opts :caret))
         (caret-width (plist-get opts :caret-width))
         (caret-height (plist-get opts :caret-height))
         (rich (plist-get opts :rich))
         (title (plist-get opts :title))
         (action-label (plist-get opts :action-label))
         (on-action (plist-get opts :on-action))
         (shown (plist-get opts :shown)))
    (when position
      (setq position (jetpacs-check-enum position jetpacs--tooltip-positions
                                         ":position")))
    (when caret (jetpacs-check-bool caret ":caret"))
    (when (or caret-width caret-height)
      (unless (and caret-width caret-height)
        (error "jetpacs-tooltip: :caret-width and :caret-height come together (SPEC 17.2)"))
      (unless (eq caret t)
        (error "jetpacs-tooltip: caret sizes need :caret t (SPEC 17.2)"))
      (jetpacs--check-number caret-width ":caret-width" 0 nil)
      (jetpacs--check-number caret-height ":caret-height" 0 nil))
    (when rich (jetpacs-check-bool rich ":rich"))
    (when title (jetpacs-require-string title ":title"))
    (when action-label (jetpacs-require-string action-label ":action-label"))
    (when on-action (jetpacs-check-descriptor on-action ":on-action"))
    (when shown (jetpacs-check-bool shown ":shown"))
    (when (and action-label (not on-action))
      (error "jetpacs-tooltip: :action-label needs :on-action (SPEC 17.2)"))
    (jetpacs-make-node "tooltip"
                   :children (jetpacs--as-children (car split))
                   :text text :position position :caret caret
                   :caret_width caret-width :caret_height caret-height
                   :rich rich
                   :title title :action_label action-label
                   :on_action on-action :shown shown)))

(cl-defun jetpacs-menu-item (label on-tap &key icon enabled supporting-text
                                   trailing-icon trailing-text
                                   checked checked-icon unchecked-icon items)
  "A MenuItem for `jetpacs-menu' (SPEC §17.4).
:items, a list of `jetpacs-menu-item's, makes it a SUBMENU row (amendment
#203): ON-TAP is then nil, the row opens those items, and it takes no
:checked or trailing member; submenus nest one level.  Without the
Companion's `menu.submenu' feature, pass an ON-TAP and no :items.
Besides LABEL, ON-TAP, :icon and :enabled: :supporting-text is a second
line under the label; :trailing-icon and :trailing-text sit at the row
end and are mutually exclusive, because the item has ONE trailing slot —
:trailing-text is for a short hint such as a keyboard shortcut.
:checked (t or :json-false) makes the item CHECKABLE — checked is
authored presentation state like a chip\='s :selected, so ON-TAP should
flip your own state and rebuild; while checked, :checked-icon (default
check) replaces the leading icon, and a tap keeps the popup open the way
M3 checkable menus do.  :unchecked-icon is the glyph shown while unchecked
\(amendment #204), such as radio_button_unchecked beside its checked twin."
  (jetpacs-require-string label ":label")
  (if items
      (progn
        (unless (and (proper-list-p items) items)
          (error "jetpacs-menu-item: :items must be a non-empty list of menu items"))
        (dolist (sub items)
          (when (plist-member sub :items)
            (error "jetpacs-menu-item: submenus nest one level (SPEC 17.4)")))
        (when (or on-tap checked checked-icon unchecked-icon trailing-icon trailing-text)
          (error "jetpacs-menu-item: a submenu row takes no on-tap, :checked or trailing member"))
        (setq items (vconcat items)))
    (jetpacs-check-descriptor on-tap ":on-tap"))
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (when supporting-text (jetpacs-require-string supporting-text ":supporting-text"))
  (when trailing-icon (jetpacs-check-identifier trailing-icon ":trailing-icon"))
  (when trailing-text (jetpacs-require-string trailing-text ":trailing-text"))
  ;; SPEC 17.4: one trailing slot, so the pair cannot both be drawn.
  (when (and trailing-icon trailing-text)
    (error "jetpacs-menu-item: :trailing-icon and :trailing-text are mutually exclusive"))
  (when checked (jetpacs-check-bool checked ":checked"))
  (when checked-icon (jetpacs-check-identifier checked-icon ":checked-icon"))
  (when unchecked-icon
    (jetpacs-check-identifier unchecked-icon ":unchecked-icon")
    (unless checked
      (error "jetpacs-menu-item: :unchecked-icon needs :checked (SPEC 17.4)")))
  (jetpacs-make-node nil :label label :on_tap on-tap :icon icon :enabled enabled
                 :supporting_text supporting-text :trailing_icon trailing-icon
                 :trailing_text trailing-text
                 :checked checked :checked_icon checked-icon
                 :unchecked_icon unchecked-icon :items items))

(cl-defun jetpacs-menu-group (label items)
  "A menu group {label, items} for `jetpacs-menu' :groups (SPEC §17.4).
LABEL heads the group over a divider; ITEMS are `jetpacs-menu-item's."
  (when label (jetpacs-require-string label ":label"))
  (unless (consp items)
    (error "jetpacs-menu-group: items must be a non-empty list"))
  (jetpacs-make-node nil :label label :items (vconcat items)))

(defconst jetpacs--menu-initial-scrolls '("start" "end"))

(cl-defun jetpacs-menu (items &key icon initial-scroll enabled groups footer)
  "A menu of ITEMS (from `jetpacs-menu-item') (SPEC §17.4).
Exactly one of ITEMS and :groups (a list of `jetpacs-menu-group's) —
pass ITEMS nil when grouping.  :footer is a node rendered inside the
popup below the items; include or omit it per your own state (the
grouped sample\='s conditional button row is exactly this).
INITIAL-SCROLL is start (default) or end: where the popup opens when the
item list is longer than the screen."
  (when (eq (null items) (null groups))
    (error "jetpacs-menu: exactly one of ITEMS and :groups (SPEC 17.4)"))
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when initial-scroll
    (setq initial-scroll (jetpacs-check-enum initial-scroll
                                              jetpacs--menu-initial-scrolls
                                              ":initial-scroll")))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (when (and footer (not (jetpacs-root-node-p footer)))
    (error "jetpacs-menu: :footer must be a node (SPEC 17.4)"))
  (jetpacs-make-node "menu" :items (and items (vconcat items))
                 :groups (and groups (vconcat groups))
                 :footer footer :icon icon
                 :initial_scroll initial-scroll :enabled enabled))

(defconst jetpacs--text-input-variants
  (cdr (assoc "text_input.variant" jetpacs-contract-enums))
  "Contract-projected `text_input.variant' values accepted by authors.")

(defconst jetpacs--text-input-filters
  (cdr (assoc "text_input.filter" jetpacs-contract-enums))
  "Contract-projected `text_input.filter' values accepted by authors.")

(defun jetpacs--text-input-filter-matches-p (value filter)
  "Return non-nil when VALUE satisfies the contract-projected FILTER.
Unknown filters have the receiver fallback of no filtering; public authoring
helpers reject them before calling this function."
  (let* ((sets (plist-get jetpacs-text-input-contract
                          :filter_character_sets))
         (kind (and filter
                    (plist-get sets (intern (concat ":" filter))))))
    (pcase kind
      ("ascii-digit" (string-match-p "\\`[0-9]*\\'" value))
      ("ascii-alphanumeric" (string-match-p "\\`[A-Za-z0-9]*\\'" value))
      (_ t))))

(defun jetpacs--text-input-mask-slot-count (mask)
  "Count contract-projected slot spellings in MASK."
  (let* ((spec (plist-get jetpacs-text-input-contract :mask))
         (slot (plist-get spec :slot))
         (regexp (regexp-quote slot))
         (from 0)
         (count 0))
    (while (string-match regexp mask from)
      (setq count (1+ count)
            from (match-end 0)))
    count))

(cl-defun jetpacs-text-input (id &key value hint label on-change on-submit
                                 single-line min-lines max-lines monospace syntax
                                 password keyboard autofocus clear-on-submit
                                 variant is-error supporting-text prefix suffix
                                 leading-icon trailing-icon max-length
                                 selection hide-keyboard-on-submit
                                 content-padding mask filter suggestions
                                 enabled)
  "A text input identified by ID (SPEC §17.4).
Booleans (SINGLE-LINE, MONOSPACE, PASSWORD, AUTOFOCUS, CLEAR-ON-SUBMIT,
ENABLED) take t or :json-false.  Enforces the §17.4 line-count, single-line
no-newline, and password constraints at build time.

SELECTION is (START END), non-negative Unicode-scalar offsets into VALUE with
START <= END <= its length — it seeds the initial cursor/selection only.
HIDE-KEYBOARD-ON-SUBMIT dismisses the IME after ON-SUBMIT (Compose's
default hide-on-Done is suppressed the moment a submit handler exists).
CONTENT-PADDING is the field's INTERIOR padding in dp — the dense form —
distinct from the universal padding, which is margin.  MASK is a display
template over the stored value (every `#' consumes one Unicode scalar,
everything else is literal filler that never enters the value); FILTER
reverts characters outside deterministic ASCII digits/alnum at the keystroke,
locally.  MAX-LENGTH is a hard Unicode-scalar bound on authored and local
values.  SUGGESTIONS, a list of whitespace-free strings, completes the word
being typed: the Companion lists those that start with the word ending at
its own cursor and a pick replaces that word, plus a space (amendment #202);
the cursor itself never reaches Emacs.  A PASSWORD submission must
explicitly capture ID, uses only the drop policy, and cannot request
CLEAR-ON-SUBMIT; ordinary clearing requires a remote ON-SUBMIT descriptor."
  (jetpacs-check-identifier id ":id")
  (when value (jetpacs-require-string value ":value"))
  (when hint (jetpacs-require-string hint ":hint"))
  (when label (jetpacs-require-string label ":label"))
  (when on-change (jetpacs-check-descriptor on-change ":on-change"))
  (when on-submit (jetpacs-check-descriptor on-submit ":on-submit"))
  (when single-line (jetpacs-check-bool single-line ":single-line"))
  (when min-lines (jetpacs-check-integer min-lines ":min_lines" 1 nil))
  (when max-lines (jetpacs-check-integer max-lines ":max_lines" 1 nil))
  (when (and min-lines max-lines (> min-lines max-lines))
    (error "jetpacs-text-input: :min-lines must not exceed :max-lines (SPEC 17.4)"))
  (when monospace (jetpacs-check-bool monospace ":monospace"))
  (when syntax (jetpacs-check-identifier syntax ":syntax"))
  (when password (jetpacs-check-bool password ":password"))
  (when keyboard (setq keyboard (jetpacs-check-enum keyboard jetpacs--keyboards ":keyboard")))
  (when autofocus (jetpacs-check-bool autofocus ":autofocus"))
  (when clear-on-submit (jetpacs-check-bool clear-on-submit ":clear-on-submit"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (when variant
    (setq variant (jetpacs-check-enum variant jetpacs--text-input-variants ":variant")))
  (when is-error (jetpacs-check-bool is-error ":is_error"))
  (when supporting-text (jetpacs-require-string supporting-text ":supporting_text"))
  (when prefix (jetpacs-require-string prefix ":prefix"))
  (when suffix (jetpacs-require-string suffix ":suffix"))
  (when leading-icon (jetpacs-check-identifier leading-icon ":leading_icon"))
  (when trailing-icon (jetpacs-check-identifier trailing-icon ":trailing_icon"))
  (when max-length (jetpacs-check-integer max-length ":max_length" 1 nil))
  (when (and max-length (> (length (or (jetpacs--literal value) "")) max-length))
    (error "jetpacs-text-input: :value exceeds :max-length (SPEC 17.4)"))
  (when selection
    (unless (and (listp selection) (= 2 (length selection)))
      (error "jetpacs-text-input: :selection must be (START END) (SPEC 17.4)"))
    (let ((start (nth 0 selection)) (end (nth 1 selection))
          (len (length (or (jetpacs--literal value) ""))))
      (jetpacs-check-integer start ":selection start" 0 nil)
      (jetpacs-check-integer end ":selection end" 0 nil)
      (unless (<= start end len)
        (error "jetpacs-text-input: :selection needs START <= END <= value length (SPEC 17.4)")))
    (setq selection (vconcat selection)))
  (when hide-keyboard-on-submit
    (jetpacs-check-bool hide-keyboard-on-submit ":hide-keyboard-on-submit")
    (when (and (eq hide-keyboard-on-submit t) (not on-submit))
      (error "jetpacs-text-input: :hide-keyboard-on-submit needs :on-submit (SPEC 17.4)")))
  (when content-padding
    (jetpacs--check-number content-padding ":content-padding" 0 nil))
  (when mask
    (jetpacs-require-string mask ":mask")
    (let* ((mask-spec (plist-get jetpacs-text-input-contract :mask))
           (minimum (plist-get mask-spec :minimum_slots)))
      (when (< (jetpacs--text-input-mask-slot-count mask) minimum)
        (error "jetpacs-text-input: :mask needs at least one `#' slot (SPEC 17.4)")))
    (dolist (member (plist-get (plist-get jetpacs-text-input-contract :mask)
                               :incompatible_with))
      (let ((present
             (pcase member
               ("password" (eq password t))
               ("syntax" syntax)
               (_ (error "jetpacs-text-input: unsupported mask incompatibility %S"
                         member)))))
        (when present
          (error "jetpacs-text-input: :mask is invalid with :%s (SPEC 17.4)"
                 member)))))
  (when suggestions
    (let ((spec (plist-get jetpacs-text-input-contract :suggestions)))
      (unless (and (proper-list-p suggestions)
                   (<= (plist-get spec :min_items) (length suggestions)
                       (plist-get spec :max_items))
                   (cl-every (lambda (word)
                               (and (stringp word)
                                    (<= (plist-get spec :item_min_length) (length word)
                                        (plist-get spec :item_max_length))
                                    (not (string-match-p "[[:space:]]" word))))
                             suggestions))
        (error "jetpacs-text-input: :suggestions must be %d-%d words without whitespace (SPEC 17.4)"
               (plist-get spec :min_items) (plist-get spec :max_items)))
      (dolist (member (plist-get spec :incompatible_with))
        (when (pcase member
                ("password" (eq password t))
                ("mask" mask)
                (_ (error "jetpacs-text-input: unsupported suggestions incompatibility %S" member)))
          (error "jetpacs-text-input: :suggestions is invalid with :%s (SPEC 17.4)" member))))
    (setq suggestions (vconcat suggestions)))
  (when filter
    (setq filter (jetpacs-check-enum filter jetpacs--text-input-filters ":filter"))
    (unless (jetpacs--text-input-filter-matches-p (or (jetpacs--literal value) "") filter)
      (error "jetpacs-text-input: :value violates :filter (SPEC 17.4)")))
  (when (eq single-line t)
    (when (and min-lines (/= min-lines 1))
      (error "jetpacs-text-input: single_line requires :min-lines 1 (SPEC 17.4)"))
    (when (and max-lines (/= max-lines 1))
      (error "jetpacs-text-input: single_line requires :max-lines 1 (SPEC 17.4)"))
    (when (and (jetpacs--literal value) (string-search "\n" value))
      (error "jetpacs-text-input: single_line prohibits U+000A in :value (SPEC 17.4)")))
  (when (eq password t)
    (when (and (jetpacs--literal value) (not (string-empty-p value)))
      (error "jetpacs-text-input: password :value must be absent or empty (SPEC 17.4)"))
    (when on-change
      (error "jetpacs-text-input: password :on-change must be absent (SPEC 17.4)"))
    (when (eq clear-on-submit t)
      (error "jetpacs-text-input: password :clear-on-submit must be absent or false (SPEC 17.4)"))
    (when on-submit
      (let* ((password-spec (plist-get jetpacs-text-input-contract :password))
             (capture (plist-get on-submit :capture_fields))
             (policy (or (plist-get on-submit :when_offline) "drop")))
        (unless (member id (append capture nil))
          (error "jetpacs-text-input: password :on-submit must capture its own ID (SPEC 14.6)"))
        (when (and (plist-member on-submit :action)
                   (not (equal policy (plist-get password-spec :remote_policy))))
          (error "jetpacs-text-input: password :on-submit must use the drop policy (SPEC 14.6)"))
        (dolist (member (plist-get password-spec :forbidden_descriptor_members))
          (when (plist-member on-submit (intern (concat ":" member)))
            (error "jetpacs-text-input: password :on-submit forbids :%s (SPEC 14.6)"
                   member))))))
  (when (and (eq clear-on-submit t)
             (not (and on-submit (plist-member on-submit :action))))
    (error "jetpacs-text-input: :clear-on-submit requires a remote :on-submit (SPEC 17.4)"))
  (jetpacs-make-node "text_input"
                 :id id :value value :hint hint :label label
                 :on_change on-change :on_submit on-submit
                 :single_line single-line :min_lines min-lines :max_lines max-lines
                 :monospace monospace :syntax syntax :password password
                 :keyboard keyboard :autofocus autofocus
                 :clear_on_submit clear-on-submit
                 :variant variant :is_error is-error
                 :supporting_text supporting-text :prefix prefix :suffix suffix
                 :leading_icon leading-icon :trailing_icon trailing-icon
                 :max_length max-length
                 :selection selection
                 :hide_keyboard_on_submit hide-keyboard-on-submit
                 :content_padding content-padding
                 :mask mask :filter filter :suggestions suggestions
                 :enabled enabled))

(defconst jetpacs--checkbox-states '("off" "on" "indeterminate"))
(defconst jetpacs--stroke-caps '("butt" "round" "square"))
(defconst jetpacs--stroke-joins '("miter" "round" "bevel"))

(cl-defun jetpacs-checkbox (id &key checked state stroke label on-change enabled)
  "A checkbox identified by ID (SPEC §17.4).
CHECKED/ENABLED booleans (t or :json-false); ON-CHANGE an ActionDescriptor.

STATE makes it tri-state (off, on, indeterminate) and is mutually
exclusive with CHECKED — it changes what `state.changed' carries for ID
from a boolean to the enum string, which is a different value schema
under §13.6.  STROKE is a plist (:width DP :cap CAP :join JOIN), every
key optional, reaching M3's checkmarkStroke/outlineStroke pair."
  (jetpacs-check-identifier id ":id")
  (when checked (jetpacs-check-bool checked ":checked"))
  (when state
    (when checked
      (error "jetpacs-checkbox: :state and :checked are mutually exclusive (SPEC 17.4)"))
    (setq state (jetpacs-check-enum state jetpacs--checkbox-states ":state")))
  (when stroke
    (unless (and (listp stroke) (cl-evenp (length stroke)))
      (error "jetpacs-checkbox: :stroke must be a plist (SPEC 17.4)"))
    (cl-loop for (key value) on stroke by #'cddr
             do (pcase key
                  (:width (jetpacs--check-number value ":stroke :width" 0 nil))
                  (:cap (jetpacs-check-enum value jetpacs--stroke-caps
                                             ":stroke :cap"))
                  (:join (jetpacs-check-enum value jetpacs--stroke-joins
                                              ":stroke :join"))
                  (_ (error "jetpacs-checkbox: unknown :stroke key %S" key)))))
  (when label (jetpacs-require-string label ":label"))
  (when on-change (jetpacs-check-descriptor on-change ":on-change"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node "checkbox" :id id :checked checked :state state
                 :stroke stroke :label label
                 :on_change on-change :enabled enabled))

(cl-defun jetpacs-switch (id &key checked label on-change thumb-icon enabled)
  "A switch identified by ID (SPEC §17.4).
CHECKED/ENABLED booleans (t or :json-false); ON-CHANGE an ActionDescriptor."
  (jetpacs-check-identifier id ":id")
  (when checked (jetpacs-check-bool checked ":checked"))
  (when label (jetpacs-require-string label ":label"))
  (when on-change (jetpacs-check-descriptor on-change ":on-change"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (when thumb-icon (jetpacs-check-identifier thumb-icon ":thumb_icon"))
  (jetpacs-make-node "switch" :id id :checked checked :label label
                 :thumb_icon thumb-icon
                 :on_change on-change :enabled enabled))

(cl-defun jetpacs-enum-option (label value &key icon)
  "An EnumOption {label, value} for the option-carrying inputs (SPEC §17.4).
VALUE is a string, number, or boolean (t or :json-false).  ICON is an
identifier a `jetpacs-segmented-button' segment draws before its label
under the checked crossfade; `enum_list' and `dropdown' ignore it."
  (jetpacs-require-string label ":label")
  (unless (or (stringp value) (numberp value) (memq value '(t :json-false)))
    (error "jetpacs-enum-option: value must be a string, number, or boolean, got %S" value))
  (when icon (jetpacs-check-identifier icon ":icon"))
  (jetpacs-make-node nil :label label :value value :icon icon))

(defconst jetpacs--enum-list-variants '("chips" "radio"))

(cl-defun jetpacs-enum-list (id options &key value multi-select allow-add
                                on-change enabled variant children)
  "A single/multi-select list identified by ID over OPTIONS (SPEC §17.4).
OPTIONS is a list from `jetpacs-enum-option'.  VALUE is one option value, or
\(with MULTI-SELECT) a list/vector of distinct option values.  Unless
ALLOW-ADD, every selected value MUST appear in OPTIONS.  No implicit selection.

VARIANT chips (default) renders the FlowRow of FilterChips; radio
renders M3 RadioButton targets in a selectableGroup (Checkbox rows
under MULTI-SELECT), the same state path throughout.  CHILDREN is a
node list PARALLEL to OPTIONS: each option becomes one whole selectable
row with its child as the body — how a list row becomes one exclusive
choice.  ALLOW-ADD is a chips-only affordance and refuses both."
  (jetpacs-check-identifier id ":id")
  (when multi-select (jetpacs-check-bool multi-select ":multi-select"))
  (when allow-add (jetpacs-check-bool allow-add ":allow-add"))
  (when on-change (jetpacs-check-descriptor on-change ":on-change"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (when variant
    (setq variant (jetpacs-check-enum variant jetpacs--enum-list-variants
                                       ":variant")))
  (when children
    (unless (= (length children) (length options))
      (error "jetpacs-enum-list: :children must parallel :options, got %d for %d (SPEC 17.4)"
             (length children) (length options)))
    (dolist (child children)
      (unless (jetpacs-root-node-p child)
        (error "jetpacs-enum-list: every :children entry must be a node, got %S" child))))
  (when (and (eq allow-add t) (or (equal variant "radio") children))
    (error "jetpacs-enum-list: :allow-add is a chips-only affordance (SPEC 17.4)"))
  (when (and (eq multi-select t) value)
    (cond ((listp value) (setq value (vconcat value)))
          ((vectorp value))
          (t (error "jetpacs-enum-list: multi_select :value must be a list or vector, got %S" value)))
    (let ((elts (append value nil)))
      (unless (= (length elts) (length (cl-remove-duplicates elts :test #'jetpacs--json-equal)))
        (error "jetpacs-enum-list: multi_select :value must have distinct values (SPEC 17.4)"))))
  (let ((option-vals (mapcar (lambda (o) (plist-get o :value)) options)))
    (unless (= (length option-vals) (length (cl-remove-duplicates option-vals :test #'jetpacs--json-equal)))
      (error "jetpacs-enum-list: option values must be distinct under SPEC 4.3 (17.4)"))
    (when (and value (not (eq allow-add t)))
      (dolist (s (if (vectorp value) (append value nil) (list value)))
        (unless (cl-member s option-vals :test #'jetpacs--json-equal)
          (error "jetpacs-enum-list: value %S is not among options (SPEC 17.4)" s)))))
  (jetpacs-make-node "enum_list"
                 :id id :options (vconcat options) :value value
                 :multi_select multi-select :allow_add allow-add
                 :variant variant
                 :children (and children (vconcat children))
                 :on_change on-change :enabled enabled))

(cl-defun jetpacs-date-button (label on-pick &key value mode
                                     min-date max-date disabled-weekdays
                                     enabled)
  "A date-picker button labeled LABEL dispatching ON-PICK (SPEC §17.4).
VALUE is a YYYY-MM-DD string.  MIN-DATE/MAX-DATE and DISABLED-WEEKDAYS
\(0..6 integers, 0 = Sunday) become the dialog's SelectableDates
predicate — the declarative form is the only one the wire can carry,
and the weekday rule covers every navigable month, which a per-date
list could not."
  (jetpacs-require-string label ":label")
  (jetpacs-check-descriptor on-pick ":on-pick")
  (when value (jetpacs--check-date value))
  (when mode (setq mode (jetpacs-check-enum mode '("calendar" "input") ":mode")))
  (when min-date (jetpacs--check-date min-date))
  (when max-date (jetpacs--check-date max-date))
  (when (and (jetpacs--literal min-date) (jetpacs--literal max-date)
             (string> min-date max-date))
    (error "jetpacs-date-button: :min-date must not follow :max-date (SPEC 17.4)"))
  (when disabled-weekdays
    (unless (and (listp disabled-weekdays)
                 (cl-every (lambda (d) (and (integerp d) (<= 0 d 6)))
                           disabled-weekdays)
                 (= (length disabled-weekdays)
                    (length (cl-remove-duplicates disabled-weekdays))))
      (error "jetpacs-date-button: :disabled-weekdays must be distinct integers 0..6 (SPEC 17.4)"))
    (setq disabled-weekdays (vconcat disabled-weekdays)))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node "date_button" :label label :on_pick on-pick :value value
                 :mode mode :min_date min-date :max_date max-date
                 :disabled_weekdays disabled-weekdays :enabled enabled))

(cl-defun jetpacs-time-button (label on-pick &key value display-mode enabled)
  "A time-picker button labeled LABEL dispatching ON-PICK (SPEC §17.4).
VALUE is an HH:MM string in local civil time."
  (jetpacs-require-string label ":label")
  (jetpacs-check-descriptor on-pick ":on-pick")
  (when value (jetpacs--check-time value))
  (when display-mode
    (setq display-mode (jetpacs-check-enum display-mode
                                            '("picker" "input" "switchable")
                                            ":display-mode")))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (jetpacs-make-node "time_button" :label label :on_pick on-pick :value value
                 :display_mode display-mode :enabled enabled))

(defconst jetpacs--slider-tracks '("default" "centered"))
(defconst jetpacs--slider-orientations '("horizontal" "vertical"))

(cl-defun jetpacs-slider (id on-change &key value value-end min max values
                             track orientation color color-end thumb-icon
                             value-label track-icon-start track-icon-end
                             enabled)
  "A slider identified by ID dispatching ON-CHANGE (SPEC §17.4).
Continuous: :min (default 0) < :max (default 1), :value in [min,max].
Discrete: :values is 2+ strictly-increasing distinct numbers, MUST omit
:min/:max, and :value must equal a listed number.

VALUE-END makes it a RangeSlider: two thumbs, and `state.changed'
carries a two-number array — a different value schema under §13.6.
With :values, each thumb snaps to the nearest authored number on
commit.  ORIENTATION vertical renders M3's VerticalSlider; give it a
universal :height, since a vertical rail has no width to fill.
COLOR-END tints the end thumb alone (needs VALUE-END).  VALUE-LABEL
shows the in-flight position over the thumb — presentation only, the
dispatch still happens once on commit.  TRACK-ICON-START/END name icons
drawn at both edges of each track segment, active/inactive tinted."
  (jetpacs-check-identifier id ":id")
  (jetpacs-check-descriptor on-change ":on-change")
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (when track (setq track (jetpacs-check-enum track jetpacs--slider-tracks ":track")))
  (when orientation
    (setq orientation (jetpacs-check-enum orientation
                                           jetpacs--slider-orientations
                                           ":orientation")))
  (when color (jetpacs--check-color color))
  (when color-end
    (unless value-end
      (error "jetpacs-slider: :color-end needs :value-end (SPEC 17.4)"))
    (jetpacs--check-color color-end))
  (when value-label (jetpacs-check-bool value-label ":value-label"))
  (when thumb-icon (jetpacs-check-identifier thumb-icon ":thumb_icon"))
  (when track-icon-start
    (jetpacs-check-identifier track-icon-start ":track_icon_start"))
  (when track-icon-end
    (jetpacs-check-identifier track-icon-end ":track_icon_end"))
  (cond
   (values
    (when (or min max)
      (error "jetpacs-slider: a discrete slider must omit :min/:max (SPEC 17.4)"))
    (unless (and (>= (length values) 2)
                 (cl-every #'jetpacs--finite-number-p values)
                 (apply #'< values))
      (error "jetpacs-slider: :values must be 2+ strictly-increasing finite numbers (SPEC 17.4)"))
    (when (and value (not (cl-member value values :test #'jetpacs--json-equal)))
      (error "jetpacs-slider: discrete :value must equal a listed number under SPEC 4.3 (17.4)"))
    (when (and value-end
               (not (cl-member value-end values :test #'jetpacs--json-equal)))
      (error "jetpacs-slider: discrete :value-end must equal a listed number under SPEC 4.3 (17.4)")))
   (t
    (when min (jetpacs--check-number min ":min" nil nil))
    (when max (jetpacs--check-number max ":max" nil nil))
    (when value (jetpacs--check-number value ":value" nil nil))
    (when value-end (jetpacs--check-number value-end ":value-end" nil nil))
    (let ((lo (or min 0)) (hi (or max 1)))
      (unless (< lo hi)
        (error "jetpacs-slider: :min must be less than :max (SPEC 17.4)"))
      (when (and value (not (<= lo value hi)))
        (error "jetpacs-slider: :value must be within [min,max] (SPEC 17.4)"))
      (when (and value-end (not (<= lo value-end hi)))
        (error "jetpacs-slider: :value-end must be within [min,max] (SPEC 17.4)")))))
  (when (and value value-end (numberp value) (numberp value-end)
             (> value value-end))
    (error "jetpacs-slider: :value must not exceed :value-end (SPEC 17.4)"))
  (jetpacs-make-node "slider"
                 :id id :on_change on-change :value value :value_end value-end
                 :min min :max max :values (and values (vconcat values))
                 :track track :orientation orientation
                 :color color :color_end color-end
                 :thumb_icon thumb-icon :value_label value-label
                 :track_icon_start track-icon-start
                 :track_icon_end track-icon-end
                 :enabled enabled))

;;;; Editor + toolbar (§17.4 editor row, §17.7)

(defconst jetpacs--line-ops
  (append (plist-get jetpacs-toolbar-contract :line_ops) nil))
(defconst jetpacs--placements
  (append (plist-get jetpacs-toolbar-contract :placements) nil))
(defconst jetpacs--toolbar-bars
  (append (plist-get jetpacs-toolbar-contract :bars) nil))
(defconst jetpacs--toolbar-contexts
  (append (plist-get jetpacs-toolbar-contract :contexts) nil))

(defun jetpacs--check-snippet (s)
  "Signal unless S is a valid §17.7 snippet string.
A snippet MUST contain at most one `${input:...}' token.  Only the 3-char
`$${' escapes the following `${', and a token's prompt body runs to its
closing `}' and is not rescanned."
  (jetpacs-require-string s ":snippet")
  (let ((i 0) (n (length s)) (count 0))
    (while (< i n)
      (cond
       ((and (<= (+ i 3) n) (= (aref s i) ?$) (= (aref s (1+ i)) ?$)
             (= (aref s (+ i 2)) ?\{))
        (setq i (+ i 3)))                                 ; $${ escape -> literal ${
       ((eq t (compare-strings "${input:" nil nil s i (min n (+ i 8))))
        (setq count (1+ count))
        (let ((close (cl-search "}" s :start2 (+ i 8))))
          (setq i (if close (1+ close) n))))              ; skip past the closing }
       (t (setq i (1+ i)))))
    (when (> count 1)
      (error "jetpacs: snippet must contain at most one ${input:...} token (SPEC 17.7)")))
  s)

(defun jetpacs--check-menu-children (items where)
  "Validate ITEMS as one-level non-menu ToolbarItems without `:long_press'.
WHERE names the enclosing keyword for error messages."
  (unless (or (listp items) (vectorp items))
    (error "jetpacs-toolbar-item: %s must be a list or vector of items (SPEC 17.7)" where))
  (let ((seq (append items nil)))
    (dolist (mi seq)
      (unless (and (consp mi) (keywordp (car mi)))
        (error "jetpacs-toolbar-item: %s elements must be ToolbarItems (SPEC 17.7)" where))
      (when (plist-member mi :menu)
        (error "jetpacs-toolbar-item: %s item must not itself contain :menu (SPEC 17.7)" where))
      (when (plist-member mi :long_press)
        (error "jetpacs-toolbar-item: %s item must not contain :long-press (SPEC 17.7)" where)))
    (vconcat seq)))

(defun jetpacs--check-long-press (lp)
  "Validate and canonicalize LP as a §17.7 `long_press' operation plist."
  (unless (and (consp lp) (keywordp (car lp)))
    (error "jetpacs: :long-press must be an operation plist (SPEC 17.7), got %S" lp))
  (when (or (plist-member lp :long_press) (plist-member lp :long-press))
    (error "jetpacs: :long-press must not nest :long-press (SPEC 17.7)"))
  (let ((present (delq nil (list (and (plist-member lp :snippet) :snippet)
                                 (and (plist-member lp :on_tap) :on_tap)
                                 (and (plist-member lp :menu) :menu)
                                 (and (plist-member lp :command) :command)
                                 (and (plist-member lp :line) :line)))))
    (unless (= (length present) 1)
      (error "jetpacs: :long-press must contain exactly one operation (SPEC 17.7)"))
    (let ((copy (copy-sequence lp)))
      (pcase (car present)
        (:snippet (jetpacs--check-snippet (plist-get copy :snippet)))
        (:on_tap (jetpacs-check-descriptor (plist-get copy :on_tap) ":on_tap"))
        (:menu (plist-put copy :menu
                          (jetpacs--check-menu-children
                           (plist-get copy :menu) ":long-press :menu")))
        (:command (jetpacs-check-identifier (plist-get copy :command) ":command"))
        (:line (plist-put copy :line
                          (jetpacs-check-enum (plist-get copy :line)
                                              jetpacs--line-ops ":line"))))
      (when (plist-member copy :placement)
        (plist-put copy :placement
                   (jetpacs-check-enum (plist-get copy :placement)
                                       jetpacs--placements ":placement")))
      copy)))

(cl-defun jetpacs-toolbar-item (&key label icon snippet on-tap menu command line
                                     placement bar context long-press)
  "A ToolbarItem for `jetpacs-editor' :toolbar (SPEC §17.7).
MUST have LABEL or ICON plus exactly one primary op: :snippet (a string),
:on-tap (an ActionDescriptor), :menu (a list of non-menu items), :command
\(an identifier), or :line (an outline/line op).  Optional :placement
\(cursor/line-start/block), :bar (top/bottom), :context
\(heading/list/outline/table/selection), and :long-press (one op plist,
including a one-level :menu)."
  (unless (or label icon)
    (error "jetpacs-toolbar-item: needs :label or :icon (SPEC 17.7)"))
  (when label (jetpacs-require-string label ":label"))
  (when icon (jetpacs-check-identifier icon ":icon"))
  (let ((ops (delq nil (list (and snippet :snippet) (and on-tap :on-tap)
                             (and menu :menu) (and command :command)
                             (and line :line)))))
    (unless (= (length ops) 1)
      (error "jetpacs-toolbar-item: needs exactly one primary op, got %S (SPEC 17.7)" ops)))
  (when snippet (jetpacs--check-snippet snippet))
  (when on-tap (jetpacs-check-descriptor on-tap ":on-tap"))
  (when command (jetpacs-check-identifier command ":command"))
  (when line (setq line (jetpacs-check-enum line jetpacs--line-ops ":line")))
  (when placement (setq placement (jetpacs-check-enum placement jetpacs--placements ":placement")))
  (when bar (setq bar (jetpacs-check-enum bar jetpacs--toolbar-bars ":bar")))
  (when context (setq context (jetpacs-check-enum context jetpacs--toolbar-contexts ":context")))
  (when menu (setq menu (jetpacs--check-menu-children menu ":menu")))
  (when long-press (setq long-press (jetpacs--check-long-press long-press)))
  (jetpacs-make-node nil
                 :label label :icon icon
                 :snippet snippet :on_tap on-tap
                 :menu menu
                 :command command :line line
                 :placement placement :bar bar :context context
                 :long_press long-press))

(defun jetpacs--toolbar-has-command-p (items)
  "Non-nil when any ToolbarItem in ITEMS carries a `command' op — at top
level, inside a `menu', or in a `long_press' (SPEC §17.7)."
  (cl-some (lambda (item)
             (or (plist-member item :command)
                 (let ((m (plist-get item :menu)))
                   (and m (jetpacs--toolbar-has-command-p (append m nil))))
                 (let ((lp (plist-get item :long_press)))
                   (and lp (or (plist-member lp :command)
                               (let ((lpm (plist-get lp :menu)))
                                 (and lpm (jetpacs--toolbar-has-command-p
                                           (append lpm nil)))))))))
           items))

(cl-defun jetpacs-editor (id &key document value hint on-save on-enter
                             single-line min-lines max-lines read-only syntax
                             line-numbers complete chromeless publish-state
                             autofocus toolbar enabled)
  "An editor identified by ID (SPEC §17.4 + §17.7).
Without DOCUMENT it is a local input node; with DOCUMENT it is a synchronized
editor (emit only when `editor.sync' is granted).  COMPLETE and a toolbar
`command' op each require DOCUMENT.  HINT is the placeholder shown while
the text is empty (amendment #206).  TOOLBAR is a registered identifier
string or a list of `jetpacs-toolbar-item's.  SINGLE-LINE uses a one-line
field and prohibits newlines; MIN-LINES and MAX-LINES otherwise control
its visible height.  Booleans take t or :json-false."
  (jetpacs-check-identifier id ":id")
  (when document (jetpacs-check-identifier document ":document"))
  (when value (jetpacs-require-string value ":value"))
  (when hint (jetpacs-require-string hint ":hint"))
  (when on-save (jetpacs-check-descriptor on-save ":on-save"))
  (when on-enter (jetpacs-check-descriptor on-enter ":on-enter"))
  (when single-line (jetpacs-check-bool single-line ":single-line"))
  (when min-lines (jetpacs-check-integer min-lines ":min-lines" 1 nil))
  (when max-lines (jetpacs-check-integer max-lines ":max-lines" 1 nil))
  (when (and min-lines max-lines (> min-lines max-lines))
    (error "jetpacs-editor: :min-lines must not exceed :max-lines (SPEC 17.4)"))
  (when (and max-lines (null min-lines) (not (eq single-line t))
             (< max-lines 3))
    (error "jetpacs-editor: :max-lines must not be below the default :min-lines 3 (SPEC 17.4)"))
  (when (eq single-line t)
    (when (and min-lines (/= min-lines 1))
      (error "jetpacs-editor: single_line requires :min-lines 1 (SPEC 17.4)"))
    (when (and max-lines (/= max-lines 1))
      (error "jetpacs-editor: single_line requires :max-lines 1 (SPEC 17.4)"))
    (when (and value (string-search "\n" value))
      (error "jetpacs-editor: single_line prohibits U+000A in :value (SPEC 17.4)")))
  (when read-only (jetpacs-check-bool read-only ":read-only"))
  (when syntax (jetpacs-check-identifier syntax ":syntax"))
  (when line-numbers (jetpacs-check-bool line-numbers ":line-numbers"))
  (when complete (jetpacs-check-bool complete ":complete"))
  (when chromeless (jetpacs-check-bool chromeless ":chromeless"))
  (when publish-state (jetpacs-check-bool publish-state ":publish-state"))
  (when autofocus (jetpacs-check-bool autofocus ":autofocus"))
  (when enabled (jetpacs-check-bool enabled ":enabled"))
  (when (and (eq complete t) (not document))
    (error "jetpacs-editor: :complete requires :document (SPEC 17.4)"))
  (cond
   ((null toolbar))
   ((stringp toolbar) (jetpacs-check-identifier toolbar ":toolbar"))
   ((and (listp toolbar) (jetpacs-node-p (car toolbar)))
    (when (and (not document) (jetpacs--toolbar-has-command-p toolbar))
      (error "jetpacs-editor: a toolbar :command op requires :document (SPEC 17.4/17.7)"))
    (setq toolbar (vconcat toolbar)))
   (t (error "jetpacs-editor: :toolbar must be a registered id string or a list of toolbar items, got %S" toolbar)))
  (jetpacs-make-node "editor"
                 :id id :document document :value value :hint hint
                 :on_save on-save :on_enter on-enter
                 :single_line single-line
                 :min_lines min-lines :max_lines max-lines
                 :read_only read-only :syntax syntax :line_numbers line-numbers
                 :complete complete :chromeless chromeless
                 :publish_state publish-state :autofocus autofocus
                 :toolbar toolbar :enabled enabled))

;;;; Visualization nodes (§17.5)

(defconst jetpacs--chart-kinds '("line" "bar" "area" "sparkline"))

(cl-defun jetpacs-chart-point (x y &key meta)
  "A ChartPoint {x, y, meta?} for `jetpacs-chart-series' (SPEC §17.5).
X and Y are finite numbers; META is a JSON-data object (a plist)."
  (jetpacs--check-number x ":x" nil nil)
  (jetpacs--check-number y ":y" nil nil)
  (when (and meta (not (and (consp meta) (keywordp (car meta)))))
    (error "jetpacs-chart-point: :meta must be an object plist (SPEC 17.5), got %S" meta))
  (jetpacs-make-node nil :x x :y y :meta meta))

(cl-defun jetpacs-chart-series (points &key name color)
  "A ChartSeries {points, name?, color?} (SPEC §17.5).
POINTS is a list from `jetpacs-chart-point'."
  (when name (jetpacs-require-string name ":name"))
  (when color (jetpacs--check-color color))
  (jetpacs-make-node nil :points (vconcat points) :name name :color color))

(cl-defun jetpacs-chart (series &key kind height y-range summary on-point-tap
                                children)
  "A chart over SERIES, a list from `jetpacs-chart-series' (SPEC §17.5).
The x-axis is ORDINAL.  KIND is line(default)/bar/area/sparkline; HEIGHT a
positive dp; Y-RANGE a two-number list with min < max; SUMMARY an accessible
string; ON-POINT-TAP an ActionDescriptor; CHILDREN a fallback node list."
  (when kind (setq kind (jetpacs-check-enum kind jetpacs--chart-kinds ":kind")))
  (when height (jetpacs--check-number height ":height" nil nil t))
  (when y-range
    (unless (and (listp y-range) (= (length y-range) 2)
                 (jetpacs--finite-number-p (nth 0 y-range))
                 (jetpacs--finite-number-p (nth 1 y-range))
                 (< (nth 0 y-range) (nth 1 y-range)))
      (error "jetpacs-chart: :y-range must be [min max] with min < max (SPEC 17.5)")))
  (when summary (jetpacs-require-string summary ":summary"))
  (when on-point-tap (jetpacs-check-descriptor on-point-tap ":on-point-tap"))
  (jetpacs-make-node "chart"
                 :series (vconcat series) :kind kind :height height
                 :y_range (and y-range (vconcat y-range))
                 :summary summary :on_point_tap on-point-tap
                 :children (and children (vconcat children))))

(cl-defun jetpacs-canvas-line (x1 y1 x2 y2 &key color width)
  "A canvas `line' op (SPEC §17.5).  WIDTH is a non-negative stroke width."
  (dolist (c (list x1 y1 x2 y2)) (jetpacs--check-number c "line coordinate" nil nil))
  (when color (jetpacs--check-color color))
  (when width (jetpacs--check-number width ":width" 0 nil))
  (jetpacs-make-node nil :op "line" :x1 x1 :y1 y1 :x2 x2 :y2 y2 :color color :width width))

(cl-defun jetpacs-canvas-rect (x y width height &key color fill stroke-width)
  "A canvas `rect' op (SPEC §17.5).  WIDTH/HEIGHT non-negative; FILL a Color."
  (dolist (c (list x y)) (jetpacs--check-number c "rect coordinate" nil nil))
  (jetpacs--check-number width ":width" 0 nil)
  (jetpacs--check-number height ":height" 0 nil)
  (when color (jetpacs--check-color color))
  (when fill (jetpacs--check-color fill))
  (when stroke-width (jetpacs--check-number stroke-width ":stroke_width" 0 nil))
  (jetpacs-make-node nil :op "rect" :x x :y y :width width :height height
                 :color color :fill fill :stroke_width stroke-width))

(cl-defun jetpacs-canvas-circle (cx cy radius &key color fill stroke-width)
  "A canvas `circle' op (SPEC §17.5).  RADIUS non-negative; FILL a Color."
  (dolist (c (list cx cy)) (jetpacs--check-number c "circle coordinate" nil nil))
  (jetpacs--check-number radius ":radius" 0 nil)
  (when color (jetpacs--check-color color))
  (when fill (jetpacs--check-color fill))
  (when stroke-width (jetpacs--check-number stroke-width ":stroke_width" 0 nil))
  (jetpacs-make-node nil :op "circle" :cx cx :cy cy :radius radius
                 :color color :fill fill :stroke_width stroke-width))

(cl-defun jetpacs-canvas-point (x y)
  "A CanvasPoint {x, y} for `jetpacs-canvas-path' (SPEC §17.5)."
  (jetpacs--check-number x ":x" nil nil)
  (jetpacs--check-number y ":y" nil nil)
  (jetpacs-make-node nil :x x :y y))

(cl-defun jetpacs-canvas-path (points &key color fill stroke-width closed)
  "A canvas `path' op over POINTS (from `jetpacs-canvas-point') (SPEC §17.5)."
  (when color (jetpacs--check-color color))
  (when fill (jetpacs--check-color fill))
  (when stroke-width (jetpacs--check-number stroke-width ":stroke_width" 0 nil))
  (when closed (jetpacs-check-bool closed ":closed"))
  (jetpacs-make-node nil :op "path" :points (vconcat points)
                 :color color :fill fill :stroke_width stroke-width :closed closed))

(cl-defun jetpacs-canvas-text (x y text &key color size)
  "A canvas `text' op drawing TEXT at (X, Y) (SPEC §17.5)."
  (jetpacs--check-number x ":x" nil nil)
  (jetpacs--check-number y ":y" nil nil)
  (jetpacs-require-string text ":text")
  (when color (jetpacs--check-color color))
  (when size (jetpacs--check-number size ":size" 0 nil))
  (jetpacs-make-node nil :op "text" :x x :y y :text text :color color :size size))

(cl-defun jetpacs-canvas (width height ops &key children)
  "A canvas of WIDTH x HEIGHT drawing OPS (SPEC §17.5).
WIDTH and HEIGHT MUST be positive; OPS is a list of canvas ops
\(`jetpacs-canvas-line' etc.); CHILDREN is a fallback node list."
  (jetpacs--check-number width ":width" nil nil t)
  (jetpacs--check-number height ":height" nil nil t)
  (jetpacs-make-node "canvas" :width width :height height :ops (vconcat ops)
                 :children (and children (vconcat children))))

(cl-defun jetpacs--check-year-month (value what)
  "Signal unless VALUE is a §17.5 `YYYY-MM' string with month 01-12.
A `jetpacs-ref' passes: the resolved value is typed at materialization."
  (when (jetpacs-ref-p value) (cl-return-from jetpacs--check-year-month value))
  (unless (and (stringp value)
               (string-match "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)\\'" value))
    (error "jetpacs: %s must be YYYY-MM (SPEC 17.5), got %S" what value))
  (let ((mo (string-to-number (match-string 2 value))))
    (unless (<= 1 mo 12) (error "jetpacs: %s month must be 01-12, got %S" what value)))
  value)

(defun jetpacs--check-mark (mark)
  "Signal unless MARK is a valid month_grid mark plist {dots, color?} (§17.5).
DOTS is a required integer 0..3; COLOR an optional §16.6 color."
  (unless (and (consp mark) (keywordp (car mark)))
    (error "jetpacs-month-grid: a mark must be a plist (use jetpacs-month-mark), got %S" mark))
  (let ((p mark) (has-dots nil))
    (while p
      (let ((k (pop p)) (v (pop p)))
        (pcase k
          (:dots (setq has-dots t) (jetpacs-check-integer v ":dots" 0 3))
          (:color (jetpacs--check-color v))
          (_ (error "jetpacs-month-grid: unknown mark member %S (SPEC 17.5)" k)))))
    (unless has-dots
      (error "jetpacs-month-grid: a mark requires :dots (SPEC 17.5)")))
  mark)

(defun jetpacs--marks->map (marks)
  "Convert MARKS, an alist of (YYYY-MM-DD . mark), to a string-keyed hash-table.
Signals on an invalid or duplicate date key or an invalid mark value."
  (let ((h (make-hash-table :test 'equal)))
    (dolist (cell marks)
      (let ((date (car cell)))
        (jetpacs--check-date date)
        (jetpacs--check-mark (cdr cell))
        (when (gethash date h)
          (error "jetpacs-month-grid: duplicate mark date %S (SPEC 17.5)" date))
        (puthash date (cdr cell) h)))
    h))

(cl-defun jetpacs-month-mark (dots &key color)
  "A month_grid mark {dots, color?} (SPEC §17.5).
DOTS is an integer 0..3; COLOR a §16.6 color."
  (jetpacs-check-integer dots ":dots" 0 3)
  (when color (jetpacs--check-color color))
  (jetpacs-make-node nil :dots dots :color color))

(defun jetpacs--check-month-day-style (style)
  "Signal unless STYLE is a closed month_grid day-style plist."
  (unless (and (consp style) (keywordp (car style)))
    (error "jetpacs-month-grid: a day style must be a plist (use jetpacs-month-day-style), got %S"
           style))
  (let ((rest style) keys)
    (while rest
      (unless (and (keywordp (car rest)) (consp (cdr rest)))
        (error "jetpacs-month-grid: malformed day-style plist %S" style))
      (push (pop rest) keys)
      (pop rest))
    (unless (equal (sort keys
                         (lambda (a b)
                           (string< (symbol-name a) (symbol-name b))))
                   '(:background :foreground))
      (error "jetpacs-month-grid: a day style requires exactly :background and :foreground (SPEC 17.5)")))
  (jetpacs--check-color (plist-get style :background))
  (jetpacs--check-color (plist-get style :foreground))
  style)

(defun jetpacs--day-styles->map (styles)
  "Convert STYLES, a date/style alist, to a validated JSON object."
  (let ((h (make-hash-table :test 'equal)))
    (dolist (cell styles)
      (let ((date (car cell)))
        (jetpacs--check-date date)
        (jetpacs--check-month-day-style (cdr cell))
        (when (gethash date h)
          (error "jetpacs-month-grid: duplicate day-style date %S (SPEC 17.5)" date))
        (puthash date (cdr cell) h)))
    h))

(defun jetpacs-month-day-style (background foreground)
  "Return a month-grid day style using BACKGROUND and FOREGROUND colors."
  (jetpacs--check-color background)
  (jetpacs--check-color foreground)
  (jetpacs-make-node nil :background background :foreground foreground))

(defun jetpacs-month-marks (marks)
  "The month_grid `marks' object MARKS describes, for a surface data document.
MARKS is the alist `jetpacs-month-grid' takes for :marks — (YYYY-MM-DD
. mark) cells from `jetpacs-month-mark' — validated here exactly as the
constructor validates it, so a bound :marks (SPEC 13.8.3) resolves to
what the literal would have been.  Nil for no marks, which leaves the
optional member absent."
  (and marks (jetpacs--marks->map marks)))

(defun jetpacs-month-day-styles (styles)
  "The month_grid `day_styles' object STYLES describes, for a data document.
STYLES is the alist `jetpacs-month-grid' takes for :day-styles, cells
from `jetpacs-month-day-style'.  Nil for no styles."
  (and styles (jetpacs--day-styles->map styles)))

(cl-defun jetpacs-month-grid (month &key marks day-styles selected min-month max-month
                                    min-date max-date disabled-weekdays
                                    range-start range-end
                                    on-day-tap on-month-change children)
  "A month grid for MONTH, a `YYYY-MM' string (SPEC §17.5).
MARKS is an alist of (YYYY-MM-DD . mark) from `jetpacs-month-mark'.
DAY-STYLES is an alist of (YYYY-MM-DD . style) values from
`jetpacs-month-day-style'; a style changes that day's background and
foreground without selecting it.  SELECTED is a YYYY-MM-DD date;
MIN-MONTH/MAX-MONTH are `YYYY-MM' bounds (min not after max).

MIN-DATE/MAX-DATE and DISABLED-WEEKDAYS (0..6 integers, 0 = Sunday) are
the DAY-level bounds: an excluded day renders disabled and never
dispatches ON-DAY-TAP, while the month bounds keep gating only the
arrows.  RANGE-START/RANGE-END shade the inclusive span with rounded
end caps — both-or-neither, start not after end, mutually exclusive
with SELECTED; ON-DAY-TAP still dispatches each tapped day, so Emacs
builds the range and re-pushes.

MONTH, SELECTED, the range, the bounds, MARKS and DAY-STYLES may each be
a `jetpacs-ref' (SPEC 13.8.3): the member is then resolved from the
surface data document, where `jetpacs-month-marks' and
`jetpacs-month-day-styles' build the objects, and a cross-member rule
that needs the value is the Companion's to apply at materialization."
  (jetpacs--check-year-month month ":month")
  (when selected (jetpacs--check-date selected))
  (when min-month (jetpacs--check-year-month min-month ":min_month"))
  (when max-month (jetpacs--check-year-month max-month ":max_month"))
  (when (and (jetpacs--literal min-month) (jetpacs--literal max-month)
             (string> min-month max-month))
    (error "jetpacs-month-grid: :min-month must not follow :max-month (SPEC 17.5)"))
  (when min-date (jetpacs--check-date min-date))
  (when max-date (jetpacs--check-date max-date))
  (when (and (jetpacs--literal min-date) (jetpacs--literal max-date)
             (string> min-date max-date))
    (error "jetpacs-month-grid: :min-date must not follow :max-date (SPEC 17.5)"))
  (when disabled-weekdays
    (unless (and (listp disabled-weekdays)
                 (cl-every (lambda (d) (and (integerp d) (<= 0 d 6)))
                           disabled-weekdays)
                 (= (length disabled-weekdays)
                    (length (cl-remove-duplicates disabled-weekdays))))
      (error "jetpacs-month-grid: :disabled-weekdays must be distinct integers 0..6 (SPEC 17.5)"))
    (setq disabled-weekdays (vconcat disabled-weekdays)))
  (when (or range-start range-end)
    (unless (and range-start range-end)
      (error "jetpacs-month-grid: :range-start and :range-end come together (SPEC 17.5)"))
    ;; Bound, the document decides which of :selected and the range
    ;; materializes (SPEC 13.8.3); the exclusion holds between literals.
    (when (and selected (jetpacs--literal selected)
               (jetpacs--literal range-start) (jetpacs--literal range-end))
      (error "jetpacs-month-grid: a range is mutually exclusive with :selected (SPEC 17.5)"))
    (jetpacs--check-date range-start)
    (jetpacs--check-date range-end)
    (when (and (jetpacs--literal range-start) (jetpacs--literal range-end)
               (string> range-start range-end))
      (error "jetpacs-month-grid: :range-start must not follow :range-end (SPEC 17.5)")))
  (when on-day-tap (jetpacs-check-descriptor on-day-tap ":on-day-tap"))
  (when on-month-change (jetpacs-check-descriptor on-month-change ":on-month-change"))
  (jetpacs-make-node "month_grid"
                 :month month
                 :marks (if (jetpacs-ref-p marks) marks
                          (jetpacs-month-marks marks))
                 :day_styles (if (jetpacs-ref-p day-styles) day-styles
                               (jetpacs-month-day-styles day-styles))
                 :selected selected :min_month min-month :max_month max-month
                 :min_date min-date :max_date max-date
                 :disabled_weekdays disabled-weekdays
                 :range_start range-start :range_end range-end
                 :on_day_tap on-day-tap :on_month_change on-month-change
                 :children (and children (vconcat children))))

;;;; Scaffold + application chrome (§17.6)

(cl-defun jetpacs-snackbar-action (label on-tap)
  "A scaffold snackbar action {label, on_tap} (SPEC §17.6)."
  (jetpacs-require-string label ":label")
  (jetpacs-check-descriptor on-tap ":on-tap")
  (jetpacs-make-node nil :label label :on_tap on-tap))

(defun jetpacs--check-snackbar-action (v)
  "Signal unless V is a scaffold snackbar_action {label, on_tap} (§17.6)."
  (unless (and (consp v) (keywordp (car v))
               (stringp (plist-get v :label))
               (plist-member v :on_tap))
    (error "jetpacs-scaffold: :snackbar-action must be {label, on_tap} (use jetpacs-snackbar-action), got %S" v))
  (jetpacs-check-descriptor (plist-get v :on_tap) ":on_tap")
  v)

(defconst jetpacs--top-bar-styles
  '("small" "center" "medium" "large"
    "medium_flexible" "large_flexible" "two_rows"))
(defconst jetpacs--toolbar-orientations '("horizontal" "vertical"))
(defconst jetpacs--toolbar-placements
  '("bottom_center" "bottom_start" "bottom_end" "center_start" "center_end"))
(defconst jetpacs--toolbar-exit-directions '("bottom" "top" "start" "end"))
(defconst jetpacs--scroll-behaviors
  '("pinned" "enter_always" "exit_until_collapsed"))
(defconst jetpacs--refresh-indicators '("default" "loading" "none"))
(defconst jetpacs--snackbar-durations '("short" "long" "indefinite"))

(cl-defun jetpacs-scaffold (&key top-bar body bottom-bar fab floating-toolbar
                                 drawer snackbar snackbar-action on-refresh
                                 on-back top-bar-style top-bar-subtitle scroll-behavior
                                 floating-toolbar-orientation
                                 floating-toolbar-expanded
                                 floating-toolbar-placement
                                 floating-toolbar-fab
                                 floating-toolbar-scroll
                                 floating-toolbar-exit-direction
                                 refresh-indicator is-refreshing
                                 snackbar-duration snackbar-dismiss
                                 snackbar-max-lines
                                 sheet sheet-peek-height sheet-state
                                 on-sheet-change fab-hide-on-scroll
                                 drawer-variant bottom-bar-behavior
                                 fab-position
                                 top-bar-expanded top-bar-collapsed-height
                                 top-bar-expanded-height top-bar-centered
                                 snackbar-content rail)
  "A scaffold (application chrome) node (SPEC §17.6).
TOP-BAR/BODY/BOTTOM-BAR/FAB/FLOATING-TOOLBAR/DRAWER are Nodes; SNACKBAR a
string; SNACKBAR-ACTION a `jetpacs-snackbar-action'; ON-REFRESH a descriptor.
ON-BACK is the descriptor the platform back gesture dispatches while the
top bar draws no back arrow (SPEC 17.6, amendment #200): a top-level
destination wearing the drawer's menu button that still returns to the
screen below it.
RAIL is a Node laid on the START edge beside the whole chrome — author a
`jetpacs-navigation-rail' there when the SPEC 20.1.1 window class is wide,
and the same items in BOTTOM-BAR when it is compact; the two slots are the
NavigationSuiteScaffold swap with the choice in your own hands.

REFRESH-INDICATOR (default, loading, none) fills the pull-to-refresh
indicator slot; IS-REFRESHING is the authored spinner state — Emacs as
the ViewModel — replacing the optimistic self-clearing local flag; both
need ON-REFRESH.  SNACKBAR-DURATION (short, long, indefinite) and
SNACKBAR-DISMISS (the trailing X, implied by indefinite) shape the
snackbar's stay; SNACKBAR-MAX-LINES clamps its visible message while a
screen reader still hears the whole string.  SNACKBAR-CONTENT, a Node,
replaces the whole drawn snackbar face while the host keeps M3's
animation, timing and dismissal — SNACKBAR stays the message and the
accessible text, so repeat it inside the face; the face's own buttons
dispatch ordinary actions.

SHEET is the bottom-sheet slot, a Node.  With SHEET-PEEK-HEIGHT it is
the PERSISTENT BottomSheetScaffold form, resting at its peek over the
chrome; without, it is MODAL, shown while SHEET-STATE (hidden, partial,
expanded) says so.  SHEET-STATE is authored presentation state exactly
like a tooltip's :shown — a user dismissal dispatches ON-SHEET-CHANGE
with the new state and holds locally until the authored value changes,
so a re-push cannot slam the sheet back open under the finger.

TOP-BAR-STYLE asks for a REAL M3 TopAppBar around TOP-BAR — small,
center(-aligned), medium, large, medium_flexible, large_flexible or
two_rows — instead of the plain status-bar-padded row the Companion draws
when it is absent.  Omitting it is exactly today's rendering, which is why
every existing caller is untouched.

The flexible styles take TOP-BAR-SUBTITLE and TOP-BAR-CENTERED (title and
subtitle centered), and fold from TOP-BAR-EXPANDED-HEIGHT down to
TOP-BAR-COLLAPSED-HEIGHT (dp; omit either for the M3 per-style default).
A two_rows bar additionally swaps TOP-BAR-EXPANDED — a second Node shown
while expanded — for the plain TOP-BAR as it folds, so an
expanded/collapsed content swap needs no collapse fraction on the wire.

SCROLL-BEHAVIOR (pinned, enter_always, exit_until_collapsed) needs
TOP-BAR-STYLE: it is the M3 behavior the bar and the body's nested scroll
share, and there is no bar to attach it to otherwise.  TOP-BAR-SUBTITLE is
the second line M3 draws under the title.

FLOATING-TOOLBAR-ORIENTATION turns the FLOATING-TOOLBAR slot into a REAL M3
floating toolbar — a rounded pill that floats OVER the body — instead of the
full-width band above the bottom bar the Companion draws when it is absent.
PLACEMENT positions that pill, EXPANDED (default true) collapses it to its
leading content, FAB is a node attached to the pill's end, and SCROLL with
EXIT-DIRECTION lets it slide away as the body scrolls."
  (dolist (pair (list (cons ":top-bar" top-bar) (cons ":body" body)
                      (cons ":bottom-bar" bottom-bar) (cons ":fab" fab)
                      (cons ":floating-toolbar" floating-toolbar)
                      (cons ":drawer" drawer)))
    (when (and (cdr pair) (not (jetpacs-root-node-p (cdr pair))))
      (error "jetpacs-scaffold: %s must be a node, got %S" (car pair) (cdr pair))))
  (when snackbar (jetpacs-require-string snackbar ":snackbar"))
  (when snackbar-action (jetpacs--check-snackbar-action snackbar-action))
  (when on-refresh (jetpacs-check-descriptor on-refresh ":on-refresh"))
  (when on-back (jetpacs-check-descriptor on-back ":on-back"))
  (when refresh-indicator
    (setq refresh-indicator (jetpacs-check-enum refresh-indicator
                                                 jetpacs--refresh-indicators
                                                 ":refresh-indicator"))
    (unless on-refresh
      (error "jetpacs-scaffold: :refresh-indicator needs :on-refresh (SPEC 17.6)")))
  (when is-refreshing
    (jetpacs-check-bool is-refreshing ":is-refreshing")
    (unless on-refresh
      (error "jetpacs-scaffold: :is-refreshing needs :on-refresh (SPEC 17.6)")))
  (when snackbar-duration
    (setq snackbar-duration (jetpacs-check-enum snackbar-duration
                                                 jetpacs--snackbar-durations
                                                 ":snackbar-duration")))
  (when snackbar-dismiss
    (jetpacs-check-bool snackbar-dismiss ":snackbar-dismiss"))
  (when snackbar-max-lines
    (jetpacs-check-integer snackbar-max-lines ":snackbar-max-lines" 1 nil))
  (when (and rail (not (jetpacs-root-node-p rail)))
    (error "jetpacs-scaffold: :rail must be a node, got %S" rail))
  (when snackbar-content
    (unless (jetpacs-root-node-p snackbar-content)
      (error "jetpacs-scaffold: :snackbar-content must be a node, got %S"
             snackbar-content))
    (unless snackbar
      (error "jetpacs-scaffold: :snackbar-content needs :snackbar — the string stays the message and the accessible text (SPEC 17.6)")))
  (when (and sheet (not (jetpacs-root-node-p sheet)))
    (error "jetpacs-scaffold: :sheet must be a node, got %S" sheet))
  (when sheet-peek-height
    (unless sheet
      (error "jetpacs-scaffold: :sheet-peek-height styles a sheet it does not author (SPEC 17.6)"))
    (jetpacs--check-number sheet-peek-height ":sheet-peek-height" 1 nil))
  (when sheet-state
    (unless sheet
      (error "jetpacs-scaffold: :sheet-state styles a sheet it does not author (SPEC 17.6)"))
    (setq sheet-state (jetpacs-check-enum sheet-state
                                           '("hidden" "partial" "expanded")
                                           ":sheet-state")))
  (when on-sheet-change
    (jetpacs-check-descriptor on-sheet-change ":on-sheet-change"))
  (when fab-hide-on-scroll
    (jetpacs-check-bool fab-hide-on-scroll ":fab-hide-on-scroll")
    (unless fab
      (error "jetpacs-scaffold: :fab-hide-on-scroll styles a fab it does not author (SPEC 17.6)")))
  (when drawer-variant
    (setq drawer-variant (jetpacs-check-enum drawer-variant
                                              '("modal" "dismissible" "permanent")
                                              ":drawer-variant"))
    (unless drawer
      (error "jetpacs-scaffold: :drawer-variant styles a drawer it does not author (SPEC 17.6)")))
  (when bottom-bar-behavior
    (setq bottom-bar-behavior (jetpacs-check-enum bottom-bar-behavior
                                                   '("pinned" "exit_always")
                                                   ":bottom-bar-behavior"))
    (unless bottom-bar
      (error "jetpacs-scaffold: :bottom-bar-behavior styles a bar it does not author (SPEC 17.6)")))
  (when fab-position
    (setq fab-position (jetpacs-check-enum fab-position
                                            '("end" "end_overlay" "center")
                                            ":fab-position")))
  (when top-bar-style
    (setq top-bar-style (jetpacs-check-enum top-bar-style
                                             jetpacs--top-bar-styles
                                             ":top-bar-style")))
  (when top-bar-subtitle
    (jetpacs-require-string top-bar-subtitle ":top-bar-subtitle"))
  (when top-bar-expanded
    (unless (jetpacs-root-node-p top-bar-expanded)
      (error "jetpacs-scaffold: :top-bar-expanded must be a node, got %S"
             top-bar-expanded))
    (unless (equal top-bar-style "two_rows")
      (error "jetpacs-scaffold: :top-bar-expanded needs :top-bar-style two_rows (SPEC 17.6)")))
  (when top-bar-collapsed-height
    (jetpacs--check-number top-bar-collapsed-height ":top-bar-collapsed-height" 0 nil)
    (unless top-bar-style
      (error "jetpacs-scaffold: :top-bar-collapsed-height needs :top-bar-style (SPEC 17.6)")))
  (when top-bar-expanded-height
    (jetpacs--check-number top-bar-expanded-height ":top-bar-expanded-height" 0 nil)
    (unless top-bar-style
      (error "jetpacs-scaffold: :top-bar-expanded-height needs :top-bar-style (SPEC 17.6)")))
  (when top-bar-centered
    (jetpacs-check-bool top-bar-centered ":top-bar-centered"))
  (when scroll-behavior
    (setq scroll-behavior (jetpacs-check-enum scroll-behavior
                                               jetpacs--scroll-behaviors
                                               ":scroll-behavior"))
    (unless top-bar-style
      (error "jetpacs-scaffold: :scroll-behavior needs :top-bar-style (SPEC 17.6)")))
  (when floating-toolbar-orientation
    (setq floating-toolbar-orientation
          (jetpacs-check-enum floating-toolbar-orientation
                               jetpacs--toolbar-orientations
                               ":floating-toolbar-orientation"))
    (unless floating-toolbar
      (error "jetpacs-scaffold: :floating-toolbar-orientation styles a toolbar it does not author (SPEC 17.6)")))
  (when floating-toolbar-expanded
    (jetpacs-check-bool floating-toolbar-expanded ":floating-toolbar-expanded"))
  (when floating-toolbar-placement
    (setq floating-toolbar-placement
          (jetpacs-check-enum floating-toolbar-placement
                               jetpacs--toolbar-placements
                               ":floating-toolbar-placement")))
  (when floating-toolbar-scroll
    (jetpacs-check-bool floating-toolbar-scroll ":floating-toolbar-scroll"))
  (when floating-toolbar-exit-direction
    (setq floating-toolbar-exit-direction
          (jetpacs-check-enum floating-toolbar-exit-direction
                               jetpacs--toolbar-exit-directions
                               ":floating-toolbar-exit-direction")))
  (when (and floating-toolbar-fab (not (jetpacs-root-node-p floating-toolbar-fab)))
    (error "jetpacs-scaffold: :floating-toolbar-fab must be a node, got %S"
           floating-toolbar-fab))
  (jetpacs-make-node "scaffold"
                 :floating_toolbar_orientation floating-toolbar-orientation
                 :floating_toolbar_expanded floating-toolbar-expanded
                 :floating_toolbar_placement floating-toolbar-placement
                 :floating_toolbar_fab floating-toolbar-fab
                 :floating_toolbar_scroll floating-toolbar-scroll
                 :floating_toolbar_exit_direction floating-toolbar-exit-direction
                 :top_bar top-bar :body body :bottom_bar bottom-bar
                 :fab fab :floating_toolbar floating-toolbar :drawer drawer
                 :snackbar snackbar :snackbar_action snackbar-action
                 :snackbar_duration snackbar-duration
                 :snackbar_dismiss snackbar-dismiss
                 :snackbar_max_lines snackbar-max-lines
                 :snackbar_content snackbar-content
                 :rail rail
                 :on_refresh on-refresh
                 :on_back on-back
                 :refresh_indicator refresh-indicator
                 :is_refreshing is-refreshing
                 :sheet sheet :sheet_peek_height sheet-peek-height
                 :sheet_state sheet-state :on_sheet_change on-sheet-change
                 :fab_hide_on_scroll fab-hide-on-scroll
                 :drawer_variant drawer-variant
                 :bottom_bar_behavior bottom-bar-behavior
                 :fab_position fab-position
                 :top_bar_style top-bar-style
                 :top_bar_subtitle top-bar-subtitle
                 :top_bar_expanded top-bar-expanded
                 :top_bar_collapsed_height top-bar-collapsed-height
                 :top_bar_expanded_height top-bar-expanded-height
                 :top_bar_centered top-bar-centered
                 :scroll_behavior scroll-behavior))

;;;; SurfaceSpec shapes (§13.4)
;;
;; These wrap a node tree into the SurfaceSpec a caller hands to
;; `ebp-client-surface-update'.  An `app:*' single-root surface is just the
;; root node itself; the wrappers cover multi-view app, notification, widget,
;; and the deliberately node-less Quick Settings tile variant.

(defun jetpacs-multi-view (views initial-view)
  "An `app:*' multi-view SurfaceSpec {views, initial_view} (SPEC §13.4).
VIEWS is a non-empty alist of (VIEW-ID . root-node) with §4.4-identifier ids;
INITIAL-VIEW MUST name an existing view."
  (unless views (error "jetpacs-multi-view: views must be non-empty (SPEC 13.4)"))
  (jetpacs-check-identifier initial-view ":initial-view")
  (let ((h (make-hash-table :test 'equal)) (ids '()))
    (dolist (cell views)
      (let ((id (car cell)))
        (jetpacs-check-identifier id "view id")
        (unless (jetpacs-root-node-p (cdr cell))
          (error "jetpacs-multi-view: view %S value must be a root node" id))
        (when (gethash id h)
          (error "jetpacs-multi-view: duplicate view id %S" id))
        (puthash id (cdr cell) h)
        (push id ids)))
    (unless (member initial-view ids)
      (error "jetpacs-multi-view: initial_view %S names no existing view (SPEC 13.4)" initial-view))
    (jetpacs-make-node nil :views h :initial_view initial-view)))

(cl-defun jetpacs-notification-surface (body &key meta)
  "A `notification:*' SurfaceSpec {body, meta?} (SPEC §13.4; META is §18.5).
BODY is a Node."
  (unless (jetpacs-root-node-p body)
    (error "jetpacs-notification-surface: BODY must be a root node, got %S" body))
  (jetpacs-make-node nil :body body :meta meta))

(cl-defun jetpacs-notification-action
    (label on-tap &key icon dismiss input)
  "Build a reusable Section 18.5 notification action.
LABEL is the user-visible text and ON-TAP must be a remote action descriptor.
ICON is an optional identifier.  DISMISS is `t' or `:json-false' and only
takes effect after safe admission.  INPUT is an optional `(:hint S :key ID)'
inline-reply description.  Context-less actions cannot capture fields."
  (jetpacs--check-notification-action
   (jetpacs-make-node nil :label label :on_tap on-tap :icon icon
                      :dismiss dismiss :input input)
   "notification action"))

(cl-defun jetpacs-widget-size-variant (min-width min-height body)
  "An adaptive widget body eligible at MIN-WIDTH by MIN-HEIGHT dp (SPEC §13.4)."
  (jetpacs--check-number min-width ":min-width" 0 nil)
  (jetpacs--check-number min-height ":min-height" 0 nil)
  (unless (jetpacs-root-node-p body)
    (error "jetpacs-widget-size-variant: BODY must be a root node, got %S" body))
  (jetpacs-make-node nil :min_width min-width :min_height min-height :body body))

(cl-defun jetpacs-widget-surface (title body &key empty header-action size-variants)
  "Build a complete `widget:*' SurfaceSpec wrapper (SPEC §13.4).

TITLE is a string; BODY and EMPTY are Nodes; HEADER-ACTION is a descriptor.
SIZE-VARIANTS is an authored-order list or vector of at most eight
`jetpacs-widget-size-variant' objects; the first eligible variant wins."
  (jetpacs-require-string title ":title")
  (unless (jetpacs-root-node-p body)
    (error "jetpacs-widget-surface: BODY must be a root node, got %S" body))
  (when (and empty (not (jetpacs-root-node-p empty)))
    (error "jetpacs-widget-surface: :empty must be a root node, got %S" empty))
  (when header-action (jetpacs-check-descriptor header-action ":header-action"))
  (let ((variants
         (cond
          ((null size-variants) nil)
          ((vectorp size-variants) size-variants)
          ((listp size-variants) (vconcat size-variants))
          (t (error "jetpacs-widget-surface: :size-variants must be a list or vector")))))
    (when (> (length variants) jetpacs-max-widget-size-variants)
      (error "jetpacs-widget-surface: at most %d size variants are allowed"
             jetpacs-max-widget-size-variants))
    (dotimes (index (length variants))
      (let ((variant (aref variants index)))
        (unless (and (jetpacs-node-p variant)
                     (plist-member variant :min_width)
                     (plist-member variant :min_height)
                     (jetpacs-root-node-p (plist-get variant :body)))
          (error "jetpacs-widget-surface: size variant %d is malformed" index))))
    (jetpacs-make-node nil :title title :body body :empty empty
                       :header_action header-action :size_variants variants)))

(cl-defun jetpacs-tile-surface (label &key icon subtitle active on-tap)
  "A `tile:*' SurfaceSpec (SPEC 13.4).
LABEL and optional SUBTITLE are strings.  ICON, when present, is an EBP
identifier.  ACTIVE is `t' or `:json-false'; nil omits the member and therefore
uses the receiver default.  ON-TAP is a context-less ActionDescriptor.  The
returned plist is the actual node-less wire IR; this function does not create
a parallel tile model."
  (jetpacs-require-string label ":label")
  (when icon (jetpacs-check-identifier icon ":icon"))
  (when subtitle (jetpacs-require-string subtitle ":subtitle"))
  (when active (jetpacs-check-bool active ":active"))
  (when on-tap
    (jetpacs--check-contextless-descriptor on-tap ":on-tap" '("tile")))
  (jetpacs-make-node nil
                     :label label :icon icon :subtitle subtitle
                     :active active :on_tap on-tap))

;;;; Hypertext block sequences

(defun jetpacs-hypertext (&rest nodes)
  "A hypertext block sequence: a vector of root NODES.
Each element MUST be a root node (has `:t').  Accepts nodes as `&rest' or
as a single list."
  (let ((kids (jetpacs--as-children nodes)))
    (mapc (lambda (n)
            (unless (jetpacs-root-node-p n)
              (error "jetpacs-hypertext: each element must be a root node, got %S" n)))
          kids)
    kids))

;;;; Target-profile gating (§16.2 / §10.2)
;;
;; §16.2: Emacs MUST NOT emit a node type absent from the applicable
;; target's advertised `surface_profiles.<target>.node_types'.  The
;; AUTHORITATIVE set for a connection is its welcome; the defconsts below
;; are the reference companion's advertised sets, for offline building.

(defconst jetpacs-content-node-types
  '("rich_text" "icon" "badge" "image" "section_header" "empty_state"
    "progress" "date_stamp" "tooltip")
  "The §17.2 content node types shared by the reference app and dialog profiles.")

(defconst jetpacs-input-node-types
  '("icon_button" "chip" "menu" "checkbox" "switch"
    "enum_list" "slider" "date_button" "time_button"
    "navigation_rail" "search_bar" "dropdown" "segmented_button")
  "The §17.4 input node types shared by the reference app and dialog profiles.")

(defconst jetpacs-layout-node-types
  '("flow_row" "surface" "lazy_column" "card" "collapsible"
    "reorderable_list" "tabs" "tab_selector" "table" "pane_scaffold"
    "carousel" "button_group"
    "lazy_grid" "variant_host")
  "The §17.3 non-core layout node types (reference app profile).")

(defconst jetpacs-viz-node-types '("chart" "canvas" "month_grid")
  "The §17.5 visualization node types (reference app profile).")

(defconst jetpacs-app-node-types
  (append '("text" "row" "column" "box" "spacer" "divider" "button"
            "text_input" "scaffold" "editor")
          jetpacs-content-node-types jetpacs-input-node-types
          jetpacs-layout-node-types jetpacs-viz-node-types)
  "The reference companion's advertised `app' node_types (§10.2/§16.2).
The AUTHORITATIVE set for a connection is its welcome `surface_profiles'.")

(defconst jetpacs-dialog-node-types
  (append '("text" "row" "column" "box" "spacer" "divider" "button" "text_input"
            "editor" "surface" "flow_row" "card" "collapsible" "button_group"
            "tabs" "tab_selector")
          jetpacs-content-node-types jetpacs-input-node-types)
  "The implementation-neutral reference `dialog' node types.
`surface' is in the set because `shape' and `elevation' live on exactly
one node and BasicAlertDialog's whole subject is the CALLER-supplied
Surface — without it a dialog spec could never carry its own container.
`editor' is in the set because JC-4b added it to the Companion's
`DIALOG_NODE_TYPES' (NodeSupport.kt) so a dialog could host the capf
picker.  This constant is the REFERENCE union used by
`jetpacs-check-profile'; the runtime SPEC 16.2 gate reads the live
welcome instead (`jetpacs-node-advertised-p'), which is why the picker
worked on device while this constant disagreed.")

(defconst jetpacs-notification-node-types
  '("text" "row" "column" "box" "spacer" "divider")
  "The reference companion's advertised `notification' node_types (6).")

(defconst jetpacs-widget-node-types
  '("text" "icon" "row" "column" "box" "surface" "lazy_column" "spacer"
    "divider" "card" "button" "icon_button" "badge" "section_header"
    "empty_state")
  "The reference companion's conservative Glance `widget' node types (15).")

(defconst jetpacs--opaque-members '(:args :meta :value :bind)
  "Members carrying opaque JSON data, whose object keys are application data
and NOT node-type discriminators: §14.1 action `args', §17.5 chart-point
`meta', a `dialog.submit' `value', and a §13.8.3 `bind' map of member names
to pointers.  These never contain nodes, so the node-type scan does not
descend into them.")

(defun jetpacs--check-semantics-document (tree)
  "Validate authored Semantics throughout TREE and return TREE.
This is the sender-side check that a node-local constructor cannot perform:
each collection item must fit the nearest authored collection ancestor.
Unknown Semantics members remain rejected for the current authoring API, and
opaque application data is never interpreted as Nodes."
  (cl-labels
      ((walk
        (value collections)
        (cond
         ((vectorp value)
          (mapc (lambda (child) (walk child collections)) value))
         ((hash-table-p value)
          (maphash (lambda (_key child) (walk child collections)) value))
         ((and (consp value) (keywordp (car value)))
          (let* ((typed (stringp (plist-get value :t)))
                 (has-semantics (and typed (plist-member value :semantics)))
                 (semantics (and has-semantics
                                 (plist-get value :semantics)))
                 collection)
            (when has-semantics
              (jetpacs--check-semantics-object semantics)
              (setq collection (plist-get semantics :collection))
              (when-let* ((item (plist-get semantics :collection_item)))
                (unless collections
                  (error "jetpacs: semantic collection_item requires an authored collection ancestor (SPEC 16.5.1)"))
                (let ((ancestor (car collections)))
                  (when (> (+ (plist-get item :row_index)
                              (plist-get item :row_span))
                           (plist-get ancestor :row_count))
                    (error "jetpacs: semantic collection_item row range exceeds its nearest collection ancestor (SPEC 16.5.1)"))
                  (when (> (+ (plist-get item :column_index)
                              (plist-get item :column_span))
                           (plist-get ancestor :column_count))
                    (error "jetpacs: semantic collection_item column range exceeds its nearest collection ancestor (SPEC 16.5.1)")))))
            (let ((descendant-collections
                   (if collection (cons collection collections) collections))
                  (plist value))
              (while plist
                (let ((key (pop plist)) (child (pop plist)))
                  (unless (or (eq key :semantics)
                              (memq key jetpacs--opaque-members))
                    (walk child descendant-collections)))))))
         ((consp value)
          (walk (car value) collections)
          (walk (cdr value) collections)))))
    (walk tree nil))
  tree)

(define-error 'jetpacs-duplicate-node-id
  "Duplicate node id in one document (SPEC 16.1)")

(define-error 'jetpacs-duplicate-node-key
  "Duplicate sibling node key in one document (SPEC 16.1)")

(defvar jetpacs-node-id-claims nil
  "Document-wide table of claimed node ids, or nil outside a document build.
SPEC 16.1 makes an authored node `id' unique across the COMPLETE surface
document, and `jetpacs-chrome--build' composes N independently-built
screen subtrees into ONE multi_view.  Whatever performs that composition
binds this (the shell binds it around every root build); minters call
`jetpacs-claim-node-id'.  Outside a binding the claim is the identity
function, so a single-subtree render emits byte-identical ids to before
— which is what keeps live SPEC 13.6 input drafts and device-local fold
state attached.")

(defun jetpacs--suffixed-id (base n)
  "BASE with suffix -N, truncated so the result is a SPEC 4.4 identifier.
`jetpacs-wire-id' can already return exactly 128 chars, so appending
without truncating would produce an id `jetpacs-check-identifier'
rejects — costing the screen at build time."
  (let ((suffix (format "-%d" n)))
    (concat (substring base 0 (min (length base) (- 128 (length suffix))))
            suffix)))

(defun jetpacs-claim-node-id (base)
  "Claim BASE as a node id in the current document; return the id to emit.
BASE when free, else BASE with the lowest free `-N' suffix.  The FIRST
claimant keeps the stable id — so its draft and fold state survive — and
only the DUPLICATE moves; SPEC 16.1 answers a duplicate with `1201' for
the entire update, so the alternative is losing the whole surface.
Identity outside a `jetpacs-node-id-claims' binding."
  (if (null jetpacs-node-id-claims)
      base
    (let ((n (gethash base jetpacs-node-id-claims)))
      (if (null n)
          (progn (puthash base 1 jetpacs-node-id-claims) base)
        ;; A SEEDED or synthesized name stores t, not a count; a real
        ;; base equal to one would otherwise reach
        ;; (format "%s-%d" base t) and signal.
        (let* ((n (if (integerp n) n 1))
               (try (jetpacs--suffixed-id base n)))
          (while (gethash try jetpacs-node-id-claims)
            (setq n (1+ n) try (jetpacs--suffixed-id base n)))
          (puthash base (1+ n) jetpacs-node-id-claims)
          (puthash try t jetpacs-node-id-claims)
          try)))))

(defun jetpacs-claimed-node-id (base)
  "The id BASE actually emitted under in this document, when knowable.
BASE itself when it was claimed (the first claimant keeps the stable
name) or when no document build is in flight; nil when BASE was never
claimed.  `:reset-input-ids' MUST be resolved through this — passing an
authored base the claim table suffixed would 1201 the push."
  (if (null jetpacs-node-id-claims)
      base
    (and (gethash base jetpacs-node-id-claims) base)))

(defun jetpacs-collect-node-ids (value acc)
  "Accumulate every TYPED node's `:id' in VALUE into ACC (a list).
Only plists carrying a string `:t' contribute: a `trigger.fire' builtin
descriptor also has an `:id' (`jetpacs-trigger-fire') and it is a
trigger identity, not a node identity — the Companion reads `id' only
inside its node walk, so collecting descriptor ids here would
false-positive.  Same `jetpacs--opaque-members' discipline as
`jetpacs--collect-node-types'; alist cells (a multi_view's views)
descend through their cdr."
  (cond
   ((vectorp value)
    (let ((a acc))
      (mapc (lambda (v) (setq a (jetpacs-collect-node-ids v a))) value) a))
   ((hash-table-p value)
    (let ((a acc))
      (maphash (lambda (_k v) (setq a (jetpacs-collect-node-ids v a)))
               value)
      a))
   ((and (consp value) (keywordp (car value)))
    (let ((p value) (a acc)
          (typed (stringp (plist-get value :t))))
      (while p
        (let ((k (pop p)) (v (pop p)))
          (when (and typed (eq k :id) (stringp v)) (push v a))
          (unless (memq k jetpacs--opaque-members)
            (setq a (jetpacs-collect-node-ids v a)))))
      a))
   ((consp value)
    (let ((a (jetpacs-collect-node-ids (car value) acc)))
      (jetpacs-collect-node-ids (cdr value) a)))
   (t acc)))

(defun jetpacs--collect-node-types (value acc)
  "Accumulate every node-type `:t' discriminator in VALUE into ACC (a list).
Descends into node/vector/hash/list structure but NOT into opaque data
members (`jetpacs--opaque-members'), so a data key literally named \"t\"
inside `args'/`meta'/`value' is never mistaken for a node type."
  (cond
   ((vectorp value)
    (let ((a acc))
      (mapc (lambda (v) (setq a (jetpacs--collect-node-types v a))) value) a))
   ((hash-table-p value)
    (let ((a acc))
      (maphash (lambda (_k v) (setq a (jetpacs--collect-node-types v a))) value) a))
   ((and (consp value) (keywordp (car value)))        ; a node / sub-spec plist
    (let ((p value) (a acc))
      (while p
        (let ((k (pop p)) (v (pop p)))
          (when (eq k :t) (push v a))
          (unless (memq k jetpacs--opaque-members)
            (setq a (jetpacs--collect-node-types v a)))))
      a))
   ((consp value)                                     ; a bare list of nodes
    (let ((a acc))
      (dolist (n value) (setq a (jetpacs--collect-node-types n a))) a))
   (t acc)))

(defun jetpacs-check-node-types (tree allowed &optional what)
  "Signal if TREE uses a node type not in ALLOWED (a list of type strings) (§16.2).
TREE is a node, a hypertext vector, or a SurfaceSpec; the whole subtree is
scanned.  WHAT names the target for the message.  Returns TREE.  For a live
connection, pass that connection's advertised
`surface_profiles.<target>.node_types' as ALLOWED."
  (dolist (ty (delete-dups (jetpacs--collect-node-types tree '())))
    (unless (member ty allowed)
      (error "jetpacs: node type %S is not advertised for %s (SPEC 16.2)"
             ty (or what "this target"))))
  tree)

(defun jetpacs-check-profile (tree profile)
  "Signal if TREE uses a type outside the reference PROFILE's node set (§16.2).
PROFILE is `app', `dialog', `notification', or `widget'.  For a connection,
prefer `jetpacs-check-node-types' with that connection's advertised set."
  (jetpacs-check-node-types
   tree
   (pcase profile
     ('app (append jetpacs-app-node-types
                   (jetpacs-renderer-target-node-types 'app)))
     ('dialog (append jetpacs-dialog-node-types
                      (jetpacs-renderer-target-node-types 'dialog)))
     ('notification
      (append jetpacs-notification-node-types
              (jetpacs-renderer-target-node-types 'notification)))
     ('widget
      (append jetpacs-widget-node-types
              (jetpacs-renderer-target-node-types 'widget)))
     (_ (error "jetpacs-check-profile: unknown profile %S (want app/dialog/notification/widget)" profile)))
   (symbol-name profile)))

(provide 'jetpacs-widgets)
;;; jetpacs-widgets.el ends here
