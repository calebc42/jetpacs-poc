;;; jetpacs-screentime.el --- Dual-mode screen time, thresholds, and Org reviews -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; Dual-mode screen-time monitoring, interactive threshold editors, installed
;; app enumeration (`apps.list') for habit-goal creation, automatic midnight
;; Daily Review recording, and hierarchical Weekly / Monthly / Quarterly /
;; Yearly review rollups:
;;
;; 1. UsageStatsManager mode (`usage.stats' capability, SPEC 20.3): queries
;;    Android's OS-tracked daily total and foreground apps for today's local
;;    day window when `usage_stats' permission is granted and
;;    `jetpacs-screentime-prefer-fallback' is nil.
;; 2. Permissionless fallback mode (`state.get' capability on `"screen"'):
;;    tracks active unlocked sessions and cumulative daily screen-on duration
;;    in memory without requiring Android Usage Access or inspecting apps.
;; 3. Interactive threshold dialogs: tapping the "Daily alert" or "Session
;;    break" chip opens a dialog with quick presets and a custom minutes input.
;; 4. Installed-app enumeration (`apps.list', SPEC 20.3) & Habit Goal creator:
;;    enumerates downloaded launchable apps on the device and lets the user
;;    create `:STYLE: habit' headings scoped to either total daily screen time
;;    or a specific installed app (`:SCREENTIME_PACKAGE:').
;; 5. Per-year Org logs & automatic midnight recording: every day creates and
;;    updates a fresh `~/org/logs/<YYYY>/<YYYYMMDD>.org' daily log and rolls
;;    all recorded daily items up into `~/org/logs/<YYYY>/weekly.org',
;;    `monthly.org', `quarterly.org', and `yearly.org' with total duration,
;;    daily average, active day count, peak day, and aggregated per-app tables,
;;    preserving any user prose or headings in those files.  Weeks start on
;;    Monday (`1') by default and are configurable in-app.
;;
;; All UI builders (`jetpacs-screentime-card') are pure deterministic readers
;; of `jetpacs-screentime--state' and the user options below.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'calendar)
(require 'org)
(require 'org-agenda)
(require 'org-habit)
(require 'ebp)
(require 'ebp-org)
(require 'jetpacs-widgets)
(require 'jetpacs-surfaces)
(require 'jetpacs-buffer)
(require 'jetpacs-shell)
(require 'jetpacs-device)
(require 'jetpacs-notifications)
(require 'jetpacs-settings)
(require 'jetpacs-files)

(defconst jetpacs-screentime-action-owner "jetpacs.org"
  "Owner of the shared screen-time actions and Habits integration.")

(defconst jetpacs-screentime-reminder-owner "jetpacs.screentime"
  "Dedicated EBP reminder owner for screen-time threshold alarms.")

(defcustom jetpacs-screentime-daily-limit-minutes 120
  "Daily screen-time reminder threshold in minutes, or 0 to disable.
Used both for the daily threshold reminder and as the default goal for
`:STYLE: habit' headings whose `jetpacs-screentime-habit-property' is
set to \"default\" or \"t\"."
  :type 'natnum :group 'jetpacs-org)

(defcustom jetpacs-screentime-session-limit-minutes 30
  "Continuous unlocked session threshold in minutes, or 0 to disable.
While the device screen remains unlocked, a reminder is armed for this
duration from the session start and cancelled when the screen turns off."
  :type 'natnum :group 'jetpacs-org)

(defcustom jetpacs-screentime-prefer-fallback nil
  "When non-nil, use the permissionless screen-on tracker even if Android
Usage Access (`usage.stats') is granted on the device."
  :type 'boolean :group 'jetpacs-org)

(defcustom jetpacs-screentime-logs-subdir "logs"
  "Subdirectory inside `org-directory' holding per-year Org logs.
Logs for year YYYY live under `<org-directory>/<subdir>/<YYYY>/' as
fresh daily `YYYYMMDD.org' files alongside `weekly.org', `monthly.org',
`quarterly.org', and `yearly.org'."
  :type 'string :group 'jetpacs-org)

(defcustom jetpacs-screentime-week-start-day 1
  "First day of the week for weekly logs and reviews (0=Sun, 1=Mon .. 6=Sat).
Defaults to 1 (Monday) and stays synchronized with `calendar-week-start-day'
and `org-agenda-start-on-weekday'."
  :type '(choice (const :tag "Monday" 1)
                 (const :tag "Tuesday" 2)
                 (const :tag "Wednesday" 3)
                 (const :tag "Thursday" 4)
                 (const :tag "Friday" 5)
                 (const :tag "Saturday" 6)
                 (const :tag "Sunday" 0))
  :group 'jetpacs-org)

(defcustom jetpacs-screentime-log-file "screentime.org"
  "Legacy monolithic Org review file name used only for fallback migration.
New daily and period reviews are written under `jetpacs-screentime-logs-subdir'
as `<YYYY>/<YYYYMMDD>.org', `weekly.org', `monthly.org', `quarterly.org',
and `yearly.org'."
  :type 'string :group 'jetpacs-org)

(defcustom jetpacs-screentime-habits-file "habits.org"
  "Default Org file in `org-directory' where new screen-time habits are stored.
If an existing agenda file already contains `:STYLE: habit' headings,
that file is used; otherwise this file is created in `org-directory'."
  :type 'string :group 'jetpacs-org)

(defcustom jetpacs-screentime-habit-property "SCREENTIME_MAX_MINUTES"
  "Org property on `:STYLE: habit' headings naming their max daily minutes.
A heading whose property value is a positive integer (or \"default\" to
use `jetpacs-screentime-daily-limit-minutes') is auto-completed when
today's screen time is at or below that budget."
  :type 'string :group 'jetpacs-org)

(defcustom jetpacs-screentime-habit-launches-property "SCREENTIME_MAX_LAUNCHES"
  "Org property on `:STYLE: habit' headings naming their max daily app opens.
A heading whose property value is a positive integer is auto-completed
when today's open count for the target app (or total opens) is at or
below that budget."
  :type 'string :group 'jetpacs-org)

(defcustom jetpacs-screentime-habit-package-property "SCREENTIME_PACKAGE"
  "Optional Org property on a `:STYLE: habit' heading naming an app package.
When present, the habit's budget is evaluated against that app's
foreground usage rather than total device screen time."
  :type 'string :group 'jetpacs-org)

(defcustom jetpacs-screentime-habit-label-property "SCREENTIME_APP_LABEL"
  "Optional Org property storing the human-readable app label for a habit."
  :type 'string :group 'jetpacs-org)

(defconst jetpacs-screentime--daily-presets '(0 30 60 90 120 180 240)
  "Preset choices in minutes shown in the Daily Alert editor dialog.")

(defconst jetpacs-screentime--session-presets '(0 10 15 20 30 45 60 90)
  "Preset choices in minutes shown in the Session Break editor dialog.")

(defconst jetpacs-screentime--review-scopes
  '(("daily" . "Daily")
    ("weekly" . "Weekly")
    ("monthly" . "Monthly")
    ("quarterly" . "Quarterly")
    ("yearly" . "Yearly"))
  "Ordered review rollup scopes available in the Screen Time card.")

(defconst jetpacs-screentime--weekdays
  '((1 "Monday" "Mon")
    (2 "Tuesday" "Tue")
    (3 "Wednesday" "Wed")
    (4 "Thursday" "Thu")
    (5 "Friday" "Fri")
    (6 "Saturday" "Sat")
    (0 "Sunday" "Sun"))
  "Weekday choices `(DOW FULL SHORT)' ordered starting with Monday.")

(defun jetpacs-screentime-effective-week-start ()
  "Return configured week-start day (`0'=Sun..`6'=Sat; default `1'=Mon)."
  (if (and (integerp jetpacs-screentime-week-start-day)
           (<= 0 jetpacs-screentime-week-start-day 6))
      jetpacs-screentime-week-start-day
    1))

(defun jetpacs-screentime-weekday-name (&optional dow)
  "Return the full English weekday name for DOW (defaulting to week start)."
  (let ((d (if (and (integerp dow) (<= 0 dow 6))
               dow
             (jetpacs-screentime-effective-week-start))))
    (or (nth 1 (assq d jetpacs-screentime--weekdays)) "Monday")))

(defun jetpacs-screentime-weekday-short (&optional dow)
  "Return the 3-letter English weekday label for DOW (defaulting to week start)."
  (let ((d (if (and (integerp dow) (<= 0 dow 6))
               dow
             (jetpacs-screentime-effective-week-start))))
    (or (nth 2 (assq d jetpacs-screentime--weekdays)) "Mon")))

(defun jetpacs-screentime--initial-state ()
  "Return the deterministic initial screen-time state plist."
  (list :day nil
        :mode 'fallback
        :permission-granted nil
        :usage-supported nil
        :screen-state "unlocked"
        :total-ms 0
        :total-launches 0
        :fallback-ms 0
        :session-ms 0
        :session-start-ms nil
        :last-sample-ms nil
        :daily-notified-day nil
        :apps nil
        :installed-apps nil
        :review-scope "daily"
        :rollups nil))

(defvar jetpacs-screentime--state (jetpacs-screentime--initial-state)
  "Explicit screen-time state snapshot read by deterministic UI builders.")

(defvar jetpacs-screentime--timer nil
  "Periodic background timer sampling screen state while connected.")

(defvar jetpacs-screentime--midnight-timer nil
  "Timer scheduled for the next local midnight to auto-log and sync habits.")

;;;; Formatting & period helpers (pure)

(defun jetpacs-screentime-format-duration (ms)
  "Format non-negative milliseconds MS as a concise human duration string."
  (let* ((safe-ms (max 0 (or ms 0)))
         (total-minutes (floor safe-ms 60000))
         (hours (floor total-minutes 60))
         (minutes (mod total-minutes 60)))
    (if (> hours 0)
        (format "%dh %02dm" hours minutes)
      (format "%dm" minutes))))

(defun jetpacs-screentime--parse-duration-ms (text)
  "Parse a human duration string TEXT like \"1h 30m\" or \"45m\" into ms."
  (when (stringp text)
    (let ((s (string-trim text)))
      (cond
       ((string-match "\\`\\([0-9]+\\)h[ \t]+\\([0-9]+\\)m\\'" s)
        (* (+ (* (string-to-number (match-string 1 s)) 60)
              (string-to-number (match-string 2 s)))
           60000))
       ((string-match "\\`\\([0-9]+\\)m\\'" s)
        (* (string-to-number (match-string 1 s)) 60000))
       (t 0)))))

(defun jetpacs-screentime--period-keys (day-str &optional week-start)
  "Return period keys plist for ISO DAY-STR using WEEK-START (`0'=Sun..`6'=Sat).
Includes `:day', `:compact-day' (`YYYYMMDD'), `:week' (`YYYY-Www'),
`:week-year' (`YYYY'), `:week-start' (`YYYY-MM-DD'), `:week-end'
\(`YYYY-MM-DD'), `:month', `:quarter', and `:year'."
  (if (not (and (stringp day-str)
                (string-match
                 "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)\\'"
                 day-str)))
      (list :day "1970-01-01"
            :compact-day "19700101"
            :week "1970-W01"
            :week-year "1970"
            :week-start "1969-12-29"
            :week-end "1970-01-04"
            :month "1970-01"
            :quarter "1970-Q1"
            :year "1970")
    (let* ((wstart (if (and (integerp week-start) (<= 0 week-start 6))
                       week-start
                     (jetpacs-screentime-effective-week-start)))
           (year (string-to-number (match-string 1 day-str)))
           (month (string-to-number (match-string 2 day-str)))
           (day (string-to-number (match-string 3 day-str)))
           (quarter (1+ (/ (1- month) 3)))
           (time (encode-time 0 0 12 day month year))
           (dow (string-to-number (format-time-string "%w" time)))
           (offset (mod (- dow wstart) 7))
           (start-day (- day offset))
           (start-time (encode-time 0 0 12 start-day month year))
           (end-time (encode-time 0 0 12 (+ start-day 6) month year))
           ;; The 4th day (`start + 3') owns at least 4 of the 7 days in the
           ;; week; for Monday (`wstart = 1') this is Thursday, matching ISO-8601
           ;; `%G-W%V' identically while generalizing to any `0..6' week start.
           (mid-time (encode-time 0 0 12 (+ start-day 3) month year))
           (week-year (string-to-number (format-time-string "%Y" mid-time)))
           (mid-doy (string-to-number (format-time-string "%j" mid-time)))
           (week-num (1+ (/ (1- mid-doy) 7))))
      (list :day day-str
            :compact-day (format "%04d%02d%02d" year month day)
            :week (format "%04d-W%02d" week-year week-num)
            :week-year (format "%04d" week-year)
            :week-start (format-time-string "%Y-%m-%d" start-time)
            :week-end (format-time-string "%Y-%m-%d" end-time)
            :month (format "%04d-%02d" year month)
            :quarter (format "%04d-Q%d" year quarter)
            :year (format "%04d" year)))))

(defun jetpacs-screentime--day-window-ms (&optional now)
  "Return (DAY-STRING START-MS END-MS) for the local civil day at NOW."
  (let* ((now-time (or now (current-time)))
         (decoded (decode-time now-time))
         (day-str (format-time-string "%Y-%m-%d" now-time))
         (midnight (encode-time 0 0 0
                                (nth 3 decoded)
                                (nth 4 decoded)
                                (nth 5 decoded)
                                (nth 8 decoded)))
         (start-ms (max 0 (truncate (* 1000 (float-time midnight)))))
         (end-ms (max (1+ start-ms)
                      (truncate (* 1000 (float-time now-time))))))
    (list day-str start-ms end-ms)))

(defun jetpacs-screentime--seconds-until-midnight (&optional now)
  "Return the number of seconds from NOW until 5 seconds after next midnight."
  (let* ((now-time (or now (current-time)))
         (decoded (decode-time now-time))
         (next-midnight (encode-time 5 0 0
                                     (1+ (nth 3 decoded))
                                     (nth 4 decoded)
                                     (nth 5 decoded)
                                     (nth 8 decoded))))
    (max 10 (ceiling (- (float-time next-midnight) (float-time now-time))))))

;;;; Installed apps enumeration (`apps.list')

(defun jetpacs-screentime--sort-installed-apps (apps)
  "Return APPS sorted by case-folded human label, then package name."
  (sort (copy-sequence apps)
        (lambda (a b)
          (let ((la (downcase (or (plist-get a :label) "")))
                (lb (downcase (or (plist-get b :label) ""))))
            (if (equal la lb)
                (string-lessp (or (plist-get a :package) "")
                              (or (plist-get b :package) ""))
              (string-lessp la lb))))))

(defun jetpacs-screentime-fetch-installed-apps (&optional callback)
  "Enumerate downloaded launchable apps from the Companion via `apps.list'.
Stores the sorted `(:package PKG :label LABEL)' list in
`jetpacs-screentime--state' under `:installed-apps' and calls CALLBACK
with that list when finished."
  (let ((client (jetpacs-client)))
    (if (not (and client
                  (jetpacs-granted-p "capabilities" client)
                  (member "apps.list" (ebp-client-device-caps client))))
        (progn
          (when callback
            (funcall callback
                     (plist-get jetpacs-screentime--state :installed-apps)))
          nil)
      (let ((accum nil)
            (pages 0))
        (cl-labels
            ((fetch-page (cursor)
               (setq pages (1+ pages))
               (ebp-client-capability-invoke
                client "apps.list"
                :args (if cursor
                          (list :cursor cursor :limit 100)
                        '(:limit 100))
                :callback
                (lambda (result error)
                  (if (or error (not (consp result)))
                      (let ((sorted (jetpacs-screentime--sort-installed-apps
                                     accum)))
                        (when sorted
                          (setq jetpacs-screentime--state
                                (plist-put (copy-sequence
                                            jetpacs-screentime--state)
                                           :installed-apps sorted)))
                        (when callback
                          (funcall callback
                                   (plist-get jetpacs-screentime--state
                                              :installed-apps))))
                    (seq-doseq (row (or (plist-get result :apps) []))
                      (when (consp row)
                        (let ((pkg (plist-get row :package))
                              (label (plist-get row :label)))
                          (when (and (stringp pkg) (not (string-empty-p pkg)))
                            (push (list :package pkg
                                        :label (if (and (stringp label)
                                                        (not (string-empty-p
                                                              label)))
                                                   label
                                                 pkg))
                                  accum)))))
                    (let ((next (plist-get result :next_cursor)))
                      (if (and (stringp next)
                               (not (string-empty-p next))
                               (< pages 5))
                          (fetch-page next)
                        (let ((sorted (jetpacs-screentime--sort-installed-apps
                                       accum)))
                          (setq jetpacs-screentime--state
                                (plist-put (copy-sequence
                                            jetpacs-screentime--state)
                                           :installed-apps sorted))
                          (when callback
                            (funcall callback sorted))))))))))
          (fetch-page nil))))))

;;;; Per-Year Org Logs (`~/org/logs/<YYYY>/{YYYYMMDD,weekly,monthly,quarterly,yearly}.org')

(defun jetpacs-screentime-org-root ()
  "Return the resolved `org-directory' root directory."
  (let* ((base (or (and (boundp 'org-directory)
                        (stringp org-directory)
                        (not (string-empty-p org-directory))
                        org-directory)
                   (car (ebp-org-agenda-files))
                   temporary-file-directory))
         (dir (if (file-directory-p base)
                  base
                (file-name-directory base))))
    (file-name-as-directory (expand-file-name dir))))

(defun jetpacs-screentime-logs-dir (&optional year)
  "Return the logs directory inside `org-directory', optionally for YEAR."
  (let* ((subdir (if (and (stringp jetpacs-screentime-logs-subdir)
                          (not (string-empty-p
                                (string-trim jetpacs-screentime-logs-subdir))))
                     (string-trim jetpacs-screentime-logs-subdir)
                   "logs"))
         (logs-root (file-name-as-directory
                     (expand-file-name subdir (jetpacs-screentime-org-root)))))
    (if year
        (file-name-as-directory
         (expand-file-name (format "%s" year) logs-root))
      logs-root)))

(defun jetpacs-screentime-daily-path (&optional day-str)
  "Return the fresh daily log path `~/org/logs/<YYYY>/<YYYYMMDD>.org' for DAY-STR."
  (let* ((day (or day-str
                  (plist-get jetpacs-screentime--state :day)
                  (format-time-string "%Y-%m-%d")))
         (keys (jetpacs-screentime--period-keys day))
         (year (plist-get keys :year))
         (compact (plist-get keys :compact-day)))
    (expand-file-name (format "%s.org" compact)
                      (jetpacs-screentime-logs-dir year))))

(defun jetpacs-screentime-scope-path (&optional scope day-str)
  "Return the Org log path for review SCOPE and DAY-STR under `~/org/logs/<YYYY>/'."
  (let* ((sc (or scope
                 (plist-get jetpacs-screentime--state :review-scope)
                 "daily"))
         (day (or day-str
                  (plist-get jetpacs-screentime--state :day)
                  (format-time-string "%Y-%m-%d")))
         (keys (jetpacs-screentime--period-keys day))
         (year (plist-get keys :year))
         (week-year (plist-get keys :week-year)))
    (pcase sc
      ("weekly"
       (expand-file-name "weekly.org"
                         (jetpacs-screentime-logs-dir week-year)))
      ("monthly"
       (expand-file-name "monthly.org"
                         (jetpacs-screentime-logs-dir year)))
      ("quarterly"
       (expand-file-name "quarterly.org"
                         (jetpacs-screentime-logs-dir year)))
      ("yearly"
       (expand-file-name "yearly.org"
                         (jetpacs-screentime-logs-dir year)))
      (_
       (expand-file-name (format "%s.org" (plist-get keys :compact-day))
                         (jetpacs-screentime-logs-dir year))))))

(defun jetpacs-screentime-log-path (&optional scope day-str)
  "Return the target Org log path for SCOPE (default active scope) and DAY-STR."
  (jetpacs-screentime-scope-path scope day-str))

(defun jetpacs-screentime--legacy-log-path ()
  "Return the legacy monolithic `screentime.org' path for fallback reads."
  (expand-file-name (or jetpacs-screentime-log-file "screentime.org")
                    (jetpacs-screentime-org-root)))

(defun jetpacs-screentime--aggregate-app-records (daily-records)
  "Aggregate per-app usage across DAILY-RECORDS, sorted by descending total ms."
  (let ((by-pkg (make-hash-table :test #'equal))
        (days (max 1 (length daily-records)))
        rows)
    (dolist (rec daily-records)
      (dolist (app (plist-get rec :apps))
        (let* ((pkg (plist-get app :package))
               (label (or (plist-get app :label) pkg))
               (ms (or (plist-get app :foreground-ms) 0))
               (launches (or (plist-get app :launches) 0)))
          (when (and (stringp pkg) (> ms 0))
            (let ((cell (gethash pkg by-pkg)))
              (if cell
                  (progn
                    (plist-put cell :foreground-ms
                               (+ (plist-get cell :foreground-ms) ms))
                    (plist-put cell :launches
                               (+ (or (plist-get cell :launches) 0) launches)))
                (puthash pkg (list :package pkg
                                   :label label
                                   :foreground-ms ms
                                   :launches launches)
                         by-pkg)))))))
    (maphash (lambda (_pkg val)
               (plist-put val :avg-ms (/ (plist-get val :foreground-ms) days))
               (push val rows))
             by-pkg)
    (sort rows
          (lambda (a b)
            (let ((ma (plist-get a :foreground-ms))
                  (mb (plist-get b :foreground-ms)))
              (if (= ma mb)
                  (string-lessp (plist-get a :package)
                                (plist-get b :package))
                (> ma mb)))))))

(defun jetpacs-screentime--summarize-records
    (scope period daily-records &optional range-start range-end)
  "Summarize DAILY-RECORDS into a review rollup plist for SCOPE and PERIOD.
Optional RANGE-START and RANGE-END record the inclusive window (e.g. a week)."
  (let* ((days (length daily-records))
         (total-ms (cl-loop for r in daily-records
                            sum (or (plist-get r :total-ms) 0)))
         (total-launches (cl-loop for r in daily-records
                                  sum (or (plist-get r :total-launches)
                                          (cl-loop for a in (plist-get r :apps)
                                                   sum (or (plist-get a :launches) 0)))))
         (avg-ms (if (> days 0) (/ total-ms days) 0))
         (peak-rec (car (sort (copy-sequence daily-records)
                              (lambda (a b)
                                (> (or (plist-get a :total-ms) 0)
                                   (or (plist-get b :total-ms) 0))))))
         (min-rec (car (sort (copy-sequence daily-records)
                             (lambda (a b)
                               (< (or (plist-get a :total-ms) 0)
                                  (or (plist-get b :total-ms) 0))))))
         (apps (jetpacs-screentime--aggregate-app-records daily-records)))
    (list :scope scope
          :period period
          :range-start range-start
          :range-end range-end
          :days days
          :total-ms total-ms
          :total-launches total-launches
          :avg-ms avg-ms
          :peak-day (and peak-rec (plist-get peak-rec :day))
          :peak-ms (and peak-rec (plist-get peak-rec :total-ms))
          :min-day (and min-rec (plist-get min-rec :day))
          :min-ms (and min-rec (plist-get min-rec :total-ms))
          :apps apps)))

(defun jetpacs-screentime--parse-subtree-app-table (beg end)
  "Parse the daily Org app usage table between BEG and END."
  (let (apps)
    (save-excursion
      (goto-char beg)
      (while (re-search-forward
              "^[ \t]*|[ \t]*\\([^|\n]+?\\)[ \t]*|[ \t]*\\([^|\n]+?\\)[ \t]*|[ \t]*\\([0-9]+h[ \t]+[0-9]+m\\|[0-9]+m\\)[ \t]*|\\(?:[ \t]*\\([0-9]+\\)[ \t]*|\\)?"
              end t)
        (let ((label (string-trim (match-string 1)))
              (pkg (string-trim (match-string 2)))
              (dur (string-trim (match-string 3)))
              (opens-raw (match-string 4)))
          (unless (or (equal pkg "Package") (string-prefix-p "-" pkg))
            (let ((ms (jetpacs-screentime--parse-duration-ms dur))
                  (launches (if (and (stringp opens-raw)
                                     (not (string-empty-p opens-raw)))
                                (string-to-number opens-raw)
                              0)))
              (when (> ms 0)
                (push (list :package pkg
                            :label label
                            :foreground-ms ms
                            :launches launches)
                      apps)))))))
    (nreverse apps)))

(defvar jetpacs-screentime--records-cache nil
  "Per-file mtime cache mapping FILE -> `(:mtime MTIME :records RECORDS)'.")

(defun jetpacs-screentime--scan-file-daily-records (file)
  "Read persisted Daily Review records from FILE with per-file mtime caching."
  (let* ((attrs (and (stringp file) (file-attributes file)))
         (mtime (and attrs (file-attribute-modification-time attrs))))
    (when attrs
      (unless (hash-table-p jetpacs-screentime--records-cache)
        (setq jetpacs-screentime--records-cache
              (make-hash-table :test #'equal)))
      (let ((cached (gethash file jetpacs-screentime--records-cache)))
        (if (and cached (equal (plist-get cached :mtime) mtime))
            (plist-get cached :records)
          (let ((by-day (make-hash-table :test #'equal))
                records)
            (with-temp-buffer
              (insert-file-contents file)
              (goto-char (point-min))
              (while (re-search-forward
                      "^\\*+[ \t]+\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)[ \t]+\\(?:Daily Review[ \t]+\\)?—"
                      nil t)
                (let* ((day (match-string 1))
                       (sec-beg (line-beginning-position))
                       (sec-end (save-excursion
                                  (if (re-search-forward "^\\*+[ \t]+" nil t)
                                      (line-beginning-position)
                                    (point-max))))
                       (sec-text (buffer-substring-no-properties sec-beg sec-end))
                       (ms-prop (and (string-match
                                      "^[ \t]*:SCREENTIME_MS:[ \t]+\\([0-9]+\\)"
                                      sec-text)
                                     (match-string 1 sec-text)))
                       (min-prop (and (string-match
                                       "^[ \t]*:SCREENTIME_MINUTES:[ \t]+\\([0-9]+\\)"
                                       sec-text)
                                      (match-string 1 sec-text)))
                       (total-ms (cond
                                  (ms-prop (string-to-number ms-prop))
                                  (min-prop (* (string-to-number min-prop) 60000))
                                  (t 0)))
                       (mode-prop (and (string-match
                                        "^[ \t]*:SCREENTIME_MODE:[ \t]+\\([^ \t\n]+\\)"
                                        sec-text)
                                       (match-string 1 sec-text)))
                       (launches-prop
                        (and (string-match
                              "^[ \t]*:SCREENTIME_LAUNCHES:[ \t]+\\([0-9]+\\)"
                              sec-text)
                             (match-string 1 sec-text)))
                       (apps (jetpacs-screentime--parse-subtree-app-table
                              sec-beg sec-end))
                       (total-launches
                        (if launches-prop
                            (string-to-number launches-prop)
                          (cl-loop for a in apps
                                   sum (or (plist-get a :launches) 0)))))
                  (puthash day
                           (list :day day
                                 :total-ms total-ms
                                 :total-launches total-launches
                                 :mode (if (equal mode-prop "usage-stats")
                                           'usage-stats
                                         'fallback)
                                 :apps apps)
                           by-day))))
            (maphash (lambda (_k v) (push v records)) by-day)
            (setq records
                  (sort records
                        (lambda (a b)
                          (string-lessp (plist-get a :day)
                                        (plist-get b :day)))))
            (puthash file (list :mtime mtime :records records)
                     jetpacs-screentime--records-cache)
            records))))))

(defun jetpacs-screentime--daily-log-files ()
  "Return sorted `~/org/logs/<YYYY>/<YYYYMMDD>.org' daily files across years."
  (let ((logs-root (jetpacs-screentime-logs-dir))
        files)
    (when (file-directory-p logs-root)
      (dolist (year-dir (directory-files logs-root t "\\`[0-9]\\{4\\}\\'"))
        (when (file-directory-p year-dir)
          (dolist (file (directory-files
                         year-dir t "\\`[0-9]\\{8\\}\\.org\\'"))
            (when (file-regular-p file)
              (push file files))))))
    (sort files #'string-lessp)))

(defun jetpacs-screentime--read-daily-records (&optional path)
  "Read persisted Daily Review records from `~/org/logs/<YYYY>/<YYYYMMDD>.org'.
When PATH names a specific file, scans that file only.  Otherwise merges
any legacy `screentime.org' entries beneath the authoritative per-day
`YYYYMMDD.org' files using a per-file mtime cache."
  (if (and (stringp path) (file-regular-p path))
      (jetpacs-screentime--scan-file-daily-records path)
    (let ((by-day (make-hash-table :test #'equal))
          (legacy (jetpacs-screentime--legacy-log-path))
          records)
      (when (and (stringp legacy) (file-regular-p legacy))
        (dolist (rec (jetpacs-screentime--scan-file-daily-records legacy))
          (puthash (plist-get rec :day) rec by-day)))
      (dolist (file (jetpacs-screentime--daily-log-files))
        (dolist (rec (jetpacs-screentime--scan-file-daily-records file))
          (puthash (plist-get rec :day) rec by-day)))
      (maphash (lambda (_k v) (push v records)) by-day)
      (sort records
            (lambda (a b)
              (string-lessp (plist-get a :day) (plist-get b :day)))))))

(defun jetpacs-screentime--merge-daily-record (records new-record)
  "Merge or replace NEW-RECORD by `:day' in RECORDS, sorted ascending."
  (let* ((day (plist-get new-record :day))
         (filtered (cl-remove-if
                    (lambda (r) (equal (plist-get r :day) day))
                    records)))
    (sort (cons new-record filtered)
          (lambda (a b)
            (string-lessp (plist-get a :day) (plist-get b :day))))))

(defun jetpacs-screentime--recompute-rollups (&optional records)
  "Update `:rollups' in `jetpacs-screentime--state' for the current day.
Combines saved RECORDS across `~/org/logs/<YYYY>/<YYYYMMDD>.org' with today's
live state so Weekly, Monthly, Quarterly, and Yearly reviews are current."
  (let* ((day (or (plist-get jetpacs-screentime--state :day)
                  (format-time-string "%Y-%m-%d")))
         (keys (jetpacs-screentime--period-keys day))
         (live-rec
          (list :day day
                :total-ms (or (plist-get jetpacs-screentime--state :total-ms) 0)
                :total-launches (or (plist-get jetpacs-screentime--state
                                               :total-launches)
                                    0)
                :mode (or (plist-get jetpacs-screentime--state :mode) 'fallback)
                :apps (plist-get jetpacs-screentime--state :apps)))
         (all-records
          (jetpacs-screentime--merge-daily-record
           (or records (ignore-errors (jetpacs-screentime--read-daily-records)))
           live-rec))
         (week-key (plist-get keys :week))
         (week-start (plist-get keys :week-start))
         (week-end (plist-get keys :week-end))
         (month-key (plist-get keys :month))
         (quarter-key (plist-get keys :quarter))
         (year-key (plist-get keys :year))
         (filter-by
          (lambda (slot target)
            (cl-remove-if-not
             (lambda (r)
               (equal (plist-get (jetpacs-screentime--period-keys
                                  (plist-get r :day))
                                 slot)
                      target))
             all-records)))
         (rollups
          (list :weekly (jetpacs-screentime--summarize-records
                         "weekly" week-key (funcall filter-by :week week-key)
                         week-start week-end)
                :monthly (jetpacs-screentime--summarize-records
                          "monthly" month-key
                          (funcall filter-by :month month-key))
                :quarterly (jetpacs-screentime--summarize-records
                            "quarterly" quarter-key
                            (funcall filter-by :quarter quarter-key))
                :yearly (jetpacs-screentime--summarize-records
                         "yearly" year-key
                         (funcall filter-by :year year-key)))))
    (setq jetpacs-screentime--state
          (plist-put (copy-sequence jetpacs-screentime--state)
                     :rollups rollups))
    rollups))

(defun jetpacs-screentime--format-rollup-heading (stars title summary)
  "Render an Org rollup heading string at STARS level with TITLE and SUMMARY."
  (let* ((scope (plist-get summary :scope))
         (range-start (plist-get summary :range-start))
         (range-end (plist-get summary :range-end))
         (total-ms (or (plist-get summary :total-ms) 0))
         (total-launches (or (plist-get summary :total-launches) 0))
         (avg-ms (or (plist-get summary :avg-ms) 0))
         (days (or (plist-get summary :days) 0))
         (peak-day (plist-get summary :peak-day))
         (peak-ms (or (plist-get summary :peak-ms) 0))
         (min-day (plist-get summary :min-day))
         (min-ms (or (plist-get summary :min-ms) 0))
         (apps (seq-take
                (cl-remove-if
                 (lambda (a) (< (or (plist-get a :foreground-ms) 0) 60000))
                 (plist-get summary :apps))
                15)))
    (with-temp-buffer
      (insert (format "%s %s — Total: %s (Avg: %s/day · %d day%s)\n"
                      stars title
                      (jetpacs-screentime-format-duration total-ms)
                      (jetpacs-screentime-format-duration avg-ms)
                      days (if (= days 1) "" "s"))
              ":PROPERTIES:\n"
              (format ":REVIEW_SCOPE: %s\n" scope)
              (format ":REVIEW_PERIOD: %s\n" (plist-get summary :period))
              (if (and range-start range-end)
                  (concat (format ":REVIEW_START: %s\n" range-start)
                          (format ":REVIEW_END: %s\n" range-end))
                "")
              (if (equal scope "weekly")
                  (format ":WEEK_START_DAY: %s\n"
                          (jetpacs-screentime-weekday-name))
                "")
              (format ":SCREENTIME_MINUTES: %d\n" (floor total-ms 60000))
              (format ":SCREENTIME_MS: %d\n" total-ms)
              (format ":SCREENTIME_LAUNCHES: %d\n" total-launches)
              (format ":SCREENTIME_DAYS: %d\n" days)
              (format ":SCREENTIME_AVG_MINUTES: %d\n" (floor avg-ms 60000))
              (if peak-day
                  (format ":SCREENTIME_PEAK_DAY: %s (%s)\n"
                          peak-day (jetpacs-screentime-format-duration peak-ms))
                "")
              (if min-day
                  (format ":SCREENTIME_MIN_DAY: %s (%s)\n"
                          min-day (jetpacs-screentime-format-duration min-ms))
                "")
              ":END:\n")
      (when apps
        (insert "\n| App | Package | Total Duration | Daily Avg | Opens |\n"
                "|---+---+---+---+---|\n")
        (dolist (app apps)
          (insert (format "| %s | %s | %s | %s | %d |\n"
                          (replace-regexp-in-string
                           "|" "/" (or (plist-get app :label) ""))
                          (replace-regexp-in-string
                           "|" "/" (or (plist-get app :package) ""))
                          (jetpacs-screentime-format-duration
                           (plist-get app :foreground-ms))
                          (jetpacs-screentime-format-duration
                           (plist-get app :avg-ms))
                          (or (plist-get app :launches) 0)))))
      (insert "\n")
      (buffer-string))))

(defun jetpacs-screentime--format-daily-heading (record &optional stars)
  "Render a `*... Daily Review' Org entry string for RECORD at STARS (default \"*\")."
  (let* ((day (plist-get record :day))
         (keys (jetpacs-screentime--period-keys day))
         (total-ms (or (plist-get record :total-ms) 0))
         (total-min (floor total-ms 60000))
         (mode (plist-get record :mode))
         (raw-apps (plist-get record :apps))
         (total-launches (or (plist-get record :total-launches)
                             (cl-loop for a in raw-apps
                                      sum (or (plist-get a :launches) 0))))
         (apps (cl-remove-if
                (lambda (a) (< (or (plist-get a :foreground-ms) 0) 60000))
                raw-apps)))
    (with-temp-buffer
      (insert (format "%s %s Daily Review — %s\n"
                      (or stars "*") day
                      (jetpacs-screentime-format-duration total-ms))
              ":PROPERTIES:\n"
              ":REVIEW_SCOPE: daily\n"
              (format ":REVIEW_DATE: %s\n" day)
              (format ":REVIEW_WEEK: %s\n" (plist-get keys :week))
              (format ":REVIEW_WEEK_START: %s\n" (plist-get keys :week-start))
              (format ":REVIEW_WEEK_END: %s\n" (plist-get keys :week-end))
              (format ":REVIEW_MONTH: %s\n" (plist-get keys :month))
              (format ":REVIEW_QUARTER: %s\n" (plist-get keys :quarter))
              (format ":REVIEW_YEAR: %s\n" (plist-get keys :year))
              (format ":SCREENTIME_MINUTES: %d\n" total-min)
              (format ":SCREENTIME_MS: %d\n" total-ms)
              (format ":SCREENTIME_LAUNCHES: %d\n" total-launches)
              (format ":SCREENTIME_MODE: %s\n"
                      (if (eq mode 'usage-stats) "usage-stats" "fallback"))
              ":END:\n")
      (when apps
        (insert "\n| App | Package | Duration | Opens |\n"
                "|---+---+---+---|\n")
        (dolist (app apps)
          (insert (format "| %s | %s | %s | %d |\n"
                          (replace-regexp-in-string
                           "|" "/" (or (plist-get app :label) ""))
                          (replace-regexp-in-string
                           "|" "/" (or (plist-get app :package) ""))
                          (jetpacs-screentime-format-duration
                           (plist-get app :foreground-ms))
                          (or (plist-get app :launches) 0)))))
      (insert "\n")
      (buffer-string))))

(defun jetpacs-screentime--auto-block-end (hd-beg hd-next)
  "Return end of auto-generated header/drawer/table within [HD-BEG..HD-NEXT)."
  (save-excursion
    (goto-char hd-beg)
    (if (not (re-search-forward "^[ \t]*:END:[ \t]*\n?" hd-next t))
        (progn
          (goto-char hd-beg)
          (min hd-next (1+ (line-end-position))))
      (while (and (< (point) hd-next) (looking-at "^[ \t]*\n"))
        (forward-line 1))
      (when (and (< (point) hd-next) (looking-at "^[ \t]*|"))
        (while (and (< (point) hd-next) (looking-at "^[ \t]*|"))
          (forward-line 1))
        (when (and (< (point) hd-next) (looking-at "^[ \t]*\n"))
          (forward-line 1)))
      (point))))

(defun jetpacs-screentime--upsert-level1-review
    (file doc-title scope period rendered-block)
  "Upsert RENDERED-BLOCK for SCOPE and PERIOD in FILE without losing user notes.
Creates FILE with `#+TITLE: DOC-TITLE' when missing, updates only the
auto-generated header/drawer/table region when an existing heading matches,
and preserves all user prose, subheadings, and sibling headings."
  (make-directory (file-name-directory file) t)
  (with-current-buffer (find-file-noselect file t)
    (unless (derived-mode-p 'org-mode) (org-mode))
    (org-with-wide-buffer
     (if (= (point-min) (point-max))
         (insert (format "#+TITLE: %s\n\n%s" doc-title rendered-block))
       (goto-char (point-min))
       (let ((prop-re (format "^[ \t]*:REVIEW_\\(?:PERIOD\\|DATE\\):[ \t]+%s[ \t]*$"
                              (regexp-quote period)))
             (scope-re (format "^[ \t]*:REVIEW_SCOPE:[ \t]+%s[ \t]*$"
                               (regexp-quote scope)))
             found-bounds
             insert-before)
         (while (and (not found-bounds)
                     (re-search-forward "^\\*[ \t]+" nil t))
           (let* ((hd-beg (line-beginning-position))
                  (hd-next (save-excursion
                             (forward-line 1)
                             (if (re-search-forward "^\\*+[ \t]+" nil t)
                                 (line-beginning-position)
                               (point-max))))
                  (top-next (save-excursion
                              (forward-line 1)
                              (if (re-search-forward "^\\*[ \t]+" nil t)
                                  (line-beginning-position)
                                (point-max))))
                  (head-text (buffer-substring-no-properties hd-beg hd-next)))
             (cond
              ((and (string-match-p scope-re head-text)
                    (string-match-p prop-re head-text))
               (setq found-bounds
                     (list hd-beg
                           (jetpacs-screentime--auto-block-end hd-beg hd-next)
                           top-next)))
              ((and (not insert-before)
                    (not (equal scope "daily"))
                    (string-match-p scope-re head-text)
                    (string-match
                     "^[ \t]*:REVIEW_PERIOD:[ \t]+\\([^ \t\n]+\\)" head-text)
                    (string-lessp period (match-string 1 head-text)))
               (setq insert-before hd-beg)))
             (goto-char (max (1+ hd-beg) (1- top-next)))))
         (cond
          (found-bounds
           (let ((hd-beg (nth 0 found-bounds))
                 (auto-end (nth 1 found-bounds)))
             (goto-char hd-beg)
             (delete-region hd-beg auto-end)
             (insert rendered-block)))
          ((equal scope "daily")
           (goto-char (point-min))
           (while (looking-at "^#\\+.*\n\\|^[ \t]*\n")
             (forward-line 1))
           (insert rendered-block))
          (insert-before
           (goto-char insert-before)
           (insert rendered-block))
          (t
           (goto-char (point-max))
           (unless (bolp) (insert "\n"))
           (unless (looking-back "\n\n" (max (point-min) (- (point) 2)))
             (insert "\n"))
           (insert rendered-block)))))
     (let ((inhibit-message t))
       (save-buffer))))
  file)

(defun jetpacs-screentime--group-by-slot (records slot)
  "Group sorted daily RECORDS into an ordered alist by period SLOT."
  (let (groups)
    (dolist (rec records)
      (let* ((key (plist-get (jetpacs-screentime--period-keys
                              (plist-get rec :day))
                             slot))
             (cell (assoc key groups)))
        (if cell
            (setcdr cell (append (cdr cell) (list rec)))
          (push (list key rec) groups))))
    (nreverse groups)))

(defun jetpacs-screentime--upsert-weekly-file-for-year (year-str week-groups)
  "Write or update `~/org/logs/<YEAR-STR>/weekly.org' for WEEK-GROUPS.
Prunes superseded auto-only weekly headings when the week-start day changes,
while preserving any heading carrying user notes or subheadings."
  (let ((weekly-file (expand-file-name
                      "weekly.org" (jetpacs-screentime-logs-dir year-str)))
        (active-periods (mapcar #'car week-groups))
        (wday-name (jetpacs-screentime-weekday-name)))
    (when (file-exists-p weekly-file)
      (with-current-buffer (find-file-noselect weekly-file t)
        (unless (derived-mode-p 'org-mode) (org-mode))
        (org-with-wide-buffer
         (goto-char (point-max))
         (while (re-search-backward "^\\*[ \t]+" nil t)
           (let* ((hd-beg (line-beginning-position))
                  (hd-next (save-excursion
                             (forward-line 1)
                             (if (re-search-forward "^\\*+[ \t]+" nil t)
                                 (line-beginning-position)
                               (point-max))))
                  (top-next (save-excursion
                              (forward-line 1)
                              (if (re-search-forward "^\\*[ \t]+" nil t)
                                  (line-beginning-position)
                                (point-max))))
                  (head-text (buffer-substring-no-properties hd-beg hd-next))
                  (auto-end (jetpacs-screentime--auto-block-end hd-beg hd-next))
                  (rest-text (buffer-substring-no-properties auto-end top-next))
                  (period (and (string-match
                                "^[ \t]*:REVIEW_PERIOD:[ \t]+\\([^ \t\n]+\\)"
                                head-text)
                               (match-string 1 head-text)))
                  (saved-wday (and (string-match
                                    "^[ \t]*:WEEK_START_DAY:[ \t]+\\([^ \t\n]+\\)"
                                    head-text)
                                   (match-string 1 head-text))))
             (when (and (string-match-p
                         "^[ \t]*:REVIEW_SCOPE:[ \t]+weekly[ \t]*$" head-text)
                        (string-blank-p rest-text)
                        (or (not (member period active-periods))
                            (and saved-wday (not (equal saved-wday wday-name)))))
               (delete-region hd-beg top-next))))
         (let ((inhibit-message t))
           (save-buffer)))))
    (dolist (w-group week-groups)
      (let* ((w-key (car w-group))
             (w-recs (cdr w-group))
             (first-keys (jetpacs-screentime--period-keys
                          (plist-get (car w-recs) :day)))
             (w-start (plist-get first-keys :week-start))
             (w-end (plist-get first-keys :week-end))
             (w-sum (jetpacs-screentime--summarize-records
                     "weekly" w-key w-recs w-start w-end))
             (title (format "%s Weekly Review (%s..%s)" w-key w-start w-end)))
        (jetpacs-screentime--upsert-level1-review
         weekly-file
         (format "%s Weekly Reviews" year-str)
         "weekly" w-key
         (jetpacs-screentime--format-rollup-heading "*" title w-sum))))))

(defun jetpacs-screentime--rewrite-weekly-logs (&optional records)
  "Recompute and rewrite `weekly.org' files across years for the week start."
  (let* ((all-records
          (or records (ignore-errors (jetpacs-screentime--read-daily-records))))
         (by-wyear (jetpacs-screentime--group-by-slot all-records :week-year)))
    (dolist (wy-group by-wyear)
      (let* ((wyear (car wy-group))
             (wy-recs (cdr wy-group))
             (week-groups (jetpacs-screentime--group-by-slot wy-recs :week)))
        (jetpacs-screentime--upsert-weekly-file-for-year wyear week-groups)))))

(defun jetpacs-screentime-set-week-start-day (dow &optional from-settings)
  "Set the app's first day of the week to DOW (`0'=Sun .. `6'=Sat; `1'=Mon).
Synchronizes `jetpacs-screentime-week-start-day', `calendar-week-start-day',
and `org-agenda-start-on-weekday', updates `weekly.org' rollups, and busts
the Org Agenda cache.  When FROM-SETTINGS is non-nil, `calendar-week-start-day'
was already saved by `jetpacs-settings'."
  (unless (and (integerp dow) (<= 0 dow 6))
    (user-error "Week start day must be an integer 0 (Sunday) through 6 (Saturday)"))
  (setq jetpacs-screentime-week-start-day dow
        calendar-week-start-day dow
        org-agenda-start-on-weekday dow)
  (ignore-errors
    (jetpacs-settings-save-variable 'jetpacs-screentime-week-start-day dow))
  (ignore-errors
    (jetpacs-settings-save-variable 'org-agenda-start-on-weekday dow))
  (unless from-settings
    (ignore-errors
      (jetpacs-settings-save-variable 'calendar-week-start-day dow)))
  (ignore-errors (jetpacs-screentime--rewrite-weekly-logs))
  (ignore-errors (jetpacs-screentime--recompute-rollups))
  (ebp-org-cache-invalidate)
  dow)

(defun jetpacs-screentime-log-to-org (&optional day-str)
  "Record DAY-STR's fresh `YYYYMMDD.org' Daily Review and period rollups.
Upserts:
- `~/org/logs/<YYYY>/<YYYYMMDD>.org' (daily log, preserving user notes)
- `~/org/logs/<week-year>/weekly.org' (honoring configured week start)
- `~/org/logs/<YYYY>/monthly.org'
- `~/org/logs/<YYYY>/quarterly.org'
- `~/org/logs/<YYYY>/yearly.org'
and refreshes in-state `:rollups'.  Returns the written daily file path."
  (interactive)
  (let* ((day (or day-str
                  (plist-get jetpacs-screentime--state :day)
                  (format-time-string "%Y-%m-%d")))
         (keys (jetpacs-screentime--period-keys day))
         (year-key (plist-get keys :year))
         (quarter-key (plist-get keys :quarter))
         (month-key (plist-get keys :month))
         (week-key (plist-get keys :week))
         (week-year (plist-get keys :week-year))
         (week-start (plist-get keys :week-start))
         (week-end (plist-get keys :week-end))
         (total-ms (or (plist-get jetpacs-screentime--state :total-ms) 0))
         (total-launches (or (plist-get jetpacs-screentime--state
                                        :total-launches)
                             0))
         (mode (or (plist-get jetpacs-screentime--state :mode) 'fallback))
         (apps (plist-get jetpacs-screentime--state :apps))
         (daily-file (jetpacs-screentime-daily-path day))
         (existing (jetpacs-screentime--read-daily-records))
         (today-rec (list :day day
                          :total-ms total-ms
                          :total-launches total-launches
                          :mode mode
                          :apps apps))
         (all-records (jetpacs-screentime--merge-daily-record
                       existing today-rec))
         (filter-by
          (lambda (slot target)
            (cl-remove-if-not
             (lambda (r)
               (equal (plist-get (jetpacs-screentime--period-keys
                                  (plist-get r :day))
                                 slot)
                      target))
             all-records)))
         (w-recs (funcall filter-by :week week-key))
         (m-recs (funcall filter-by :month month-key))
         (q-recs (funcall filter-by :quarter quarter-key))
         (y-recs (funcall filter-by :year year-key))
         (w-sum (jetpacs-screentime--summarize-records
                 "weekly" week-key w-recs week-start week-end))
         (m-sum (jetpacs-screentime--summarize-records
                 "monthly" month-key m-recs))
         (q-sum (jetpacs-screentime--summarize-records
                 "quarterly" quarter-key q-recs))
         (y-sum (jetpacs-screentime--summarize-records
                 "yearly" year-key y-recs)))
    ;; 1. Fresh daily file `~/org/logs/<YYYY>/<YYYYMMDD>.org'
    (jetpacs-screentime--upsert-level1-review
     daily-file
     (format "%s Daily Log" day)
     "daily" day
     (jetpacs-screentime--format-daily-heading today-rec "*"))
    ;; 2. Weekly file `~/org/logs/<week-year>/weekly.org'
    (jetpacs-screentime--upsert-level1-review
     (jetpacs-screentime-scope-path "weekly" day)
     (format "%s Weekly Reviews" week-year)
     "weekly" week-key
     (jetpacs-screentime--format-rollup-heading
      "*" (format "%s Weekly Review (%s..%s)" week-key week-start week-end)
      w-sum))
    ;; 3. Monthly file `~/org/logs/<YYYY>/monthly.org'
    (jetpacs-screentime--upsert-level1-review
     (jetpacs-screentime-scope-path "monthly" day)
     (format "%s Monthly Reviews" year-key)
     "monthly" month-key
     (jetpacs-screentime--format-rollup-heading
      "*" (format "%s Monthly Review" month-key) m-sum))
    ;; 4. Quarterly file `~/org/logs/<YYYY>/quarterly.org'
    (jetpacs-screentime--upsert-level1-review
     (jetpacs-screentime-scope-path "quarterly" day)
     (format "%s Quarterly Reviews" year-key)
     "quarterly" quarter-key
     (jetpacs-screentime--format-rollup-heading
      "*" (format "%s Quarterly Review" quarter-key) q-sum))
    ;; 5. Yearly file `~/org/logs/<YYYY>/yearly.org'
    (jetpacs-screentime--upsert-level1-review
     (jetpacs-screentime-scope-path "yearly" day)
     (format "%s Yearly Review" year-key)
     "yearly" year-key
     (jetpacs-screentime--format-rollup-heading
      "*" (format "%s Yearly Review" year-key) y-sum))
    ;; Warm the per-file cache for the written daily file and refresh rollups.
    (ignore-errors (jetpacs-screentime--scan-file-daily-records daily-file))
    (jetpacs-screentime--recompute-rollups all-records)
    daily-file))

;;;; State transitions and reminder projection

(defun jetpacs-screentime--update-fallback-clock (day-str now-ms screen-state)
  "Advance fallback timers in `jetpacs-screentime--state' to NOW-MS.
DAY-STR is today's ISO date and SCREEN-STATE is \"unlocked\", \"on\", or \"off\".
When DAY-STR advances past the previously recorded `:day', automatically
flushes the completed day's Daily Review and rollups first."
  (let* ((prev-day (plist-get jetpacs-screentime--state :day))
         (same-day (equal prev-day day-str)))
    (when (and (stringp prev-day) (not same-day))
      (ignore-errors (jetpacs-screentime-log-to-org prev-day))
      (ignore-errors (jetpacs-screentime-sync-habits)))
    (let* ((fallback-ms (if same-day
                            (or (plist-get jetpacs-screentime--state :fallback-ms) 0)
                          0))
           (last-ms (and same-day
                         (plist-get jetpacs-screentime--state :last-sample-ms)))
           (prev-screen (or (plist-get jetpacs-screentime--state :screen-state)
                            "unlocked"))
           (was-active (member prev-screen '("unlocked" "on")))
           (is-active (member screen-state '("unlocked" "on")))
           (delta (if (and was-active is-active (integerp last-ms) (> now-ms last-ms))
                      (min (- now-ms last-ms) (* 5 60 1000))
                    0))
           (next-fallback (+ fallback-ms delta))
           (session-start
            (cond
             ((not is-active) nil)
             ((and same-day
                   (integerp (plist-get jetpacs-screentime--state :session-start-ms)))
              (plist-get jetpacs-screentime--state :session-start-ms))
             (t now-ms)))
           (session-ms (if (and is-active (integerp session-start)
                                (>= now-ms session-start))
                           (- now-ms session-start)
                         0)))
      (setq jetpacs-screentime--state
            (plist-put (copy-sequence jetpacs-screentime--state) :day day-str))
      (setq jetpacs-screentime--state
            (plist-put jetpacs-screentime--state :screen-state screen-state))
      (setq jetpacs-screentime--state
            (plist-put jetpacs-screentime--state :fallback-ms next-fallback))
      (setq jetpacs-screentime--state
            (plist-put jetpacs-screentime--state :session-start-ms session-start))
      (setq jetpacs-screentime--state
            (plist-put jetpacs-screentime--state :session-ms session-ms))
      (setq jetpacs-screentime--state
            (plist-put jetpacs-screentime--state :last-sample-ms now-ms))
      (unless same-day
        (setq jetpacs-screentime--state
              (plist-put jetpacs-screentime--state :daily-notified-day nil))
        (setq jetpacs-screentime--state
              (plist-put jetpacs-screentime--state :total-ms 0))
        (setq jetpacs-screentime--state
              (plist-put jetpacs-screentime--state :total-launches 0))
        (setq jetpacs-screentime--state
              (plist-put jetpacs-screentime--state :apps nil))
        (when (stringp prev-day)
          (ignore-errors (jetpacs-screentime-log-to-org day-str))))
      (when (eq (plist-get jetpacs-screentime--state :mode) 'fallback)
        (setq jetpacs-screentime--state
              (plist-put jetpacs-screentime--state :total-ms next-fallback))))))

(defconst jetpacs-screentime--reminder-presets
  (list
   '(:schema-version 1
     :id "jetpacs:screentime.session-break"
     :owner "jetpacs.screentime"
     :kind "reminder"
     :label "Continuous Screen Session Break"
     :channel "reminders"
     :category "reminder"
     :title "Screen time break"
     :body "{{duration}} continuous screen session"
     :sample-vars (("duration" . "45m")))
   '(:schema-version 1
     :id "jetpacs:screentime.daily-limit"
     :owner "jetpacs.screentime"
     :kind "reminder"
     :label "Daily Screen-Time Budget Reached"
     :channel "reminders"
     :category "reminder"
     :title "Daily screen time limit reached"
     :body "{{summary}}"
     :sample-vars (("budget" . "2h")
                   ("used" . "2h 5m")
                   ("summary" . "Reached your 2h daily screen-time budget"))))
  "Canonical `jetpacs-notifications' presets for Screen Time reminders.")

(dolist (preset jetpacs-screentime--reminder-presets)
  (jetpacs-notifications-register-preset preset))

(defun jetpacs-screentime--build-reminders (now-ms)
  "Build the desired EBP reminder list at NOW-MS from current state."
  (let* ((screen-state (plist-get jetpacs-screentime--state :screen-state))
         (active (member screen-state '("unlocked" "on")))
         (day-str (plist-get jetpacs-screentime--state :day))
         (total-ms (or (plist-get jetpacs-screentime--state :total-ms) 0))
         (session-start (plist-get jetpacs-screentime--state :session-start-ms))
         (daily-limit-min (or jetpacs-screentime-daily-limit-minutes 0))
         (session-limit-min (or jetpacs-screentime-session-limit-minutes 0))
         reminders)
    (when active
      (when (and (> session-limit-min 0) (integerp session-start))
        (let* ((at-ms (+ session-start (* session-limit-min 60000)))
               (dur (jetpacs-screentime-format-duration (* session-limit-min 60000)))
               (rem (jetpacs-notifications-compile-reminder
                     "jetpacs:screentime.session-break"
                     :reminder-id "screentime-session"
                     :at-ms (max now-ms at-ms)
                     :vars (list :duration dur))))
          (when rem (push rem reminders))))
      (when (> daily-limit-min 0)
        (let* ((limit-ms (* daily-limit-min 60000))
               (remaining-ms (- limit-ms total-ms))
               (budget-str (jetpacs-screentime-format-duration limit-ms))
               (used-str (jetpacs-screentime-format-duration total-ms))
               (notified-day (plist-get jetpacs-screentime--state
                                        :daily-notified-day)))
          (cond
           ((> remaining-ms 0)
            (when-let* ((rem (jetpacs-notifications-compile-reminder
                              "jetpacs:screentime.daily-limit"
                              :reminder-id "screentime-daily"
                              :at-ms (+ now-ms remaining-ms)
                              :vars (list :budget budget-str
                                          :used used-str
                                          :summary (format "Reached your %s daily screen-time budget"
                                                           budget-str)))))
              (push rem reminders)))
           ((not (equal notified-day day-str))
            (setq jetpacs-screentime--state
                  (plist-put (copy-sequence jetpacs-screentime--state)
                             :daily-notified-day day-str))
            (when-let* ((rem (jetpacs-notifications-compile-reminder
                              "jetpacs:screentime.daily-limit"
                              :reminder-id "screentime-daily"
                              :at-ms now-ms
                              :vars (list :budget budget-str
                                          :used used-str
                                          :summary (format "%s used today (budget %s)"
                                                           used-str budget-str)))))
              (push rem reminders)))))))
    (nreverse reminders)))

(defun jetpacs-screentime--sync-reminders (now-ms)
  "Reconcile the `jetpacs-screentime-reminder-owner' reminder set at NOW-MS."
  (when (and (jetpacs-client)
             (jetpacs-granted-p "reminders.owner"))
    (let ((reminders (jetpacs-screentime--build-reminders now-ms)))
      (ignore-errors
        (jetpacs-reminders-set reminders
                               :owner jetpacs-screentime-reminder-owner)))))

(defun jetpacs-screentime--normalize-apps (apps-vec)
  "Convert wire APPS-VEC from `usage.stats' into a clean list of plists."
  (let (out)
    (seq-doseq (row (or apps-vec []))
      (when (consp row)
        (let ((pkg (plist-get row :package))
              (label (plist-get row :label))
              (ms (plist-get row :foreground_ms))
              (launches (plist-get row :launch_count)))
          (when (and (stringp pkg) (integerp ms) (> ms 0))
            (push (list :package pkg
                        :label (if (and (stringp label)
                                        (not (string-empty-p label)))
                                   label
                                 pkg)
                        :foreground-ms ms
                        :launches (if (and (integerp launches) (> launches 0))
                                      launches
                                    1))
                  out)))))
    (nreverse out)))

(defun jetpacs-screentime-refresh (&optional callback surface)
  "Refresh screen-time state from the connected Companion.
Automatically recomputes review rollups and evaluates screen-time habits.
When CALLBACK is non-nil, call it with the updated state plist.
When SURFACE is non-nil, defer a refresh of that surface after updates."
  (interactive)
  (let* ((client (jetpacs-client))
         (window (jetpacs-screentime--day-window-ms))
         (day-str (nth 0 window))
         (start-ms (nth 1 window))
         (end-ms (nth 2 window))
         (caps (and client (ebp-client-device-caps client)))
         (device (and client (ebp-client-device client)))
         (perms (and device (plist-get device :permissions)))
         (usage-cap (and (member "usage.stats" caps) t))
         (state-cap (and (member "state.get" caps) t))
         (perm-snapshot (and perms (eq (plist-get perms :usage_stats) t))))
    (setq jetpacs-screentime--state
          (plist-put (copy-sequence jetpacs-screentime--state)
                     :usage-supported usage-cap))
    (setq jetpacs-screentime--state
          (plist-put jetpacs-screentime--state
                     :permission-granted perm-snapshot))
    (cl-labels
        ((finish ()
           (jetpacs-screentime--sync-reminders end-ms)
           (unless noninteractive
             (when (or surface
                       (not (file-exists-p
                             (jetpacs-screentime-daily-path day-str))))
               (ignore-errors (jetpacs-screentime-log-to-org day-str))))
           (ignore-errors (jetpacs-screentime--recompute-rollups))
           (when (or surface
                     (not (equal (plist-get jetpacs-screentime--state
                                            :last-habit-sync-day)
                                 day-str)))
             (setq jetpacs-screentime--state
                   (plist-put (copy-sequence jetpacs-screentime--state)
                              :last-habit-sync-day day-str))
             (ignore-errors (jetpacs-screentime-sync-habits)))
           (when surface
             (jetpacs-buffer-defer-view-refresh surface))
           (when callback
             (funcall callback jetpacs-screentime--state)))
         (after-screen (screen-state)
           (jetpacs-screentime--update-fallback-clock
            day-str end-ms (or screen-state "unlocked"))
           (if (and client
                    (jetpacs-granted-p "capabilities" client)
                    usage-cap
                    (not jetpacs-screentime-prefer-fallback))
               (ebp-client-capability-invoke
                client "usage.stats"
                :args (list :start_ms start-ms :end_ms end-ms :limit 50)
                :callback
                (lambda (result error)
                  (if (or error (not (consp result)))
                      (progn
                        (when (equal (plist-get error :code) 1002)
                          (setq jetpacs-screentime--state
                                (plist-put (copy-sequence jetpacs-screentime--state)
                                           :permission-granted nil)))
                        (setq jetpacs-screentime--state
                              (plist-put (copy-sequence jetpacs-screentime--state)
                                         :mode 'fallback))
                        (setq jetpacs-screentime--state
                              (plist-put jetpacs-screentime--state
                                         :total-ms
                                         (or (plist-get jetpacs-screentime--state
                                                        :fallback-ms)
                                             0)))
                        (setq jetpacs-screentime--state
                              (plist-put jetpacs-screentime--state
                                         :total-launches 0))
                        (setq jetpacs-screentime--state
                              (plist-put jetpacs-screentime--state :apps nil)))
                    (let* ((total (or (plist-get result :total_ms) 0))
                           (apps (jetpacs-screentime--normalize-apps
                                  (plist-get result :apps)))
                           (total-launches
                            (or (plist-get result :total_launches)
                                (cl-loop for a in apps
                                         sum (or (plist-get a :launches) 0)))))
                      (setq jetpacs-screentime--state
                            (plist-put (copy-sequence jetpacs-screentime--state)
                                       :permission-granted t))
                      (setq jetpacs-screentime--state
                            (plist-put jetpacs-screentime--state
                                       :mode 'usage-stats))
                      (setq jetpacs-screentime--state
                            (plist-put jetpacs-screentime--state
                                       :total-ms total))
                      (setq jetpacs-screentime--state
                            (plist-put jetpacs-screentime--state
                                       :total-launches total-launches))
                      (setq jetpacs-screentime--state
                            (plist-put jetpacs-screentime--state
                                       :apps apps))))
                  (finish)))
             (setq jetpacs-screentime--state
                   (plist-put (copy-sequence jetpacs-screentime--state)
                              :mode 'fallback))
             (setq jetpacs-screentime--state
                   (plist-put jetpacs-screentime--state
                              :total-ms
                              (or (plist-get jetpacs-screentime--state
                                             :fallback-ms)
                                  0)))
             (setq jetpacs-screentime--state
                   (plist-put jetpacs-screentime--state :total-launches 0))
             (setq jetpacs-screentime--state
                   (plist-put jetpacs-screentime--state :apps nil))
             (finish))))
      (if (and client
               (jetpacs-granted-p "capabilities" client)
               state-cap
               (member "screen" (ebp-client-device-state-types client)))
          (ebp-client-capability-invoke
           client "state.get"
           :args '(:types ["screen"])
           :callback
           (lambda (result _error)
             (let* ((states (and (consp result) (plist-get result :states)))
                    (screen (and (consp states) (plist-get states :screen)))
                    (st (and (consp screen) (plist-get screen :state))))
               (after-screen (if (stringp st) st "unlocked")))))
        (after-screen "unlocked")))))

;;;; Habit goal creation & evaluation

(defun jetpacs-screentime-habits-target-path ()
  "Return the Org file path where new screen-time habit headings are stored.
Prefers an existing local agenda file that already contains a `:STYLE: habit'
heading, else the first local agenda file, else `jetpacs-screentime-habits-file'
inside `org-directory'."
  (let* ((agenda-files (ebp-org-agenda-files))
         (existing-habit-file
          (cl-find-if
           (lambda (file)
             (and (stringp file) (file-readable-p file)
                  (with-current-buffer (find-file-noselect file t)
                    (unless (derived-mode-p 'org-mode) (org-mode))
                    (org-with-wide-buffer
                     (goto-char (point-min))
                     (re-search-forward "^[ \t]*:STYLE:[ \t]+habit\\_>" nil t)))))
           agenda-files)))
    (or existing-habit-file
        (car agenda-files)
        (let* ((base (or (and (boundp 'org-directory)
                              (stringp org-directory)
                              (not (string-empty-p org-directory))
                              org-directory)
                         temporary-file-directory))
               (dir (if (file-directory-p base)
                        base
                      (file-name-directory base))))
          (expand-file-name
           (or jetpacs-screentime-habits-file "habits.org") dir)))))

(defun jetpacs-screentime-create-habit-entry
    (minutes &optional package label title max-launches)
  "Create or update a screen-time `:STYLE: habit' heading.
MINUTES is the max daily minutes budget (0 or nil for no duration cap),
and MAX-LAUNCHES is the max daily app-open budget (0 or nil for no open
cap); at least one of MINUTES or MAX-LAUNCHES must be positive.
When PACKAGE is a non-empty app package name (not \"__all__\"), the habit
is scoped to that app using `jetpacs-screentime-habit-package-property'
and `jetpacs-screentime-habit-label-property' (set to LABEL).  TITLE
overrides the default heading title.  Returns the written file path."
  (let ((has-min (and (integerp minutes) (> minutes 0)))
        (has-launches (and (integerp max-launches) (> max-launches 0))))
    (unless (or has-min has-launches)
      (user-error
       "Set a positive max daily minutes and/or max daily opens budget"))
    (let* ((pkg (and (stringp package)
                     (not (string-empty-p (string-trim package)))
                     (not (equal (string-trim package) "__all__"))
                     (string-trim package)))
           (app-label (and pkg
                           (or (and (stringp label)
                                    (not (string-empty-p (string-trim label)))
                                    (string-trim label))
                               pkg)))
           (dur-str (and has-min
                         (jetpacs-screentime-format-duration (* minutes 60000))))
           (open-str (and has-launches
                          (format "%d open%s"
                                  max-launches
                                  (if (= max-launches 1) "" "s"))))
           (heading-title
            (cond
             ((and (stringp title) (not (string-empty-p (string-trim title))))
              (string-trim title))
             ((and has-min has-launches app-label)
              (format "Keep %s under %s (<= %s)" app-label dur-str open-str))
             ((and has-min has-launches)
              (format "Keep daily screen time under %s (<= %s)"
                      dur-str open-str))
             ((and has-min app-label)
              (format "Keep %s under %s" app-label dur-str))
             (has-min
              (format "Keep daily screen time under %s" dur-str))
             ((and has-launches app-label)
              (format "Keep %s to <= %s" app-label open-str))
             (t
              (format "Keep daily app opens to <= %s" open-str))))
           (today-stamp (format-time-string "%Y-%m-%d %a"))
           (path (jetpacs-screentime-habits-target-path)))
      (make-directory (file-name-directory path) t)
      (with-current-buffer (find-file-noselect path t)
        (unless (derived-mode-p 'org-mode) (org-mode))
        (org-with-wide-buffer
         (goto-char (point-min))
         (let ((found nil))
           (org-map-entries
            (lambda ()
              (when (and (not found) (org-is-habit-p))
                (let ((existing-pkg
                       (org-entry-get (point)
                                      jetpacs-screentime-habit-package-property))
                      (existing-max
                       (or (org-entry-get (point)
                                          jetpacs-screentime-habit-property)
                           (org-entry-get
                            (point)
                            jetpacs-screentime-habit-launches-property)))
                      (existing-title (nth 4 (org-heading-components))))
                  (when (or (and pkg (equal existing-pkg pkg))
                            (and (null pkg)
                                 (null existing-pkg)
                                 existing-max
                                 (equal existing-title heading-title)))
                    (setq found (point))))))
            nil 'file)
           (if found
               (progn
                 (goto-char found)
                 (org-edit-headline heading-title)
                 (if has-min
                     (org-entry-put (point)
                                    jetpacs-screentime-habit-property
                                    (number-to-string minutes))
                   (org-entry-delete (point)
                                     jetpacs-screentime-habit-property))
                 (if has-launches
                     (org-entry-put (point)
                                    jetpacs-screentime-habit-launches-property
                                    (number-to-string max-launches))
                   (org-entry-delete
                    (point)
                    jetpacs-screentime-habit-launches-property))
                 (if pkg
                     (progn
                       (org-entry-put (point)
                                      jetpacs-screentime-habit-package-property
                                      pkg)
                       (org-entry-put (point)
                                      jetpacs-screentime-habit-label-property
                                      app-label))
                   (org-entry-delete (point)
                                     jetpacs-screentime-habit-package-property)
                   (org-entry-delete (point)
                                     jetpacs-screentime-habit-label-property)))
             (goto-char (point-max))
             (unless (bolp) (insert "\n"))
             (insert (format "* TODO %s\n" heading-title)
                     (format "SCHEDULED: <%s .+1d>\n" today-stamp)
                     ":PROPERTIES:\n"
                     ":STYLE: habit\n"
                     (if has-min
                         (format ":%s: %d\n"
                                 jetpacs-screentime-habit-property minutes)
                       "")
                     (if has-launches
                         (format ":%s: %d\n"
                                 jetpacs-screentime-habit-launches-property
                                 max-launches)
                       "")
                     (if pkg
                         (concat
                          (format ":%s: %s\n"
                                  jetpacs-screentime-habit-package-property pkg)
                          (format ":%s: %s\n"
                                  jetpacs-screentime-habit-label-property
                                  app-label))
                       "")
                     ":END:\n")))
         (let ((inhibit-message t))
           (save-buffer))))
      (when (and (boundp 'org-agenda-files)
                 (listp org-agenda-files)
                 (not (member path org-agenda-files)))
        (add-to-list 'org-agenda-files path))
      (ebp-org-cache-invalidate)
      (ignore-errors (jetpacs-screentime-sync-habits))
      path)))

(defun jetpacs-screentime-habit-goal-minutes (&optional pom)
  "Return the screen-time budget in minutes for the heading at POM, or nil."
  (when-let* ((raw (org-entry-get (or pom (point))
                                  jetpacs-screentime-habit-property))
              (trimmed (string-trim raw))
              ((not (string-empty-p trimmed))))
    (cond
     ((member (downcase trimmed) '("default" "t"))
      (and (> jetpacs-screentime-daily-limit-minutes 0)
           jetpacs-screentime-daily-limit-minutes))
     (t
      (let ((n (string-to-number trimmed)))
        (and (integerp n) (> n 0) n))))))

(defun jetpacs-screentime-habit-goal-launches (&optional pom)
  "Return the max daily app-open budget for the heading at POM, or nil."
  (when-let* ((raw (org-entry-get (or pom (point))
                                  jetpacs-screentime-habit-launches-property))
              (trimmed (string-trim raw))
              ((not (string-empty-p trimmed))))
    (let ((n (string-to-number trimmed)))
      (and (integerp n) (> n 0) n))))

(defun jetpacs-screentime-habit-goal-spec (&optional pom)
  "Return `(:minutes M :launches L :package PKG :label LABEL)' at POM, or nil."
  (let ((minutes (jetpacs-screentime-habit-goal-minutes pom))
        (launches (jetpacs-screentime-habit-goal-launches pom)))
    (when (or minutes launches)
      (let* ((pos (or pom (point)))
             (pkg (when-let* ((raw (org-entry-get
                                    pos
                                    jetpacs-screentime-habit-package-property))
                              (trimmed (string-trim raw))
                              ((not (string-empty-p trimmed))))
                    trimmed))
             (label (when-let* ((raw (org-entry-get
                                      pos
                                      jetpacs-screentime-habit-label-property))
                                (trimmed (string-trim raw))
                                ((not (string-empty-p trimmed))))
                      trimmed)))
        (list :minutes minutes
              :launches launches
              :package pkg
              :label (or label pkg))))))

(defun jetpacs-screentime--usage-minutes-for-package (package)
  "Return today's foreground minutes for PACKAGE, or total minutes when nil."
  (if (null package)
      (floor (or (plist-get jetpacs-screentime--state :total-ms) 0) 60000)
    (let* ((apps (plist-get jetpacs-screentime--state :apps))
           (entry (cl-find package apps
                           :key (lambda (a) (plist-get a :package))
                           :test #'equal))
           (ms (or (and entry (plist-get entry :foreground-ms)) 0)))
      (floor ms 60000))))

(defun jetpacs-screentime--usage-launches-for-package (package)
  "Return today's open count for PACKAGE, or total opens when nil."
  (if (null package)
      (or (plist-get jetpacs-screentime--state :total-launches) 0)
    (let* ((apps (plist-get jetpacs-screentime--state :apps))
           (entry (cl-find package apps
                           :key (lambda (a) (plist-get a :package))
                           :test #'equal)))
      (or (and entry (plist-get entry :launches)) 0))))

(defun jetpacs-screentime-sync-habits ()
  "Evaluate `:STYLE: habit' headings carrying screen-time or app-open budgets.
Supports both total screen-time habits and per-app habits carrying
`jetpacs-screentime-habit-package-property', evaluated against
`jetpacs-screentime-habit-property' (minutes) and/or
`jetpacs-screentime-habit-launches-property' (opens).  Marks each
qualifying habit DONE when it is not yet done today and today's usage
is within all configured budgets.  Return (COMPLETED . ELIGIBLE)."
  (interactive)
  (let* ((mode (plist-get jetpacs-screentime--state :mode))
         (completed 0)
         (eligible 0)
         targets)
    (dolist (file (ebp-org-agenda-files))
      (when (and (stringp file) (file-readable-p file))
        (with-current-buffer (find-file-noselect file t)
          (unless (derived-mode-p 'org-mode) (org-mode))
          (org-with-wide-buffer
           (org-map-entries
            (lambda ()
              (when (org-is-habit-p)
                (when-let* ((spec (jetpacs-screentime-habit-goal-spec))
                            (habit (ignore-errors (org-habit-parse-todo))))
                  (let ((goal-min (plist-get spec :minutes))
                        (goal-launches (plist-get spec :launches))
                        (pkg (plist-get spec :package)))
                    (when (or (and (null pkg) (null goal-launches))
                              (eq mode 'usage-stats))
                      (setq eligible (1+ eligible))
                      (let ((used-min
                             (jetpacs-screentime--usage-minutes-for-package
                              pkg))
                            (used-launches
                             (jetpacs-screentime--usage-launches-for-package
                              pkg))
                            (done-today (memq (org-today)
                                              (org-habit-done-dates habit))))
                        (when (and (not done-today)
                                   (or (null goal-min)
                                       (<= used-min goal-min))
                                   (or (null goal-launches)
                                       (<= used-launches goal-launches)))
                          (push (ebp-org-ref-at-point) targets)))))))))))))
    (dolist (ref (nreverse targets))
      (condition-case nil
          (progn
            (ebp-org-toggle-todo ref 'habits "DONE")
            (setq completed (1+ completed)))
        (error nil)))
    (when (> completed 0)
      (ebp-org-cache-invalidate))
    (cons completed eligible)))

;;;; Deterministic UI builder

(defun jetpacs-screentime--rollup-section (scope rollups total-ms apps)
  "Render the rollup summary nodes for SCOPE from ROLLUPS, TOTAL-MS, and APPS."
  (let* ((slot (pcase scope
                 ("weekly" :weekly)
                 ("monthly" :monthly)
                 ("quarterly" :quarterly)
                 ("yearly" :yearly)))
         (summary (and slot (plist-get rollups slot)))
         (period (or (plist-get summary :period) (upcase scope)))
         (range-start (plist-get summary :range-start))
         (range-end (plist-get summary :range-end))
         (period-label (if (and range-start range-end)
                           (format "%s · %s..%s" period range-start range-end)
                         period))
         (sum-total (if summary (or (plist-get summary :total-ms) 0) total-ms))
         (sum-avg (if summary (or (plist-get summary :avg-ms) 0) total-ms))
         (sum-days (if summary (max 1 (or (plist-get summary :days) 1)) 1))
         (peak-day (plist-get summary :peak-day))
         (peak-ms (or (plist-get summary :peak-ms) 0))
         (sum-apps (seq-take (if summary (plist-get summary :apps) apps) 5))
         (title-word (or (cdr (assoc scope jetpacs-screentime--review-scopes))
                         "Period")))
    (append
     (list
      (jetpacs-text
       (format "%s Review (%s) · Total: %s"
               title-word period-label
               (jetpacs-screentime-format-duration sum-total))
       :style "label")
      (jetpacs-text
       (format "Daily average: %s/day across %d recorded day%s%s"
               (jetpacs-screentime-format-duration sum-avg)
               sum-days (if (= sum-days 1) "" "s")
               (if peak-day
                   (format " · Peak: %s (%s)"
                           peak-day
                           (jetpacs-screentime-format-duration peak-ms))
                 ""))
       :style "caption" :color "outline"))
     (when sum-apps
       (cons
        (jetpacs-text (format "Top Apps (%s Rollup)" title-word) :style "label")
        (mapcar
         (lambda (app)
           (let ((fg (or (plist-get app :foreground-ms) 0))
                 (avg (or (plist-get app :avg-ms)
                          (/ (or (plist-get app :foreground-ms) 0) sum-days)))
                 (launches (or (plist-get app :launches) 0)))
             (jetpacs-row
              (jetpacs-with-attrs
               (jetpacs-text (jetpacs-scalar-text (plist-get app :label))
                             :style "body")
               :weight 1)
              (jetpacs-text
               (if (> launches 0)
                   (format "%s (%s/day · %d open%s)"
                           (jetpacs-screentime-format-duration fg)
                           (jetpacs-screentime-format-duration avg)
                           launches (if (= launches 1) "" "s"))
                 (format "%s (%s/day)"
                         (jetpacs-screentime-format-duration fg)
                         (jetpacs-screentime-format-duration avg)))
               :style "caption" :color "outline")
              :align "center" :spacing 8)))
         sum-apps))))))

(defun jetpacs-screentime-card ()
  "Build the deterministic Screen Time & Reviews summary card.
Pure reader of `jetpacs-screentime--state' and the `jetpacs-screentime-*'
options; performs no I/O or wall-clock calls."
  (let* ((mode (plist-get jetpacs-screentime--state :mode))
         (perm (plist-get jetpacs-screentime--state :permission-granted))
         (total-ms (or (plist-get jetpacs-screentime--state :total-ms) 0))
         (total-launches (or (plist-get jetpacs-screentime--state :total-launches)
                             0))
         (session-ms (or (plist-get jetpacs-screentime--state :session-ms) 0))
         (apps (plist-get jetpacs-screentime--state :apps))
         (scope (or (plist-get jetpacs-screentime--state :review-scope)
                    "daily"))
         (state-day (plist-get jetpacs-screentime--state :day))
         (open-label
          (pcase scope
            ("weekly" "Open weekly.org")
            ("monthly" "Open monthly.org")
            ("quarterly" "Open quarterly.org")
            ("yearly" "Open yearly.org")
            (_ (if (and (stringp state-day) (not (string-empty-p state-day)))
                   (format "Open %s.org"
                           (plist-get (jetpacs-screentime--period-keys state-day)
                                      :compact-day))
                 "Open daily log"))))
         (rollups (plist-get jetpacs-screentime--state :rollups))
         (daily-min (or jetpacs-screentime-daily-limit-minutes 0))
         (session-min (or jetpacs-screentime-session-limit-minutes 0))
         (daily-ms (* daily-min 60000))
         (progress (if (> daily-ms 0)
                       (min 1.0 (/ (float total-ms) (float daily-ms)))
                     0.0))
         (mode-label
          (cond
           ((eq mode 'usage-stats)
            "UsageStatsManager · Auto-records Daily/Weekly/Monthly/Quarterly/Yearly reviews")
           (jetpacs-screentime-prefer-fallback
            "Permissionless mode · Auto-records Daily/Weekly/Monthly/Quarterly/Yearly reviews")
           (t "Permissionless fallback · Auto-records Daily/Weekly/Monthly/Quarterly/Yearly reviews")))
         (top-apps (seq-take apps 5)))
    (jetpacs-with-attrs
     (jetpacs-card
      (apply
       #'jetpacs-column
       (append
        (list
         (jetpacs-row
          (jetpacs-icon "timer" :size 20 :color "primary")
          (jetpacs-with-attrs
           (jetpacs-column
            (jetpacs-text
             (if (> total-launches 0)
                 (format "Screen Time Today · %s · %d open%s"
                         (jetpacs-screentime-format-duration total-ms)
                         total-launches (if (= total-launches 1) "" "s"))
               (format "Screen Time Today · %s"
                       (jetpacs-screentime-format-duration total-ms)))
             :style "title")
            (jetpacs-text mode-label :style "caption" :color "outline")
            :spacing 2)
           :weight 1)
          (jetpacs-icon-button
           "refresh"
           (jetpacs-action "jetpacs.screentime.refresh")
           :content-description "Refresh screen time")
          :align "center" :spacing 8)
         (apply
          #'jetpacs-flow-row
          (append
           (mapcar
            (lambda (pair)
              (let ((key (car pair))
                    (label (cdr pair)))
                (jetpacs-chip
                 label
                 :selected (jetpacs-bool (equal scope key))
                 :on-tap (jetpacs-action "jetpacs.screentime.set-scope"
                                         :args (list :scope key)))))
            jetpacs-screentime--review-scopes)
           (list :spacing 6 :run-spacing 6))))
        (if (not (equal scope "daily"))
            (jetpacs-screentime--rollup-section scope rollups total-ms apps)
          (append
           (when (> daily-min 0)
             (list
              (jetpacs-progress :value progress)
              (jetpacs-text
               (format "Daily budget: %s / %s%s"
                       (jetpacs-screentime-format-duration total-ms)
                       (jetpacs-screentime-format-duration daily-ms)
                       (if (> session-ms 0)
                           (format " · Active session: %s"
                                   (jetpacs-screentime-format-duration
                                    session-ms))
                         ""))
               :style "caption"
               :color (if (> total-ms daily-ms) "error" "outline"))))
           (when top-apps
             (cons
              (jetpacs-text "Top Apps Today" :style "label")
              (mapcar
               (lambda (app)
                 (let ((fg (plist-get app :foreground-ms))
                       (launches (or (plist-get app :launches) 0)))
                   (jetpacs-row
                    (jetpacs-with-attrs
                     (jetpacs-text (jetpacs-scalar-text (plist-get app :label))
                                   :style "body")
                     :weight 1)
                    (jetpacs-text
                     (if (> launches 0)
                         (format "%s · %d open%s"
                                 (jetpacs-screentime-format-duration fg)
                                 launches (if (= launches 1) "" "s"))
                       (jetpacs-screentime-format-duration fg))
                     :style "caption" :color "outline")
                    :align "center" :spacing 8)))
               top-apps)))))
        (list
         (jetpacs-flow-row
          (jetpacs-chip
           (if (> daily-min 0)
               (format "Daily alert: %s"
                       (jetpacs-screentime-format-duration (* daily-min 60000)))
             "Daily alert: Off")
           :icon "edit"
           :selected (jetpacs-bool (> daily-min 0))
           :on-tap (jetpacs-action "jetpacs.screentime.edit-daily-limit"))
          (jetpacs-chip
           (if (> session-min 0)
               (format "Session break: %dm" session-min)
             "Session break: Off")
           :icon "edit"
           :selected (jetpacs-bool (> session-min 0))
           :on-tap (jetpacs-action "jetpacs.screentime.edit-session-limit"))
          (jetpacs-chip
           (format "Week starts: %s" (jetpacs-screentime-weekday-short))
           :icon "date_range"
           :selected (jetpacs-bool (= (jetpacs-screentime-effective-week-start) 1))
           :on-tap (jetpacs-action "jetpacs.screentime.edit-week-start"))
          (jetpacs-chip
           (if jetpacs-screentime-prefer-fallback
               "Mode: Privacy (No App Data)"
             "Mode: Auto / UsageStats")
           :icon "shield"
           :selected (jetpacs-bool jetpacs-screentime-prefer-fallback)
           :on-tap (jetpacs-action "jetpacs.screentime.toggle-mode"))
          :spacing 6 :run-spacing 6)
         (apply
          #'jetpacs-flow-row
          (append
           (list
            (jetpacs-button
             "New Habit Goal"
             (jetpacs-action "jetpacs.screentime.new-habit")
             :icon "add" :variant "tonal")
            (jetpacs-button
             "Automation Studio"
             (jetpacs-action "jetpacs.automations.open")
             :icon "bolt" :variant "tonal")
            (jetpacs-button
             open-label
             (jetpacs-shell-action-opening-surface
              "jetpacs.screentime.open-log" "app:jetpacs.files"
              :args (list :scope scope))
             :icon "description" :variant "text"))
           (when (not perm)
             (list
              (jetpacs-button
               "Usage Access"
               (jetpacs-action "jetpacs.screentime.open-access")
               :icon "settings" :variant "text")))
           (list :spacing 8 :run-spacing 8))))
        (list :spacing 10))))
     :id "jetpacs-screentime-card"
     :key "jetpacs-screentime-card")))

;;;; Editor Dialogs (Daily Alert, Session Break, New App Habit Goal)

(defun jetpacs-screentime--dialog-surface (params)
  "Resolve the originating surface for a dialog or in-screen PARAMS event."
  (or (plist-get params :surface)
      (plist-get (jetpacs-settings-dialog-params) :surface)))

(defun jetpacs-screentime--show-threshold-dialog
    (id title subtitle field-id current-min presets save-verb params)
  "Show a threshold editor dialog with ID, TITLE, SUBTITLE, and FIELD-ID.
CURRENT-MIN is the current integer limit, PRESETS is a list of minute
integers, SAVE-VERB is the save action name, and PARAMS is the opener event."
  (let ((save-action (jetpacs-action save-verb
                                     :capture-fields (list field-id))))
    (jetpacs-settings-show-dialog
     id
     (jetpacs-column
      (jetpacs-text title :style "title")
      (jetpacs-text subtitle :style "caption")
      (apply
       #'jetpacs-flow-row
       (append
        (mapcar
         (lambda (preset)
           (let ((label (if (<= preset 0)
                            "Off"
                          (jetpacs-screentime-format-duration
                           (* preset 60000)))))
             (jetpacs-chip
              label
              :selected (jetpacs-bool (= current-min preset))
              :on-tap (jetpacs-action save-verb
                                      :args (list :minutes preset)))))
         presets)
        (list :spacing 6 :run-spacing 6)))
      (jetpacs-text-input
       field-id
       :label "Custom limit (minutes, 0 = Off)"
       :value (number-to-string (max 0 current-min))
       :keyboard "number"
       :single-line t
       :on-submit save-action
       :hide-keyboard-on-submit t)
      (jetpacs-row
       (jetpacs-spacer :weight 1)
       (jetpacs-button "Cancel" (jetpacs-dialog-dismiss) :variant "text")
       (jetpacs-spacer :width 8)
       (jetpacs-button "Save" save-action))
      :spacing 10)
     :params params)))

(defun jetpacs-screentime--parse-nonneg-minutes (args fields field-key)
  "Extract a non-negative integer minute value from ARGS or FIELDS' FIELD-KEY."
  (let ((direct (plist-get args :minutes))
        (raw (plist-get fields field-key)))
    (cond
     ((and (integerp direct) (>= direct 0)) direct)
     ((and (stringp raw)
           (string-match-p "\\`[0-9]+\\'" (string-trim raw)))
      (string-to-number (string-trim raw)))
     (t nil))))

(defun jetpacs-screentime--app-options ()
  "Build `jetpacs-enum-option' choices for total screen time + installed apps."
  (let* ((installed (plist-get jetpacs-screentime--state :installed-apps))
         (usage-apps (plist-get jetpacs-screentime--state :apps))
         (seen (make-hash-table :test #'equal))
         options)
    (dolist (app (append installed usage-apps))
      (let ((pkg (plist-get app :package))
            (label (plist-get app :label)))
        (when (and (stringp pkg)
                   (not (string-empty-p pkg))
                   (not (gethash pkg seen)))
          (puthash pkg t seen)
          (push (list :package pkg
                      :label (if (and (stringp label)
                                      (not (string-empty-p label)))
                                 label
                               pkg))
                options))))
    (setq options (jetpacs-screentime--sort-installed-apps options))
    (cons (jetpacs-enum-option "All Screen Time (Daily Total)" "__all__")
          (mapcar (lambda (app)
                    (let ((pkg (plist-get app :package))
                          (label (plist-get app :label)))
                      (jetpacs-enum-option
                       (if (equal label pkg)
                           pkg
                         (format "%s (%s)" label pkg))
                       pkg)))
                  options))))

(defun jetpacs-screentime--show-new-habit-dialog (params)
  "Open the New Habit Goal dialog populated with installed apps for PARAMS."
  (let* ((options (jetpacs-screentime--app-options))
         (save-action
          (jetpacs-action
           "jetpacs.screentime.create-habit"
           :capture-fields '("screentime-habit-target"
                             "screentime-habit-minutes"
                             "screentime-habit-launches"
                             "screentime-habit-title"))))
    (jetpacs-settings-show-dialog
     "jetpacs-screentime-new-habit"
     (jetpacs-column
      (jetpacs-text "New Screen-Time Habit Goal" :style "title")
      (jetpacs-text
       "Choose overall screen time or any installed app, then set a max daily duration and/or max daily opens budget. Qualifying habits are marked DONE automatically."
       :style "caption")
      (jetpacs-dropdown
       "screentime-habit-target"
       options
       :label "Target App or Total"
       :value "__all__")
      (jetpacs-text-input
       "screentime-habit-minutes"
       :label "Max daily minutes (0 = no time limit)"
       :value "30"
       :keyboard "number"
       :single-line t)
      (jetpacs-text-input
       "screentime-habit-launches"
       :label "Max daily opens (0 = no open limit)"
       :value "0"
       :keyboard "number"
       :single-line t)
      (jetpacs-text-input
       "screentime-habit-title"
       :label "Custom habit title (optional)"
       :value ""
       :single-line t
       :on-submit save-action
       :hide-keyboard-on-submit t)
      (jetpacs-row
       (jetpacs-spacer :weight 1)
       (jetpacs-button "Cancel" (jetpacs-dialog-dismiss) :variant "text")
       (jetpacs-spacer :width 8)
       (jetpacs-button "Create Habit" save-action))
      :spacing 10)
     :params params)))

;;;; Action handlers

(defun jetpacs-screentime--cycle-next (current choices)
  "Return the element after CURRENT in CHOICES, wrapping around."
  (let ((tail (cdr (member current choices))))
    (if tail (car tail) (car choices))))

(defun jetpacs-screentime--on-set-scope (args params)
  "Switch the card's active review rollup scope (`:scope' in ARGS)."
  (let ((scope (plist-get args :scope))
        (surface (plist-get params :surface)))
    (if (not (and (stringp scope)
                  (assoc scope jetpacs-screentime--review-scopes)))
        'rejected
      (setq jetpacs-screentime--state
            (plist-put (copy-sequence jetpacs-screentime--state)
                       :review-scope scope))
      (ignore-errors (jetpacs-screentime--recompute-rollups))
      (when surface (jetpacs-buffer-defer-view-refresh surface))
      'accepted)))

(defun jetpacs-screentime--on-refresh (_args params)
  "Refresh screen-time metrics, auto-sync habits, and re-render PARAMS."
  (let ((surface (plist-get params :surface)))
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-screentime-refresh
        (lambda (state)
          (jetpacs-shell-notify
           (format "Screen time today: %s"
                   (jetpacs-screentime-format-duration
                    (plist-get state :total-ms)))
           surface))
        surface)))
    'accepted))

(defun jetpacs-screentime--on-edit-daily (_args params)
  "Open the interactive Daily Alert threshold dialog."
  (if (null (jetpacs-client))
      'rejected
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-screentime--show-threshold-dialog
        "jetpacs-screentime-daily-edit"
        "Daily Screen-Time Alert"
        "Receive a reminder when your cumulative daily screen time reaches this threshold (0 turns the alert off)."
        "screentime-daily-minutes"
        (or jetpacs-screentime-daily-limit-minutes 0)
        jetpacs-screentime--daily-presets
        "jetpacs.screentime.save-daily-limit"
        params)))
    'accepted))

(defun jetpacs-screentime--on-save-daily (args params)
  "Save the edited Daily Alert threshold from ARGS or captured PARAMS."
  (let* ((fields (plist-get params :fields))
         (minutes (jetpacs-screentime--parse-nonneg-minutes
                   args fields :screentime-daily-minutes))
         (surface (jetpacs-screentime--dialog-surface params)))
    (if (or (null minutes) (> minutes 1440))
        (progn
          (jetpacs-toast "Enter a daily limit between 0 and 1440 minutes")
          'rejected)
      (setq jetpacs-screentime-daily-limit-minutes minutes)
      (ignore-errors
        (jetpacs-settings-save-variable
         'jetpacs-screentime-daily-limit-minutes minutes))
      (jetpacs-settings-dialog-close)
      (jetpacs-shell-notify
       (if (zerop minutes)
           "Daily screen-time alert turned off"
         (format "Daily screen-time alert set to %s"
                 (jetpacs-screentime-format-duration (* minutes 60000))))
       surface)
      (jetpacs-flow-continue
       (lambda () (jetpacs-screentime-refresh nil surface)))
      (when surface (jetpacs-buffer-defer-view-refresh surface))
      'accepted)))

(defun jetpacs-screentime--on-edit-session (_args params)
  "Open the interactive Session Break threshold dialog."
  (if (null (jetpacs-client))
      'rejected
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-screentime--show-threshold-dialog
        "jetpacs-screentime-session-edit"
        "Continuous Session Break"
        "Receive a break reminder after your phone stays unlocked continuously for this many minutes (0 turns the reminder off)."
        "screentime-session-minutes"
        (or jetpacs-screentime-session-limit-minutes 0)
        jetpacs-screentime--session-presets
        "jetpacs.screentime.save-session-limit"
        params)))
    'accepted))

(defun jetpacs-screentime--on-save-session (args params)
  "Save the edited Session Break threshold from ARGS or captured PARAMS."
  (let* ((fields (plist-get params :fields))
         (minutes (jetpacs-screentime--parse-nonneg-minutes
                   args fields :screentime-session-minutes))
         (surface (jetpacs-screentime--dialog-surface params)))
    (if (or (null minutes) (> minutes 1440))
        (progn
          (jetpacs-toast "Enter a session limit between 0 and 1440 minutes")
          'rejected)
      (setq jetpacs-screentime-session-limit-minutes minutes)
      (ignore-errors
        (jetpacs-settings-save-variable
         'jetpacs-screentime-session-limit-minutes minutes))
      (jetpacs-settings-dialog-close)
      (jetpacs-shell-notify
       (if (zerop minutes)
           "Session break reminder turned off"
         (format "Session break reminder set to %dm" minutes))
       surface)
      (jetpacs-flow-continue
       (lambda () (jetpacs-screentime-refresh nil surface)))
      (when surface (jetpacs-buffer-defer-view-refresh surface))
      'accepted)))

(defun jetpacs-screentime--on-new-habit (_args params)
  "Fetch installed apps if needed and open the New Habit Goal dialog."
  (if (null (jetpacs-client))
      'rejected
    (jetpacs-flow-continue
     (lambda ()
       (if (plist-get jetpacs-screentime--state :installed-apps)
           (jetpacs-screentime--show-new-habit-dialog params)
         (jetpacs-screentime-fetch-installed-apps
          (lambda (_apps)
            (jetpacs-screentime--show-new-habit-dialog params))))))
    'accepted))

(defun jetpacs-screentime--label-for-package (package)
  "Look up the human-readable label for PACKAGE in cached app lists."
  (and (stringp package)
       (or (plist-get
            (cl-find package
                     (plist-get jetpacs-screentime--state :installed-apps)
                     :key (lambda (a) (plist-get a :package))
                     :test #'equal)
            :label)
           (plist-get
            (cl-find package
                     (plist-get jetpacs-screentime--state :apps)
                     :key (lambda (a) (plist-get a :package))
                     :test #'equal)
            :label)
           package)))

(defun jetpacs-screentime--on-create-habit (args params)
  "Create a `:STYLE: habit' heading from the New Habit Goal dialog fields."
  (let* ((fields (plist-get params :fields))
         (target (or (plist-get fields :screentime-habit-target)
                     (plist-get args :package)
                     "__all__"))
         (minutes (or (jetpacs-screentime--parse-nonneg-minutes
                       args fields :screentime-habit-minutes)
                      0))
         (launches (or (let ((direct (plist-get args :launches)))
                         (if (and (integerp direct) (>= direct 0))
                             direct
                           (jetpacs-screentime--parse-nonneg-minutes
                            nil fields :screentime-habit-launches)))
                       0))
         (title (or (plist-get fields :screentime-habit-title)
                    (plist-get args :title)))
         (surface (jetpacs-screentime--dialog-surface params)))
    (if (or (and (<= minutes 0) (<= launches 0))
            (> minutes 1440)
            (> launches 1000))
        (progn
          (jetpacs-toast
           "Set max daily minutes (1-1440) and/or max daily opens (1-1000)")
          'rejected)
      (condition-case err
          (let* ((pkg (and (stringp target)
                           (not (equal target "__all__"))
                           target))
                 (label (and pkg (jetpacs-screentime--label-for-package pkg)))
                 (path (jetpacs-screentime-create-habit-entry
                        minutes pkg label title launches)))
            (jetpacs-settings-dialog-close)
            (jetpacs-shell-notify
             (format "Saved habit goal in %s" (file-name-nondirectory path))
             surface)
            (when surface (jetpacs-buffer-defer-view-refresh surface))
            'accepted)
        (error
         (message "jetpacs-screentime: habit creation failed: %s"
                  (jetpacs-error-label err))
         (jetpacs-toast "Could not save habit goal")
         'rejected)))))

(defun jetpacs-screentime--on-cycle-daily (_args params)
  "Cycle `jetpacs-screentime-daily-limit-minutes' and re-arm reminders."
  (setq jetpacs-screentime-daily-limit-minutes
        (jetpacs-screentime--cycle-next
         jetpacs-screentime-daily-limit-minutes
         jetpacs-screentime--daily-presets))
  (let ((surface (plist-get params :surface)))
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-screentime-refresh nil surface)))
    (when surface (jetpacs-buffer-defer-view-refresh surface))
    'accepted))

(defun jetpacs-screentime--on-cycle-session (_args params)
  "Cycle `jetpacs-screentime-session-limit-minutes' and re-arm reminders."
  (setq jetpacs-screentime-session-limit-minutes
        (jetpacs-screentime--cycle-next
         jetpacs-screentime-session-limit-minutes
         jetpacs-screentime--session-presets))
  (let ((surface (plist-get params :surface)))
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-screentime-refresh nil surface)))
    (when surface (jetpacs-buffer-defer-view-refresh surface))
    'accepted))

(defun jetpacs-screentime--on-toggle-mode (_args params)
  "Toggle `jetpacs-screentime-prefer-fallback' and refresh screen time."
  (setq jetpacs-screentime-prefer-fallback
        (not jetpacs-screentime-prefer-fallback))
  (let ((surface (plist-get params :surface)))
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-screentime-refresh nil surface)))
    (when surface (jetpacs-buffer-defer-view-refresh surface))
    'accepted))

(defun jetpacs-screentime--on-open-access (_args params)
  "Open Android's Usage Access settings panel via `settings.open'."
  (let ((client (jetpacs-client))
        (surface (plist-get params :surface)))
    (if (not (and client (jetpacs-granted-p "capabilities" client)))
        'rejected
      (jetpacs-flow-continue
       (lambda ()
         (ebp-client-capability-invoke
          client "settings.open"
          :args '(:panel "usage-access")
          :callback
          (lambda (_res err)
            (when err
              (jetpacs-shell-notify "Could not open Usage Access settings"
                                    surface))))))
      'accepted)))

(defun jetpacs-screentime--show-week-start-dialog (params)
  "Open the First Day of the Week configuration dialog for PARAMS."
  (let ((current (jetpacs-screentime-effective-week-start)))
    (jetpacs-settings-show-dialog
     "jetpacs-screentime-week-start"
     (jetpacs-column
      (jetpacs-text "First Day of the Week" :style "title")
      (jetpacs-text
       "Choose the day your weeks start on for `~/org/logs/<YYYY>/weekly.org' reviews, Calendar, and Org Agenda."
       :style "caption")
      (apply
       #'jetpacs-flow-row
       (append
        (mapcar
         (lambda (entry)
           (let ((dow (nth 0 entry))
                 (full (nth 1 entry)))
             (jetpacs-chip
              full
              :selected (jetpacs-bool (= current dow))
              :on-tap (jetpacs-action "jetpacs.screentime.save-week-start"
                                      :args (list :day dow)))))
         jetpacs-screentime--weekdays)
        (list :spacing 6 :run-spacing 6)))
      (jetpacs-row
       (jetpacs-spacer :weight 1)
       (jetpacs-button "Cancel" (jetpacs-dialog-dismiss) :variant "text"))
      :spacing 10)
     :params params)))

(defun jetpacs-screentime--on-edit-week-start (_args params)
  "Open the First Day of the Week configuration dialog."
  (if (null (jetpacs-client))
      'rejected
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-screentime--show-week-start-dialog params)))
    'accepted))

(defun jetpacs-screentime--on-save-week-start (args params)
  "Save the selected first day of the week (`:day' in ARGS) and refresh."
  (let* ((raw (plist-get args :day))
         (dow (cond
               ((and (integerp raw) (<= 0 raw 6)) raw)
               ((and (floatp raw) (= raw (truncate raw))
                     (<= 0 (truncate raw) 6))
                (truncate raw))
               ((and (stringp raw) (string-match-p "\\`[0-6]\\'" (string-trim raw)))
                (string-to-number (string-trim raw)))
               (t nil)))
         (surface (jetpacs-screentime--dialog-surface params)))
    (if (null dow)
        'rejected
      (jetpacs-screentime-set-week-start-day dow)
      (jetpacs-settings-dialog-close)
      (jetpacs-shell-notify
       (format "Weeks now start on %s" (jetpacs-screentime-weekday-name dow))
       surface)
      (when surface (jetpacs-buffer-defer-view-refresh surface))
      'accepted)))

(defun jetpacs-screentime--on-log-org (_args params)
  "Write today's `YYYYMMDD.org' Daily Review and period rollups."
  (let ((surface (plist-get params :surface)))
    (condition-case err
        (let ((path (jetpacs-screentime-log-to-org)))
          (jetpacs-shell-notify
           (format "Recorded reviews in %s" (file-name-nondirectory path))
           surface)
          (when surface (jetpacs-buffer-defer-view-refresh surface))
          'accepted)
      (error
       (message "jetpacs-screentime: log failed: %s"
                (jetpacs-error-label err))
       (jetpacs-shell-notify "Could not write screen-time reviews" surface)
       'rejected))))

(defun jetpacs-screentime--on-open-log (args _params)
  "Ensure the requested log file under `~/org/logs/<YYYY>/' exists and open it."
  (let* ((scope (or (plist-get args :scope)
                    (plist-get jetpacs-screentime--state :review-scope)
                    "daily"))
         (path (jetpacs-screentime-scope-path scope)))
    (unless (file-exists-p path)
      (ignore-errors (jetpacs-screentime-log-to-org)))
    (jetpacs-files-open-document path)))

(defun jetpacs-screentime--on-sync-habits (_args params)
  "Evaluate screen-time habit goals and mark qualifying habits DONE."
  (let ((surface (plist-get params :surface)))
    (condition-case err
        (let* ((counts (jetpacs-screentime-sync-habits))
               (completed (car counts))
               (eligible (cdr counts)))
          (jetpacs-shell-notify
           (cond
            ((> completed 0)
             (format "Marked %d screen-time habit%s DONE"
                     completed (if (= completed 1) "" "s")))
            ((> eligible 0)
             "Screen-time habits already done or above today's budget")
            (t
             (format "Add :%s: to a :STYLE: habit heading"
                     jetpacs-screentime-habit-property)))
           surface)
          (when surface (jetpacs-buffer-defer-view-refresh surface))
          'accepted)
      (error
       (message "jetpacs-screentime: habit sync failed: %s"
                (jetpacs-error-label err))
       'rejected))))

;;;; Lifecycle, midnight automation & registration

(defun jetpacs-screentime--midnight-run ()
  "Run automatic midnight Daily/Weekly/Monthly/Quarterly/Yearly review logging."
  (setq jetpacs-screentime--midnight-timer nil)
  (unless noninteractive
    (ignore-errors (jetpacs-screentime-log-to-org))
    (ignore-errors (jetpacs-screentime-sync-habits))
    (ignore-errors (jetpacs-screentime-refresh))
    (jetpacs-screentime--schedule-midnight)))

(defun jetpacs-screentime--schedule-midnight ()
  "Schedule `jetpacs-screentime--midnight-run' for the next local midnight."
  (when (timerp jetpacs-screentime--midnight-timer)
    (cancel-timer jetpacs-screentime--midnight-timer))
  (setq jetpacs-screentime--midnight-timer
        (run-with-timer (jetpacs-screentime--seconds-until-midnight)
                        nil #'jetpacs-screentime--midnight-run)))

(defun jetpacs-screentime--tick ()
  "Background poll tick updating screen-on state while connected."
  (when (and (not noninteractive) (jetpacs-connected-p))
    (ignore-errors (jetpacs-screentime-refresh))))

(defun jetpacs-screentime--on-ready (_client)
  "Seed screen-time state, week-start sync, installed apps, and timers."
  (unless noninteractive
    (let ((wstart (if (get 'calendar-week-start-day 'saved-value)
                      (mod calendar-week-start-day 7)
                    (jetpacs-screentime-effective-week-start))))
      (setq jetpacs-screentime-week-start-day wstart
            calendar-week-start-day wstart
            org-agenda-start-on-weekday wstart))
    (when (timerp jetpacs-screentime--timer)
      (cancel-timer jetpacs-screentime--timer))
    (setq jetpacs-screentime--timer
          (run-with-timer 5 60 #'jetpacs-screentime--tick))
    (jetpacs-screentime--schedule-midnight)
    (ignore-errors (jetpacs-screentime-fetch-installed-apps))
    (ignore-errors (jetpacs-screentime-refresh))))

(with-jetpacs-owner jetpacs-screentime-action-owner
  (jetpacs-defaction "jetpacs.screentime.refresh"
                     #'jetpacs-screentime--on-refresh
                     :any-surface t
                     :doc "Refresh today's screen-time statistics and threshold reminders")
  (jetpacs-defaction "jetpacs.screentime.set-scope"
                     #'jetpacs-screentime--on-set-scope
                     :any-surface t
                     :doc "Switch between Daily, Weekly, Monthly, Quarterly, and Yearly review rollups")
  (jetpacs-defaction "jetpacs.screentime.edit-daily-limit"
                     #'jetpacs-screentime--on-edit-daily
                     :any-surface t
                     :doc "Open the interactive Daily Alert threshold editor dialog")
  (jetpacs-defaction "jetpacs.screentime.save-daily-limit"
                     #'jetpacs-screentime--on-save-daily
                     :any-surface t
                     :doc "Save the Daily Alert threshold from its editor dialog")
  (jetpacs-defaction "jetpacs.screentime.edit-session-limit"
                     #'jetpacs-screentime--on-edit-session
                     :any-surface t
                     :doc "Open the interactive Session Break threshold editor dialog")
  (jetpacs-defaction "jetpacs.screentime.save-session-limit"
                     #'jetpacs-screentime--on-save-session
                     :any-surface t
                     :doc "Save the Session Break threshold from its editor dialog")
  (jetpacs-defaction "jetpacs.screentime.new-habit"
                     #'jetpacs-screentime--on-new-habit
                     :any-surface t
                     :doc "Open the New Screen-Time Habit Goal dialog populated with installed apps")
  (jetpacs-defaction "jetpacs.screentime.create-habit"
                     #'jetpacs-screentime--on-create-habit
                     :any-surface t
                     :doc "Create or update an Org habit heading from the New Habit Goal dialog")
  (jetpacs-defaction "jetpacs.screentime.cycle-daily-limit"
                     #'jetpacs-screentime--on-cycle-daily
                     :any-surface t
                     :doc "Cycle the daily screen-time reminder threshold")
  (jetpacs-defaction "jetpacs.screentime.cycle-session-limit"
                     #'jetpacs-screentime--on-cycle-session
                     :any-surface t
                     :doc "Cycle the continuous-session screen-time break threshold")
  (jetpacs-defaction "jetpacs.screentime.edit-week-start"
                     #'jetpacs-screentime--on-edit-week-start
                     :any-surface t
                     :doc "Open the First Day of the Week configuration dialog")
  (jetpacs-defaction "jetpacs.screentime.save-week-start"
                     #'jetpacs-screentime--on-save-week-start
                     :any-surface t
                     :doc "Save the configured first day of the week (0=Sun..6=Sat)")
  (jetpacs-defaction "jetpacs.screentime.toggle-mode"
                     #'jetpacs-screentime--on-toggle-mode
                     :any-surface t
                     :doc "Toggle between UsageStatsManager and permissionless screen-on tracking")
  (jetpacs-defaction "jetpacs.screentime.open-access"
                     #'jetpacs-screentime--on-open-access
                     :any-surface t
                     :doc "Open Android's Usage Access settings screen")
  (jetpacs-defaction "jetpacs.screentime.log-org"
                     #'jetpacs-screentime--on-log-org
                     :any-surface t
                     :doc "Record Daily Review and Weekly/Monthly/Quarterly/Yearly rollups in Org")
  (jetpacs-defaction "jetpacs.screentime.open-log"
                     #'jetpacs-screentime--on-open-log
                     :any-surface t
                     :doc "Open screentime.org in the Files document host")
  (jetpacs-defaction "jetpacs.screentime.sync-habits"
                     #'jetpacs-screentime--on-sync-habits
                     :any-surface t
                     :doc "Evaluate screen-time habit budgets and mark qualifying habits DONE"))

(add-hook 'jetpacs-ready-functions #'jetpacs-screentime--on-ready)

(defun jetpacs-screentime-reset ()
  "Reset screen-time state and cancel any active background or midnight timer."
  (when (timerp jetpacs-screentime--timer)
    (cancel-timer jetpacs-screentime--timer))
  (when (timerp jetpacs-screentime--midnight-timer)
    (cancel-timer jetpacs-screentime--midnight-timer))
  (setq jetpacs-screentime--timer nil
        jetpacs-screentime--midnight-timer nil
        jetpacs-screentime--records-cache nil
        jetpacs-screentime--state (jetpacs-screentime--initial-state))
  nil)

(add-hook 'jetpacs-reset-functions #'jetpacs-screentime-reset)

(defun jetpacs-screentime-unload-function ()
  "Unload hygiene for `jetpacs-screentime'."
  (jetpacs-screentime-reset)
  (remove-hook 'jetpacs-ready-functions #'jetpacs-screentime--on-ready)
  (remove-hook 'jetpacs-reset-functions #'jetpacs-screentime-reset)
  (dolist (verb '("jetpacs.screentime.refresh"
                  "jetpacs.screentime.set-scope"
                  "jetpacs.screentime.edit-daily-limit"
                  "jetpacs.screentime.save-daily-limit"
                  "jetpacs.screentime.edit-session-limit"
                  "jetpacs.screentime.save-session-limit"
                  "jetpacs.screentime.new-habit"
                  "jetpacs.screentime.create-habit"
                  "jetpacs.screentime.cycle-daily-limit"
                  "jetpacs.screentime.cycle-session-limit"
                  "jetpacs.screentime.edit-week-start"
                  "jetpacs.screentime.save-week-start"
                  "jetpacs.screentime.toggle-mode"
                  "jetpacs.screentime.open-access"
                  "jetpacs.screentime.log-org"
                  "jetpacs.screentime.open-log"
                  "jetpacs.screentime.sync-habits"))
    (jetpacs-undefaction verb))
  nil)

(provide 'jetpacs-screentime)
;;; jetpacs-screentime.el ends here
