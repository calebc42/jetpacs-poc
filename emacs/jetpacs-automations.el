;;; jetpacs-automations.el --- Tasker-style Automation Studio for Jetpacs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; Phase 1 Automation Studio UI for Jetpacs and Glasspane:
;;
;; 1. Visual Tasker-style rule builder (`WHEN Trigger' + `IF Condition' ->
;;    `THEN Device Effect' + `AND Org / Emacs Action') backed by EBP
;;    Section 21 (`triggers.set', `trigger.fired', `trigger.fire', and
;;    `state.get') and Section 20 (`capability.invoke').
;; 2. Live Device Sensor & State Inspector (`state.get' across `screen',
;;    `power', `battery.level', `network', `wifi.enabled',
;;    `bluetooth.enabled', `headset', `airplane', `calendar.event', and
;;    `call.state').
;; 3. Interactive dialogs to create, edit, toggle, test-fire, and delete
;;    automation rules from the phone UI, accessible from the Settings Hub,
;;    the App Launcher, and the Screen Time & Habits card.
;;
;; All UI builders (`jetpacs-automations-screen', `jetpacs-automations-card')
;; are pure functions of `jetpacs-automations--state' and
;; `jetpacs-automations-rules'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'org)
(require 'ebp)
(require 'ebp-org)
(require 'jetpacs-surfaces)
(require 'jetpacs-widgets)
(require 'jetpacs-shell)
(require 'jetpacs-chrome)
(require 'jetpacs-settings)
(require 'jetpacs-files)
(require 'jetpacs-screentime)

(defgroup jetpacs-automations nil
  "Tasker-style device & Org automation studio for Jetpacs."
  :group 'jetpacs)

(defconst jetpacs-automations-owner "jetpacs.automations"
  "Surface and action owner for the Jetpacs Automation Studio.")

(defconst jetpacs-automations--default-rules
  (list
   (list :id "rule-meeting-focus"
         :name "Meeting Focus Mode"
         :enabled nil
         :trigger-preset "calendar-started"
         :condition-preset "always"
         :device-effect "dnd-priority"
         :org-action "capture-inbox"
         :action-arg "Meeting started — focus mode enabled")
   (list :id "rule-meeting-end"
         :name "Meeting Ended — Restore DND"
         :enabled nil
         :trigger-preset "calendar-ended"
         :condition-preset "always"
         :device-effect "dnd-off"
         :org-action "none"
         :action-arg "")
   (list :id "rule-charger-sync"
         :name "Charger Connected — Sync Habits & Reviews"
         :enabled nil
         :trigger-preset "power-connected"
         :condition-preset "always"
         :device-effect "vibrate-short"
         :org-action "log-screentime"
         :action-arg "")
   (list :id "rule-low-battery"
         :name "Low Battery Alert (< 20%)"
         :enabled nil
         :trigger-preset "battery-below-20"
         :condition-preset "power-disconnected"
         :device-effect "notify"
         :org-action "none"
         :action-arg "Battery below 20% — plug in soon"))
  "Default starter rules shown in the Automation Studio.")

(defcustom jetpacs-automations-rules
  (copy-tree jetpacs-automations--default-rules)
  "List of Tasker-style automation rule plists managed by Automation Studio.
Each entry is a plist with keys:
  `:id'               Unique EBP identifier string
  `:name'             Human-readable rule title
  `:enabled'          Boolean (`t' when armed on the Companion)
  `:trigger-preset'   Key in `jetpacs-automations--trigger-presets'
  `:condition-preset' Key in `jetpacs-automations--condition-presets'
  `:device-effect'    Key in `jetpacs-automations--device-effects'
  `:org-action'       Key in `jetpacs-automations--org-actions'
  `:action-arg'       Optional parameter string (message, TODO, or package)."
  :type '(repeat (plist :key-type symbol :value-type sexp))
  :group 'jetpacs-automations)

(defcustom jetpacs-automations-inbox-file "inbox.org"
  "Target Org file in `org-directory' for automation `capture-inbox' actions."
  :type 'string
  :group 'jetpacs-automations)

(defcustom jetpacs-automations-calendar-file "calendar.org"
  "Target Org file in `org-directory' for `calendar.events' Org Agenda sync."
  :type 'string
  :group 'jetpacs-automations)

(defcustom jetpacs-automations-calendar-lookahead-days 90
  "Number of days ahead to sync from Android CalendarContract into Org Agenda."
  :type 'integer
  :group 'jetpacs-automations)

(defcustom jetpacs-automations-calendar-auto-sync t
  "When non-nil, automatically sync device calendar events on READY and events."
  :type 'boolean
  :group 'jetpacs-automations)

(defcustom jetpacs-automations-health-file "health.org"
  "Target Org file in `org-directory' for daily step logs and physical habits."
  :type 'string
  :group 'jetpacs-automations)

(defcustom jetpacs-automations-steps-goal 8000
  "Daily step count goal tracked via Health Connect and step counter sensor."
  :type 'integer
  :group 'jetpacs-automations)

(defconst jetpacs-automations--default-tiles
  (list
   (list :slot "custom1"
         :enabled t
         :label "Quick Inbox"
         :subtitle "Capture TODO"
         :preset "quick-inbox"
         :arg "Quick note from Android shade"
         :active nil)
   (list :slot "custom2"
         :enabled t
         :label "Focus Mode"
         :subtitle "Tap for DND"
         :preset "focus-toggle"
         :arg ""
         :active nil)
   (list :slot "custom3"
         :enabled t
         :label "Screen Time"
         :subtitle "Tap to sync"
         :preset "screentime-status"
         :arg ""
         :active t)
   (list :slot "custom4"
         :enabled t
         :label "Glasspane"
         :subtitle "Open Agenda"
         :preset "open-glasspane"
         :arg ""
         :active t)
   (list :slot "custom5"
         :enabled t
         :label "Automations"
         :subtitle "Open Studio"
         :preset "open-automations"
         :arg ""
         :active t))
  "Default configuration for the 5 Android Quick Settings tiles.")

(defcustom jetpacs-automations-tiles
  (copy-tree jetpacs-automations--default-tiles)
  "Configuration for the 5 Android Quick Settings tiles (`tile:custom1'..`5').
Each entry is a plist with `:slot', `:enabled', `:label', `:subtitle',
`:preset', `:arg', and `:active'."
  :type '(repeat (plist :key-type symbol :value-type sexp))
  :group 'jetpacs-automations)

(defconst jetpacs-automations--tile-presets
  '(("quick-inbox"
     :label "Quick Capture TODO to inbox.org")
    ("focus-toggle"
     :label "Toggle Focus Mode (DND Priority <-> Off)")
    ("screentime-status"
     :label "Live Screen Time & Sync Org Habits")
    ("sync-calendar"
     :label "Sync Device Calendar to Org Agenda")
    ("health-steps"
     :label "Refresh Daily Steps & Log to health.org")
    ("open-glasspane"
     :label "Open Glasspane Agenda")
    ("open-automations"
     :label "Open Automation Studio")
    ("run-rule"
     :label "Fire Automation Rule (Rule ID in Argument)"))
  "Catalog of Android Quick Settings Tile action presets.")

;;;; Catalogs of Triggers, Conditions, Device Effects, and Org Actions

(defconst jetpacs-automations--trigger-presets
  '(("calendar-started"
     :label "Calendar Event Started"
     :type "calendar.event"
     :params (:event "started"))
    ("calendar-ended"
     :label "Calendar Event Ended"
     :type "calendar.event"
     :params (:event "ended"))
    ("power-connected"
     :label "Charger Connected"
     :type "power"
     :params (:state "connected"))
    ("power-disconnected"
     :label "Charger Disconnected"
     :type "power"
     :params (:state "disconnected"))
    ("battery-below-20"
     :label "Battery Drops Below 20%"
     :type "battery.level"
     :params (:below 20))
    ("battery-above-80"
     :label "Battery Rises Above 80%"
     :type "battery.level"
     :params (:above 80))
    ("headset-plugged"
     :label "Headset Plugged In"
     :type "headset"
     :params (:state "plugged"))
    ("headset-unplugged"
     :label "Headset Unplugged"
     :type "headset"
     :params (:state "unplugged"))
    ("wifi-available"
     :label "Wi-Fi Network Connected"
     :type "network"
     :params (:event "available" :transport "wifi"))
    ("wifi-lost"
     :label "Wi-Fi Network Disconnected"
     :type "network"
     :params (:event "lost" :transport "wifi"))
    ("screen-unlocked"
     :label "Screen Unlocked"
     :type "screen"
     :params (:state "unlocked"))
    ("screen-off"
     :label "Screen Turned Off"
     :type "screen"
     :params (:state "off"))
    ("time-hourly"
     :label "Repeating Hourly Timer (60m)"
     :type "time"
     :params (:every_s 3600))
    ("boot"
     :label "Device Boot Completed"
     :type "boot"
     :params nil)
    ("manual"
     :label "Manual / Quick Trigger Only"
     :type "manual"
     :params nil))
  "Catalog of WHEN trigger presets available in the Rule Builder.")

(defconst jetpacs-automations--condition-presets
  '(("always"
     :label "Always (No Condition Gate)"
     :when nil)
    ("power-connected"
     :label "Only While Charging"
     :when ((:type "power" :state "connected")))
    ("power-disconnected"
     :label "Only While on Battery"
     :when ((:type "power" :state "disconnected")))
    ("wifi-connected"
     :label "Only When Connected to Wi-Fi"
     :when ((:type "network" :transport "wifi")))
    ("screen-unlocked"
     :label "Only While Screen is Unlocked"
     :when ((:type "screen" :state "unlocked")))
    ("screen-off"
     :label "Only While Screen is Off"
     :when ((:type "screen" :state "off")))
    ("calendar-ongoing"
     :label "Only During an Active Calendar Event"
     :when ((:type "calendar.event")))
    ("work-hours"
     :label "Work Hours (Mon-Fri 09:00-17:00)"
     :when ((:type "time.window"
             :after "09:00"
             :before "17:00"
             :days ["mon" "tue" "wed" "thu" "fri"])))
    ("evening-hours"
     :label "Evening Window (18:00-23:00)"
     :when ((:type "time.window"
             :after "18:00"
             :before "23:00"))))
  "Catalog of IF state condition gates (`when') available in the Rule Builder.")

(defconst jetpacs-automations--device-effects
  '(("none"
     :label "No Device Hardware Effect")
    ("dnd-priority"
     :label "Do Not Disturb -> Priority Only"
     :cap "dnd.set"
     :args (:mode "priority"))
    ("dnd-on"
     :label "Do Not Disturb -> Total Silence"
     :cap "dnd.set"
     :args (:mode "on"))
    ("dnd-off"
     :label "Do Not Disturb -> Off"
     :cap "dnd.set"
     :args (:mode "off"))
    ("ringer-vibrate"
     :label "Ringer Mode -> Vibrate"
     :cap "ringer.mode"
     :args (:mode "vibrate"))
    ("ringer-normal"
     :label "Ringer Mode -> Normal"
     :cap "ringer.mode"
     :args (:mode "normal"))
    ("vibrate-short"
     :label "Haptic Pulse (200ms Vibrate)"
     :cap "vibrate"
     :args (:ms 200))
    ("tts-speak"
     :label "Speak Announcement (TTS)"
     :cap "tts.speak")
    ("media-play-pause"
     :label "Media Play / Pause Toggle"
     :cap "media.key"
     :args (:key "play_pause"))
    ("flashlight-on"
     :label "Flashlight -> On"
     :cap "flashlight"
     :args (:on t))
    ("flashlight-off"
     :label "Flashlight -> Off"
     :cap "flashlight"
     :args (:on :json-false))
    ("notify"
     :label "Post Companion Notification"
     :notify t))
  "Catalog of THEN device effects (`on_fire' / `capability.invoke').")

(defconst jetpacs-automations--org-actions
  '(("none"
     :label "No Org / Emacs Action")
    ("capture-inbox"
     :label "Capture Actionable TODO to inbox.org")
    ("log-screentime"
     :label "Record Screen-Time Review & Sync Habits")
    ("sync-habits"
     :label "Evaluate & Complete Qualifying Org Habits")
    ("sync-calendar"
     :label "Sync Device Calendar -> calendar.org (Org Agenda)")
    ("sync-health"
     :label "Refresh Daily Steps -> health.org & Step Habits")
    ("launch-app"
     :label "Launch Android App (Package in Argument)"))
  "Catalog of AND Emacs/Org actions executed on `trigger.fired'.")

;;;; State

(defun jetpacs-automations--initial-state ()
  "Return the initial deterministic state plist for Automation Studio."
  (list :synced-count 0
        :sync-error nil
        :states nil
        :last-events nil
        :calendar-events nil
        :calendar-last-sync nil
        :calendar-permission-needed nil
        :health-steps nil
        :health-sensor-steps nil
        :health-source nil
        :health-last-sync nil
        :health-permission-needed nil))

(defvar jetpacs-automations--state (jetpacs-automations--initial-state)
  "Explicit state snapshot read by Automation Studio UI builders.")

;;;; Lookup & Wire Compilation Helpers

(defun jetpacs-automations--preset-label (catalog key fallback)
  "Look up `:label' for KEY in CATALOG, or return FALLBACK."
  (or (plist-get (cdr (assoc key catalog)) :label)
      fallback))

(defun jetpacs-automations--build-on-fire (rule)
  "Build the EBP Section 21.4 `:on_fire' vector for RULE."
  (let* ((eff-key (or (plist-get rule :device-effect) "none"))
         (eff (cdr (assoc eff-key jetpacs-automations--device-effects)))
         (name (or (plist-get rule :name) "Automation Rule"))
         (arg (string-trim (or (plist-get rule :action-arg) "")))
         (text (if (string-empty-p arg) name arg)))
    (cond
     ((null eff) [])
     ((plist-get eff :notify)
      (vector (list :notify (list :title name :text text))))
     ((equal eff-key "tts-speak")
      (vector (list :cap "tts.speak" :args (list :text text))))
     ((plist-get eff :cap)
      (let ((cap (plist-get eff :cap))
            (args (plist-get eff :args)))
        (vector (if args
                    (list :cap cap :args args)
                  (list :cap cap)))))
     (t []))))

(defun jetpacs-automations--rule->wire-trigger (rule)
  "Compile an enabled RULE plist into an EBP Section 21.1 trigger plist."
  (let* ((id (plist-get rule :id))
         (trig-key (or (plist-get rule :trigger-preset) "manual"))
         (trig (cdr (assoc trig-key jetpacs-automations--trigger-presets)))
         (type (or (plist-get trig :type) "manual"))
         (params (plist-get trig :params))
         (cond-key (or (plist-get rule :condition-preset) "always"))
         (cond-spec (cdr (assoc cond-key jetpacs-automations--condition-presets)))
         (when-list (plist-get cond-spec :when))
         (on-fire (jetpacs-automations--build-on-fire rule))
         (out (list :id id
                    :type type
                    :policy "drop")))
    (when params
      (setq out (append out (list :params params))))
    (when when-list
      (setq out (append out (list :when (vconcat when-list)))))
    (when (> (length on-fire) 0)
      (setq out (append out (list :on_fire on-fire))))
    out))

(defun jetpacs-automations-sync-triggers (&optional callback surface)
  "Push enabled `jetpacs-automations-rules' to the Companion via `triggers.set'."
  (interactive)
  (let ((client (jetpacs-client)))
    (if (not (and client (jetpacs-granted-p "triggers" client)))
        (progn
          (when callback (funcall callback 0 nil))
          nil)
      (let* ((advertised-triggers (ebp-client-device-trigger-types client))
             (enabled-rules (cl-remove-if-not
                             (lambda (r) (plist-get r :enabled))
                             jetpacs-automations-rules))
             (wire-triggers
              (cl-loop for r in enabled-rules
                       for wt = (jetpacs-automations--rule->wire-trigger r)
                       when (or (null advertised-triggers)
                                (member (plist-get wt :type)
                                        advertised-triggers))
                       collect wt)))
        (ebp-client-triggers-set
         client
         (vconcat wire-triggers)
         :callback
         (lambda (count err)
           (setq jetpacs-automations--state
                 (plist-put (copy-sequence jetpacs-automations--state)
                            :synced-count (or count 0)))
           (setq jetpacs-automations--state
                 (plist-put jetpacs-automations--state
                            :sync-error (and err (plist-get err :message))))
           (when surface
             (jetpacs-buffer-defer-view-refresh surface))
           (when callback
             (funcall callback (or count 0) err))))))))

(defun jetpacs-automations-refresh-states (&optional callback surface)
  "Sample live device sensors via `state.get' and update Studio state."
  (interactive)
  (let* ((client (jetpacs-client))
         (types (and client (ebp-client-device-state-types client))))
    (if (not (and client
                  (jetpacs-granted-p "capabilities" client)
                  (member "state.get" (ebp-client-device-caps client))
                  types))
        (progn
          (when callback (funcall callback nil))
          nil)
      (ebp-client-capability-invoke
       client "state.get"
       :args (list :types (vconcat types))
       :callback
       (lambda (result _err)
         (let ((states (and (consp result) (plist-get result :states))))
           (setq jetpacs-automations--state
                 (plist-put (copy-sequence jetpacs-automations--state)
                            :states states))
           (when surface
             (jetpacs-buffer-defer-view-refresh surface))
           (when callback
             (funcall callback states))))))))

;;;; Executing Rule Effects & Org Actions

(defun jetpacs-automations--inbox-path ()
  "Resolve the absolute path to `jetpacs-automations-inbox-file'."
  (let* ((base (or (and (boundp 'org-directory)
                        (stringp org-directory)
                        (not (string-empty-p org-directory))
                        org-directory)
                   (car (ebp-org-agenda-files))
                   temporary-file-directory))
         (dir (if (file-directory-p base)
                  base
                (file-name-directory base))))
    (expand-file-name (or jetpacs-automations-inbox-file "inbox.org") dir)))

(defun jetpacs-automations--capture-to-inbox (rule &optional source-label)
  "Append a timestamped TODO heading for RULE into `inbox.org'."
  (let* ((path (jetpacs-automations--inbox-path))
         (name (or (plist-get rule :name) "Automation Event"))
         (arg (string-trim (or (plist-get rule :action-arg) "")))
         (heading (if (string-empty-p arg) name arg))
         (stamp (format-time-string "[%Y-%m-%d %a %H:%M]")))
    (make-directory (file-name-directory path) t)
    (with-current-buffer (find-file-noselect path t)
      (unless (derived-mode-p 'org-mode) (org-mode))
      (org-with-wide-buffer
       (goto-char (point-max))
       (unless (bolp) (insert "\n"))
       (insert (format "* TODO %s :automation:inbox:\n" heading)
               ":PROPERTIES:\n"
               (format ":CREATED: %s\n" stamp)
               (format ":AUTOMATION_RULE: %s (%s)\n"
                       name (or (plist-get rule :id) "manual"))
               (if source-label
                   (format ":TRIGGER_SOURCE: %s\n" source-label)
                 "")
               ":END:\n")
       (let ((inhibit-message t))
         (save-buffer))))
    (ebp-org-cache-invalidate)
    path))

(defun jetpacs-automations--invoke-device-effect (rule)
  "Directly invoke RULE's device capability when tested manually."
  (let* ((client (jetpacs-client))
         (eff-key (or (plist-get rule :device-effect) "none"))
         (eff (cdr (assoc eff-key jetpacs-automations--device-effects)))
         (name (or (plist-get rule :name) "Automation Rule"))
         (arg (string-trim (or (plist-get rule :action-arg) "")))
         (text (if (string-empty-p arg) name arg)))
    (when (and client (jetpacs-granted-p "capabilities" client) eff)
      (cond
       ((equal eff-key "tts-speak")
        (ebp-client-capability-invoke
         client "tts.speak"
         :args (list :text text)))
       ((plist-get eff :cap)
        (ebp-client-capability-invoke
         client (plist-get eff :cap)
         :args (or (plist-get eff :args) '())))))))

(defun jetpacs-automations--execute-rule (rule &optional source-label run-device-cap)
  "Execute RULE's Org action (and device cap when RUN-DEVICE-CAP is non-nil).
Records the firing in `:last-events'."
  (when run-device-cap
    (ignore-errors (jetpacs-automations--invoke-device-effect rule)))
  (let* ((org-act (or (plist-get rule :org-action) "none"))
         (arg (string-trim (or (plist-get rule :action-arg) "")))
         (client (jetpacs-client))
         (summary
          (pcase org-act
            ("capture-inbox"
             (let ((p (jetpacs-automations--capture-to-inbox rule source-label)))
               (format "Captured TODO to %s" (file-name-nondirectory p))))
            ("log-screentime"
             (jetpacs-screentime-log-to-org)
             (jetpacs-screentime-sync-habits)
             "Logged Screen Time review & synced habits")
            ("sync-habits"
             (let ((counts (jetpacs-screentime-sync-habits)))
               (format "Synced habits (%d marked DONE)" (car counts))))
            ("sync-calendar"
             (jetpacs-automations-sync-calendar)
             "Requested device Calendar -> Org Agenda sync")
            ("sync-health"
             (jetpacs-automations-refresh-health)
             "Requested Health steps refresh & Org log")
            ("launch-app"
             (if (and client
                      (not (string-empty-p arg))
                      (jetpacs-granted-p "capabilities" client))
                 (progn
                   (ebp-client-capability-invoke
                    client "app.launch"
                    :args (list :package arg))
                   (format "Launched %s" arg))
               "No package configured for app.launch"))
            (_ "Device effect executed")))
         (event-row
          (list :id (plist-get rule :id)
                :name (plist-get rule :name)
                :time (format-time-string "%H:%M:%S")
                :source (or source-label "trigger")
                :summary summary))
         (prior (plist-get jetpacs-automations--state :last-events)))
    (setq jetpacs-automations--state
          (plist-put (copy-sequence jetpacs-automations--state)
                     :last-events (seq-take (cons event-row prior) 5)))
    summary))

(defun jetpacs-automations--on-trigger-fired (_client params)
  "Handle incoming `trigger.fired' events from the Companion (SPEC 21.1)."
  (let* ((args (plist-get params :args))
         (trig-id (or (plist-get args :id)
                      (plist-get args :trigger_id)
                      (plist-get params :id)))
         (source (or (plist-get args :type) "device"))
         (rule (cl-find trig-id jetpacs-automations-rules
                        :key (lambda (r) (plist-get r :id))
                        :test #'equal)))
    (when (and jetpacs-automations-calendar-auto-sync
               (equal source "calendar.event"))
      (ignore-errors (jetpacs-automations-sync-calendar)))
    (when rule
      (ignore-errors
        (jetpacs-automations--execute-rule rule source nil)))))

;;;; Phase 2: Quick Settings Tiles (`tile:custom1'..`tile:custom5')

(defun jetpacs-automations--tile-surface-id (slot)
  "Return the EBP tile surface identifier for SLOT (`\"custom1\"'..`\"custom5\"')."
  (if (string-prefix-p "tile:" slot)
      slot
    (concat "tile:" slot)))

(defun jetpacs-automations--tile-slot-number (slot)
  "Extract the 1..5 slot number string from SLOT."
  (replace-regexp-in-string "\\`\\(?:tile:\\)?custom" "" (or slot "1")))

(defun jetpacs-automations--build-tile-spec (slot)
  "Build the deterministic `jetpacs-tile-surface' spec for SLOT."
  (let* ((tile (cl-find slot jetpacs-automations-tiles
                        :key (lambda (row) (plist-get row :slot))
                        :test #'equal))
         (label (or (and tile (plist-get tile :label))
                    (format "Jetpacs %s"
                            (jetpacs-automations--tile-slot-number slot))))
         (preset (or (and tile (plist-get tile :preset)) "quick-inbox"))
         (active (and tile (plist-get tile :active) t))
         (raw-sub (or (and tile (plist-get tile :subtitle)) ""))
         (subtitle
          (cond
           ((equal preset "screentime-status")
            (let ((ms (or (plist-get jetpacs-screentime--state :total-ms) 0))
                  (opens (or (plist-get jetpacs-screentime--state
                                        :total-launches)
                             0)))
              (if (> opens 0)
                  (format "%s · %d opens"
                          (jetpacs-screentime-format-duration ms) opens)
                (jetpacs-screentime-format-duration ms))))
           ((equal preset "focus-toggle")
            (if active "Focus ON (DND)" "Tap for Focus"))
           ((equal preset "sync-calendar")
            (let ((evs (plist-get jetpacs-automations--state :calendar-events)))
              (if evs
                  (format "%d events synced" (length evs))
                "Tap to sync Agenda")))
           ((equal preset "health-steps")
            (let ((steps (plist-get jetpacs-automations--state :health-steps)))
              (if (numberp steps)
                  (format "%d / %d steps" steps jetpacs-automations-steps-goal)
                "Tap to refresh steps")))
           ((not (string-empty-p raw-sub)) raw-sub)
           (t nil)))
         (on-tap
          (pcase preset
            ("open-glasspane" (jetpacs-surface-open "app:glasspane"))
            ("open-automations"
             (jetpacs-surface-open (concat "app:" jetpacs-automations-owner)))
            (_ (jetpacs-action "jetpacs.automations.tile-tap")))))
    (jetpacs-tile-surface
     label
     :subtitle subtitle
     :active (jetpacs-bool active)
     :on-tap on-tap)))

(defun jetpacs-automations-sync-tiles (&optional surface)
  "Register and push enabled `tile:custom1'..`5' slots to the Companion."
  (interactive)
  (let ((client (jetpacs-client)))
    (when (and client (jetpacs-granted-p "surfaces.tile" client))
      (with-jetpacs-owner jetpacs-automations-owner
        (dolist (tile jetpacs-automations-tiles)
          (let* ((slot (plist-get tile :slot))
                 (tile-surface (jetpacs-automations--tile-surface-id slot)))
            (if (plist-get tile :enabled)
                (progn
                  (jetpacs-shell-define-root
                   tile-surface
                   (lambda () (jetpacs-automations--build-tile-spec slot)))
                  (ignore-errors (jetpacs-shell-push tile-surface)))
              (ignore-errors (jetpacs-shell-remove-root tile-surface)))))))
    (when surface
      (jetpacs-buffer-defer-view-refresh surface))))

(defun jetpacs-automations--persist-tiles ()
  "Persist `jetpacs-automations-tiles' via Customize when available."
  (ignore-errors
    (jetpacs-settings-save-variable
     'jetpacs-automations-tiles jetpacs-automations-tiles)))

(defun jetpacs-automations--execute-tile (slot &optional surface)
  "Execute the action configured on Quick Settings tile SLOT."
  (let* ((tile (cl-find slot jetpacs-automations-tiles
                        :key (lambda (row) (plist-get row :slot))
                        :test #'equal))
         (preset (and tile (plist-get tile :preset)))
         (arg (string-trim (or (and tile (plist-get tile :arg)) "")))
         (label (or (and tile (plist-get tile :label)) slot))
         (client (jetpacs-client)))
    (when tile
      (let ((summary
             (pcase preset
               ("quick-inbox"
                (let ((p (jetpacs-automations--capture-to-inbox
                          (list :id (concat "tile-" slot)
                                :name label
                                :action-arg (if (string-empty-p arg)
                                                (format "Quick capture (%s)"
                                                        label)
                                              arg))
                          (concat "tile:" slot))))
                  (when (and client (jetpacs-granted-p "capabilities" client))
                    (ignore-errors
                      (ebp-client-capability-invoke
                       client "vibrate" :args '(:ms 100))))
                  (format "Captured TODO to %s" (file-name-nondirectory p))))
               ("focus-toggle"
                (let ((next-active (not (plist-get tile :active))))
                  (setq jetpacs-automations-tiles
                        (mapcar (lambda (row)
                                  (if (equal (plist-get row :slot) slot)
                                      (let ((c (copy-sequence row)))
                                        (setq c (plist-put c :active next-active))
                                        (setq c (plist-put
                                                 c :subtitle
                                                 (if next-active
                                                     "Focus ON (DND)"
                                                   "Tap for Focus")))
                                        c)
                                    row))
                                jetpacs-automations-tiles))
                  (jetpacs-automations--persist-tiles)
                  (when (and client (jetpacs-granted-p "capabilities" client))
                    (ignore-errors
                      (ebp-client-capability-invoke
                       client "dnd.set"
                       :args (list :mode (if next-active "priority" "off"))))
                    (ignore-errors
                      (ebp-client-capability-invoke
                       client "vibrate" :args '(:ms 120))))
                  (if next-active
                      "Focus Mode ON (DND Priority)"
                    "Focus Mode OFF (DND Restored)")))
               ("screentime-status"
                (jetpacs-screentime-refresh
                 (lambda (_st)
                   (jetpacs-automations-sync-tiles surface))
                 surface)
                (when (and client (jetpacs-granted-p "capabilities" client))
                  (ignore-errors
                    (ebp-client-capability-invoke
                     client "vibrate" :args '(:ms 80))))
                "Refreshed screen time & synced habits")
               ("sync-calendar"
                (jetpacs-automations-sync-calendar
                 (lambda (_evs)
                   (jetpacs-automations-sync-tiles surface))
                 surface)
                (when (and client (jetpacs-granted-p "capabilities" client))
                  (ignore-errors
                    (ebp-client-capability-invoke
                     client "vibrate" :args '(:ms 80))))
                "Synced device Calendar to calendar.org")
               ("health-steps"
                (jetpacs-automations-refresh-health
                 (lambda (_steps)
                   (jetpacs-automations-sync-tiles surface))
                 surface)
                (when (and client (jetpacs-granted-p "capabilities" client))
                  (ignore-errors
                    (ebp-client-capability-invoke
                     client "vibrate" :args '(:ms 80))))
                "Refreshed daily steps & logged to health.org")
               ("run-rule"
                (let ((rule (or (cl-find arg jetpacs-automations-rules
                                         :key (lambda (r) (plist-get r :id))
                                         :test #'equal)
                                (car jetpacs-automations-rules))))
                  (if rule
                      (jetpacs-automations--execute-rule
                       rule (concat "tile:" slot) t)
                    "No matching automation rule found")))
               ("open-glasspane"
                "Opened Glasspane")
               ("open-automations"
                "Opened Automation Studio")
               (_ "Tile action executed"))))
        (jetpacs-automations-sync-tiles surface)
        summary))))

;;;; Phase 3: CalendarContract -> Org Agenda Sync (`calendar.events')

(defun jetpacs-automations--start-of-today-ms ()
  "Return epoch milliseconds for 00:00:00 in the local timezone today."
  (let* ((decoded (decode-time))
         (midnight (encode-time 0 0 0
                                (decoded-time-day decoded)
                                (decoded-time-month decoded)
                                (decoded-time-year decoded))))
    (floor (* 1000 (float-time midnight)))))

(defun jetpacs-automations--calendar-path ()
  "Return the absolute path to `jetpacs-automations-calendar-file'."
  (let ((root (or (bound-and-true-p org-directory)
                  (car (bound-and-true-p ebp-org-roots))
                  user-emacs-directory)))
    (expand-file-name jetpacs-automations-calendar-file root)))

(defun jetpacs-automations--format-calendar-timestamp (begin-ms end-ms all-day)
  "Format BEGIN-MS and END-MS as an active Org timestamp string."
  (let* ((start-sec (/ (max 0 begin-ms) 1000))
         (end-sec (/ (max begin-ms end-ms) 1000))
         (start-day (format-time-string "%Y-%m-%d %a" start-sec))
         (end-day (format-time-string "%Y-%m-%d %a" end-sec)))
    (cond
     (all-day
      (format "<%s>" start-day))
     ((equal start-day end-day)
      (format "<%s %s-%s>"
              start-day
              (format-time-string "%H:%M" start-sec)
              (format-time-string "%H:%M" end-sec)))
     (t
      (format "<%s %s>--<%s %s>"
              start-day
              (format-time-string "%H:%M" start-sec)
              end-day
              (format-time-string "%H:%M" end-sec))))))

(defun jetpacs-automations--upsert-calendar-events (events)
  "Upsert calendar event plists EVENTS into `calendar.org' for Org Agenda."
  (let* ((path (jetpacs-automations--calendar-path))
         (dir (file-name-directory path))
         (now-stamp (format-time-string "[%Y-%m-%d %a %H:%M]")))
    (unless (file-directory-p dir)
      (make-directory dir t))
    (unless (file-exists-p path)
      (with-temp-file path
        (insert "#+TITLE: Device Calendar (Synced by Jetpacs)\n"
                "#+STARTUP: overview\n\n"
                "* Device Calendar :calendar:\n")))
    (with-current-buffer (find-file-noselect path)
      (unless (derived-mode-p 'org-mode)
        (org-mode))
      (save-excursion
        (save-restriction
          (widen)
          (goto-char (point-min))
          (unless (re-search-forward
                   "^\\*+[ \t]+Device Calendar\\b" nil t)
            (goto-char (point-max))
            (unless (bolp) (insert "\n"))
            (insert "\n* Device Calendar :calendar:\n"))
          (dolist (ev events)
            (let* ((event-id (or (plist-get ev :event_id) 0))
                   (begin-ms (or (plist-get ev :begin_ms) 0))
                   (end-ms (or (plist-get ev :end_ms) begin-ms))
                   (all-day (eq (plist-get ev :all_day) t))
                   (raw-title (string-trim
                               (or (plist-get ev :title) "Calendar Event")))
                   (title (replace-regexp-in-string
                           "[\r\n]+" " "
                           (if (string-empty-p raw-title)
                               "Calendar Event"
                             raw-title)))
                   (cal-id (or (plist-get ev :calendar_id) "0"))
                   (cal-name (replace-regexp-in-string
                              "[\r\n]+" " "
                              (or (plist-get ev :calendar_name) "Calendar")))
                   (location (replace-regexp-in-string
                              "[\r\n]+" " "
                              (string-trim (or (plist-get ev :location) ""))))
                   (inst-key (format "%s:%s" event-id begin-ms))
                   (org-ts (jetpacs-automations--format-calendar-timestamp
                            begin-ms end-ms all-day))
                   (entry-text
                    (concat
                     (format "** %s :calendar:\n" title)
                     (format "%s\n" org-ts)
                     ":PROPERTIES:\n"
                     (format ":CALENDAR_INSTANCE_KEY: %s\n" inst-key)
                     (format ":CALENDAR_EVENT_ID: %s\n" event-id)
                     (format ":CALENDAR_ID: %s\n" cal-id)
                     (format ":CALENDAR_NAME: %s\n" cal-name)
                     (if (string-empty-p location)
                         ""
                       (format ":LOCATION: %s\n" location))
                     (format ":LAST_SYNCED: %s\n" now-stamp)
                     ":END:\n")))
              (goto-char (point-min))
              (if (re-search-forward
                   (format "^[ \t]*:CALENDAR_INSTANCE_KEY:[ \t]+%s[ \t]*$"
                           (regexp-quote inst-key))
                   nil t)
                  (progn
                    (org-back-to-heading t)
                    (let ((beg (point))
                          (end (save-excursion
                                 (org-end-of-subtree t t)
                                 (point))))
                      (delete-region beg end)
                      (insert entry-text)))
                (goto-char (point-max))
                (unless (bolp) (insert "\n"))
                (insert entry-text))))))
      (let ((inhibit-message t))
        (save-buffer)))
    (when (and (boundp 'org-agenda-files)
               (listp org-agenda-files)
               (not (member path org-agenda-files)))
      (add-to-list 'org-agenda-files path t))
    path))

(defun jetpacs-automations-sync-calendar (&optional callback surface)
  "Query `calendar.events' from the Companion and sync into `calendar.org'."
  (interactive)
  (let ((client (jetpacs-client)))
    (when (and client (jetpacs-granted-p "capabilities" client))
      (let* ((today-ms (jetpacs-automations--start-of-today-ms))
             (days (max 1 (min 365 (or jetpacs-automations-calendar-lookahead-days
                                       90))))
             (start-ms (max 0 (- today-ms (* 90 86400 1000))))
             (end-ms (+ today-ms (* days 86400 1000))))
        (condition-case nil
            (ebp-client-capability-invoke
             client "calendar.events"
             :args (list :start_ms start-ms
                         :end_ms end-ms
                         :limit 50)
             :callback
             (lambda (result err)
               (if err
                   (let ((code (plist-get err :code))
                         (next (copy-sequence jetpacs-automations--state)))
                     (when (eql code 1002)
                       (setq next (plist-put next :calendar-permission-needed t))
                       (setq jetpacs-automations--state next))
                     (when surface
                       (jetpacs-buffer-defer-view-refresh surface)))
                 (let ((events (append (plist-get result :events) nil)))
                   (ignore-errors
                     (jetpacs-automations--upsert-calendar-events events))
                   (let ((next (copy-sequence jetpacs-automations--state)))
                     (setq next (plist-put next :calendar-events events))
                     (setq next (plist-put next :calendar-last-sync
                                           (format-time-string "%H:%M:%S")))
                     (setq next (plist-put next :calendar-permission-needed nil))
                     (setq jetpacs-automations--state next))
                   (when surface
                     (jetpacs-buffer-defer-view-refresh surface))
                   (when callback
                     (funcall callback events))))))
          (error nil))))))

;;;; Phase 4: Health Connect & Hardware Step Counter (`health.steps')

(defun jetpacs-automations--health-path ()
  "Return the absolute path to `jetpacs-automations-health-file'."
  (let ((root (or (bound-and-true-p org-directory)
                  (car (bound-and-true-p ebp-org-roots))
                  user-emacs-directory)))
    (expand-file-name jetpacs-automations-health-file root)))

(defun jetpacs-automations-ensure-steps-habit (&optional goal-steps)
  "Create or update the `:STYLE: habit' step goal in `health.org'."
  (let* ((goal (max 500 (or goal-steps jetpacs-automations-steps-goal 8000)))
         (path (jetpacs-automations--health-path))
         (dir (file-name-directory path))
         (today (format-time-string "%Y-%m-%d %a")))
    (unless (file-directory-p dir)
      (make-directory dir t))
    (unless (file-exists-p path)
      (with-temp-file path
        (insert "#+TITLE: Health & Activity Habits (Jetpacs)\n"
                "#+STARTUP: overview\n\n"
                "* Physical Activity Habits :health:habit:\n")))
    (with-current-buffer (find-file-noselect path)
      (unless (derived-mode-p 'org-mode)
        (org-mode))
      (save-excursion
        (save-restriction
          (widen)
          (goto-char (point-min))
          (if (re-search-forward
               "^[ \t]*:HEALTH_METRIC:[ \t]+steps[ \t]*$" nil t)
              (progn
                (org-back-to-heading t)
                (let ((end (save-excursion (org-end-of-subtree t t) (point))))
                  (when (re-search-forward
                         "^[ \t]*:HEALTH_GOAL_STEPS:[ \t]+\\([0-9]+\\)" end t)
                    (replace-match (number-to-string goal) t t nil 1))))
            (goto-char (point-max))
            (unless (bolp) (insert "\n"))
            (insert
             (format "** TODO Daily Step Goal (%d steps) :habit:health:\n"
                     goal)
             (format "SCHEDULED: <%s .+1d>\n" today)
             ":PROPERTIES:\n"
             ":STYLE: habit\n"
             ":HEALTH_METRIC: steps\n"
             (format ":HEALTH_GOAL_STEPS: %d\n" goal)
             ":END:\n"))))
      (let ((inhibit-message t))
        (save-buffer)))
    (when (and (boundp 'org-agenda-files)
               (listp org-agenda-files)
               (not (member path org-agenda-files)))
      (add-to-list 'org-agenda-files path t))
    path))

(defun jetpacs-automations-log-steps-to-org (steps source &optional date-str)
  "Upsert today's STEPS and SOURCE into `health.org' and evaluate step habit."
  (let* ((path (jetpacs-automations-ensure-steps-habit))
         (day (or date-str (format-time-string "%Y-%m-%d")))
         (goal (max 500 (or jetpacs-automations-steps-goal 8000)))
         (pct (round (* 100.0 (/ (float steps) (float goal)))))
         (status (if (>= steps goal) "GOAL MET" (format "%d%%" pct)))
         (row-line (format "| %s | %d | %d | %s | %s |"
                           day steps goal (or source "sensor") status))
         (habit-done nil)
         (habit-ref nil))
    (with-current-buffer (find-file-noselect path)
      (unless (derived-mode-p 'org-mode)
        (org-mode))
      (save-excursion
        (save-restriction
          (widen)
          (goto-char (point-min))
          (unless (re-search-forward
                   "^\\*+[ \t]+Daily Activity Log\\b" nil t)
            (goto-char (point-max))
            (unless (bolp) (insert "\n"))
            (insert "\n* Daily Activity Log :health:\n"
                    "| Date | Steps | Goal | Source | Status |\n"
                    "|------+-------+------+--------+--------|\n"))
          (goto-char (point-min))
          (if (re-search-forward
               (format "^|[ \t]*%s[ \t]*|.*$" (regexp-quote day)) nil t)
              (replace-match row-line t t)
            (goto-char (point-max))
            (unless (bolp) (insert "\n"))
            (insert row-line "\n"))
          ;; If daily steps meet or exceed the goal, locate the step habit ref
          ;; if it is still scheduled for today or earlier.
          (when (>= steps goal)
            (goto-char (point-min))
            (when (re-search-forward
                   "^[ \t]*:HEALTH_METRIC:[ \t]+steps[ \t]*$" nil t)
              (org-back-to-heading t)
              (let ((sched (org-entry-get (point) "SCHEDULED")))
                (when (and sched
                           (string-match "\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)"
                                         sched)
                           (not (string-greaterp (match-string 1 sched) day)))
                  (setq habit-ref (ebp-org-ref-at-point))))))))
      (let ((inhibit-message t))
        (save-buffer)))
    (when habit-ref
      (condition-case nil
          (progn
            (ebp-org-toggle-todo habit-ref 'habits "DONE")
            (setq habit-done t))
        (error nil)))
    (cons path habit-done)))

(defun jetpacs-automations-refresh-health (&optional callback surface)
  "Query `health.steps' from the Companion and update `health.org'."
  (interactive)
  (let ((client (jetpacs-client)))
    (when (and client (jetpacs-granted-p "capabilities" client))
      (let ((start-ms (jetpacs-automations--start-of-today-ms))
            (end-ms (floor (* 1000 (float-time)))))
        (condition-case nil
            (ebp-client-capability-invoke
             client "health.steps"
             :args (list :start_ms start-ms :end_ms end-ms)
             :callback
             (lambda (result err)
               (if err
                   (let ((code (plist-get err :code))
                         (next (copy-sequence jetpacs-automations--state)))
                     (when (eql code 1002)
                       (setq next (plist-put next :health-permission-needed t))
                       (setq jetpacs-automations--state next))
                     (when surface
                       (jetpacs-buffer-defer-view-refresh surface)))
                 (let ((steps (or (plist-get result :steps) 0))
                       (sensor-steps (or (plist-get result :sensor_steps) 0))
                       (source (or (plist-get result :source) "sensor")))
                   (ignore-errors
                     (jetpacs-automations-log-steps-to-org steps source))
                   (let ((next (copy-sequence jetpacs-automations--state)))
                     (setq next (plist-put next :health-steps steps))
                     (setq next (plist-put next :health-sensor-steps sensor-steps))
                     (setq next (plist-put next :health-source source))
                     (setq next (plist-put next :health-last-sync
                                           (format-time-string "%H:%M:%S")))
                     (setq next (plist-put next :health-permission-needed nil))
                     (setq jetpacs-automations--state next))
                   (when surface
                     (jetpacs-buffer-defer-view-refresh surface))
                   (when callback
                     (funcall callback steps))))))
          (error nil))))))

;;;; Formatting Live Sensor Chips (Pure)

(defun jetpacs-automations--sensor-chips (states)
  "Build a list of status chips from sampled `state.get' STATES plist."
  (if (not (consp states))
      (list (jetpacs-chip "Sensors: tap Refresh to sample live state"
                          :icon "sensors"))
    (let (chips)
      (when-let* ((bat (plist-get states :battery.level))
                  (lvl (plist-get bat :level)))
        (let* ((pwr (plist-get states :power))
               (pstate (and (consp pwr) (plist-get pwr :state)))
               (plug (and (consp pwr) (plist-get pwr :plug))))
          (push (jetpacs-chip
                 (format "Battery: %d%%%s"
                         lvl
                         (if (equal pstate "connected")
                             (format " (Charging%s)"
                                     (if plug (concat " " (upcase plug)) ""))
                           ""))
                 :icon "battery_charging_full"
                 :selected (jetpacs-bool (equal pstate "connected")))
                chips)))
      (when-let* ((scr (plist-get states :screen))
                  (st (plist-get scr :state)))
        (push (jetpacs-chip (format "Screen: %s" (capitalize st))
                            :icon "smartphone"
                            :selected (jetpacs-bool (equal st "unlocked")))
              chips))
      (when-let* ((net (plist-get states :network)))
        (let* ((conn (eq (plist-get net :connected) t))
               (trans (append (plist-get net :transports) nil)))
          (push (jetpacs-chip
                 (if conn
                     (format "Network: %s"
                             (if trans
                                 (string-join (mapcar #'capitalize trans) ", ")
                               "Connected"))
                   "Network: Offline")
                 :icon "wifi"
                 :selected (jetpacs-bool conn))
                chips)))
      (when-let* ((hs (plist-get states :headset))
                  (st (plist-get hs :state)))
        (push (jetpacs-chip (format "Headset: %s" (capitalize st))
                            :icon "headphones"
                            :selected (jetpacs-bool (equal st "plugged")))
              chips))
      (when-let* ((cal (plist-get states :calendar.event)))
        (let ((ongoing (eq (plist-get cal :ongoing) t)))
          (push (jetpacs-chip
                 (if ongoing "Calendar: Event Ongoing" "Calendar: Free")
                 :icon "event"
                 :selected (jetpacs-bool ongoing))
                chips)))
      (when-let* ((air (plist-get states :airplane))
                  (st (plist-get air :state)))
        (push (jetpacs-chip (format "Airplane: %s" (capitalize st))
                            :icon "flight"
                            :selected (jetpacs-bool (equal st "on")))
              chips))
      (nreverse chips))))

;;;; Deterministic UI Builders

(defun jetpacs-automations--rule-card (rule)
  "Render one Tasker-style rule card for RULE."
  (let* ((id (or (plist-get rule :id) "rule"))
         (name (or (plist-get rule :name) "Untitled Rule"))
         (enabled (and (plist-get rule :enabled) t))
         (trig-label (jetpacs-automations--preset-label
                      jetpacs-automations--trigger-presets
                      (plist-get rule :trigger-preset)
                      "Manual Trigger"))
         (cond-label (jetpacs-automations--preset-label
                      jetpacs-automations--condition-presets
                      (plist-get rule :condition-preset)
                      "Always"))
         (eff-label (jetpacs-automations--preset-label
                     jetpacs-automations--device-effects
                     (plist-get rule :device-effect)
                     "None"))
         (org-label (jetpacs-automations--preset-label
                     jetpacs-automations--org-actions
                     (plist-get rule :org-action)
                     "None"))
         (arg (string-trim (or (plist-get rule :action-arg) ""))))
    (jetpacs-with-attrs
     (jetpacs-card
      (jetpacs-column
       (jetpacs-row
        (jetpacs-icon (if enabled "bolt" "pause_circle")
                      :size 20
                      :color (if enabled "primary" "outline"))
        (jetpacs-with-attrs
         (jetpacs-text (jetpacs-scalar-text name) :style "title")
         :weight 1)
        (jetpacs-chip
         (if enabled "Armed" "Paused")
         :selected (jetpacs-bool enabled)
         :on-tap (jetpacs-action "jetpacs.automations.toggle-rule"
                                 :args (list :id id)))
        :align "center" :spacing 8)
       (jetpacs-text (format "WHEN: %s" trig-label) :style "body")
       (jetpacs-text (format "IF: %s" cond-label)
                     :style "caption" :color "outline")
       (jetpacs-text (format "DEVICE: %s · ORG: %s" eff-label org-label)
                     :style "caption" :color "primary")
       (if (not (string-empty-p arg))
           (jetpacs-text (format "Arg: %s" arg)
                         :style "caption" :color "outline")
         (jetpacs-spacer :height 1))
       (jetpacs-flow-row
        (jetpacs-button
         "Test Now"
         (jetpacs-action "jetpacs.automations.test-rule"
                         :args (list :id id))
         :icon "play_arrow" :variant "tonal")
        (jetpacs-button
         "Edit"
         (jetpacs-action "jetpacs.automations.edit-rule"
                         :args (list :id id))
         :icon "edit" :variant "text")
        (jetpacs-button
         "Delete"
         (jetpacs-action "jetpacs.automations.delete-rule"
                         :args (list :id id))
         :icon "delete" :variant "text")
        :spacing 8 :run-spacing 8)
       :spacing 6))
     :key (jetpacs-wire-id "auto-rule" id))))

(defun jetpacs-automations--tile-row (tile)
  "Render one configurable Quick Settings tile row in Automation Studio."
  (let* ((slot (or (plist-get tile :slot) "custom1"))
         (num (jetpacs-automations--tile-slot-number slot))
         (enabled (and (plist-get tile :enabled) t))
         (label (or (plist-get tile :label) (format "Jetpacs %s" num)))
         (preset (or (plist-get tile :preset) "quick-inbox"))
         (preset-label (jetpacs-automations--preset-label
                        jetpacs-automations--tile-presets
                        preset "Quick Capture"))
         (subtitle (or (plist-get tile :subtitle) "")))
    (jetpacs-column
     (jetpacs-row
      (jetpacs-icon "dashboard_customize" :size 18
                    :color (if enabled "primary" "outline"))
      (jetpacs-with-attrs
       (jetpacs-column
        (jetpacs-text
         (format "Tile %s: %s%s"
                 num label
                 (if (string-empty-p subtitle)
                     ""
                   (format " (%s)" subtitle)))
         :style "body")
        (jetpacs-text preset-label :style "caption" :color "outline")
        :spacing 2)
       :weight 1)
      (jetpacs-chip
       (if enabled "Active" "Off")
       :selected (jetpacs-bool enabled)
       :on-tap (jetpacs-action "jetpacs.automations.toggle-tile"
                               :args (list :slot slot)))
      :align "center" :spacing 8)
     (jetpacs-flow-row
      (jetpacs-button
       "Test Tap"
       (jetpacs-action "jetpacs.automations.tile-tap"
                       :args (list :tile slot))
       :icon "touch_app" :variant "tonal")
      (jetpacs-button
       "Configure Tile"
       (jetpacs-action "jetpacs.automations.edit-tile"
                       :args (list :slot slot))
       :icon "edit" :variant "text")
      :spacing 8 :run-spacing 8)
     (jetpacs-divider)
     :spacing 6)))

(defun jetpacs-automations--tiles-card ()
  "Render the Android Quick Settings Tiles (`tile:custom1'..`5') card."
  (let ((active-tiles (cl-count-if (lambda (row) (plist-get row :enabled))
                                   jetpacs-automations-tiles)))
    (jetpacs-with-attrs
     (jetpacs-card
      (apply
       #'jetpacs-column
       (append
        (list
         (jetpacs-row
          (jetpacs-icon "grid_view" :size 20 :color "primary")
          (jetpacs-with-attrs
           (jetpacs-column
            (jetpacs-text
             (format "Quick Settings Tiles · %d / 5 Active" active-tiles)
             :style "title")
            (jetpacs-text
             "Add Jetpacs 1-5 in your Android pull-down shade and assign any action below."
             :style "caption" :color "outline")
            :spacing 2)
           :weight 1)
          (jetpacs-button
           "Push Tiles"
           (jetpacs-action "jetpacs.automations.sync-tiles")
           :icon "publish" :variant "tonal")
          :align "center" :spacing 8))
        (mapcar #'jetpacs-automations--tile-row jetpacs-automations-tiles)
        (list :spacing 8))))
     :key "jetpacs-automations-tiles")))

(defun jetpacs-automations--calendar-event-row (ev)
  "Render one synced calendar event preview row inside Automation Studio."
  (let* ((title (or (plist-get ev :title) "Calendar Event"))
         (begin-ms (or (plist-get ev :begin_ms) 0))
         (end-ms (or (plist-get ev :end_ms) begin-ms))
         (all-day (eq (plist-get ev :all_day) t))
         (cal-name (or (plist-get ev :calendar_name) "Calendar"))
         (location (string-trim (or (plist-get ev :location) "")))
         (ts (jetpacs-automations--format-calendar-timestamp
              begin-ms end-ms all-day)))
    (jetpacs-row
     (jetpacs-icon "event" :size 16 :color "primary")
     (jetpacs-with-attrs
      (jetpacs-column
       (jetpacs-text (jetpacs-scalar-text title) :style "body")
       (jetpacs-text
        (if (string-empty-p location)
            (format "%s · %s" ts cal-name)
          (format "%s · %s · %s" ts cal-name location))
        :style "caption" :color "outline")
       :spacing 2)
      :weight 1)
     :align "center" :spacing 8)))

(defun jetpacs-automations--calendar-card ()
  "Render the Phase 3 Calendar & Org Agenda Sync (`calendar.events') card."
  (let* ((events (plist-get jetpacs-automations--state :calendar-events))
         (last-sync (plist-get jetpacs-automations--state :calendar-last-sync))
         (perm-needed (plist-get jetpacs-automations--state
                                 :calendar-permission-needed))
         (days (or jetpacs-automations-calendar-lookahead-days 14))
         (preview (seq-take events 4)))
    (jetpacs-with-attrs
     (jetpacs-card
      (apply
       #'jetpacs-column
       (append
        (list
         (jetpacs-row
          (jetpacs-icon "calendar_month" :size 20 :color "primary")
          (jetpacs-with-attrs
           (jetpacs-column
            (jetpacs-text
             (format "Calendar & Org Agenda Sync · %d Events"
                     (length events))
             :style "title")
            (jetpacs-text
             (format "Next %d days -> %s%s"
                     days
                     jetpacs-automations-calendar-file
                     (if last-sync
                         (format " (synced %s)" last-sync)
                       ""))
             :style "caption" :color "outline")
            :spacing 2)
           :weight 1)
          (jetpacs-chip
           (if jetpacs-automations-calendar-auto-sync "Auto-Sync" "Manual")
           :selected (jetpacs-bool jetpacs-automations-calendar-auto-sync)
           :on-tap (jetpacs-action "jetpacs.automations.configure-calendar"))
          :align "center" :spacing 8))
        (when perm-needed
          (list
           (jetpacs-row
            (jetpacs-icon "lock" :size 16 :color "error")
            (jetpacs-with-attrs
             (jetpacs-text
              "Calendar permission (`READ_CALENDAR') is required to sync device meetings into Org Agenda."
              :style "caption" :color "error")
             :weight 1)
            (jetpacs-button
             "Grant Access"
             (jetpacs-action "jetpacs.automations.grant-calendar")
             :variant "tonal")
            :align "center" :spacing 8)))
        (if preview
            (mapcar #'jetpacs-automations--calendar-event-row preview)
          (list
           (jetpacs-text
            "Tap Sync Calendar to import upcoming device meetings into Org Agenda."
            :style "caption" :color "outline")))
        (list
         (jetpacs-flow-row
          (jetpacs-button
           "Sync Calendar"
           (jetpacs-action "jetpacs.automations.sync-calendar")
           :icon "sync" :variant "filled")
          (jetpacs-button
           "Configure Sync"
           (jetpacs-action "jetpacs.automations.configure-calendar")
           :icon "tune" :variant "tonal")
          (jetpacs-button
           "Open calendar.org"
           (jetpacs-shell-action-opening-surface
            "jetpacs.automations.open-calendar-org" "app:jetpacs.files")
           :icon "description" :variant "text")
          :spacing 8 :run-spacing 8)
         :spacing 8))))
     :key "jetpacs-automations-calendar")))

(defun jetpacs-automations--health-card ()
  "Render the Phase 4 Health Connect & Step Counter (`health.steps') card."
  (let* ((steps (or (plist-get jetpacs-automations--state :health-steps) 0))
         (sensor-steps (or (plist-get jetpacs-automations--state
                                      :health-sensor-steps)
                           0))
         (source (or (plist-get jetpacs-automations--state :health-source)
                     "sensor"))
         (last-sync (plist-get jetpacs-automations--state :health-last-sync))
         (perm-needed (plist-get jetpacs-automations--state
                                 :health-permission-needed))
         (goal (max 500 (or jetpacs-automations-steps-goal 8000)))
         (ratio (min 1.0 (max 0.0 (/ (float steps) (float goal)))))
         (pct (round (* 100.0 (/ (float steps) (float goal)))))
         (source-label
          (pcase source
            ("combined" "Health Connect + Hardware Step Sensor")
            ("health_connect" "Health Connect")
            (_ "Hardware Step Counter Sensor"))))
    (jetpacs-with-attrs
     (jetpacs-card
      (apply
       #'jetpacs-column
       (append
        (list
         (jetpacs-row
          (jetpacs-icon "directions_walk" :size 20 :color "primary")
          (jetpacs-with-attrs
           (jetpacs-column
            (jetpacs-text
             (format "Health Connect & Steps · %d / %d (%d%%)"
                     steps goal pct)
             :style "title")
            (jetpacs-text
             (format "%s · Pedometer since boot: %d%s"
                     source-label
                     sensor-steps
                     (if last-sync
                         (format " (updated %s)" last-sync)
                       ""))
             :style "caption" :color "outline")
            :spacing 2)
           :weight 1)
          (jetpacs-chip
           (if (>= steps goal) "Goal Met" "In Progress")
           :selected (jetpacs-bool (>= steps goal)))
          :align "center" :spacing 8)
         (jetpacs-progress :value ratio))
        (when perm-needed
          (list
           (jetpacs-row
            (jetpacs-icon "lock" :size 16 :color "error")
            (jetpacs-with-attrs
             (jetpacs-text
              "Activity Recognition or Health Connect permission is required to read your daily step counter."
              :style "caption" :color "error")
             :weight 1)
            (jetpacs-button
             "Health Connect"
             (jetpacs-action "jetpacs.automations.open-health-connect")
             :variant "tonal")
            :align "center" :spacing 8)))
        (list
         (jetpacs-flow-row
          (jetpacs-button
           "Refresh Steps"
           (jetpacs-action "jetpacs.automations.refresh-health")
           :icon "refresh" :variant "filled")
          (jetpacs-button
           "Step Goal & Habit"
           (jetpacs-action "jetpacs.automations.configure-health")
           :icon "flag" :variant "tonal")
          (jetpacs-button
           "Health Connect"
           (jetpacs-action "jetpacs.automations.open-health-connect")
           :icon "health_and_safety" :variant "text")
          (jetpacs-button
           "Open health.org"
           (jetpacs-shell-action-opening-surface
            "jetpacs.automations.open-health-org" "app:jetpacs.files")
           :icon "description" :variant "text")
          :spacing 8 :run-spacing 8)
         :spacing 8))))
     :key "jetpacs-automations-health")))

(defun jetpacs-automations-screen (&optional back)
  "Build the deterministic Automation Studio root screen."
  (let* ((enabled-count (cl-count-if (lambda (r) (plist-get r :enabled))
                                     jetpacs-automations-rules))
         (total-count (length jetpacs-automations-rules))
         (synced-count (or (plist-get jetpacs-automations--state :synced-count)
                           0))
         (sync-err (plist-get jetpacs-automations--state :sync-error))
         (states (plist-get jetpacs-automations--state :states))
         (last-events (plist-get jetpacs-automations--state :last-events)))
    (jetpacs-chrome-screen
     "Automation Studio"
     (apply
      #'jetpacs-lazy-column
      (append
       (list
        ;; 1. Studio Overview & Quick Actions Card
        (jetpacs-with-attrs
         (jetpacs-card
          (jetpacs-column
           (jetpacs-row
            (jetpacs-icon "bolt" :size 22 :color "primary")
            (jetpacs-with-attrs
             (jetpacs-column
              (jetpacs-text
               (format "Tasker Profiles · %d / %d Armed"
                       enabled-count total-count)
               :style "title")
              (jetpacs-text
               (if sync-err
                   (format "Sync error: %s" sync-err)
                 (format "%d active trigger%s registered on Companion"
                         synced-count (if (= synced-count 1) "" "s")))
               :style "caption"
               :color (if sync-err "error" "outline"))
              :spacing 2)
             :weight 1)
            (jetpacs-icon-button
             "refresh"
             (jetpacs-action "jetpacs.automations.refresh")
             :content-description "Sync triggers and refresh sensors")
            :align "center" :spacing 8)
           (jetpacs-flow-row
            (jetpacs-button
             "New Automation Rule"
             (jetpacs-action "jetpacs.automations.new-rule")
             :icon "add" :variant "filled")
            (jetpacs-button
             "Sync Rules to Phone"
             (jetpacs-action "jetpacs.automations.sync")
             :icon "sync" :variant "tonal")
            :spacing 8 :run-spacing 8)
           :spacing 10))
         :key "jetpacs-automations-overview")
        ;; 2. Live Device Sensor & State Inspector Card
        (jetpacs-with-attrs
         (jetpacs-card
          (jetpacs-column
           (jetpacs-row
            (jetpacs-icon "sensors" :size 18 :color "primary")
            (jetpacs-with-attrs
             (jetpacs-text "Live Device Sensors & State (`state.get')"
                           :style "label")
             :weight 1)
            :align "center" :spacing 8)
           (apply #'jetpacs-flow-row
                  (append (jetpacs-automations--sensor-chips states)
                          (list :spacing 6 :run-spacing 6)))
           :spacing 8))
         :key "jetpacs-automations-sensors")
        ;; 3. Android Quick Settings Tiles Card (`tile:custom1'..`5')
        (jetpacs-automations--tiles-card)
        ;; 4. CalendarContract -> Org Agenda Sync Card (`calendar.events')
        (jetpacs-automations--calendar-card)
        ;; 5. Health Connect & Step Counter Card (`health.steps')
        (jetpacs-automations--health-card))
       ;; 6. Recent Firing Log (if any)
       (when last-events
         (list
          (jetpacs-with-attrs
           (jetpacs-card
            (apply
             #'jetpacs-column
             (append
              (list (jetpacs-text "Recent Rule Executions" :style "label"))
              (mapcar
               (lambda (ev)
                 (jetpacs-row
                  (jetpacs-with-attrs
                   (jetpacs-text
                    (format "%s · %s"
                            (or (plist-get ev :time) "")
                            (or (plist-get ev :name) ""))
                    :style "body")
                   :weight 1)
                  (jetpacs-text (or (plist-get ev :summary) "")
                                :style "caption" :color "outline")
                  :align "center" :spacing 8))
               last-events)
              (list :spacing 6))))
           :key "jetpacs-automations-log")))
       ;; 5. Rule Cards
       (if (null jetpacs-automations-rules)
           (list (jetpacs-empty-state
                  :icon "bolt"
                  :title "No automation rules"
                  :caption "Tap New Automation Rule to create a Tasker profile"))
         (mapcar #'jetpacs-automations--rule-card jetpacs-automations-rules))
       (list :spacing 10)))
     :back back)))

;;;; Rule Builder Dialog

(defun jetpacs-automations--catalog-options (catalog)
  "Build `jetpacs-enum-option' items from CATALOG."
  (mapcar (lambda (entry)
            (let ((key (car entry))
                  (label (plist-get (cdr entry) :label)))
              (jetpacs-enum-option (or label key) key)))
          catalog))

(defun jetpacs-automations--show-rule-dialog (rule params)
  "Open the New/Edit Automation Rule dialog seeded from RULE (or defaults)."
  (let* ((existing-id (plist-get rule :id))
         (rule-id (or existing-id
                      (format "rule-%d" (1+ (length jetpacs-automations-rules)))))
         (name (or (plist-get rule :name) ""))
         (trig (or (plist-get rule :trigger-preset) "calendar-started"))
         (cond-key (or (plist-get rule :condition-preset) "always"))
         (eff (or (plist-get rule :device-effect) "dnd-priority"))
         (org-act (or (plist-get rule :org-action) "capture-inbox"))
         (arg (or (plist-get rule :action-arg) ""))
         (save-action
          (jetpacs-action
           "jetpacs.automations.save-rule"
           :args (list :id rule-id)
           :capture-fields '("auto-rule-name"
                             "auto-rule-trigger"
                             "auto-rule-condition"
                             "auto-rule-device-effect"
                             "auto-rule-org-action"
                             "auto-rule-arg"))))
    (jetpacs-settings-show-dialog
     "jetpacs-automations-rule-editor"
     (jetpacs-column
      (jetpacs-text (if existing-id
                        "Edit Automation Rule"
                      "New Automation Rule")
                    :style "title")
      (jetpacs-text
       "Configure WHEN the rule triggers, IF a device state condition must hold, THEN what device hardware effect and Org action to run."
       :style "caption")
      (jetpacs-text-input
       "auto-rule-name"
       :label "Rule Name"
       :value (if (string-empty-p name) "My Automation Rule" name)
       :single-line t)
      (jetpacs-dropdown
       "auto-rule-trigger"
       (jetpacs-automations--catalog-options
        jetpacs-automations--trigger-presets)
       :label "WHEN (Trigger Event)"
       :value trig)
      (jetpacs-dropdown
       "auto-rule-condition"
       (jetpacs-automations--catalog-options
        jetpacs-automations--condition-presets)
       :label "IF (State Condition Gate)"
       :value cond-key)
      (jetpacs-dropdown
       "auto-rule-device-effect"
       (jetpacs-automations--catalog-options
        jetpacs-automations--device-effects)
       :label "THEN (Device Hardware Effect)"
       :value eff)
      (jetpacs-dropdown
       "auto-rule-org-action"
       (jetpacs-automations--catalog-options
        jetpacs-automations--org-actions)
       :label "AND (Org / Emacs Action)"
       :value org-act)
      (jetpacs-text-input
       "auto-rule-arg"
       :label "Message / TODO Text / App Package (optional)"
       :value arg
       :single-line t
       :on-submit save-action
       :hide-keyboard-on-submit t)
      (jetpacs-row
       (jetpacs-spacer :weight 1)
       (jetpacs-button "Cancel" (jetpacs-dialog-dismiss) :variant "text")
       (jetpacs-spacer :width 8)
       (jetpacs-button "Save Rule" save-action))
      :spacing 10)
     :params params)))

;;;; Action Handlers

(defun jetpacs-automations--persist-rules ()
  "Persist `jetpacs-automations-rules' via Customize when available."
  (ignore-errors
    (jetpacs-settings-save-variable
     'jetpacs-automations-rules jetpacs-automations-rules)))

(defun jetpacs-automations--on-open (_args params)
  "Push the Automation Studio guest screen onto PARAMS' surface stack."
  (let ((surface (or (plist-get params :surface)
                     jetpacs-automations-owner)))
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-chrome-push-screen-caught
        surface "jetpacs-automations"
        #'jetpacs-automations-screen)
       (unless (plist-get jetpacs-automations--state :states)
         (jetpacs-automations-refresh-states nil surface))))
    'accepted))

(defun jetpacs-automations--on-refresh (_args params)
  "Refresh live device sensors and re-sync active triggers."
  (let ((surface (plist-get params :surface)))
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-automations-refresh-states nil surface)
       (jetpacs-automations-sync-triggers
        (lambda (count _err)
          (jetpacs-shell-notify
           (format "Refreshed sensors · %d rule%s armed"
                   count (if (= count 1) "" "s"))
           surface))
        surface)))
    'accepted))

(defun jetpacs-automations--on-sync (_args params)
  "Sync enabled rules to the Companion."
  (let ((surface (plist-get params :surface)))
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-automations-sync-triggers
        (lambda (count err)
          (jetpacs-shell-notify
           (if err
               (format "Trigger sync failed: %s" (plist-get err :message))
             (format "Armed %d automation rule%s on phone"
                     count (if (= count 1) "" "s")))
           surface))
        surface)))
    'accepted))

(defun jetpacs-automations--on-new-rule (_args params)
  "Open the Rule Builder dialog for a new automation rule."
  (if (null (jetpacs-client))
      'rejected
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-automations--show-rule-dialog nil params)))
    'accepted))

(defun jetpacs-automations--on-edit-rule (args params)
  "Open the Rule Builder dialog for existing rule `:id' in ARGS."
  (let* ((id (plist-get args :id))
         (rule (cl-find id jetpacs-automations-rules
                        :key (lambda (r) (plist-get r :id))
                        :test #'equal)))
    (if (or (null (jetpacs-client)) (null rule))
        'rejected
      (jetpacs-flow-continue
       (lambda ()
         (jetpacs-automations--show-rule-dialog rule params)))
      'accepted)))

(defun jetpacs-automations--on-save-rule (args params)
  "Save a created or edited rule from the Rule Builder dialog."
  (let* ((fields (plist-get params :fields))
         (id (or (plist-get args :id)
                 (format "rule-%d" (1+ (length jetpacs-automations-rules)))))
         (raw-name (string-trim (or (plist-get fields :auto-rule-name) "")))
         (name (if (string-empty-p raw-name) "Automation Rule" raw-name))
         (trig (or (plist-get fields :auto-rule-trigger) "calendar-started"))
         (cond-key (or (plist-get fields :auto-rule-condition) "always"))
         (eff (or (plist-get fields :auto-rule-device-effect) "none"))
         (org-act (or (plist-get fields :auto-rule-org-action) "none"))
         (arg (string-trim (or (plist-get fields :auto-rule-arg) "")))
         (surface (or (plist-get params :surface)
                      (plist-get (jetpacs-settings-dialog-params) :surface)))
         (existing (cl-find id jetpacs-automations-rules
                            :key (lambda (r) (plist-get r :id))
                            :test #'equal))
         (new-rule
          (list :id id
                :name name
                :enabled (if existing (plist-get existing :enabled) t)
                :trigger-preset trig
                :condition-preset cond-key
                :device-effect eff
                :org-action org-act
                :action-arg arg)))
    (if existing
        (setq jetpacs-automations-rules
              (mapcar (lambda (r)
                        (if (equal (plist-get r :id) id) new-rule r))
                      jetpacs-automations-rules))
      (setq jetpacs-automations-rules
            (append jetpacs-automations-rules (list new-rule))))
    (jetpacs-automations--persist-rules)
    (jetpacs-settings-dialog-close)
    (jetpacs-shell-notify (format "Saved rule: %s" name) surface)
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-automations-sync-triggers nil surface)))
    (when surface (jetpacs-buffer-defer-view-refresh surface))
    'accepted))

(defun jetpacs-automations--on-toggle-rule (args params)
  "Toggle `:enabled' on rule `:id' in ARGS and sync triggers to phone."
  (let* ((id (plist-get args :id))
         (surface (plist-get params :surface))
         (target nil))
    (setq jetpacs-automations-rules
          (mapcar (lambda (r)
                    (if (equal (plist-get r :id) id)
                        (let (( copy (copy-sequence r)))
                          (setq copy (plist-put copy :enabled
                                                (not (plist-get copy :enabled))))
                          (setq target copy)
                          copy)
                      r))
                  jetpacs-automations-rules))
    (if (null target)
        'rejected
      (jetpacs-automations--persist-rules)
      (jetpacs-flow-continue
       (lambda ()
         (jetpacs-automations-sync-triggers
          (lambda (_count _err)
            (jetpacs-shell-notify
             (format "%s: %s"
                     (plist-get target :name)
                     (if (plist-get target :enabled) "Armed" "Paused"))
             surface))
          surface)))
      (when surface (jetpacs-buffer-defer-view-refresh surface))
      'accepted)))

(defun jetpacs-automations--on-test-rule (args params)
  "Immediately execute rule `:id' in ARGS (both device effect and Org action)."
  (let* ((id (plist-get args :id))
         (surface (plist-get params :surface))
         (rule (cl-find id jetpacs-automations-rules
                        :key (lambda (r) (plist-get r :id))
                        :test #'equal)))
    (if (null rule)
        'rejected
      (let ((summary (jetpacs-automations--execute-rule rule "manual-test" t)))
        (jetpacs-shell-notify
         (format "Tested %s · %s" (plist-get rule :name) summary)
         surface)
        (when surface (jetpacs-buffer-defer-view-refresh surface))
        'accepted))))

(defun jetpacs-automations--on-delete-rule (args params)
  "Delete rule `:id' in ARGS and re-sync triggers."
  (let* ((id (plist-get args :id))
         (surface (plist-get params :surface))
         (rule (cl-find id jetpacs-automations-rules
                        :key (lambda (r) (plist-get r :id))
                        :test #'equal)))
    (if (null rule)
        'rejected
      (setq jetpacs-automations-rules
            (cl-remove-if (lambda (r) (equal (plist-get r :id) id))
                          jetpacs-automations-rules))
      (jetpacs-automations--persist-rules)
      (jetpacs-flow-continue
       (lambda ()
         (jetpacs-automations-sync-triggers nil surface)))
      (jetpacs-shell-notify
       (format "Deleted rule: %s" (plist-get rule :name))
       surface)
      (when surface (jetpacs-buffer-defer-view-refresh surface))
      'accepted)))

(defun jetpacs-automations--show-tile-dialog (tile params)
  "Open the Edit Quick Settings Tile dialog for TILE."
  (let* ((slot (or (plist-get tile :slot) "custom1"))
         (num (jetpacs-automations--tile-slot-number slot))
         (label (or (plist-get tile :label) (format "Jetpacs %s" num)))
         (subtitle (or (plist-get tile :subtitle) ""))
         (preset (or (plist-get tile :preset) "quick-inbox"))
         (arg (or (plist-get tile :arg) ""))
         (save-action
          (jetpacs-action
           "jetpacs.automations.save-tile"
           :args (list :slot slot)
           :capture-fields '("auto-tile-label"
                             "auto-tile-subtitle"
                             "auto-tile-preset"
                             "auto-tile-arg"))))
    (jetpacs-settings-show-dialog
     "jetpacs-automations-tile-editor"
     (jetpacs-column
      (jetpacs-text (format "Configure Quick Settings Tile %s" num)
                    :style "title")
      (jetpacs-text
       "Customize the title, subtitle, and tap action for this Android Quick Settings tile."
       :style "caption")
      (jetpacs-text-input
       "auto-tile-label"
       :label "Tile Label"
       :value label
       :single-line t)
      (jetpacs-text-input
       "auto-tile-subtitle"
       :label "Tile Subtitle (optional)"
       :value subtitle
       :single-line t)
      (jetpacs-dropdown
       "auto-tile-preset"
       (jetpacs-automations--catalog-options
        jetpacs-automations--tile-presets)
       :label "Tap Action"
       :value preset)
      (jetpacs-text-input
       "auto-tile-arg"
       :label "TODO Text or Rule ID (optional)"
       :value arg
       :single-line t
       :on-submit save-action
       :hide-keyboard-on-submit t)
      (jetpacs-row
       (jetpacs-spacer :weight 1)
       (jetpacs-button "Cancel" (jetpacs-dialog-dismiss) :variant "text")
       (jetpacs-spacer :width 8)
       (jetpacs-button "Save Tile" save-action))
      :spacing 10)
     :params params)))

(defun jetpacs-automations--on-sync-tiles (_args params)
  "Push all enabled Quick Settings tiles to the Companion."
  (let ((surface (plist-get params :surface)))
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-automations-sync-tiles surface)
       (jetpacs-shell-notify "Synced Quick Settings tiles to phone" surface)))
    'accepted))

(defun jetpacs-automations--on-toggle-tile (args params)
  "Toggle `:enabled' on Quick Settings tile `:slot' in ARGS."
  (let* ((slot (plist-get args :slot))
         (surface (plist-get params :surface))
         (target nil))
    (setq jetpacs-automations-tiles
          (mapcar (lambda (row)
                    (if (equal (plist-get row :slot) slot)
                        (let ((c (copy-sequence row)))
                          (setq c (plist-put c :enabled
                                             (not (plist-get c :enabled))))
                          (setq target c)
                          c)
                      row))
                  jetpacs-automations-tiles))
    (if (null target)
        'rejected
      (jetpacs-automations--persist-tiles)
      (jetpacs-flow-continue
       (lambda ()
         (jetpacs-automations-sync-tiles surface)
         (jetpacs-shell-notify
          (format "Tile %s (%s): %s"
                  (jetpacs-automations--tile-slot-number slot)
                  (plist-get target :label)
                  (if (plist-get target :enabled) "Active" "Disabled"))
          surface)))
      (when surface (jetpacs-buffer-defer-view-refresh surface))
      'accepted)))

(defun jetpacs-automations--on-edit-tile (args params)
  "Open the Quick Settings Tile configuration dialog for `:slot' in ARGS."
  (let* ((slot (plist-get args :slot))
         (tile (cl-find slot jetpacs-automations-tiles
                        :key (lambda (row) (plist-get row :slot))
                        :test #'equal)))
    (if (or (null (jetpacs-client)) (null tile))
        'rejected
      (jetpacs-flow-continue
       (lambda ()
         (jetpacs-automations--show-tile-dialog tile params)))
      'accepted)))

(defun jetpacs-automations--on-save-tile (args params)
  "Save Quick Settings tile settings from the configuration dialog."
  (let* ((fields (plist-get params :fields))
         (slot (or (plist-get args :slot) "custom1"))
         (num (jetpacs-automations--tile-slot-number slot))
         (raw-label (string-trim (or (plist-get fields :auto-tile-label) "")))
         (label (if (string-empty-p raw-label)
                    (format "Jetpacs %s" num)
                  raw-label))
         (subtitle (string-trim (or (plist-get fields :auto-tile-subtitle) "")))
         (preset (or (plist-get fields :auto-tile-preset) "quick-inbox"))
         (arg (string-trim (or (plist-get fields :auto-tile-arg) "")))
         (surface (or (plist-get params :surface)
                      (plist-get (jetpacs-settings-dialog-params) :surface))))
    (setq jetpacs-automations-tiles
          (mapcar (lambda (row)
                    (if (equal (plist-get row :slot) slot)
                        (list :slot slot
                              :enabled t
                              :label label
                              :subtitle subtitle
                              :preset preset
                              :arg arg
                              :active (plist-get row :active))
                      row))
                  jetpacs-automations-tiles))
    (jetpacs-automations--persist-tiles)
    (jetpacs-settings-dialog-close)
    (jetpacs-shell-notify (format "Saved Tile %s: %s" num label) surface)
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-automations-sync-tiles surface)))
    (when surface (jetpacs-buffer-defer-view-refresh surface))
    'accepted))

(defun jetpacs-automations--on-tile-tap (args params)
  "Handle a tap on an Android Quick Settings tile (`:tile' in ARGS)."
  (let* ((raw-slot (or (plist-get args :tile)
                       (plist-get args :slot)
                       "custom1"))
         (slot (replace-regexp-in-string "\\`tile:" "" raw-slot))
         (surface (plist-get params :surface))
         (summary (jetpacs-automations--execute-tile slot surface)))
    (if (null summary)
        'rejected
      (when surface
        (jetpacs-shell-notify summary surface))
      'accepted)))

;;;; Phase 3 & 4 Dialogs and Action Handlers

(defun jetpacs-automations--show-calendar-dialog (params)
  "Open the Calendar & Org Agenda Sync configuration dialog."
  (let* ((days (number-to-string
                (or jetpacs-automations-calendar-lookahead-days 14)))
         (mode (if jetpacs-automations-calendar-auto-sync "auto" "manual"))
         (file (or jetpacs-automations-calendar-file "calendar.org"))
         (save-action
          (jetpacs-action
           "jetpacs.automations.save-calendar"
           :capture-fields '("auto-cal-days"
                             "auto-cal-mode"
                             "auto-cal-file"))))
    (jetpacs-settings-show-dialog
     "jetpacs-automations-calendar-editor"
     (jetpacs-column
      (jetpacs-text "Configure Calendar & Org Agenda Sync" :style "title")
      (jetpacs-text
       "Sync upcoming Android CalendarContract meetings into Org Agenda with active timestamps so external events appear natively in Glasspane."
       :style "caption")
      (jetpacs-text-input
       "auto-cal-days"
       :label "Lookahead Window (days, 1-35)"
       :value days
       :keyboard "number"
       :single-line t)
      (jetpacs-dropdown
       "auto-cal-mode"
       (list (jetpacs-enum-option
              "Auto-Sync on Connect & Calendar Triggers" "auto")
             (jetpacs-enum-option
              "Manual Sync Only" "manual"))
       :label "Sync Mode"
       :value mode)
      (jetpacs-text-input
       "auto-cal-file"
       :label "Target Org File (in org-directory)"
       :value file
       :single-line t
       :on-submit save-action
       :hide-keyboard-on-submit t)
      (jetpacs-row
       (jetpacs-spacer :weight 1)
       (jetpacs-button "Cancel" (jetpacs-dialog-dismiss) :variant "text")
       (jetpacs-spacer :width 8)
       (jetpacs-button "Save & Sync" save-action))
      :spacing 10)
     :params params)))

(defun jetpacs-automations--on-sync-calendar (_args params)
  "Sync device calendar events into `calendar.org' and refresh the view."
  (let ((surface (plist-get params :surface)))
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-automations-sync-calendar
        (lambda (events)
          (jetpacs-shell-notify
           (format "Synced %d calendar event%s to %s"
                   (length events)
                   (if (= (length events) 1) "" "s")
                   jetpacs-automations-calendar-file)
           surface))
        surface)))
    'accepted))

(defun jetpacs-automations--on-configure-calendar (_args params)
  "Open the Calendar Sync settings dialog."
  (if (null (jetpacs-client))
      'rejected
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-automations--show-calendar-dialog params)))
    'accepted))

(defun jetpacs-automations--on-save-calendar (_args params)
  "Save Calendar Sync settings from the dialog and trigger a sync."
  (let* ((fields (plist-get params :fields))
         (raw-days (string-trim (or (plist-get fields :auto-cal-days) "90")))
         (parsed-days (string-to-number raw-days))
         (days (max 1 (min 365 (if (> parsed-days 0) parsed-days 90))))
         (auto-p (equal (or (plist-get fields :auto-cal-mode) "auto") "auto"))
         (raw-file (string-trim
                    (or (plist-get fields :auto-cal-file) "calendar.org")))
         (file (if (string-empty-p raw-file) "calendar.org" raw-file))
         (surface (or (plist-get params :surface)
                      (plist-get (jetpacs-settings-dialog-params) :surface))))
    (setq jetpacs-automations-calendar-lookahead-days days
          jetpacs-automations-calendar-auto-sync auto-p
          jetpacs-automations-calendar-file file)
    (ignore-errors
      (jetpacs-settings-save-variable
       'jetpacs-automations-calendar-lookahead-days days)
      (jetpacs-settings-save-variable
       'jetpacs-automations-calendar-auto-sync auto-p)
      (jetpacs-settings-save-variable
       'jetpacs-automations-calendar-file file))
    (jetpacs-settings-dialog-close)
    (jetpacs-shell-notify
     (format "Calendar sync: %d days -> %s" days file)
     surface)
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-automations-sync-calendar nil surface)))
    (when surface (jetpacs-buffer-defer-view-refresh surface))
    'accepted))

(defun jetpacs-automations--on-open-calendar-org (_args _params)
  "Ensure `calendar.org' exists and open it in the Files document host."
  (let ((path (jetpacs-automations--calendar-path)))
    (unless (file-exists-p path)
      (jetpacs-automations--upsert-calendar-events nil))
    (jetpacs-files-open-document path)))

(defun jetpacs-automations--on-grant-calendar (_args _params)
  "Open app details in Android Settings so the user can grant Calendar access."
  (when-let* ((client (jetpacs-client)))
    (when (jetpacs-granted-p "capabilities" client)
      (ignore-errors
        (ebp-client-capability-invoke
         client "settings.open"
         :args '(:panel "app-details")))))
  'accepted)

(defun jetpacs-automations--show-health-dialog (params)
  "Open the Daily Step Goal & Org Habit configuration dialog."
  (let* ((goal (number-to-string
                (or jetpacs-automations-steps-goal 8000)))
         (file (or jetpacs-automations-health-file "health.org"))
         (save-action
          (jetpacs-action
           "jetpacs.automations.save-health"
           :capture-fields '("auto-health-goal"
                             "auto-health-file"))))
    (jetpacs-settings-show-dialog
     "jetpacs-automations-health-editor"
     (jetpacs-column
      (jetpacs-text "Daily Step Goal & Org Habit" :style "title")
      (jetpacs-text
       "Set your daily step target. Jetpacs creates a `:STYLE: habit' entry in health.org and marks it DONE automatically when your daily step counter reaches the goal."
       :style "caption")
      (jetpacs-text-input
       "auto-health-goal"
       :label "Daily Step Goal (steps)"
       :value goal
       :keyboard "number"
       :single-line t)
      (jetpacs-text-input
       "auto-health-file"
       :label "Target Org File (in org-directory)"
       :value file
       :single-line t
       :on-submit save-action
       :hide-keyboard-on-submit t)
      (jetpacs-row
       (jetpacs-spacer :weight 1)
       (jetpacs-button "Cancel" (jetpacs-dialog-dismiss) :variant "text")
       (jetpacs-spacer :width 8)
       (jetpacs-button "Save Step Goal" save-action))
      :spacing 10)
     :params params)))

(defun jetpacs-automations--on-refresh-health (_args params)
  "Query `health.steps', log to `health.org', and refresh the view."
  (let ((surface (plist-get params :surface)))
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-automations-refresh-health
        (lambda (steps)
          (jetpacs-shell-notify
           (format "Daily steps: %d / %d"
                   steps jetpacs-automations-steps-goal)
           surface))
        surface)))
    'accepted))

(defun jetpacs-automations--on-configure-health (_args params)
  "Open the Daily Step Goal & Habit configuration dialog."
  (if (null (jetpacs-client))
      'rejected
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-automations--show-health-dialog params)))
    'accepted))

(defun jetpacs-automations--on-save-health (_args params)
  "Save the daily step goal and ensure the `:STYLE: habit' entry in `health.org'."
  (let* ((fields (plist-get params :fields))
         (raw-goal (string-trim (or (plist-get fields :auto-health-goal) "8000")))
         (parsed (string-to-number raw-goal))
         (goal (max 500 (if (> parsed 0) parsed 8000)))
         (raw-file (string-trim
                    (or (plist-get fields :auto-health-file) "health.org")))
         (file (if (string-empty-p raw-file) "health.org" raw-file))
         (surface (or (plist-get params :surface)
                      (plist-get (jetpacs-settings-dialog-params) :surface))))
    (setq jetpacs-automations-steps-goal goal
          jetpacs-automations-health-file file)
    (ignore-errors
      (jetpacs-settings-save-variable 'jetpacs-automations-steps-goal goal)
      (jetpacs-settings-save-variable 'jetpacs-automations-health-file file))
    (jetpacs-automations-ensure-steps-habit goal)
    (jetpacs-settings-dialog-close)
    (jetpacs-shell-notify
     (format "Saved step goal: %d steps/day (%s)" goal file)
     surface)
    (jetpacs-flow-continue
     (lambda ()
       (jetpacs-automations-refresh-health nil surface)))
    (when surface (jetpacs-buffer-defer-view-refresh surface))
    'accepted))

(defun jetpacs-automations--on-open-health-org (_args _params)
  "Ensure `health.org' exists and open it in the Files document host."
  (let ((path (jetpacs-automations-ensure-steps-habit)))
    (jetpacs-files-open-document path)))

(defun jetpacs-automations--on-open-health-connect (_args _params)
  "Open Android Health Connect permissions panel via `settings.open'."
  (when-let* ((client (jetpacs-client)))
    (when (jetpacs-granted-p "capabilities" client)
      (ignore-errors
        (ebp-client-capability-invoke
         client "settings.open"
         :args '(:panel "health-connect")))))
  'accepted)

;;;; Lifecycle & Registration

(defun jetpacs-automations--on-ready (client)
  "Register `trigger.fired', sync rules & tiles, and sample sensors on READY."
  (when client
    (ignore-errors
      (ebp-client-register-action
       client "trigger.fired" #'jetpacs-automations--on-trigger-fired))
    (unless noninteractive
      (ignore-errors (jetpacs-automations-sync-triggers))
      (ignore-errors (jetpacs-automations-sync-tiles))
      (ignore-errors (jetpacs-automations-refresh-states))
      (when jetpacs-automations-calendar-auto-sync
        (ignore-errors (jetpacs-automations-sync-calendar)))
      (ignore-errors (jetpacs-automations-refresh-health)))))

(with-jetpacs-owner jetpacs-automations-owner
  (jetpacs-defaction "jetpacs.automations.open"
                     #'jetpacs-automations--on-open
                     :any-surface t
                     :doc "Open the Tasker-style Automation Studio screen")
  (jetpacs-defaction "jetpacs.automations.refresh"
                     #'jetpacs-automations--on-refresh
                     :any-surface t
                     :doc "Refresh live device sensors and sync automation rules")
  (jetpacs-defaction "jetpacs.automations.sync"
                     #'jetpacs-automations--on-sync
                     :any-surface t
                     :doc "Push enabled automation rules to the Companion")
  (jetpacs-defaction "jetpacs.automations.new-rule"
                     #'jetpacs-automations--on-new-rule
                     :any-surface t
                     :doc "Open the New Automation Rule builder dialog")
  (jetpacs-defaction "jetpacs.automations.edit-rule"
                     #'jetpacs-automations--on-edit-rule
                     :any-surface t
                     :doc "Open the Edit Automation Rule dialog")
  (jetpacs-defaction "jetpacs.automations.save-rule"
                     #'jetpacs-automations--on-save-rule
                     :any-surface t
                     :doc "Save an automation rule from the Rule Builder dialog")
  (jetpacs-defaction "jetpacs.automations.toggle-rule"
                     #'jetpacs-automations--on-toggle-rule
                     :any-surface t
                     :doc "Arm or pause an automation rule")
  (jetpacs-defaction "jetpacs.automations.test-rule"
                     #'jetpacs-automations--on-test-rule
                     :any-surface t
                     :doc "Test-fire an automation rule immediately")
  (jetpacs-defaction "jetpacs.automations.delete-rule"
                     #'jetpacs-automations--on-delete-rule
                     :any-surface t
                     :doc "Delete an automation rule")
  (jetpacs-defaction "jetpacs.automations.sync-tiles"
                     #'jetpacs-automations--on-sync-tiles
                     :any-surface t
                     :doc "Push enabled Quick Settings tiles to the Companion")
  (jetpacs-defaction "jetpacs.automations.toggle-tile"
                     #'jetpacs-automations--on-toggle-tile
                     :any-surface t
                     :doc "Enable or disable a Quick Settings tile slot")
  (jetpacs-defaction "jetpacs.automations.edit-tile"
                     #'jetpacs-automations--on-edit-tile
                     :any-surface t
                     :doc "Open the Quick Settings tile editor dialog")
  (jetpacs-defaction "jetpacs.automations.save-tile"
                     #'jetpacs-automations--on-save-tile
                     :any-surface t
                     :doc "Save Quick Settings tile settings from the dialog")
  (jetpacs-defaction "jetpacs.automations.tile-tap"
                     #'jetpacs-automations--on-tile-tap
                     :any-surface t
                     :doc "Execute a tap from an Android Quick Settings tile")
  (jetpacs-defaction "jetpacs.automations.sync-calendar"
                     #'jetpacs-automations--on-sync-calendar
                     :any-surface t
                     :doc "Sync device calendar events into calendar.org")
  (jetpacs-defaction "jetpacs.automations.configure-calendar"
                     #'jetpacs-automations--on-configure-calendar
                     :any-surface t
                     :doc "Open the Calendar & Org Agenda Sync dialog")
  (jetpacs-defaction "jetpacs.automations.save-calendar"
                     #'jetpacs-automations--on-save-calendar
                     :any-surface t
                     :doc "Save Calendar Sync settings from the dialog")
  (jetpacs-defaction "jetpacs.automations.open-calendar-org"
                     #'jetpacs-automations--on-open-calendar-org
                     :any-surface t
                     :doc "Open calendar.org in the Jetpacs Org browser")
  (jetpacs-defaction "jetpacs.automations.grant-calendar"
                     #'jetpacs-automations--on-grant-calendar
                     :any-surface t
                     :doc "Open app settings to grant Calendar permission")
  (jetpacs-defaction "jetpacs.automations.refresh-health"
                     #'jetpacs-automations--on-refresh-health
                     :any-surface t
                     :doc "Refresh daily step count and log to health.org")
  (jetpacs-defaction "jetpacs.automations.configure-health"
                     #'jetpacs-automations--on-configure-health
                     :any-surface t
                     :doc "Open the Daily Step Goal & Org Habit dialog")
  (jetpacs-defaction "jetpacs.automations.save-health"
                     #'jetpacs-automations--on-save-health
                     :any-surface t
                     :doc "Save Daily Step Goal settings from the dialog")
  (jetpacs-defaction "jetpacs.automations.open-health-org"
                     #'jetpacs-automations--on-open-health-org
                     :any-surface t
                     :doc "Open health.org in the Jetpacs Org browser")
  (jetpacs-defaction "jetpacs.automations.open-health-connect"
                     #'jetpacs-automations--on-open-health-connect
                     :any-surface t
                     :doc "Open Android Health Connect permissions panel")
  (jetpacs-chrome-define-root jetpacs-automations-owner "automations"
                              #'jetpacs-automations-screen)
  (jetpacs-settings-register-hub-entry
   "automations" :order 35 :icon "bolt"
   :title "Automation Studio"
   :subtitle "Tasker rules, QS tiles, Calendar sync & Health steps"
   :on-tap (jetpacs-action "jetpacs.automations.open")))

(defun jetpacs-automations ()
  "Push the Automation Studio root surface to the device."
  (interactive)
  (jetpacs-shell-push jetpacs-automations-owner))

(add-hook 'jetpacs-ready-functions #'jetpacs-automations--on-ready)

(defun jetpacs-automations-reset ()
  "Reset Automation Studio state for testing."
  (setq jetpacs-automations--state (jetpacs-automations--initial-state)
        jetpacs-automations-rules (copy-tree jetpacs-automations--default-rules)
        jetpacs-automations-tiles (copy-tree jetpacs-automations--default-tiles)
        jetpacs-automations-calendar-lookahead-days 90
        jetpacs-automations-calendar-auto-sync t
        jetpacs-automations-calendar-file "calendar.org"
        jetpacs-automations-steps-goal 8000
        jetpacs-automations-health-file "health.org")
  nil)

(add-hook 'jetpacs-reset-functions #'jetpacs-automations-reset)

(defun jetpacs-automations-unload-function ()
  "Unload hygiene for `jetpacs-automations'."
  (remove-hook 'jetpacs-ready-functions #'jetpacs-automations--on-ready)
  (remove-hook 'jetpacs-reset-functions #'jetpacs-automations-reset)
  (jetpacs-settings-remove-hub-entry "automations")
  (dolist (verb '("jetpacs.automations.open"
                  "jetpacs.automations.refresh"
                  "jetpacs.automations.sync"
                  "jetpacs.automations.new-rule"
                  "jetpacs.automations.edit-rule"
                  "jetpacs.automations.save-rule"
                  "jetpacs.automations.toggle-rule"
                  "jetpacs.automations.test-rule"
                  "jetpacs.automations.delete-rule"
                  "jetpacs.automations.sync-tiles"
                  "jetpacs.automations.toggle-tile"
                  "jetpacs.automations.edit-tile"
                  "jetpacs.automations.save-tile"
                  "jetpacs.automations.tile-tap"
                  "jetpacs.automations.sync-calendar"
                  "jetpacs.automations.configure-calendar"
                  "jetpacs.automations.save-calendar"
                  "jetpacs.automations.open-calendar-org"
                  "jetpacs.automations.grant-calendar"
                  "jetpacs.automations.refresh-health"
                  "jetpacs.automations.configure-health"
                  "jetpacs.automations.save-health"
                  "jetpacs.automations.open-health-org"
                  "jetpacs.automations.open-health-connect"))
    (jetpacs-undefaction verb))
  (jetpacs-chrome-remove jetpacs-automations-owner)
  nil)

(provide 'jetpacs-automations)
;;; jetpacs-automations.el ends here
