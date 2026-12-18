;;; jetpacs-org-toolbar.el --- The org editor toolbar, as data (JA-5) -*- lexical-binding: t; -*-

;;; Commentary:

;; The org formatting toolbar, composed as pure SPEC 17.7 data across two
;; rails (`:bar "top"' for block/structural inserts, `:bar "bottom"' docked
;; above the keyboard for headings, DWIM outline controls, lists, inline
;; emphasis, links and dates).  The Companion interprets every item locally —
;; a snippet is one splice and one undo step, a `:line' op or `:context'
;; visibility check never contacts Emacs — so both rails work on the plain
;; (non-synchronized) editor and offline.
;;
;; `H' and `TODO' insert at the current section depth on tap (`heading' /
;; `todo' line ops) and open an explicit H1–H6 / TODO 1–6 level menu on
;; long-press (`heading-1'..`heading-6' / `todo-1'..`todo-6', replacing
;; existing stars without duplicating them).  Outline movement and depth
;; buttons carry `:context "outline"' and heading-only affordances carry
;; `:context "heading"', surfacing dynamically when the caret enters a
;; heading or list item.

;;; Code:

(require 'jetpacs-widgets)

(defvar jetpacs-org-toolbar-src-languages
  '("emacs-lisp" "python" "shell" "kotlin" "java" "javascript"
    "sql" "c" "rust" "go" "org" "text")
  "Preset languages offered by the source-block menu.")

(defun jetpacs-org-toolbar--src-item (lang)
  "A menu item splicing a LANG source block around the cursor."
  (jetpacs-toolbar-item
   :label lang
   :snippet (format "#+begin_src %s\n${cursor}\n#+end_src" lang)
   :placement "block"))

(defun jetpacs-org-toolbar--level-item (prefix n)
  "A menu item setting the heading on the cursor line to PREFIX at level N."
  (jetpacs-toolbar-item
   :label (format "%s %d" prefix n)
   :line (format "%s-%d" (if (equal prefix "TODO") "todo" "heading") n)))

(defun jetpacs-org-toolbar ()
  "The baseline Org editing toolbar: a list of SPEC 17.7 ToolbarItems."
  (list
   ;; Top rail: structural & block-level inserts.
   (jetpacs-toolbar-item
    :icon "terminal" :label "Src" :bar "top"
    :menu (append (mapcar #'jetpacs-org-toolbar--src-item
                          jetpacs-org-toolbar-src-languages)
                  (list (jetpacs-toolbar-item
                         :label "Custom…"
                         :snippet "#+begin_src ${input:Language}\n${cursor}\n#+end_src"
                         :placement "block"))))
   (jetpacs-toolbar-item :icon "tune" :label "Props"
                         :bar "top" :context "heading"
                         :snippet ":PROPERTIES:\n:END:"
                         :placement "block")
   ;; Bottom rail (above the keyboard): headings, DWIM outline controls,
   ;; lists, emphasis, links and dates.
   (jetpacs-toolbar-item
    :icon "title" :label "H" :bar "bottom"
    :line "heading"
    :long-press
    (list :menu (mapcar (lambda (n) (jetpacs-org-toolbar--level-item "H" n))
                        '(1 2 3 4 5 6))))
   (jetpacs-toolbar-item
    :icon "task_alt" :label "TODO" :bar "bottom"
    :line "todo"
    :long-press
    (list :menu (mapcar (lambda (n) (jetpacs-org-toolbar--level-item "TODO" n))
                        '(1 2 3 4 5 6))))
   (jetpacs-toolbar-item :icon "format_indent_decrease"
                         :bar "bottom" :context "outline"
                         :line "promote")
   (jetpacs-toolbar-item :icon "format_indent_increase"
                         :bar "bottom" :context "outline"
                         :line "demote")
   (jetpacs-toolbar-item :icon "arrow_upward"
                         :bar "bottom" :context "outline"
                         :line "move-up")
   (jetpacs-toolbar-item :icon "arrow_downward"
                         :bar "bottom" :context "outline"
                         :line "move-down")
   (jetpacs-toolbar-item :icon "checklist" :bar "bottom"
                         :snippet "- [ ] " :placement "line-start")
   (jetpacs-toolbar-item :icon "format_list_bulleted" :bar "bottom"
                         :snippet "- " :placement "line-start")
   (jetpacs-toolbar-item :icon "format_list_numbered" :bar "bottom"
                         :snippet "1. " :placement "line-start")
   (jetpacs-toolbar-item :icon "percent" :label "[/]"
                         :bar "bottom" :context "heading"
                         :snippet "[/]"
                         :long-press '(:snippet "[%]"))
   (jetpacs-toolbar-item :icon "format_bold" :bar "bottom"
                         :snippet "*${selection}*")
   (jetpacs-toolbar-item :icon "format_italic" :bar "bottom"
                         :snippet "/${selection}/")
   (jetpacs-toolbar-item :icon "code" :bar "bottom"
                         :snippet "~${selection}~")
   (jetpacs-toolbar-item :icon "format_strikethrough" :bar "bottom"
                         :snippet "+${selection}+")
   (jetpacs-toolbar-item :icon "link" :bar "bottom"
                         :snippet "[[${cursor}][${selection}]]")
   (jetpacs-toolbar-item :icon "calendar_today" :bar "bottom"
                         :snippet "[${date}]"
                         :long-press '(:snippet "<${date}>"))))

(provide 'jetpacs-org-toolbar)
;;; jetpacs-org-toolbar.el ends here
