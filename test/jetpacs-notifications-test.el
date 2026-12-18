;;; jetpacs-notifications-test.el --- ERT suite for jetpacs-notifications -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'jetpacs-notifications)

(ert-deftest jetpacs-notifications-interpolates-templates-safely ()
  "Template interpolation substitutes scalar vars and never evaluates Lisp."
  (should (equal (jetpacs-notifications-interpolate
                  "Hello {{person}} ({{circle}})"
                  '(:person "Evelyn")
                  '(("person" . "Fallback") ("circle" . "Friends")))
                 "Hello Evelyn (Friends)"))
  (should (equal (jetpacs-notifications-interpolate
                  "{{#.(error \"boom\")}} literal {{count}}"
                  '(:count 3))
                 "{{#.(error \"boom\")}} literal 3"))
  (let ((spec '(:schema-version 1
                :id "test:vars"
                :kind "surface"
                :title "Hi {{who}}"
                :body "{{msg}}"
                :extra-lines ("Line {{extra}}")
                :sample-vars (("seeded" . "yes"))
                :actions ((:id "a1" :label "Reply {{who}}" :action "test.act")))))
    (should (equal (jetpacs-notifications-template-vars spec)
                   '("extra" "msg" "seeded" "who")))))

(ert-deftest jetpacs-notifications-compiles-valid-ebp-surface-and-reminder ()
  "Surface and reminder compilers emit strictly valid EBP §18.5 & §18.6 payloads."
  (let* ((surf-spec
          '(:schema-version 1
            :id "test:surface"
            :owner "test-owner"
            :kind "surface"
            :label "Focus Timer"
            :surface-name "focus-timer"
            :channel "timers"
            :priority "high"
            :category "stopwatch"
            :ongoing t
            :chronometer "count_down"
            :title "Focus · {{task}}"
            :body "Session {{n}}"
            :extra-lines ("Stay focused")
            :actions
            ((:id "reply"
              :label "Log Note"
              :icon "reply"
              :action "test.log"
              :dismiss t
              :input (:key "reply" :hint "Quick thought…")))))
         (compiled-surf
          (jetpacs-notifications-compile-surface
           surf-spec
           :vars '(:task "Write Plan" :n 2)
           :base-ms 1795103000000)))
    (should (jetpacs-check-profile (plist-get compiled-surf :body) 'notification))
    (let ((meta (plist-get compiled-surf :meta)))
      (should (equal (plist-get meta :channel) "timers"))
      (should (equal (plist-get meta :priority) "high"))
      (should (eq (plist-get meta :ongoing) t))
      (should (equal (plist-get (plist-get meta :chronometer) :base_ms)
                     1795103000000))
      (should (eq (plist-get (plist-get meta :chronometer) :count_down) t))
      (should (= (length (plist-get meta :actions)) 1))
      (let ((act0 (aref (plist-get meta :actions) 0)))
        (should (equal (plist-get act0 :label) "Log Note"))
        (should (eq (plist-get act0 :dismiss) t))
        (should (equal (plist-get (plist-get act0 :input) :key) "reply")))))
  ;; Reminder compilation gates :actions and :open_surface on `reminders.actions'
  (let ((rem-spec
         '(:schema-version 1
           :id "test:reminder"
           :owner "test-owner"
           :kind "reminder"
           :label "CRM Reminder"
           :open-surface "app:test"
           :title "Call {{person}}"
           :body "{{when}}"
           :actions
           ((:id "done" :label "Done" :icon "check" :action "test.done" :dismiss t)))))
    (cl-letf (((symbol-function 'jetpacs-granted-p) (lambda (&rest _) nil)))
      (let ((basic (jetpacs-notifications-compile-reminder
                    rem-spec
                    :reminder-id "rem-1"
                    :at-ms 50000
                    :vars '(:person "Ada" :when "09:00")
                    :tap-action '(:action "test.open"))))
        (should (equal (plist-get basic :title) "Call Ada"))
        (should-not (plist-member basic :actions))
        (should-not (plist-get (plist-get basic :on_tap) :open_surface))
        (should (jetpacs-device--reminder-check basic))))
    (cl-letf (((symbol-function 'jetpacs-granted-p)
               (lambda (cap &rest _) (member cap '("reminders.actions" "offline.wake")))))
      (let ((rich (jetpacs-notifications-compile-reminder
                   rem-spec
                   :reminder-id "rem-2"
                   :at-ms 60000
                   :vars '(:person "Ada" :when "09:00")
                   :tap-action '(:action "test.open"))))
        (should (equal (plist-get (plist-get rich :on_tap) :open_surface) "app:test"))
        (should (equal (plist-get (plist-get rich :on_tap) :when_offline) "wake"))
        (should (= (length (plist-get rich :actions)) 1))
        (should (jetpacs-device--reminder-check rich))))))

(ert-deftest jetpacs-notifications-overrides-mute-and-preview-work ()
  "Overrides customize templates/mute state, preserve new actions, and render previews."
  (let ((jetpacs-notifications-user-overrides nil)
        (jetpacs-notifications-user-notifications nil)
        (jetpacs-notifications-persist-via-custom nil))
    (unwind-protect
        (progn
          (jetpacs-notifications-register-preset
           '(:schema-version 1
             :id "test-owner:alert"
             :owner "test-owner"
             :kind "reminder"
             :label "Alert"
             :title "Default: {{item}}"
             :body "Body"
             :sample-vars (("item" . "Demo"))
             :actions ((:id "a1" :label "First" :action "test.a1")
                       (:id "a2" :label "Second" :action "test.a2"))))
          ;; Save custom title override with only a1; a2 from preset must still merge
          (jetpacs-notifications-save-override
           "test-owner:alert"
           '(:schema-version 1
             :id "test-owner:alert"
             :owner "test-owner"
             :kind "reminder"
             :label "Alert"
             :title "Custom: {{item}}"
             :body "Body"
             :actions ((:id "a1" :label "Renamed" :action "test.a1"))))
          (let ((resolved (jetpacs-notifications-resolve "test-owner:alert")))
            (should (equal (plist-get resolved :title) "Custom: {{item}}"))
            (should (= (length (plist-get resolved :actions)) 2))
            (should (equal (plist-get (car (plist-get resolved :actions)) :label)
                           "Renamed"))
            (let ((preview (jetpacs-notifications-render-preview resolved)))
              (should (jetpacs-root-node-p preview))))
          ;; Mute preset via :enabled nil -> compile-reminder returns nil
          (jetpacs-notifications-save-override
           "test-owner:alert"
           (plist-put (copy-tree (jetpacs-notifications-resolve "test-owner:alert"))
                      :enabled nil))
          (should-not (jetpacs-notifications-enabled-p "test-owner:alert"))
          (should-not (jetpacs-notifications-compile-reminder
                       "test-owner:alert" :reminder-id "r1" :at-ms 1000)))
      (jetpacs-notifications-unregister-owner "test-owner"))))

(ert-deftest jetpacs-notifications-snackbar-and-toast-dispatch ()
  "Snackbar presets route to `jetpacs-shell-notify' or `jetpacs-toast' when enabled."
  (let (snack-called toast-called)
    (cl-letf (((symbol-function 'jetpacs-shell-notify)
               (lambda (text surface &rest keys)
                 (setq snack-called (list text surface keys))))
              ((symbol-function 'jetpacs-toast)
               (lambda (text &rest keys)
                 (setq toast-called (list text keys)))))
      (jetpacs-notifications-send-snackbar
       '(:schema-version 1
         :id "test:snack"
         :kind "snackbar"
         :variant "snackbar"
         :duration "long"
         :body "Saved {{file}}"
         :actions ((:id "undo" :label "Undo" :action "test.undo")))
       :vars '(:file "notes.org")
       :surface "app:test")
      (should (equal (car snack-called) "Saved notes.org"))
      (should (equal (plist-get (nth 2 snack-called) :action-label) "Undo"))
      (jetpacs-notifications-send-snackbar
       '(:schema-version 1
         :id "test:toast"
         :kind "snackbar"
         :variant "toast"
         :body "Copied!"))
      (should (equal (car toast-called) "Copied!")))))

(provide 'jetpacs-notifications-test)
;;; jetpacs-notifications-test.el ends here
