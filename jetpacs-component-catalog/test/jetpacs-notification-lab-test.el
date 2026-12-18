;;; jetpacs-notification-lab-test.el --- Notification Lab acceptance tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'jetpacs-notification-lab)

(ert-deftest jetpacs-notification-lab-registers-app-and-starter-presets ()
  "Notification Lab registers its app, surface, actions, and 4 showcase presets."
  (let ((entry (assoc jetpacs-notification-lab-owner jetpacs-apps--registry)))
    (should entry)
    (should (equal (plist-get (cdr entry) :requires-extensions)
                   '("jetpacs.components"))))
  (dolist (id '("jetpacs:showcase.inline-reply"
                "jetpacs:showcase.chronometer"
                "jetpacs:showcase.reminder"
                "jetpacs:showcase.snackbar"))
    (should (jetpacs-notifications-preset id)))
  (dolist (verb jetpacs-notification-lab--verbs)
    (should (gethash verb jetpacs-action-handlers))))

(ert-deftest jetpacs-notification-lab-source-is-inert-and-rejects-eval-syntax ()
  "Notification Lab source round-trips inert plists and refuses reader-eval or code."
  (let* ((preset (jetpacs-notifications-preset "jetpacs:showcase.inline-reply"))
         (source (jetpacs-authoring-print preset (* 256 1024))))
    (should (equal (jetpacs-notification-lab-parse-source source)
                   (jetpacs-notifications-validate-spec preset)))
    (should-error
     (jetpacs-notification-lab-parse-source
      "#.(progn (setq jpnotifs-pwned t) nil)"))
    (should-error
     (jetpacs-notification-lab-parse-source
      "(:schema-version 1 :id \"x\" :kind \"surface\" :title \"X\" :eval-me shell-command)"))))

(ert-deftest jetpacs-notification-lab-renders-all-five-sections-for-all-kinds ()
  "Every Notification Lab tab compiles to a valid bounded root node across kinds."
  (let ((jetpacs-notification-lab--draft nil)
        (jetpacs-notification-lab--draft-error nil))
    (cl-letf (((symbol-function 'jetpacs-node-advertised-p)
               (lambda (_type _target) t)))
      (dolist (preset-id '("jetpacs:showcase.inline-reply"
                           "jetpacs:showcase.reminder"
                           "jetpacs:showcase.snackbar"))
        (let ((jetpacs-notification-lab--selected-id preset-id)
              (jetpacs-notification-lab--draft nil))
          (dolist (cell jetpacs-notification-lab--sections)
            (let ((jetpacs-notification-lab--section (cdr cell)))
              (let ((screen (jetpacs-notification-lab--screen nil)))
                (should (jetpacs-root-node-p screen))
                (should (< (jetpacs-node-wire-bytes screen) (* 2 1024 1024)))))))))))

(ert-deftest jetpacs-notification-lab-override-mute-and-callbacks-work ()
  "Customizing a preset, simulating inline replies, and resetting work cleanly."
  (let ((jetpacs-notifications-user-overrides nil)
        (jetpacs-notifications-user-notifications nil)
        (jetpacs-notifications-persist-via-custom nil)
        (jetpacs-notification-lab--selected-id "jetpacs:showcase.inline-reply")
        (jetpacs-notification-lab--draft nil)
        (jetpacs-notification-lab--last-test-result nil))
    (cl-letf (((symbol-function 'jetpacs-event-stale-p) (lambda (_) nil))
              ((symbol-function 'jetpacs-app-defer-refresh) #'ignore)
              ((symbol-function 'jetpacs-shell-notify) #'ignore)
              ((symbol-function 'jetpacs-flow-continue)
               (lambda (fn) (funcall fn))))
      (let* ((params '(:surface "app:jpnotifs"))
             (digest (jetpacs-notification-lab--digest)))
        (jetpacs-notification-lab--on-content
         (list :digest digest :part "title" :value "Custom Inbox · {{sender}}")
         params)
        (jetpacs-notification-lab--on-save
         (list :digest (jetpacs-notification-lab--digest))
         params)
        (should (equal (plist-get (jetpacs-notifications-resolve
                                   "jetpacs:showcase.inline-reply")
                                  :title)
                       "Custom Inbox · {{sender}}"))
        ;; Simulated inline reply captures typed text and clears the scratch box
        (setq jetpacs-notification-lab--preview-reply "Ship it!")
        (jetpacs-notification-lab--on-sim-tap
         '(:action-id "reply" :label "Reply" :has-reply t)
         params)
        (should (string-search "Ship it!" jetpacs-notification-lab--last-test-result))
        (should (equal jetpacs-notification-lab--preview-reply ""))
        ;; Live Companion RemoteInput callback captures `:fields'
        (jetpacs-notification-lab--on-live-callback
         '(:source "surface" :spec_id "jetpacs:showcase.inline-reply" :action_id "reply")
         '(:fields (:reply "From Android Shade")))
        (should (string-search "From Android Shade"
                               jetpacs-notification-lab--last-test-result))
        ;; Reset restores canonical preset
        (jetpacs-notification-lab--on-reset-preset nil params)
        (should (equal (plist-get (jetpacs-notifications-resolve
                                   "jetpacs:showcase.inline-reply")
                                  :title)
                       "Inbox · {{sender}}"))))))

(provide 'jetpacs-notification-lab-test)
;;; jetpacs-notification-lab-test.el ends here
