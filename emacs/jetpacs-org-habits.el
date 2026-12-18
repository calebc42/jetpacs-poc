;;; jetpacs-org-habits.el --- The habits screen (JA-5) -*- lexical-binding: t; -*-

;;; Commentary:

;; org-habit's consistency graph as a phone screen (poc 1696-1895
;; rebuilt).  The desktop shows the graph only inside an agenda; the
;; phone has no agenda, so the habits get their own chrome surface —
;; owner `jetpacs.org', the base-owned-screen precedent (`jetpacs.clip').
;;
;; Data comes from org-habit itself (`org-habit-parse-todo',
;; `org-habit-build-graph') over a window sized to a phone width:
;; `jetpacs-org-habit-preceding-days' + today +
;; `jetpacs-org-habit-following-days' cells, colors resolved from the
;; graph's own faces through the base color machinery so user
;; `org-habit-*-face' customization flows through.  A broken habit (a
;; `:STYLE: habit' heading whose repeater rots) passes `org-is-habit-p'
;; but makes `org-habit-parse-todo' SIGNAL — it is skipped, never
;; fatal.  The file walk derives from `ebp-org-agenda-files' and
;; NEVER calls `org-agenda-files' or `org-map-entries' with the
;; `agenda' scope — the raw walk stats remote names inside the socket
;; filter (JA-4 audit P1-7) and a missing file drives
;; `read-char-exclusive' (P1-5); a grep-pinned test keeps it that way.
;;
;; The strip is ONE canvas node (long histories serialize and pan as
;; one image, the poc's call), its ops spent against `max_canvas_ops'
;; (A2) — a refused spend drops the strip, never the push.  DONE rides
;; a durable descriptor (queue + ttl + per-habit dedupe: marking a
;; habit done must survive a tunnel) through
;; `ebp-org-toggle-todo', whose inline log-note flush writes the
;; `- State "DONE"' line `org-habit-done-dates' counts; the `++'
;; catch-up path can PROMPT (`org-auto-repeat-maybe', JA-4 audit P1-6,
;; open) — the handler catches `inhibited-interaction' and answers a
;; loud `rejected' instead of wedging.  Refs cross the wire as D-4
;; tokens, set "habits", replace-swept per build.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org)
(require 'org-clock)
(require 'org-duration)
(require 'org-habit)
(require 'ebp-org)
(require 'jetpacs-org)                  ; NOT the engine: the shim, for its load
                                        ; effect — it registers the engine's token
                                        ; sweep on `jetpacs-teardown-functions'
(require 'jetpacs-widgets)
(require 'jetpacs-surfaces)
(require 'jetpacs-buffer)
(require 'jetpacs-shell)
(require 'jetpacs-chrome)
(require 'jetpacs-navigate)
(require 'jetpacs-org-save)
(require 'jetpacs-reminders)
(require 'jetpacs-notifications)
(require 'jetpacs-settings)
(require 'jetpacs-screentime)
(require 'jetpacs-automations)

;; Soft-coupled fallback (the files precedent): the button renders
;; only when the launcher is loaded AND the S8 drawer seam is not.
(declare-function jetpacs-launcher-button "jetpacs-launcher")
(declare-function jetpacs-material3-chronometer "jetpacs-material3"
                  (base &rest args))

(defconst jetpacs-org-habits-owner "jetpacs.org"
  "The owner whose surface hosts the habits screen.")

(defcustom jetpacs-org-habit-preceding-days 21
  "History days in the strip.  Deliberately independent of
`org-habit-preceding-days' — the phone fits fewer cells."
  :type 'integer :group 'jetpacs-org)

(defcustom jetpacs-org-habit-following-days 7
  "Future days in the strip."
  :type 'integer :group 'jetpacs-org)

(defcustom jetpacs-org-habits-default-file "habits.org"
  "Default Org file inside `org-directory' for newly created habits."
  :type 'string :group 'jetpacs-org)

(defvar jetpacs-org-habits--timer nil
  "Active practice session timer plist `(:end TIME :title S :minutes M :ref R)'.")

(defvar jetpacs-org-habits--stopwatch nil
  "Active stopwatch plist `(:start TIME :ref R :title S :unit U)'.")

(defconst jetpacs-org-habits--metric-options
  '(("Check-off only (no number)" . "")
    ("Reps / Count (sum daily sets + PR)" . "reps")
    ("Duration in sec (stopwatch + PR)" . "duration")
    ("Measurement / Weight (latest + trend)" . "value"))
  "Quantitative metric modes offered in the New Habit dialog.")

(defconst jetpacs-org-habits--repeater-options
  '(("Every day (.+1d)" . ".+1d")
    ("Every other day (.+2d)" . ".+2d")
    ("Twice a week — every 3 days (.+3d)" . ".+3d")
    ("Every 4 days (.+4d)" . ".+4d")
    ("Once a week (.+1w)" . ".+1w")
    ("Fixed weekly day (+1w)" . "+1w"))
  "Repeater choices offered in the New Habit dialog.")

(defun jetpacs-org-habits--timer-active-p (&optional ref)
  "Non-nil when a habit practice countdown is active (optionally matching REF)."
  (and jetpacs-org-habits--timer
       (time-less-p nil (plist-get jetpacs-org-habits--timer :end))
       (or (null ref)
           (equal ref (plist-get jetpacs-org-habits--timer :ref)))))

(defun jetpacs-org-habits--parse-positive-int (raw)
  "Parse RAW string into a positive integer, or nil."
  (when (and (stringp raw) (string-match-p "\\`[0-9]+\\'" (string-trim raw)))
    (let ((n (string-to-number (string-trim raw))))
      (and (> n 0) n))))

(defun jetpacs-org-habits--parse-choices (raw)
  "Parse `:HABIT_CHOICES:' string RAW (`\"Cold | Warm\"') into distinct labels."
  (when (and (stringp raw) (not (string-blank-p raw)))
    (let (out)
      (dolist (part (split-string raw "[|,]" t "[ \t\r\n]+"))
        (when (and (not (string-empty-p part)) (<= (length part) 24))
          (cl-pushnew part out :test #'equal)))
      (nreverse out))))

(defun jetpacs-org-habits--parse-reminder-times (raw)
  "Parse `:REMINDER_TIMES:' string RAW into normalized `HH:MM' strings."
  (when (and (stringp raw) (not (string-blank-p raw)))
    (let (times)
      (dolist (tok (split-string raw "[ ,;|]+" t))
        (let ((hm (jetpacs-org-habits--normalize-clock tok)))
          (when (and (stringp hm) (not (member hm times)))
            (push hm times))))
      (nreverse times))))

(defun jetpacs-org-habits--today-iso (&optional now)
  "Return today's `YYYY-MM-DD' string (from `org-today' unless NOW is given)."
  (if now
      (format-time-string "%Y-%m-%d" now)
    (format-time-string "%Y-%m-%d" (org-time-from-absolute (org-today)))))

(defun jetpacs-org-habits--stopwatch-active-p (&optional ref)
  "Non-nil when a habit stopwatch is running (optionally matching REF)."
  (and jetpacs-org-habits--stopwatch
       (or (null ref)
           (equal ref (plist-get jetpacs-org-habits--stopwatch :ref)))))

(defun jetpacs-org-habits--effective-metric (unit raw-metric)
  "Resolve metric kind (`\"duration\"', `\"reps\"', `\"value\"', or nil)."
  (let ((u (and (stringp unit) (string-trim unit)))
        (m (and (stringp raw-metric) (downcase (string-trim raw-metric)))))
    (when (and u (not (string-empty-p u)))
      (cond
       ((member m '("duration" "reps" "value")) m)
       ((member (downcase u) '("sec" "s" "secs" "seconds")) "duration")
       ((member (downcase u) '("lbs" "lb" "kg" "kgs")) "value")
       (t "reps")))))

(defun jetpacs-org-habits--format-number (n &optional decimals)
  "Format number N cleanly without trailing `.0' unless DECIMALS requests 1dp."
  (cond
   ((null n) "")
   ((and (not decimals) (= n (truncate n)))
    (number-to-string (truncate n)))
   (t
    (let ((s (format "%.1f" (float n))))
      (if (and (not decimals) (string-suffix-p ".0" s))
          (substring s 0 (- (length s) 2))
        s)))))

(defun jetpacs-org-habits--format-qty (n unit &optional metric)
  "Format numeric N with UNIT (adding `Xm Ys' hint for >=60s durations)."
  (let ((base (format "%s %s"
                      (jetpacs-org-habits--format-number
                       n (equal metric "value"))
                      unit)))
    (if (and (equal metric "duration") (>= n 60)
             (member (downcase unit) '("sec" "s" "secs" "seconds")))
        (let* ((tot (round n))
               (m (/ tot 60))
               (s (% tot 60)))
          (format "%s (%dm %02ds)" base m s))
      base)))

(defun jetpacs-org-habits--parse-note-number (note)
  "Extract leading positive number (integer or decimal) from NOTE, or nil."
  (when (and (stringp note)
             (string-match "\\`\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\b"
                           (string-trim note)))
    (let ((val (string-to-number (match-string 1 (string-trim note)))))
      (and (> val 0) val))))

(defun jetpacs-org-habits--scan-logbook (choices &optional today-iso)
  "Scan current heading's DONE state entries for TODAY-ISO, CHOICES, and metrics.
Bounded strictly to the current heading's own body (before any subheading).
Returns plist with `:today-count', `:today-choice', `:choice-counts',
`:today-values', and `:dated-values' (newest-first `(DATE . NUM)' pairs)."
  (let* ((today (or today-iso (jetpacs-org-habits--today-iso)))
         (bound (save-excursion (outline-next-heading) (point)))
         (today-count 0)
         (today-choice nil)
         (today-values nil)
         (dated-values nil)
         (counts (mapcar (lambda (c) (cons c 0)) choices))
         (state-re
          (concat "^[ \t]*-[ \t]+State[ \t]+\"DONE\"[ \t]+from[ \t]+\"[^\"]*\""
                  "[ \t]+\\[\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)[^]\n]*\\]"
                  "\\(?:[ \t]*\\\\\\\\\n[ \t]*\\([^\n]+\\)\\)?")))
    (save-excursion
      (while (re-search-forward state-re bound t)
        (let* ((d (match-string-no-properties 1))
               (raw-note (match-string-no-properties 2))
               (note (and raw-note (string-trim raw-note)))
               (num (jetpacs-org-habits--parse-note-number note))
               (matched-choice
                (and note choices
                     (cl-find-if (lambda (c) (string-equal-ignore-case c note))
                                 choices))))
          (when (equal d today)
            (cl-incf today-count)
            (when num (push num today-values))
            (when (and matched-choice (null today-choice))
              (setq today-choice matched-choice)))
          (when num
            (push (cons d num) dated-values))
          (when matched-choice
            (cl-incf (cdr (assoc matched-choice counts)))))))
    (list :today-count today-count
          :today-choice today-choice
          :choice-counts counts
          ;; Reverse so newest (first in LOGBOOK) stays first.
          :today-values (nreverse today-values)
          :dated-values (nreverse dated-values))))

(defun jetpacs-org-habits--daily-aggregates (dated-values metric)
  "Collapse newest-first DATED-VALUES `(DATE . NUM)' into per-day values."
  (let (days)
    (dolist (pair dated-values)
      (let* ((d (car pair))
             (v (cdr pair))
             (cell (assoc d days)))
        (if (null cell)
            (push (list d v) days)
          (setcdr cell (append (cdr cell) (list v))))))
    ;; `days' was pushed, so reverse back to newest-day-first.
    (mapcar
     (lambda (entry)
       (let ((vals (cdr entry)))
         (cons (car entry)
               (pcase metric
                 ("reps" (apply #'+ vals))
                 ("duration" (apply #'max vals))
                 (_ (car vals))))))
     (nreverse days))))

(defun jetpacs-org-habits--metric-stats (unit metric today-values dated-values)
  "Compute today's display string, last seed, and summary line for UNIT/METRIC."
  (when (and unit metric)
    (let* ((daily (jetpacs-org-habits--daily-aggregates dated-values metric))
           (today-agg
            (when today-values
              (pcase metric
                ("reps" (apply #'+ today-values))
                ("duration" (apply #'max today-values))
                (_ (car today-values)))))
           (today-sets (length today-values))
           (today-label
            (when today-agg
              (if (and (> today-sets 1) (not (equal metric "value")))
                  (format "%s · %d sets"
                          (jetpacs-org-habits--format-qty today-agg unit metric)
                          today-sets)
                (jetpacs-org-habits--format-qty today-agg unit metric))))
           (last-raw (and dated-values (cdar dated-values)))
           (recent7 (seq-take daily 7))
           (avg7 (when recent7
                   (/ (float (cl-loop for (_ . v) in recent7 sum v))
                      (length recent7))))
           (summary
            (when daily
              (if (equal metric "value")
                  (let* ((latest (cdar daily))
                         (prev (and (cdr daily) (cdadr daily)))
                         (delta (and prev (- latest prev))))
                    (string-join
                     (delq nil
                           (list
                            (format "Latest: %s"
                                    (jetpacs-org-habits--format-qty
                                     latest unit metric))
                            (when delta
                              (format "Δ %s%s %s"
                                      (if (>= delta 0) "+" "")
                                      (jetpacs-org-habits--format-number delta t)
                                      unit))
                            (when (> (length recent7) 1)
                              (format "7d avg: %s %s"
                                      (jetpacs-org-habits--format-number avg7 t)
                                      unit))))
                     " · "))
                (let ((best (cl-loop for (_ . v) in daily maximize v))
                      (latest (cdar daily)))
                  (string-join
                   (delq nil
                         (list
                          (format "Best: %s"
                                  (jetpacs-org-habits--format-qty
                                   best unit metric))
                          (when (> (length recent7) 1)
                            (format "7d avg: %s %s"
                                    (jetpacs-org-habits--format-number avg7)
                                    unit))
                          (format "Last: %s %s"
                                  (jetpacs-org-habits--format-number latest)
                                  unit)))
                   " · "))))))
      (list :today-label today-label
            :best-value (when (and daily (not (equal metric "value")))
                          (cl-loop for (_ . v) in daily maximize v))
            :last-seed (and last-raw
                            (jetpacs-org-habits--format-number
                             last-raw (equal metric "value")))
            :summary summary))))

(defun jetpacs-org-habits--choice-summary (choices counts)
  "Format tally summary for CHOICES from COUNTS alist, or nil when all zero."
  (when choices
    (let ((total (cl-loop for (_ . n) in counts sum n)))
      (when (> total 0)
        (let* ((parts (mapcar (lambda (c)
                                (format "%d %s"
                                        (or (cdr (assoc c counts)) 0) c))
                              choices))
               (first-choice (car choices))
               (first-count (or (cdr (assoc first-choice counts)) 0))
               (pct (round (* 100.0 (/ (float first-count) total)))))
          (format "%s (%d%% %s)"
                  (string-join parts " · ") pct first-choice))))))

(defconst jetpacs-org-habits--reminder-presets
  (list
   '(:schema-version 1
     :id "jetpacs:org.habit-reminder"
     :owner "jetpacs.org.habits"
     :kind "reminder"
     :label "Daily Habit Time Reminder"
     :channel "reminders"
     :category "reminder"
     :title "{{title}}"
     :body "{{time}} · {{target_summary}}"
     :sample-vars (("title" . "Morning Mobility")
                   ("time" . "07:30")
                   ("target" . "1")
                   ("target_summary" . "Habit reminder")))
   '(:schema-version 1
     :id "jetpacs:org.habit-timer"
     :owner "jetpacs.org.habits"
     :kind "reminder"
     :label "Habit Session Timer Complete"
     :channel "reminders"
     :category "alarm"
     :title "Habit session complete"
     :body "{{title}} ({{minutes}}m)"
     :sample-vars (("title" . "Meditation")
                   ("minutes" . "20"))))
  "Canonical `jetpacs-notifications' presets for Org Habits reminders.")

(dolist (preset jetpacs-org-habits--reminder-presets)
  (jetpacs-notifications-register-preset preset))

(defun jetpacs-org-habits--habit-time-reminders (&optional now)
  "Project 24h device reminders from `:REMINDER_TIMES:' on habit headings."
  (let* ((now-time (or now (current-time)))
         (now-sec (float-time now-time))
         (horizon-sec (* 24 3600))
         (today-iso (format-time-string "%Y-%m-%d" now-time))
         (tomorrow-iso (format-time-string "%Y-%m-%d"
                                           (time-add now-time 86400)))
         reminders)
    (dolist (file (ebp-org-agenda-files))
      (when (and (stringp file) (file-readable-p file))
        (with-current-buffer (find-file-noselect file t)
          (unless (derived-mode-p 'org-mode) (org-mode))
          (org-with-wide-buffer
           (org-map-entries
            (lambda ()
              (when (org-is-habit-p)
                (when-let* ((times (jetpacs-org-habits--parse-reminder-times
                                    (org-entry-get (point) "REMINDER_TIMES"))))
                  (let* ((title (or (nth 4 (org-heading-components)) "Habit"))
                         (target (or (jetpacs-org-habits--parse-positive-int
                                      (org-entry-get (point) "DAILY_TARGET"))
                                     1))
                         (log (jetpacs-org-habits--scan-logbook nil today-iso))
                         (done-today (plist-get log :today-count))
                         (pos (point)))
                    (dolist (day-spec (list (cons today-iso (< done-today target))
                                            (cons tomorrow-iso t)))
                      (when (cdr day-spec)
                        (let ((day (car day-spec)))
                          (dolist (hm times)
                            (let ((ev-sec (float-time
                                           (org-time-string-to-time
                                            (concat day " " hm)))))
                              (when (and (> ev-sec now-sec)
                                         (< (- ev-sec now-sec) horizon-sec))
                                (let* ((ident (format "%s:%d:%sT%s"
                                                      file pos day hm))
                                       (summary (if (> target 1)
                                                    (format "%dx/day habit" target)
                                                  "Habit reminder"))
                                       (compiled
                                        (jetpacs-notifications-compile-reminder
                                         "jetpacs:org.habit-reminder"
                                         :reminder-id
                                         (format "jetpacs.org.hrem-%s"
                                                 (substring (sha1 ident) 0 12))
                                         :at-ms (truncate (* 1000 ev-sec))
                                         :vars (list :title title
                                                     :time hm
                                                     :target target
                                                     :target_summary summary))))
                                  (when compiled
                                    (push compiled reminders)))))))))))))
            nil 'file)))))
    (nreverse reminders)))

(defun jetpacs-org-habits--reminders (&optional now)
  "Projected EBP reminder set for habit timers and multi-time daily habits."
  (append
   (when (jetpacs-org-habits--timer-active-p)
     (when-let* ((timer-rem
                  (jetpacs-notifications-compile-reminder
                   "jetpacs:org.habit-timer"
                   :reminder-id "jetpacs.org.habit-timer"
                   :at-ms (truncate
                           (* 1000
                              (float-time (plist-get jetpacs-org-habits--timer :end))))
                   :vars (list :title (plist-get jetpacs-org-habits--timer :title)
                               :minutes (plist-get jetpacs-org-habits--timer :minutes)))))
       (list timer-rem)))
   (ignore-errors (jetpacs-org-habits--habit-time-reminders now))))

(defun jetpacs-org-habits--effort-minutes (raw)
  "Parse Org Effort string RAW into positive whole minutes, or nil."
  (when (and (stringp raw) (not (string-blank-p raw)))
    (let ((mins (ignore-errors (org-duration-to-minutes (string-trim raw)))))
      (and (numberp mins) (> mins 0) (round mins)))))

(defun jetpacs-org-habits--repeater-words (rep)
  "Format repeater cookie REP as concise human words."
  (if (and (stringp rep)
           (string-match "\\`\\([.+]+\\)\\([0-9]+\\)\\([hdwmy]\\)\\'" rep))
      (let ((n (match-string 2 rep))
            (u (match-string 3 rep)))
        (if (and (equal n "1") (equal u "d"))
            "daily"
          (format "every %s%s" n u)))
    rep))

(defun jetpacs-org-habits--schedule-summary
    (sched effort-min &optional daily-target rem-times)
  "Return a concise schedule/reminder/duration caption."
  (let* ((parsed (and (stringp sched) (ebp-org-ts-parse sched)))
         (date (plist-get parsed :date))
         (time (plist-get parsed :time))
         (times-label
          (cond
           (rem-times (format "⏰ %s" (string-join rem-times ", ")))
           (time (format "⏰ %s" time))))
         (rep (jetpacs-org-habits--repeater-words
               (plist-get parsed :repeater)))
         (parts (delq nil
                      (list (and date (format "Due %s" date))
                            times-label
                            rep
                            (and daily-target (> daily-target 1)
                                 (format "%dx/day" daily-target))
                            (and effort-min (format "%dm session" effort-min))))))
    (when parts
      (string-join parts " · "))))

;;;; Data

(defun jetpacs-org-habits--face-hex (face)
  "FACE's background as wire hex, or nil when unresolvable."
  (let ((face (if (consp face) (car face) face)))
    (when face
      (jetpacs-buffer--color-hex
       (face-attribute face :background nil t)))))

(defun jetpacs-org-habits--graph (habit)
  "HABIT's consistency cells: a list of (:glyph CHAR :color HEX)."
  (let* ((now (current-time))
         (graph (org-habit-build-graph
                 habit
                 (time-subtract
                  now (days-to-time jetpacs-org-habit-preceding-days))
                 now
                 (time-add
                  now (days-to-time jetpacs-org-habit-following-days)))))
    (cl-loop for i from 0 below (length graph)
             collect (list :glyph (aref graph i)
                           :color (jetpacs-org-habits--face-hex
                                   (get-text-property i 'face graph))))))

(defun jetpacs-org-habits--collect ()
  "Every habit across the LOCAL agenda files, memoised.
Each item: (:ref R :title S :todo K :done-today BOOL :cells CELLS)."
  (ebp-org-with-cache 'habits "all"
    (let (out)
      (dolist (file (ebp-org-agenda-files))
        (when (and (stringp file) (file-readable-p file))
          (with-current-buffer (find-file-noselect file t)
            (unless (derived-mode-p 'org-mode) (org-mode))
            (org-with-wide-buffer
             (org-map-entries
              (lambda ()
                (when (org-is-habit-p)
                  ;; ignore-errors at BOTH levels: one rotten habit is
                  ;; skipped, never fatal to the screen.
                  (when-let* ((habit (ignore-errors
                                       (org-habit-parse-todo)))
                              (cells (ignore-errors
                                       (jetpacs-org-habits--graph habit))))
                    (let* ((comps (org-heading-components))
                           (effort (org-entry-get (point) "Effort"))
                           (effort-min
                            (jetpacs-org-habits--effort-minutes effort))
                           (daily-target
                            (or (jetpacs-org-habits--parse-positive-int
                                 (org-entry-get (point) "DAILY_TARGET"))
                                1))
                           (choices
                            (jetpacs-org-habits--parse-choices
                             (org-entry-get (point) "HABIT_CHOICES")))
                           (unit
                            (when-let* ((u (org-entry-get (point) "HABIT_UNIT"))
                                        (tu (string-trim u))
                                        ((not (string-empty-p tu))))
                              tu))
                           (metric
                            (jetpacs-org-habits--effective-metric
                             unit (org-entry-get (point) "HABIT_METRIC")))
                           (rem-times
                            (jetpacs-org-habits--parse-reminder-times
                             (org-entry-get (point) "REMINDER_TIMES")))
                           (log (jetpacs-org-habits--scan-logbook choices))
                           (mstats
                            (jetpacs-org-habits--metric-stats
                             unit metric
                             (plist-get log :today-values)
                             (plist-get log :dated-values)))
                           (log-today-count (plist-get log :today-count))
                           (any-done-today
                            (or (> log-today-count 0)
                                (and (memq (org-today)
                                           (org-habit-done-dates habit))
                                     t)))
                           (done-count
                            (if (and (= log-today-count 0) any-done-today)
                                1
                              log-today-count))
                           (done-today (>= done-count daily-target))
                           (sched (org-entry-get (point) "SCHEDULED")))
                      (push (list :ref (ebp-org-ref-at-point)
                                  :title (or (nth 4 comps) "")
                                  :todo (nth 2 comps)
                                  :effort-minutes effort-min
                                  :daily-target daily-target
                                  :done-count done-count
                                  :choices choices
                                  :today-choice (plist-get log :today-choice)
                                  :choice-summary
                                  (jetpacs-org-habits--choice-summary
                                   choices (plist-get log :choice-counts))
                                  :unit unit
                                  :metric metric
                                  :today-metric-label
                                  (plist-get mstats :today-label)
                                  :best-value
                                  (plist-get mstats :best-value)
                                  :metric-summary
                                  (plist-get mstats :summary)
                                  :schedule-summary
                                  (jetpacs-org-habits--schedule-summary
                                   sched effort-min daily-target rem-times)
                                  :screentime-goal
                                  (jetpacs-screentime-habit-goal-spec)
                                  :done-today done-today
                                  :cells cells)
                            out))))))))))
      (nreverse out))))

;;;; Rendering

(cl-defun jetpacs-org-habits--strip (cells &key (cell-width 6) (height 12)
                                           (gap 2))
  "CELLS as ONE canvas of filled rects, or nil when nothing renders.
Ops are spent against the A2 `max_canvas_ops' aggregate; a refused
spend (or a batch session whose faces resolve no colors) drops the
strip rather than the push.  No corner radius — SPEC 17.5's `rect'
has none."
  (let ((ops (delq nil
                   (cl-loop for c in cells and i from 0
                            collect
                            (when-let* ((color (plist-get c :color)))
                              (jetpacs-canvas-rect
                               (* i (+ cell-width gap)) 0
                               cell-width height
                               :fill color))))))
    (when (and ops
               (jetpacs-node-advertised-p "canvas")
               (jetpacs-buffer-spend-limit :max_canvas_ops (length ops)))
      (jetpacs-canvas (* (length cells) (+ cell-width gap)) height ops))))

(cl-defun jetpacs-org-habits--chronometer
    (base &key count-down style color duration-ms ring label desc target)
  "Render a Companion-ticked `material3.chronometer' or Core fallback."
  (if (and (fboundp 'jetpacs-material3-chronometer)
           (jetpacs-node-advertised-p "material3.chronometer" (or target :app)))
      (jetpacs-material3-chronometer
       base
       :count-down (and count-down (jetpacs-bool count-down))
       :style (or style "title")
       :color (or color "primary")
       :duration-ms duration-ms
       :ring (and ring (jetpacs-bool ring))
       :label label
       :content-description desc)
    (jetpacs-text (or label "Running…")
                  :style (if (equal style "display") "headline" (or style "label"))
                  :color (or color "primary"))))

(defun jetpacs-org-habits--card (item token &optional embedded)
  "One habit card: title, optional timer/choices/multi-count, strip, summary.
When EMBEDDED is non-nil (e.g. inside a Review screen), omit the
raw-buffer `:on-tap' so card taps stay inside the host screen."
  (let* ((effort-min (plist-get item :effort-minutes))
         (daily-target (or (plist-get item :daily-target) 1))
         (done-count (or (plist-get item :done-count) 0))
         (choices (plist-get item :choices))
         (today-choice (plist-get item :today-choice))
         (unit (plist-get item :unit))
         (metric (plist-get item :metric))
         (today-metric-label (plist-get item :today-metric-label))
         (done-today (plist-get item :done-today))
         (stopwatch-here (jetpacs-org-habits--stopwatch-active-p
                          (plist-get item :ref)))
         (timer-here (jetpacs-org-habits--timer-active-p
                      (plist-get item :ref))))
    (jetpacs-with-attrs
     (jetpacs-card
      (jetpacs-column
       (apply #'jetpacs-row
              (append
               (list (jetpacs-with-attrs
                      (jetpacs-text
                       (if (and (> daily-target 1) (not done-today))
                           (format "%s (%d/%d)"
                                   (jetpacs-scalar-text (plist-get item :title))
                                   done-count daily-target)
                         (jetpacs-scalar-text (plist-get item :title)))
                       :style "label")
                      :weight 1))
               (when (equal metric "duration")
                 (if stopwatch-here
                     (list
                      (jetpacs-org-habits--chronometer
                       (plist-get jetpacs-org-habits--stopwatch :start)
                       :style "title"
                       :color "primary"
                       :desc "Elapsed")
                      (jetpacs-icon-button
                       "open_in_full"
                       (jetpacs-action "jetpacs.org.habit.stopwatch"
                                       :args (list :token token :mode "sheet"))
                       :content-description "Open full stopwatch")
                      (jetpacs-button
                       "Stop & Log"
                       (jetpacs-action "jetpacs.org.habit.stopwatch"
                                       :args (list :token token :mode "stop"))
                       :icon "timer_off" :variant "filled"))
                   (list
                    (jetpacs-button
                     "Timer"
                     (jetpacs-action "jetpacs.org.habit.stopwatch"
                                     :args (list :token token))
                     :icon "timer" :variant "outlined"))))
               (when (and (not done-today) effort-min (not (equal metric "duration")))
                 (if timer-here
                     (list
                      (jetpacs-org-habits--chronometer
                       (plist-get jetpacs-org-habits--timer :end)
                       :count-down t
                       :style "title"
                       :color "primary"
                       :desc "Remaining")
                      (jetpacs-button
                       "Stop"
                       (jetpacs-action "jetpacs.org.habit.timer-stop")
                       :icon "timer_off" :variant "outlined"))
                   (list
                    (jetpacs-button
                     (format "%dm" effort-min)
                     (jetpacs-action "jetpacs.org.habit.timer"
                                     :args (list :token token))
                     :icon "timer" :variant "outlined"))))
               (cond
                ((and done-today unit)
                 (list
                  (jetpacs-text
                   (if today-metric-label
                       (format "Done ✓ (%s)" today-metric-label)
                     "Done ✓")
                   :style "caption")
                  (jetpacs-button
                   (if (equal metric "value") "Log" "+ Set")
                   (jetpacs-action "jetpacs.org.habit.log"
                                   :args (list :token token))
                   :variant "text")))
                (unit
                 (list
                  (jetpacs-button
                   (format "Log %s" unit)
                   (jetpacs-action "jetpacs.org.habit.log"
                                   :args (list :token token))
                   :variant "tonal")))
                (done-today
                 (list
                  (jetpacs-text
                   (cond
                    (today-choice (format "Done ✓ (%s)" today-choice))
                    ((> daily-target 1)
                     (format "Done ✓ (%d/%d)" done-count daily-target))
                    (t "Done ✓"))
                   :style "caption")))
                (choices
                 (cl-loop for choice in choices
                          for idx from 0
                          collect
                          (jetpacs-button
                           choice
                           (jetpacs-action
                            "jetpacs.org.habit.done"
                            :args (list :token token :choice choice)
                            :when-offline "queue"
                            :ttl-s 43200
                            :dedupe (format "hd-%s-%d-%s"
                                            token done-count
                                            (jetpacs-wire-id "c" choice)))
                           :variant (if (= idx 0) "tonal" "outlined"))))
                ((> daily-target 1)
                 (list
                  (jetpacs-button
                   (format "Done (%d/%d)" (1+ done-count) daily-target)
                   (jetpacs-action "jetpacs.org.habit.done"
                                   :args (list :token token)
                                   :when-offline "queue"
                                   :ttl-s 43200
                                   :dedupe (format "hd-%s-%d"
                                                   token (1+ done-count)))
                   :variant "tonal")))
                (t
                 (list (jetpacs-button
                        "Done"
                        (jetpacs-action "jetpacs.org.habit.done"
                                        :args (list :token token)
                                        :when-offline "queue"
                                        :ttl-s 43200
                                        :dedupe (concat "hd-" token))
                        :variant "tonal"))))
               (list :align "center" :spacing 8)))
       (or (jetpacs-org-habits--strip (plist-get item :cells))
           (jetpacs-divider))
       (when-let* ((sched-sum (plist-get item :schedule-summary)))
         (jetpacs-text sched-sum :style "caption" :color "outline"))
       (when-let* ((metric-sum (plist-get item :metric-summary)))
         (jetpacs-text metric-sum :style "caption" :color "primary"))
       (when-let* ((choice-sum (plist-get item :choice-summary)))
         (jetpacs-text (format "History: %s" choice-sum)
                       :style "caption" :color "primary"))
       (when-let* ((goal (plist-get item :screentime-goal)))
         (let* ((goal-min (if (consp goal) (plist-get goal :minutes) goal))
                (goal-launches (and (consp goal) (plist-get goal :launches)))
                (label (and (consp goal) (plist-get goal :label)))
                (parts
                 (delq nil
                       (list
                        (and (integerp goal-min) (> goal-min 0)
                             (format "<= %s"
                                     (jetpacs-screentime-format-duration
                                      (* goal-min 60000))))
                        (and (integerp goal-launches) (> goal-launches 0)
                             (format "<= %d open%s"
                                     goal-launches
                                     (if (= goal-launches 1) "" "s")))))))
           (when parts
             (jetpacs-text
              (if label
                  (format "%s · Goal: %s" label (string-join parts " · "))
                (format "Screen-time goal: %s" (string-join parts " · ")))
              :style "caption" :color "primary"))))
       (when-let* ((todo (plist-get item :todo)))
         (unless embedded
           (jetpacs-text (jetpacs-scalar-text todo) :style "caption"))))
      :on-tap (unless embedded
                (jetpacs-action "jetpacs.org.habit.open"
                                :args (list :token token))))
     :key (jetpacs-wire-id "habit" token))))

(defun jetpacs-org-habits--screen (back)
  "Builder for the habits root screen."
  (let* ((items (jetpacs-org-habits--collect))
         (tokens (and items
                      (ebp-org-ref-tokens
                       (mapcar (lambda (i) (plist-get i :ref)) items)
                       :set "habits" :owner jetpacs-org-habits-owner)))
         (screentime (and (fboundp 'jetpacs-screentime-card)
                          (jetpacs-screentime-card))))
    (jetpacs-chrome-screen
     "Habits"
     (apply #'jetpacs-lazy-column
            (append
             (when screentime (list screentime))
             (if (null items)
                 (list (jetpacs-empty-state
                        :icon "repeat" :title "No habits"
                        :caption "Create a habit with an optional reminder and session timer."
                        :action-label "New Habit"
                        :on-tap (jetpacs-action "jetpacs.org.habit.new")))
               (cl-mapcar #'jetpacs-org-habits--card items tokens))
             (list :spacing 8)))
     :back back
     :fab (jetpacs-button "New Habit"
                          (jetpacs-action "jetpacs.org.habit.new")
                          :icon "add" :variant "filled")
     ;; The launcher button YIELDS to the S8 drawer: seam installed →
     ;; the composed host drawer carries the Apps row the button
     ;; duplicated; apps-less session → the button is this screen's
     ;; only path to the switcher.  Read at BUILD time.
     :actions (when (and (featurep 'jetpacs-launcher)
                         (null jetpacs-chrome-drawer-function))
                (list (jetpacs-launcher-button))))))

;;;; The verbs (owner-scoped: the habits surface is theirs alone)

(defun jetpacs-org-habits--post-done-adjust (ref choice &optional raw-note)
  "Attach optional CHOICE or RAW-NOTE to latest DONE log and keep schedule.
Returns `(DONE-COUNT . DAILY-TARGET)' when heading metadata was inspected."
  (let ((m (ignore-errors (ebp-org-resolve-ref ref))))
    (when (markerp m)
      (unwind-protect
          (with-current-buffer (marker-buffer m)
            (org-with-wide-buffer
             (goto-char m)
             (org-back-to-heading t)
             (let* ((bound (save-excursion (outline-next-heading) (point)))
                    (choices (jetpacs-org-habits--parse-choices
                              (org-entry-get (point) "HABIT_CHOICES")))
                    (valid-choice
                     (and (stringp choice)
                          (cl-find-if
                           (lambda (c) (string-equal-ignore-case c choice))
                           choices)))
                    (note-to-insert
                     (or (and (stringp raw-note)
                              (not (string-empty-p raw-note))
                              raw-note)
                         valid-choice))
                    (daily-target
                     (or (jetpacs-org-habits--parse-positive-int
                          (org-entry-get (point) "DAILY_TARGET"))
                         1))
                    (mutated nil))
               (when note-to-insert
                 (save-excursion
                   (when (re-search-forward
                          (concat "^[ \t]*-[ \t]+State[ \t]+\"DONE\"[ \t]+"
                                  "from[ \t]+\"[^\"]*\"[ \t]+\\[[^]\n]+\\]$")
                          bound t)
                     (goto-char (match-end 0))
                     (insert " \\\\\n  " note-to-insert)
                     (setq mutated t))))
               (let* ((log (jetpacs-org-habits--scan-logbook choices))
                      (today-count (plist-get log :today-count)))
                 (when (< today-count daily-target)
                   (when-let* ((sched (org-entry-get (point) "SCHEDULED"))
                               (parsed (ebp-org-ts-parse sched))
                               (today (jetpacs-org-habits--today-iso))
                               (kept (ebp-org-ts-compose
                                      (list :date today
                                            :time (plist-get parsed :time)
                                            :end (plist-get parsed :end)
                                            :repeater (plist-get parsed :repeater)
                                            :warning (plist-get parsed :warning)))))
                     (ebp-org-set-planning-stamp ref 'habits "SCHEDULED" kept)
                     (setq mutated t)))
                 (when mutated
                   (ignore-errors (jetpacs-org-save-policy (current-buffer)))
                   (ebp-org-cache-invalidate))
                 (cons today-count daily-target)))))
        (set-marker m nil)))))

(defun jetpacs-org-habits--record-metric-value (ref raw-val)
  "Validate RAW-VAL against REF's `:HABIT_UNIT:' and log a DONE entry.
Returns formatted note string (e.g. `\"45 sec\"' or `\"178.4 lbs\"'), or
signals a `user-error'."
  (let* ((num (cond
               ((numberp raw-val) (and (> raw-val 0) raw-val))
               ((stringp raw-val)
                (jetpacs-org-habits--parse-note-number raw-val))))
         unit metric)
    (unless num
      (user-error "Enter a positive number"))
    (let ((m (ebp-org-resolve-ref ref)))
      (unwind-protect
          (with-current-buffer (marker-buffer m)
            (org-with-wide-buffer
             (goto-char m)
             (org-back-to-heading t)
             (setq unit (or (org-entry-get (point) "HABIT_UNIT") "reps")
                   metric (jetpacs-org-habits--effective-metric
                           unit (org-entry-get (point) "HABIT_METRIC")))))
        (set-marker m nil)))
    (setq unit (string-trim unit))
    (let ((note (format "%s %s"
                        (jetpacs-org-habits--format-number
                         num (equal metric "value"))
                        unit)))
      (when (jetpacs-org-habits--stopwatch-active-p ref)
        (setq jetpacs-org-habits--stopwatch nil))
      (ebp-org-toggle-todo ref 'habits "DONE")
      (jetpacs-org-habits--post-done-adjust ref nil note)
      (jetpacs-reminders-schedule-sync jetpacs-org-habits-owner)
      (ignore-errors (jetpacs-reminders-schedule-sync "org-mode"))
      note)))

(defun jetpacs-org-habits--show-log-dialog (token ref params &optional seed-val)
  "Open the numeric entry dialog for quantitative habit REF (TOKEN)."
  (let ((m (ebp-org-resolve-ref ref))
        title unit metric last-seed)
    (unwind-protect
        (with-current-buffer (marker-buffer m)
          (org-with-wide-buffer
           (goto-char m)
           (org-back-to-heading t)
           (setq title (or (nth 4 (org-heading-components)) "Habit")
                 unit (string-trim (or (org-entry-get (point) "HABIT_UNIT")
                                       "reps"))
                 metric (jetpacs-org-habits--effective-metric
                         unit (org-entry-get (point) "HABIT_METRIC")))
           (let* ((log (jetpacs-org-habits--scan-logbook nil))
                  (stats (jetpacs-org-habits--metric-stats
                          unit metric
                          (plist-get log :today-values)
                          (plist-get log :dated-values))))
             (setq last-seed (plist-get stats :last-seed)))))
      (set-marker m nil))
    (let* ((initial (or seed-val last-seed ""))
           (save-action
            (jetpacs-action "jetpacs.org.habit.log-save"
                            :args (list :token token)
                            :capture-fields '("habit-log-value"))))
      (jetpacs-settings-show-dialog
       "jetpacs-habits-log"
       (jetpacs-column
        (jetpacs-text (format "Log %s" title) :style "title")
        (jetpacs-text
         (cond
          (seed-val (format "Stopwatch measured %s %s — adjust if needed and save."
                            seed-val unit))
          (last-seed (format "Previous entry: %s %s" last-seed unit))
          (t (format "Enter %s to record in :LOGBOOK:." unit)))
         :style "caption")
        (jetpacs-text-input
         "habit-log-value"
         :label (format "Amount (%s)" unit)
         :value initial
         :keyboard (if (equal metric "value") "decimal" "number")
         :single-line t
         :autofocus t
         :on-submit save-action
         :hide-keyboard-on-submit t)
        (jetpacs-row
         (jetpacs-spacer :weight 1)
         (jetpacs-button "Cancel" (jetpacs-dialog-dismiss) :variant "text")
         (jetpacs-spacer :width 8)
         (jetpacs-button "Save" save-action))
        :spacing 10)
       :params params))))

(defun jetpacs-org-habits--on-log (args params)
  "Open the numeric logging dialog for ARGS' `:token'."
  (let ((token (plist-get args :token)))
    (cond
     ((not (stringp token)) 'rejected)
     ((jetpacs-event-stale-p params) 'stale)
     ((null (jetpacs-client)) 'rejected)
     (t
      (let ((ref (ebp-org-token-ref token :owner jetpacs-org-habits-owner)))
        (if (null ref)
            'stale
          (jetpacs-flow-continue
           (lambda ()
             (jetpacs-org-habits--show-log-dialog token ref params)))
          'accepted))))))

(defun jetpacs-org-habits--show-stopwatch-dialog (token ref params)
  "Present the big live-ticking Stopwatch dial sheet for duration habit REF."
  (when (and (jetpacs-client) (jetpacs-org-habits--stopwatch-active-p ref))
    (let* ((sw jetpacs-org-habits--stopwatch)
           (start (plist-get sw :start))
           (title (or (plist-get sw :title) "Stopwatch"))
           (unit (or (plist-get sw :unit) "sec"))
           (best (plist-get sw :best))
           (in-prep (time-less-p nil start))
           (ring-ms (* 1000 (max 10 (round (or best 60)))))
           (sub (cond
                 (in-prep "Get in position — starts at 0:00!")
                 (best (format "PR target: %s"
                               (jetpacs-org-habits--format-qty
                                best unit "duration")))
                 (t "Counting up live"))))
      (jetpacs-settings-show-dialog
       "jetpacs-habits-stopwatch"
       (jetpacs-column
        (jetpacs-text title :style "title")
        (jetpacs-text
         "Swipe down anytime to keep the stopwatch ticking inline on the card."
         :style "caption" :color "outline")
        (jetpacs-org-habits--chronometer
         start
         :style "display"
         :color "primary"
         :duration-ms ring-ms
         :ring t
         :label sub
         :desc "Elapsed"
         :target :dialog)
        (jetpacs-row
         (jetpacs-with-attrs
          (jetpacs-button
           "5s Prep"
           (jetpacs-action "jetpacs.org.habit.stopwatch"
                           :args (list :token token :mode "prep5"))
           :icon "timer" :variant "tonal")
          :weight 1)
         (jetpacs-with-attrs
          (jetpacs-button
           "Restart"
           (jetpacs-action "jetpacs.org.habit.stopwatch"
                           :args (list :token token :mode "restart"))
           :icon "restart_alt" :variant "outlined")
          :weight 1)
         :spacing 8)
        (jetpacs-row
         (jetpacs-button
          "Cancel"
          (jetpacs-action "jetpacs.org.habit.stopwatch"
                          :args (list :token token :mode "cancel"))
          :variant "text")
         (jetpacs-spacer :weight 1)
         (jetpacs-button
          "Stop & Log"
          (jetpacs-action "jetpacs.org.habit.stopwatch"
                          :args (list :token token :mode "stop"))
          :icon "timer_off" :variant "filled")
         :align "center" :spacing 8)
        :spacing 12)
       :params params
       :style "sheet"))))

(defun jetpacs-org-habits--on-stopwatch (args params)
  "Start, prep, reopen, cancel, or stop the live stopwatch for a duration habit."
  (let* ((token (plist-get args :token))
         (mode (plist-get args :mode))
         (surface (or (plist-get params :surface)
                      (let ((dp (jetpacs-settings-dialog-params)))
                        (if (listp dp) (plist-get dp :surface) dp))
                      (jetpacs-shell-surface-for jetpacs-org-habits-owner))))
    (cond
     ((not (stringp token)) 'rejected)
     ((jetpacs-event-stale-p params) 'stale)
     (t
      (let ((ref (ebp-org-token-ref token :owner jetpacs-org-habits-owner)))
        (if (null ref)
            'stale
          (let ((active-here (jetpacs-org-habits--stopwatch-active-p ref)))
            (cond
             ;; Cancel active stopwatch without logging
             ((equal mode "cancel")
              (setq jetpacs-org-habits--stopwatch nil)
              (jetpacs-settings-dialog-close)
              (jetpacs-shell-notify "Stopwatch cancelled" surface)
              (when (stringp surface) (jetpacs-buffer-defer-refresh surface))
              'accepted)
             ;; Re-open the live stopwatch sheet
             ((equal mode "sheet")
              (if (not (and active-here (jetpacs-client)))
                  'stale
                (jetpacs-flow-continue
                 (lambda ()
                   (jetpacs-org-habits--show-stopwatch-dialog
                    token ref (list :surface surface))))
                'accepted))
             ;; Stop & Log (explicit "stop", or toggle tap when already active)
             ((and active-here (or (null mode) (equal mode "stop")))
              (let* ((start (plist-get jetpacs-org-habits--stopwatch :start))
                     (elapsed (max 1 (round (float-time
                                             (time-subtract nil start)))))
                     (seed (number-to-string elapsed)))
                (setq jetpacs-org-habits--stopwatch nil)
                (if (jetpacs-client)
                    (jetpacs-flow-continue
                     (lambda ()
                       (jetpacs-org-habits--show-log-dialog
                        token ref (list :surface surface) seed)
                       (when (stringp surface)
                         (jetpacs-buffer-defer-refresh surface))))
                  (jetpacs-org-habits--record-metric-value ref elapsed)
                  (when (stringp surface)
                    (jetpacs-buffer-defer-refresh surface)))
                'accepted))
             ;; Start, Restart at 0:00, or Start with 5s Prep lead-in
             (t
              (let ((m (ebp-org-resolve-ref ref))
                    title unit best)
                (unwind-protect
                    (with-current-buffer (marker-buffer m)
                      (org-with-wide-buffer
                       (goto-char m)
                       (org-back-to-heading t)
                       (setq title (or (nth 4 (org-heading-components)) "Habit")
                             unit (string-trim
                                   (or (org-entry-get (point) "HABIT_UNIT")
                                       "sec")))
                       (let* ((log (jetpacs-org-habits--scan-logbook nil))
                              (stats (jetpacs-org-habits--metric-stats
                                      unit "duration"
                                      (plist-get log :today-values)
                                      (plist-get log :dated-values))))
                         (setq best (plist-get stats :best-value)))))
                  (set-marker m nil))
                (let ((start-time (if (equal mode "prep5")
                                      (time-add (current-time) 5)
                                    (current-time))))
                  (setq jetpacs-org-habits--stopwatch
                        (list :start start-time :ref ref
                              :title title :unit unit :best best))
                  (if (jetpacs-client)
                      (jetpacs-flow-continue
                       (lambda ()
                         (jetpacs-org-habits--show-stopwatch-dialog
                          token ref (list :surface surface))
                         (when (stringp surface)
                           (jetpacs-buffer-defer-refresh surface))))
                    (jetpacs-shell-notify
                     (format "Stopwatch started for %s — tap Stop & Log when done"
                             title)
                     surface)
                    (when (stringp surface)
                      (jetpacs-buffer-defer-refresh surface)))
                  'accepted)))))))))))

(defun jetpacs-org-habits-duration-habits ()
  "Return metadata plists for all `:HABIT_METRIC: duration' habits."
  (let (out)
    (dolist (file (ebp-org-agenda-files))
      (when (and (stringp file) (file-readable-p file))
        (with-current-buffer (find-file-noselect file t)
          (unless (derived-mode-p 'org-mode) (org-mode))
          (org-with-wide-buffer
           (org-map-entries
            (lambda ()
              (when (and (org-is-habit-p)
                         (ignore-errors (org-habit-parse-todo)))
                (let* ((unit (when-let* ((u (org-entry-get (point) "HABIT_UNIT"))
                                         (tu (string-trim u))
                                         ((not (string-empty-p tu))))
                               tu))
                       (metric (jetpacs-org-habits--effective-metric
                                unit (org-entry-get (point) "HABIT_METRIC"))))
                  (when (equal metric "duration")
                    (let* ((title (or (nth 4 (org-heading-components)) "Habit"))
                           (log (jetpacs-org-habits--scan-logbook nil))
                           (stats (jetpacs-org-habits--metric-stats
                                   unit metric
                                   (plist-get log :today-values)
                                   (plist-get log :dated-values))))
                      (push (list :title title
                                  :unit unit
                                  :best (plist-get stats :best-value))
                            out))))))
            nil 'file)))))
    (nreverse out)))

(defun jetpacs-org-habits-log-duration-by-title (title seconds)
  "Log positive SECONDS to the duration habit matching TITLE."
  (let (target-ref)
    (dolist (file (ebp-org-agenda-files))
      (when (and (null target-ref) (stringp file) (file-readable-p file))
        (with-current-buffer (find-file-noselect file t)
          (unless (derived-mode-p 'org-mode) (org-mode))
          (org-with-wide-buffer
           (org-map-entries
            (lambda ()
              (when (and (null target-ref)
                         (org-is-habit-p)
                         (string-equal-ignore-case
                          (or (nth 4 (org-heading-components)) "")
                          (string-trim (or title ""))))
                (setq target-ref (ebp-org-ref-at-point))))
            nil 'file)))))
    (unless target-ref
      (user-error "Habit not found: %s" title))
    (jetpacs-org-habits--record-metric-value target-ref seconds)))

(defun jetpacs-org-habits--on-log-save (args params)
  "Save the numeric metric entry from dialog PARAMS or ARGS."
  (let* ((token (plist-get args :token))
         (fields (plist-get params :fields))
         (raw-val (or (plist-get fields :habit-log-value)
                      (plist-get args :value)))
         (surface (or (plist-get params :surface)
                      (jetpacs-settings-dialog-params)
                      (jetpacs-shell-surface-for jetpacs-org-habits-owner))))
    (when (listp surface)
      (setq surface (or (plist-get surface :surface)
                        (jetpacs-shell-surface-for jetpacs-org-habits-owner))))
    (if (not (stringp token))
        'rejected
      (let ((ref (ebp-org-token-ref token :owner jetpacs-org-habits-owner)))
        (if (null ref)
            'stale
          (condition-case err
              (let ((logged (jetpacs-org-habits--record-metric-value
                             ref raw-val)))
                (jetpacs-settings-dialog-close)
                (jetpacs-shell-notify (format "Logged %s" logged) surface)
                (when (stringp surface)
                  (jetpacs-buffer-defer-refresh surface))
                'accepted)
            (ebp-org-unresolved 'stale)
            (ebp-org-refused 'rejected)
            (error
             (jetpacs-toast (error-message-string err))
             'rejected)))))))

(defun jetpacs-org-habits--done (args params)
  "Mark the habit the TOKEN names DONE; SPEC 14.4 status.
The toggle advances the repeater and flushes the `- State' line the
graph counts.  A `++' catch-up can prompt (P1-6, open) — under the
dispatch extent that signals `inhibited-interaction', answered as a
loud `rejected'."
  (let ((token (plist-get args :token))
        (choice (plist-get args :choice)))
    (cond
     ((not (stringp token)) 'rejected)
     ((and choice (not (stringp choice))) 'rejected)
     ((jetpacs-event-stale-p params) 'stale)
     (t
      (let ((ref (ebp-org-token-ref
                  token :owner jetpacs-org-habits-owner)))
        (if (null ref)
            'stale
          (condition-case err
              (progn
                (when (jetpacs-org-habits--timer-active-p ref)
                  (setq jetpacs-org-habits--timer nil)
                  (jetpacs-reminders-schedule-sync jetpacs-org-habits-owner)
                  (when (org-clock-is-active)
                    (ignore-errors (org-clock-out))))
                (ebp-org-toggle-todo ref 'habits "DONE")
                (let ((progress (jetpacs-org-habits--post-done-adjust
                                 ref choice)))
                  (jetpacs-reminders-schedule-sync jetpacs-org-habits-owner)
                  (ignore-errors (jetpacs-reminders-schedule-sync "org-mode"))
                  (jetpacs-shell-notify
                   (cond
                    ((and choice (not (string-empty-p choice)))
                     (format "Logged %s" choice))
                    ((and progress (> (cdr progress) 1))
                     (format "Habit progress: %d/%d today"
                             (car progress) (cdr progress)))
                    (t "Habit done"))
                   (plist-get params :surface)))
                (jetpacs-buffer-defer-refresh (plist-get params :surface))
                'accepted)
            (ebp-org-unresolved 'stale)
            (ebp-org-refused 'rejected)
            (error
             (message "jetpacs-org-habits: done failed: %s"
                      (jetpacs-error-label err))
             (jetpacs-shell-notify "That needs the desktop (a prompt)"
                                   (plist-get params :surface))
             'rejected))))))))

(defun jetpacs-org-habits--open (args params)
  "Drill into the habit's buffer (it renders through the org skin)."
  (let ((token (plist-get args :token)))
    (cond
     ((not (stringp token)) 'rejected)
     ((jetpacs-event-stale-p params) 'stale)
     (t
      (let ((ref (ebp-org-token-ref
                  token :owner jetpacs-org-habits-owner)))
        (if (null ref)
            'stale
          (condition-case nil
              (let ((m (ebp-org-resolve-ref ref)))
                (jetpacs-flow-continue
                 (lambda ()
                   (unwind-protect
                       (jetpacs-navigate-buffer (marker-buffer m))
                     (set-marker m nil))))
                'accepted)
            (ebp-org-unresolved 'stale)
            (ebp-org-refused 'rejected))))))))

(defun jetpacs-org-habits--start-timer (args params)
  "Start a session countdown and Org clock for the habit named by ARGS' token."
  (let ((token (plist-get args :token))
        (surface (plist-get params :surface)))
    (cond
     ((not (stringp token)) 'rejected)
     ((jetpacs-event-stale-p params) 'stale)
     (t
      (let ((ref (ebp-org-token-ref token :owner jetpacs-org-habits-owner)))
        (if (null ref)
            'stale
          (condition-case nil
              (let ((m (ebp-org-resolve-ref ref))
                    title mins)
                (unwind-protect
                    (with-current-buffer (marker-buffer m)
                      (org-with-wide-buffer
                       (goto-char m)
                       (org-back-to-heading t)
                       (setq title (or (nth 4 (org-heading-components)) "Habit")
                             mins (or (jetpacs-org-habits--effort-minutes
                                       (org-entry-get (point) "Effort"))
                                      15))
                       (ignore-errors
                         (org-clock-in)
                         (jetpacs-org-save-policy (current-buffer)))))
                  (set-marker m nil))
                (setq jetpacs-org-habits--timer
                      (list :end (time-add nil (* 60 mins))
                            :title title
                            :minutes mins
                            :ref ref))
                (jetpacs-reminders-schedule-sync jetpacs-org-habits-owner)
                (jetpacs-shell-notify
                 (format "Started %dm timer for %s" mins title) surface)
                (jetpacs-buffer-defer-refresh surface)
                'accepted)
            (ebp-org-unresolved 'stale)
            (ebp-org-refused 'rejected))))))))

(defun jetpacs-org-habits--stop-timer (_args params)
  "Stop any running habit session timer and clock out if active."
  (if (not (jetpacs-org-habits--timer-active-p))
      'stale
    (setq jetpacs-org-habits--timer nil)
    (jetpacs-reminders-schedule-sync jetpacs-org-habits-owner)
    (when (org-clock-is-active)
      (let ((buf (and (markerp org-clock-marker)
                      (marker-buffer org-clock-marker))))
        (ignore-errors (org-clock-out))
        (when (buffer-live-p buf)
          (ignore-errors (jetpacs-org-save-policy buf)))))
    (jetpacs-shell-notify "Habit timer stopped" (plist-get params :surface))
    (jetpacs-buffer-defer-refresh (plist-get params :surface))
    'accepted))

(defun jetpacs-org-habits--target-file ()
  "Return the default `habits.org' path inside `org-directory'."
  (let* ((base (or (and (boundp 'org-directory)
                        (stringp org-directory)
                        (not (string-empty-p org-directory))
                        org-directory)
                   temporary-file-directory))
         (dir (if (file-directory-p base)
                  base
                (file-name-directory base))))
    (expand-file-name (or jetpacs-org-habits-default-file "habits.org") dir)))

(defun jetpacs-org-habits--normalize-clock (raw)
  "Validate optional HH:MM clock string RAW; return `HH:MM', nil, or `:invalid'."
  (let ((trimmed (string-trim (or raw ""))))
    (cond
     ((string-empty-p trimmed) nil)
     ((string-match "\\`\\([0-9]\\{1,2\\}\\):\\([0-9]\\{2\\}\\)\\'" trimmed)
      (let ((h (string-to-number (match-string 1 trimmed)))
            (m (string-to-number (match-string 2 trimmed))))
        (if (and (<= 0 h 23) (<= 0 m 59))
            (format "%02d:%02d" h m)
          :invalid)))
     (t :invalid))))

(defun jetpacs-org-habits--next-occurrence-date (hm &optional now)
  "Return ISO date for HM (`HH:MM' or nil) relative to NOW.
When HM has already passed today, schedule for tomorrow so the reminder
projection immediately arms the next upcoming occurrence."
  (let* ((now (or now (current-time)))
         (today (format-time-string "%Y-%m-%d" now)))
    (if (null hm)
        today
      (let ((candidate (org-time-string-to-time (concat today " " hm))))
        (if (time-less-p now candidate)
            today
          (format-time-string "%Y-%m-%d" (time-add now 86400)))))))

(defun jetpacs-org-habits--known-tags ()
  "Return sorted persistent Org tag strings suitable for tagging a habit."
  (let (tags)
    (dolist (entry (and (boundp 'org-tag-persistent-alist)
                        org-tag-persistent-alist))
      (when (and (consp entry) (stringp (car entry))
                 (not (equal (car entry) "Area"))
                 (not (equal (car entry) "habit"))
                 (string-match-p "\\`[[:alnum:]_@#%]+\\'" (car entry)))
        (cl-pushnew (car entry) tags :test #'equal)))
    (sort tags #'string-lessp)))

(cl-defun jetpacs-org-habits-create-entry
    (title &key (repeater ".+1d") effort-minutes time area file now
           (daily-target 1) choices unit metric)
  "Create a `:STYLE: habit' heading titled TITLE and return the written path.
REPEATER is an Org repeater cookie (default `\".+1d\"').  EFFORT-MINUTES
\(positive integer or nil/0) writes `:Effort:'.  TIME (`\"HH:MM\"', multiple
space-separated `\"HH:MM\"' times, or nil) configures phone reminders.
DAILY-TARGET (> 1) sets `:DAILY_TARGET:' for multi-times-per-day habits,
CHOICES (`\"Cold | Warm\"' or list) sets `:HABIT_CHOICES:', and UNIT/METRIC
set `:HABIT_UNIT:' / `:HABIT_METRIC:' for quantitative tracking."
  (let* ((clean-title (string-trim (or title "")))
         (rep (string-trim (or repeater ".+1d")))
         (raw-times (if (and (stringp time) (not (string-blank-p time)))
                        (split-string time "[ ,;|]+" t)
                      nil))
         (parsed-times (mapcar #'jetpacs-org-habits--normalize-clock raw-times))
         (mins (and (integerp effort-minutes) (> effort-minutes 0)
                    effort-minutes))
         (target (if (and (integerp daily-target) (> daily-target 1))
                     daily-target
                   1))
         (choice-list (if (listp choices)
                          choices
                        (jetpacs-org-habits--parse-choices choices)))
         (clean-unit (and (stringp unit)
                          (not (string-empty-p (string-trim unit)))
                          (string-trim unit)))
         (eff-metric (jetpacs-org-habits--effective-metric clean-unit metric))
         (clean-area (and (stringp area)
                          (not (string-empty-p (string-trim area)))
                          (string-trim area))))
    (when (string-empty-p clean-title)
      (user-error "Habit name cannot be empty"))
    (unless (string-match-p
             "\\`\\(?:\\.\\+\\|\\+\\+\\|\\+\\)[0-9]\\{1,4\\}[hdwmy]\\'" rep)
      (user-error "Invalid repeater cookie: %s" rep))
    (when (memq :invalid parsed-times)
      (user-error "Reminder times must be 24h HH:MM (e.g. 07:30 21:30)"))
    (when (and mins (> mins 1440))
      (user-error "Session duration must be between 0 and 1440 minutes"))
    (when (> target 24)
      (user-error "Daily target must be between 1 and 24"))
    (when (and clean-area
               (not (string-match-p "\\`[[:alnum:]_@#%]+\\'" clean-area)))
      (user-error "Invalid tag name: %s" clean-area))
    (let* ((now-time (or now (current-time)))
           (single-time (and (= (length parsed-times) 1) (= target 1)
                             (car parsed-times)))
           (multi-times (and (or (> (length parsed-times) 1)
                                 (and parsed-times (> target 1)))
                             (delete-dups parsed-times)))
           (sched-date (if single-time
                           (jetpacs-org-habits--next-occurrence-date
                            single-time now-time)
                         (format-time-string "%Y-%m-%d" now-time)))
           (stamp (ebp-org-ts-compose
                   (list :date sched-date :time single-time :repeater rep)))
           (tag-str (if clean-area
                        (format ":%s:habit:" clean-area)
                      ":habit:"))
           (created (format-time-string "[%Y-%m-%d %a %H:%M]" now-time))
           (path (expand-file-name
                  (or file (jetpacs-org-habits--target-file)))))
      (unless stamp
        (user-error "Could not compose habit schedule timestamp"))
      (make-directory (file-name-directory path) t)
      (unless (file-exists-p path)
        (with-temp-file path
          (insert "#+TITLE: Habits\n"
                  (format "#+CREATED: %s\n" created)
                  "#+STARTUP: overview\n\n")))
      (with-current-buffer (find-file-noselect path t)
        (unless (derived-mode-p 'org-mode) (org-mode))
        (org-with-wide-buffer
         (goto-char (point-max))
         (unless (bolp) (insert "\n"))
         (insert (format "* TODO %s %s\n" clean-title tag-str)
                 (format "SCHEDULED: %s\n" stamp)
                 ":PROPERTIES:\n"
                 ":STYLE: habit\n"
                 (if (> target 1)
                     (format ":DAILY_TARGET: %d\n" target)
                   "")
                 (if multi-times
                     (format ":REMINDER_TIMES: %s\n"
                             (string-join multi-times " "))
                   "")
                 (if clean-unit
                     (concat
                      (format ":HABIT_UNIT: %s\n" clean-unit)
                      (format ":HABIT_METRIC: %s\n" eff-metric))
                   "")
                 (if choice-list
                     (format ":HABIT_CHOICES: %s\n"
                             (string-join choice-list " | "))
                   "")
                 (if mins
                     (format ":Effort: %s\n" (org-duration-from-minutes mins))
                   "")
                 (format ":CREATED: %s\n" created)
                 ":END:\n"))
        (let ((inhibit-message t))
          (save-buffer)))
      (let ((true-path (condition-case nil (file-truename path) (error path))))
        (unless (cl-some (lambda (f)
                           (equal true-path
                                  (condition-case nil (file-truename f)
                                    (error f))))
                         (ebp-org-agenda-files))
          (when (and (boundp 'org-agenda-files) (listp org-agenda-files))
            (add-to-list 'org-agenda-files path t))))
      (ebp-org-cache-invalidate)
      (ignore-errors (jetpacs-reminders-schedule-sync jetpacs-org-habits-owner))
      (ignore-errors (jetpacs-reminders-schedule-sync "org-mode"))
      path)))

(defun jetpacs-org-habits--on-new (_args params)
  "Open the general New Habit creation dialog."
  (if (null (jetpacs-client))
      'rejected
    (jetpacs-flow-continue
     (lambda ()
       (let* ((rep-opts
               (mapcar (lambda (pair)
                         (jetpacs-enum-option (car pair) (cdr pair)))
                       jetpacs-org-habits--repeater-options))
              (metric-opts
               (mapcar (lambda (pair)
                         (jetpacs-enum-option (car pair) (cdr pair)))
                       jetpacs-org-habits--metric-options))
              (area-opts
               (cons (jetpacs-enum-option "None" "")
                     (mapcar (lambda (tag) (jetpacs-enum-option tag tag))
                             (jetpacs-org-habits--known-tags))))
              (save-action
               (jetpacs-action
                "jetpacs.org.habit.create"
                :capture-fields '("habit-title" "habit-repeater"
                                  "habit-target" "habit-unit" "habit-metric"
                                  "habit-choices" "habit-minutes"
                                  "habit-time" "habit-area"))))
         (jetpacs-settings-show-dialog
          "jetpacs-habits-new"
          (jetpacs-column
           (jetpacs-text "New Habit" :style "title")
           (jetpacs-text
            "Configure schedule, optional numeric tracking (reps, duration, weight), choices, session timer, and reminder time(s)."
            :style "caption")
           (jetpacs-text-input "habit-title"
                               :label "Habit name"
                               :placeholder "e.g., Deadhang, Daily Weight"
                               :single-line t
                               :autofocus t)
           (jetpacs-dropdown "habit-repeater"
                             rep-opts
                             :label "Frequency"
                             :value ".+1d")
           (jetpacs-text-input "habit-unit"
                               :label "Numeric unit (optional, e.g. sec, reps, lbs)"
                               :value ""
                               :placeholder "Leave blank for check-off habit"
                               :single-line t)
           (jetpacs-dropdown "habit-metric"
                             metric-opts
                             :label "Numeric tracking style"
                             :value "")
           (jetpacs-text-input "habit-target"
                               :label "Times per day (1 = once, 2 = twice/day)"
                               :value "1"
                               :keyboard "number"
                               :single-line t)
           (jetpacs-text-input "habit-choices"
                               :label "Log choices (optional, e.g. Cold | Warm)"
                               :value ""
                               :placeholder "Leave blank for standard Done"
                               :single-line t)
           (jetpacs-text-input "habit-minutes"
                               :label "Session timer in minutes (0 = none)"
                               :value "0"
                               :keyboard "number"
                               :single-line t)
           (jetpacs-text-input "habit-time"
                               :label "Reminder time(s) (24h, e.g. 07:30 21:30)"
                               :value ""
                               :placeholder "07:30 or 07:30 21:30"
                               :single-line t)
           (jetpacs-dropdown "habit-area"
                             area-opts
                             :label "Area / Tag"
                             :value "")
           (jetpacs-row
            (jetpacs-spacer :weight 1)
            (jetpacs-button "Cancel" (jetpacs-dialog-dismiss) :variant "text")
            (jetpacs-spacer :width 8)
            (jetpacs-button "Create Habit" save-action))
           :spacing 10)
          :params params))))
    'accepted))

(defun jetpacs-org-habits--on-create (args params)
  "Create a new `:STYLE: habit' heading from dialog PARAMS or ARGS."
  (let* ((fields (plist-get params :fields))
         (title (or (plist-get fields :habit-title) (plist-get args :title)))
         (repeater (or (plist-get fields :habit-repeater)
                       (plist-get args :repeater)
                       ".+1d"))
         (raw-target (or (plist-get fields :habit-target)
                         (plist-get args :daily-target)
                         "1"))
         (target (cond ((integerp raw-target) raw-target)
                       ((and (stringp raw-target)
                             (string-match-p "\\`[0-9]+\\'"
                                             (string-trim raw-target)))
                        (string-to-number (string-trim raw-target)))
                       ((and (stringp raw-target) (string-blank-p raw-target)) 1)
                       (t -1)))
         (unit (or (plist-get fields :habit-unit) (plist-get args :unit) ""))
         (metric (or (plist-get fields :habit-metric)
                     (plist-get args :metric)
                     ""))
         (choices (or (plist-get fields :habit-choices)
                      (plist-get args :choices)
                      ""))
         (raw-min (or (plist-get fields :habit-minutes)
                      (plist-get args :minutes)
                      "0"))
         (mins (cond ((integerp raw-min) raw-min)
                     ((and (stringp raw-min)
                           (string-match-p "\\`[0-9]+\\'" (string-trim raw-min)))
                      (string-to-number (string-trim raw-min)))
                     ((and (stringp raw-min) (string-blank-p raw-min)) 0)
                     (t -1)))
         (time (or (plist-get fields :habit-time) (plist-get args :time) ""))
         (area (or (plist-get fields :habit-area) (plist-get args :area) ""))
         (surface (or (plist-get params :surface)
                      (jetpacs-settings-dialog-params)
                      (jetpacs-shell-surface-for jetpacs-org-habits-owner))))
    (when (listp surface)
      (setq surface (or (plist-get surface :surface)
                        (jetpacs-shell-surface-for jetpacs-org-habits-owner))))
    (cond
     ((< target 1)
      (jetpacs-toast "Times per day must be at least 1")
      'rejected)
     ((< mins 0)
      (jetpacs-toast "Session duration must be a non-negative number")
      'rejected)
     (t
      (condition-case err
          (let ((path (jetpacs-org-habits-create-entry
                       title
                       :repeater repeater
                       :daily-target target
                       :unit unit
                       :metric metric
                       :choices choices
                       :effort-minutes mins
                       :time time
                       :area area)))
            (jetpacs-settings-dialog-close)
            (jetpacs-shell-notify
             (format "Created habit in %s" (file-name-nondirectory path))
             surface)
            (when (stringp surface)
              (jetpacs-buffer-defer-refresh surface))
            'accepted)
        (error
         (jetpacs-toast (error-message-string err))
         'rejected))))))

(defun jetpacs-org-habits--repeater-interval-days (sched)
  "Extract positive day interval from SCHED's repeater cookie (default 1)."
  (let* ((parsed (and (stringp sched) (ebp-org-ts-parse sched)))
         (rep (plist-get parsed :repeater)))
    (if (and (stringp rep)
             (string-match "\\`[.+]+\\([0-9]+\\)\\([hdwmy]\\)\\'" rep))
        (let ((n (max 1 (string-to-number (match-string 1 rep))))
              (u (match-string 2 rep)))
          (pcase u
            ("h" 1)
            ("d" n)
            ("w" (* n 7))
            ("m" (* n 30))
            ("y" (* n 365))
            (_ 1)))
      1)))

(defun jetpacs-org-habits--scan-logbook-window (start-iso end-iso choices)
  "Scan current heading's DONE entries within `[START-ISO .. END-ISO]'."
  (let* ((bound (save-excursion (outline-next-heading) (point)))
         (checkins 0)
         (day-counts (make-hash-table :test #'equal))
         (dated-values nil)
         (dated-choices nil)
         (counts (mapcar (lambda (c) (cons c 0)) choices))
         (state-re
          (concat "^[ \t]*-[ \t]+State[ \t]+\"DONE\"[ \t]+from[ \t]+\"[^\"]*\""
                  "[ \t]+\\[\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)[^]\n]*\\]"
                  "\\(?:[ \t]*\\\\\\\\\n[ \t]*\\([^\n]+\\)\\)?")))
    (save-excursion
      (while (re-search-forward state-re bound t)
        (let* ((d (match-string-no-properties 1))
               (raw-note (match-string-no-properties 2))
               (note (and raw-note (string-trim raw-note))))
          (when (and (not (string< d start-iso))
                     (not (string< end-iso d)))
            (cl-incf checkins)
            (puthash d (1+ (gethash d day-counts 0)) day-counts)
            (when-let* ((num (jetpacs-org-habits--parse-note-number note)))
              (push (cons d num) dated-values))
            (when-let* ((matched
                         (and note choices
                              (cl-find-if
                               (lambda (c) (string-equal-ignore-case c note))
                               choices))))
              (push (cons d matched) dated-choices)
              (cl-incf (cdr (assoc matched counts))))))))
    (let (active-days)
      (maphash (lambda (d n) (push (cons d n) active-days)) day-counts)
      (list :checkins checkins
            :day-counts active-days
            :dated-values (nreverse dated-values)
            :dated-choices (nreverse dated-choices)
            :choice-counts counts))))

(defun jetpacs-org-habits--format-seconds-total (secs)
  "Format total duration SECS compactly (`45s' or `4m 50s' or `1h 12m')."
  (let ((tot (max 0 (round secs))))
    (cond
     ((< tot 60) (format "%ds" tot))
     ((< tot 3600)
      (let ((m (/ tot 60)) (s (% tot 60)))
        (if (zerop s) (format "%dm" m) (format "%dm %02ds" m s))))
     (t (format "%dh %02dm" (/ tot 3600) (/ (% tot 3600) 60))))))

(defun jetpacs-org-habits-daily-summary (&optional day-iso)
  "Return structured Daily Review data and cards for DAY-ISO (default today).
For today, returns live interactive cards (`:due-cards' and `:done-cards').
For a past DAY-ISO, returns historical recap cards for that civil date."
  (let ((today (jetpacs-org-habits--today-iso)))
    (if (or (null day-iso) (equal day-iso today))
        (let* ((items (jetpacs-org-habits--collect))
               (tokens (and items
                            (ebp-org-ref-tokens
                             (mapcar (lambda (i) (plist-get i :ref)) items)
                             :set "habits" :owner jetpacs-org-habits-owner)))
               due-cards done-cards (completed 0))
          (cl-loop for item in items
                   for tok in tokens
                   for card = (jetpacs-org-habits--card item tok t)
                   do (if (plist-get item :done-today)
                          (progn
                            (cl-incf completed)
                            (push card done-cards))
                        (push card due-cards)))
          (list :total (length items)
                :completed completed
                :due-cards (nreverse due-cards)
                :done-cards (nreverse done-cards)))
      ;; Historical single-day recap.
      (let ((total 0) (completed 0) done-cards due-cards)
        (dolist (file (ebp-org-agenda-files))
          (when (and (stringp file) (file-readable-p file))
            (with-current-buffer (find-file-noselect file t)
              (unless (derived-mode-p 'org-mode) (org-mode))
              (org-with-wide-buffer
               (org-map-entries
                (lambda ()
                  (when (and (org-is-habit-p)
                             (ignore-errors (org-habit-parse-todo)))
                    (cl-incf total)
                    (let* ((title (or (nth 4 (org-heading-components)) "Habit"))
                           (target (or (jetpacs-org-habits--parse-positive-int
                                        (org-entry-get (point) "DAILY_TARGET"))
                                       1))
                           (choices (jetpacs-org-habits--parse-choices
                                     (org-entry-get (point) "HABIT_CHOICES")))
                           (unit (when-let* ((u (org-entry-get (point)
                                                               "HABIT_UNIT"))
                                             (tu (string-trim u))
                                             ((not (string-empty-p tu))))
                                   tu))
                           (metric (jetpacs-org-habits--effective-metric
                                    unit (org-entry-get (point) "HABIT_METRIC")))
                           (log (jetpacs-org-habits--scan-logbook choices day-iso))
                           (cnt (plist-get log :today-count))
                           (choice (plist-get log :today-choice))
                           (mstats (jetpacs-org-habits--metric-stats
                                    unit metric
                                    (plist-get log :today-values)
                                    (plist-get log :dated-values)))
                           (mlabel (plist-get mstats :today-label))
                           (met (>= cnt target))
                           (status-text
                            (cond
                             (mlabel (format "Logged · %s" mlabel))
                             (choice (format "Done · %s" choice))
                             ((> target 1) (format "%d / %d logged" cnt target))
                             (met "Done ✓")
                             ((> cnt 0) (format "%d logged" cnt))
                             (t "Not logged")))
                           (row (jetpacs-with-attrs
                                 (jetpacs-card
                                  (jetpacs-row
                                   (jetpacs-with-attrs
                                    (jetpacs-text title :style "label")
                                    :weight 1)
                                   (jetpacs-text
                                    status-text
                                    :style "caption"
                                    :color (if met "primary" "outline"))
                                   :align "center" :spacing 8))
                                 :key (jetpacs-wire-id
                                       "hday" (format "%s-%d-%s"
                                                      file (point) day-iso)))))
                      (if met
                          (progn
                            (cl-incf completed)
                            (push row done-cards))
                        (push row due-cards)))))
                nil 'file)))))
        (list :total total
              :completed completed
              :past t
              :due-cards (nreverse due-cards)
              :done-cards (nreverse done-cards))))))

(defun jetpacs-org-habits-window-summary (start-iso end-iso &optional today-iso)
  "Compute multi-day habit & fitness rollups over `[START-ISO .. END-ISO]'.
Covers Weekly, Monthly, Quarterly, and Yearly Review windows."
  (let* ((today (or today-iso (jetpacs-org-habits--today-iso)))
         (eff-end (if (string< today end-iso) today end-iso))
         (elapsed-days
          (if (string< eff-end start-iso)
              1
            (max 1 (1+ (- (org-time-string-to-absolute eff-end)
                          (org-time-string-to-absolute start-iso))))))
         (habit-count 0)
         (ratio-sum 0.0)
         (total-checkins 0)
         cards)
    (dolist (file (ebp-org-agenda-files))
      (when (and (stringp file) (file-readable-p file))
        (with-current-buffer (find-file-noselect file t)
          (unless (derived-mode-p 'org-mode) (org-mode))
          (org-with-wide-buffer
           (org-map-entries
            (lambda ()
              (when (and (org-is-habit-p)
                         (ignore-errors (org-habit-parse-todo)))
                (cl-incf habit-count)
                (let* ((title (or (nth 4 (org-heading-components)) "Habit"))
                       (sched (org-entry-get (point) "SCHEDULED"))
                       (rep-days (jetpacs-org-habits--repeater-interval-days
                                  sched))
                       (effort-min (jetpacs-org-habits--effort-minutes
                                    (org-entry-get (point) "Effort")))
                       (target (or (jetpacs-org-habits--parse-positive-int
                                    (org-entry-get (point) "DAILY_TARGET"))
                                   1))
                       (choices (jetpacs-org-habits--parse-choices
                                 (org-entry-get (point) "HABIT_CHOICES")))
                       (unit (when-let* ((u (org-entry-get (point) "HABIT_UNIT"))
                                         (tu (string-trim u))
                                         ((not (string-empty-p tu))))
                               tu))
                       (metric (jetpacs-org-habits--effective-metric
                                unit (org-entry-get (point) "HABIT_METRIC")))
                       (win (jetpacs-org-habits--scan-logbook-window
                             start-iso end-iso choices))
                       (checkins (plist-get win :checkins))
                       (day-counts (plist-get win :day-counts))
                       (any-days (length day-counts))
                       (full-days
                        (cl-count-if (lambda (p) (>= (cdr p) target))
                                     day-counts))
                       (expected-days
                        (min elapsed-days
                             (max 1 (ceiling (/ (float elapsed-days) rep-days)))))
                       (expected-checkins (* expected-days target))
                       (ratio
                        (min 1.0
                             (if (> target 1)
                                 (/ (float checkins) (float expected-checkins))
                               (/ (float any-days) (float expected-days)))))
                       (pct (round (* 100.0 ratio)))
                       (badge
                        (cond
                         ((> target 1)
                          (format "%d/%dx · %d/%dd (%d%%)"
                                  checkins expected-checkins
                                  full-days expected-days pct))
                         ((> rep-days 1)
                          (format "%d / %d sessions (%d%%)"
                                  any-days expected-days pct))
                         (t
                          (format "%d / %d days (%d%%)"
                                  any-days expected-days pct))))
                       (daily-vals
                        (and unit metric
                             (jetpacs-org-habits--daily-aggregates
                              (plist-get win :dated-values) metric)))
                       (detail
                        (cond
                         ((and unit (equal metric "value"))
                          (if (null daily-vals)
                              "No readings in this window"
                            (let* ((chron (reverse daily-vals))
                                   (start-v (cdar chron))
                                   (end-v (cdar daily-vals))
                                   (vals (mapcar #'cdr daily-vals))
                                   (avg (/ (float (apply #'+ vals))
                                           (length vals)))
                                   (min-v (apply #'min vals))
                                   (max-v (apply #'max vals)))
                              (if (= (length daily-vals) 1)
                                  (format "Reading: %s %s"
                                          (jetpacs-org-habits--format-number
                                           end-v t)
                                          unit)
                                (let ((delta (- end-v start-v)))
                                  (format "Start: %s → End: %s %s (Δ %s%s) · Avg: %s · Range: %s–%s"
                                          (jetpacs-org-habits--format-number
                                           start-v t)
                                          (jetpacs-org-habits--format-number
                                           end-v t)
                                          unit
                                          (if (>= delta 0) "+" "")
                                          (jetpacs-org-habits--format-number
                                           delta t)
                                          (jetpacs-org-habits--format-number
                                           avg t)
                                          (jetpacs-org-habits--format-number
                                           min-v t)
                                          (jetpacs-org-habits--format-number
                                           max-v t)))))))
                         ((and unit (equal metric "duration"))
                          (if (null daily-vals)
                              "No sessions in this window"
                            (let* ((vals (mapcar #'cdr daily-vals))
                                   (best (apply #'max vals))
                                   (avg (/ (float (apply #'+ vals))
                                           (length vals)))
                                   (all-sets
                                    (mapcar #'cdr
                                            (plist-get win :dated-values)))
                                   (total-s (apply #'+ all-sets)))
                              (format "Best: %s · Avg: %s %s · Total: %s"
                                      (jetpacs-org-habits--format-qty
                                       best unit "duration")
                                      (jetpacs-org-habits--format-number avg)
                                      unit
                                      (jetpacs-org-habits--format-seconds-total
                                       total-s)))))
                         ((and unit (equal metric "reps"))
                          (if (null daily-vals)
                              "No sets in this window"
                            (let* ((vals (mapcar #'cdr daily-vals))
                                   (tot (apply #'+ vals))
                                   (best (apply #'max vals))
                                   (avg (/ (float tot) (length vals))))
                              (format "Total: %s %s · Best day: %s %s · Avg: %s/day"
                                      (jetpacs-org-habits--format-number tot)
                                      unit
                                      (jetpacs-org-habits--format-number best)
                                      unit
                                      (jetpacs-org-habits--format-number avg)))))
                         (choices
                          (or (jetpacs-org-habits--choice-summary
                               choices (plist-get win :choice-counts))
                              "No completions in this window"))
                         ((and effort-min (> checkins 0))
                          (format "Total practice: %dm across %d session%s"
                                  (* effort-min checkins) checkins
                                  (if (= checkins 1) "" "s")))
                         (t nil))))
                  (setq ratio-sum (+ ratio-sum ratio)
                        total-checkins (+ total-checkins checkins))
                  (push
                   (jetpacs-with-attrs
                    (jetpacs-card
                     (apply
                      #'jetpacs-column
                      (append
                       (list
                        (jetpacs-row
                         (jetpacs-with-attrs
                          (jetpacs-text title :style "label")
                          :weight 1)
                         (jetpacs-text
                          badge :style "caption"
                          :color (if (>= pct 80) "primary" "outline"))
                         :align "center" :spacing 8)
                        (jetpacs-progress :value ratio))
                       (when detail
                         (list
                          (jetpacs-text
                           detail :style "caption"
                           :color (if (> checkins 0) "primary" "outline"))))
                       (list :spacing 6))))
                    :key (jetpacs-wire-id
                          "hwin" (format "%s-%d-%s-%s"
                                         file (point) start-iso end-iso)))
                   cards))))
            nil 'file)))))
    (let* ((avg-ratio (if (> habit-count 0)
                          (/ ratio-sum habit-count)
                        0.0))
           (avg-pct (round (* 100.0 avg-ratio))))
      (list :habit-count habit-count
            :overall-ratio avg-ratio
            :overall-pct avg-pct
            :total-checkins total-checkins
            :elapsed-days elapsed-days
            :cards (nreverse cards)))))

(with-jetpacs-owner jetpacs-org-habits-owner
  (jetpacs-defaction "jetpacs.org.habit.done" #'jetpacs-org-habits--done
                     :any-surface t)
  (jetpacs-defaction "jetpacs.org.habit.open" #'jetpacs-org-habits--open)
  (jetpacs-defaction "jetpacs.org.habit.log" #'jetpacs-org-habits--on-log
                     :any-surface t
                     :doc "Open numeric logging dialog for a quantitative habit")
  (jetpacs-defaction "jetpacs.org.habit.log-save"
                     #'jetpacs-org-habits--on-log-save
                     :any-surface t
                     :doc "Save a quantitative habit entry into :LOGBOOK:")
  (jetpacs-defaction "jetpacs.org.habit.stopwatch"
                     #'jetpacs-org-habits--on-stopwatch
                     :any-surface t
                     :doc "Start or stop live stopwatch for a duration habit")
  (jetpacs-defaction "jetpacs.org.habit.timer" #'jetpacs-org-habits--start-timer
                     :any-surface t
                     :doc "Start the habit's session countdown and Org clock")
  (jetpacs-defaction "jetpacs.org.habit.timer-stop"
                     #'jetpacs-org-habits--stop-timer
                     :any-surface t
                     :doc "Stop the active habit session timer")
  (jetpacs-defaction "jetpacs.org.habit.new" #'jetpacs-org-habits--on-new
                     :any-surface t
                     :doc "Open the New Habit dialog")
  (jetpacs-defaction "jetpacs.org.habit.create" #'jetpacs-org-habits--on-create
                     :any-surface t
                     :doc "Create a repeating Org habit with reminder and timer")
  (jetpacs-reminders-define-projection
   jetpacs-org-habits-owner #'jetpacs-org-habits--reminders)
  (jetpacs-chrome-define-root jetpacs-org-habits-owner "habits"
                              #'jetpacs-org-habits--screen))

(defun jetpacs-org-habits ()
  "Push the habits screen to the device."
  (interactive)
  (jetpacs-shell-push jetpacs-org-habits-owner))

;;;; Reset / unload

(defun jetpacs-org-habits-reset ()
  "Reset habits-module state (the test seam)."
  (setq jetpacs-org-habits--timer nil
        jetpacs-org-habits--stopwatch nil)
  nil)

(add-hook 'jetpacs-reset-functions #'jetpacs-org-habits-reset)

(defun jetpacs-org-habits-unload-function ()
  "Unload hygiene: deregister the verbs, projection, reset and chrome root."
  (remove-hook 'jetpacs-reset-functions #'jetpacs-org-habits-reset)
  (jetpacs-reminders-remove-projection jetpacs-org-habits-owner)
  (dolist (verb '("jetpacs.org.habit.done"
                  "jetpacs.org.habit.open"
                  "jetpacs.org.habit.log"
                  "jetpacs.org.habit.log-save"
                  "jetpacs.org.habit.stopwatch"
                  "jetpacs.org.habit.timer"
                  "jetpacs.org.habit.timer-stop"
                  "jetpacs.org.habit.new"
                  "jetpacs.org.habit.create"))
    (jetpacs-undefaction verb))
  (jetpacs-chrome-remove jetpacs-org-habits-owner)
  nil)

(provide 'jetpacs-org-habits)
;;; jetpacs-org-habits.el ends here
