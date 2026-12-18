;;; jetpacs-org-forms.el --- Org Mode field types and helpers for jetpacs-forms -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; Registers reusable Org Mode field types (`org-todo', `org-priority',
;; `org-tags', `org-effort', `org-file') into `jetpacs-forms', and provides
;; helpers for reading and persisting user-configured `:org-property' fields
;; on Org headings.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'org)
(require 'jetpacs-forms)
(require 'jetpacs-org-settings nil t)

(defconst jetpacs-org-forms-owner "org-mode"
  "Owner used when registering Org domain types in `jetpacs-forms'.")

(defun jetpacs-org-forms--todo-options ()
  "Return Org TODO keyword option plists from `org-todo-keywords'."
  (let (words)
    (dolist (entry org-todo-keywords)
      (dolist (item (cdr-safe entry))
        (when (and (stringp item) (not (equal item "|")))
          (let ((clean (replace-regexp-in-string "(.*)" "" item)))
            (unless (string-empty-p clean)
              (cl-pushnew clean words :test #'equal))))))
    (mapcar (lambda (kw) (list :value kw :label kw))
            (or (nreverse words) '("TODO" "NEXT" "WAITING" "DONE")))))

(defun jetpacs-org-forms--priority-options ()
  "Return Org priority option plists (`A', `B', `C')."
  '((:value "A" :label "#A · High")
    (:value "B" :label "#B · Medium")
    (:value "C" :label "#C · Low")))

(defun jetpacs-org-forms--tag-options ()
  "Return curated Org tag option plists from `org-tag-alist'."
  (let (tags)
    (dolist (item org-tag-alist)
      (when (and (consp item) (stringp (car item)))
        (cl-pushnew (car item) tags :test #'equal)))
    (mapcar (lambda (tname) (list :value tname :label tname))
            (sort tags #'string<))))

(defun jetpacs-org-forms--file-options ()
  "Return `.org' file option plists under `org-directory' when readable."
  (when (and (boundp 'org-directory)
             (stringp org-directory)
             (file-directory-p org-directory)
             (not (file-remote-p org-directory)))
    (mapcar (lambda (path)
              (let ((rel (file-relative-name path org-directory)))
                (list :value rel :label rel)))
            (seq-take
             (sort (directory-files org-directory t "\\.org\\'") #'string<)
             40))))

(defun jetpacs-org-forms-read-properties-at-point (form-or-id)
  "Read `:org-property' initial values at Org heading point for FORM-OR-ID.
Returns an alist `((\"field_id\" . \"PROP_VALUE\") ...)' suitable for passing
as `:initial' to `jetpacs-forms-open'."
  (let ((form (ignore-errors (jetpacs-forms-resolve form-or-id)))
        (initial nil))
    (when (and form (derived-mode-p 'org-mode))
      (dolist (field (plist-get form :fields))
        (when-let* ((prop (plist-get field :org-property))
                    (val (org-entry-get (point) (upcase prop))))
          (push (cons (plist-get field :id) val) initial))))
    (nreverse initial)))

(defun jetpacs-org-forms-apply-extra-properties (values-plist &optional pom excluded-props)
  "Write `:extra-org-properties' from VALUES-PLIST onto Org entry at POM.
POM defaults to `(point)'.  EXCLUDED-PROPS is an optional list of uppercase
property names the caller already wrote directly so they are not written twice."
  (let ((marker (or pom (point)))
        (excluded (mapcar #'upcase excluded-props)))
    (dolist (cell (plist-get values-plist :extra-org-properties))
      (let ((prop (upcase (car cell)))
            (val (cdr cell)))
        (unless (member prop excluded)
          (if (or (null val) (string-empty-p (string-trim val)))
              (when (org-entry-get marker prop)
                (org-entry-delete marker prop))
            (org-entry-put marker prop val)))))))

(defun jetpacs-org-forms-register ()
  "Register Org Mode field types in `jetpacs-forms'."
  (jetpacs-forms-register-type
   "org-todo"
   :owner jetpacs-org-forms-owner
   :label "Org TODO Keyword"
   :base-type "select"
   :options-fn #'jetpacs-org-forms--todo-options)
  (jetpacs-forms-register-type
   "org-priority"
   :owner jetpacs-org-forms-owner
   :label "Org Priority"
   :base-type "segmented"
   :options-fn #'jetpacs-org-forms--priority-options)
  (jetpacs-forms-register-type
   "org-tags"
   :owner jetpacs-org-forms-owner
   :label "Org Tags"
   :base-type "chips"
   :options-fn #'jetpacs-org-forms--tag-options
   :default-props '(:allow-add t :hint "Add tag…"))
  (jetpacs-forms-register-type
   "org-effort"
   :owner jetpacs-org-forms-owner
   :label "Org Effort Duration"
   :base-type "duration"
   :format-fn #'identity
   :parse-fn #'jetpacs-forms-format-duration
   :default-props '(:hint "e.g. 30m or 1h 30m"))
  (jetpacs-forms-register-type
   "org-file"
   :owner jetpacs-org-forms-owner
   :label "Org File"
   :base-type "select"
   :options-fn #'jetpacs-org-forms--file-options
   :default-props '(:allow-add t)))

(jetpacs-org-forms-register)

(provide 'jetpacs-org-forms)
;;; jetpacs-org-forms.el ends here
