;;; jetpacs-automations-test.el --- Tests for Tasker-style Automation Studio -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Unit tests for `jetpacs-automations': deterministic screen rendering,
;; EBP Section 21 wire trigger compilation, rule creation/toggle/delete,
;; Rule Builder dialog dropdown construction, and `capture-inbox' execution.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'jetpacs-automations)

(ert-deftest jetpacs-automations-screen-is-deterministic ()
  "Repeated builds of `jetpacs-automations-screen' produce identical JSON."
  (jetpacs-automations-reset)
  (let ((jetpacs-automations--state
         (list :synced-count 2
               :sync-error nil
               :states '(:battery.level (:level 84)
                         :power (:state "connected" :plug "usb")
                         :screen (:state "unlocked")
                         :network (:connected t :transports ["wifi"])
                         :calendar.event (:ongoing nil))
               :last-events
               (list (list :id "rule-meeting-focus"
                           :name "Meeting Focus Mode"
                           :time "18:00:00"
                           :source "manual-test"
                           :summary "Captured TODO to inbox.org")))))
    (let ((first (jetpacs-node->canonical-json (jetpacs-automations-screen)))
          (second (jetpacs-node->canonical-json (jetpacs-automations-screen))))
      (should (equal first second))
      (should (string-search "Automation Studio" first))
      (should (string-search "Battery: 84% (Charging USB)" first))
      (should (string-search "Meeting Focus Mode" first))
      (should (string-search "jetpacs.automations.new-rule" first)))))

(ert-deftest jetpacs-automations-compiles-valid-ebp-wire-triggers ()
  "Enabled rules compile into valid EBP Section 21 trigger plists."
  (jetpacs-automations-reset)
  (let* ((rule (list :id "rule-work-focus"
                     :name "Work Meeting DND"
                     :enabled t
                     :trigger-preset "calendar-started"
                     :condition-preset "work-hours"
                     :device-effect "dnd-priority"
                     :org-action "capture-inbox"
                     :action-arg "Focus meeting"))
         (wire (jetpacs-automations--rule->wire-trigger rule)))
    (should (equal (plist-get wire :id) "rule-work-focus"))
    (should (equal (plist-get wire :type) "calendar.event"))
    (should (equal (plist-get wire :params) '(:event "started")))
    (should (vectorp (plist-get wire :when)))
    (should (= (length (plist-get wire :when)) 1))
    (should (vectorp (plist-get wire :on_fire)))
    (should (equal (aref (plist-get wire :on_fire) 0)
                   '(:cap "dnd.set" :args (:mode "priority"))))))

(ert-deftest jetpacs-automations-rule-lifecycle-and-inbox-capture ()
  "Creating, toggling, testing, and deleting a rule updates state and inbox.org."
  (jetpacs-automations-reset)
  (let* ((dir (file-name-as-directory
               (file-truename (make-temp-file "automations-inbox" t))))
         (org-directory dir)
         (ebp-org-roots (list dir))
         (jetpacs-automations-inbox-file "inbox.org")
         shown-dialog)
    (unwind-protect
        (cl-letf (((symbol-function 'jetpacs-settings-save-variable) #'ignore)
                  ((symbol-function 'jetpacs-settings-dialog-close) #'ignore)
                  ((symbol-function 'jetpacs-shell-notify) #'ignore)
                  ((symbol-function 'jetpacs-flow-continue) #'ignore)
                  ((symbol-function 'jetpacs-settings-show-dialog)
                   (lambda (_id spec &rest _) (setq shown-dialog spec))))
          ;; 1. Verify Rule Builder dialog builds valid dropdowns.
          (jetpacs-automations--show-rule-dialog nil nil)
          (should shown-dialog)
          (let ((dialog-json (jetpacs-node->canonical-json shown-dialog)))
            (should (string-search "Calendar Event Started" dialog-json))
            (should (string-search "Do Not Disturb -> Priority Only" dialog-json)))
          ;; 2. Save a new rule.
          (should (eq 'accepted
                      (jetpacs-automations--on-save-rule
                       '(:id "rule-custom-1")
                       '(:fields (:auto-rule-name "Gym Arrival"
                                  :auto-rule-trigger "wifi-available"
                                  :auto-rule-condition "always"
                                  :auto-rule-device-effect "vibrate-short"
                                  :auto-rule-org-action "capture-inbox"
                                  :auto-rule-arg "Start workout session")))))
          (let ((saved (cl-find "rule-custom-1" jetpacs-automations-rules
                                :key (lambda (r) (plist-get r :id))
                                :test #'equal)))
            (should saved)
            (should (plist-get saved :enabled))
            ;; 3. Test-fire the rule and verify inbox.org capture.
            (should (eq 'accepted
                        (jetpacs-automations--on-test-rule
                         '(:id "rule-custom-1") nil)))
            (let ((inbox-path (jetpacs-automations--inbox-path)))
              (should (file-exists-p inbox-path))
              (with-temp-buffer
                (insert-file-contents inbox-path)
                (should (string-search "* TODO Start workout session :automation:inbox:"
                                       (buffer-string)))
                (should (string-search ":AUTOMATION_RULE: Gym Arrival (rule-custom-1)"
                                       (buffer-string)))))
            ;; 4. Toggle and delete the rule.
            (should (eq 'accepted
                        (jetpacs-automations--on-toggle-rule
                         '(:id "rule-custom-1") nil)))
            (should-not (plist-get
                         (cl-find "rule-custom-1" jetpacs-automations-rules
                                  :key (lambda (r) (plist-get r :id))
                                  :test #'equal)
                         :enabled))
            (should (eq 'accepted
                        (jetpacs-automations--on-delete-rule
                         '(:id "rule-custom-1") nil)))
            (should-not (cl-find "rule-custom-1" jetpacs-automations-rules
                                 :key (lambda (r) (plist-get r :id))
                                 :test #'equal))))
      (when-let* ((buf (find-buffer-visiting
                        (expand-file-name "inbox.org" dir))))
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf))
      (delete-directory dir t)
      (ebp-org-reset))))

(ert-deftest jetpacs-automations-quick-settings-tiles-lifecycle ()
  "Configuring, building, toggling, and tapping Quick Settings tiles works."
  (jetpacs-automations-reset)
  (let* ((dir (file-name-as-directory
               (file-truename (make-temp-file "automations-tiles" t))))
         (org-directory dir)
         (ebp-org-roots (list dir))
         (jetpacs-automations-inbox-file "inbox.org")
         shown-dialog)
    (unwind-protect
        (cl-letf (((symbol-function 'jetpacs-settings-save-variable) #'ignore)
                  ((symbol-function 'jetpacs-settings-dialog-close) #'ignore)
                  ((symbol-function 'jetpacs-shell-notify) #'ignore)
                  ((symbol-function 'jetpacs-flow-continue) #'ignore)
                  ((symbol-function 'jetpacs-settings-show-dialog)
                   (lambda (_id spec &rest _) (setq shown-dialog spec))))
          ;; 1. Build a `tile:custom1' SurfaceSpec and verify wire structure.
          (let ((spec1 (jetpacs-automations--build-tile-spec "custom1"))
                (spec5 (jetpacs-automations--build-tile-spec "custom5")))
            (should (equal (plist-get spec1 :label) "Quick Inbox"))
            (should (equal (plist-get spec1 :subtitle) "Capture TODO"))
            (should (equal (plist-get (plist-get spec1 :on_tap) :action)
                           "jetpacs.automations.tile-tap"))
            (should (equal (plist-get (plist-get spec5 :on_tap) :builtin)
                           "surface.open")))
          ;; 2. Verify Tile Editor dialog renders.
          (jetpacs-automations--show-tile-dialog
           (car jetpacs-automations-tiles) nil)
          (should shown-dialog)
          (should (string-search "Configure Quick Settings Tile 1"
                                 (jetpacs-node->canonical-json shown-dialog)))
          ;; 3. Save custom tile settings and tap-fire it.
          (should (eq 'accepted
                      (jetpacs-automations--on-save-tile
                       '(:slot "custom1")
                       '(:fields (:auto-tile-label "Voice Idea"
                                  :auto-tile-subtitle "Inbox"
                                  :auto-tile-preset "quick-inbox"
                                  :auto-tile-arg "Follow up on architecture notes")))))
          (should (eq 'accepted
                      (jetpacs-automations--on-tile-tap
                       '(:tile "custom1") nil)))
          (let ((inbox-path (jetpacs-automations--inbox-path)))
            (should (file-exists-p inbox-path))
            (with-temp-buffer
              (insert-file-contents inbox-path)
              (should (string-search "* TODO Follow up on architecture notes :automation:inbox:"
                                     (buffer-string)))))
          ;; 4. Tap `focus-toggle' tile (`custom2') and verify `:active' toggles.
          (should (eq 'accepted
                      (jetpacs-automations--on-tile-tap
                       '(:tile "custom2") nil)))
          (let ((tile2 (cl-find "custom2" jetpacs-automations-tiles
                                :key (lambda (row) (plist-get row :slot))
                                :test #'equal)))
            (should (plist-get tile2 :active))))
      (when-let* ((buf (find-buffer-visiting
                        (expand-file-name "inbox.org" dir))))
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf))
      (delete-directory dir t)
      (ebp-org-reset))))

(ert-deftest jetpacs-automations-calendar-org-agenda-sync ()
  "Upserting `calendar.events' into `calendar.org' creates and updates Agenda entries."
  (jetpacs-automations-reset)
  (let* ((dir (file-name-as-directory
               (file-truename (make-temp-file "automations-cal" t))))
         (org-directory dir)
         (org-agenda-files (list dir))
         (ebp-org-roots (list dir))
         (jetpacs-automations-calendar-file "calendar.org")
         shown-dialog)
    (unwind-protect
        (cl-letf (((symbol-function 'jetpacs-settings-save-variable) #'ignore)
                  ((symbol-function 'jetpacs-settings-dialog-close) #'ignore)
                  ((symbol-function 'jetpacs-shell-notify) #'ignore)
                  ((symbol-function 'jetpacs-flow-continue) #'ignore)
                  ((symbol-function 'jetpacs-settings-show-dialog)
                   (lambda (_id spec &rest _) (setq shown-dialog spec))))
          ;; 1. Verify Calendar configuration dialog builds cleanly.
          (jetpacs-automations--show-calendar-dialog nil)
          (should shown-dialog)
          (should (string-search "Configure Calendar & Org Agenda Sync"
                                 (jetpacs-node->canonical-json shown-dialog)))
          ;; 2. Upsert two events and verify active Org timestamps in calendar.org.
          (let* ((ev1 (list :event_id 101
                            :title "Architecture Sync"
                            :calendar_id "1"
                            :calendar_name "Work"
                            :begin_ms 1763658000000
                            :end_ms 1763661600000
                            :all_day nil
                            :location "Room 4A"))
                 (ev2 (list :event_id 202
                            :title "Company Holiday"
                            :calendar_id "2"
                            :calendar_name "Holidays"
                            :begin_ms 1763708400000
                            :end_ms 1763794800000
                            :all_day t))
                 (path (jetpacs-automations--upsert-calendar-events
                        (list ev1 ev2))))
            (should (file-exists-p path))
            (with-temp-buffer
              (insert-file-contents path)
              (let ((text (buffer-string)))
                (should (string-search "** Architecture Sync :calendar:" text))
                (should (string-search ":CALENDAR_INSTANCE_KEY: 101:1763658000000" text))
                (should (string-search ":LOCATION: Room 4A" text))
                (should (string-search "** Company Holiday :calendar:" text))))
            ;; 3. Re-upsert ev1 with an updated title and verify in-place update
            ;; without duplicate `:CALENDAR_INSTANCE_KEY:'.
            (jetpacs-automations--upsert-calendar-events
             (list (plist-put (copy-sequence ev1) :title "Architecture Deep Dive")))
            (with-temp-buffer
              (insert-file-contents path)
              (let ((text (buffer-string)))
                (should (string-search "** Architecture Deep Dive :calendar:" text))
                (should-not (string-search "** Architecture Sync :calendar:" text))))))
      (when-let* ((buf (find-buffer-visiting
                        (expand-file-name "calendar.org" dir))))
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf))
      (delete-directory dir t)
      (ebp-org-reset))))

(ert-deftest jetpacs-automations-health-steps-log-and-habit ()
  "Logging `health.steps' writes to `health.org' and completes the step habit."
  (jetpacs-automations-reset)
  (let* ((dir (file-name-as-directory
               (file-truename (make-temp-file "automations-health" t))))
         (org-directory dir)
         (org-agenda-files (list dir))
         (ebp-org-roots (list dir))
         (jetpacs-automations-health-file "health.org")
         (jetpacs-automations-steps-goal 8000)
         shown-dialog)
    (unwind-protect
        (cl-letf (((symbol-function 'jetpacs-settings-save-variable) #'ignore)
                  ((symbol-function 'jetpacs-settings-dialog-close) #'ignore)
                  ((symbol-function 'jetpacs-shell-notify) #'ignore)
                  ((symbol-function 'jetpacs-flow-continue) #'ignore)
                  ((symbol-function 'jetpacs-settings-show-dialog)
                   (lambda (_id spec &rest _) (setq shown-dialog spec))))
          ;; 1. Verify Health Step Goal dialog renders.
          (jetpacs-automations--show-health-dialog nil)
          (should shown-dialog)
          (should (string-search "Daily Step Goal & Org Habit"
                                 (jetpacs-node->canonical-json shown-dialog)))
          ;; 2. Log 4,500 steps (below 8,000 goal): habit stays open for today.
          (let ((res1 (jetpacs-automations-log-steps-to-org
                       4500 "sensor" (format-time-string "%Y-%m-%d"))))
            (should (file-exists-p (car res1)))
            (should-not (cdr res1)))
          ;; 3. Log 8,500 steps (meets 8,000 goal): habit marks DONE and advances.
          (let ((res2 (jetpacs-automations-log-steps-to-org
                       8500 "combined" (format-time-string "%Y-%m-%d"))))
            (should (cdr res2))
            (with-temp-buffer
              (insert-file-contents (car res2))
              (let ((text (buffer-string)))
                (should (string-search "8500 | 8000 | combined | GOAL MET" text))
                (should (string-search ":HEALTH_GOAL_STEPS: 8000" text))))))
      (when-let* ((buf (find-buffer-visiting
                        (expand-file-name "health.org" dir))))
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf))
      (delete-directory dir t)
      (ebp-org-reset))))

(provide 'jetpacs-automations-test)
;;; jetpacs-automations-test.el ends here
