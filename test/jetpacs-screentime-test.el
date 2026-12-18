;;; jetpacs-screentime-test.el --- Tests for dual-mode screen time & habits -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Unit tests for `jetpacs-screentime': dual-mode refresh (UsageStatsManager
;; vs. permissionless screen-on fallback), threshold reminder arming and
;; screen-off cancellation, interactive threshold dialog saves, automatic
;; midnight/day-rollover Org summary logging, installed-app habit goal creation
;; and per-app budget auto-completion, and deterministic card rendering.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'jetpacs-screentime)
(require 'jetpacs-org-habits)

(ert-deftest jetpacs-screentime-card-is-deterministic ()
  "Repeated builds of `jetpacs-screentime-card' produce identical JSON."
  (jetpacs-screentime-reset)
  (let ((jetpacs-screentime--state
         (list :day "2026-11-19"
               :mode 'usage-stats
               :permission-granted t
               :usage-supported t
               :screen-state "unlocked"
               :total-ms 3900000
               :fallback-ms 1200000
               :session-ms 600000
               :session-start-ms 1000
               :last-sample-ms 601000
               :daily-notified-day nil
               :apps (list (list :package "org.gnu.emacs"
                                 :label "Emacs"
                                 :foreground-ms 2700000)
                           (list :package "com.calebc42.jetpacs.companion"
                                 :label "Jetpacs"
                                 :foreground-ms 1200000)))))
    (let ((first (jetpacs-node->canonical-json (jetpacs-screentime-card)))
          (second (jetpacs-node->canonical-json (jetpacs-screentime-card))))
      (should (equal first second))
      (should (string-search "1h 05m" first))
      (should (string-search "Emacs" first))
      (should (string-search "UsageStatsManager" first))
      (should (string-search "jetpacs.screentime.edit-daily-limit" first))
      (should (string-search "jetpacs.screentime.edit-session-limit" first))
      (should (string-search "jetpacs.screentime.edit-week-start" first))
      (should (string-search "Week starts: Mon" first))
      (should (string-search "Open 20261119.org" first))
      (should (string-search "jetpacs.screentime.new-habit" first))
      (should-not (string-search "Sync Habit Goals" first))
      (should-not (string-search "Log to Org" first)))))

(ert-deftest jetpacs-screentime-fallback-and-threshold-reminders ()
  "Fallback mode accumulates unlocked screen time and arms/clears reminders."
  (jetpacs-screentime-reset)
  (let ((jetpacs-screentime-daily-limit-minutes 60)
        (jetpacs-screentime-session-limit-minutes 20))
    (jetpacs-screentime--update-fallback-clock "2026-11-19" 1000000 "unlocked")
    (jetpacs-screentime--update-fallback-clock "2026-11-19" 1120000 "unlocked")
    (should (= (plist-get jetpacs-screentime--state :fallback-ms) 120000))
    (should (= (plist-get jetpacs-screentime--state :session-ms) 120000))
    (let ((reminders (jetpacs-screentime--build-reminders 1120000)))
      (should (= (length reminders) 2))
      (should (cl-find "screentime-session" reminders
                       :key (lambda (r) (plist-get r :id)) :test #'equal))
      (should (cl-find "screentime-daily" reminders
                       :key (lambda (r) (plist-get r :id)) :test #'equal)))
    ;; Turning the screen off clears active session and suppresses reminders.
    (jetpacs-screentime--update-fallback-clock "2026-11-19" 1180000 "off")
    (should-not (plist-get jetpacs-screentime--state :session-start-ms))
    (should (null (jetpacs-screentime--build-reminders 1180000)))))

(ert-deftest jetpacs-screentime-threshold-dialog-saves-custom-minutes ()
  "Saving from Daily Alert and Session Break dialogs updates the limits."
  (jetpacs-screentime-reset)
  (let ((jetpacs-screentime-daily-limit-minutes 120)
        (jetpacs-screentime-session-limit-minutes 30))
    (cl-letf (((symbol-function 'jetpacs-settings-save-variable) #'ignore)
              ((symbol-function 'jetpacs-settings-dialog-close) #'ignore)
              ((symbol-function 'jetpacs-shell-notify) #'ignore)
              ((symbol-function 'jetpacs-flow-continue) #'ignore))
      (should (eq 'accepted
                  (jetpacs-screentime--on-save-daily
                   nil '(:fields (:screentime-daily-minutes "95")))))
      (should (= jetpacs-screentime-daily-limit-minutes 95))
      (should (eq 'accepted
                  (jetpacs-screentime--on-save-session
                   '(:minutes 25) nil)))
      (should (= jetpacs-screentime-session-limit-minutes 25)))))

(ert-deftest jetpacs-screentime-new-habit-dialog-builds-valid-dropdown ()
  "The New Habit Goal dialog builds a valid dropdown from installed apps."
  (jetpacs-screentime-reset)
  (let ((jetpacs-screentime--state
         (list :installed-apps
               (list (list :package "com.google.android.youtube"
                           :label "YouTube")
                     (list :package "org.gnu.emacs"
                           :label "Emacs"))))
        shown-spec)
    (cl-letf (((symbol-function 'jetpacs-settings-show-dialog)
               (lambda (_id spec &rest _) (setq shown-spec spec))))
      (jetpacs-screentime--show-new-habit-dialog nil)
      (should shown-spec)
      (let ((json (jetpacs-node->canonical-json shown-spec)))
        (should (string-search "All Screen Time (Daily Total)" json))
        (should (string-search "YouTube (com.google.android.youtube)" json))))))

(ert-deftest jetpacs-screentime-log-to-org-and-midnight-rollover ()
  "Midnight rollover writes fresh `YYYYMMDD.org' daily logs and per-year rollups."
  (jetpacs-screentime-reset)
  (let* ((dir (file-name-as-directory
               (file-truename (make-temp-file "screentime-log" t))))
         (org-directory dir)
         (ebp-org-roots (list dir))
         (jetpacs-screentime-week-start-day 1)
         (jetpacs-screentime--state
          (list :day "2026-11-18"
                :mode 'usage-stats
                :total-ms 3600000
                :total-launches 7
                :apps (list (list :package "org.gnu.emacs"
                                  :label "Emacs"
                                  :foreground-ms 2400000
                                  :launches 4)
                            (list :package "com.calebc42.jetpacs.companion"
                                  :label "Jetpacs"
                                  :foreground-ms 1200000
                                  :launches 3)))))
    (unwind-protect
        (progn
          ;; Log day 1 (2026-11-18: 1h 00m, 7 opens).
          (jetpacs-screentime-log-to-org "2026-11-18")
          ;; Simulate day 2 (2026-11-19: 2h 00m, 11 opens) rolling over at midnight to 2026-11-20.
          (setq jetpacs-screentime--state
                (list :day "2026-11-19"
                      :mode 'usage-stats
                      :total-ms 7200000
                      :total-launches 11
                      :apps (list (list :package "org.gnu.emacs"
                                        :label "Emacs"
                                        :foreground-ms 4800000
                                        :launches 6)
                                  (list :package "com.calebc42.jetpacs.companion"
                                        :label "Jetpacs"
                                        :foreground-ms 2400000
                                        :launches 5))))
          (jetpacs-screentime--update-fallback-clock
           "2026-11-20" 2000000 "unlocked")
          (let ((day1-file (expand-file-name "logs/2026/20261118.org" dir))
                (day2-file (expand-file-name "logs/2026/20261119.org" dir))
                (day3-file (expand-file-name "logs/2026/20261120.org" dir))
                (weekly-file (expand-file-name "logs/2026/weekly.org" dir))
                (monthly-file (expand-file-name "logs/2026/monthly.org" dir))
                (quarterly-file (expand-file-name "logs/2026/quarterly.org" dir))
                (yearly-file (expand-file-name "logs/2026/yearly.org" dir)))
            (dolist (f (list day1-file day2-file day3-file
                             weekly-file monthly-file quarterly-file yearly-file))
              (should (file-exists-p f)))
            ;; Verify 20261119.org daily review:
            (with-temp-buffer
              (insert-file-contents day2-file)
              (let ((text (buffer-string)))
                (should (string-search "* 2026-11-19 Daily Review — 2h 00m" text))
                (should (string-search ":REVIEW_SCOPE: daily" text))
                (should (string-search ":REVIEW_WEEK_START: 2026-11-16" text))
                (should (string-search "| Emacs | org.gnu.emacs | 1h 20m | 6 |" text))))
            ;; Verify fresh 20261120.org created automatically at midnight rollover:
            (with-temp-buffer
              (insert-file-contents day3-file)
              (should (string-search "* 2026-11-20 Daily Review — 0m"
                                     (buffer-string))))
            ;; Verify weekly.org Monday-start rollup (3 days: 18th, 19th, fresh 20th = 3h 00m total):
            (with-temp-buffer
              (insert-file-contents weekly-file)
              (let ((text (buffer-string)))
                (should (string-search
                         "* 2026-W47 Weekly Review (2026-11-16..2026-11-22) — Total: 3h 00m"
                         text))
                (should (string-search ":WEEK_START_DAY: Monday" text))
                (should (string-search ":SCREENTIME_LAUNCHES: 18" text))
                (should (string-search ":SCREENTIME_PEAK_DAY: 2026-11-19 (2h 00m)" text))
                (should (string-search "| Emacs | org.gnu.emacs | 2h 00m |" text))))
            ;; Verify quarterly.org and yearly.org:
            (with-temp-buffer
              (insert-file-contents quarterly-file)
              (should (string-search
                       "* 2026-Q4 Quarterly Review — Total: 3h 00m"
                       (buffer-string))))
            (with-temp-buffer
              (insert-file-contents yearly-file)
              (should (string-search
                       "* 2026 Yearly Review — Total: 3h 00m"
                       (buffer-string)))))
          ;; Verify scope switching updates both the rollup view and the Open button target:
          (dolist (pair '(("weekly" . "Open weekly.org")
                          ("monthly" . "Open monthly.org")
                          ("quarterly" . "Open quarterly.org")
                          ("yearly" . "Open yearly.org")))
            (should (eq 'accepted
                        (jetpacs-screentime--on-set-scope
                         (list :scope (car pair)) nil)))
            (let ((card-json (jetpacs-node->canonical-json
                              (jetpacs-screentime-card))))
              (should (string-search "Daily average:" card-json))
              (should (string-search "Rollup)" card-json))
              (should (string-search (cdr pair) card-json)))))
      (dolist (buf (buffer-list))
        (when-let* ((bfn (buffer-file-name buf))
                    ((string-prefix-p dir (file-truename bfn))))
          (with-current-buffer buf (set-buffer-modified-p nil))
          (kill-buffer buf)))
      (delete-directory dir t)
      (ebp-org-reset))))

(ert-deftest jetpacs-screentime-preserves-user-notes-and-configures-week-start ()
  "Upserts preserve user prose and in-app week-start changes regroup `weekly.org'."
  (jetpacs-screentime-reset)
  (let* ((dir (file-name-as-directory
               (file-truename (make-temp-file "screentime-week" t))))
         (org-directory dir)
         (ebp-org-roots (list dir))
         (jetpacs-screentime-week-start-day 1)
         (calendar-week-start-day 1)
         (org-agenda-start-on-weekday 1))
    (unwind-protect
        (cl-letf (((symbol-function 'jetpacs-settings-save-variable) #'ignore)
                  ((symbol-function 'jetpacs-settings-dialog-close) #'ignore)
                  ((symbol-function 'jetpacs-shell-notify) #'ignore))
          ;; Log Sunday 2026-11-15 (30m) and Thursday 2026-11-19 (60m).
          ;; With Monday week start (`1'), Sunday 2026-11-15 belongs to W46
          ;; (2026-11-09..2026-11-15) and Thursday 2026-11-19 belongs to W47
          ;; (2026-11-16..2026-11-22).
          (setq jetpacs-screentime--state
                (list :day "2026-11-15" :mode 'fallback :total-ms 1800000))
          (jetpacs-screentime-log-to-org "2026-11-15")
          (setq jetpacs-screentime--state
                (list :day "2026-11-19" :mode 'fallback :total-ms 3600000))
          (let ((daily-path (jetpacs-screentime-log-to-org "2026-11-19"))
                (weekly-path (jetpacs-screentime-scope-path "weekly" "2026-11-19")))
            ;; Add user notes to 20261119.org and re-log with updated duration (90m):
            (with-current-buffer (find-file-noselect daily-path t)
              (goto-char (point-max))
              (insert "* Morning Journal\nDeep work on Elisp.\n")
              (let ((inhibit-message t)) (save-buffer)))
            (setq jetpacs-screentime--state
                  (list :day "2026-11-19" :mode 'fallback :total-ms 5400000))
            (jetpacs-screentime-log-to-org "2026-11-19")
            (with-temp-buffer
              (insert-file-contents daily-path)
              (let ((txt (buffer-string)))
                (should (string-search "* 2026-11-19 Daily Review — 1h 30m" txt))
                (should (string-search "* Morning Journal\nDeep work on Elisp." txt))))
            ;; With Monday week start, weekly.org has TWO separate weeks (W46 and W47):
            (with-temp-buffer
              (insert-file-contents weekly-path)
              (let ((txt (buffer-string)))
                (should (string-search "(2026-11-09..2026-11-15) — Total: 30m" txt))
                (should (string-search "(2026-11-16..2026-11-22) — Total: 1h 30m" txt))))
            ;; Reconfigure week start to Sunday (`0') in-app:
            ;; Now Sunday 2026-11-15 and Thursday 2026-11-19 share ONE week
            ;; (2026-11-15..2026-11-21) totaling 2h 00m!
            (should (eq 'accepted
                        (jetpacs-screentime--on-save-week-start '(:day 0) nil)))
            (should (= jetpacs-screentime-week-start-day 0))
            (should (= calendar-week-start-day 0))
            (should (= org-agenda-start-on-weekday 0))
            (with-temp-buffer
              (insert-file-contents weekly-path)
              (let ((txt (buffer-string)))
                (should (string-search "(2026-11-15..2026-11-21) — Total: 2h 00m" txt))
                (should (string-search ":WEEK_START_DAY: Sunday" txt))
                (should-not (string-search "(2026-11-09..2026-11-15)" txt))))
            ;; Switch back to Monday (`1') in-app:
            (should (eq 'accepted
                        (jetpacs-screentime--on-save-week-start '(:day 1) nil)))
            (should (= jetpacs-screentime-week-start-day 1))
            (should (= calendar-week-start-day 1))
            (should (= org-agenda-start-on-weekday 1))))
      (dolist (buf (buffer-list))
        (when-let* ((bfn (buffer-file-name buf))
                    ((string-prefix-p dir (file-truename bfn))))
          (with-current-buffer buf (set-buffer-modified-p nil))
          (kill-buffer buf)))
      (delete-directory dir t)
      (ebp-org-reset))))

(ert-deftest jetpacs-screentime-create-and-sync-per-app-habit-goals ()
  "Habit goals created from installed apps auto-complete against minutes and opens."
  (jetpacs-screentime-reset)
  (let* ((dir (file-name-as-directory
               (file-truename (make-temp-file "screentime-habits" t))))
         (file (expand-file-name "habits.org" dir))
         (org-directory dir)
         (ebp-org-roots (list dir))
         (org-agenda-files (list file))
         (jetpacs-screentime--state
          (list :day "2026-11-19"
                :mode 'usage-stats
                :total-ms (* 90 60000)
                :total-launches 18
                :installed-apps
                (list (list :package "com.google.android.youtube"
                            :label "YouTube")
                      (list :package "com.reddit.frontpage"
                            :label "Reddit")
                      (list :package "org.gnu.emacs"
                            :label "Emacs"))
                :apps
                (list (list :package "com.google.android.youtube"
                            :label "YouTube"
                            :foreground-ms (* 20 60000)
                            :launches 3)
                      (list :package "com.reddit.frontpage"
                            :label "Reddit"
                            :foreground-ms (* 10 60000)
                            :launches 9)
                      (list :package "org.gnu.emacs"
                            :label "Emacs"
                            :foreground-ms (* 60 60000)
                            :launches 6)))))
    (with-temp-file file (insert "#+TITLE: Habits\n"))
    (unwind-protect
        (progn
          ;; 1. YouTube <= 30m and <= 5 opens (used 20m, 3 opens -> DONE)
          (jetpacs-screentime-create-habit-entry
           30 "com.google.android.youtube" "YouTube" nil 5)
          ;; 2. Reddit <= 5 opens only (used 9 opens -> NOT done)
          (jetpacs-screentime-create-habit-entry
           0 "com.reddit.frontpage" "Reddit" nil 5)
          ;; 3. Emacs <= 45m (used 60m -> NOT done)
          (jetpacs-screentime-create-habit-entry
           45 "org.gnu.emacs" "Emacs")
          (let ((items (jetpacs-org-habits--collect)))
            (should (= (length items) 3))
            (let ((yt (cl-find "Keep YouTube under 30m (<= 5 opens)" items
                               :key (lambda (i) (plist-get i :title))
                               :test #'equal))
                  (rd (cl-find "Keep Reddit to <= 5 opens" items
                               :key (lambda (i) (plist-get i :title))
                               :test #'equal))
                  (em (cl-find "Keep Emacs under 45m" items
                               :key (lambda (i) (plist-get i :title))
                               :test #'equal)))
              (should yt)
              (should rd)
              (should em)
              (should (plist-get yt :done-today))
              (should-not (plist-get rd :done-today))
              (should-not (plist-get em :done-today)))))
      (when-let* ((buf (find-buffer-visiting file)))
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf))
      (delete-directory dir t)
      (ebp-org-reset))))

(provide 'jetpacs-screentime-test)
;;; jetpacs-screentime-test.el ends here
