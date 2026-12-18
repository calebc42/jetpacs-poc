;;; jetpacs-document.el --- Large Files readers and bounded editing -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:
;; Emacs owns the full visiting buffer.  Reading uses the registered reader;
;; source editing sends one bounded region to the native editor.
;; Page boundaries are character positions (never UTF-8 byte offsets).  The
;; index is rebuilt by actions after changes; builders only read it.  A draft
;; owns a buffer revision and disk stamp, so stale pages cannot overwrite edits.
;; The source fallback does not parse partial Org subtrees or Babel blocks
;; as executable semantic units; rich reading belongs to the registered adapter.

;;; Code:
(require 'jetpacs-files)
(declare-function jetpacs-reader-active-p "jetpacs-reader")
(declare-function jetpacs-reader--files-body "jetpacs-reader")
(declare-function jetpacs-reader--files-actions "jetpacs-reader")

(defcustom jetpacs-document-max-bytes (* 64 1024 1024)
  "Maximum on-disk bytes loaded into a paged visiting buffer.
This is an engine memory guard, independent of native editor and event limits."
  :type 'integer :group 'jetpacs)

(defconst jetpacs-document--page-chars 4096
  "Maximum characters in a source page, also bounded to 60 lines.
Even six-byte JSON escapes fit comfortably in a 64 KiB field.")

(defun jetpacs-document--index (buffer)
  "Return a vector of contiguous page boundaries for BUFFER, widened."
  (with-current-buffer buffer
    (save-restriction
      (widen)
      (save-excursion
        (goto-char (point-min))
        (let ((positions (list (point))))
          (while (< (point) (point-max))
            (let* ((start (point))
                   (limit (min (point-max) (+ start jetpacs-document--page-chars)))
                   (lines (save-excursion (forward-line 60) (point)))
                   (end (min limit lines)))
              ;; Prefer a complete line, but make progress on very long lines.
              (when (and (< end (point-max)) (= end limit))
                (goto-char end)
                (unless (bolp)
                  (let ((bol (line-beginning-position)))
                    (when (> bol start) (setq end bol)))))
              (goto-char end)
              (push end positions)))
          (when (= (length positions) 1) (push (point-max) positions))
          (vconcat (nreverse positions)))))))

(defun jetpacs-document--refresh ()
  "Refresh the active page index, retaining the nearest page number."
  (let* ((req jetpacs-files--edit)
         (buffer (plist-get req :buffer))
         (tick (with-current-buffer buffer (buffer-chars-modified-tick)))
         (pages (if (and (plist-get req :pages) (equal tick (plist-get req :tick)))
                    (plist-get req :pages)
                  (jetpacs-document--index buffer))))
    (setq jetpacs-files--edit
          (plist-put req :pages pages))
    (setf (plist-get jetpacs-files--edit :page)
          (min (or (plist-get req :page) 0) (- (length pages) 2))
          (plist-get jetpacs-files--edit :tick)
          tick
          (plist-get jetpacs-files--edit :draft) nil)))

(defun jetpacs-document-open (path surface &optional position return-action)
  "Open PATH with its reader and bounded editing on SURFACE, near POSITION.
RETURN-ACTION is preserved as the document's Back descriptor.
Files has already checked containment; repeat it before opening the buffer."
  (unless (gethash "jetpacs.document.page" jetpacs-action-handlers)
    (jetpacs-document--register-actions))
  (condition-case err
      (let* ((true (jetpacs-files--check path))
             (size (file-attribute-size (file-attributes true))))
        (unless (file-regular-p true) (user-error "Not a regular file"))
        (when (> size jetpacs-document-max-bytes)
          (user-error "Document exceeds the %s MiB engine memory limit"
                      (/ jetpacs-document-max-bytes 1048576)))
        (when-let* ((existing (get-file-buffer true)))
          (unless (verify-visited-file-modtime existing)
            (user-error "File changed on disk; reconcile the visiting buffer in Emacs first")))
        (let* ((enable-local-variables :safe)
               (buffer (find-file-noselect true)))
          (with-current-buffer buffer
            (save-restriction
              (widen)
              (when (save-excursion (goto-char (point-min))
                                    (search-forward "\0" nil t))
                (user-error "Binary files cannot be paged as text")))
            (setq jetpacs-files--edit
                  (list :path true :paged t :buffer buffer :page 0
                        :binding (symbol-name (gensym "paged-document-"))
                        :mtime (jetpacs-files--mtime-stamp true)
                        :coding buffer-file-coding-system :mark-pos position
                        :return-action return-action)))
          (jetpacs-document--refresh)
          (when position
            (let ((pages (plist-get jetpacs-files--edit :pages)) (page 0))
              (while (and (< page (- (length pages) 2))
                          (<= (aref pages (1+ page)) position))
                (setq page (1+ page)))
              (setf (plist-get jetpacs-files--edit :page) page)))
          (jetpacs-chrome-push-screen surface "edit" #'jetpacs-files--edit-screen)))
    (error
     (jetpacs-shell-notify (format "Open failed: %s" (jetpacs-error-label err)) surface)
     nil)))

(defun jetpacs-document--current-p (args)
  "Whether ARGS addresses the current live paged document."
  (and (plist-get jetpacs-files--edit :paged)
       (buffer-live-p (plist-get jetpacs-files--edit :buffer))
       (equal (plist-get args :binding) (plist-get jetpacs-files--edit :binding))))

(defun jetpacs-document--action (name &rest args)
  "Build NAME with ARGS and the current document binding."
  (jetpacs-action name :args
                  (append (list :binding (plist-get jetpacs-files--edit :binding)
                                :tick (plist-get jetpacs-files--edit :tick)) args)))

(defun jetpacs-document-screen (back)
  "Render the existing mode reader or bounded source editing with BACK.
Reader eligibility is independent of the whole-document editor limit.  The
registered adapter keeps its typography, folds, links and structured actions."
  (let* ((req jetpacs-files--edit) (path (plist-get req :path))
         (jetpacs-files-editor-context req))
    (if (and (fboundp 'jetpacs-reader-active-p) (jetpacs-reader-active-p path))
        (jetpacs-chrome-screen
         (jetpacs-scalar-text (file-name-nondirectory path))
         (jetpacs-reader--files-body path)
         :actions (apply #'append
                         (mapcar (lambda (f) (funcall f path))
                                 jetpacs-files-editor-actions-functions))
         :fab (or (run-hook-with-args-until-success
                   'jetpacs-files-editor-fab-functions path)
                  (and jetpacs-files-editor-fab-function
                       (funcall jetpacs-files-editor-fab-function path)))
         :back (or (plist-get req :return-action) back))
      (jetpacs-document--source-screen back))))

(defun jetpacs-document--source-screen (back)
  "Render the current bounded source excerpt with BACK navigation."
  (let* ((req jetpacs-files--edit)
         (buffer (plist-get req :buffer))
         (pages (plist-get req :pages))
         (page (plist-get req :page))
         (count (1- (length pages)))
         (fresh (and (buffer-live-p buffer)
                     (= (plist-get req :tick)
                        (with-current-buffer buffer (buffer-chars-modified-tick))))))
    (jetpacs-chrome-screen
     (file-name-nondirectory (plist-get req :path))
     (jetpacs-column
      (jetpacs-text (format "Source · Page %d of %d" (1+ page) count))
      (jetpacs-row
       (jetpacs-button "First" (jetpacs-document--action "jetpacs.document.page" :page 0))
       (jetpacs-button "Previous" (jetpacs-document--action "jetpacs.document.page" :page (max 0 (1- page))))
       (jetpacs-button "Next" (jetpacs-document--action "jetpacs.document.page" :page (min (1- count) (1+ page))))
       (jetpacs-button "Last" (jetpacs-document--action "jetpacs.document.page" :page (1- count)))
       :spacing 4 :scroll t)
      (jetpacs-text-input "document-page-number" :hint "Go to page number"
                          :on-submit (jetpacs-document--action "jetpacs.document.page"))
      (jetpacs-row
       (jetpacs-button "Edit page" (jetpacs-document--action "jetpacs.document.edit")
                       :enabled (if fresh t :json-false))
       (jetpacs-button "Refresh" (jetpacs-document--action "jetpacs.document.page" :page page))
       :spacing 8)
      (jetpacs-text
       (if fresh
           (with-current-buffer buffer
             (save-restriction
               (widen)
               (jetpacs-scalar-text
                (buffer-substring-no-properties (aref pages page) (aref pages (1+ page))))))
         "Document changed in Emacs. Refresh before editing.")
       :style "mono" :selectable t)
      :spacing 8)
     :actions (and (fboundp 'jetpacs-reader--files-actions)
                   (jetpacs-reader--files-actions (plist-get req :path)))
     :fab (or (run-hook-with-args-until-success
               'jetpacs-files-editor-fab-functions (plist-get req :path))
              (and jetpacs-files-editor-fab-function
                   (funcall jetpacs-files-editor-fab-function
                            (plist-get req :path))))
     :back (or (plist-get req :return-action) back))))

(defun jetpacs-document--edit-screen (back)
  "Render the bounded draft editor with BACK navigation."
  (let ((draft (plist-get jetpacs-files--edit :draft)))
    (jetpacs-chrome-screen
     (or (plist-get draft :label) "Edit excerpt")
     (if draft
         (jetpacs-column
          (jetpacs-text "Save updates this region in the full file. Back discards this draft.")
          (jetpacs-editor
           (plist-get draft :token) :value (plist-get draft :text)
           :syntax (jetpacs-files--syntax-for (plist-get jetpacs-files--edit :path))
           :on-save (jetpacs-document--action "jetpacs.document.save"
                                              :token (plist-get draft :token))))
       (jetpacs-text "Draft closed. Return to the document."))
     :back back)))

(defun jetpacs-document-edit-region (start end params &optional label)
  "Start a bounded draft for engine-validated START..END on PARAMS' surface.
LABEL names the semantic unit.  Wire handlers must resolve and validate the
region themselves; offsets from untrusted event arguments are never accepted."
  (let* ((req jetpacs-files--edit)
         (text (with-current-buffer (plist-get req :buffer)
                 (save-restriction (widen) (buffer-substring-no-properties start end)))))
    (if (not (and (<= (length text) (* 2 jetpacs-document--page-chars))
                  (jetpacs-files--wire-safe-p text))) 'rejected
      (setf (plist-get jetpacs-files--edit :draft)
            (list :token (symbol-name (gensym "region-draft-")) :label label
                  :start start :end end :text text :tick (plist-get req :tick)
                  :mtime (plist-get req :mtime)))
      (jetpacs-flow-continue
       (lambda () (jetpacs-chrome-push-screen
                   (jetpacs-files--event-surface params) "document-edit"
                   #'jetpacs-document--edit-screen)))
      'accepted)))

(defun jetpacs-document--edit (args params)
  "Start a bounded source draft for ARGS on PARAMS' surface."
  (if (not (and (jetpacs-document--current-p args)
                (equal (plist-get args :tick)
                       (with-current-buffer (plist-get jetpacs-files--edit :buffer)
                         (buffer-chars-modified-tick))))) 'stale
    (jetpacs-document--refresh)
    (let* ((req jetpacs-files--edit) (pages (plist-get req :pages))
           (page (plist-get req :page)))
      (jetpacs-document-edit-region (aref pages page) (aref pages (1+ page))
                                    params "Edit source excerpt"))))

(defun jetpacs-document--save (args params)
  "Save a bounded region from ARGS, reporting to PARAMS' surface.
Validate the entire buffer revision and disk stamp before changing anything.
Rollback all buffer changes, including pre-write hooks, if persistence fails."
  (let* ((req jetpacs-files--edit)
         (draft (plist-get req :draft))
         (buffer (plist-get req :buffer))
         (value (plist-get args :value)))
    (cond
     ((not (and (jetpacs-document--current-p args) draft
                (equal (plist-get args :token) (plist-get draft :token)))) 'stale)
     ((not (and (stringp value) (<= (length value) (* 2 jetpacs-document--page-chars))
                (not (string-search "\0" value)) (jetpacs-files--wire-safe-p value)))
      (jetpacs-shell-notify "Edit too large or not valid text; keep it within 8192 characters"
                            (jetpacs-files--event-surface params))
      'rejected)
     ((or (/= (plist-get draft :tick) (with-current-buffer buffer (buffer-chars-modified-tick)))
          (not (equal (plist-get draft :mtime)
                      (jetpacs-files--mtime-stamp (plist-get req :path)))))
      (jetpacs-shell-notify "Document changed elsewhere — edit not saved"
                            (jetpacs-files--event-surface params))
      'stale)
     (t
      (with-current-buffer buffer
        (let ((group (prepare-change-group)) (accepted nil) result)
          (unwind-protect
              (progn
                (activate-change-group group)
                (save-restriction
                  (widen)
                  (goto-char (plist-get draft :start))
                  (delete-region (point) (plist-get draft :end))
                  (insert value))
                (setq result (jetpacs-files--save
                              (list :path (plist-get req :path) :mtime (plist-get draft :mtime))
                              params buffer)
                      accepted (eq result 'accepted)))
            (if accepted (accept-change-group group) (cancel-change-group group)))
          (when accepted
            (condition-case err
                (progn
                  (jetpacs-document--refresh)
                  (jetpacs-flow-continue
                   (lambda () (jetpacs-chrome-push-screen
                               (jetpacs-files--event-surface params) "edit"
                               #'jetpacs-files--edit-screen))))
              (error (message "jetpacs-document: saved; refresh failed: %s"
                              (jetpacs-error-label err)))))
          result))))))

(defun jetpacs-document--register-actions ()
  "Register the page actions, including after the Files owner was reloaded."
  (with-jetpacs-owner "jetpacs.files"
		      (jetpacs-defaction "jetpacs.document.page"
					 (lambda (args params)
					   "Navigate to the bounded page requested in ARGS on PARAMS' surface."
					   (if (not (jetpacs-document--current-p args)) 'stale
					     (let* ((value (plist-get args :value))
						    (page (if value
							      (and (stringp value) (string-match-p "\\`[0-9]+\\'" value)
								   (1- (string-to-number value)))
							    (plist-get args :page))))
					       (if (not (natnump page)) 'rejected
						 (jetpacs-document--refresh)
						 (setf (plist-get jetpacs-files--edit :page)
						       (min page (- (length (plist-get jetpacs-files--edit :pages)) 2)))
						 (jetpacs-files--repush (jetpacs-files--event-surface params))
						 'accepted))))
					 :doc "Navigate source pages or refresh the index after an Emacs edit")
		      (jetpacs-defaction "jetpacs.document.edit" #'jetpacs-document--edit
					 :doc "Start a bounded page draft with buffer and disk conflict checks")
		      (jetpacs-defaction "jetpacs.document.save" #'jetpacs-document--save
					 :doc "Replace one unchanged page and durably save the complete document")))

(jetpacs-document--register-actions)

(defun jetpacs-document-unload-function ()
  "Remove this module's actions without tearing down the Files owner."
  (dolist (action '("jetpacs.document.page" "jetpacs.document.edit" "jetpacs.document.save"))
    (jetpacs-undefaction action))
  nil)

(provide 'jetpacs-document)
;;; jetpacs-document.el ends here
