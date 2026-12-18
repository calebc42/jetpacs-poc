;;; jetpacs-org-habits-test.el --- JA-5g: the habits screen -*- lexical-binding: t; -*-

;;; Commentary:

;; JA-5g's slice of the JA-5 exit gate: the graph windows to the
;; phone-sized cell count with face colors through the base machinery;
;; a rotten habit is skipped, never fatal; the strip is one canvas
;; whose ops spend the A2 aggregate; DONE rides a durable descriptor
;; and advances the repeater through the engine (the catch-up prompt
;; hazard answered as a loud rejected); tokens keep old screens honest;
;; and a grep pin keeps the file walk on `ebp-org-agenda-files' —
;; never the raw remote-dialling forms.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'jetpacs-org-habits)

(defmacro jetpacs-org-habits-test--with-file (var content &rest body)
  "Temp .org fixture under a fresh root, agenda-files bound to it."
  (declare (indent 2))
  `(let* ((dir (file-name-as-directory
                (file-truename (make-temp-file "ja5g" t))))
          (,var (expand-file-name "habits.org" dir))
          (ebp-org-roots (list dir))
          (org-agenda-files (list ,var)))
     (with-temp-file ,var (insert ,content))
     (unwind-protect
         (progn ,@body)
       (when-let* ((buf (find-buffer-visiting ,var)))
         (with-current-buffer buf (set-buffer-modified-p nil))
         (kill-buffer buf))
       (delete-directory dir t)
       (ebp-org-reset))))

(defconst jetpacs-org-habits-test--fixture
  (concat "* TODO Water plants\n"
          "SCHEDULED: <2026-07-20 Mon .+2d>\n"
          ":PROPERTIES:\n:STYLE:    habit\n:END:\n"
          "* TODO Broken habit\n"
          "SCHEDULED: <2026-07-20 Mon>\n"
          ":PROPERTIES:\n:STYLE:    habit\n:END:\n"
          "* TODO Not a habit\n")
  "One good habit, one whose repeater rotted, one plain TODO.")

(defconst jetpacs-org-habits-test--params '(:surface "app:jetpacs.org"))

(defmacro jetpacs-org-habits-test--with-colors (&rest body)
  "Resolve every face background to a fixed hex (batch has no display)."
  (declare (indent 0))
  `(cl-letf (((symbol-function 'jetpacs-buffer--color-hex)
              (lambda (c) (and c "#336699"))))
     ,@body))

(ert-deftest jetpacs-org-habits-collect-windows-and-skips ()
  "The good habit yields the phone-window cell count; the rotten one is
skipped without a signal; the plain TODO never appears."
  (jetpacs-org-habits-test--with-file f jetpacs-org-habits-test--fixture
    (jetpacs-org-habits-test--with-colors
      (let ((items (jetpacs-org-habits--collect)))
        (should (= 1 (length items)))
        (let ((item (car items)))
          (should (equal (plist-get item :title) "Water plants"))
          (should (= (+ jetpacs-org-habit-preceding-days
                        1 jetpacs-org-habit-following-days)
                     (length (plist-get item :cells))))
          ;; Most cells carry a face color; a bare cell (no face on
          ;; that graph char) is a legitimate gap, not a failure.
          (should (seq-some (lambda (c) (equal (plist-get c :color)
                                               "#336699"))
                            (plist-get item :cells))))))))

(ert-deftest jetpacs-org-habits-strip-spends-canvas-ops ()
  "The strip is ONE canvas of filled rects; a refused A2 spend drops
the strip, not the push."
  (jetpacs-org-habits-test--with-colors
    (let ((cells (cl-loop repeat 29
                          collect (list :glyph ?* :color "#336699"))))
      (let ((strip (jetpacs-org-habits--strip cells)))
        (should (equal (plist-get strip :t) "canvas"))
        (should (= 29 (length (append (plist-get strip :ops) nil)))))
      ;; A bound allowance smaller than the op count refuses.
      (let ((jetpacs-buffer-extra-budget (list (cons :max_canvas_ops 10))))
        (should-not (jetpacs-org-habits--strip cells)))
      ;; Colorless cells (a batch session) render no strip.
      (should-not (jetpacs-org-habits--strip
                   '((:glyph ?* :color nil)))))))

(ert-deftest jetpacs-org-habits-done-descriptor-durable ()
  "The Done descriptor queues with a ttl and a per-habit dedupe —
marking a habit done must survive a tunnel."
  (jetpacs-org-habits-test--with-file f jetpacs-org-habits-test--fixture
    (jetpacs-org-habits-test--with-colors
      (let* ((items (jetpacs-org-habits--collect))
             (tokens (ebp-org-ref-tokens
                      (mapcar (lambda (i) (plist-get i :ref)) items)
                      :set "habits" :owner jetpacs-org-habits-owner))
             (card (jetpacs-org-habits--card (car items) (car tokens)))
             (done nil))
        (cl-labels ((walk (n)
                      (when (consp n)
                        (when-let* ((d (plist-get n :on_tap)))
                          (when (equal (plist-get d :action)
                                       "jetpacs.org.habit.done")
                            (setq done d)))
                        (dolist (c (append (plist-get n :children) nil))
                          (walk c)))))
          (walk card))
        (should done)
        (should (equal (plist-get done :when_offline) "queue"))
        (should (integerp (plist-get done :ttl_s)))
        (should (equal (plist-get done :dedupe)
                       (concat "hd-" (car tokens))))))))

(ert-deftest jetpacs-org-habits-done-advances-repeater ()
  "An armed token marks the habit done through the engine: the keyword
stays TODO (the repeater resets it) and SCHEDULED advances."
  (jetpacs-org-habits-test--with-file f jetpacs-org-habits-test--fixture
    (jetpacs-org-habits-test--with-colors
      (let* ((items (jetpacs-org-habits--collect))
             (tokens (ebp-org-ref-tokens
                      (mapcar (lambda (i) (plist-get i :ref)) items)
                      :set "habits" :owner jetpacs-org-habits-owner)))
        (should (eq 'accepted
                    (jetpacs-org-habits--done
                     (list :token (car tokens))
                     jetpacs-org-habits-test--params)))
        (with-current-buffer (find-buffer-visiting f)
          (org-with-wide-buffer
           (goto-char (point-min))
           (should (search-forward "* TODO Water plants" nil t))
           (should (re-search-forward "SCHEDULED: <" nil t))
           ;; The repeater moved the date off the fixture's.
           (should-not (looking-at-p "2026-07-20"))))))))

(ert-deftest jetpacs-org-habits-done-prompt-hazard-is-loud ()
  "A toggle that hits the P1-6 catch-up prompt signals
`inhibited-interaction' under the dispatch extent — answered as a
loud rejected, never a wedge."
  (jetpacs-org-habits-test--with-file f jetpacs-org-habits-test--fixture
    (jetpacs-org-habits-test--with-colors
      (let* ((items (jetpacs-org-habits--collect))
             (tokens (ebp-org-ref-tokens
                      (mapcar (lambda (i) (plist-get i :ref)) items)
                      :set "habits" :owner jetpacs-org-habits-owner))
             (notified nil))
        (cl-letf (((symbol-function 'ebp-org-toggle-todo)
                   (lambda (&rest _) (signal 'inhibited-interaction nil)))
                  ((symbol-function 'jetpacs-shell-notify)
                   (lambda (text &optional _s) (push text notified))))
          (should (eq 'rejected
                      (jetpacs-org-habits--done
                       (list :token (car tokens))
                       jetpacs-org-habits-test--params)))
          (should notified))))))

(ert-deftest jetpacs-org-habits-tokens-keep-old-screens-honest ()
  "A swept token answers stale; junk shapes reject."
  (jetpacs-org-habits-test--with-file f jetpacs-org-habits-test--fixture
    (jetpacs-org-habits-test--with-colors
      (let* ((items (jetpacs-org-habits--collect))
             (refs (mapcar (lambda (i) (plist-get i :ref)) items))
             (old (car (ebp-org-ref-tokens
                        refs :set "habits"
                        :owner jetpacs-org-habits-owner))))
        ;; A re-mint (the next screen build) sweeps the old set.
        (ebp-org-ref-tokens refs :set "habits"
                                :owner jetpacs-org-habits-owner)
        (should (eq 'stale (jetpacs-org-habits--open
                            (list :token old)
                            jetpacs-org-habits-test--params)))
        (should (eq 'rejected (jetpacs-org-habits--open
                               '(:token 7)
                               jetpacs-org-habits-test--params)))))))

(ert-deftest jetpacs-org-habits-screen-shapes ()
  "The screen builds: cards when habits exist, the empty state when
none do, the launcher soft-couple in the top bar when loaded."
  (jetpacs-org-habits-test--with-file f jetpacs-org-habits-test--fixture
    (jetpacs-org-habits-test--with-colors
      (should (jetpacs-org-habits--screen nil))))
  (let ((org-agenda-files nil)
        (ebp-org-roots (list temporary-file-directory)))
    (unwind-protect
        (should (jetpacs-org-habits--screen nil))
      (ebp-org-reset))))

(ert-deftest jetpacs-org-habits-never-dials-the-raw-agenda ()
  "Grep pin: the module walks `ebp-org-agenda-files' only — a raw
`(org-agenda-files' call or an `org-map-entries' `agenda' scope
re-opens the remote-stat and missing-file-prompt holes (JA-4 audit
P1-7/P1-5)."
  (let ((src (with-temp-buffer
               (insert-file-contents
                (locate-library "jetpacs-org-habits.el" t))
               (buffer-string))))
    (should-not (string-match-p "(org-agenda-files" src))
    (should-not (string-match-p "'agenda)" src))))

(ert-deftest jetpacs-org-habits-create-and-session-timer ()
  "Creating a timed Effort habit populates schedule summary and 15m timer."
  (jetpacs-org-habits-test--with-file f ""
    (jetpacs-org-habits-test--with-colors
      (unwind-protect
          (let ((now (encode-time 0 15 14 22 11 2026)))
            ;; 08:00 has already passed at 14:15 on 2026-11-22, so first
            ;; scheduled reminder lands tomorrow morning (2026-11-23 08:00).
            (jetpacs-org-habits-create-entry
             "Practice typing"
             :repeater ".+3d"
             :effort-minutes 15
             :time "08:00"
             :area "Learning"
             :file f
             :now now)
            (let* ((items (jetpacs-org-habits--collect))
                   (item (car items))
                   (tokens (ebp-org-ref-tokens
                            (mapcar (lambda (i) (plist-get i :ref)) items)
                            :set "habits" :owner jetpacs-org-habits-owner))
                   (card-json (jetpacs-node->canonical-json
                               (jetpacs-org-habits--card item (car tokens)))))
              (should (= 1 (length items)))
              (should (equal (plist-get item :title) "Practice typing"))
              (should (= 15 (plist-get item :effort-minutes)))
              (should (string-search "2026-11-23"
                                     (plist-get item :schedule-summary)))
              (should (string-search "08:00"
                                     (plist-get item :schedule-summary)))
              (should (string-search "every 3d"
                                     (plist-get item :schedule-summary)))
              (should (string-search "jetpacs.org.habit.timer" card-json))
              (should (string-search "\"15m\"" card-json))
              ;; Starting the timer arms the reminder projection and clocks in.
              (should (eq 'accepted
                          (jetpacs-org-habits--start-timer
                           (list :token (car tokens))
                           jetpacs-org-habits-test--params)))
              (should (jetpacs-org-habits--timer-active-p))
              (let ((rems (jetpacs-org-habits--reminders)))
                (should (= 1 (length rems)))
                (should (string-search "Practice typing (15m)"
                                       (plist-get (car rems) :body))))
              ;; Stopping the timer clears both countdown and clock.
              (should (eq 'accepted
                          (jetpacs-org-habits--stop-timer
                           nil jetpacs-org-habits-test--params)))
              (should-not (jetpacs-org-habits--timer-active-p))))
        (jetpacs-org-habits-reset)
        (when (org-clock-is-active)
          (ignore-errors (org-clock-cancel)))))))

(ert-deftest jetpacs-org-habits-twice-daily-and-cold-shower-choices ()
  "Multi-daily target (`0/2 -> 1/2 -> 2/2'), multi-time reminders, and Cold/Warm choices."
  (jetpacs-org-habits-test--with-file f ""
    (jetpacs-org-habits-test--with-colors
      (let ((now (encode-time 0 0 15 22 11 2026)))
        (jetpacs-org-habits-create-entry
         "Brush teeth"
         :repeater ".+1d"
         :daily-target 2
         :time "07:30 21:30"
         :area "Health"
         :file f
         :now now)
        (jetpacs-org-habits-create-entry
         "Shower"
         :repeater ".+1d"
         :choices "Cold | Warm"
         :area "Health"
         :file f
         :now now)
        ;; At 15:00, both tonight's 21:30 and tomorrow's 07:30 reminders arm.
        (let ((rems (jetpacs-org-habits--reminders now)))
          (should (= 2 (length rems)))
          (should (cl-some (lambda (r) (string-search "21:30" (plist-get r :body)))
                           rems))
          (should (cl-some (lambda (r) (string-search "07:30" (plist-get r :body)))
                           rems)))
        ;; Brush teeth starts at 0/2 -> Done (1/2) -> Done (2/2) -> Done ✓ (2/2).
        (let* ((items (jetpacs-org-habits--collect))
               (brush (car items))
               (shower (cadr items))
               (tokens (ebp-org-ref-tokens
                        (mapcar (lambda (i) (plist-get i :ref)) items)
                        :set "habits" :owner jetpacs-org-habits-owner))
               (brush-json (jetpacs-node->canonical-json
                            (jetpacs-org-habits--card brush (car tokens))))
               (shower-json (jetpacs-node->canonical-json
                             (jetpacs-org-habits--card shower (cadr tokens)))))
          (should (string-search "Brush teeth (0/2)" brush-json))
          (should (string-search "Done (1/2)" brush-json))
          (should (string-search "\"Cold\"" shower-json))
          (should (string-search "\"Warm\"" shower-json))
          ;; Tap 1 on Brush teeth -> 1/2, still not done-today!
          (should (eq 'accepted
                      (jetpacs-org-habits--done
                       (list :token (car tokens))
                       jetpacs-org-habits-test--params)))
          (let* ((items2 (jetpacs-org-habits--collect))
                 (brush2 (car items2))
                 (toks2 (ebp-org-ref-tokens
                         (mapcar (lambda (i) (plist-get i :ref)) items2)
                         :set "habits" :owner jetpacs-org-habits-owner))
                 (json2 (jetpacs-node->canonical-json
                         (jetpacs-org-habits--card brush2 (car toks2)))))
            (should (= 1 (plist-get brush2 :done-count)))
            (should-not (plist-get brush2 :done-today))
            (should (string-search "Brush teeth (1/2)" json2))
            (should (string-search "Done (2/2)" json2))
            ;; Tap 2 on Brush teeth -> 2/2, now done-today!
            (should (eq 'accepted
                        (jetpacs-org-habits--done
                         (list :token (car toks2))
                         jetpacs-org-habits-test--params))))
          ;; Tap "Cold" on Shower -> records Cold in LOGBOOK and still parses as org-habit!
          (let* ((items3 (jetpacs-org-habits--collect))
                 (brush3 (car items3))
                 (toks3 (ebp-org-ref-tokens
                         (mapcar (lambda (i) (plist-get i :ref)) items3)
                         :set "habits" :owner jetpacs-org-habits-owner)))
            (should (plist-get brush3 :done-today))
            (should (= 2 (plist-get brush3 :done-count)))
            (should (eq 'accepted
                        (jetpacs-org-habits--done
                         (list :token (cadr toks3) :choice "Cold")
                         jetpacs-org-habits-test--params))))
          (let* ((items4 (jetpacs-org-habits--collect))
                 (shower4 (cadr items4))
                 (toks4 (ebp-org-ref-tokens
                         (mapcar (lambda (i) (plist-get i :ref)) items4)
                         :set "habits" :owner jetpacs-org-habits-owner))
                 (shower4-json
                  (decode-coding-string
                   (jetpacs-node->canonical-json
                    (jetpacs-org-habits--card shower4 (cadr toks4)))
                   'utf-8)))
            (should (plist-get shower4 :done-today))
            (should (equal (plist-get shower4 :today-choice) "Cold"))
            (should (string-search "Done ✓ (Cold)" shower4-json))
            (should (string-search "1 Cold · 0 Warm (100% Cold)"
                                   shower4-json))))))))

(ert-deftest jetpacs-org-habits-quantitative-duration-reps-and-weight ()
  "Quantitative habits support stopwatch/duration PRs, multi-set reps, and weight."
  (jetpacs-org-habits-test--with-file f ""
    (jetpacs-org-habits-test--with-colors
      (unwind-protect
          (let ((now (encode-time 0 20 15 22 11 2026)))
            (jetpacs-org-habits-create-entry
             "Deadhang" :repeater ".+1d" :unit "sec" :metric "duration"
             :area "Health" :file f :now now)
            (jetpacs-org-habits-create-entry
             "Tibialis raises" :repeater ".+1d" :unit "reps" :metric "reps"
             :area "Health" :file f :now now)
            (jetpacs-org-habits-create-entry
             "Daily Weight" :repeater ".+1d" :unit "lbs" :metric "value"
             :time "07:30" :area "Health" :file f :now now)
            (let* ((items (jetpacs-org-habits--collect))
                   (tokens (ebp-org-ref-tokens
                            (mapcar (lambda (i) (plist-get i :ref)) items)
                            :set "habits" :owner jetpacs-org-habits-owner))
                   (dh-json (decode-coding-string
                             (jetpacs-node->canonical-json
                              (jetpacs-org-habits--card (nth 0 items)
                                                        (nth 0 tokens)))
                             'utf-8)))
              (should (= 3 (length items)))
              (should (string-search "Timer" dh-json))
              (should (string-search "Log sec" dh-json))
              ;; Start stopwatch on Deadhang -> card flips to "Stop & Log".
              (should (eq 'accepted
                          (jetpacs-org-habits--on-stopwatch
                           (list :token (nth 0 tokens))
                           jetpacs-org-habits-test--params)))
              (should (jetpacs-org-habits--stopwatch-active-p))
              ;; Log 75s on Deadhang, two sets of 25 on Tibialis raises, 178.4 lbs on Weight.
              (should (eq 'accepted
                          (jetpacs-org-habits--on-log-save
                           (list :token (nth 0 tokens) :value "75")
                           jetpacs-org-habits-test--params)))
              (let* ((items2 (jetpacs-org-habits--collect))
                     (toks2 (ebp-org-ref-tokens
                             (mapcar (lambda (i) (plist-get i :ref)) items2)
                             :set "habits" :owner jetpacs-org-habits-owner)))
                (should (eq 'accepted
                            (jetpacs-org-habits--on-log-save
                             (list :token (nth 1 toks2) :value "25")
                             jetpacs-org-habits-test--params)))
                (let* ((items2b (jetpacs-org-habits--collect))
                       (toks2b (ebp-org-ref-tokens
                                (mapcar (lambda (i) (plist-get i :ref)) items2b)
                                :set "habits" :owner jetpacs-org-habits-owner)))
                  (should (eq 'accepted
                              (jetpacs-org-habits--on-log-save
                               (list :token (nth 1 toks2b) :value "25")
                               jetpacs-org-habits-test--params)))
                  (should (eq 'accepted
                              (jetpacs-org-habits--on-log-save
                               (list :token (nth 2 toks2b) :value "178.4")
                               jetpacs-org-habits-test--params)))))
              (let* ((items3 (jetpacs-org-habits--collect))
                     (toks3 (ebp-org-ref-tokens
                             (mapcar (lambda (i) (plist-get i :ref)) items3)
                             :set "habits" :owner jetpacs-org-habits-owner))
                     (dh3 (decode-coding-string
                           (jetpacs-node->canonical-json
                            (jetpacs-org-habits--card (nth 0 items3)
                                                      (nth 0 toks3)))
                           'utf-8))
                     (tib3 (decode-coding-string
                            (jetpacs-node->canonical-json
                             (jetpacs-org-habits--card (nth 1 items3)
                                                       (nth 1 toks3)))
                            'utf-8))
                     (wt3 (decode-coding-string
                           (jetpacs-node->canonical-json
                            (jetpacs-org-habits--card (nth 2 items3)
                                                      (nth 2 toks3)))
                           'utf-8)))
                (should (string-search "Done ✓ (75 sec (1m 15s))" dh3))
                (should (string-search "Best: 75 sec (1m 15s)" dh3))
                (should (string-search "Done ✓ (50 reps · 2 sets)" tib3))
                (should (string-search "Done ✓ (178.4 lbs)" wt3))
                (should (string-search "Latest: 178.4 lbs" wt3))
                ;; Window rollup over the week aggregates all 3 quantitative habits.
                (let* ((today (jetpacs-org-habits--today-iso))
                       (wsum (jetpacs-org-habits-window-summary
                              today today today))
                       (wjson (decode-coding-string
                               (jetpacs-node->canonical-json
                                (apply #'jetpacs-column
                                       (plist-get wsum :cards)))
                               'utf-8)))
                  (should (= 3 (plist-get wsum :habit-count)))
                  (should (= 100 (plist-get wsum :overall-pct)))
                  (should (string-search "Best: 75 sec (1m 15s)" wjson))
                  (should (string-search "Total: 50 reps" wjson))
                  (should (string-search "Reading: 178.4 lbs" wjson))
                  ;; Public duration-habits discovery + log-by-title seam for Timers.
                  (let ((dhs (jetpacs-org-habits-duration-habits)))
                    (should (= 1 (length dhs)))
                    (should (equal "Deadhang" (plist-get (car dhs) :title)))
                    (should (= 75 (plist-get (car dhs) :best)))
                    (should (equal "90 sec"
                                   (jetpacs-org-habits-log-duration-by-title
                                    "Deadhang" 90))))))))
        (jetpacs-org-habits-reset)))))

(provide 'jetpacs-org-habits-test)
;;; jetpacs-org-habits-test.el ends here
