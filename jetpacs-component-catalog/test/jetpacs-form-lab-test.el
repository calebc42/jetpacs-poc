;;; jetpacs-form-lab-test.el --- Form Lab acceptance tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'jetpacs-form-lab)

(ert-deftest jetpacs-form-lab-registers-app-and-starter-preset ()
  "Form Lab registers its app, surface, actions, and starter showcase preset."
  (let ((entry (assoc jetpacs-form-lab-owner jetpacs-apps--registry)))
    (should entry)
    (should (equal (plist-get (cdr entry) :requires-extensions)
                   '("jetpacs.components"))))
  (should (jetpacs-forms-preset "jetpacs:showcase.capture"))
  (dolist (verb jetpacs-form-lab--verbs)
    (should (gethash verb jetpacs-action-handlers))))

(ert-deftest jetpacs-form-lab-source-is-inert-and-rejects-eval-syntax ()
  "Form Lab source round-trips inert plists and refuses reader-eval or code symbols."
  (let* ((preset (jetpacs-forms-preset "jetpacs:showcase.capture"))
         (source (jetpacs-authoring-print preset (* 256 1024))))
    (should (equal (jetpacs-form-lab-parse-source source)
                   (jetpacs-forms-validate-form preset)))
    (should-error
     (jetpacs-form-lab-parse-source
      "#.(progn (setq jpforms-pwned t) nil)"))
    (should-error
     (jetpacs-form-lab-parse-source
      "(:schema-version 1 :id \"x\" :title \"X\" :fields ((:id \"a\" :eval-me shell-command)))"))))

(ert-deftest jetpacs-form-lab-renders-all-five-sections ()
  "Every Form Lab tab compiles to a valid bounded root node."
  (let ((jetpacs-form-lab--draft nil)
        (jetpacs-form-lab--draft-error nil))
    (cl-letf (((symbol-function 'jetpacs-node-advertised-p)
               (lambda (_type _target) t)))
      (dolist (cell jetpacs-form-lab--sections)
        (let ((jetpacs-form-lab--section (cdr cell)))
          (let ((screen (jetpacs-form-lab--screen nil)))
            (should (jetpacs-root-node-p screen))
            (should (< (jetpacs-node-wire-bytes screen) (* 2 1024 1024)))))))))

(ert-deftest jetpacs-form-lab-override-persists-and-resets-cleanly ()
  "Customizing a preset in Form Lab updates `jetpacs-forms-resolve' and resets cleanly."
  (let ((jetpacs-forms-user-overrides nil)
        (jetpacs-forms-user-forms nil)
        (jetpacs-forms-persist-via-custom nil)
        (jetpacs-form-lab--selected-id "jetpacs:showcase.capture")
        (jetpacs-form-lab--draft nil))
    (cl-letf (((symbol-function 'jetpacs-event-stale-p) (lambda (_) nil))
              ((symbol-function 'jetpacs-app-defer-refresh) #'ignore)
              ((symbol-function 'jetpacs-shell-notify) #'ignore))
      (let* ((params '(:surface "app:jpforms"))
             (digest (jetpacs-form-lab--digest)))
        (jetpacs-form-lab--on-form-meta
         (list :digest digest :key "title" :value "My Custom Capture")
         params)
        (jetpacs-form-lab--on-save
         (list :digest (jetpacs-form-lab--digest))
         params)
        (should (equal (plist-get (jetpacs-forms-resolve "jetpacs:showcase.capture")
                                  :title)
                       "My Custom Capture"))
        (jetpacs-form-lab--on-reset-preset nil params)
        (should (equal (plist-get (jetpacs-forms-resolve "jetpacs:showcase.capture")
                                  :title)
                       "Typed Capture Showcase"))))))

(provide 'jetpacs-form-lab-test)
;;; jetpacs-form-lab-test.el ends here
