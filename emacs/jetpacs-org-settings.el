;;; jetpacs-org-settings.el --- The org/calendar settings sections + seeding -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; The ratified settings relocation (docs/PLAN-jetpacs-debt-and-scaffold
;; §3, step 1 + the step-4 ruling): the schema-driven org sections a
;; downstream PKM app used to register — Org Workflow, Org Agenda, Org
;; Editing & Display, User Defaults, Calendar & Location, and the
;; reader's two Reader rows — are foundation content, because every
;; symbol in them is a built-in or foundation defcustom.  The Babel run
;; timeout joined them when the table/Babel verbs moved into the
;; foundation (jetpacs-org-table.el): the option is defined HERE so the
;; Settings screen can always resolve its row, and consumed there.
;; `jetpacs-' prefix by the 2026-08-06 naming rule: this module renders
;; companion widgets (through jetpacs-settings) and writes a floor
;; registry.
;;
;; Registration happens at LOAD, never behind an app's register gate —
;; the device/init.el curated-block rule: a queued toggle can replay
;; before any screen renders, so the sections (and the state.changed
;; handlers registration installs for their boolean switches) must
;; exist from boot.
;;
;; The one redesigned seam: `:after-set' is foundation-owned now and
;; calls `ebp-org-cache-invalidate' with NO namespace.  Dropping the
;; whole memo table is deliberately broader than the app's old
;; per-namespace bust — a settings write over org/calendar state stales
;; EVERY consumer's org-derived views, not just the writer's, and a
;; full drop is benign: the next render recomputes.
;;
;; The seeding tail is the step-4 ruling: the phone-generic half of the
;; former app-managed org-defaults.el (the inbox capture target while
;; `org-default-notes-file' is still org's stock ~/.notes, the
;; org-directory mkdir, the agenda-files fallback, the LOGBOOK drawer,
;; babel languages) seeds HERE at load, each arm guarded so a
;; customized or already-divergent value is never touched.  Capture
;; templates are NOT here — they remain a downstream app opinion in its
;; managed config subtree.  The load-time call is interactive-only: a batch
;; load must not mkdir the
;; runner's `org-directory' or pull babel language files.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'ebp-org)                      ; the memo table + ebp-org-roots
(require 'jetpacs-widgets)
(require 'jetpacs-surfaces)
(require 'jetpacs-shell)
(require 'jetpacs-chrome)
(require 'jetpacs-settings)

(defvar org-agenda-start-on-weekday)
(declare-function jetpacs-screentime-set-week-start-day "jetpacs-screentime"
                  (dow &optional from-settings))

;;;; Foundation Org options surfaced below

(defcustom jetpacs-org-babel-timeout 30
  "Seconds before a device-triggered Babel execution is abandoned.
Best-effort: the timer can't interrupt a synchronous subprocess
mid-call, but it fires between process reads and stops a runaway
block from wedging the bridge forever.  Consumed by the table/Babel
verbs (jetpacs-org-table.el); surfaced in the Org Editing & Display
section below."
  :type 'natnum :group 'jetpacs-org)

;;;; The after-set seam

(defun jetpacs-org-settings-after-set (sym value)
  "Registry `:after-set' for org/calendar-derived entries.
Org-derived views are memoised (`ebp-org-with-cache'), so a settings
write over their inputs must drop the memo or the device keeps
rendering stale data.  No namespace on purpose: the write stales every
consumer's extractions, not just one app's, and the whole-table drop
is benign — the next render recomputes.  When `calendar-week-start-day'
changes, also synchronizes `org-agenda-start-on-weekday' and Screen Time's
weekly rollup boundaries."
  (when (and (eq sym 'calendar-week-start-day)
             (integerp value) (<= 0 value 6))
    (setq org-agenda-start-on-weekday value)
    (when (fboundp 'jetpacs-screentime-set-week-start-day)
      (jetpacs-screentime-set-week-start-day value t)))
  (ebp-org-cache-invalidate))

;;;; The sections

(defun jetpacs-org-settings-sections ()
  "The schema-driven org/calendar sections as (TITLE . ENTRIES).
The registry is the security boundary: only symbols listed here can be
modified from the wire.  Every org/calendar entry carries the
after-set memo-buster; the user-identity rows feed no memoised
extraction and stay bare.  `ebp-org-roots' and
`org-default-notes-file' are the relocation plan's two previously
unsurfaced foundation rows — the roots gate every bridge resolve, and
the notes file is where phone capture lands, so both bust the memo.

In the bundled app the Notes setting in Jetpacs Settings owns where the
notes live, so the directory and the notes file are `:standalone-only'
there; the bridge roots and the Babel timeout are `:advanced'; and
`:plain' is that app's wording (`jetpacs-settings-item')."
  (cl-flet ((org-entry (sym label &rest more)
              (append (list sym :label label
                            :after-set #'jetpacs-org-settings-after-set)
                      more))
            (bare (sym label &rest more)
              (append (list sym :label label) more)))
    (list
     (cons "Org Workflow"
           (list (org-entry 'org-directory "Org directory"
                            :standalone-only t)
                 (org-entry 'org-default-notes-file "Default notes file"
                            :standalone-only t)
                 (org-entry 'ebp-org-roots "Bridge org roots" :advanced t)
                 (org-entry 'org-log-done "Log task completion"
                            :plain '(:label "When a task is done"
                                     :summary "What to record when you mark a task done."
                                     :choices ((nil . "Nothing")
                                               (time . "The time")
                                               (note . "The time and a note"))))
                 (org-entry 'org-log-into-drawer "Log into drawer"
                            :plain '(:label "Keep task history in a drawer"
                                     :summary "Put state changes and notes in a folded drawer under the heading."
                                     :hint "Drawer name"
                                     :choices ((nil . "No")
                                               (t . "Yes, in LOGBOOK"))))
                 (org-entry 'org-archive-location "Archive location"
                            :plain '(:summary "Where archived headings go; %s stands for the file's name."))))
     (cons "Org Agenda"
           (list (org-entry 'org-agenda-span "Agenda span"
                            :plain '(:summary "How many days the agenda shows."
                                     :hint "Number of days"))
                 (org-entry 'org-deadline-warning-days
                            "Deadline warning days"
                            :plain '(:summary "How many days ahead a deadline starts to show."))
                 (org-entry 'org-extend-today-until
                            "Extend today until (hour)"
                            :plain '(:label "Day ends at"
                                     :summary "Before this hour the agenda still shows the day before."
                                     :choices ((0 . "Midnight") (1 . "1 AM")
                                               (2 . "2 AM") (3 . "3 AM")
                                               (4 . "4 AM") (5 . "5 AM")
                                               (6 . "6 AM"))))))
     (cons "Org Editing & Display"
           (list (org-entry 'org-startup-folded "Initial folding"
                            :plain '(:label "Open files folded"
                                     :summary "How much of a file shows when it opens."
                                     :choices ((nofold . "Everything")
                                               (fold . "Top headings only")
                                               (show2levels . "Two levels")
                                               (show3levels . "Three levels")
                                               ;; Org's own value is spelled so.
                                               (show4evels . "Four levels")
                                               (show4levels . "Four levels")
                                               (show5levels . "Five levels")
                                               (content . "All headings")
                                               (showeverything
                                                . "Everything, drawers too"))))
                 (org-entry 'org-startup-indented "Indent to outline level"
                            :plain '(:label "Indent text under headings"
                                     :summary "Indent each heading's text to its level; slower for big files."
                                     :choices ((nil . "Off") (t . "On"))))
                 (org-entry 'org-hide-emphasis-markers
                            "Hide emphasis markers"
                            :plain '(:label "Hide formatting marks"
                                     :summary "Hide the * / _ around bold, italic and underlined text."))
                 (org-entry 'org-return-follows-link "Enter follows links"
                            :plain '(:summary "Enter on a link opens it."))
                 ;; Plain: the timeout feeds no memoised extraction.
                 (bare 'jetpacs-org-babel-timeout "Babel run timeout (s)"
                       :advanced t)))
     (cons "User Defaults"
           (list (bare 'user-full-name "Author (Name)"
                       :plain '(:label "Your name"
                                :summary "Shown as the author of notes you export."
                                :hint "Your name"))
                 (bare 'user-mail-address "Email"
                       :plain '(:label "Your email"
                                :summary "Shown with your name on exported notes."
                                :hint "you@example.com"))))
     (cons "Calendar & Location"
           (list (org-entry 'calendar-week-start-day
                            "Week start day (0=Sun, 1=Mon)"
                            :plain '(:label "First day of the week"
                                     :summary "Calendars and the agenda start weeks on this day."
                                     :choices ((0 . "Sunday") (1 . "Monday")
                                               (2 . "Tuesday") (3 . "Wednesday")
                                               (4 . "Thursday") (5 . "Friday")
                                               (6 . "Saturday"))))
                 ;; solar.el defines both; until it loads they are unbound.
                 (org-entry 'calendar-latitude "Latitude (e.g. 40.7)"
                            :library 'solar
                            :plain '(:label "Latitude"
                                     :summary "Your location, for sunrise and sunset times; north is positive."
                                     :hint "40.7"
                                     :choices ((nil . "Not set"))))
                 (org-entry 'calendar-longitude
                            "Longitude (e.g. -74.0)"
                            :library 'solar
                            :plain '(:label "Longitude"
                                     :summary "East is positive, west negative."
                                     :hint "-74.0"
                                     :choices ((nil . "Not set"))))))
     (cons "Reader"
           (list (org-entry 'ebp-org-outline-show-deadline
                            "Deadline on headings"
                            :plain '(:summary "Outlines show each heading's deadline."))
                 (org-entry 'ebp-org-outline-show-clocked
                            "Clocked time on headings"
                            :plain '(:summary "Outlines show the time clocked on each heading.")))))))

(defconst jetpacs-org-settings--screen-sections
  '("Org Workflow" "Org Agenda" "Org Editing & Display" "Reader")
  "The sections the Org workflow screen draws instead of Emacs Settings.")

(defun jetpacs-org-settings-register ()
  "Register (or replace) every org/calendar section.
Idempotent — sections replace in place; called at this file's load so
a queued toggle replays through handlers that registration, not
rendering, installs.  The org sections proper are homed on the Org
workflow screen, beside the TODO sequences and tags."
  (dolist (section (jetpacs-org-settings-sections))
    (jetpacs-settings-register-section (car section) (cdr section)))
  (dolist (title jetpacs-org-settings--screen-sections)
    (cl-pushnew title jetpacs-settings-homed-sections :test #'equal)))

;;;; Seeding (step 4: the phone-generic org wiring)

(defun jetpacs-org-settings-seed ()
  "Seed the phone-generic org wiring, only where still at stock values.
The phone-generic content of the former app-managed org-defaults.el is
foundation-owned now.  Every arm is guarded, which also makes the call
idempotent — after one pass each guard turns false:
- capture lands in an inbox inside `org-directory', only while
  `org-default-notes-file' is still org's stock ~/.notes;
- `org-directory' must exist or that inbox can never be created;
- a device agenda needs agenda files, so an empty list falls back to
  the whole org directory;
- state changes and clocks go into LOGBOOK drawers (heading detail
  views render them as a structured section), unless the option was
  already moved off its standard value;
- the babel languages a phone run button executes, unless the language
  list was already curated — the button only appears for loaded
  languages."
  (when (equal org-default-notes-file
               (convert-standard-filename "~/.notes"))
    (setopt org-default-notes-file
            (expand-file-name "inbox.org" org-directory)))
  (make-directory org-directory t)
  (unless org-agenda-files
    (setopt org-agenda-files (list org-directory)))
  (unless (jetpacs-settings-modified-p 'org-log-into-drawer)
    (setopt org-log-into-drawer t))
  (unless (jetpacs-settings-modified-p 'org-babel-load-languages)
    (org-babel-do-load-languages
     'org-babel-load-languages
     '((emacs-lisp . t) (shell . t) (python . t)))))

;;;; The org-workflow editors (§3 step 2: TODO sequences + global tags)
;;
;; Managed-UI settings the schema registry cannot express: a LIST of
;; TODO sequences edited through a dialog, and the tag vocabulary as an
;; editable chip set.  Moved from a downstream app — every
;; symbol they manage is org's own.  The verbs register OWNERLESS at
;; load (the settings.set precedent), which is what dissolves the
;; app-era `:any-surface' dance: the editors draw on the Settings root
;; and their events arrive from whatever surface composed it (or from
;; dialog context, which carries no surface at all), and an ownerless
;; handler is gate-exempt on both.

;;;; TODO keyword helpers (pure)

(defun jetpacs-org-settings--bare-keyword (word)
  "WORD without its fast-access annotation: \"TODO(t!)\" -> \"TODO\"."
  (if (string-match "^\\([a-zA-Z0-9_-]+\\)" word)
      (match-string 1 word)
    word))

(defun jetpacs-org-settings-global-todo-keywords ()
  "Flat list of all global TODO keywords from `org-todo-keywords'.
Public: downstream task-filter chips may build from it too."
  (let ((kws nil))
    (dolist (seq (default-value 'org-todo-keywords))
      (dolist (w (cdr seq))
        (unless (string-equal w "|")
          (push (jetpacs-org-settings--bare-keyword w) kws))))
    (nreverse kws)))

(defun jetpacs-org-settings--file-todo-keywords (file)
  "Return FILE's effective TODO keywords without trusting another buffer.
File-local `#+TODO' lines are read in FILE's own visiting buffer, under
the org roots policy and the D2 IO clamp; a refused or vanished file
answers nil.  Memoised under the `org-mode' namespace."
  (when (stringp file)
    (ebp-org-with-cache 'org-mode (list 'workflow-todo-keywords file)
      (condition-case nil
          (ebp-org-with-file (_true file)
            (copy-sequence org-todo-keywords-1))
        ;; Outside the roots, gone, or unreadable: no file-local
        ;; keywords.  A bug in the visit still signals.
        ((ebp-org-refused ebp-org-unresolved ebp-org-unavailable) nil)))))

(defun jetpacs-org-settings-workflow-keywords (items)
  "Return the stable workflow keywords represented by Org ITEMS.
File-local `#+TODO' sequences come first, then the global keywords, then any
keyword an item carries that neither source declares.  ITEMS need only carry
`file' and `todo' alist fields — the shape every foundation heading
extraction answers.  Public: downstream workflow rails and group-by
controls build their keyword order from it."
  (let ((files (sort (delete-dups
                      (cl-remove-if-not
                       #'stringp
                       (mapcar (lambda (item) (alist-get 'file item)) items)))
                     #'string-lessp))
        keywords)
    (cl-labels ((add (keyword)
                  (when (and (stringp keyword)
                             (not (string-empty-p keyword))
                             (not (member keyword keywords)))
                    (setq keywords (append keywords (list keyword))))))
      (dolist (file files)
        (dolist (keyword (jetpacs-org-settings--file-todo-keywords file))
          (add keyword)))
      (dolist (keyword (jetpacs-org-settings-global-todo-keywords))
        (add keyword))
      (dolist (item items)
        (add (alist-get 'todo item))))
    keywords))

(defun jetpacs-org-settings--split-todo-sequence (seq)
  "Split `org-todo-keywords' entry SEQ into (ACTIVE . FINISHED) lists.
Keywords keep their fast-access annotations (\"TODO(t!)\").  Mirrors
org's rule for sequences without an explicit \"|\": the last keyword
is the finished state."
  (let ((words (cdr seq))
        (active nil)
        (finished nil)
        (target 'active))
    (dolist (w words)
      (if (equal w "|")
          (setq target 'finished)
        (if (eq target 'active)
            (push w active)
          (push w finished))))
    (setq active (nreverse active)
          finished (nreverse finished))
    (when (and (null finished) (not (member "|" words)))
      (setq finished (last active)
            active (butlast active)))
    (cons active finished)))

(defun jetpacs-org-settings--parse-keywords (s)
  "Comma-separated keyword string S as a clean list; nil when empty."
  (and (stringp s)
       (delq nil (mapcar (lambda (x)
                           (let ((x (string-trim x)))
                             (unless (string-empty-p x) x)))
                         (split-string s ",")))))

(defun jetpacs-org-settings--todo-keywords-apply (seqs)
  "Make SEQS the effective and persisted `org-todo-keywords'.
Live org buffers cache the keywords buffer-locally at mode init
\(`org-todo-keywords-1', `org-todo-regexp', ...), so each one is
restarted, and the whole org memo is dropped — the foundation seam's
rule: new states stale EVERY consumer's task views, not one app's.
Returns non-nil when persisting succeeded."
  (prog1 (jetpacs-settings-save-variable 'org-todo-keywords seqs)
    (dolist (buf (buffer-list))
      (with-current-buffer buf
        (when (derived-mode-p 'org-mode)
          (ignore-errors (org-mode-restart)))))
    (ebp-org-cache-invalidate)))

;;;; Tag vocabulary

(defun jetpacs-org-settings--tag-name (entry)
  "Return ENTRY's tag name, or nil for a structural tag-alist entry."
  (cond
   ((stringp entry) entry)
   ((and (consp entry) (stringp (car entry))) (car entry))))

(defun jetpacs-org-settings--tag-group-start-p (entry)
  "Return non-nil when ENTRY starts either kind of Org tag group."
  (memq (car-safe entry) '(:startgroup :startgrouptag)))

(defun jetpacs-org-settings--tag-group-end-p (entry)
  "Return non-nil when ENTRY ends either kind of Org tag group."
  (memq (car-safe entry) '(:endgroup :endgrouptag)))

(defun jetpacs-org-settings-tag-group-members (group &optional alist)
  "Return GROUP's direct members from tag ALIST.
ALIST defaults to `org-tag-persistent-alist' followed by
`org-tag-alist', the same precedence Org uses when it builds a
buffer's tag groups, so a group finds its members wherever it lives."
  (condition-case nil
      (copy-sequence
       (cdr (assoc-string group
                          (org-tag-alist-to-groups
                           (or alist
                               (append org-tag-persistent-alist
                                       org-tag-alist)))
                          t)))
    (error nil)))

(defun jetpacs-org-settings--tag-entry (name alist)
  "Return NAME's first tag entry in ALIST, preserving its fast key."
  (cl-find name alist :key #'jetpacs-org-settings--tag-name
           :test #'equal))

(defun jetpacs-org-settings--tag-group-block-name (block)
  "Return BLOCK's group tag, the name before its `:grouptags' marker."
  (let (name)
    (catch 'done
      (dolist (entry block)
        (when (eq (car-safe entry) :grouptags)
          (throw 'done name))
        (when-let* ((tag (jetpacs-org-settings--tag-name entry)))
          (unless name (setq name tag))))
      name)))

(defun jetpacs-org-settings--without-tag-group (group alist)
  "Return ALIST without any complete tag-group block named GROUP."
  (let ((rest (copy-sequence alist))
        result)
    (while rest
      (let ((entry (pop rest)))
        (if (not (jetpacs-org-settings--tag-group-start-p entry))
            (setq result (append result (list entry)))
          (let ((block (list entry))
                (depth 1))
            (while (and rest (> depth 0))
              (let ((next (pop rest)))
                (setq block (append block (list next)))
                (cond
                 ((jetpacs-org-settings--tag-group-start-p next)
                  (cl-incf depth))
                 ((jetpacs-org-settings--tag-group-end-p next)
                  (cl-decf depth)))))
            (unless (equal (jetpacs-org-settings--tag-group-block-name block)
                           group)
              (setq result (append result block)))))))
    result))

(defun jetpacs-org-settings--remove-ungrouped-tags (names alist)
  "Remove tag NAMES outside group blocks from ALIST."
  (let ((depth 0)
        result)
    (dolist (entry alist (nreverse result))
      (cond
       ((jetpacs-org-settings--tag-group-start-p entry)
        (cl-incf depth)
        (push entry result))
       ((jetpacs-org-settings--tag-group-end-p entry)
        (push entry result)
        (setq depth (max 0 (1- depth))))
       ((and (= depth 0)
             (member (jetpacs-org-settings--tag-name entry) names)))
       (t (push entry result))))))

(defun jetpacs-org-settings--group-entry (name alist)
  "Return a valid grouped tag entry for NAME, keeping ALIST's fast key."
  (let ((entry (jetpacs-org-settings--tag-entry name alist)))
    (if (and (consp entry) (stringp (car entry)))
        (copy-tree entry)
      (list name))))

(defun jetpacs-org-settings--tag-alist-with-group (group members alist)
  "Return ALIST with non-exclusive GROUP set to distinct MEMBERS.
Former members remain ordinary tags when removed from the group.  Existing
fast-selection keys and every unrelated group block survive unchanged."
  (let* ((members
          (delete-dups
           (cl-remove-if
            (lambda (member)
              (or (not (stringp member))
                  (string-empty-p member)
                  (equal member group)))
            (mapcar (lambda (member)
                      (and (stringp member) (string-trim member)))
                    members))))
         (old-members
          (jetpacs-org-settings-tag-group-members group alist))
         (without-group
          (jetpacs-org-settings--without-tag-group group alist))
         (reserved (delete-dups
                    (append (list group) old-members members)))
         (base (jetpacs-org-settings--remove-ungrouped-tags
                reserved without-group))
         (present (delq nil (mapcar #'jetpacs-org-settings--tag-name base)))
         (retired (cl-set-difference old-members members :test #'equal))
         (retired-entries
          (mapcar (lambda (name)
                    (or (jetpacs-org-settings--tag-entry name alist) name))
                  (cl-remove-if (lambda (name) (member name present))
                                retired)))
         (group-block
          (when members
            (append
             (list '(:startgrouptag)
                   (jetpacs-org-settings--group-entry group alist)
                   '(:grouptags))
             (mapcar (lambda (name)
                       (jetpacs-org-settings--group-entry name alist))
                     members)
             (list '(:endgrouptag))))))
    (append base retired-entries group-block)))

(defun jetpacs-org-settings--tag-alist-preserving-groups (tags alist)
  "Select flat TAGS in ALIST without flattening any tag-group block."
  (let ((depth 0)
        kept grouped)
    (dolist (entry alist)
      (let ((name (jetpacs-org-settings--tag-name entry)))
        (cond
         ((jetpacs-org-settings--tag-group-start-p entry)
          (cl-incf depth)
          (push entry kept))
         ((jetpacs-org-settings--tag-group-end-p entry)
          (push entry kept)
          (setq depth (max 0 (1- depth))))
         ((> depth 0)
          (push entry kept)
          (when name (push name grouped)))
         ((null name) (push entry kept))
         (t nil))))
    (setq kept (nreverse kept))
    (dolist (tag tags kept)
      (unless (member tag grouped)
        (setq kept
              (append kept
                      (list (or (jetpacs-org-settings--tag-entry tag alist)
                                tag))))))))

(defun jetpacs-org-settings--tag-alist-apply (alist &optional variable)
  "Persist ALIST as VARIABLE and refresh every live Org tag cache and memo.
VARIABLE defaults to `org-tag-alist'; pass `org-tag-persistent-alist' to
place tags where a file's own `#+TAGS' lines cannot shadow them."
  (let ((variable (or variable 'org-tag-alist)))
    (set variable alist)
    (prog1 (jetpacs-settings-save-variable variable alist)
      (dolist (buffer (buffer-list))
        (with-current-buffer buffer
          (when (derived-mode-p 'org-mode)
            (ignore-errors (org-mode-restart)))))
      (ebp-org-cache-invalidate))))

(defun jetpacs-org-settings-set-tag-group-members (group members
                                                        &optional variable)
  "Set global non-exclusive tag GROUP to MEMBERS and persist it.
VARIABLE names the alist the group lives in and defaults to
`org-tag-alist'.  With `org-tag-persistent-alist' the group is merged
into every Org buffer, so a file carrying its own `#+TAGS' lines still
sees it; any same-named block is then removed from `org-tag-alist' so
the group has exactly one home."
  (let ((variable (or variable 'org-tag-alist)))
    (cond
     ((eq variable 'org-tag-persistent-alist)
      ;; Clearing the group globally keeps its retired members as
      ;; ordinary tags, the same courtesy a same-home edit extends.
      (when (assoc-string group (org-tag-alist-to-groups org-tag-alist) t)
        (jetpacs-org-settings--tag-alist-apply
         (jetpacs-org-settings--tag-alist-with-group
          group nil org-tag-alist)))
      (jetpacs-org-settings--tag-alist-apply
       (jetpacs-org-settings--tag-alist-with-group
        group members org-tag-persistent-alist)
       'org-tag-persistent-alist))
     (t
      (jetpacs-org-settings--tag-alist-apply
       (jetpacs-org-settings--tag-alist-with-group
        group members org-tag-alist))))))

(defun jetpacs-org-settings-tag-options ()
  "The global tag names from `org-tag-alist', strings only, distinct.
Public: workflow and downstream detail-view tag pickers can build from
the same vocabulary.
Structural group entries are excluded; duplicates would fail the widget's
SPEC 4.3 distinctness check at build time."
  (cl-remove-duplicates
   (cl-remove-if-not #'stringp
                     (mapcar (lambda (x) (if (consp x) (car x) x))
                             org-tag-alist))
   :test #'equal :from-end t))

(defun jetpacs-org-settings--tags-enum ()
  "The editable global-tags chip list."
  (let ((tags (jetpacs-org-settings-tag-options)))
    (jetpacs-enum-list "org-tags"
                       (mapcar (lambda (tg) (jetpacs-enum-option tg tg))
                               tags)
                       :value tags
                       :multi-select t
                       :allow-add t
                       :on-change (jetpacs-action "jetpacs.org.tags"))))

;;;; The sequence cards + editor dialog

(defun jetpacs-org-settings--sequence-cards ()
  "One card per global TODO sequence, with edit/delete affordances.
The error arm costs the section, never the screen — and shows the
SPEC 23.3 label, not the raw error text."
  (condition-case err
      (cl-loop for seq in (or (default-value 'org-todo-keywords)
                              '((sequence "TODO" "DONE")))
               for i from 0
               collect
               (let* ((split (jetpacs-org-settings--split-todo-sequence seq))
                      (active (mapcar #'jetpacs-org-settings--bare-keyword
                                      (car split)))
                      (finished (mapcar #'jetpacs-org-settings--bare-keyword
                                        (cdr split))))
                 (jetpacs-card
                  (list
                   (jetpacs-row
                    (jetpacs-with-attrs
                     (jetpacs-column
                      (jetpacs-text (format "Sequence %d" (1+ i))
                                    :style "label")
                      (jetpacs-text
                       (concat (mapconcat #'identity active ", ")
                               " | "
                               (mapconcat #'identity finished ", "))
                       :style "body")
                      :spacing 2)
                     :weight 1)
                    (jetpacs-icon-button
                     "edit"
                     (jetpacs-action "jetpacs.org.todo.edit"
                                     :args (list :index i))
                     :content-description "Edit sequence")
                    (jetpacs-icon-button
                     "delete"
                     (jetpacs-action "jetpacs.org.todo.delete"
                                     :args (list :index i))
                     :content-description "Delete sequence")
                    :align "center")))))
    (error (list (jetpacs-text (format "Error loading sequences: %s"
                                       (jetpacs-error-label err))
                               :style "caption")))))

(defun jetpacs-org-settings--show-todo-dialog (idx params)
  "Show the TODO-sequence editor for sequence IDX (-1 = new).
PARAMS is the dispatch context.  The sequence is re-read HERE, not in
the dispatching handler: the show runs deferred, and the list may have
changed in between."
  (let* ((seqs (or (default-value 'org-todo-keywords)
                   '((sequence "TODO" "DONE"))))
         (seq (if (>= idx 0) (nth idx seqs) '(sequence "TODO" "|" "DONE"))))
    (if (null seq)
        (jetpacs-toast "That sequence no longer exists")
      ;; Raw keyword strings, fast-access keys and all ("TODO(t!)"),
      ;; so an untouched save round-trips losslessly.  Seeding is the
      ;; field's `:value' (S2): no state round-trip — the Save action
      ;; captures the fields and echoes them back in its event.
      (let* ((type (car seq))
             (split (jetpacs-org-settings--split-todo-sequence seq))
             (active (mapconcat #'identity (car split) ", "))
             (finished (mapconcat #'identity (cdr split) ", ")))
        (jetpacs-settings-show-dialog
         "jetpacs-org-todo-edit"
         (apply #'jetpacs-column
                (append
                 (list
                  (jetpacs-text (if (>= idx 0) "Edit Sequence" "New Sequence")
                                :style "title")
                  (jetpacs-text
                   "Comma-separated states; fast keys like TODO(t) are kept."
                   :style "caption")
                  (jetpacs-text-input "todo-active" :label "Active States"
                                      :value active :single-line t)
                  (jetpacs-text-input "todo-finished"
                                      :label "Finished States"
                                      :value finished :single-line t)
                  (apply #'jetpacs-row
                         (append
                          (list (jetpacs-spacer :weight 1))
                          (when (>= idx 0)
                            (list (jetpacs-button
                                   "Delete"
                                   (jetpacs-action "jetpacs.org.todo.delete"
                                                   :args (list :index idx))
                                   :variant "text")))
                          (list (jetpacs-button "Cancel"
                                                (jetpacs-dialog-dismiss)
                                                :variant "text")
                                (jetpacs-spacer :width 8)
                                (jetpacs-button
                                 "Save"
                                 (jetpacs-action
                                  "jetpacs.org.todo.save"
                                  :args (list :index idx
                                              :type (symbol-name type))
                                  :capture-fields '("todo-active"
                                                    "todo-finished")))))))
                 (list :spacing 8)))
         :params params)))))

;;;; The Org-workflow satellite screen

(defun jetpacs-org-settings--workflow-body ()
  "The managed org-workflow screen body: sequences, tags, then the org
sections (`jetpacs-org-settings--screen-sections'), their Advanced rows
last.
lazy_column, not column: the scaffold body has no scroll container on
the client, and the sequence list grows without bound."
  (apply #'jetpacs-lazy-column
         (append
          (list (jetpacs-section-header "Global TODO Sequences")
                (jetpacs-text
                 "Manage your global TODO states and workflows."
                 :style "caption"))
          (jetpacs-org-settings--sequence-cards)
          (list (jetpacs-button "Add Sequence"
                                (jetpacs-action "jetpacs.org.todo.edit"
                                                :args (list :index -1))
                                :variant "outlined")
                (jetpacs-divider)
                (jetpacs-section-header "Global Org Tags")
                (jetpacs-text
                 "Manage the global tag list (org-tag-alist)."
                 :style "caption")
                (jetpacs-org-settings--tags-enum)
                (jetpacs-divider))
          (jetpacs-settings-section-nodes
           jetpacs-org-settings--screen-sections))))

(defun jetpacs-org-settings--workflow-screen (back)
  "The pushed Org-workflow screen, wired to BACK."
  (jetpacs-chrome-screen "Org workflow"
                         (jetpacs-settings-measure
                          (jetpacs-org-settings--workflow-body))
                         :back back))

(defun jetpacs-org-settings--link ()
  "The Settings-root satellite row leading to the workflow screen."
  (jetpacs-chrome-row "Org workflow"
                      :subtitle "TODO sequences, tags, logging, agenda and display"
                      :icon "checklist"
                      :on-tap (jetpacs-action "jetpacs.org.workflow.open")
                      :key "jetpacs-org-workflow-link"))

;;;; Handlers (S4 — every one answers accepted/stale/rejected)

(defun jetpacs-org-settings--on-workflow-open (_args params)
  "Push the org-workflow screen onto the surface named by PARAMS."
  (let ((surface (or (plist-get params :surface)
                     jetpacs-settings-surface)))
    (jetpacs-flow-continue
     (lambda ()
       ;; A deferred `jetpacs-chrome-push-screen' must catch its own
       ;; re-signal or a refused gate dies in a timer.
       (condition-case err
           (jetpacs-chrome-push-screen surface "jetpacs-org-workflow"
                                       #'jetpacs-org-settings--workflow-screen)
         (error (message "jetpacs-org-settings: workflow push failed: %s"
                         (jetpacs-error-label err))))))
    'accepted))

(defun jetpacs-org-settings--on-tags (args _params)
  "Rebuild `org-tag-alist' from ARGS' multi-select `:value' (a vector).
Existing alist entries keep their fast-select keys.  Deselecting every
chip sends a well-formed empty vector and writes nothing (the v1
contract — clearing every chip is not a bulk delete): that is
`accepted', with the refresh re-seeding the chips from the untouched
alist; `rejected' is reserved for non-sequence junk and non-string
members."
  (let ((val (plist-get args :value)))
    (if (not (or (vectorp val) (proper-list-p val)))
        'rejected
      (let ((tags (append val nil)))
        (if (not (cl-every #'stringp tags))
            'rejected
          (when tags
            (jetpacs-org-settings--tag-alist-apply
             (jetpacs-org-settings--tag-alist-preserving-groups
              tags org-tag-alist))
            (jetpacs-shell-notify "Settings saved"))
          (jetpacs-settings-refresh)
          'accepted)))))

(defun jetpacs-org-settings--on-todo-edit (args params)
  "Open the sequence editor dialog for ARGS' `:index' (-1 = new).
PARAMS is the dispatch context."
  (let ((idx (plist-get args :index)))
    ;; A whole-valued integer can arrive as a float after the JSON
    ;; round trip (org.json emits the trailing .0).
    (when (numberp idx) (setq idx (truncate idx)))
    (cond
     ((not (integerp idx)) 'rejected)
     ((and (>= idx 0)
           (null (nth idx (or (default-value 'org-todo-keywords)
                              '((sequence "TODO" "DONE"))))))
      ;; The card outlived the list it was rendered from.
      (jetpacs-toast "That sequence no longer exists")
      (jetpacs-settings-refresh)
      'stale)
     ((null (jetpacs-client)) 'rejected)
     (t
      (jetpacs-flow-continue
       (lambda () (jetpacs-org-settings--show-todo-dialog idx params)))
      'accepted))))

(defun jetpacs-org-settings--close-dialog-and-refresh ()
  "Retire the live settings dialog and re-push the settings surface.
A Save/Delete fired from inside the dialog arrives in dialog context
with no `:surface' (SPEC 14.4); the workflow screen lives on the
settings surface, so the plain settings refresh re-renders it —
the app-era origin-params tracking has no successor here."
  (jetpacs-settings-dialog-close)
  (jetpacs-settings-refresh))

(defun jetpacs-org-settings--on-todo-save (args params)
  "Write one global TODO sequence from the editor dialog's capture.
`:index'/`:type' ride the Save action's ARGS; the states arrive as
PARAMS' captured fields (S2/S3) — no ui-state round trip."
  (let* ((idx (plist-get args :index))
         (idx (if (numberp idx) (truncate idx) idx))
         (type (pcase (plist-get args :type)
                 ("sequence" 'sequence)
                 ("type" 'type)))
         (fields (plist-get params :fields))
         (active (jetpacs-org-settings--parse-keywords
                  (plist-get fields :todo-active)))
         (finished (jetpacs-org-settings--parse-keywords
                    (plist-get fields :todo-finished)))
         (seqs (copy-sequence (or (default-value 'org-todo-keywords)
                                  '((sequence "TODO" "DONE"))))))
    (cond
     ((or (not (integerp idx)) (null type)) 'rejected)
     ((and (null active) (null finished))
      (jetpacs-shell-notify "A sequence needs at least one state")
      'rejected)
     ((>= idx (length seqs))
      ;; Stale index: the list changed while the dialog was up.
      (jetpacs-shell-notify "Sequences changed underneath; reopen the editor")
      (jetpacs-org-settings--close-dialog-and-refresh)
      'stale)
     (t
      (let ((new-seq (append (list type) active
                             (when finished (cons "|" finished)))))
        (if (>= idx 0)
            (setcar (nthcdr idx seqs) new-seq)
          (setq seqs (append seqs (list new-seq))))
        (when (jetpacs-org-settings--todo-keywords-apply seqs)
          (jetpacs-shell-notify "TODO sequence saved"))
        (jetpacs-org-settings--close-dialog-and-refresh)
        'accepted)))))

(defun jetpacs-org-settings--on-todo-delete (args _params)
  "Delete the global TODO sequence at ARGS' `:index'.
Fired from a workflow card or the edit dialog's Delete button."
  (let* ((idx (plist-get args :index))
         (idx (if (numberp idx) (truncate idx) idx))
         (seqs (or (default-value 'org-todo-keywords)
                   '((sequence "TODO" "DONE")))))
    (cond
     ((not (integerp idx)) 'rejected)
     ((or (< idx 0) (>= idx (length seqs)))
      ;; The card outlived the list it was rendered from.
      (jetpacs-shell-notify "Sequences changed underneath")
      (jetpacs-org-settings--close-dialog-and-refresh)
      'stale)
     (t
      (let ((rest (or (append (cl-subseq seqs 0 idx)
                              (cl-subseq seqs (1+ idx)))
                      ;; Org misbehaves with no keywords at all;
                      ;; deleting the last sequence falls back to the
                      ;; stock one.
                      '((sequence "TODO" "|" "DONE")))))
        (when (jetpacs-org-settings--todo-keywords-apply rest)
          (jetpacs-shell-notify "TODO sequence deleted"))
        (jetpacs-org-settings--close-dialog-and-refresh)
        'accepted)))))

;;;; Load effects

(jetpacs-org-settings-register)

;; The workflow verbs, OWNERLESS at load (the settings.set precedent):
;; no owner claim, no surface gate — exactly what lets the editors draw
;; on the Settings root and answer taps from whatever surface composed
;; it.  An offline-queued app-era verb (settings.todo.save &c.) answers
;; -32601-rejected after this upgrade; benign, its dialog is long gone.
(jetpacs-defaction "jetpacs.org.workflow.open"
                   #'jetpacs-org-settings--on-workflow-open
                   :doc "Open the managed org-workflow settings screen")
(jetpacs-defaction "jetpacs.org.tags" #'jetpacs-org-settings--on-tags)
(jetpacs-defaction "jetpacs.org.todo.edit"
                   #'jetpacs-org-settings--on-todo-edit)
(jetpacs-defaction "jetpacs.org.todo.save"
                   #'jetpacs-org-settings--on-todo-save)
(jetpacs-defaction "jetpacs.org.todo.delete"
                   #'jetpacs-org-settings--on-todo-delete)
(jetpacs-settings-add-link 50 #'jetpacs-org-settings--link)

;; Interactive-only: a batch load
;; (the ERT suites, byte-compile closure walks) runs under the REAL
;; HOME and would mkdir `org-directory' and load babel language files
;; there.  The device Emacs and the desktop daemon are both
;; interactive, so the path that needs seeding is unaffected; batch
;; callers that want the defaults call `jetpacs-org-settings-seed'
;; themselves.
(unless noninteractive
  (jetpacs-org-settings-seed))

(defun jetpacs-org-settings-unload-function ()
  "Unload hygiene: drop the sections, verbs, and link this module owns."
  (dolist (section (jetpacs-org-settings-sections))
    (jetpacs-settings-remove-section (car section)))
  (dolist (verb '("jetpacs.org.workflow.open" "jetpacs.org.tags"
                  "jetpacs.org.todo.edit" "jetpacs.org.todo.save"
                  "jetpacs.org.todo.delete"))
    (jetpacs-undefaction verb))
  (jetpacs-settings-remove-link #'jetpacs-org-settings--link)
  nil)

(provide 'jetpacs-org-settings)
;;; jetpacs-org-settings.el ends here
