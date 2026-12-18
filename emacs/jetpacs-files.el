;;; jetpacs-files.el --- Sandboxed file browsing on the device (JA-6) -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; JA-6 F1+F2 of docs/PLAN-jetpacs-apps.md: the files floor and the
;; content search.  F1 lands the effective root set (configuration plus
;; the /sdcard probe), the dired card skin with a row cap, and the three
;; browse verbs — `jetpacs.files.cd', `jetpacs.files.open',
;; `jetpacs.files.refresh'.  F2 lands `jetpacs.files.grep': a
;; `text_input' `:on-submit' on the browse screen (no dialog, no D2
;; exposure), a bounded CHUNKED scan running as a `jetpacs-async'
;; loader, and a pushed results screen — leaving the results screen
;; evicts the async entry, which CANCELS an in-flight scan; a new query
;; is a new key, so supersession and teardown both come free from the
;; async cache's sweep.  Later JA-6 phases add the five file ops, the
;; plain value+on_save editor, and the launcher.
;;
;; The security shape, stated once: RENDERING IS NOT THE BOUNDARY,
;; ACTING IS.  Cards carry raw absolute paths in `:args' because a
;; descriptor is just a description; every path that comes BACK over
;; the wire re-enters through `ebp-check-path' (the shared path guard
;; this rung and jetpacs-org both require — JA-4 audit P1-7 is why it
;; is shared), which rejects remote names before any stat, resolves
;; symlinks on both sides, and compares path components.  A dired
;; buffer for a directory outside the roots still renders — Emacs is
;; showing it, so the device may see it — but every tap on it answers
;; `rejected'.
;;
;; Two module-local bounds protect the wire and the CPU: the row cap
;; (`jetpacs-files-max-rows') bounds what one snapshot carries, and the
;; scan cap (`jetpacs-files-scan-cap') bounds how far the listing walk
;; reads at all, JC-2's bounded-scan lesson — never collect everything
;; and truncate at render.
;;
;; File names are user data: display strings pass through
;; `jetpacs-scalar-text' (an undecodable name must not make the root
;; unpushable — the JA-3 lesson), and a path that cannot round-trip the
;; wire intact renders as an INERT row rather than a tappable lie,
;; because `:args' is opaque to the shell's walkers and a raw-byte
;; string there reaches `json-serialize' and takes down the push.

;;; Code:

(require 'cl-lib)
(require 'dired)
(require 'ebp-sync)
(require 'jetpacs-widgets)
(require 'jetpacs-async)
(require 'jetpacs-surfaces)
(require 'jetpacs-shell)
(require 'jetpacs-buffer)
(require 'jetpacs-chrome)
(require 'jetpacs-navigate)
(require 'jetpacs-apps)

(declare-function jetpacs-document-open "jetpacs-document")
(declare-function jetpacs-document-screen "jetpacs-document")

;;;; Configuration

(defconst jetpacs-files-owner "jetpacs.files"
  "Owner string for the files surface.
A permanent wire identifier under the base-reserved `jetpacs.' prefix
(R1); never per-session.")

(defcustom jetpacs-files-roots
  (delq nil (list user-emacs-directory
                  (and (boundp 'org-directory) org-directory)
                  "~/"))
  "Directories the files browser is confined to, raw.
Navigation, opening, and (in later phases) every file operation are
refused outside these — `ebp-check-path' is the boundary, and it
filters and truenames these entries itself, so remote or dangling
entries are inert rather than harmful.  The /sdcard probe extends this
set at runtime without mutating it; see `jetpacs-files--roots'.

An entry may also be (LABEL . DIRECTORY).  Named roots keep a useful
label in the Locations menu; bare directory strings remain supported."
  :type '(repeat
          (choice (directory :tag "Directory")
                  (cons :tag "Named directory"
                        (string :tag "Label")
                        (directory :tag "Directory"))))
  :group 'jetpacs)

(defcustom jetpacs-files-default-dir "~/"
  "Directory the files view lands in.
Must lie inside `jetpacs-files-roots', or the view degrades to an
explanatory empty state."
  :type 'directory :group 'jetpacs)

(defcustom jetpacs-files-shared-storage 'auto
  "How the browser exposes Android shared storage (/sdcard).
Emacs's HOME on Android is a private per-app sandbox, so /sdcard is
unreachable from the configured roots even though the rest of the
device lives there.  `auto' probes the usual locations once and, when
one is accessible, adds it to the EFFECTIVE root set and offers a
landing shortcut; a string names an explicit directory instead; nil
disables both.  Access still depends on Emacs holding the storage
permission — without it no candidate is accessible and the feature
degrades silently."
  :type '(choice (const :tag "Auto-detect /sdcard" auto)
                 (const :tag "Disabled" nil)
                 (directory :tag "Explicit path"))
  :group 'jetpacs)

(defcustom jetpacs-files-android-private-locations t
  "Whether Files exposes accessible Android-private application trees.
On Android, Files probes the Emacs application-data directory and Termux's
`files' directory.  Each accessible directory becomes both a sandbox root and
an entry in the top-bar Locations menu.  This grants no new filesystem
permission: a normal isolated Emacs install cannot read Termux's directory, so
that entry is simply absent; builds sharing Termux's Android UID can expose it.
Set this to nil to keep both private locations out of Files."
  :type 'boolean :group 'jetpacs)

(defcustom jetpacs-files-max-bytes (* 256 1024)
  "Upper bound on files the plain editor will host, in bytes.
The EFFECTIVE ceiling is usually lower: `jetpacs-files--editor-cap'
derives it from the session's wire limits (the seed rides the surface
push, and the save must come back as one event — B11).  This custom
bound is the absolute ceiling a generous Companion cannot raise.
Larger text files use their reader with bounded source editing through
`jetpacs-document-open'."
  :type 'integer :group 'jetpacs)

(defcustom jetpacs-files-sync-editor t
  "When non-nil, eligible files open in the synchronized SPEC 19 editor.
The device then edits a REAL Emacs buffer: keystrokes arrive as
splices, the buffer's own completions, flymake diagnostics, font-lock
colours and eldoc ride back, and a save writes the buffer.  Set to nil
to keep the plain seed-and-save editor, which every file that does not
qualify — oversize, binary, or opened while a modified desktop buffer
holds it — still gets."
  :type 'boolean :group 'jetpacs)

(defcustom jetpacs-files-max-rows 300
  "Ceiling on entry rows one directory snapshot renders.
Beyond it a caption reports how many entries were not shown.  The cap
protects the SPEC 4.5 aggregates (a card is several nodes), not the
scan — that is `jetpacs-files-scan-cap'."
  :type 'integer :group 'jetpacs)

(defcustom jetpacs-files-scan-cap 2000
  "Ceiling on directory entries the listing walk reads at all.
Past it the walk STOPS — JC-2's bounded-scan lesson: a cap that only
truncates at render time still paid to collect and stat everything."
  :type 'integer :group 'jetpacs)

;;;; State

(defvar jetpacs-files--dir nil
  "Directory the files view is showing (a truename), or nil = landing.
Written only by `jetpacs.files.cd' after the guard has passed; there is
one files surface under D1, so one variable is the whole state.")

(defvar jetpacs-files-sort-order 'name
  "Active sort order for explorer views: `name', `name-desc', `mtime',
`size', or `type'.")

(defvar jetpacs-files-show-hidden nil
  "When non-nil, explorer views using `jetpacs-files-clutter-file-p'
include dot-prefixed entries and `~' backup files.")

(defvar jetpacs-files--shared-dir 'unset
  "Memoized `jetpacs-files-shared-dir' result, or the `unset' sentinel.")

(defvar jetpacs-files--browse-cache nil
  "One cached Files directory snapshot as (:key KEY :content NODES).
The Files surface is commonly re-pushed for chrome or connection state while
the directory is unchanged.  Retaining the bounded caption/listing nodes avoids
re-reading the dired buffer, restatting every visible row, and allocating
hundreds of identical node plists.  The stateful search input and outer list
are deliberately rebuilt per screen: one complete multi_view can contain both
Files' native root and a sanctioned guest browser, and SPEC 16.1 requires each
input to claim a distinct document-wide id.  `jetpacs-files--browse-cache-key'
detects structural directory changes; explicit refreshes and Jetpacs-owned
mutations clear it.")

(defvar jetpacs-files--edit nil
  "The file the editor screen shows:
\(:path TRUENAME :seed S :mtime T :coding C :mark-pos P) plus, on the
SYNCHRONIZED
rung, (:document D :editor-id E :buffer B).  C is the coding system
the file was READ with — the save writes it back in the same one.
P is an optional whole-buffer position requested by the caller or a
mode adapter; reader adapters may turn it into their scroll target.
Written by `jetpacs-files--edit-open' after eligibility passed, by
`jetpacs-files-retarget-current-edit' for view-only navigation, and by a
successful save (fresh seed and stamp, everything else carried forward).
The screen BUILDER reads only this — never the disk — so a
re-push while editing re-renders the same seed, and what actually shows
is the Companion's SPEC 13.6 draft: the user's typing.  Under sync the
seed is a RECONNECT seed only (SPEC 19.3: `value' seeds a NEW session
and a later snapshot MUST NOT replace live text).")

(defvar jetpacs-files-editor-context nil
  "Dynamic context visible while the file edit screen is being built.
The value is the current edit request plist, including at least `:path',
`:seed', `:mtime', and optional `:mark-pos'; synchronized editors also
carry `:document', `:editor-id', and `:buffer'.  Mode-app extension
functions may inspect
this value to offer synchronized-only toolbar commands without reaching
into `jetpacs-files--edit'.  It is nil outside the builder.")

(defvar jetpacs-files-after-save-hook nil
  "Run with the saved truename after `jetpacs.files.save' lands on disk.
The first JA-6 app seam: org affordances (cache invalidation, outline
refresh) attach here rather than being wired into base.")

(defvar jetpacs-files-before-buffer-save-hook nil
  "Run with (TRUENAME BUFFER) immediately before a synced buffer write.
Unlike `before-save-hook', this seam runs on Files' deliberate
`write-region' persistence path.  A subscriber may normalize BUFFER;
if it signals, the save aborts before disk mutation.  This hook is for
correctness-critical mode behavior such as Org Crypt re-encryption,
not post-save notification (use `jetpacs-files-after-save-hook' there).")

;;;; The editor app seams
;;
;; Base renders a PLAIN editor; everything file-type-shaped lives above
;; it, attached through these seams (the poc's names, kept so the Org
;; port recognizes its own extension points).  They run inside
;; the screen BUILDER: a seam function that signals costs that screen —
;; the chrome error card — and nothing else, which is the E1b
;; containment and needs no extra isolation here.

(defvar jetpacs-files-editor-body-functions nil
  "Abnormal hook: functions of (PATH) that may REPLACE the editor body.
Run until one returns a node, which becomes the edit screen's body in
place of the plain editor — the seam a mode app's reader or narrowed
editor claims for its file type.  Returning nil passes.")

(defvar jetpacs-files-editor-actions-functions nil
  "Abnormal hook: functions of (PATH) returning top-bar action nodes.
All results are appended into the edit screen's `:actions' slot — the
poc used this for the HTML \"open rendered\" and org \"Outline\"
buttons.")

(defvar jetpacs-files-editor-toolbar-function nil
  "Function of (PATH) returning the editor's `:toolbar', or nil.
A registered toolbar id string or a list of `jetpacs-toolbar-item's;
validation rides `jetpacs-editor'.  A `:command' op requires a
synchronized `:document', which the SYNCHRONIZED rung has — and since
R6 `edit.command' has a real handler (jetpacs-emacs-ui.el: the command
runs at the device's point/region, gated by
`jetpacs-emacs-ui-command-predicate'), so `:command' items ship.
`:snippet' and `:line' never contact Emacs and work on both rungs.")

(defvar jetpacs-files-editor-toolbar-functions nil
  "Abnormal hook of functions (PATH) returning an editor toolbar.
Run until one returns a non-nil registered toolbar id or list of
`jetpacs-toolbar-item' nodes.  This composable seam takes precedence
over the legacy singleton `jetpacs-files-editor-toolbar-function'.")

(defvar jetpacs-files-editor-fab-function nil
  "Function of (PATH) returning the edit screen's FAB node, or nil.
The poc's org add-heading FAB attaches here.")

(defvar jetpacs-files-editor-fab-functions nil
  "Abnormal hook of functions (PATH) returning an editor FAB node.
Run until success, before the legacy singleton
`jetpacs-files-editor-fab-function'.")

(defun jetpacs-files-current-edit-path ()
  "Return the canonical path on the current edit screen, or nil.
This public identity seam lets mode apps validate a device action
against the document that was actually presented."
  (plist-get jetpacs-files--edit :path))

(defun jetpacs-files-current-edit-context ()
  "Return a copy of the current Files edit record, or nil.
Mode apps use this public read-only seam together with
`jetpacs-files-current-edit-path' when behavior depends on whether the
presented editor is plain or synchronized.  Callers must not mutate the
returned plist; the authoritative record remains private to Files."
  (and jetpacs-files--edit (copy-sequence jetpacs-files--edit)))

(defun jetpacs-files-note-buffer-saved (buffer)
  "Refresh `jetpacs-files--edit' stamp when synced BUFFER saves in-process.
Called after an in-process policy (such as `jetpacs-org-save-policy') writes
BUFFER to disk, keeping `:mtime' and `:seed' coherent for subsequent toolbar
saves on the same synchronized session."
  (when (and (buffer-live-p buffer)
             (not (buffer-modified-p buffer)))
    (when-let* ((req jetpacs-files--edit)
                ((eq (plist-get req :buffer) buffer))
                ((null (plist-get req :paged)))
                (true (plist-get req :path)))
      (let ((text (with-current-buffer buffer
                    (save-restriction
                      (widen)
                      (buffer-substring-no-properties
                       (point-min) (point-max))))))
        (setq jetpacs-files--edit
              (plist-put
               (plist-put (plist-put (copy-sequence req) :seed text)
                          :disk-seed text)
               :mtime (jetpacs-files--mtime-stamp true)))))))

(defun jetpacs-files-retarget-current-edit (path mark-pos surface)
  "Move the current Files document PATH to MARK-POS on SURFACE.
PATH must identify the already-open local edit record and MARK-POS must
be a positive whole-buffer position.  The function changes only that
record's `:mark-pos' and refreshes the current Chrome view; it does not
read PATH, replace the synchronized editor session, or mutate the
screen stack.  Return non-nil when the current document was retargeted.

This is the public in-document navigation seam for mode adapters.  In
particular, an Org reader can keep Files' `edit' screen — including its
top-bar actions and FAB — while Org changes the visible destination."
  (let ((current (jetpacs-files-current-edit-path)))
    (when (and (stringp current)
               (stringp path)
               (integerp mark-pos)
               (> mark-pos 0)
               (stringp surface)
               (jetpacs-files--same-local-path-p current path))
      (let ((record (copy-sequence jetpacs-files--edit)))
        (plist-put record :mark-pos mark-pos)
        (setq jetpacs-files--edit record)
        (jetpacs-buffer-defer-view-refresh surface)
        t))))

(defun jetpacs-files-downgrade-current-editor (&optional path)
  "Downgrade the current PATH edit session from synchronized to plain.
The current visiting buffer remains authoritative for the replacement
seed, read widened.  This is the mode-adapter seam for a presentation
whose coordinate space cannot honestly be the whole-document SPEC 19
session (a narrowed Org subtree, for example).  Return non-nil when
PATH is the current edit record."
  (let ((current (jetpacs-files-current-edit-path)))
    (when (and current
               (or (null path)
                   (equal (file-truename current) (file-truename path))))
      (let* ((record (copy-sequence jetpacs-files--edit))
             (buffer (or (plist-get record :buffer)
                         (get-file-buffer current))))
        (when (buffer-live-p buffer)
          (ebp-sync-detach buffer)
          (plist-put
           record :seed
           (with-current-buffer buffer
             (save-restriction
               (widen)
               (buffer-substring-no-properties (point-min) (point-max))))))
        (cl-remf record :document)
        (cl-remf record :editor-id)
        (cl-remf record :buffer)
        (setq jetpacs-files--edit record)
        t))))

;;;; The effective root set and its location switcher

(defun jetpacs-files--root-path (root)
  "Return ROOT's directory string, accepting bare and named roots."
  (cond ((stringp root) root)
        ((and (consp root) (stringp (cdr root))) (cdr root))))

(defun jetpacs-files--same-local-path-p (a b)
  "Non-nil when local path strings A and B name the same existing place.
Remote names are rejected before `file-equal-p': for them the comparison's
stat would itself open a connection from the screen-builder extent."
  (and (stringp a) (stringp b)
       (not (file-remote-p a)) (not (file-remote-p b))
       (ignore-errors (file-equal-p a b))))

(defun jetpacs-files--root-label (root path)
  "Return the menu label for configured ROOT at PATH."
  (cond
   ((and (consp root) (stringp (car root)) (not (string-empty-p (car root))))
    (car root))
   ((and (boundp 'jetpacs-vault-directory)
         (jetpacs-files--same-local-path-p path jetpacs-vault-directory))
    "Vault")
   ((jetpacs-files--same-local-path-p path user-emacs-directory) "Emacs config")
   ((jetpacs-files--same-local-path-p path (expand-file-name "~/")) "Home")
   ((and (boundp 'org-directory) (stringp org-directory)
         (jetpacs-files--same-local-path-p path org-directory))
    "Org")
   (t (let ((name (file-name-nondirectory (directory-file-name path))))
        (if (string-empty-p name) "Filesystem root" name)))))

(defun jetpacs-files--android-path-prefix (path package &optional child)
  "Android PACKAGE directory enclosing PATH, optionally with CHILD appended.
Return nil unless PATH itself proves which of Android's two private-data
spellings is in use."
  (when (stringp path)
    (let ((case-fold-search nil)
          (expanded (expand-file-name path)))
      (when (string-match
             (format "\\`\\(/data/\\(?:data\\|user/0\\)/%s\\)\\(?:/\\|\\'\\)"
                     (regexp-quote package))
             expanded)
        (file-name-as-directory
         (if child
             (expand-file-name child (match-string 1 expanded))
           (match-string 1 expanded)))))))

(defun jetpacs-files--first-accessible-dir (candidates)
  "Return the first local accessible directory in CANDIDATES."
  (cl-some (lambda (path)
             (and (stringp path)
                  (not (file-remote-p path))
                  (file-accessible-directory-p path)
                  (file-name-as-directory path)))
           (delete-dups (delq nil candidates))))

(defun jetpacs-files--android-private-dirs ()
  "Accessible Android-private locations as (LABEL . DIRECTORY) entries.
Known literal fallbacks cover a normal Android startup; paths derived from
HOME and `user-emacs-directory' come first so `/data/data' versus
`/data/user/0' follows the active installation."
  (when (and jetpacs-files-android-private-locations
             (eq system-type 'android)
             ;; A bundled engine (docs/PLAN-bundled-emacs.md) has no Android
             ;; Emacs or Termux sandbox to look into; SELinux logs the attempt.
             (not (jetpacs-bundled-p)))
    (let* ((home (expand-file-name "~/"))
           (emacs
            (jetpacs-files--first-accessible-dir
             (list (jetpacs-files--android-path-prefix
                    user-emacs-directory "org.gnu.emacs")
                   (jetpacs-files--android-path-prefix home "org.gnu.emacs")
                   "/data/data/org.gnu.emacs/"
                   "/data/user/0/org.gnu.emacs/")))
           (termux
            (jetpacs-files--first-accessible-dir
             (list (jetpacs-files--android-path-prefix
                    user-emacs-directory "com.termux" "files")
                   (jetpacs-files--android-path-prefix
                    home "com.termux" "files")
                   "/data/data/com.termux/files/"
                   "/data/user/0/com.termux/files/"))))
      (delq nil (list (and emacs (cons "Emacs data" emacs))
                      (and termux (cons "Termux files" termux)))))))

(defun jetpacs-files--detect-shared-dir ()
  "Detect the primary shared-storage directory, or nil.
Honours `jetpacs-files-shared-storage'.  Candidates are local literals,
so probing them stats nothing remote."
  (pcase jetpacs-files-shared-storage
    ('nil nil)
    ((and (pred stringp) dir)
     (and (file-accessible-directory-p dir) (file-name-as-directory dir)))
    (_
     (cl-some (lambda (d)
                (and d (file-accessible-directory-p d)
                     (file-name-as-directory d)))
              (list (getenv "EXTERNAL_STORAGE")
                    "/sdcard"
                    "/storage/emulated/0"
                    "/storage/self/primary")))))

(defun jetpacs-files-shared-dir ()
  "The shared-storage directory the browser exposes, or nil.
Probed once.  Unlike the poc this does NOT mutate `jetpacs-files-roots'
— the widened sandbox lives in `jetpacs-files--roots', so disabling
`jetpacs-files-shared-storage' and re-probing (set
`jetpacs-files--shared-dir' to `unset') genuinely narrows it back."
  (when (eq jetpacs-files--shared-dir 'unset)
    (setq jetpacs-files--shared-dir (jetpacs-files--detect-shared-dir)))
  jetpacs-files--shared-dir)

(defun jetpacs-files--roots ()
  "The effective allowlist: configured, shared, and accessible private roots.
Raw — `ebp-check-path' filters and truenames it."
  (delete-dups
   (delq nil
         (append (mapcar #'jetpacs-files--root-path jetpacs-files-roots)
                 (mapcar #'cdr (jetpacs-files--android-private-dirs))
                 (and-let* ((shared (jetpacs-files-shared-dir)))
                   (list shared))))))

(defun jetpacs-files-effective-roots ()
  "Return the raw effective allowlist used by the Files app.
This public policy seam lets mode adapters authorize structured actions for
the same files the browser can open.  Consumers must still pass each target
through their normal path guard before acting."
  (jetpacs-files--roots))

(cl-defun jetpacs-files--check (path &optional (require 'readable))
  "PATH through the shared path guard against the effective roots.
REQUIRE as in `ebp-check-path'; the default applies only when the
argument is OMITTED — an explicit nil means containment-only, and an
`(or ... \\='readable)' here once silently turned delete's nil into a
readability stat."
  (ebp-check-path path (jetpacs-files--roots) :require require))

(defun jetpacs-files--current-dir ()
  "The directory the view shows — the cd state or the landing."
  (or jetpacs-files--dir (expand-file-name jetpacs-files-default-dir)))

(defun jetpacs-files-explicit-directory ()
  "Return the explicitly navigated Files directory, or nil at landing."
  jetpacs-files--dir)

(defun jetpacs-files-current-directory ()
  "Return the active Files browser directory, or the configured default."
  (jetpacs-files--current-dir))

(defun jetpacs-files-set-directory (dir)
  "Validate DIR against effective roots and make it the browser directory.
Returns the canonical directory path with trailing slash, or signals
`ebp-path-refused' when DIR lies outside `jetpacs-files-effective-roots'."
  (let ((true (file-name-as-directory
               (jetpacs-files--check dir 'directory))))
    (unless (equal jetpacs-files--dir true)
      (setq jetpacs-files--dir true)
      (jetpacs-files--invalidate-browse-cache))
    true))

(defun jetpacs-files--locations ()
  "Accessible Files roots as labelled location plists, without duplicates."
  (let (locations)
    (cl-labels
        ((add (label path icon)
           (when (and (stringp path)
                      (not (file-remote-p path))
                      (file-accessible-directory-p path))
             (let ((dir (file-name-as-directory (expand-file-name path))))
               (when (and (jetpacs-files--wire-safe-p (directory-file-name dir))
                          (not (cl-some
                                (lambda (location)
                                  (ignore-errors
                                    (file-equal-p dir
                                                  (plist-get location :path))))
                                locations)))
                 (setq locations
                       (append locations
                               (list (list :label label :path dir
                                           :icon icon)))))))))
      (add (if (and (boundp 'jetpacs-vault-directory)
                    (jetpacs-files--same-local-path-p
                     jetpacs-files-default-dir jetpacs-vault-directory))
               "Vault"
             "Default folder")
           jetpacs-files-default-dir "home")
      (when-let* ((shared (jetpacs-files-shared-dir)))
        (add "Shared storage" shared "sd_storage"))
      (dolist (entry (jetpacs-files--android-private-dirs))
        (add (car entry) (cdr entry)
             (if (equal (car entry) "Termux files") "terminal" "folder")))
      (dolist (root jetpacs-files-roots)
        (when-let* ((path (jetpacs-files--root-path root)))
          (add (jetpacs-files--root-label root path) path "folder"))))
    locations))

(defun jetpacs-files-locations-menu ()
  "A top-bar menu for switching between Files roots, or nil if unnecessary."
  (let ((locations (jetpacs-files--locations)))
    (when (cdr locations)
      (jetpacs-with-semantics
       (jetpacs-menu
        (mapcar
         (lambda (location)
           (let ((path (plist-get location :path)))
             (jetpacs-menu-item
              (plist-get location :label)
              (jetpacs-action "jetpacs.files.cd"
                              :args (list :dir (directory-file-name path)))
              :icon (plist-get location :icon)
              :supporting-text (directory-file-name path))))
         locations)
        :icon "folder_open")
       ;; SPEC 16.4: without a name the trigger announces as its icon.
       :name "Switch location"))))

(defalias 'jetpacs-files--locations-menu #'jetpacs-files-locations-menu)

;;;; The dired card skin

(defun jetpacs-files--wire-safe-p (s)
  "Non-nil when string S crosses the wire byte-identical.
`jetpacs-scalar-text' replaces raw bytes and lone surrogates; a path it
would alter cannot be carried in `:args' and round-tripped faithfully."
  (equal (jetpacs-scalar-text s) s))

(defun jetpacs-files--entry-delete-button (path shown dirp)
  "The trailing delete affordance for PATH (displayed as SHOWN).
The descriptor carries SPEC 14.1 `:confirm', so the COMPANION shows the
native confirmation before the event exists — the handler never
prompts, and delete keeps working without the dialog capability.  DIRP
changes the wording: directory deletion is recursive and the user
confirms that, not a euphemism."
  (jetpacs-icon-button
   "delete"
   (jetpacs-action "jetpacs.files.delete"
                   :args (list :path path)
                   :confirm (if dirp
                                (format "Delete %s and everything in it?" shown)
                              (format "Delete %s?" shown)))
   :content-description "Delete"))

(defun jetpacs-files-lock-file-p (path)
  "Return non-nil when PATH names an Emacs lock file (`.#name')."
  (let ((name (file-name-nondirectory (directory-file-name path))))
    (string-prefix-p ".#" name)))

(defun jetpacs-files-clutter-file-p (path &optional show-hidden)
  "Return non-nil when PATH should be hidden in clean explorer views.
Emacs lock files (`.#name') are always hidden.  Unless SHOW-HIDDEN is
non-nil, auto-save (`#name#'), backup (`name~'), and dot-prefixed hidden
entries are also omitted."
  (let ((name (file-name-nondirectory (directory-file-name path))))
    (or (string-prefix-p ".#" name)
        (and (not show-hidden)
             (or (auto-save-file-name-p name)
                 (backup-file-name-p path)
                 (string-prefix-p "." name))))))

(defun jetpacs-files-icon-for-path (path &optional dirp)
  "Return a file-type Material icon name for PATH (folder when DIRP)."
  (cond
   (dirp "folder")
   ((string-suffix-p "_archive" path t) "archive")
   (t
    (pcase (downcase (or (file-name-extension path) ""))
      ("org" "article")
      ("pdf" "picture_as_pdf")
      ((or "png" "jpg" "jpeg" "gif" "webp" "svg" "bmp" "ico"
           "heic" "heif" "avif" "tif" "tiff")
       "image")
      ((or "el" "elc" "py" "sh" "bash" "zsh" "js" "ts" "tsx" "jsx"
           "kt" "kts" "java" "rs" "c" "h" "cc" "cpp" "hpp" "go" "rb"
           "json" "yaml" "yml" "toml" "xml" "html" "css" "sql")
       "code")
      ((or "zip" "tar" "gz" "tgz" "xz" "bz2" "7z" "rar") "folder_zip")
      ((or "mp3" "wav" "flac" "ogg" "m4a" "aac") "audio_file")
      ((or "mp4" "mkv" "webm" "mov" "avi") "video_file")
      ((or "csv" "tsv" "ods" "xls" "xlsx") "table_chart")
      (_ "description")))))

(defun jetpacs-files-type-label (path &optional dirp)
  "Return a short human-readable type label for PATH (folder when DIRP)."
  (cond
   (dirp "Folder")
   ((string-suffix-p "_archive" path t) "Org archive")
   (t
    (let ((ext (downcase (or (file-name-extension path) ""))))
      (pcase ext
        ("" "File")
        ("org" "Org")
        ("md" "Markdown")
        ("pdf" "PDF")
        ("txt" "Text")
        ((or "el" "elc") "Elisp")
        ((or "png" "jpg" "jpeg" "gif" "webp" "svg") (upcase ext))
        (_ (upcase ext)))))))

(defun jetpacs-files-short-age (mtime &optional now)
  "Format modification time MTIME as a compact explorer timestamp.
Uses relative NOW (defaulting to current time) for recent edits and a
short calendar date for older files."
  (when mtime
    (let* ((ref (or now (current-time)))
           (secs (max 0 (floor (float-time (time-subtract ref mtime))))))
      (cond
       ((< secs 60) "Just now")
       ((< secs 3600) (format "%dm ago" (/ secs 60)))
       ((< secs 86400) (format "%dh ago" (/ secs 3600)))
       ((< secs 172800) "Yesterday")
       ((< secs (* 7 86400)) (format "%dd ago" (/ secs 86400)))
       ((equal (format-time-string "%Y" mtime)
               (format-time-string "%Y" ref))
        (format-time-string "%b %-d" mtime))
       (t (format-time-string "%Y-%m-%d" mtime))))))

(defun jetpacs-files-directory-item-count (dir &optional predicate cap)
  "Return `(COUNT . CAPPED-P)' for visible entries in DIR.
Optional PREDICATE filters full entry paths; CAP defaults to 200."
  (let ((limit (or cap 200))
        (count 0)
        (capped nil))
    (condition-case nil
        (let ((entries (directory-files
                        dir t directory-files-no-dot-files-regexp t)))
          (while (and entries (not capped))
            (let ((entry (pop entries)))
              (when (or (null predicate) (funcall predicate entry))
                (if (>= count limit)
                    (setq capped t)
                  (cl-incf count)))))
          (cons count capped))
      (error (cons 0 nil)))))

(defconst jetpacs-files-external-chunk-bytes 2097152
  "Maximum raw bytes sent in one `file.open' or `file.stage' call (2 MiB).")

(defconst jetpacs-files-external-max-bytes 67108864
  "Maximum file size (64 MiB) staged over EBP for external viewer/share.")

(defvar jetpacs-files--stage-seq 0
  "Monotonic counter for `file.stage' transfer identifiers.")

(defconst jetpacs-files--external-media-extensions
  '("png" "jpg" "jpeg" "gif" "webp" "bmp" "heic" "heif" "avif" "ico"
    "tif" "tiff" "pdf" "epub" "djvu"
    "mp3" "wav" "flac" "ogg" "oga" "m4a" "aac" "opus"
    "mp4" "m4v" "mkv" "webm" "mov" "avi"
    "zip" "tar" "gz" "tgz" "xz" "bz2" "7z" "rar" "apk"
    "doc" "docx" "xls" "xlsx" "ppt" "pptx" "odt" "ods" "odp")
  "Lowercase extensions routed to Android's native viewer sheet on tap.")

(defun jetpacs-files-mime-type (path)
  "Return the RFC 6838 MIME type string for PATH."
  (pcase (downcase (or (file-name-extension path) ""))
    ("png" "image/png")
    ((or "jpg" "jpeg") "image/jpeg")
    ("gif" "image/gif")
    ("webp" "image/webp")
    ("bmp" "image/bmp")
    ("heic" "image/heic")
    ("heif" "image/heif")
    ("avif" "image/avif")
    ("svg" "image/svg+xml")
    ("ico" "image/x-icon")
    ((or "tif" "tiff") "image/tiff")
    ("pdf" "application/pdf")
    ("epub" "application/epub+zip")
    ("djvu" "image/vnd.djvu")
    ("mp3" "audio/mpeg")
    ("wav" "audio/wav")
    ("flac" "audio/flac")
    ((or "ogg" "oga") "audio/ogg")
    ("m4a" "audio/mp4")
    ("aac" "audio/aac")
    ("opus" "audio/opus")
    ((or "mp4" "m4v") "video/mp4")
    ("mkv" "video/x-matroska")
    ("webm" "video/webm")
    ("mov" "video/quicktime")
    ("avi" "video/x-msvideo")
    ("zip" "application/zip")
    ((or "gz" "tgz") "application/gzip")
    ("tar" "application/x-tar")
    ("xz" "application/x-xz")
    ("bz2" "application/x-bzip2")
    ("7z" "application/x-7z-compressed")
    ("apk" "application/vnd.android.package-archive")
    ("doc" "application/msword")
    ("docx" "application/vnd.openxmlformats-officedocument.wordprocessingml.document")
    ("xls" "application/vnd.ms-excel")
    ("xlsx" "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
    ("ppt" "application/vnd.ms-powerpoint")
    ("pptx" "application/vnd.openxmlformats-officedocument.presentationml.presentation")
    ("odt" "application/vnd.oasis.opendocument.text")
    ("ods" "application/vnd.oasis.opendocument.spreadsheet")
    ("odp" "application/vnd.oasis.opendocument.presentation")
    ("md" "text/markdown")
    ((or "html" "htm") "text/html")
    ("csv" "text/csv")
    ("json" "application/json")
    ("xml" "application/xml")
    ((or "org" "txt" "log" "el" "py" "sh" "js" "ts" "kt" "rs" "c" "h")
     "text/plain")
    (_ "application/octet-stream")))

(defun jetpacs-files-external-media-p (path)
  "Return non-nil when PATH names a media/binary file opened externally on tap."
  (and (stringp path)
       (not (string-suffix-p "_archive" path t))
       (member (downcase (or (file-name-extension path) ""))
               jetpacs-files--external-media-extensions)
       t))

(defun jetpacs-files-can-open-external-p ()
  "Return non-nil when the live Companion advertises `file.open'."
  (when-let* ((client (jetpacs-client)))
    (and (member "file.open" (ebp-client-device-caps client)) t)))

(defun jetpacs-files--read-unibyte-base64 (path beg end)
  "Read raw bytes [BEG, END) of PATH and return standard padded base64."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally path nil beg end)
    (base64-encode-string (buffer-string) t)))

(defun jetpacs-files-open-external (path &optional mode surface)
  "Open or share validated file PATH through Android's native chooser sheet.
MODE is \"view\" (default `ACTION_VIEW' chooser) or \"send\" (`ACTION_SEND'
share sheet); SURFACE receives any error snackbar."
  (let ((eff-surface (or surface (jetpacs-files-surface)))
        (eff-mode (if (equal mode "send") "send" "view"))
        (client (jetpacs-client)))
    (condition-case err
        (let* ((true (jetpacs-files--check path))
               (attrs (file-attributes true))
               (size (or (and attrs (file-attribute-size attrs)) 0))
               (name (jetpacs-scalar-text (file-name-nondirectory true)))
               (mime (jetpacs-files-mime-type true)))
          (cond
           ((not (file-regular-p true))
            (jetpacs-files--op-notify-refused "Open" 'not-a-file eff-surface)
            nil)
           ((not (and client (jetpacs-files-can-open-external-p)))
            (jetpacs-shell-notify "External app handoff unavailable on this host"
                                  eff-surface)
            nil)
           ((> size jetpacs-files-external-max-bytes)
            (jetpacs-shell-notify "File exceeds 64 MiB external share limit"
                                  eff-surface)
            nil)
           ((<= size jetpacs-files-external-chunk-bytes)
            (let ((b64 (jetpacs-files--read-unibyte-base64 true 0 size)))
              (ebp-client-capability-invoke
               client "file.open"
               :args (list :name name :mime mime :mode eff-mode
                           :data_base64 b64)
               :callback
               (lambda (_res invoke-err)
                 (when invoke-err
                   (jetpacs-shell-notify
                    (format "Could not open %s" name) eff-surface))))
              t))
           ((not (member "file.stage" (ebp-client-device-caps client)))
            (jetpacs-shell-notify "Large file staging unavailable on this host"
                                  eff-surface)
            nil)
           (t
            (let ((stage-id (format "files-stage-%d"
                                    (cl-incf jetpacs-files--stage-seq)))
                  (chunk-max jetpacs-files-external-chunk-bytes))
              (cl-labels
                  ((send-at (offset)
                     (let* ((end (min size (+ offset chunk-max)))
                            (b64 (jetpacs-files--read-unibyte-base64
                                  true offset end)))
                       (ebp-client-capability-invoke
                        client "file.stage"
                        :args (list :id stage-id :offset offset
                                    :data_base64 b64)
                        :callback
                        (lambda (_res stage-err)
                          (cond
                           (stage-err
                            (jetpacs-shell-notify
                             (format "Transfer failed for %s" name)
                             eff-surface))
                           ((< end size)
                            (send-at end))
                           (t
                            (ebp-client-capability-invoke
                             client "file.open"
                             :args (list :name name :mime mime :mode eff-mode
                                         :staged_id stage-id)
                             :callback
                             (lambda (_r open-err)
                               (when open-err
                                 (jetpacs-shell-notify
                                  (format "Could not open %s" name)
                                  eff-surface)))))))))))
                (send-at 0))
              t))))
      (ebp-path-refused
       (jetpacs-files--op-notify-refused "Open" (cadr err) eff-surface)
       nil)
      (error
       (jetpacs-shell-notify
        (format "Open failed: %s" (jetpacs-error-label err)) eff-surface)
       nil))))

(cl-defun jetpacs-files-entry-row
    (path dirp &key title subtitle header-nodes body-nodes icon leading
          trailing variant hide-delete menu-delete menu-details on-open key)
  "Render one Files browser row for PATH; DIRP non-nil renders a folder.
Optional TITLE, SUBTITLE, HEADER-NODES, BODY-NODES, ICON, LEADING, TRAILING,
VARIANT, HIDE-DELETE, MENU-DELETE, MENU-DETAILS, ON-OPEN, and KEY customize
presentation while preserving wire-safety gating, `jetpacs.files.cd' on
folders, and `jetpacs.files.menu' on long-press."
  (let* ((name (file-name-nondirectory (directory-file-name path)))
         (raw-name (jetpacs-scalar-text name))
         (shown (if (and (not dirp) (stringp title) (not (string-empty-p title)))
                    (jetpacs-scalar-text title)
                  raw-name))
         (safe (jetpacs-files--wire-safe-p path))
         (row-key (or key (jetpacs-wire-id "f" path)))
         (menu-args (append (list :path path)
                            (and menu-delete (list :include_delete t))
                            (and menu-details (list :include_details t))))
         (long-tap (and safe
                        (jetpacs-action "jetpacs.files.menu"
                                        :args menu-args)))
         (trash (and safe (not hide-delete)
                     (jetpacs-files--entry-delete-button path raw-name dirp)))
         (trail (cond
                 ((and trailing trash) (list trailing trash))
                 (trailing trailing)
                 (t trash)))
         (tap (and safe
                   (if dirp
                       (jetpacs-action "jetpacs.files.cd"
                                       :args (list :dir path))
                     (or on-open
                         (jetpacs-action "jetpacs.files.open"
                                         :args (list :path path))))))
         (eff-icon (or icon (if dirp "folder" "description")))
         (eff-sub (if safe
                      (if dirp
                          subtitle
                        (or subtitle
                            (file-size-human-readable
                             (or (file-attribute-size (file-attributes path))
                                 0))))
                    "unencodable name — desktop only")))
    (if (and safe (or header-nodes body-nodes variant))
        (let* ((lead (or leading (jetpacs-icon eff-icon)))
               (default-header
                (delq nil
                      (list (jetpacs-text (if dirp raw-name shown)
                                          :style "body")
                            (when (and (stringp eff-sub)
                                       (not (string-empty-p eff-sub)))
                              (jetpacs-text eff-sub :style "caption"
                                            :color "outline")))))
               (mid-kids
                (delq nil
                      (append (or header-nodes default-header)
                              body-nodes)))
               (mid (jetpacs-with-attrs
                     (apply #'jetpacs-column
                            (append mid-kids (list :spacing 4)))
                     :weight 1))
               (trail-list (cond ((null trail) nil)
                                 ((jetpacs-node-p trail) (list trail))
                                 (t (append trail nil))))
               (row (apply #'jetpacs-row
                           (append (list lead mid)
                                   trail-list
                                   (list :align "center" :spacing 12)))))
          (jetpacs-with-attrs
           (jetpacs-card (list row)
                         :variant (or variant "outlined")
                         :on-tap tap
                         :on-long-tap long-tap)
           :key row-key))
      (jetpacs-chrome-row (if dirp raw-name shown)
                          :icon eff-icon
                          :leading leading
                          :subtitle eff-sub
                          :on-tap tap
                          :on-long-tap long-tap
                          :trailing trail
                          :key row-key))))

(defun jetpacs-files--entry-row (path dirp)
  "One tappable card for PATH; DIRP non-nil renders the folder form.
Tap opens/enters; long-press raises the ops menu; the trailing button
deletes (Companion-confirmed).  A wire-unsafe PATH renders inert: its
name is shown (sanitized), but no action carries it — see the
Commentary."
  (jetpacs-files-entry-row path dirp))

(defun jetpacs-files--up-row (dir)
  "The \"..\" card for DIR's parent, or nil at the sandbox ceiling.
The parent must itself clear the guard — at a root's edge there is no
up, which is what makes the ceiling FELT rather than an error.  A
parent the wire cannot carry gets no row either (the Commentary's
`:args' rule): the row's whole point is its `:args', so unlike an
entry row there is nothing honest to render inert — absence IS the
ceiling behavior."
  (let ((parent (file-name-directory (directory-file-name dir))))
    (when (and parent (jetpacs-files--wire-safe-p parent))
      (condition-case nil
          (let ((true (jetpacs-files--check parent 'directory)))
            ;; "/" is its own parent; never offer a no-op up.
            (unless (equal (file-name-as-directory true)
                           (file-name-as-directory (file-truename dir)))
              (jetpacs-chrome-row ".."
                                  :icon "arrow_upward"
                                  :on-tap (jetpacs-action "jetpacs.files.cd"
                                                          :args (list :dir parent))
                                  :key "files-up")))
        (ebp-path-refused nil)))))

(defun jetpacs-files--listing (buffer)
  "Paths listed in dired BUFFER, bounded: (PATHS . TRUNCATED-P).
Walks at most `jetpacs-files-scan-cap' entries and STOPS; `.' and `..'
are filtered by their local names, non-file lines yield nil and skip."
  (with-current-buffer buffer
    (let ((n 0) (paths '()) (truncated nil))
      (save-excursion
        (goto-char (point-min))
        (while (not (or (eobp) truncated))
          (let ((local (dired-get-filename 'no-dir t)))
            (when (and local (not (member local '("." ".."))))
              (if (>= n jetpacs-files-scan-cap)
                  (setq truncated t)
                (cl-incf n)
                (push (dired-get-filename nil t) paths))))
          (forward-line 1)))
      (cons (delq nil (nreverse paths)) truncated))))

(defun jetpacs-files--sort-entries (entries sort-by)
  "Sort `(PATH . DIRP)' ENTRIES according to SORT-BY (`name' by default)."
  (let ((mode (or sort-by 'name)))
    (pcase mode
      ('name-desc
       (sort entries (lambda (a b) (string< (car b) (car a)))))
      ('mtime
       (let ((stamps (make-hash-table :test #'equal)))
         (dolist (e entries)
           (puthash (car e)
                    (or (and-let* ((attrs (ignore-errors
                                            (file-attributes (car e))))
                                   (mt (file-attribute-modification-time attrs)))
                          (float-time mt))
                        0.0)
                    stamps))
         (sort entries
               (lambda (a b)
                 (let ((ma (gethash (car a) stamps 0.0))
                       (mb (gethash (car b) stamps 0.0)))
                   (if (= ma mb)
                       (string< (car a) (car b))
                     (> ma mb)))))))
      ('size
       (let ((sizes (make-hash-table :test #'equal)))
         (dolist (e entries)
           (puthash (car e)
                    (or (and-let* ((attrs (ignore-errors
                                            (file-attributes (car e)))))
                          (file-attribute-size attrs))
                        0)
                    sizes))
         (sort entries
               (lambda (a b)
                 (let ((sa (gethash (car a) sizes 0))
                       (sb (gethash (car b) sizes 0)))
                   (if (= sa sb)
                       (string< (car a) (car b))
                     (> sa sb)))))))
      ('type
       (sort entries
             (lambda (a b)
               (let ((ea (downcase (or (file-name-extension (car a)) "")))
                     (eb (downcase (or (file-name-extension (car b)) ""))))
                 (if (equal ea eb)
                     (string< (car a) (car b))
                   (string< ea eb))))))
      (_
       (sort entries (lambda (a b) (string< (car a) (car b))))))))

(cl-defun jetpacs-files-dired-cards
    (buffer &optional entry-row-fn &key predicate sort-by)
  "Render dired BUFFER as dirs-first cards, capped at `jetpacs-files-max-rows'.
Optional ENTRY-ROW-FN of (PATH DIRP) customizes each card and defaults to
`jetpacs-files--entry-row'.  Optional PREDICATE filters paths before
sorting; SORT-BY orders folders and files (`name', `name-desc', `mtime',
`size', or `type')."
  (let ((row-fn (or entry-row-fn #'jetpacs-files--entry-row)))
    (pcase-let ((`(,paths . ,truncated) (jetpacs-files--listing buffer)))
      (let ((dirs '()) (files '()))
        (dolist (p paths)
          (when (or (null predicate) (funcall predicate p))
            (if (file-directory-p p)
                (push (cons p t) dirs)
              (push (cons p nil) files))))
        (let* ((sorted (append (jetpacs-files--sort-entries dirs sort-by)
                               (jetpacs-files--sort-entries files sort-by)))
               (total (length sorted))
               (shown (if (> total jetpacs-files-max-rows)
                          (cl-subseq sorted 0 jetpacs-files-max-rows)
                        sorted))
               (up (jetpacs-files--up-row
                    (with-current-buffer buffer
                      (expand-file-name default-directory)))))
          (append
           (and up (list up))
           (cl-loop for (p . dirp) in shown
                    collect (funcall row-fn p dirp))
           (when (> total (length shown))
             (list (jetpacs-text
                    (format "+%d more not shown" (- total (length shown)))
                    :style "caption")))
           (when truncated
             (list (jetpacs-text
                    (format
                     (if (jetpacs-bundled-p)
                         "listing stopped at %d entries"
                       "listing stopped at %d entries — use dired in Emacs for the rest")
                     jetpacs-files-scan-cap)
                    :style "caption")))))))))

(defun jetpacs-files--dired-cards (buffer)
  "The dired skin: BUFFER's listing as dirs-first cards, capped.
Registered for `dired-mode', so ANY dired buffer — the files view or
one reached through the buffer host — renders this way.  Returns a
list of nodes per the `jetpacs-render-buffer-functions' contract."
  (jetpacs-files-dired-cards buffer))

(jetpacs-render-buffer-register 'dired-mode #'jetpacs-files--dired-cards)

;;;; The browse view

(defun jetpacs-files--dired-buffer (true-dir)
  "A freshly-reverted dired buffer for TRUE-DIR (already validated)."
  (let ((buf (dired-noselect true-dir)))
    (with-current-buffer buf (revert-buffer nil t))
    buf))

(defun jetpacs-files--invalidate-browse-cache ()
  "Forget the retained Files browser body."
  (setq jetpacs-files--browse-cache nil))

(defun jetpacs-files-invalidate-browse-cache ()
  "Clear the memoized Files directory listing snapshot."
  (jetpacs-files--invalidate-browse-cache))

(defun jetpacs-files--browse-cache-key (true-dir)
  "Return the inputs that determine the browser body for TRUE-DIR.
The directory mtime cheaply catches external additions, removals, and renames.
File content/size changes do not reliably alter their parent's mtime, so the
authored Refresh action also invalidates unconditionally."
  (list true-dir
        jetpacs-files--dir
        (file-attribute-modification-time (file-attributes true-dir))
        jetpacs-files-max-rows
        jetpacs-files-scan-cap
        jetpacs-files-sort-order
        jetpacs-files-show-hidden
        (jetpacs-node-advertised-p "chip")
        dired-listing-switches
        jetpacs-files-roots
        jetpacs-files-default-dir
        jetpacs-files-shared-storage
        jetpacs-files--shared-dir
        jetpacs-files-android-private-locations))

(defun jetpacs-files--build-content (true)
  "Build the cacheable browser content for validated directory TRUE.
The returned list intentionally excludes the stateful search input and outer
lazy column; those are authored per screen so document-wide id claiming still
sees every instance when native and guest Files views coexist."
  (let* ((shared (jetpacs-files--shared-row))
         (buf (jetpacs-files--dired-buffer true))
         (cards (if (eq (or jetpacs-files-sort-order 'name) 'name)
                    (jetpacs-render-buffer buf)
                  (jetpacs-files-dired-cards
                   buf nil :sort-by jetpacs-files-sort-order))))
    (append
     (list (jetpacs-files-breadcrumbs true nil jetpacs-files-sort-order))
     (and shared (list shared))
     cards)))

(defun jetpacs-files--shared-row ()
  "The landing shortcut card into shared storage, or nil.
Only at the landing, only when the probe found something, not when
the landing already IS the shared tree, and never for a path the wire
cannot carry (the Commentary's `:args' rule)."
  (and-let* (((null jetpacs-files--dir))
             (shared (jetpacs-files-shared-dir))
             ((jetpacs-files--wire-safe-p (directory-file-name shared)))
             ((not (file-equal-p shared (jetpacs-files--current-dir)))))
    (jetpacs-chrome-row "Shared storage"
                        :icon "sd_storage"
                        :subtitle (abbreviate-file-name
                                   (directory-file-name shared))
                        :trailing (jetpacs-icon "chevron_right")
                        :on-tap (jetpacs-action "jetpacs.files.cd"
                                                :args (list :dir (directory-file-name shared)))
                        :key "files-shared")))

(defun jetpacs-files-grep-input (&optional directory)
  "Return a per-screen content-search input node (`jetpacs.files.grep').
When DIRECTORY is a wire-safe path, attach it as `:dir' so a downstream
browser view searches its displayed folder even before an explicit cd."
  (let ((submit-args (and (stringp directory)
                          (jetpacs-files--wire-safe-p directory)
                          (list :dir directory))))
    (jetpacs-with-semantics
     (jetpacs-text-input
      (jetpacs-claim-node-id "files-grep-input")
      :hint "Search contents — Enter runs"
      :single-line t
      :on-submit (if submit-args
                     (jetpacs-action "jetpacs.files.grep" :args submit-args)
                   (jetpacs-action "jetpacs.files.grep")))
     :name "Search contents")))

(defun jetpacs-files--sort-label (sort-by)
  "Return a short display label for explorer sort mode SORT-BY."
  (pcase sort-by
    ('name-desc "Name Z–A")
    ('mtime "Recent")
    ('size "Largest")
    ('type "Type")
    (_ "Name A–Z")))

(defun jetpacs-files-breadcrumbs (true-dir &optional predicate sort-by)
  "Build an interactive breadcrumb bar and folder summary for TRUE-DIR.
Uses PREDICATE to count visible folders/files and notes SORT-BY when
non-default."
  (let* ((clean-dir (file-name-as-directory true-dir))
         (locations (jetpacs-files--locations))
         (best-root nil)
         (best-len -1))
    (dolist (loc locations)
      (when-let* ((rp (ignore-errors
                        (file-name-as-directory
                         (file-truename (plist-get loc :path))))))
        (when (and (string-prefix-p rp clean-dir)
                   (> (length rp) best-len))
          (setq best-root (list :label (plist-get loc :label)
                                :icon (or (plist-get loc :icon) "folder")
                                :path rp)
                best-len (length rp)))))
    (let* ((crumbs
            (if best-root
                (let* ((root-path (plist-get best-root :path))
                       (rel (substring clean-dir (length root-path)))
                       (parts (split-string rel "/" t))
                       (acc (directory-file-name root-path))
                       (items (list (list :label (plist-get best-root :label)
                                          :icon (plist-get best-root :icon)
                                          :dir acc))))
                  (dolist (seg parts)
                    (setq acc (expand-file-name seg acc))
                    (push (list :label seg :icon nil :dir acc) items))
                  (nreverse items))
              (list (list :label (abbreviate-file-name
                                  (directory-file-name clean-dir))
                          :icon "folder"
                          :dir (directory-file-name clean-dir)))))
           (last-idx (1- (length crumbs)))
           (crumb-nodes nil)
           (n-dirs 0)
           (n-files 0))
      (cl-loop for item in crumbs
               for idx from 0
               do (let* ((current-p (= idx last-idx))
                         (dir (plist-get item :dir))
                         (safe (jetpacs-files--wire-safe-p dir)))
                    (when (> idx 0)
                      (push (jetpacs-icon "chevron_right"
                                          :size 16 :color "outline")
                            crumb-nodes))
                    (let ((lbl (jetpacs-scalar-text (plist-get item :label)))
                          (tap (and (not current-p) safe
                                    (jetpacs-action
                                     "jetpacs.files.cd"
                                     :args (list :dir dir)))))
                      (push (if (jetpacs-node-advertised-p "chip")
                                (jetpacs-chip
                                 lbl
                                 :icon (plist-get item :icon)
                                 :selected (jetpacs-bool current-p)
                                 :on-tap tap)
                              (jetpacs-button
                               lbl
                               (or tap (jetpacs-action
                                        "jetpacs.files.refresh"))
                               :icon (plist-get item :icon)
                               :variant (if current-p "tonal" "text")))
                            crumb-nodes))))
      (dolist (entry (condition-case nil
                         (directory-files
                          clean-dir t directory-files-no-dot-files-regexp t)
                       (error nil)))
        (when (or (null predicate) (funcall predicate entry))
          (if (ignore-errors (file-directory-p entry))
              (cl-incf n-dirs)
            (cl-incf n-files))))
      (let* ((count-parts
              (delq nil
                    (list (when (> n-dirs 0)
                            (format "%d folder%s" n-dirs
                                    (if (= n-dirs 1) "" "s")))
                          (format "%d file%s" n-files
                                  (if (= n-files 1) "" "s"))
                          (when (and sort-by (not (eq sort-by 'name)))
                            (format "Sorted by %s"
                                    (jetpacs-files--sort-label sort-by)))
                          (when jetpacs-files-show-hidden
                            "Showing hidden"))))
             (summary (string-join count-parts " · ")))
        (jetpacs-column
         (apply #'jetpacs-row
                (append (nreverse crumb-nodes)
                        (list :scroll t :spacing 4 :align "center")))
         (jetpacs-text summary :style "caption" :color "outline")
         :spacing 2)))))

(cl-defun jetpacs-files-browser-body
    (&key directory header-nodes entry-row-fn rows spacing content-padding
          (include-shared t) (breadcrumbs t) predicate sort-by)
  "Build the Files browser body for DIRECTORY (or the current directory).
Validates the folder against `jetpacs-files-effective-roots', renders the
interactive BREADCRUMBS bar (or plain path caption when BREADCRUMBS is nil),
content-search input (`jetpacs.files.grep'), optional HEADER-NODES, and
either explicit ROWS or the Dired folders-first cards rendered through
ENTRY-ROW-FN with optional PREDICATE and SORT-BY.  SPACING and
CONTENT-PADDING customize the outer lazy column; INCLUDE-SHARED controls the
shared-storage row."
  (condition-case err
      (let* ((target (or directory (jetpacs-files--current-dir)))
             (true (jetpacs-files--check target 'directory))
             (default-p (and (null directory)
                             (null entry-row-fn)
                             (null rows)
                             breadcrumbs
                             (null predicate)
                             (null sort-by)
                             include-shared))
             (content
              (if default-p
                  (let ((key (jetpacs-files--browse-cache-key true)))
                    (if (equal key (plist-get jetpacs-files--browse-cache :key))
                        (plist-get jetpacs-files--browse-cache :content)
                      (let ((built (jetpacs-files--build-content true)))
                        (setq jetpacs-files--browse-cache
                              (list :key key :content built))
                        built)))
                (let ((shared (and include-shared (null rows)
                                   (jetpacs-files--shared-row)))
                      (head (if breadcrumbs
                                (jetpacs-files-breadcrumbs
                                 true predicate sort-by)
                              (jetpacs-text (jetpacs-scalar-text
                                             (abbreviate-file-name true))
                                            :style "caption")))
                      (cards (if rows
                                 rows
                               (jetpacs-files-dired-cards
                                (jetpacs-files--dired-buffer true)
                                entry-row-fn
                                :predicate predicate
                                :sort-by sort-by))))
                  (append
                   (list head)
                   (and shared (list shared))
                   cards)))))
        (apply #'jetpacs-lazy-column
               (append
                (list (car content)
                      ;; The F2 entry point: SPEC 14.3 injects submitted text
                      ;; as `value'.  Claim per screen: the same directory may
                      ;; appear in native and guest views of one document.
                      (jetpacs-files-grep-input (and directory true)))
                header-nodes
                (cdr content)
                (and spacing (list :spacing spacing))
                (and content-padding
                     (list :content-padding content-padding)))))
    (ebp-path-refused
     (jetpacs-empty-state :icon "folder_off"
                          :title "Can't open folder"
                          :caption (format "refused: %s" (cadr err))))
    (error
     ;; A listing race (deleted underneath us, permission flip) degrades
     ;; in place; the chrome error screen is for builder BUGS.
     (jetpacs-empty-state :icon "folder_off"
                          :title "Can't open folder"
                          :caption (format "error: %s" (jetpacs-error-label err))))))

(defun jetpacs-files--body ()
  "The files view body: the current directory as cards, or a degrade.
Validation happens HERE too, not only in the cd handler, because the
landing configuration never went through a handler."
  (jetpacs-files-browser-body))

(defun jetpacs-files-new-folder-action (&optional directory)
  "Return a `jetpacs.files.new-folder' action descriptor for DIRECTORY."
  (if (and (stringp directory) (jetpacs-files--wire-safe-p directory))
      (jetpacs-action "jetpacs.files.new-folder" :args (list :dir directory))
    (jetpacs-action "jetpacs.files.new-folder")))

(defun jetpacs-files-explorer-menu (&optional _directory)
  "Build a top-bar Explorer Sort & View menu."
  (let* ((cur (or jetpacs-files-sort-order 'name))
         (sort-item
          (lambda (mode label icon)
            (jetpacs-menu-item
             (if (eq cur mode) (concat "✓ " label) label)
             (jetpacs-action "jetpacs.files.sort"
                             :args (list :by (symbol-name mode)))
             :icon icon))))
    (jetpacs-with-semantics
     (jetpacs-menu
      (list (funcall sort-item 'name "Sort: Name (A–Z)" "sort_by_alpha")
            (funcall sort-item 'name-desc "Sort: Name (Z–A)" "sort_by_alpha")
            (funcall sort-item 'mtime "Sort: Recently modified" "schedule")
            (funcall sort-item 'size "Sort: Largest first" "straighten")
            (funcall sort-item 'type "Sort: File type" "category")
            (jetpacs-menu-item
             (if jetpacs-files-show-hidden
                 "✓ Show backups & hidden"
               "Show backups & hidden")
             (jetpacs-action "jetpacs.files.toggle-hidden")
             :icon (if jetpacs-files-show-hidden
                       "visibility_off"
                     "visibility")))
      :icon "tune")
     :name "Explorer view and sort options")))

(defun jetpacs-files-browser-top-actions (&optional directory explorer-menu)
  "Return the standard Files browser top-bar actions.
Includes the Locations switcher menu (when multiple roots are available),
optional EXPLORER-MENU (`Sort' and `Show hidden'), and the New file or
folder (`jetpacs.files.new') button scoped to DIRECTORY."
  (let ((new-args (and (stringp directory)
                       (jetpacs-files--wire-safe-p directory)
                       (list :dir directory))))
    (append
     (and-let* ((locations (jetpacs-files--locations-menu)))
       (list locations))
     (when explorer-menu
       (list (jetpacs-files-explorer-menu directory)))
     (list (jetpacs-icon-button
            "add"
            (if new-args
                (jetpacs-action "jetpacs.files.new" :args new-args)
              (jetpacs-action "jetpacs.files.new"))
            :content-description "New file or folder")))))

(declare-function jetpacs-launcher-button "jetpacs-launcher" ())
(defvar jetpacs-chrome-drawer-function)

(defun jetpacs-files--screen (back &optional fab)
  "The chrome root screen builder.
The launcher button YIELDS to the S8 drawer: with the seam installed
this root wears the composed host drawer, and a top-bar Apps icon
would duplicate the drawer's Apps row.  In an apps-less session the
seam is nil and the button remains this screen's only path to the
switcher — read at BUILD time, so load order cannot strand it.

BACK is normally nil on Files' native root.  A caller that presents the
same native browser as a sanctioned guest receives chrome's local back
descriptor here; the browser remains implemented and owned by Jetpacs.
FAB, when non-nil, is an explicitly authored guest adornment supplied by
that caller.  It is presentation policy only; Files never infers it from
the host surface or assumes the guest owner's application."
  (jetpacs-chrome-screen "Files" (jetpacs-files--body)
                         :back back
                         :actions
                         (append
                          (jetpacs-files-browser-top-actions nil t)
                          (when (and (featurep 'jetpacs-launcher)
                                     (null jetpacs-chrome-drawer-function))
                            (list (jetpacs-launcher-button))))
                         :fab fab
                         :on-refresh (jetpacs-action "jetpacs.files.refresh")))

;;;; Content search (F2)
;;
;; A pure-elisp scan: portable (no external grep on Android) and
;; bounded four ways — hit cap, examined-file cap, per-file size cap,
;; and a NUL-in-the-first-KiB binary guard — plus an exclude list for
;; VCS/build trees.  The QUERY IS A LITERAL, never compiled into a
;; regexp: SPEC amendment #137's lesson is that an exposed pattern
;; grammar is received interpretation, and a C-level regexp match never
;; yields to timers.  The walk is iterative and CHUNKED on timers (the
;; poc enumerated the whole tree before its cap even started counting),
;; and it NEVER crosses a symlink — the guard validated the start
;; directory, and a link out of the sandbox must not let the scan read
;; what `jetpacs.files.open' would refuse to open.

(defcustom jetpacs-files-grep-max-hits 200
  "Content search stops after this many matching lines."
  :type 'integer :group 'jetpacs)

(defcustom jetpacs-files-grep-max-files 2000
  "Content search stops after examining this many files.
Search from a subdirectory rather than a root to keep scans quick."
  :type 'integer :group 'jetpacs)

(defcustom jetpacs-files-grep-max-file-bytes (* 1024 1024)
  "Files larger than this are skipped by the content search."
  :type 'integer :group 'jetpacs)

(defcustom jetpacs-files-grep-max-query-chars 200
  "Ceiling on the submitted query's length.
The query is peer content; its interpretation cost is bounded before
any work happens (the SPEC #138 discipline), independent of the
transport's own message limits."
  :type 'integer :group 'jetpacs)

(defcustom jetpacs-files-grep-exclude-dirs
  '(".git" ".hg" ".svn" "node_modules" ".gradle" "build" "dist" "target")
  "Directory names the content search never descends into."
  :type '(repeat string) :group 'jetpacs)

(defcustom jetpacs-files-grep-items-per-tick 25
  "Queue items (files or directories) one timer tick processes.
The chunk size trades scan latency against event-loop stalls; each tick
ends by re-arming a short timer, so the socket filter and the dispatch
pump keep breathing under a large tree."
  :type 'integer :group 'jetpacs)

(defvar jetpacs-files--grep-request nil
  "The search the results screen shows: (:query Q :dir D :surface S), or nil.
Written only by `jetpacs.files.grep' after the guard has passed.")

(defun jetpacs-files--grep-file (file query hits-left)
  "Matching lines of FILE for literal QUERY, at most HITS-LEFT.
Case-insensitive, one hit per line, each hit (FILE LINE TEXT) with TEXT
capped at 200 chars.  A NUL in the first KiB marks a binary: no line
of it is worth showing, and its \"lines\" can be enormous."
  (when (> hits-left 0)
    (with-temp-buffer
      (when (ignore-errors (insert-file-contents file) t)
        (goto-char (point-min))
        (unless (search-forward "\0" (min 1024 (point-max)) t)
          (goto-char (point-min))
          (let ((case-fold-search t)
                (out '()))
            (while (and (> hits-left 0) (search-forward query nil t))
              (push (list file (line-number-at-pos)
                          (buffer-substring-no-properties
                           (line-beginning-position)
                           (min (line-end-position)
                                (+ (line-beginning-position) 200))))
                    out)
              (cl-decf hits-left)
              (end-of-line))
            (nreverse out)))))))

(defun jetpacs-files--grep-start (dir query resolve)
  "Begin the chunked scan of DIR for literal QUERY; RESOLVE gets the result.
The `jetpacs-async' loader body: returns a cancel thunk, calls RESOLVE
at most once with (:query Q :dir D :hits ((FILE LINE TEXT)...)
:truncated BOOL), hits sorted by file then line.  Each tick processes
`jetpacs-files-grep-items-per-tick' queue items and re-arms a short
timer, so a large tree never wedges the event loop; the cancel thunk
kills the timer, so an evicted entry (screen left, query superseded,
owner torn down) stops paying immediately."
  (let ((queue (ignore-errors
                 (directory-files dir t directory-files-no-dot-files-regexp t)))
        (files 0) (hits '()) (nhits 0)
        (truncated nil) (timer nil) (dead nil))
    (cl-labels
        ((finish ()
           (unless dead
             (setq dead t)
             (funcall resolve
                      (list :query query :dir dir
                            :hits (sort (nreverse hits)
                                        (lambda (a b)
                                          (if (equal (car a) (car b))
                                              (< (cadr a) (cadr b))
                                            (string< (car a) (car b)))))
                            :truncated truncated))))
         (step ()
           (setq timer nil)
           (unless dead
             (let ((budget jetpacs-files-grep-items-per-tick))
               (while (and queue (> budget 0) (not truncated))
                 (cl-decf budget)
                 (let ((path (pop queue)))
                   (cond
                    ;; Never cross a link — see the section comment.
                    ((file-symlink-p path) nil)
                    ((file-directory-p path)
                     (unless (member (file-name-nondirectory
                                      (directory-file-name path))
                                     jetpacs-files-grep-exclude-dirs)
                       (setq queue
                             (nconc queue
                                    (ignore-errors
                                      (directory-files
                                       path t
                                       directory-files-no-dot-files-regexp t))))))
                    (t
                     (cl-incf files)
                     (cond
                      ((> files jetpacs-files-grep-max-files)
                       (setq truncated t))
                      ;; Backups and auto-saves are stale copies: they
                      ;; double every hit.
                      ((or (backup-file-name-p path)
                           (auto-save-file-name-p
                            (file-name-nondirectory path)))
                       nil)
                      ;; A FIFO/socket/device blocks in open(2) FOREVER
                      ;; inside a non-yielding tick — no timer can
                      ;; interrupt it.  Symlinks were already dropped at
                      ;; the top, so the follow in `file-regular-p' is
                      ;; moot here.
                      ((not (file-regular-p path)) nil)
                      ((not (let ((size (file-attribute-size
                                         (file-attributes path))))
                              (and size
                                   (<= size jetpacs-files-grep-max-file-bytes))))
                       nil)
                      ((not (file-readable-p path)) nil)
                      (t
                       (dolist (hit (jetpacs-files--grep-file
                                     path query
                                     (- jetpacs-files-grep-max-hits nhits)))
                         (push hit hits)
                         (cl-incf nhits))
                       (when (>= nhits jetpacs-files-grep-max-hits)
                         (setq truncated t))))))))
               (if (or truncated (null queue))
                   (finish)
                 (setq timer (run-at-time 0.01 nil #'step)))))))
      (setq timer (run-at-time 0.01 nil #'step))
      (lambda ()
        (setq dead t)
        (when (timerp timer)
          (cancel-timer timer)
          (setq timer nil))))))

(defun jetpacs-files--grep-hit-card (dir hit)
  "One result card for HIT (FILE LINE TEXT), relative to DIR.
The tap re-enters through `jetpacs.files.open', so the sandbox guard
runs again on arrival; a wire-unsafe FILE renders inert (F1's rule)."
  (pcase-let* ((`(,file ,line ,text) hit)
               (name (jetpacs-scalar-text (file-name-nondirectory file)))
               (rel (file-name-directory (file-relative-name file dir)))
               (safe (jetpacs-files--wire-safe-p file))
               (snippet (jetpacs-scalar-text (string-trim text))))
    (jetpacs-with-attrs
     (jetpacs-card
      (list (jetpacs-column
             (apply #'jetpacs-row
                    (append
                     (list (jetpacs-with-attrs
                            (apply #'jetpacs-column
                                   (append
                                    (list (jetpacs-text name))
                                    (when (and rel (not (string-empty-p rel)))
                                      (list (jetpacs-text
                                             (jetpacs-scalar-text rel)
                                             :style "caption")))
                                    (list :spacing 2)))
                            :weight 1))
                     (list (jetpacs-text (format "L%d" line) :style "caption"))
                     (list :align "center" :spacing 12)))
             ;; 16.2: `rich_text' is not Core; degrade the mono snippet.
             (if (jetpacs-node-advertised-p "rich_text")
                 (jetpacs-rich-text (list (jetpacs-span snippet :mono t)))
               (jetpacs-text snippet :style "caption"))
             :spacing 4))
      :on-tap (and safe
                   (jetpacs-action "jetpacs.files.open"
                                   :args (list :path file))))
     :key (jetpacs-wire-id "g" (format "%s:%d" file line)))))

(defun jetpacs-files--grep-cards (result)
  "The results body for a finished scan RESULT."
  (let ((query (plist-get result :query))
        (dir (plist-get result :dir))
        (hits (plist-get result :hits)))
    (if (null hits)
        (jetpacs-empty-state :icon "manage_search"
                             :title "No matches"
                             :caption (format "\"%s\" under %s"
                                              (jetpacs-scalar-text query)
                                              (jetpacs-scalar-text
                                               (abbreviate-file-name dir))))
      (apply #'jetpacs-lazy-column
             (jetpacs-text (format "%d matching line%s%s"
                                   (length hits)
                                   (if (= (length hits) 1) "" "s")
                                   (if (plist-get result :truncated)
                                       " — stopped early, narrow the search"
                                     ""))
                           :style "caption")
             (mapcar (lambda (hit) (jetpacs-files--grep-hit-card dir hit))
                     hits)))))

(defun jetpacs-files--grep-screen (back)
  "Builder for the pushed search-results screen.
Asks `jetpacs-async' for the scan keyed on (dir, query): the first build
starts the loader and shows progress, the completion re-pushes the
owner, the next build reads the cached result — and a build that stops
asking (back tapped, new query pushed) lets the sweep cancel the scan."
  (jetpacs-chrome-screen
   "Search"
   (let ((req jetpacs-files--grep-request))
     (if (null req)
         (jetpacs-empty-state :icon "search" :title "No search"
                              :caption "Submit a search from the browser")
       (let ((dir (plist-get req :dir))
             (query (plist-get req :query))
             (surface (plist-get req :surface)))
         ;; Ownership and presentation are deliberately separate.  The
         ;; cache/scan belongs to Files and is cancelled by Files teardown;
         ;; the ready rebuild must target the surface that contains this
         ;; screen, which may be a downstream app's sanctioned guest host.
         ;; SURFACE is part of the key because PUSH-TARGET is first-sight
         ;; state: the same literal search can be open natively and as a
         ;; guest without either completion refreshing the other screen.
         (pcase (jetpacs-async (list 'jetpacs-files-grep surface dir query)
                               (lambda (resolve _reject)
                                 (jetpacs-files--grep-start dir query resolve))
                               :owner jetpacs-files-owner
                               :push-target surface)
           (`(error . ,e)
            (jetpacs-empty-state :icon "error" :title "Search failed"
                                 :caption e))
           (`(ready . ,result) (jetpacs-files--grep-cards result))
           (_ (jetpacs-column
               (jetpacs-progress)
               (jetpacs-text (format "Searching for \"%s\"…"
                                     (jetpacs-scalar-text query))
                             :style "caption")
               :spacing 8))))))
   :back back))


;;;; The editor (F4) — a three-rung ladder
;;
;; SYNCHRONIZED -> PLAIN -> READ VIEW, and the top rung is the DEFAULT
;; for files that qualify.  G4 (the editor<->buffer binding decision D-1
;; deferred) lands here: the device edits a real Emacs buffer through
;; `ebp-sync', so keystrokes are splices, the buffer's own completions,
;; flymake diagnostics, font-lock colours and eldoc ride back, and the
;; save writes the buffer.
;;
;; The PLAIN rung is not obsolete and is not a fallback for failure — it
;; is the honest answer for the files sync cannot host: the two bounds
;; `jetpacs-files--editor-cap' derives exist because the seed rides the
;; surface push and the save returns as ONE event, and NEITHER is true
;; under sync, where the seed is a reconnect seed and edits are deltas.
;; The governing bound there is `max_editor_bytes' (SPEC 19, amendment
;; #84), which is larger.  So a file between the two ceilings stays on
;; the plain editor rather than losing an editor entirely.
;;
;; An mtime stamp rides the save descriptor on both rungs, so a save
;; over a file that changed underneath answers `stale' instead of
;; clobbering it.  Files neither rung can host honestly fall back to the
;; read-only buffer host.

(defun jetpacs-files--editor-cap ()
  "Byte ceiling for a file the plain editor may host.
Two wire bounds gate a local editor: the seed rides the surface push
\(`max_frame_bytes', SHARED with every other screen in the multi_view),
and the save must come back as ONE `event.action'
\(`jetpacs-max-event-bytes' — B11; the Companion drops anything bigger
with only a local diagnostic).  JSON escaping can double the content
and the seed is not the frame's only tenant, so the ceiling is
\(min of both bounds - headroom) / 4 — on the minimum-conforming floor
\(262144) that is ~60 KiB, which covers the init.el use-case this rung
exists for, and it scales with a richer Companion.  Always bounded by
`jetpacs-files-max-bytes'; offline the custom cap alone (nothing can
push anyway)."
  (let* ((event (jetpacs-max-event-bytes))
         (frame (cdr (jetpacs-buffer-budgets)))
         (wire (cond ((and event frame) (min event frame))
                     (event event)
                     (frame frame))))
    (if wire
        (min jetpacs-files-max-bytes (max 1024 (/ (- wire 16384) 4)))
      jetpacs-files-max-bytes)))

(defun jetpacs-files--sync-cap (client)
  "Byte ceiling for a file the SYNCHRONIZED editor may host.
The §19 bound, not the plain editor's: `max_editor_bytes' (SPEC 19,
amendment #84 — REQUIRED when `editor.sync' is granted, at least 65536)
governs the document, and `ebp-client-edit-apply' already enforces it
locally on every splice with a synthetic 1201 `editor-too-large'.  The
plain rung's /4 JSON-escape division and its `max_event_bytes' term do
not apply to the document seed.  Inline toolbars save via a metadata-only
action; legacy registered toolbar IDs retain the full-text on_save path.
Still bounded by `jetpacs-files-max-bytes', the absolute ceiling a
generous Companion cannot raise."
  (let ((limit (plist-get (ebp-client-limits client) :max_editor_bytes)))
    (and limit (min jetpacs-files-max-bytes limit))))

(defun jetpacs-files--document-id (true)
  "The SPEC 19 document identifier for TRUE — EXTENSION-PRESERVING.
Deliberately NOT `jetpacs-wire-id', which appends the sha1 LAST: the
document id is what `ebp-complete--mode-for' matches against
`auto-mode-alist' to pick the shadow's major mode, so a hash-tailed id
silently downgrades every synced file to `fundamental-mode' and no
completions.  The hash keeps ids unique and path-free (SPEC 19.3
requires an Emacs-assigned id, never a raw Companion-supplied path);
`:' and `.' are legal SPEC 4.4 characters and the id begins alnum."
  (concat "doc:" (substring (sha1 true) 0 16)
          (or (file-name-extension true t) "")))

(defun jetpacs-files--syntax-for (true)
  "The SPEC 17.4 `syntax' language for TRUE, or nil.
First-paint only: once a buffer is attached, Emacs's own font-lock runs
arrive as `fontify.show' and WIN over the client tokenizer.  It still
matters — it is what colours the editor before the first push lands,
and the whole of it for a plain-rung file."
  (pcase (downcase (or (file-name-extension true) ""))
    ((or "el" "elc") "elisp")
    ("org" "org")
    ((or "md" "markdown") "markdown")
    ("py" "python")
    ("rs" "rust")
    ((or "sh" "bash") "shell")
    ((or "c" "h") "c")
    ((or "cc" "cpp" "hpp") "cpp")
    (_ nil)))

(defun jetpacs-files--mtime-stamp (path)
  "PATH's modification time as an opaque comparable string, or nil.
Microsecond textual form, compared by `equal' only and never parsed —
the same file state always yields the same string, and nil (the file
is gone) can never equal a stamp."
  (when-let* ((mt (file-attribute-modification-time
                   (file-attributes path))))
    (format-time-string "%s.%6N" mt)))

(defun jetpacs-files--synced-buffer (true)
  "The live buffer bound to TRUE's SPEC 19 editor session, or nil.
Nil is the PLAIN leg, where the frame's `value' is the whole content
and the save writes it.  Non-nil is the SYNCHRONIZED leg, where the
buffer is the authority and `value' is a mirror of it — every device
keystroke already arrived as an `edit.apply', so a save is a write, not
a transfer.  Keyed off the current edit record, so a save for some
other path never finds a session."
  (let ((req jetpacs-files--edit))
    (when (and req (equal (plist-get req :path) true))
      (when-let* ((client (jetpacs-client))
                  (doc (plist-get req :document))
                  (eid (plist-get req :editor-id)))
        (ebp-sync-buffer client doc eid)))))

(defun jetpacs-files--read-fallback (true surface reason &optional mark-pos)
  "Show TRUE through the buffer host; explain REASON when it surprises.
`binary' and `unencodable' stay quiet — a read view is simply what
those files get — but a text file refused for size or for unsaved
desktop edits would otherwise look broken.  MARK-POS is forwarded to
the generic buffer navigator as its initial scroll target."
  (pcase reason
    ('oversize
     (jetpacs-shell-notify "Too large to edit here — read-only" surface))
    ('desktop-modified
     (jetpacs-shell-notify "Unsaved desktop edits — read-only" surface)))
  (condition-case err
      ;; Device-originated opens apply only :safe file-local variables —
      ;; the desktop query UX has no device counterpart; an explicit nil
      ;; stays nil.
      (let* ((enable-local-variables (and enable-local-variables :safe))
             (buf (find-file-noselect true)))
        (jetpacs-navigate-buffer buf surface nil mark-pos))
    (error
     (jetpacs-shell-notify "Could not open that file" surface)
     (message "jetpacs-files: open failed: %s"
              (jetpacs-error-label err)))))

(defun jetpacs-files--sync-cap-for (true)
  "The synchronized rung's byte ceiling for TRUE, or nil when it is off.
Nil means the ladder skips straight to the plain rung: the toggle is
off, no client is attached, `editor.sync' is not granted, this
Companion does not advertise the `editor' node, or it negotiated no
`max_editor_bytes'."
  (ignore true)
  (when-let* ((client (and jetpacs-files-sync-editor (jetpacs-client))))
    (and (jetpacs-granted-p "editor.sync" client)
         (jetpacs-node-advertised-p "editor" :app)
         (jetpacs-files--sync-cap client))))

(defun jetpacs-files--on-edit-open (client document editor-id _seed prior)
  "Move the device caret to `:pending-cursor' when a fresh session opens.
Only acts on a fresh session (`prior' nil) matching `jetpacs-files--edit' so
resynchronizations never yank the user's live caret."
  (let ((req jetpacs-files--edit))
    (when (and (null prior)
               req
               (equal (plist-get req :document) document)
               (equal (plist-get req :editor-id) editor-id)
               (integerp (plist-get req :pending-cursor)))
      (let ((cursor (plist-get req :pending-cursor)))
        (setq jetpacs-files--edit (plist-put req :pending-cursor nil))
        (ebp-client-edit-move client document editor-id cursor)))))

(defun jetpacs-files--sync-attach (true)
  "Upgrade TRUE's already-recorded edit to the SYNCHRONIZED rung, or not.
NEVER SIGNALS.  The synchronized rung is an upgrade over an editor that
already works, so anything that goes wrong here degrades to the plain
one rather than costing the user the screen.

Runs from `jetpacs-files--edit-open' and NEVER from the screen builder:
`jetpacs-chrome--build' rebuilds the whole stack on every push, so an
attach in the builder would re-run its detach/erase/adopt on every
re-push — including the save handler's — and drop unflushed edits each
time.  Attaching BEFORE the push also lands the routing entry before
the Companion opens the session on node presence, so `edit.open' finds
a bound buffer and the annotation riders arm on the reseed."
  (condition-case err
      (let* ((client (jetpacs-client))
             (doc (jetpacs-files--document-id true))
             ;; The editor id on the wire is the NODE id, because that is
             ;; what the Companion stamps into `edit.open'/`edit.delta'.
             ;; Minted here from the same base the builder claims, so the
             ;; routing key `ebp-sync-attach' registers is the key the
             ;; frames arrive under — a mismatch here is silent and total:
             ;; the session opens, the phone edits, and nothing ever
             ;; reaches the buffer.
             (eid (jetpacs-wire-id "fedit" true))
             (mark-pos (plist-get jetpacs-files--edit :mark-pos))
             ;; Device-originated opens apply only :safe file-local
             ;; variables — the same rule the read fallback applies.
             (buf (let ((enable-local-variables
                         (and enable-local-variables :safe)))
                    (find-file-noselect true)))
             (pending-cursor nil)
             (seed (with-current-buffer buf
                     ;; POC 1's prepare-real-buffer discipline: phone
                     ;; keystrokes must not litter #autosave# files —
                     ;; the phone's explicit Save owns persistence.
                     (setq-local buffer-auto-save-file-name nil)
                     ;; WIDEN, the same way the save at the other end
                     ;; does.  THIS LINE DECIDES WHAT THE §19 MIRROR
                     ;; MEANS, and every offset on the wire — the
                     ;; outbound `(1- beg)', diagnostics, fontify runs,
                     ;; the inbound splice — is a whole-DOCUMENT offset.
                     ;; Seeded from the accessible portion instead, the
                     ;; mirror was a fragment while the coordinates
                     ;; stayed absolute: not an edge case, a guaranteed
                     ;; shift of `(1- (point-min))' on every splice.
                     (save-restriction
                       (widen)
                       (when (integerp mark-pos)
                         (goto-char (min (max mark-pos (point-min))
                                         (point-max)))
                         (setq pending-cursor (1- (point))))
                       (buffer-substring-no-properties
                        (point-min) (point-max))))))
        ;; The BUFFER is the seed, not the disk: a visiting buffer with
        ;; unsaved desktop edits is exactly the case sync handles best,
        ;; and seeding from its own text is what makes the reseed a
        ;; no-op instead of a silent revert.  The gates below read the
        ;; same widened seed on purpose: a NUL or an unencodable char
        ;; hidden outside the restriction otherwise passed the check
        ;; that exists to keep it out of the round trip, and the widened
        ;; save then wrote exactly those bytes.
        (unless (or (string-search "\0" seed)
                    (not (jetpacs-files--wire-safe-p seed)))
          (ebp-sync-attach client doc eid buf)
          (cl-pushnew #'jetpacs-files--on-edit-open
                      (ebp-client-edit-open-functions client))
          ;; Amendment #169 (R3), the author-time half of the sender-omit
          ;; rule: this editor presents in the files APP surface, so its
          ;; completion replies may carry `kind' exactly when the app
          ;; profile advertises the member-gating feature — evaluated
          ;; against the LIVE welcome (the bare predicate fails open
          ;; offline, which is the wrong direction for a sender MUST).
          (when (fboundp 'ebp-complete-set-editor-kinds)
            (ebp-complete-set-editor-kinds
             doc eid
             (and client
                  (jetpacs-feature-advertised-p
                   "editor.candidate_kind" :app))))
          ;; When re-targeting an already-open session on the same document,
          ;; `edit.open' will not fire again; move the live caret directly.
          (when (and (integerp pending-cursor)
                     (ebp-client-editor-text client doc eid))
            (let ((target pending-cursor))
              (setq pending-cursor nil)
              (run-at-time
               0 nil
               (lambda ()
                 (when (and (ebp-client-editor-text client doc eid))
                   (ebp-client-edit-move client doc eid target))))))
          (setq jetpacs-files--edit
                (list :path true :seed seed
                      :disk-seed (plist-get jetpacs-files--edit :disk-seed)
                      :mtime (plist-get jetpacs-files--edit :mtime)
                      :coding (plist-get jetpacs-files--edit :coding)
                      :mark-pos mark-pos
                      :pending-cursor pending-cursor
                      :return-action
                      (plist-get jetpacs-files--edit :return-action)
                      :document doc :editor-id eid :buffer buf
                      :binding (symbol-name (gensym "files-binding-"))))
          t))
    (error
     (message "jetpacs-files: live editing unavailable: %s"
              (jetpacs-error-label err))
     nil)))

(defun jetpacs-files--edit-open (true surface &optional mark-pos return-action)
  "Open TRUE in an editor, or fall back to the read view.
Eligible files use the SYNCHRONIZED SPEC 19 editor or the PLAIN
seed-and-save editor.  Oversize text uses bounded source pages; other
ineligible content uses the read-only buffer host.
Runs in a flow continuation.  Returns the fallback reason symbol, or
nil when an editor screen was pushed.  A non-regular file (FIFO,
socket, device) is refused OUTRIGHT — both this read and the
fallback's `find-file-noselect' would block in open(2) forever, and
no in-process timer can interrupt that.  A PATH the wire cannot carry
byte-identically never seeds the editor either (the Commentary's
`:args' rule — the save descriptor would take the push down); the
read fallback hosts it.  A file whose CONTENT the wire cannot carry
is likewise never editable through it — the round-trip would corrupt
exactly the bytes `jetpacs-scalar-text' replaces — and a NUL marks a
binary whose \"text\" is not worth a seed.  The file's own coding is
captured off the read and stored with the seed, so the save can write
the file back in it.

MARK-POS is an optional whole-buffer position retained in the edit context
for a reader adapter, or forwarded to the plain buffer fallback.
RETURN-ACTION, when non-nil, replaces the editor's ordinary local Back
descriptor.  It is caller-authored cross-surface presentation policy: Files
stores and renders the descriptor but never interprets it.

The SIZE gate takes whichever rung reaches higher, because the two
ceilings measure different things (see the section Commentary), and a
modified desktop buffer refuses only the rungs that would LOSE its
text — the synchronized rung seeds from the buffer, so it keeps them."
  (let* ((cap (jetpacs-files--editor-cap))
         (sync-cap (jetpacs-files--sync-cap-for true))
         (size (or (file-attribute-size (file-attributes true)) 0))
         (syncable (and sync-cap (<= size sync-cap)))
         (buf (get-file-buffer true))
         (coding nil)
         (reason
          (cond
           ((not (file-regular-p true)) 'not-a-file)
           ((and (jetpacs-files-external-media-p true)
                 (jetpacs-files-can-open-external-p))
            'external)
           ((not (jetpacs-files--wire-safe-p true)) 'unencodable)
           ((> size (max cap (or sync-cap 0))) 'oversize)
           ((and buf (buffer-modified-p buf) (not syncable))
            'desktop-modified)
           (t (let ((content (with-temp-buffer
                               (insert-file-contents true)
                               (setq coding last-coding-system-used)
                               (buffer-string))))
                (cond
                 ((string-search "\0" content) 'binary)
                 ((not (jetpacs-files--wire-safe-p content)) 'unencodable)
                 ((> size cap)
                  ;; Past the plain rung's ceiling: sync or nothing.
                  (setq jetpacs-files--edit
                        (list :path true :seed content :disk-seed content
                              :mtime (jetpacs-files--mtime-stamp true)
                              :coding coding :mark-pos mark-pos
                              :return-action return-action))
                  (if (and syncable (jetpacs-files--sync-attach true))
                      nil
                    (setq jetpacs-files--edit nil)
                    'oversize))
                 (t (setq jetpacs-files--edit
                          (list :path true :seed content :disk-seed content
                                :mtime (jetpacs-files--mtime-stamp true)
                                :coding coding :mark-pos mark-pos
                                :return-action return-action))
                    (when syncable (jetpacs-files--sync-attach true))
                    nil)))))))
    (cond
     ;; NEVER the fallback for a non-regular file: its
     ;; `find-file-noselect' is the same blocking open.
     ((eq reason 'not-a-file)
      (jetpacs-files--op-notify-refused "Open" 'not-a-file surface))
     ((or (eq reason 'external)
          (and (eq reason 'binary) (jetpacs-files-can-open-external-p)))
      (jetpacs-files-open-external true "view" surface))
     ((eq reason 'oversize)
      (require 'jetpacs-document)
      (jetpacs-document-open true surface mark-pos return-action))
     (reason
      (jetpacs-files--read-fallback true surface reason mark-pos))
     (t
      (condition-case err
          (jetpacs-chrome-push-screen surface "edit"
                                      #'jetpacs-files--edit-screen)
        (error (message "jetpacs-files: edit push failed: %s"
                        (jetpacs-error-label err))))))
    reason))

(defun jetpacs-files-ensure-current-editor (&optional path)
  "Refresh the current PATH edit record and live sync binding from its buffer.
Called before transitioning from a rendered reader presentation back into
text editing.  When a previous reader toggle closed the Companion's SPEC 19
session (`edit.close' -> `ebp-sync-detach'), or when an earlier narrowed
subtree downgraded the session, this re-attaches `ebp-sync' and mints a
fresh `:binding' while seeding from the live widened buffer so unsaved
buffer edits survive intact.  When the buffer was saved in-process by a
reader mutation, `:disk-seed' and `:mtime' refresh as well.  Return non-nil
when PATH matches the current non-paged edit record."
  (let* ((req jetpacs-files--edit)
         (current (plist-get req :path)))
    (when (and current
               (null (plist-get req :paged))
               (or (null path)
                   (jetpacs-files--same-local-path-p current path)))
      (let* ((buf (let ((b (plist-get req :buffer)))
                    (if (buffer-live-p b) b (get-file-buffer current))))
             (live-text (and (buffer-live-p buf)
                             (with-current-buffer buf
                               (save-restriction
                                 (widen)
                                 (buffer-substring-no-properties
                                  (point-min) (point-max)))))))
        (when (and (buffer-live-p buf)
                   (not (buffer-modified-p buf))
                   (stringp live-text))
          (setq req (plist-put
                     (plist-put (copy-sequence req) :disk-seed live-text)
                     :mtime (jetpacs-files--mtime-stamp current)))
          (setq jetpacs-files--edit req))
        (let* ((sync-cap (jetpacs-files--sync-cap-for current))
               (size (if (stringp live-text)
                         (string-bytes live-text)
                       (or (file-attribute-size (file-attributes current)) 0)))
               (wire-ok (or (null live-text)
                            (and (not (string-search "\0" live-text))
                                 (jetpacs-files--wire-safe-p live-text))))
               (syncable (and sync-cap (<= size sync-cap) wire-ok)))
          (cond
           (syncable
            (if (jetpacs-files--synced-buffer current)
                (when (stringp live-text)
                  (setq jetpacs-files--edit
                        (plist-put (copy-sequence jetpacs-files--edit)
                                   :seed live-text)))
              (unless (jetpacs-files--sync-attach current)
                (jetpacs-files-downgrade-current-editor current))))
           (t
            (if (or (plist-get req :document) (buffer-live-p buf))
                (jetpacs-files-downgrade-current-editor current)
              (when (stringp live-text)
                (setq jetpacs-files--edit
                      (plist-put (copy-sequence jetpacs-files--edit)
                                 :seed live-text)))))))
        t))))

(defun jetpacs-files--edit-screen (back)
  "Builder for the pushed editor screen, with all app seams applied.
Reads the edit record and NEVER attaches: the chrome rebuilds the whole
stack on every push, so a binding made here would be remade — and its
predecessor's unflushed edits discarded — on every re-push.

The NODE id stays `jetpacs-wire-id': it is the SPEC 16.1 presentation
identity that keeps the session alive across surface replacements.  The
DOCUMENT id is a separate, extension-preserving mint, for the reason
`jetpacs-files--document-id' records.  `:value' rides along even under
sync, because SPEC 19.3 keeps it as a seed for a NEW session — the
reconnect-over-a-cached-snapshot case — while forbidding a later
snapshot from replacing live text."
  (let ((req jetpacs-files--edit))
    (cond
     ((plist-get req :paged) (jetpacs-document-screen back))
     ((null req)
      (jetpacs-chrome-screen
       "Edit" (jetpacs-empty-state :icon "edit_off" :title "Nothing being edited")
       :back back))
     (t
      ;; Amendment #169 (R3): re-register the kind verdict on EVERY
      ;; build — the registry's own invariant.  The sync-attach
      ;; registration alone goes stale on exactly this builder's
      ;; reconnect-over-a-cached-snapshot path (a new session opens over
      ;; the same doc/eid with no re-attach), and a stale `allowed'
      ;; against a downgraded welcome is a sender MUST violation whose
      ;; symptom is a silently dead dropdown.  A pure table write, so
      ;; the builder's never-attach rule is untouched.
      (when (and (fboundp 'ebp-complete-set-editor-kinds)
                 (plist-get req :document) (plist-get req :editor-id))
        (ebp-complete-set-editor-kinds
         (plist-get req :document) (plist-get req :editor-id)
         (and (jetpacs-client)
              (jetpacs-feature-advertised-p "editor.candidate_kind" :app))))
      (let* ((path (plist-get req :path))
             (document (plist-get req :document))
             (jetpacs-files-editor-context req)
             (toolbar
              (or (run-hook-with-args-until-success
                   'jetpacs-files-editor-toolbar-functions path)
                  (and jetpacs-files-editor-toolbar-function
                       (funcall jetpacs-files-editor-toolbar-function path))))
             (buffer-save (and document (not (stringp toolbar))))
             (dirty (and buffer-save
                         (let ((buf (plist-get req :buffer))
                               (disk-seed (plist-get req :disk-seed)))
                           (or (and (buffer-live-p buf) (buffer-modified-p buf))
                               (and (stringp disk-seed)
                                    (not (equal (plist-get req :seed)
                                                disk-seed)))))))
             (toolbar
              (if buffer-save
                  (cons (jetpacs-toolbar-item
                         :label "Save" :icon "save" :bar "top"
                         :on-tap (jetpacs-action
                                  "jetpacs.files.save-buffer"
                                  :args (append
                                         (list :path path :document document
                                               :editor-id (plist-get req :editor-id)
                                               :binding (plist-get req :binding)
                                               :mtime (plist-get req :mtime))
                                         (when dirty '(:dirty t)))))
                        toolbar)
                toolbar))
             (body (or (run-hook-with-args-until-success
                        'jetpacs-files-editor-body-functions path)
                       (jetpacs-column
                        (jetpacs-with-attrs
                         (jetpacs-editor
                          ;; The SAME base the sync attach registered its
                          ;; routing key under (see `jetpacs-files--sync-attach').
                          (jetpacs-claim-node-id
                           (or (plist-get req :editor-id)
                               (jetpacs-wire-id "fedit" path)))
                          :document document
                          ;; An `fboundp'/`boundp' seam, never a require:
                          ;; `jetpacs-connect' adopts the capf harvester
                          ;; when it is loaded, and asking for completions
                          ;; nothing can answer only buys round trips.
                          :complete (and document
                                         (fboundp 'ebp-complete-edit-complete)
                                         (bound-and-true-p ebp-complete-enabled)
                                         t)
                          :syntax (jetpacs-files--syntax-for path)
                          :value (plist-get req :seed)
                          ;; The user's line-number preference, as every
                          ;; other editor host honors it.  Absent when off,
                          ;; which is the SPEC default, not an explicit false.
                          :line-numbers (and jetpacs-line-numbers t)
                          :toolbar toolbar
                          :on-save (unless buffer-save
                                     (jetpacs-action "jetpacs.files.save"
                                                     :args (list :path path
                                                                 :mtime (plist-get req :mtime)))))
                         :weight 1)
                        :fill t)))
             (actions (apply #'append
                             (mapcar (lambda (f) (funcall f path))
                                     jetpacs-files-editor-actions-functions)))
             (fab (or (run-hook-with-args-until-success
                       'jetpacs-files-editor-fab-functions path)
                      (and jetpacs-files-editor-fab-function
                           (funcall jetpacs-files-editor-fab-function path)))))
        (jetpacs-chrome-screen
         (jetpacs-scalar-text (file-name-nondirectory path))
         body
         :actions actions
         :fab fab
         :back (or (plist-get req :return-action) back)))))))

;;;; The five ops (F3)
;;
;; Reaching them: DELETE is a trailing icon-button on every entry row
;; whose descriptor carries SPEC 14.1 `:confirm' — the Companion shows
;; the native confirmation BEFORE creating the event, so the handler
;; never prompts and works without the dialog capability.  The other
;; ops live behind long-press: `jetpacs.files.menu' raises a single
;; 18.1 dialog (the `jetpacs-sections--show-menu' template) whose rows
;; conclude with an op key; the callback re-enters through
;; `jetpacs-flow-begin' — an ebp callback has no dispatch to inherit a
;; flow from, and that seam exists for exactly this stack — and the op
;; prompts (rename's new name, move's destination) bridge to the device
;; from there.  DUPLICATE needs no prompt at all.  NEW rides a top-bar
;; button on the browse screen and prompts the same way.
;;
;; Every op target goes through the guard's `absent' mode, which is
;; what F1 built it for: exists-refusal (never clobber), containment on
;; the RESOLVED name (a rename/move/create target smuggled through an
;; in-root symlink is refused), and the reason symbol travels alone.
;;
;; Every op SOURCE goes through `jetpacs-files--check-op': containment
;; confirmed on BOTH sides — the truename AND the literal entry — and
;; the op then acts on the LITERAL directory entry, never the
;; truename.  Acting on the truename once meant deleting a symlink row
;; recursively wiped the link's TARGET tree; a link is unlinked,
;; relocated, or content-copied (each primitive's native behavior),
;; never followed.

(defvar jetpacs-files--dialog-seq 0
  "Monotonic suffix for ops-menu dialog ids.
The sections lesson: 18.1 answers a REUSED outstanding `dialog_id' with
1201, and an impatient double long-press is exactly that.")

(defun jetpacs-files--duplicate-name (path)
  "A non-colliding \"NAME copy[.EXT]\" sibling path for PATH.
Bumps to \"NAME copy 2\", \"NAME copy 3\", ... until the name is free."
  (let* ((path (directory-file-name path))
         (dir (file-name-directory path))
         (base (file-name-nondirectory path))
         (dir-p (file-directory-p path))
         (stem (if dir-p base (file-name-sans-extension base)))
         (ext (if dir-p "" (or (file-name-extension base t) "")))
         (n 0) target)
    (while (progn
             (setq target (expand-file-name
                           (format "%s copy%s%s" stem
                                   (if (zerop n) "" (format " %d" (1+ n))) ext)
                           dir))
             (file-exists-p target))
      (setq n (1+ n)))
    target))

(defun jetpacs-files--op-notify-refused (op reason surface)
  "The one wording for a guard refusal, so tests can pin it."
  (jetpacs-shell-notify (format "%s refused: %s" op reason) surface))

(cl-defun jetpacs-files--check-op (path &optional (require 'readable))
  "PATH validated for a DESTRUCTIVE op; returns the literal act path.
Containment is confirmed on BOTH sides: the full truename (via
`jetpacs-files--check', REQUIRE as given — the straddle rule) AND the
literal entry — the parent's truename plus the final component — so an
op can neither follow a link out of the sandbox nor unlink an
out-of-sandbox entry that points in.  The returned act path is the
exact directory entry delete/rename/copy touch; links are handled
natively (unlinked, relocated, content-copied), never followed.
REQUIRE defaults like `jetpacs-files--check''s: only when OMITTED —
an explicit nil is containment-only on both sides."
  (jetpacs-files--check path require)
  (let* ((dfn (directory-file-name (expand-file-name path)))
         (parent (file-name-directory dfn)))
    (when (null parent)                 ; "/" — never an op target
      (signal 'ebp-path-refused (list 'outside-roots)))
    (concat (file-name-as-directory (jetpacs-files--check parent nil))
            (file-name-nondirectory dfn))))

(defun jetpacs-files-segment-p (name)
  "Non-nil when NAME is one printable path segment a file can be named.
Not blank, no directory separator, not \".\" or \"..\", no control
characters, and at most 255 bytes.  A name check only: whether the entry
may be created is still `jetpacs-files-create''s root policy."
  (and (stringp name)
       (not (string-blank-p name))
       (equal name (file-name-nondirectory name))
       (not (member name '("." "..")))
       (not (string-match-p "[[:cntrl:]]" name))
       (<= (string-bytes name) 255)))

(defun jetpacs-files-create (path &optional directory)
  "Create a new empty file or DIRECTORY at root-scoped PATH.
PATH must be absent and its parent must already be an authorized directory.
The function never overwrites and returns the new canonical path.  It owns no
dialog, notification, or navigation policy, so applets can safely build their
own confirmation flow around it."
  (let* ((expanded (expand-file-name path))
         (parent (file-name-directory (directory-file-name expanded)))
         (_parent (jetpacs-files--check parent 'directory))
         (target (jetpacs-files--check expanded 'absent)))
    (if directory
        (make-directory target)
      ;; MUSTBENEW=`excl' closes the check/create race: an entry appearing
      ;; after the guard is never overwritten.
      (write-region "" nil target nil 'silent nil 'excl))
    (jetpacs-files--invalidate-browse-cache)
    (file-truename target)))

(defun jetpacs-files-rename (source target)
  "Rename root-scoped SOURCE to absent root-scoped TARGET.
Both the literal SOURCE entry and its resolved target are validated, so a
symlink is renamed as a link and cannot escape the Files allowlist.  Return
TARGET's canonical path after success."
  (let ((act (jetpacs-files--check-op source))
        (destination (jetpacs-files--check (expand-file-name target) 'absent)))
    (rename-file act destination)
    (jetpacs-files--invalidate-browse-cache)
    ;; Preserve the literal directory entry for a renamed symlink.  Resolving
    ;; the final component here would incorrectly return its target instead
    ;; of the entry the caller just moved.
    (expand-file-name destination)))

(defun jetpacs-files-move (source directory)
  "Move root-scoped SOURCE into authorized DIRECTORY without overwriting.
The source basename is retained.  Return the destination's canonical path."
  (let* ((destination-directory
          (jetpacs-files--check (expand-file-name directory) 'directory))
         (name (file-name-nondirectory (directory-file-name source)))
         (target (expand-file-name name
                                   (file-name-as-directory
                                    destination-directory))))
    (jetpacs-files-rename source target)))

(defun jetpacs-files-trash (path)
  "Move root-scoped PATH to the platform trash and return non-nil.
The literal directory entry is validated and moved; symlinks are never
followed.  If the host has no recoverable trash implementation,
`move-file-to-trash' signals and the caller must report the refusal instead
of silently falling back to permanent deletion."
  (let ((act (jetpacs-files--check-op path nil)))
    (unless (or (file-symlink-p act) (file-exists-p act))
      (signal 'file-missing (list "File no longer exists")))
    (move-file-to-trash act)
    (jetpacs-files--invalidate-browse-cache)
    t))

(defun jetpacs-files--op-finish (surface)
  "Re-push SURFACE after an op; already on a timer stack, so directly."
  (jetpacs-files--invalidate-browse-cache)
  (when (fboundp 'ebp-org-cache-invalidate)
    (ebp-org-cache-invalidate))
  (condition-case err
      (jetpacs-shell-push surface)
    (error (message "jetpacs-files: op push failed: %s"
                    (jetpacs-error-label err)))))

(defun jetpacs-files--op-rename (path surface)
  "Rename PATH within its directory; the new name is a bridged prompt.
Runs inside a device flow.  Acts on the LITERAL entry (re-validated at
act time via `jetpacs-files--check-op'): a symlink is renamed as a
link — rename(2) — never followed."
  (let* ((old (file-name-nondirectory (directory-file-name path)))
         (new (string-trim
               (condition-case nil
                   (read-string (format "Rename %s to: " old) old)
                 (quit "")))))
    (cond
     ((string-empty-p new)
      (jetpacs-shell-notify "Rename cancelled" surface))
     ((not (jetpacs-files-segment-p new))
      (jetpacs-shell-notify "Name must be one file name, without '/'"
                            surface))
     (t
      (condition-case err
          (let* ((src (jetpacs-files--check-op path))
                 (target (jetpacs-files--check
                          (expand-file-name new (file-name-directory src))
                          'absent)))
            (rename-file src target)
            (jetpacs-shell-notify (format "Renamed to %s" new) surface))
        (ebp-path-refused
         (jetpacs-files--op-notify-refused "Rename" (cadr err) surface))
        (error (jetpacs-shell-notify
                (format "Rename failed: %s" (jetpacs-error-label err))
                surface))))))
  (jetpacs-files--op-finish surface))

(defun jetpacs-files--op-move (path surface)
  "Move PATH into a destination directory; a bridged prompt names it.
Runs inside a device flow.  Acts on the LITERAL entry (re-validated at
act time via `jetpacs-files--check-op'): a symlink relocates as a
link, never followed."
  (let* ((name (file-name-nondirectory (directory-file-name path)))
         (src-dir (file-name-directory (directory-file-name path)))
         (dest (string-trim
                (condition-case nil
                    (read-string (format "Move %s to directory: " name)
                                 (abbreviate-file-name src-dir))
                  (quit "")))))
    (if (string-empty-p dest)
        (jetpacs-shell-notify "Move cancelled" surface)
      (condition-case err
          (let* ((src (jetpacs-files--check-op path))
                 (destdir (jetpacs-files--check (expand-file-name dest)
                                                'directory))
                 (target (jetpacs-files--check
                          (expand-file-name name (file-name-as-directory destdir))
                          'absent)))
            (rename-file src target)
            (jetpacs-shell-notify
             (format "Moved to %s" (abbreviate-file-name destdir)) surface))
        (ebp-path-refused
         (jetpacs-files--op-notify-refused "Move" (cadr err) surface))
        (error (jetpacs-shell-notify
                (format "Move failed: %s" (jetpacs-error-label err))
                surface)))))
  (jetpacs-files--op-finish surface))

(defun jetpacs-files--op-duplicate (path surface)
  "Copy PATH beside itself under a fresh \"NAME copy\" name; no prompt.
Acts on the LITERAL entry (re-validated at act time via
`jetpacs-files--check-op'); for a file symlink, `copy-file' follows it
natively — the copy is a REGULAR file with the target's content."
  (condition-case err
      (let* ((src (jetpacs-files--check-op path))
             (target (jetpacs-files--check (jetpacs-files--duplicate-name src)
                                           'absent)))
        (if (file-directory-p src)
            (copy-directory src target)
          (copy-file src target))
        (jetpacs-shell-notify
         (format "Duplicated to %s"
                 (jetpacs-scalar-text
                  (file-name-nondirectory (directory-file-name target))))
         surface))
    (ebp-path-refused
     (jetpacs-files--op-notify-refused "Duplicate" (cadr err) surface))
    (error (jetpacs-shell-notify
            (format "Duplicate failed: %s" (jetpacs-error-label err))
            surface)))
  (jetpacs-files--op-finish surface))

(defvar org-element-cache-persistent)
(declare-function vulpea-db-update-file "ext:vulpea-db-extract" (file))
(declare-function vulpea-db-sync-full-scan "ext:vulpea-db" (&optional arg))

(defun jetpacs-files--purge-deleted-entry (act dirp)
  "Kill live buffers visiting deleted ACT (or under it when DIRP) and sync index."
  (let* ((true (condition-case nil (file-truename act) (error act)))
         (dir-prefix (and dirp (file-name-as-directory act)))
         (true-prefix (and dirp (file-name-as-directory true))))
    (dolist (buf (buffer-list))
      (when-let* ((bfn (buffer-file-name buf)))
        (let ((btrue (condition-case nil (file-truename bfn) (error bfn))))
          (when (or (equal bfn act)
                    (equal btrue true)
                    (and dir-prefix (string-prefix-p dir-prefix bfn))
                    (and true-prefix (string-prefix-p true-prefix btrue)))
            (with-current-buffer buf
              (set-buffer-modified-p nil))
            (ignore-errors (kill-buffer buf)))))))
  (when (featurep 'vulpea)
    (let ((org-element-cache-persistent nil))
      (when (and (not dirp) (fboundp 'vulpea-db-update-file))
        (ignore-errors (vulpea-db-update-file act)))
      (when (fboundp 'vulpea-db-sync-full-scan)
        (ignore-errors (vulpea-db-sync-full-scan))))))

(defun jetpacs-files--delete-entry (raw-path surface)
  "Validate and delete RAW-PATH on SURFACE; return action status symbol.
Acts on the literal directory entry (symlink-safe) and invalidates caches
before returning `accepted', `stale', or `rejected'."
  (condition-case err
      (let ((act (jetpacs-files--check-op raw-path nil)))
        (cond
         ((not (or (file-symlink-p act) (file-exists-p act)))
          ;; The row the user confirmed no longer names anything:
          ;; the snapshot is outdated, which is what stale MEANS.
          ;; (A DANGLING link still names an entry — deletable.)
          'stale)
         (t
          (let ((dirp (and (not (file-symlink-p act))
                           (file-directory-p act))))
            (cond
             ;; The explicit symlink leg is mandatory, not just for
             ;; not-following: `delete-directory' RECURSIVE on a
             ;; link skips recursion and rmdirs under `files--force'
             ;; (30.1 files.el) — a silent no-op.
             ((file-symlink-p act) (delete-file act))
             (dirp (delete-directory act t))
             (t (delete-file act)))
            (jetpacs-files--purge-deleted-entry act dirp))
          (jetpacs-shell-notify
           (format "Deleted %s"
                   (jetpacs-scalar-text
                    (file-name-nondirectory (directory-file-name act))))
           surface)
          (jetpacs-files--invalidate-browse-cache)
          (when (fboundp 'ebp-org-cache-invalidate)
            (ebp-org-cache-invalidate))
          'accepted)))
    (ebp-path-refused
     (jetpacs-files--op-notify-refused "Delete" (cadr err) surface)
     'rejected)
    (error
     (jetpacs-shell-notify
      (format "Delete failed: %s" (jetpacs-error-label err)) surface)
     'rejected)))

(defun jetpacs-files--confirm-delete-show (path surface)
  "Show a two-step confirmation dialog before deleting PATH on SURFACE."
  (when-let* ((client (jetpacs-client)))
    (let* ((shown (jetpacs-scalar-text
                   (file-name-nondirectory (directory-file-name path))))
           (dirp (and (not (file-symlink-p path))
                      (file-directory-p path)))
           (heading (if dirp
                        (format "Delete %s and everything in it?" shown)
                      (format "Delete %s?" shown))))
      (ebp-client-dialog-show
       client
       (format "files-del-%s-%d" (abs (sxhash path))
               (cl-incf jetpacs-files--dialog-seq))
       (jetpacs-column
        (jetpacs-text heading :style "title")
        (jetpacs-text "This permanently deletes the item from disk."
                      :style "caption" :color "outline")
        (jetpacs-row
         (jetpacs-button "Cancel" (jetpacs-dialog-dismiss)
                         :variant "tonal")
         (jetpacs-button "Delete" (jetpacs-dialog-submit :value "confirm")
                         :variant "text" :color "error" :icon "delete")
         :spacing 8 :arrange "end")
        :spacing 12)
       :callback
       (lambda (status result _error)
         (when (and (equal status "submitted")
                    (equal (plist-get result :value) "confirm"))
           (jetpacs-flow-begin
            surface
            (lambda ()
              (jetpacs-files--delete-entry path surface)
              (jetpacs-files--op-finish surface)))))))))

(defun jetpacs-files--properties-row (label value &optional selectable)
  "Build one key-value row for `jetpacs-files--properties-show'."
  (jetpacs-column
   (jetpacs-text label :style "label" :color "outline")
   (jetpacs-text (jetpacs-scalar-text value)
                 :style "body" :selectable selectable)
   :spacing 2))

(defun jetpacs-files--properties-show (path surface)
  "Show a file/folder Properties dialog for PATH on SURFACE."
  (when-let* ((client (jetpacs-client)))
    (let* ((attrs (ignore-errors (file-attributes path 'string)))
           (symlink-target (and attrs (stringp (file-attribute-type attrs))
                                (file-attribute-type attrs)))
           (dirp (and (not symlink-target) (file-directory-p path)))
           (shown (jetpacs-scalar-text
                   (file-name-nondirectory (directory-file-name path))))
           (parent (abbreviate-file-name
                    (file-name-directory (directory-file-name path))))
           (kind (if symlink-target
                     (format "Symbolic link → %s" symlink-target)
                   (jetpacs-files-type-label path dirp)))
           (size-str
            (cond
             (dirp
              (pcase-let ((`(,cnt . ,capped)
                           (jetpacs-files-directory-item-count path)))
                (format "%d%s item%s" cnt (if capped "+" "")
                        (if (= cnt 1) "" "s"))))
             (attrs
              (let ((bytes (or (file-attribute-size attrs) 0)))
                (format "%s (%d bytes)"
                        (file-size-human-readable bytes) bytes)))
             (t "Unknown")))
           (mtime (and attrs (file-attribute-modification-time attrs)))
           (mtime-str
            (if mtime
                (format "%s (%s)"
                        (format-time-string "%Y-%m-%d %H:%M" mtime)
                        (jetpacs-files-short-age mtime))
              "Unknown"))
           (modes (or (and attrs (file-attribute-modes attrs)) "Unknown")))
      (ebp-client-dialog-show
       client
       (format "files-props-%s-%d" (abs (sxhash path))
               (cl-incf jetpacs-files--dialog-seq))
       (jetpacs-column
        (jetpacs-text shown :style "title")
        (jetpacs-files--properties-row "Kind" kind)
        (jetpacs-files--properties-row "Location" parent t)
        (jetpacs-files--properties-row "Full path"
                                       (abbreviate-file-name path) t)
        (jetpacs-files--properties-row (if dirp "Contents" "Size") size-str)
        (jetpacs-files--properties-row "Last modified" mtime-str)
        (jetpacs-files--properties-row "Permissions" modes)
        (jetpacs-row
         (jetpacs-button "Copy path"
                         (jetpacs-dialog-submit :value "copy-path")
                         :variant "tonal" :icon "content_copy")
         (jetpacs-button "Close" (jetpacs-dialog-dismiss))
         :spacing 8 :arrange "end")
        :spacing 8)
       :callback
       (lambda (status result _error)
         (when (and (equal status "submitted")
                    (equal (plist-get result :value) "copy-path"))
           (kill-new path)
           (jetpacs-shell-notify "Copied path to kill ring" surface)))))))

(defconst jetpacs-files--menu-ops
  '(("rename"    "Rename"    jetpacs-files--op-rename)
    ("move"      "Move"      jetpacs-files--op-move)
    ("duplicate" "Duplicate" jetpacs-files--op-duplicate))
  "The long-press menu: (KEY LABEL FN), FN of (PATH SURFACE) in a flow.
Delete is absent from the default skin — it uses the row button with
descriptor `:confirm' unless a caller opts into `:menu-delete'.")

(defun jetpacs-files--ops-menu-summary (path)
  "Return a short metadata summary line for PATH in the extended ops menu."
  (let* ((attrs (ignore-errors (file-attributes path)))
         (dirp (and (not (file-symlink-p path)) (file-directory-p path)))
         (kind (jetpacs-files-type-label path dirp))
         (size (and (not dirp) attrs
                    (file-size-human-readable
                     (or (file-attribute-size attrs) 0))))
         (age (and attrs
                   (jetpacs-files-short-age
                    (file-attribute-modification-time attrs)))))
    (string-join
     (delq nil (list kind size (and age (format "Edited %s" age))))
     " · ")))

(defun jetpacs-files--ops-menu-show
    (path surface &optional include-delete include-details)
  "Raise the single 18.1 ops dialog for PATH on SURFACE.
When INCLUDE-DELETE or INCLUDE-DETAILS is non-nil, include a metadata
summary plus `Properties' and/or `Delete…' (confirmed in a second step).
Rows conclude via `jetpacs-dialog-submit'; the callback re-enters a fresh
device flow (`jetpacs-flow-begin') and runs the selected op."
  (when-let* ((client (jetpacs-client)))
    (let ((extended (or include-delete include-details))
          (external-ok (and (file-regular-p path)
                            (jetpacs-files-can-open-external-p))))
      (ebp-client-dialog-show
       client
       (format "files-%s-%d" (abs (sxhash path))
               (cl-incf jetpacs-files--dialog-seq))
       (apply #'jetpacs-column
              (append
               (list (jetpacs-text
                      (jetpacs-scalar-text
                       (file-name-nondirectory (directory-file-name path)))
                      :style "title"))
               (when extended
                 (list (jetpacs-text
                        (jetpacs-scalar-text
                         (jetpacs-files--ops-menu-summary path))
                        :style "caption" :color "outline")))
               (when external-ok
                 (list (jetpacs-button
                        "Open with…"
                        (jetpacs-dialog-submit :value "open-external")
                        :variant "tonal" :icon "open_in_new")
                       (jetpacs-button
                        "Share…"
                        (jetpacs-dialog-submit :value "share-external")
                        :variant "tonal" :icon "share")))
               (when include-details
                 (list (jetpacs-button
                        "Properties"
                        (jetpacs-dialog-submit :value "properties")
                        :variant "tonal" :icon "info")))
               (mapcar (pcase-lambda (`(,key ,label ,_fn))
                         (if extended
                             (jetpacs-button
                              label (jetpacs-dialog-submit :value key)
                              :variant "tonal"
                              :icon (pcase key
                                      ("rename" "drive_file_rename_outline")
                                      ("move" "drive_file_move")
                                      ("duplicate" "file_copy")))
                           (jetpacs-button
                            label (jetpacs-dialog-submit :value key))))
                       jetpacs-files--menu-ops)
               (when include-delete
                 (list (jetpacs-button
                        "Delete…"
                        (jetpacs-dialog-submit :value "delete")
                        :variant "text" :color "error" :icon "delete")))
               (list (jetpacs-button "Cancel" (jetpacs-dialog-dismiss)))
               (when extended (list :spacing 6))))
       :callback
       (lambda (status result _error)
         (when-let* (((equal status "submitted"))
                     (key (plist-get result :value)))
           (cond
            ((and external-ok (equal key "open-external"))
             (jetpacs-flow-begin
              surface
              (lambda () (jetpacs-files-open-external path "view" surface))))
            ((and external-ok (equal key "share-external"))
             (jetpacs-flow-begin
              surface
              (lambda () (jetpacs-files-open-external path "send" surface))))
            ((and include-details (equal key "properties"))
             (jetpacs-flow-begin
              surface
              (lambda () (jetpacs-files--properties-show path surface))))
            ((and include-delete (equal key "delete"))
             (jetpacs-flow-begin
              surface
              (lambda () (jetpacs-files--confirm-delete-show path surface))))
            (t
             (when-let* ((op (nth 2 (assoc key jetpacs-files--menu-ops))))
               (jetpacs-flow-begin
                surface (lambda () (funcall op path surface))))))))))))

(defun jetpacs-files--op-new-folder (dir surface)
  "Create a subfolder in DIR; folder name is a single bridged prompt."
  (let ((name (string-trim
               (condition-case nil
                   (read-string (format "New folder in %s: "
                                        (abbreviate-file-name dir)))
                 (quit "")))))
    (cond
     ((string-empty-p name)
      (jetpacs-shell-notify "Create folder cancelled" surface))
     ((not (jetpacs-files-segment-p name))
      (jetpacs-shell-notify "Folder name must be a single name, without '/'"
                            surface))
     (t
      (condition-case err
          (let ((target (jetpacs-files--check (expand-file-name name dir)
                                              'absent)))
            (make-directory target)
            (jetpacs-shell-notify (format "Created folder %s" name) surface))
        (ebp-path-refused
         (jetpacs-files--op-notify-refused "Create" (cadr err) surface))
        (error
         (jetpacs-shell-notify
          (format "Create failed: %s" (jetpacs-error-label err))
          surface))))))
  (jetpacs-files--op-finish surface))

(defun jetpacs-files--op-new (dir surface)
  "Create a file or folder in DIR; name and kind are bridged prompts.
Runs inside a device flow."
  (let ((name (string-trim
               (condition-case nil
                   (read-string (format "New in %s — name: "
                                        (abbreviate-file-name dir)))
                 (quit "")))))
    (cond
     ((string-empty-p name)
      (jetpacs-shell-notify "Create cancelled" surface))
     ;; Single segment only: traversal never even reaches the guard.
     ((not (jetpacs-files-segment-p name))
      (jetpacs-shell-notify "Name must be one file name, without '/'"
                            surface))
     (t
      (let ((kind (condition-case nil
                      (completing-read "Create: " '("File" "Folder") nil t)
                    (quit nil))))
        (if (null kind)
            (jetpacs-shell-notify "Create cancelled" surface)
          (condition-case err
              (let ((target (jetpacs-files--check (expand-file-name name dir)
                                                  'absent)))
                (if (equal kind "Folder")
                    (make-directory target)
                  (write-region "" nil target nil 'silent))
                (jetpacs-shell-notify (format "Created %s" name) surface))
            (ebp-path-refused
             (jetpacs-files--op-notify-refused "Create" (cadr err) surface))
            (error (jetpacs-shell-notify
                    (format "Create failed: %s" (jetpacs-error-label err))
                    surface))))))))
  (jetpacs-files--op-finish surface))

(defun jetpacs-files--save (args params &optional live-buffer)
  "Persist ARGS on PARAMS' surface, returning a durable action status.
LIVE-BUFFER is an engine-validated document buffer, never a wire argument.
It allows bounded page edits and synchronized saves without a full-text event."
  (let ((surface (jetpacs-files--event-surface params))
        (value (if live-buffer "" (plist-get args :value)))
        (durable nil)
        (stamp (plist-get args :mtime)))
    (condition-case err
        (let ((true (jetpacs-files--check (plist-get args :path) nil)))
          (cond
           ((not (stringp value)) 'rejected)
           ((> (string-bytes value) jetpacs-files-max-bytes)
            ;; #138: the write is the interpretation; bound it even
            ;; though a conforming Companion could not have sent it.
            (jetpacs-shell-notify "Save too large" surface)
            'rejected)
           ((not (equal stamp (jetpacs-files--mtime-stamp true)))
            ;; Changed — or vanished — on disk since the editor
            ;; opened: the seed the user edited is outdated, and the
            ;; newer state is NOT written over.
            (jetpacs-shell-notify "File changed on disk — not saved"
                                  surface)
            'stale)
           ((not (file-writable-p true))
            ;; REFUSE BEFORE MUTATING anything.  The old buffer
            ;; route reached `save-buffer''s interactive recovery
            ;; (30.1 files.el `basic-save-buffer-2': "File %s is
            ;; write-protected; try to save anyway?") AFTER the
            ;; buffer was already replaced, leaving the desktop
            ;; buffer holding the device's text as unsaved edits.
            (jetpacs-files--op-notify-refused "Save" 'unwritable surface)
            'rejected)
           (t
            (let* ((buf (get-file-buffer true))
                   ;; The leg selector.  Nil until an editor screen
                   ;; actually attaches a buffer, so this whole
                   ;; branch is today's plain save, unchanged.
                   (synced (or live-buffer (jetpacs-files--synced-buffer true)))
                   (written value))
              ;; The desktop-modified refusal belongs to the PLAIN
              ;; leg ALONE.  A synchronized buffer is INTENTIONALLY
              ;; modified — that is what every device keystroke does
              ;; to it — so leaving this gate unscoped would refuse
              ;; every synced save forever.
              (if (and (null synced) buf (buffer-modified-p buf))
                  (progn
                    (jetpacs-shell-notify
                     "Unsaved desktop edits — not saved" surface)
                    'rejected)
                ;; SYNCHRONIZED: flush FIRST, so an edit the tracker
                ;; has seen but not yet sent is IN the text written
                ;; below.  Deliberately OUTSIDE the coding binding
                ;; that follows: that binding exists for the write
                ;; and must not span a send.  `process-send-string'
                ;; is re-entrant — a frame large enough to fill the
                ;; socket buffer blocks in `send_process', which
                ;; spins in `wait_reading_process_output', which runs
                ;; timers, and jsonrpc.el dispatches from timers — so
                ;; a flush inside the binding could run inbound
                ;; handlers with the edited file's coding still in
                ;; force over their own I/O.  The wire itself was
                ;; never at risk: `ebp-connect' pins the socket
                ;; `:coding utf-8-unix' at creation, and that, not
                ;; the ambient binding, is what encodes a frame.
                (when synced
                  ;; Files persists with `write-region', not
                  ;; `save-buffer', so mode apps needing a
                  ;; correctness-critical pre-write transform use
                  ;; this explicit seam.  It is intentionally NOT
                  ;; isolated: a failed encryption pass, for
                  ;; example, must abort before cleartext lands.
                  (run-hook-with-args
                   'jetpacs-files-before-buffer-save-hook true synced)
                  (ebp-sync-flush synced))
                ;; THE WRITE COMES FIRST, and it is always
                ;; `write-region' — never `save-buffer', whose
                ;; recovery prompts signal `inhibited-interaction'
                ;; under the dispatch's no-prompt regime.  The
                ;; file's own coding (captured at open) rides the
                ;; write while the edit record is still current —
                ;; the mtime gate above already proved the file
                ;; unchanged since that open; nil keeps the
                ;; ambient behavior.
                (let ((coding-system-for-write
                       (and (equal (plist-get jetpacs-files--edit :path)
                                   true)
                            (plist-get jetpacs-files--edit :coding))))
                  (if synced
                      ;; Write the BUFFER, not `value': the buffer is
                      ;; the superset — it also carries whatever
                      ;; Emacs itself changed since the device's last
                      ;; delta.
                      (with-current-buffer synced
                        ;; WIDEN, or a narrowed buffer saves only its
                        ;; accessible portion OVER the whole file:
                        ;; both `buffer-substring-no-properties' and
                        ;; `write-region' honor the restriction.  The
                        ;; snapshot is inside the widen too — the
                        ;; seed must describe what actually landed on
                        ;; disk, or the next reseed hands the device
                        ;; truncated text.  The flag and the modtime
                        ;; are buffer-global and stay outside; the
                        ;; user's own restriction is restored.
                        (save-restriction
                          (widen)
                          (setq written
                                (unless (plist-get jetpacs-files--edit :paged)
                                  (buffer-substring-no-properties
                                   (point-min) (point-max))))
                          (write-region (point-min) (point-max) true
                                        nil 'silent)
                          (setq durable t))
                        (set-buffer-modified-p nil)
                        (set-visited-file-modtime))
                    (write-region value nil true nil 'silent)
                    (setq durable t)))
                ;; Only once the write is durable does a visiting
                ;; (already-unmodified) buffer get refreshed:
                ;; `revert-buffer' re-reads, widens, updates the
                ;; visited modtime and clears the modified flag.  A
                ;; refresh failure must NOT flip a durable
                ;; `accepted' (14.4 makes the answer permanent).
                ;; NEVER on the synced leg: a re-read is a buffer
                ;; change track-changes sees as a local edit and
                ;; echoes back as a spurious `edit.apply'.  The
                ;; write above already cleared the flag and stamped
                ;; the modtime, which is all the revert was for.
                (when (and buf (null synced))
                  (condition-case rerr
                      (with-current-buffer buf
                        (revert-buffer :ignore-auto :noconfirm
                                       :preserve-modes))
                    (error
                     (message "jetpacs-files: buffer refresh failed: %s"
                              (jetpacs-error-label rerr)))))
                ;; Effect durable -> accepted (14.4).  Keep the edit
                ;; state coherent for the NEXT save: a fresh stamp
                ;; and the text just written.  Under sync that text
                ;; is only a RECONNECT SEED — SPEC.md:3199-3201 makes
                ;; `value' seed a NEW session and forbids a later
                ;; snapshot from replacing live text — so the record
                ;; is edited in place rather than rebuilt, and the
                ;; session keys the builder emits survive.
                (when (equal (plist-get jetpacs-files--edit :path) true)
                  (setq jetpacs-files--edit
                        (plist-put
                         (plist-put
                          (plist-put (copy-sequence jetpacs-files--edit)
                                     :seed written)
                          :disk-seed written)
                         :mtime (jetpacs-files--mtime-stamp true))))
                ;; ISOLATED: the write is already durable, so a
                ;; third-party seam subscriber that signals must not
                ;; turn this into `rejected' — SPEC 14.4 makes that
                ;; PERMANENT, and the Companion would re-deliver a
                ;; save that already landed.  (Caught by the F4 gate:
                ;; a broken subscriber flipped an accepted save.)
                (jetpacs-run-isolated 'jetpacs-files-after-save-hook
                                      true)
                (jetpacs-shell-notify
                 (if (and user-init-file
                          (file-exists-p user-init-file)
                          (file-equal-p true user-init-file))
                     ;; Re-loading init mid-session never applies
                     ;; cleanly; the honest instruction is a restart.
                     (if (jetpacs-bundled-p)
                         "Saved init — restart the engine in Jetpacs Settings to apply config changes"
                       "Saved init — restart Emacs to apply config changes")
                   (format "Saved %s"
                           (jetpacs-scalar-text
                            (file-name-nondirectory true))))
                 surface)
                (jetpacs-files--invalidate-browse-cache)
                (jetpacs-files--repush surface)
                'accepted)))))
      (ebp-path-refused
       (jetpacs-files--op-notify-refused "Save" (cadr err) surface)
       'rejected)
      (error
       (if durable
           (progn
             (message "jetpacs-files: saved; refresh failed: %s"
                      (jetpacs-error-label err))
             'accepted)
         (jetpacs-shell-notify
          (format "Save failed: %s" (jetpacs-error-label err)) surface)
         'rejected)))))

;;;; Actions (decision D2: validate -> status now; effects that can
;;;; prompt or push run from the flow continuation)

(defun jetpacs-files--event-surface (params)
  "The surface this event should answer to — the originating one (D1)."
  (or (plist-get params :surface) (concat "app:" jetpacs-files-owner)))

(defun jetpacs-files--repush (surface)
  "Deferred re-push of SURFACE, flow identity kept."
  (jetpacs-flow-continue
   (lambda ()
     (condition-case err
         (jetpacs-shell-push surface)
       (error (message "jetpacs-files: push failed: %s"
                       (jetpacs-error-label err)))))))

(defun jetpacs-files-open-path (path surface &optional mark-pos browser-id
                                     browser-fab return-action)
  "Validate and open PATH on SURFACE exactly as a Files row does.
Directories become the current Files location.  Regular files enter the
shared document host.  PATH is always revalidated against the effective
Files roots, even when the caller obtained it from a trusted bundle.
MARK-POS, when non-nil for a regular file, is a whole-buffer position an
editor adapter or the read-only fallback may use as its initial scroll
target.

When BROWSER-ID is non-nil, stage Jetpacs' native browser as that chrome
screen before presenting PATH.  This is the generic cross-app handoff seam:
the caller supplies only an id and may observe the ordinary view transition;
Files still owns the browser, path policy, document host, and every file
operation.  Optional BROWSER-FAB is a typed node that explicitly adorns only
that staged browser; Files neither manufactures nor interprets it.  A
directory leaves that browser on top.  A regular file places the browser
immediately below its reader/editor, so local Back has a safe Files view even
while the caller is offline.

Optional RETURN-ACTION is an explicit cross-surface Back descriptor.  It
replaces the staged browser's ordinary local Back and, for an editable file,
the editor's Back.  Callers should supply it only when one user gesture must
leave the Files surface; nil preserves Files' native offline view switching."
  (condition-case err
      (let* ((true (jetpacs-files--check path))
             (browser-builder
              (if (or browser-fab return-action)
                  (lambda (back)
                    (jetpacs-files--screen (or return-action back)
                                           browser-fab))
                #'jetpacs-files--screen)))
        (when (and browser-fab (not (jetpacs-root-node-p browser-fab)))
          (error "jetpacs-files-open-path: BROWSER-FAB must be a typed node"))
        (cond
         ((file-directory-p true)
          ;; A directory path routes to cd semantics: the browse screen is
          ;; the directory UI, and keeping dired buffers out of the drill
          ;; host keeps one directory from holding the same literal node
          ;; keys in two views of a surface.
          (setq jetpacs-files--dir (file-name-as-directory true))
          (if browser-id
              (jetpacs-flow-continue
               (lambda ()
                 (jetpacs-chrome-push-screen
                  surface browser-id browser-builder)))
            (jetpacs-files--repush surface)))
         ((and (jetpacs-files-external-media-p true)
               (jetpacs-files-can-open-external-p))
          (jetpacs-flow-continue
           (lambda ()
             (jetpacs-files-open-external true "view" surface))))
         (t
          ;; The whole effect lives in the flow continuation: eligibility
          ;; stats and reads the file, the read fallback can PROMPT (changed
          ;; on disk), and JC-4a bridges prompts to the device only there.
          (jetpacs-flow-continue
           (lambda ()
             (when browser-id
               ;; If Back must pause on the staged browser, show the file's
               ;; actual parent rather than whichever directory Files last
               ;; visited on an unrelated surface handoff.
               (setq jetpacs-files--dir
                     (file-name-as-directory (file-name-directory true)))
               (jetpacs-chrome-stage-screen surface browser-id browser-builder))
             (let ((reason (jetpacs-files--edit-open
                            true surface mark-pos return-action)))
               (when (and browser-id
                          (or (eq reason 'not-a-file)
                              (eq reason 'external)
                              (and (eq reason 'binary)
                                   (jetpacs-files-can-open-external-p))))
                 (let ((resolved (jetpacs-shell--resolve-surface surface)))
                   (jetpacs-chrome--push-quietly
                    resolved
                    (caar (gethash resolved jetpacs-chrome--stacks))))))))))
        'accepted)
    (ebp-path-refused
     (jetpacs-shell-notify (format "File refused: %s" (cadr err)) surface)
     'rejected)))

(defconst jetpacs-files-document-return-screen "files-return"
  "Guest browser screen staged below a cross-surface document handoff.")

(defconst jetpacs-files-return-verb "jetpacs.files.return"
  "Built-in cross-surface Back verb for Files handoffs.")

(defvar jetpacs-files--return-armed nil
  "Origin surface (`app:...') owning a pending document return from Files, or nil.")

(defun jetpacs-files-surface ()
  "Return the canonical Files surface ID."
  (jetpacs-shell-surface-for jetpacs-files-owner))

(defun jetpacs-files--origin-surface (&optional origin-surface)
  "Resolve ORIGIN-SURFACE or the active cross-surface caller's home surface."
  (or origin-surface
      (and (stringp jetpacs-current-owner)
           (not (equal jetpacs-current-owner jetpacs-files-owner))
           (jetpacs-shell-surface-for jetpacs-current-owner))
      (and (stringp jetpacs-apps--current)
           (not (equal jetpacs-apps--current jetpacs-files-owner))
           (if-let* ((entry (assoc jetpacs-apps--current
                                   jetpacs-apps--registry)))
               (jetpacs-apps--home-surface-id entry)
             (jetpacs-shell-surface-for jetpacs-apps--current)))))

(defun jetpacs-files-return-action (&optional origin-surface verb)
  "Return the negotiated cross-surface return action from Files, or nil.
ORIGIN-SURFACE defaults to the active caller app's home surface.  VERB
defaults to `jetpacs-files-return-verb'."
  (when-let* (((jetpacs-feature-advertised-p "action.open_surface" :app))
              (origin (jetpacs-files--origin-surface origin-surface)))
    (jetpacs-shell-action-opening-surface
     (or verb jetpacs-files-return-verb) origin)))

(defun jetpacs-files-return (&optional _args _params)
  "Return from Files to the caller app's unchanged navigation stack."
  (let ((target (or (and (stringp jetpacs-files--return-armed)
                         jetpacs-files--return-armed)
                    (jetpacs-files--origin-surface))))
    (setq jetpacs-files--return-armed nil)
    (when (stringp target)
      (jetpacs-flow-continue
       (lambda ()
         (condition-case err
             (jetpacs-shell-push target)
           (error
            (message "jetpacs-files: return push failed: %s"
                     (jetpacs-error-label err))))))))
  'accepted)

(defun jetpacs-files-open-document (path &optional position return-verb)
  "Open regular document PATH on the Files surface with cross-app return.
Validates that PATH is a string and optional POSITION is an integer, stages
`jetpacs-files-document-return-screen' below the document, and arms the
cross-surface return state when accepted.  Optional RETURN-VERB overrides
`jetpacs-files-return-verb' in the negotiated return descriptor."
  (if (or (not (stringp path))
          (and position (not (integerp position))))
      'rejected
    (let ((origin (jetpacs-files--origin-surface)))
      (if (and (jetpacs-files-external-media-p path)
               (jetpacs-files-can-open-external-p))
          (jetpacs-files-open-path path (or origin (jetpacs-files-surface)))
        (let ((status
               (jetpacs-files-open-path
                path (jetpacs-files-surface) position
                jetpacs-files-document-return-screen nil
                (jetpacs-files-return-action origin return-verb))))
          (when (eq status 'accepted)
            (setq jetpacs-files--return-armed (or origin t)))
          status)))))

(defun jetpacs-files--on-open-document (args params)
  "Open ARGS' `:path' at optional `:position' as a cross-app document.
The ownerless twin of an app's own document verb: any app's surface may
render its button (`jetpacs-files-document-action').  PARAMS answer
`stale' for a stale event; `jetpacs-files-open-document' revalidates the
path against the effective roots."
  (if (jetpacs-event-stale-p params)
      'stale
    (jetpacs-files-open-document (plist-get args :path)
                                 (plist-get args :position))))

(defun jetpacs-files-document-action (path &optional position)
  "The action opening document PATH (at optional POSITION) in Files.
Any app may render it: the verb is ownerless, the same occurrence
presents the Files surface on a Companion that negotiates
`action.open_surface', and Files arranges the return to the app.  The
handler never trusts PATH because it came from a rendered row; it is
revalidated against the effective roots.  nil unless PATH is a string."
  (and (stringp path)
       (let ((args (if position
                       (list :path path :position position)
                     (list :path path))))
         (if (and (jetpacs-files-external-media-p path)
                  (jetpacs-files-can-open-external-p))
             (jetpacs-action "jetpacs.files.open-document" :args args)
           (jetpacs-shell-action-opening-surface
            "jetpacs.files.open-document" (jetpacs-files-surface)
            :args args)))))

;; Ownerless on purpose: an owned verb is refused from every surface but
;; its owner's (SPEC 14.4 / D1), and this one is rendered by other apps.
(jetpacs-defaction "jetpacs.files.open-document"
                   #'jetpacs-files--on-open-document
                   :doc "Open a document in Files and return to the app"
                   :strict t
                   :args '((:name path :type "text" :required t)
                           (:name position :type "number")))

(defun jetpacs-files--on-view-change (surface view)
  "Complete cross-surface Files Back handoffs reported as SURFACE and VIEW.
1. Reaching a guest `<app>-files-return' screen returns to the active app's
   untouched surface stack.
2. Reaching Files' root `browser' screen while `jetpacs-files--return-armed'
   is non-nil (e.g. after a 3-screen reader drill evicted the staged return
   screen) completes that return once.
3. Reaching Files' root `browser' screen while the active app's current
   destination route targets Files (`:open-surface') resets the active app
   to its declared `:home-route'."
  (when (and (stringp jetpacs-apps--current)
             (not (equal jetpacs-apps--current jetpacs-files-owner))
             (equal surface (jetpacs-files-surface)))
    (let* ((app jetpacs-apps--current)
           (route jetpacs-apps--current-route)
           (dest (and route
                      (cl-find route (jetpacs-apps-destinations app)
                               :key (lambda (d) (plist-get d :key))
                               :test #'equal)))
           (files-route-p (equal (plist-get dest :open-surface) surface)))
      (cond
       ((or (equal view
                   (jetpacs-chrome-guest-screen-id
                    app jetpacs-files-document-return-screen))
            (and jetpacs-files--return-armed
                 (not files-route-p)
                 (equal view "browser")))
        (jetpacs-files-return nil nil))
       ((and files-route-p (equal view "browser"))
        (jetpacs-apps-open-home-route app))))))

(with-jetpacs-owner "jetpacs.files"

  (jetpacs-chrome-define-root jetpacs-files-owner "browser"
                              #'jetpacs-files--screen
                              ;; Files is a global dock destination selected by
                              ;; receiver-local `surface.open'; publish it in
                              ;; the reconnect barrier so a cold catalog never
                              ;; turns that explicit tap into an absent-target
                              ;; no-op.
                              :required t)

  (jetpacs-defaction "jetpacs.files.cd"
    (lambda (args params)
      (let ((surface (jetpacs-files--event-surface params)))
        (condition-case err
            (let ((true (jetpacs-files--check (plist-get args :dir)
                                              'directory)))
              ;; The effect is synchronous (14.4); only the re-push defers.
              (setq jetpacs-files--dir (file-name-as-directory true))
              (jetpacs-files--repush surface)
              'accepted)
          (ebp-path-refused
           (jetpacs-shell-notify (format "Folder refused: %s" (cadr err))
                                 surface)
           'rejected)))))

  (jetpacs-defaction "jetpacs.files.open"
    (lambda (args params)
      (jetpacs-files-open-path
       (plist-get args :path)
       (jetpacs-files--event-surface params)
       (plist-get args :mark-pos))))

  (jetpacs-defaction "jetpacs.files.open-external"
    (lambda (args params)
      (let ((path (plist-get args :path))
            (mode (plist-get args :mode))
            (surface (jetpacs-files--event-surface params)))
        (if (not (stringp path))
            'rejected
          (condition-case err
              (let ((true (jetpacs-files--check path)))
                (if (not (file-regular-p true))
                    (progn
                      (jetpacs-files--op-notify-refused
                       "Open" 'not-a-file surface)
                      'rejected)
                  (jetpacs-flow-continue
                   (lambda ()
                     (jetpacs-files-open-external true mode surface)))
                  'accepted))
            (ebp-path-refused
             (jetpacs-files--op-notify-refused "Open" (cadr err) surface)
             'rejected)))))
    :doc "Open or share a root-validated file in Android's native chooser")

  (jetpacs-defaction "jetpacs.files.refresh"
    (lambda (_args params)
      (jetpacs-files--invalidate-browse-cache)
      (jetpacs-files--repush (jetpacs-files--event-surface params))
      'accepted))

  (jetpacs-defaction "jetpacs.files.menu"
    ;; Long-press: the ops dialog.  Gated on the dialog capability —
    ;; without it there is no non-blocking way to offer the menu, so
    ;; say so rather than hang (the sections precedent).
    (lambda (args params)
      (let ((surface (jetpacs-files--event-surface params))
            (inc-del (and (plist-get args :include_delete) t))
            (inc-det (and (plist-get args :include_details) t)))
        (cond
         ((not (jetpacs-granted-p "surfaces.dialog"))
          (jetpacs-shell-notify "Needs the dialog capability" surface)
          'rejected)
         (t
          (condition-case err
              ;; Both-sides validation, and the ACT path — the literal
              ;; entry, not the truename — is what the menu's ops get:
              ;; an op on a symlink row must touch the link itself.
              (let ((act (if inc-del
                             (jetpacs-files--check-op (plist-get args :path)
                                                      nil)
                           (jetpacs-files--check-op (plist-get args :path)))))
                (if (and inc-del
                         (not (or (file-symlink-p act) (file-exists-p act))))
                    'stale
                  ;; The dialog itself is a request; raising it from the
                  ;; continuation keeps this handler's reply prompt (D2).
                  (jetpacs-flow-continue
                   (lambda ()
                     (jetpacs-files--ops-menu-show act surface
                                                   inc-del inc-det)))
                  'accepted))
            (ebp-path-refused
             (jetpacs-files--op-notify-refused "Menu" (cadr err) surface)
             'rejected)))))))

  (jetpacs-defaction "jetpacs.files.delete"
    ;; The Companion presented `:confirm' BEFORE creating this event
    ;; (SPEC 14.1), so there is no prompt here — validate, act
    ;; synchronously (14.4: `accepted' only once the effect is
    ;; durable), defer only the re-push.  Containment-only guard (on
    ;; BOTH sides — `jetpacs-files--check-op'): an unreadable-but-owned
    ;; file is still the user's to delete, but the delete acts on the
    ;; LITERAL entry — a symlink row is UNLINKED, never followed (the
    ;; truename route once recursively wiped a link's target tree).
    (lambda (args params)
      (let* ((surface (jetpacs-files--event-surface params))
             (status (jetpacs-files--delete-entry (plist-get args :path)
                                                  surface)))
        (when (eq status 'accepted)
          (jetpacs-files--repush surface))
        status)))

  (jetpacs-defaction "jetpacs.files.new"
    ;; The top-bar "+": name and kind are bridged prompts, so the whole
    ;; effect lives in the flow continuation (JC-4a), like open.
    (lambda (args params)
      (let ((surface (jetpacs-files--event-surface params)))
        (cond
         ((not (jetpacs-granted-p "surfaces.dialog"))
          (jetpacs-shell-notify "Needs the dialog capability" surface)
          'rejected)
         (t
          (condition-case err
              (let ((dir (jetpacs-files--check
                          (or (plist-get args :dir)
                              (jetpacs-files--current-dir))
                          'directory)))
                (jetpacs-flow-continue
                 (lambda () (jetpacs-files--op-new dir surface)))
                'accepted)
            (ebp-path-refused
             (jetpacs-files--op-notify-refused "Create" (cadr err) surface)
             'rejected)))))))

  (jetpacs-defaction "jetpacs.files.new-folder"
    (lambda (args params)
      (let ((surface (jetpacs-files--event-surface params)))
        (cond
         ((not (jetpacs-granted-p "surfaces.dialog"))
          (jetpacs-shell-notify "Needs the dialog capability" surface)
          'rejected)
         (t
          (condition-case err
              (let ((dir (jetpacs-files--check
                          (or (plist-get args :dir)
                              (jetpacs-files--current-dir))
                          'directory)))
                (jetpacs-flow-continue
                 (lambda () (jetpacs-files--op-new-folder dir surface)))
                'accepted)
            (ebp-path-refused
             (jetpacs-files--op-notify-refused "Create" (cadr err) surface)
             'rejected)))))))

  (jetpacs-defaction "jetpacs.files.sort"
    (lambda (args params)
      (let ((by (plist-get args :by))
            (surface (jetpacs-files--event-surface params)))
        (if (not (member by '("name" "name-desc" "mtime" "size" "type")))
            'rejected
          (setq jetpacs-files-sort-order (intern by))
          (jetpacs-files--invalidate-browse-cache)
          (jetpacs-files--repush surface)
          'accepted))))

  (jetpacs-defaction "jetpacs.files.toggle-hidden"
    (lambda (_args params)
      (let ((surface (jetpacs-files--event-surface params)))
        (setq jetpacs-files-show-hidden (not jetpacs-files-show-hidden))
        (jetpacs-files--invalidate-browse-cache)
        (jetpacs-shell-notify
         (if jetpacs-files-show-hidden
             "Showing backups & hidden files"
           "Hiding backups & hidden files")
         surface)
        (jetpacs-files--repush surface)
        'accepted)))

  (jetpacs-defaction "jetpacs.files.save"
    #'jetpacs-files--save
    :doc "Save the current editor text after checking the file's modification stamp")

  (jetpacs-defaction "jetpacs.files.save-buffer"
    (lambda (args params)
      "Save only the current synchronized binding identified by ARGS."
      (let* ((path (plist-get args :path))
             (req jetpacs-files--edit)
             (buffer (jetpacs-files--synced-buffer path)))
        (if (and buffer
                 (equal (plist-get args :document) (plist-get req :document))
                 (equal (plist-get args :editor-id) (plist-get req :editor-id))
                 (equal (plist-get args :binding) (plist-get req :binding)))
            (jetpacs-files--save
             (plist-put (copy-sequence args)
                        :mtime (or (plist-get req :mtime)
                                   (plist-get args :mtime)))
             params buffer)
          (when params
            (let ((surface (jetpacs-files--event-surface params)))
              (when (and (stringp path)
                         (stringp (plist-get req :path))
                         (jetpacs-files--same-local-path-p
                          (plist-get req :path) path))
                (jetpacs-files-ensure-current-editor path))
              (jetpacs-shell-notify
               "Editor session was out of sync — refreshed editor" surface)
              (jetpacs-files--repush surface)))
          'stale)))
    :doc "Save the active synchronized buffer without transmitting its full text")

  (jetpacs-defaction "jetpacs.files.grep"
    ;; SPEC 14.3: `on_submit' injects the submitted text as `value'
    ;; into a copy of the descriptor's args, so the query arrives in
    ;; ARGS.  The scan itself runs from the results screen's builder
    ;; through `jetpacs-async' — this handler only validates, records
    ;; the request, and defers the screen push.
    (lambda (args params)
      (let ((surface (jetpacs-files--event-surface params))
            (query (plist-get args :value)))
        (cond
         ((not (stringp query)) 'rejected)
         ((string-empty-p (string-trim query)) 'rejected)
         ((> (length query) jetpacs-files-grep-max-query-chars)
          (jetpacs-shell-notify "Search text too long" surface)
          'rejected)
         (t
          (condition-case err
              (let ((dir (jetpacs-files--check
                          (or (plist-get args :dir)
                              (jetpacs-files--current-dir))
                          'directory)))
                (setq jetpacs-files--grep-request
                      (list :query (substring-no-properties
                                    (string-trim query))
                            :dir dir
                            :surface surface))
                (jetpacs-flow-continue
                 (lambda ()
                   ;; push-screen is TRANSACTIONAL and re-signals on a
                   ;; refused push; a deferred caller must catch or the
                   ;; signal dies in a timer (its own docstring's rule).
                   (condition-case e2
                       (jetpacs-chrome-push-screen
                        surface "grep" #'jetpacs-files--grep-screen)
                     (error (message "jetpacs-files: search push failed: %s"
                                     (jetpacs-error-label e2))))))
                'accepted)
            (ebp-path-refused
             (jetpacs-shell-notify (format "Folder refused: %s" (cadr err))
                                   surface)
             'rejected)))))))

  (jetpacs-defaction "jetpacs.files.return" #'jetpacs-files-return
    :doc "Return from Files to the originating app's untouched surface stack"
    :any-surface t))

;;;; Entry point and unload hygiene

(defun jetpacs-files ()
  "Push the files browser to the device now, loudly."
  (interactive)
  (jetpacs-client-or-error)
  (jetpacs-shell-push jetpacs-files-owner))

(defun jetpacs-files-reset ()
  "Release a synchronized editor binding the session outlived.
A BELT, not the mechanism: the Companion sends `edit.close' on node
removal, document change or presentation-identity change, and ebp-sync
detaches from that.  This catches the case no close can cover — the
session ended under the editor — so a stray tracker never survives into
the next connection.  The BUFFER survives on purpose: it is the user's
file buffer, and it was theirs before the phone ever saw it."
  (when-let* ((req jetpacs-files--edit)
              (buf (plist-get req :buffer)))
    (when (buffer-live-p buf)
      (ebp-sync-detach buf)))
  (setq jetpacs-files--edit nil
        jetpacs-files--return-armed nil)
  (jetpacs-files--invalidate-browse-cache))

(add-hook 'jetpacs-reset-functions #'jetpacs-files-reset)
(add-hook 'jetpacs-shell-view-change-functions #'jetpacs-files--on-view-change)

(defun jetpacs-files-unload-function ()
  "Unload hygiene: the skin registration and the owner's surfaces.
`jetpacs-teardown-owner' also clears the owner's async entries, which
cancels any in-flight scan."
  (setq jetpacs-render-buffer-functions
        (assq-delete-all 'dired-mode jetpacs-render-buffer-functions))
  (setq jetpacs-files--grep-request nil
        jetpacs-files--return-armed nil)
  (jetpacs-files--invalidate-browse-cache)
  (remove-hook 'jetpacs-reset-functions #'jetpacs-files-reset)
  (remove-hook 'jetpacs-shell-view-change-functions
               #'jetpacs-files--on-view-change)
  (jetpacs-teardown-owner jetpacs-files-owner)
  nil)

(provide 'jetpacs-files)
;;; jetpacs-files.el ends here
