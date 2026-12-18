;;; jetpacs-notification-lab.el --- Interactive Notification Builder & Lab for Jetpacs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; Interactive Notification Builder & Design Lab (`app:jpnotifs') for
;; inspecting, customizing, previewing, testing, and authoring typed
;; `jetpacs-notifications' specs across all three EBP notification mechanisms:
;; 1. Live `notification:*' shade surfaces (SPEC §18.5);
;; 2. Scheduled durable `reminders.set' alarms (SPEC §18.6);
;; 3. In-app ephemeral snackbars and toasts (SPEC §18).
;;
;; All notification definitions and user overrides are inert `:schema-version 1'
;; Lisp plists.  Source editing parses exclusively through
;; `jetpacs-authoring-read-one' and a closed symbol normalizer — user-authored
;; specs are never evaluated.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'jetpacs-authoring)
(require 'jetpacs-components)
(require 'jetpacs-notifications)
(require 'jetpacs-widgets)
(require 'jetpacs-apps)
(require 'jetpacs-chrome)
(require 'jetpacs-shell)
(require 'jetpacs-surfaces)
(require 'jetpacs-device)

(defconst jetpacs-notification-lab-owner "jpnotifs"
  "Owner of the Notification Lab surface, test shade root, and actions.")

(defconst jetpacs-notification-lab-title "Jetpacs Notification Lab"
  "User-facing title for the Notification Builder & Lab app.")

(defconst jetpacs-notification-lab-test-surface "notification:jpnotifs-test"
  "Live test `notification:*' surface claimed during Companion dry runs.")

(defconst jetpacs-notification-lab--sections
  '(("Presets" . "presets")
    ("Content & Vars" . "content")
    ("Actions" . "actions")
    ("Preview & Test" . "preview")
    ("Source" . "source"))
  "Top-level Notification Lab navigation tabs.")

(defconst jetpacs-notification-lab--source-symbols
  '(":schema-version" ":id" ":owner" ":kind" ":label" ":enabled"
    ":surface-name" ":channel" ":priority" ":category" ":ongoing"
    ":chronometer" ":title" ":body" ":extra-lines" ":variant" ":duration"
    ":open-surface" ":when-offline" ":ttl-s" ":sample-vars"
    ":actions" ":action" ":icon" ":dismiss" ":args" ":input" ":key" ":hint"
    ":json-false")
  "Closed symbol vocabulary permitted in inert Notification Lab source.")

(defconst jetpacs-notification-lab--starter-presets
  (list
   '(:schema-version 1
     :id "jetpacs:showcase.inline-reply"
     :owner "jetpacs"
     :kind "surface"
     :label "Quick Capture & Inline Reply"
     :surface-name "showcase-capture"
     :channel "inbox"
     :priority "high"
     :category "message"
     :title "Inbox · {{sender}}"
     :body "{{message}}"
     :extra-lines ("Context: {{project}}")
     :sample-vars (("sender" . "Design Review")
                   ("message" . "Should we ship the expanded BigText shade layout?")
                   ("project" . "Jetpacs 1.0"))
     :actions
     ((:id "reply"
       :label "Reply"
       :icon "reply"
       :action "jpnotifs.live-callback"
       :dismiss t
       :input (:key "reply" :hint "Write quick reply…"))
      (:id "archive"
       :label "Archive"
       :icon "check"
       :action "jpnotifs.live-callback"
       :dismiss t)))
   '(:schema-version 1
     :id "jetpacs:showcase.chronometer"
     :owner "jetpacs"
     :kind "surface"
     :label "Live Focus Chronometer"
     :surface-name "showcase-focus"
     :channel "timers"
     :priority "default"
     :category "stopwatch"
     :ongoing t
     :chronometer "count_down"
     :title "Deep Work · {{task}}"
     :body "Cycle {{cycle}} — stay in flow"
     :sample-vars (("task" . "Notification Lab Architecture")
                   ("cycle" . "2 of 4"))
     :actions
     ((:id "done"
       :label "Complete"
       :icon "check"
       :action "jpnotifs.live-callback"
       :dismiss t)
      (:id "snooze"
       :label "+5m"
       :icon "snooze"
       :action "jpnotifs.live-callback")))
   '(:schema-version 1
     :id "jetpacs:showcase.reminder"
     :owner "jetpacs"
     :kind "reminder"
     :label "Scheduled Alarm & Surface Launch"
     :channel "reminders"
     :priority "high"
     :category "reminder"
     :open-surface "app:jpnotifs"
     :title "Reminder · {{headline}}"
     :body "{{time}} — {{notes}}"
     :sample-vars (("headline" . "Review afternoon agenda")
                   ("time" . "15:00")
                   ("notes" . "Check open PRs and sync Org files"))
     :actions
     ((:id "complete"
       :label "Mark Done"
       :icon "check"
       :action "jpnotifs.live-callback"
       :dismiss t)
      (:id "note"
       :label "Add Note"
       :icon "edit"
       :action "jpnotifs.live-callback"
       :dismiss t
       :input (:key "reply" :hint "Log completion note…"))))
   '(:schema-version 1
     :id "jetpacs:showcase.snackbar"
     :owner "jetpacs"
     :kind "snackbar"
     :label "Undoable In-App Snackbar"
     :variant "snackbar"
     :duration "long"
     :title ""
     :body "Archived “{{item}}”"
     :sample-vars (("item" . "Weekly Review.org"))
     :actions
     ((:id "undo"
       :label "Undo"
       :action "jpnotifs.live-callback"))))
  "Built-in showcase notification presets registered by Notification Lab.")

;;;; Process-local Authoring & Test State

(defvar jetpacs-notification-lab--section "presets"
  "Currently selected Notification Lab tab.")

(defvar jetpacs-notification-lab--selected-id "jetpacs:showcase.inline-reply"
  "Currently selected preset or user notification ID.")

(defvar jetpacs-notification-lab--selected-action-id "reply"
  "Action ID currently focused in the Actions tab inspector.")

(defvar jetpacs-notification-lab--draft nil
  "Current validated process-local notification spec plist draft.")

(defvar jetpacs-notification-lab--draft-error nil
  "Bounded error string for the latest rejected edit, or nil.")

(defvar jetpacs-notification-lab--preview-expanded t
  "Non-nil when the inline simulated Android shade card is expanded.")

(defvar jetpacs-notification-lab--preview-reply ""
  "Draft text typed into the inline simulated `RemoteInput' box.")

(defvar jetpacs-notification-lab--last-test-result nil
  "Pretty-printed trace from the most recent simulated or live dry-run event.")

(defvar jetpacs-notification-lab--live-surface-active nil
  "Non-nil while `jetpacs-notification-lab-test-surface' is claimed on shell.")

(defvar jetpacs-notification-lab--new-id "user:hydrate-nudge"
  "Scratch ID for creating or cloning a standalone user notification.")

(defvar jetpacs-notification-lab--new-label "Hydrate Nudge"
  "Scratch label for creating or cloning a standalone user notification.")

(defvar jetpacs-notification-lab--add-var-name "context"
  "Scratch variable name for adding a sample template variable.")

(defvar jetpacs-notification-lab--add-var-val "Sample value"
  "Scratch variable value for adding a sample template variable.")

(defvar jetpacs-notification-lab--add-act-id "custom_action"
  "Scratch ID for adding a new shade action.")

(defvar jetpacs-notification-lab--add-act-label "Snooze 10m"
  "Scratch label for adding a new shade action.")

(defvar jetpacs-notification-lab--add-act-icon "snooze"
  "Scratch icon for adding a new shade action.")

(defvar jetpacs-notification-lab--add-act-reply nil
  "Scratch flag for adding inline `RemoteInput' to a new action.")

;;;; Draft, Digest & Inert Source Helpers

(defun jetpacs-notification-lab--ensure-draft ()
  "Return the active validated notification draft, initializing if needed."
  (unless jetpacs-notification-lab--draft
    (let ((resolved
           (or (ignore-errors
                 (jetpacs-notifications-resolve jetpacs-notification-lab--selected-id))
               (car jetpacs-notification-lab--starter-presets))))
      (setq jetpacs-notification-lab--selected-id (plist-get resolved :id)
            jetpacs-notification-lab--draft (copy-tree resolved))))
  (let* ((actions (plist-get jetpacs-notification-lab--draft :actions))
         (aids (mapcar (lambda (a) (plist-get a :id)) actions)))
    (unless (member jetpacs-notification-lab--selected-action-id aids)
      (setq jetpacs-notification-lab--selected-action-id (or (car aids) ""))))
  jetpacs-notification-lab--draft)

(defun jetpacs-notification-lab--digest ()
  "Return canonical SHA-256 digest of the active inert notification draft."
  (jetpacs-authoring-digest (jetpacs-notification-lab--ensure-draft) (* 256 1024)))

(defun jetpacs-notification-lab--normalize-source (value)
  "Normalize inert VALUE onto `jetpacs-notification-lab--source-symbols'."
  (cond
   ((null value) nil)
   ((vectorp value)
    (mapcar #'jetpacs-notification-lab--normalize-source (append value nil)))
   ((consp value)
    (cons (jetpacs-notification-lab--normalize-source (car value))
          (jetpacs-notification-lab--normalize-source (cdr value))))
   ((symbolp value)
    (let ((name (symbol-name value)))
      (cond
       ((equal name "nil") nil)
       ((equal name "t") t)
       ((member name jetpacs-notification-lab--source-symbols) (intern name))
       (t (error "Notification Lab: Source contains unsupported symbol %s" name)))))
   (t value)))

(defun jetpacs-notification-lab-parse-source (source)
  "Parse and validate one inert notification spec from SOURCE without `eval'."
  (jetpacs-notifications-validate-spec
   (jetpacs-notification-lab--normalize-source
    (jetpacs-authoring-read-one source (* 256 1024)))))

;;;; Action & State Helpers

(defun jetpacs-notification-lab--action (name &rest args)
  "Build Notification Lab remote action NAME with ARGS."
  (jetpacs-action name :args args))

(defun jetpacs-notification-lab--live-p (params)
  "Return non-nil when PARAMS originates from the live Lab surface."
  (and (equal (plist-get params :surface) "app:jpnotifs")
       (not (jetpacs-event-stale-p params))))

(defun jetpacs-notification-lab--refresh (params)
  "Schedule a UI refresh for Notification Lab event PARAMS."
  (jetpacs-app-defer-refresh params))

(defun jetpacs-notification-lab--set-error (err)
  "Record bounded error message for ERR."
  (setq jetpacs-notification-lab--draft-error
        (truncate-string-to-width (jetpacs-error-label err) 180)))

(defun jetpacs-notification-lab--commit-draft (candidate)
  "Validate CANDIDATE notification plist and install it as the active draft."
  (setq jetpacs-notification-lab--draft
        (copy-tree (jetpacs-notifications-validate-spec candidate))
        jetpacs-notification-lab--draft-error nil))

(defun jetpacs-notification-lab--update-action (action-id updater)
  "Apply UPDATER to ACTION-ID in the current draft and validate."
  (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
         (actions (mapcar (lambda (a)
                            (if (equal (plist-get a :id) action-id)
                                (funcall updater (copy-tree a))
                              a))
                          (plist-get draft :actions))))
    (jetpacs-notification-lab--commit-draft (plist-put draft :actions actions))))

(defun jetpacs-notification-lab--preset-p (id)
  "Return non-nil when ID names a registered code preset."
  (and (jetpacs-notifications-preset id) t))

(defun jetpacs-notification-lab--overridden-p (id)
  "Return non-nil when preset ID currently has a saved user override."
  (and (assoc id jetpacs-notifications-user-overrides) t))

;;;; UI Builders per Section

(defun jetpacs-notification-lab--presets-section ()
  "Render the Presets browser, metadata controls, and Save/Reset bar."
  (let* ((draft (jetpacs-notification-lab--ensure-draft))
         (digest (jetpacs-notification-lab--digest))
         (cur-id (plist-get draft :id))
         (kind (plist-get draft :kind))
         (preset-p (jetpacs-notification-lab--preset-p cur-id))
         (overridden-p (jetpacs-notification-lab--overridden-p cur-id))
         (presets (jetpacs-notifications-presets))
         (user-specs (mapcar #'cdr jetpacs-notifications-user-notifications))
         (wkey (lambda (prop)
                 (jetpacs-wire-id "jpnl-meta" (concat cur-id ":" prop)))))
    (list
     (jetpacs-component-panel
      "ACTIVE NOTIFICATION SETTINGS"
      (delq
       nil
       (list
        (jetpacs-text
         (format "ID: %s · %s%s%s"
                 cur-id
                 (if preset-p
                     (format "Preset (%s)" (or (plist-get draft :owner) "jetpacs"))
                   "Standalone User Notification")
                 (if overridden-p " · Customized" "")
                 (if (plist-get draft :enabled) "" " · MUTED"))
         :style "caption")
        (jetpacs-switch
         (funcall wkey "enabled")
         :checked (if (plist-get draft :enabled) t :json-false)
         :label "Enabled (uncheck to mute/suppress this notification)"
         :on-change (jetpacs-notification-lab--action
                     "jpnotifs.meta-bool" :digest digest :key "enabled"))
        (jetpacs-text-input
         (funcall wkey "label")
         :label "Display Label"
         :value (or (plist-get draft :label) "")
         :on-change (jetpacs-notification-lab--action
                     "jpnotifs.meta" :digest digest :key "label"))
        (jetpacs-dropdown
         (funcall wkey "kind")
         (list (jetpacs-enum-option "Live Shade Surface (SPEC §18.5)" "surface")
               (jetpacs-enum-option "Scheduled Device Reminder (SPEC §18.6)" "reminder")
               (jetpacs-enum-option "In-App Snackbar / Toast (SPEC §18)" "snackbar"))
         :value kind
         :label "Notification Mechanism (:kind)"
         :on-change (jetpacs-notification-lab--action
                     "jpnotifs.meta" :digest digest :key "kind"))
        (when (equal kind "surface")
          (jetpacs-text-input
           (funcall wkey "surface-name")
           :label "Surface Name (notification:<name>)"
           :value (or (plist-get draft :surface-name) "")
           :on-change (jetpacs-notification-lab--action
                       "jpnotifs.meta" :digest digest :key "surface-name")))
        (unless (equal kind "snackbar")
          (jetpacs-row
           (jetpacs-with-attrs
            (jetpacs-text-input
             (funcall wkey "channel")
             :label "Channel ID"
             :value (or (plist-get draft :channel) "default")
             :on-change (jetpacs-notification-lab--action
                         "jpnotifs.meta" :digest digest :key "channel"))
            :weight 1)
           (jetpacs-with-attrs
            (jetpacs-dropdown
             (funcall wkey "priority")
             (mapcar (lambda (p) (jetpacs-enum-option p p))
                     jetpacs-notifications-priorities)
             :value (or (plist-get draft :priority) "default")
             :label "Priority"
             :on-change (jetpacs-notification-lab--action
                         "jpnotifs.meta" :digest digest :key "priority"))
            :weight 1)
           :spacing 8))
        (when (equal kind "surface")
          (jetpacs-row
           (jetpacs-with-attrs
            (jetpacs-dropdown
             (funcall wkey "category")
             (mapcar (lambda (c)
                       (jetpacs-enum-option (if (string-empty-p c) "None" c) c))
                     jetpacs-notifications-categories)
             :value (or (plist-get draft :category) "")
             :label "Category"
             :on-change (jetpacs-notification-lab--action
                         "jpnotifs.meta" :digest digest :key "category"))
            :weight 1)
           (jetpacs-with-attrs
            (jetpacs-dropdown
             (funcall wkey "chronometer")
             (list (jetpacs-enum-option "None" "none")
                   (jetpacs-enum-option "Count Up (Elapsed)" "count_up")
                   (jetpacs-enum-option "Count Down (Timer)" "count_down"))
             :value (or (plist-get draft :chronometer) "none")
             :label "Chronometer"
             :on-change (jetpacs-notification-lab--action
                         "jpnotifs.meta" :digest digest :key "chronometer"))
            :weight 1)
           :spacing 8))
        (when (equal kind "surface")
          (jetpacs-switch
           (funcall wkey "ongoing")
           :checked (if (plist-get draft :ongoing) t :json-false)
           :label "Ongoing (persistent non-dismissible shade card)"
           :on-change (jetpacs-notification-lab--action
                       "jpnotifs.meta-bool" :digest digest :key "ongoing")))
        (when (equal kind "reminder")
          (jetpacs-text-input
           (funcall wkey "open-surface")
           :label "Foreground Launch Surface (:open-surface, e.g. app:glasspane)"
           :value (or (plist-get draft :open-surface) "")
           :on-change (jetpacs-notification-lab--action
                       "jpnotifs.meta" :digest digest :key "open-surface")))
        (unless (equal kind "snackbar")
          (jetpacs-row
           (jetpacs-with-attrs
            (jetpacs-dropdown
             (funcall wkey "when-offline")
             (list (jetpacs-enum-option "Auto (wake → queue)" "auto")
                   (jetpacs-enum-option "Wake Emacs (wake)" "wake")
                   (jetpacs-enum-option "Durable Queue (queue)" "queue")
                   (jetpacs-enum-option "Live Session Only (drop)" "drop"))
             :value (or (plist-get draft :when-offline) "auto")
             :label "Offline Tap Policy"
             :on-change (jetpacs-notification-lab--action
                         "jpnotifs.meta" :digest digest :key "when-offline"))
            :weight 1)
           (jetpacs-with-attrs
            (jetpacs-text-input
             (funcall wkey "ttl-s")
             :label "Action TTL (sec)"
             :keyboard "number"
             :value (number-to-string (or (plist-get draft :ttl-s) 3600))
             :on-change (jetpacs-notification-lab--action
                         "jpnotifs.meta" :digest digest :key "ttl-s"))
            :weight 1)
           :spacing 8))
        (when (equal kind "snackbar")
          (jetpacs-row
           (jetpacs-with-attrs
            (jetpacs-dropdown
             (funcall wkey "variant")
             (list (jetpacs-enum-option "Snackbar" "snackbar")
                   (jetpacs-enum-option "System Toast" "toast"))
             :value (or (plist-get draft :variant) "snackbar")
             :label "Presentation Variant"
             :on-change (jetpacs-notification-lab--action
                         "jpnotifs.meta" :digest digest :key "variant"))
            :weight 1)
           (jetpacs-with-attrs
            (jetpacs-dropdown
             (funcall wkey "duration")
             (list (jetpacs-enum-option "Short" "short")
                   (jetpacs-enum-option "Long" "long")
                   (jetpacs-enum-option "Indefinite" "indefinite"))
             :value (or (plist-get draft :duration) "short")
             :label "Duration"
             :on-change (jetpacs-notification-lab--action
                         "jpnotifs.meta" :digest digest :key "duration"))
            :weight 1)
           :spacing 8))
        (apply #'jetpacs-flow-row
               (delq nil
                     (list
                      (jetpacs-button
                       (if preset-p "Save Preset Override" "Save User Notification")
                       (jetpacs-notification-lab--action "jpnotifs.save" :digest digest)
                       :variant "filled")
                      (jetpacs-button
                       "Preview & Live Test"
                       (jetpacs-notification-lab--action "jpnotifs.section" :value "preview")
                       :variant "tonal")
                      (when (and preset-p overridden-p)
                        (jetpacs-button
                         "Reset to Default Preset"
                         (jetpacs-notification-lab--action "jpnotifs.reset-preset")
                         :variant "outlined"))
                      (unless preset-p
                        (jetpacs-button
                         "Delete User Notification"
                         (jetpacs-notification-lab--action "jpnotifs.delete-user")
                         :variant "text"))
                      :spacing 8 :run-spacing 8))))))
     (jetpacs-component-panel
      "CREATE OR CLONE USER NOTIFICATION"
      (list
       (jetpacs-text-input
        "jpnl-new-id"
        :label "New Notification ID"
        :value jetpacs-notification-lab--new-id
        :on-change (jetpacs-notification-lab--action "jpnotifs.scratch" :slot "new-id"))
       (jetpacs-text-input
        "jpnl-new-label"
        :label "New Notification Label"
        :value jetpacs-notification-lab--new-label
        :on-change (jetpacs-notification-lab--action "jpnotifs.scratch" :slot "new-label"))
       (jetpacs-row
        (jetpacs-button
         "Clone Current Draft"
         (jetpacs-notification-lab--action "jpnotifs.clone")
         :variant "tonal")
        (jetpacs-button
         "New Blank Notification"
         (jetpacs-notification-lab--action "jpnotifs.new-blank")
         :variant "outlined")
        :spacing 8)))
     (jetpacs-component-panel
      (format "REGISTERED PRESETS (%d)" (length presets))
      (mapcar
       (lambda (p)
         (let* ((pid (plist-get p :id))
                (resolved (jetpacs-notifications-resolve pid))
                (active (equal pid cur-id))
                (ov (jetpacs-notification-lab--overridden-p pid))
                (muted (not (plist-get resolved :enabled))))
           (jetpacs-card
            (jetpacs-row
             (jetpacs-with-attrs
              (jetpacs-column
               (jetpacs-text (plist-get resolved :label)
                             :style "body"
                             :font-weight (if active "bold" "normal"))
               (jetpacs-text
                (format "%s · %s · %d action(s)%s%s"
                        pid
                        (plist-get resolved :kind)
                        (length (plist-get resolved :actions))
                        (if ov " · CUSTOMIZED" "")
                        (if muted " · MUTED" ""))
                :style "caption"
                :color (cond (muted "error")
                             (ov "primary")
                             (t "on_surface_variant")))
               :spacing 2)
              :weight 1)
             (jetpacs-button
              (if active "Selected" "Edit")
              (jetpacs-notification-lab--action "jpnotifs.select" :id pid)
              :variant (if active "tonal" "text"))
             :spacing 8 :align "center"))))
       presets))
     (jetpacs-component-panel
      (format "USER NOTIFICATIONS (%d)" (length user-specs))
      (if (null user-specs)
          (list (jetpacs-text "No standalone user notifications saved yet."
                              :style "caption"))
        (mapcar
         (lambda (us)
           (let* ((uid (plist-get us :id))
                  (active (equal uid cur-id)))
             (jetpacs-card
              (jetpacs-row
               (jetpacs-with-attrs
                (jetpacs-column
                 (jetpacs-text (plist-get us :label) :style "body")
                 (jetpacs-text (format "%s · %s · %d action(s)"
                                       uid
                                       (plist-get us :kind)
                                       (length (plist-get us :actions)))
                               :style "caption")
                 :spacing 2)
                :weight 1)
               (jetpacs-button
                (if active "Selected" "Edit")
                (jetpacs-notification-lab--action "jpnotifs.select" :id uid)
                :variant (if active "tonal" "text"))
               :spacing 8 :align "center"))))
         user-specs))))))

(defun jetpacs-notification-lab--content-section ()
  "Render template editors and interactive `{{var}}' sample playground."
  (let* ((draft (jetpacs-notification-lab--ensure-draft))
         (digest (jetpacs-notification-lab--digest))
         (cur-id (plist-get draft :id))
         (vars-used (jetpacs-notifications-template-vars draft))
         (sample-vars (plist-get draft :sample-vars))
         (wkey (lambda (prop)
                 (jetpacs-wire-id "jpnl-cnt" (concat cur-id ":" prop)))))
    (list
     (jetpacs-component-panel
      "MESSAGE TEMPLATES"
      (list
       (jetpacs-text
        (if vars-used
            (format "Available template tokens: %s"
                    (mapconcat (lambda (v) (format "{{%s}}" v)) vars-used ", "))
          "Use {{variable}} placeholders in Title, Body, Extra Lines, or Action Labels.")
        :style "caption")
       (jetpacs-text-input
        (funcall wkey "title")
        :label (if (equal (plist-get draft :kind) "snackbar")
                   "Prefix Title (optional for snackbar)"
                 "Notification Title (:title)")
        :value (or (plist-get draft :title) "")
        :on-change (jetpacs-notification-lab--action
                    "jpnotifs.content" :digest digest :part "title"))
       (jetpacs-text-input
        (funcall wkey "body")
        :label "Body Copy (:body — supports multi-line Android BigTextStyle)"
        :single-line :json-false
        :min-lines 2
        :value (or (plist-get draft :body) "")
        :on-change (jetpacs-notification-lab--action
                    "jpnotifs.content" :digest digest :part "body"))
       (jetpacs-text-input
        (funcall wkey "extra-lines")
        :label "Expanded Detail Lines (:extra-lines, one per line)"
        :single-line :json-false
        :min-lines 2
        :value (string-join (or (plist-get draft :extra-lines) nil) "\n")
        :on-change (jetpacs-notification-lab--action
                    "jpnotifs.content" :digest digest :part "extra-lines"))))
     (jetpacs-component-panel
      (format "SAMPLE TEMPLATE VARIABLES (%d)" (length sample-vars))
      (append
       (list
        (jetpacs-text
         "Sample values populate the inline Shade Simulator and Live Dry-Run tests without touching application data."
         :style "caption"))
       (mapcar
        (lambda (cell)
          (let ((vname (car cell))
                (vval (cdr cell)))
            (jetpacs-row
             (jetpacs-with-attrs
              (jetpacs-text-input
               (jetpacs-wire-id "jpnl-var" (concat cur-id ":" vname))
               :label (format "{{%s}}" vname)
               :value vval
               :on-change (jetpacs-notification-lab--action
                           "jpnotifs.sample-var" :digest digest :var vname))
              :weight 1)
             (jetpacs-icon-button
              "delete"
              (jetpacs-notification-lab--action
               "jpnotifs.delete-var" :digest digest :var vname)
              :content-description (format "Remove sample variable %s" vname))
             :spacing 8 :align "center")))
        sample-vars)
       (list
        (jetpacs-divider)
        (jetpacs-row
         (jetpacs-with-attrs
          (jetpacs-text-input
           "jpnl-add-var-name"
           :label "New Variable Name"
           :value jetpacs-notification-lab--add-var-name
           :on-change (jetpacs-notification-lab--action
                       "jpnotifs.scratch" :slot "var-name"))
          :weight 1)
         (jetpacs-with-attrs
          (jetpacs-text-input
           "jpnl-add-var-val"
           :label "Sample Value"
           :value jetpacs-notification-lab--add-var-val
           :on-change (jetpacs-notification-lab--action
                       "jpnotifs.scratch" :slot "var-val"))
          :weight 1)
         :spacing 8)
        (jetpacs-button
         "Add / Set Sample Variable"
         (jetpacs-notification-lab--action "jpnotifs.add-var" :digest digest)
         :variant "tonal"))))
     (jetpacs-component-panel
      "LIVE INTERPOLATED PREVIEW"
      (list
       (jetpacs-notifications-render-preview
        draft
        :expanded jetpacs-notification-lab--preview-expanded
        :toggle-expand-action (jetpacs-notification-lab--action
                               "jpnotifs.toggle-expand")))))))

(defun jetpacs-notification-lab--action-summary (act idx)
  "Build disclosure caption string for action ACT at 0-based position IDX."
  (let ((parts (list (plist-get act :action))))
    (unless (plist-get act :enabled) (push "HIDDEN" parts))
    (when (>= idx 3) (push "overflow (>3)" parts))
    (when-let* ((ic (plist-get act :icon)))
      (push (format "icon:%s" ic) parts))
    (when (plist-get act :dismiss) (push "auto-dismiss" parts))
    (when-let* ((inp (plist-get act :input)))
      (push (format "inline-reply(%s)" (or (plist-get inp :key) "reply")) parts))
    (string-join (nreverse parts) " · ")))

(defun jetpacs-notification-lab--actions-section ()
  "Render the Actions tab: ordered actions, inspector, and Add panel."
  (let* ((draft (jetpacs-notification-lab--ensure-draft))
         (digest (jetpacs-notification-lab--digest))
         (cur-id (plist-get draft :id))
         (preset (jetpacs-notifications-preset cur-id))
         (preset-aids (and preset
                           (mapcar (lambda (a) (plist-get a :id))
                                   (plist-get preset :actions))))
         (actions (plist-get draft :actions))
         (total (length actions))
         (selected (or (cl-find jetpacs-notification-lab--selected-action-id
                                actions
                                :key (lambda (a) (plist-get a :id))
                                :test #'equal)
                       (car actions)))
         (idx -1))
    (delq
     nil
     (list
      (jetpacs-component-panel
       (format "ORDERED ACTIONS (%d · ANDROID SHOWS FIRST 3 ENABLED)" total)
       (if (null actions)
           (list (jetpacs-text "No actions configured on this notification."
                               :style "caption"))
         (mapcar
          (lambda (a)
            (cl-incf idx)
            (let* ((aid (plist-get a :id))
                   (from-preset (member aid preset-aids))
                   (focused (and selected (equal aid (plist-get selected :id)))))
              (jetpacs-collapsible
               (jetpacs-wire-id "jpnl-act" (concat cur-id ":" aid))
               (jetpacs-column
                (jetpacs-text (format "%d. %s (%s)"
                                      (1+ idx)
                                      (plist-get a :label)
                                      aid)
                              :style "body")
                (jetpacs-text (jetpacs-notification-lab--action-summary a idx)
                              :style "caption"
                              :color (if (plist-get a :enabled)
                                         "on_surface_variant"
                                       "error"))
                :spacing 2)
               (apply #'jetpacs-flow-row
                      (delq nil
                            (list
                             (jetpacs-button
                              "Inspect Action"
                              (jetpacs-notification-lab--action
                               "jpnotifs.select-action" :action aid)
                              :variant "filled")
                             (when (> idx 0)
                               (jetpacs-button
                                "Move Up"
                                (jetpacs-notification-lab--action
                                 "jpnotifs.move-action"
                                 :digest digest :action aid :dir -1)
                                :variant "tonal"))
                             (when (< idx (1- total))
                               (jetpacs-button
                                "Move Down"
                                (jetpacs-notification-lab--action
                                 "jpnotifs.move-action"
                                 :digest digest :action aid :dir 1)
                                :variant "tonal"))
                             (jetpacs-button
                              (if (plist-get a :enabled) "Hide Action" "Enable Action")
                              (jetpacs-notification-lab--action
                               "jpnotifs.toggle-action"
                               :digest digest :action aid :flag "enabled")
                              :variant "outlined")
                             (jetpacs-button
                              (if (plist-get a :dismiss) "Keep Shade Open" "Dismiss on Tap")
                              (jetpacs-notification-lab--action
                               "jpnotifs.toggle-action"
                               :digest digest :action aid :flag "dismiss")
                              :variant "outlined")
                             (jetpacs-button
                              (if (plist-get a :input) "Remove Inline Reply" "Add Inline Reply")
                              (jetpacs-notification-lab--action
                               "jpnotifs.toggle-action"
                               :digest digest :action aid :flag "reply")
                              :variant "tonal")
                             (unless from-preset
                               (jetpacs-button
                                "Delete"
                                (jetpacs-notification-lab--action
                                 "jpnotifs.delete-action"
                                 :digest digest :action aid)
                                :variant "text"))
                             :spacing 8 :run-spacing 8)))
               :collapsed (if focused :json-false t))))
          actions)))
      (when selected
        (let* ((aid (plist-get selected :id))
               (inp (plist-get selected :input))
               (akey (lambda (prop)
                       (jetpacs-wire-id "jpnl-ains"
                                        (concat cur-id ":" aid ":" prop)))))
          (jetpacs-component-panel
           (format "ACTION INSPECTOR · %s" aid)
           (delq
            nil
            (list
             (jetpacs-text-input
              (funcall akey "label")
              :label "Button Label (supports {{var}})"
              :value (or (plist-get selected :label) "")
              :on-change (jetpacs-notification-lab--action
                          "jpnotifs.action-prop"
                          :digest digest :action aid :prop "label"))
             (jetpacs-dropdown
              (funcall akey "icon")
              (mapcar (lambda (ic)
                        (jetpacs-enum-option
                         (if (string-empty-p ic) "No icon" ic) ic))
                      jetpacs-notifications-action-icons)
              :value (or (plist-get selected :icon) "")
              :label "Shade Action Icon"
              :on-change (jetpacs-notification-lab--action
                          "jpnotifs.action-prop"
                          :digest digest :action aid :prop "icon"))
             (jetpacs-text-input
              (funcall akey "verb")
              :label "Remote Action Verb (:action)"
              :value (or (plist-get selected :action) "")
              :on-change (jetpacs-notification-lab--action
                          "jpnotifs.action-prop"
                          :digest digest :action aid :prop "verb"))
             (when (equal (plist-get draft :kind) "reminder")
               (jetpacs-text-input
                (funcall akey "open-surface")
                :label "Action Foreground Surface (:open-surface, optional)"
                :value (or (plist-get selected :open-surface) "")
                :on-change (jetpacs-notification-lab--action
                            "jpnotifs.action-prop"
                            :digest digest :action aid :prop "open-surface")))
             (when inp
               (jetpacs-row
                (jetpacs-with-attrs
                 (jetpacs-text-input
                  (funcall akey "input-key")
                  :label "RemoteInput Field Key"
                  :value (or (plist-get inp :key) "reply")
                  :on-change (jetpacs-notification-lab--action
                              "jpnotifs.action-prop"
                              :digest digest :action aid :prop "input-key"))
                 :weight 1)
                (jetpacs-with-attrs
                 (jetpacs-text-input
                  (funcall akey "input-hint")
                  :label "Inline Reply Hint"
                  :value (or (plist-get inp :hint) "")
                  :on-change (jetpacs-notification-lab--action
                              "jpnotifs.action-prop"
                              :digest digest :action aid :prop "input-hint"))
                 :weight 2)
                :spacing 8)))))))
      (jetpacs-component-panel
       "ADD ACTION / INLINE REPLY"
       (list
        (jetpacs-row
         (jetpacs-with-attrs
          (jetpacs-text-input
           "jpnl-add-act-id"
           :label "Action ID (slug)"
           :value jetpacs-notification-lab--add-act-id
           :on-change (jetpacs-notification-lab--action
                       "jpnotifs.scratch" :slot "act-id"))
          :weight 1)
         (jetpacs-with-attrs
          (jetpacs-text-input
           "jpnl-add-act-label"
           :label "Button Label"
           :value jetpacs-notification-lab--add-act-label
           :on-change (jetpacs-notification-lab--action
                       "jpnotifs.scratch" :slot "act-label"))
          :weight 1)
         :spacing 8)
        (jetpacs-dropdown
         "jpnl-add-act-icon"
         (mapcar (lambda (ic)
                   (jetpacs-enum-option
                    (if (string-empty-p ic) "No icon" ic) ic))
                 jetpacs-notifications-action-icons)
         :value jetpacs-notification-lab--add-act-icon
         :label "Icon"
         :on-change (jetpacs-notification-lab--action
                     "jpnotifs.scratch" :slot "act-icon"))
        (jetpacs-switch
         "jpnl-add-act-reply"
         :checked (if jetpacs-notification-lab--add-act-reply t :json-false)
         :label "Include Android RemoteInput inline text reply"
         :on-change (jetpacs-notification-lab--action "jpnotifs.scratch-reply"))
        (jetpacs-button
         "Append Action to Draft"
         (jetpacs-notification-lab--action "jpnotifs.add-action" :digest digest)
         :variant "filled")))))))

(defun jetpacs-notification-lab--capabilities-summary ()
  "Build a human readout of notification capabilities on the connected host."
  (if (not (jetpacs-connected-p))
      "Disconnected — inline Shade Simulator is active; connect a Companion for live shade & alarm delivery."
    (let ((grants
           (delq nil
                 (mapcar (lambda (cap)
                           (and (jetpacs-granted-p cap) cap))
                         '("surfaces.notification"
                           "reminders.owner"
                           "reminders.actions"
                           "offline.wake"
                           "presentation.snackbar"
                           "presentation.toast")))))
      (if grants
          (format "Connected Companion grants: %s" (string-join grants ", "))
        "Connected Companion grants no notification capabilities."))))

(defun jetpacs-notification-lab--preview-section ()
  "Render simulated Android shade card plus live Companion dry-run controls."
  (let* ((draft (jetpacs-notification-lab--ensure-draft))
         (can-surf (and (jetpacs-connected-p)
                        (jetpacs-granted-p "surfaces.notification")))
         (can-rem (and (jetpacs-connected-p)
                       (jetpacs-granted-p "reminders.owner"))))
    (list
     (jetpacs-component-panel
      "SIMULATED ANDROID SHADE & SNACKBAR PREVIEW"
      (list
       (jetpacs-row
        (jetpacs-with-attrs
         (jetpacs-text
          "Test collapsed vs. expanded BigText layout, action order, and inline RemoteInput replies right on this surface."
          :style "caption")
         :weight 1)
        (unless (equal (plist-get draft :kind) "snackbar")
          (jetpacs-button
           (if jetpacs-notification-lab--preview-expanded
               "Show Collapsed"
             "Show Expanded")
           (jetpacs-notification-lab--action "jpnotifs.toggle-expand")
           :variant "outlined"))
        :spacing 8 :align "center")
       (jetpacs-notifications-render-preview
        draft
        :expanded jetpacs-notification-lab--preview-expanded
        :toggle-expand-action (jetpacs-notification-lab--action
                               "jpnotifs.toggle-expand")
        :action-tap-builder
        (lambda (act)
          (jetpacs-notification-lab--action
           "jpnotifs.sim-tap"
           :action-id (plist-get act :id)
           :label (plist-get act :label)
           :has-reply (if (plist-get act :input) t :json-false)))
        :reply-input-id "jpnl-sim-reply-input"
        :reply-value jetpacs-notification-lab--preview-reply
        :reply-submit-action (jetpacs-notification-lab--action
                              "jpnotifs.scratch" :slot "sim-reply"))))
     (jetpacs-component-panel
      "LIVE COMPANION DRY-RUN TESTER"
      (delq
       nil
       (list
        (jetpacs-text (jetpacs-notification-lab--capabilities-summary)
                      :style "caption")
        (apply #'jetpacs-flow-row
               (delq nil
                     (list
                      (jetpacs-button
                       "Post Live Shade Notification"
                       (jetpacs-notification-lab--action "jpnotifs.test-surface")
                       :icon "notifications_active"
                       :variant (if can-surf "filled" "tonal"))
                      (when jetpacs-notification-lab--live-surface-active
                        (jetpacs-button
                         "Cancel Live Shade"
                         (jetpacs-notification-lab--action "jpnotifs.cancel-surface")
                         :icon "close"
                         :variant "outlined"))
                      (jetpacs-button
                       "Schedule 5s Test Reminder"
                       (jetpacs-notification-lab--action "jpnotifs.test-reminder")
                       :icon "alarm"
                       :variant (if can-rem "filled" "tonal"))
                      (when can-rem
                        (jetpacs-button
                         "Clear Lab Reminders"
                         (jetpacs-notification-lab--action "jpnotifs.clear-reminders")
                         :variant "text"))
                      (jetpacs-button
                       "Show Live Snackbar / Toast"
                       (jetpacs-notification-lab--action "jpnotifs.test-snackbar")
                       :icon "notifications"
                       :variant "tonal")
                      :spacing 8 :run-spacing 8)))
        (when jetpacs-notification-lab--last-test-result
          (jetpacs-column
           (jetpacs-text "Last Dry-Run / Shade Callback Trace:" :style "label")
           (jetpacs-card
            (jetpacs-text jetpacs-notification-lab--last-test-result
                          :style "mono"))
           :spacing 4))))))))

(defun jetpacs-notification-lab--source-section ()
  "Render the inert canonical plist editor for the active notification draft."
  (let ((source (jetpacs-authoring-print
                 (jetpacs-notification-lab--ensure-draft) (* 256 1024))))
    (list
     (jetpacs-component-panel
      "INERT NOTIFICATION SCHEMA (:SCHEMA-VERSION 1)"
      (list
       (jetpacs-text
        "Edit the notification spec plist directly. Saving parses via `jetpacs-authoring-read-one' and validates against the closed `jetpacs-notifications' schema; no Lisp form is ever evaluated."
        :style "caption")
       (jetpacs-editor
        "jpnl-source-editor"
        :value source
        :syntax "elisp"
        :line-numbers t
        :on-save (jetpacs-notification-lab--action
                  "jpnotifs.source" :digest (jetpacs-notification-lab--digest))))))))

;;;; Screen Composition

(defun jetpacs-notification-lab--section-tabs ()
  "Render top navigation tabs for Notification Lab."
  (let ((tabs (mapcar (lambda (cell)
                        (jetpacs-component-tab (car cell) (cdr cell)))
                      jetpacs-notification-lab--sections)))
    (jetpacs-component-scope
     (list
      (jetpacs-component-tabs
       "jpnotifs-sections" tabs jetpacs-notification-lab--section
       (jetpacs-notification-lab--action "jpnotifs.section")
       :scrollable t)))))

(defun jetpacs-notification-lab--screen (back)
  "Build the Jetpacs Notification Lab screen with BACK navigation."
  (let* ((draft (jetpacs-notification-lab--ensure-draft))
         (status-node
          (if jetpacs-notification-lab--draft-error
              (jetpacs-component-panel
               "EDIT REJECTED"
               (list (jetpacs-text jetpacs-notification-lab--draft-error
                                   :color "error")))
            (jetpacs-text
             (format "Editing %s (%s) · kind: %s · %d action(s)%s"
                     (plist-get draft :label)
                     (plist-get draft :id)
                     (plist-get draft :kind)
                     (length (plist-get draft :actions))
                     (if (plist-get draft :enabled) "" " · MUTED"))
             :style "caption")))
         (body-nodes
          (pcase jetpacs-notification-lab--section
            ("presets" (jetpacs-notification-lab--presets-section))
            ("content" (jetpacs-notification-lab--content-section))
            ("actions" (jetpacs-notification-lab--actions-section))
            ("preview" (jetpacs-notification-lab--preview-section))
            ("source" (jetpacs-notification-lab--source-section))
            (_ (jetpacs-notification-lab--presets-section)))))
    (jetpacs-chrome-screen
     jetpacs-notification-lab-title
     (apply #'jetpacs-lazy-column
            (append (list (jetpacs-notification-lab--section-tabs) status-node)
                    body-nodes
                    (list :spacing 12 :content-padding 12)))
     :back back)))

(defun jetpacs-notification-lab--dock-items (surface)
  "Return Notification Lab dock destination for SURFACE."
  (let ((home (jetpacs-shell-surface-for jetpacs-notification-lab-owner)))
    (list (list :label jetpacs-notification-lab-title
                :icon "notifications_active"
                :on-tap (jetpacs-shell-open-surface-action home)
                :selected (equal surface home)))))

;;;; Live Dry-Run Surface Builder & Callback Router

(defun jetpacs-notification-lab--test-action-bindings (draft source-kind)
  "Build `:action-bindings' routing DRAFT actions to `jpnotifs.live-callback'.
SOURCE-KIND identifies `\"surface\"' or `\"reminder\"' in the recorded trace."
  (mapcar
   (lambda (act)
     (let ((aid (plist-get act :id)))
       (cons aid
             (list :action "jpnotifs.live-callback"
                   :args (list :source source-kind
                               :spec_id (plist-get draft :id)
                               :action_id aid)))))
   (plist-get draft :actions)))

(defun jetpacs-notification-lab--live-surface-spec ()
  "Build the live dry-run `notification:jpnotifs-test' SurfaceSpec from draft."
  (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
         (as-surface (plist-put draft :enabled t)))
    (when (string-empty-p (string-trim (or (plist-get as-surface :title) "")))
      (setq as-surface (plist-put as-surface :title (plist-get as-surface :label))))
    (jetpacs-notifications-compile-surface
     as-surface
     :use-samples t
     :action-bindings
     (jetpacs-notification-lab--test-action-bindings as-surface "surface"))))

;;;; Action Handlers

(defun jetpacs-notification-lab--on-section (args params)
  "Switch active Notification Lab tab according to ARGS in PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (let ((val (plist-get args :value)))
      (when (rassoc val jetpacs-notification-lab--sections)
        (setq jetpacs-notification-lab--section val)
        (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-select (args params)
  "Load preset or user notification `:id' from ARGS into Lab on PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (condition-case err
        (let* ((id (plist-get args :id))
               (resolved (jetpacs-notifications-resolve id)))
          (setq jetpacs-notification-lab--selected-id id
                jetpacs-notification-lab--draft (copy-tree resolved)
                jetpacs-notification-lab--draft-error nil)
          (jetpacs-notification-lab--refresh params))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-meta (args params)
  "Update top-level notification metadata from ARGS and refresh PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (condition-case err
        (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
               (key (plist-get args :key))
               (val (or (plist-get args :value) "")))
          (pcase key
            ("label" (setq draft (plist-put draft :label val)))
            ("kind"
             (setq draft (plist-put draft :kind val))
             (when (and (not (equal val "snackbar"))
                        (string-empty-p (string-trim (or (plist-get draft :title) ""))))
               (setq draft (plist-put draft :title (or (plist-get draft :label) "Notification")))))
            ("surface-name" (setq draft (plist-put draft :surface-name val)))
            ("channel" (setq draft (plist-put draft :channel val)))
            ("priority" (setq draft (plist-put draft :priority val)))
            ("category" (setq draft (plist-put draft :category val)))
            ("chronometer" (setq draft (plist-put draft :chronometer val)))
            ("open-surface"
             (setq draft (plist-put draft :open-surface
                                    (if (string-empty-p (string-trim val))
                                        nil (string-trim val)))))
            ("when-offline" (setq draft (plist-put draft :when-offline val)))
            ("ttl-s"
             (let ((trimmed (string-trim val)))
               (unless (string-match-p "\\`[0-9]+\\'" trimmed)
                 (error "TTL must be a positive whole number of seconds"))
               (setq draft (plist-put draft :ttl-s (string-to-number trimmed)))))
            ("variant" (setq draft (plist-put draft :variant val)))
            ("duration" (setq draft (plist-put draft :duration val))))
          (jetpacs-notification-lab--commit-draft draft)
          (jetpacs-notification-lab--refresh params))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-meta-bool (args params)
  "Update boolean metadata `:key' from ARGS and refresh PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (condition-case err
        (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
               (key (plist-get args :key))
               (checked (jetpacs-notifications--bool (plist-get args :value) nil)))
          (pcase key
            ("enabled" (setq draft (plist-put draft :enabled checked)))
            ("ongoing" (setq draft (plist-put draft :ongoing checked))))
          (jetpacs-notification-lab--commit-draft draft)
          (jetpacs-notification-lab--refresh params))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-content (args params)
  "Update `:title', `:body', or `:extra-lines' template in ARGS on PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (condition-case err
        (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
               (part (plist-get args :part))
               (val (or (plist-get args :value) "")))
          (pcase part
            ("title" (setq draft (plist-put draft :title val)))
            ("body" (setq draft (plist-put draft :body val)))
            ("extra-lines"
             (let ((lines (seq-filter (lambda (s) (not (string-empty-p s)))
                                      (mapcar #'string-trim
                                              (split-string val "\n" t)))))
               (setq draft (plist-put draft :extra-lines lines)))))
          (jetpacs-notification-lab--commit-draft draft)
          (jetpacs-notification-lab--refresh params))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-sample-var (args params)
  "Update sample variable `:var' in ARGS and refresh PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (condition-case err
        (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
               (vname (plist-get args :var))
               (vval (or (plist-get args :value) ""))
               (vars (copy-tree (plist-get draft :sample-vars))))
          (setf (alist-get vname vars nil nil #'equal) vval)
          (jetpacs-notification-lab--commit-draft
           (plist-put draft :sample-vars vars))
          (jetpacs-notification-lab--refresh params))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-add-var (args params)
  "Add or update scratch sample variable verified by ARGS and refresh PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (condition-case err
        (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
               (vname (string-trim jetpacs-notification-lab--add-var-name))
               (vval jetpacs-notification-lab--add-var-val)
               (vars (copy-tree (plist-get draft :sample-vars))))
          (when (string-empty-p vname)
            (error "Enter a non-empty variable name"))
          (setf (alist-get vname vars nil nil #'equal) vval)
          (jetpacs-notification-lab--commit-draft
           (plist-put draft :sample-vars vars))
          (jetpacs-notification-lab--refresh params))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-delete-var (args params)
  "Delete sample variable `:var' from draft verified by ARGS on PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
           (vname (plist-get args :var))
           (vars (cl-remove vname (plist-get draft :sample-vars)
                            :key #'car :test #'equal)))
      (jetpacs-notification-lab--commit-draft
       (plist-put draft :sample-vars vars))
      (jetpacs-notification-lab--refresh params))))

(defun jetpacs-notification-lab--on-save (args params)
  "Persist active draft verified by ARGS and refresh PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (condition-case err
        (let* ((draft (jetpacs-notification-lab--ensure-draft))
               (id (plist-get draft :id)))
          (if (jetpacs-notification-lab--preset-p id)
              (progn
                (jetpacs-notifications-save-override id draft)
                (jetpacs-shell-notify "Saved notification preset override" "app:jpnotifs"))
            (jetpacs-notifications-save-user-notification draft)
            (jetpacs-shell-notify "Saved user notification" "app:jpnotifs"))
          (setq jetpacs-notification-lab--draft-error nil)
          (jetpacs-notification-lab--refresh params))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-reset-preset (_args params)
  "Clear saved override for the active preset and refresh PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (let ((id jetpacs-notification-lab--selected-id))
      (when (jetpacs-notification-lab--preset-p id)
        (jetpacs-notifications-reset-override id)
        (setq jetpacs-notification-lab--draft
              (copy-tree (jetpacs-notifications-preset id))
              jetpacs-notification-lab--draft-error nil)
        (jetpacs-shell-notify "Reset to default preset" "app:jpnotifs")
        (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-delete-user (_args params)
  "Delete active standalone user notification and refresh PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (let ((id jetpacs-notification-lab--selected-id))
      (unless (jetpacs-notification-lab--preset-p id)
        (jetpacs-notifications-delete-user-notification id)
        (setq jetpacs-notification-lab--selected-id "jetpacs:showcase.inline-reply"
              jetpacs-notification-lab--draft nil
              jetpacs-notification-lab--draft-error nil)
        (jetpacs-shell-notify "Deleted user notification" "app:jpnotifs")
        (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-scratch (args params)
  "Update process-local scratch fields from ARGS when PARAMS is live."
  (when (jetpacs-notification-lab--live-p params)
    (let ((slot (plist-get args :slot))
          (val (or (plist-get args :value) "")))
      (pcase slot
        ("new-id" (setq jetpacs-notification-lab--new-id (string-trim val)))
        ("new-label" (setq jetpacs-notification-lab--new-label val))
        ("var-name" (setq jetpacs-notification-lab--add-var-name (string-trim val)))
        ("var-val" (setq jetpacs-notification-lab--add-var-val val))
        ("act-id" (setq jetpacs-notification-lab--add-act-id (string-trim val)))
        ("act-label" (setq jetpacs-notification-lab--add-act-label val))
        ("act-icon" (setq jetpacs-notification-lab--add-act-icon val))
        ("sim-reply" (setq jetpacs-notification-lab--preview-reply val))))))

(defun jetpacs-notification-lab--on-scratch-reply (args params)
  "Toggle scratch inline-reply switch from ARGS when PARAMS is live."
  (when (jetpacs-notification-lab--live-p params)
    (setq jetpacs-notification-lab--add-act-reply
          (jetpacs-notifications--bool (plist-get args :value) nil))))

(defun jetpacs-notification-lab--on-clone (_args params)
  "Clone the active draft into a standalone user notification on PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (condition-case err
        (let* ((new-id (string-trim jetpacs-notification-lab--new-id))
               (new-lbl (string-trim jetpacs-notification-lab--new-label))
               (clone (copy-tree (jetpacs-notification-lab--ensure-draft))))
          (when (jetpacs-notification-lab--preset-p new-id)
            (error "Choose an ID not already owned by a code preset"))
          (setq clone (plist-put clone :id new-id))
          (setq clone (plist-put clone :owner "user"))
          (setq clone (plist-put clone :label (if (string-empty-p new-lbl) new-id new-lbl)))
          (setq clone (plist-put clone :surface-name
                                 (replace-regexp-in-string "[^A-Za-z0-9_.-]" "-" new-id)))
          (jetpacs-notifications-save-user-notification clone)
          (setq jetpacs-notification-lab--selected-id new-id
                jetpacs-notification-lab--draft clone
                jetpacs-notification-lab--draft-error nil)
          (jetpacs-shell-notify "Cloned as user notification" "app:jpnotifs")
          (jetpacs-notification-lab--refresh params))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-new-blank (_args params)
  "Create a new standalone user notification and refresh PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (condition-case err
        (let* ((new-id (string-trim jetpacs-notification-lab--new-id))
               (new-lbl (string-trim jetpacs-notification-lab--new-label))
               (blank (list :schema-version 1
                            :id new-id
                            :owner "user"
                            :kind "surface"
                            :label (if (string-empty-p new-lbl) "New Notification" new-lbl)
                            :enabled t
                            :surface-name (replace-regexp-in-string
                                           "[^A-Za-z0-9_.-]" "-" new-id)
                            :channel "general"
                            :priority "default"
                            :title (if (string-empty-p new-lbl) "New Notification" new-lbl)
                            :body "{{message}}"
                            :sample-vars '(("message" . "Hello from Jetpacs Notification Lab")))))
          (when (jetpacs-notification-lab--preset-p new-id)
            (error "Choose an ID not already owned by a code preset"))
          (let ((valid (jetpacs-notifications-save-user-notification blank)))
            (setq jetpacs-notification-lab--selected-id new-id
                  jetpacs-notification-lab--draft valid
                  jetpacs-notification-lab--draft-error nil)
            (jetpacs-shell-notify "Created user notification" "app:jpnotifs")
            (jetpacs-notification-lab--refresh params)))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-select-action (args params)
  "Select `:action' ID in ARGS for inspection and refresh PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (setq jetpacs-notification-lab--selected-action-id (plist-get args :action))
    (jetpacs-notification-lab--refresh params)))

(defun jetpacs-notification-lab--on-move-action (args params)
  "Reorder `:action' up or down per ARGS and refresh PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
           (vec (vconcat (plist-get draft :actions)))
           (aid (plist-get args :action))
           (dir (plist-get args :dir))
           (pos (cl-position aid vec :key (lambda (a) (plist-get a :id))
                             :test #'equal))
           (target (and pos (+ pos dir))))
      (when (and pos target (<= 0 target (1- (length vec))))
        (cl-rotatef (aref vec pos) (aref vec target))
        (jetpacs-notification-lab--commit-draft
         (plist-put draft :actions (append vec nil)))
        (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-toggle-action (args params)
  "Toggle `:flag' on `:action' in ARGS and refresh PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (condition-case err
        (let ((aid (plist-get args :action))
              (flag (plist-get args :flag)))
          (jetpacs-notification-lab--update-action
           aid
           (lambda (a)
             (pcase flag
               ("enabled" (plist-put a :enabled (not (plist-get a :enabled))))
               ("dismiss" (plist-put a :dismiss (not (plist-get a :dismiss))))
               ("reply"
                (if (plist-get a :input)
                    (plist-put a :input nil)
                  (plist-put a :input '(:key "reply" :hint "Type reply…"))))
               (_ a))))
          (jetpacs-notification-lab--refresh params))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-delete-action (args params)
  "Remove non-preset `:action' in ARGS from draft and refresh PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
           (aid (plist-get args :action))
           (rem (cl-remove aid (plist-get draft :actions)
                           :key (lambda (a) (plist-get a :id))
                           :test #'equal)))
      (jetpacs-notification-lab--commit-draft (plist-put draft :actions rem))
      (jetpacs-notification-lab--refresh params))))

(defun jetpacs-notification-lab--on-add-action (args params)
  "Append a new action button verified by ARGS and refresh PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (condition-case err
        (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
               (aid (string-trim jetpacs-notification-lab--add-act-id))
               (lbl (string-trim jetpacs-notification-lab--add-act-label))
               (ic (string-trim jetpacs-notification-lab--add-act-icon))
               (new-act
                (append
                 (list :id aid
                       :label (if (string-empty-p lbl) aid lbl)
                       :action "jpnotifs.live-callback"
                       :enabled t
                       :dismiss t)
                 (unless (string-empty-p ic)
                   (list :icon ic))
                 (when jetpacs-notification-lab--add-act-reply
                   (list :input '(:key "reply" :hint "Type inline reply…"))))))
          (jetpacs-notification-lab--commit-draft
           (plist-put draft :actions
                      (append (plist-get draft :actions) (list new-act))))
          (setq jetpacs-notification-lab--selected-action-id aid)
          (jetpacs-shell-notify (format "Added action %s" aid) "app:jpnotifs")
          (jetpacs-notification-lab--refresh params))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-action-prop (args params)
  "Apply action Inspector property edit from ARGS and refresh PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (condition-case err
        (let ((aid (plist-get args :action))
              (prop (plist-get args :prop))
              (val (or (plist-get args :value) "")))
          (jetpacs-notification-lab--update-action
           aid
           (lambda (a)
             (pcase prop
               ("label" (plist-put a :label val))
               ("icon" (plist-put a :icon (if (string-empty-p val) nil val)))
               ("verb" (plist-put a :action val))
               ("open-surface"
                (plist-put a :open-surface
                           (if (string-empty-p (string-trim val))
                               nil (string-trim val))))
               ("input-key"
                (let ((cur (copy-sequence (or (plist-get a :input)
                                              '(:key "reply" :hint "")))))
                  (plist-put a :input (plist-put cur :key (string-trim val)))))
               ("input-hint"
                (let ((cur (copy-sequence (or (plist-get a :input)
                                              '(:key "reply" :hint "")))))
                  (plist-put a :input (plist-put cur :hint val))))
               (_ a))))
          (jetpacs-notification-lab--refresh params))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

(defun jetpacs-notification-lab--on-toggle-expand (_args params)
  "Toggle collapsed vs. expanded shade simulator state on PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (setq jetpacs-notification-lab--preview-expanded
          (not jetpacs-notification-lab--preview-expanded))
    (jetpacs-notification-lab--refresh params)))

(defun jetpacs-notification-lab--on-sim-tap (args params)
  "Record a simulated shade action tap or inline reply in ARGS on PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (let* ((aid (plist-get args :action-id))
           (lbl (plist-get args :label))
           (has-reply (jetpacs-notifications--bool (plist-get args :has-reply) nil))
           (trace (append
                   (list :mode "simulated-shade"
                         :spec-id (plist-get (jetpacs-notification-lab--ensure-draft) :id)
                         :action-id aid
                         :label lbl)
                   (when has-reply
                     (list :inline-reply jetpacs-notification-lab--preview-reply)))))
      (setq jetpacs-notification-lab--last-test-result
            (jetpacs-authoring-print trace 65536))
      (when has-reply
        (setq jetpacs-notification-lab--preview-reply ""))
      (jetpacs-shell-notify (format "Simulated action: %s" lbl) "app:jpnotifs")
      (jetpacs-notification-lab--refresh params))))

(defun jetpacs-notification-lab--on-test-surface (_args params)
  "Publish active draft to `notification:jpnotifs-test' surface on PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (if (not (and (jetpacs-connected-p)
                  (jetpacs-granted-p "surfaces.notification")))
        (progn
          (jetpacs-shell-notify
           "Connected host does not grant surfaces.notification — use Simulated Shade or Live Snackbar"
           "app:jpnotifs")
          'accepted)
      (unless jetpacs-notification-lab--live-surface-active
        (setq jetpacs-notification-lab--live-surface-active t)
        (with-jetpacs-owner jetpacs-notification-lab-owner
          (jetpacs-shell-define-root
           jetpacs-notification-lab-test-surface
           #'jetpacs-notification-lab--live-surface-spec)))
      (setq jetpacs-notification-lab--last-test-result
            (jetpacs-authoring-print
             (list :mode "live-surface-posted"
                   :surface jetpacs-notification-lab-test-surface
                   :spec-id (plist-get (jetpacs-notification-lab--ensure-draft) :id))
             65536))
      (jetpacs-flow-continue
       (lambda ()
         (ignore-errors
           (jetpacs-shell-push jetpacs-notification-lab-test-surface))
         (jetpacs-shell-notify "Posted live shade notification" "app:jpnotifs")
         (jetpacs-notification-lab--refresh params)))
      'accepted)))

(defun jetpacs-notification-lab--on-cancel-surface (_args params)
  "Cancel active `notification:jpnotifs-test' shade notification on PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (when jetpacs-notification-lab--live-surface-active
      (setq jetpacs-notification-lab--live-surface-active nil)
      (jetpacs-flow-continue
       (lambda ()
         (ignore-errors
           (jetpacs-shell-remove-root jetpacs-notification-lab-test-surface))
         (jetpacs-shell-notify "Cancelled live shade notification" "app:jpnotifs")
         (jetpacs-notification-lab--refresh params))))
    'accepted))

(defun jetpacs-notification-lab--on-test-reminder (_args params)
  "Arm a 5-second SPEC §18.6 device reminder from active draft on PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (if (not (and (jetpacs-connected-p)
                  (jetpacs-granted-p "reminders.owner")))
        (progn
          (jetpacs-shell-notify
           "Connected host does not grant reminders.owner"
           "app:jpnotifs")
          'accepted)
      (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
             (as-rem (plist-put draft :enabled t))
             (_ (when (string-empty-p (string-trim (or (plist-get as-rem :title) "")))
                  (setq as-rem (plist-put as-rem :title (plist-get as-rem :label)))))
             (at-ms (+ (truncate (* 1000 (float-time (current-time)))) 5000))
             (rem-id (format "jpnotifs-dryrun-%d" (mod at-ms 1000000)))
             (compiled
              (jetpacs-notifications-compile-reminder
               as-rem
               :reminder-id rem-id
               :at-ms at-ms
               :use-samples t
               :tap-action (list :action "jpnotifs.live-callback"
                                 :args (list :source "reminder-body"
                                             :spec_id (plist-get as-rem :id)))
               :action-bindings
               (jetpacs-notification-lab--test-action-bindings as-rem "reminder"))))
        (setq jetpacs-notification-lab--last-test-result
              (jetpacs-authoring-print
               (list :mode "live-reminder-armed"
                     :owner jetpacs-notification-lab-owner
                     :reminder-id rem-id
                     :fires-in-ms 5000)
               65536))
        (jetpacs-flow-continue
         (lambda ()
           (condition-case err
               (progn
                 (jetpacs-reminders-set (list compiled)
                                        :owner jetpacs-notification-lab-owner)
                 (jetpacs-shell-notify "Armed test reminder (fires in 5s)" "app:jpnotifs"))
             (error
              (jetpacs-notification-lab--set-error err)))
           (jetpacs-notification-lab--refresh params)))
        'accepted))))

(defun jetpacs-notification-lab--on-clear-reminders (_args params)
  "Clear any scheduled Notification Lab test reminders on PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (when (and (jetpacs-connected-p) (jetpacs-granted-p "reminders.owner"))
      (jetpacs-flow-continue
       (lambda ()
         (ignore-errors
           (jetpacs-reminders-clear jetpacs-notification-lab-owner))
         (jetpacs-shell-notify "Cleared Notification Lab reminders" "app:jpnotifs")
         (jetpacs-notification-lab--refresh params))))
    'accepted))

(defun jetpacs-notification-lab--on-test-snackbar (_args params)
  "Trigger a live in-app Snackbar or Toast from the active draft on PARAMS."
  (when (jetpacs-notification-lab--live-p params)
    (let* ((draft (copy-tree (jetpacs-notification-lab--ensure-draft)))
           (as-snack (plist-put draft :enabled t)))
      (jetpacs-flow-continue
       (lambda ()
         (let ((sent (jetpacs-notifications-send-snackbar
                      as-snack
                      :use-samples t
                      :surface "app:jpnotifs"
                      :on-action
                      (lambda ()
                        (setq jetpacs-notification-lab--last-test-result
                              (jetpacs-authoring-print
                               (list :mode "live-snackbar-action"
                                     :spec-id (plist-get draft :id))
                               65536))
                        (ignore-errors
                          (jetpacs-shell-push "app:jpnotifs"))))))
           (setq jetpacs-notification-lab--last-test-result
                 (jetpacs-authoring-print
                  (list :mode "live-snackbar-shown"
                        :text sent)
                  65536))
           (jetpacs-notification-lab--refresh params)))))
    'accepted))

(defun jetpacs-notification-lab--on-live-callback (args params)
  "Record an Android shade tap or `RemoteInput' reply in ARGS and PARAMS."
  (let* ((fields (plist-get params :fields))
         (trace (append
                 (list :mode "live-companion-callback"
                       :args args)
                 (when fields
                   (list :fields fields)))))
    (setq jetpacs-notification-lab--last-test-result
          (jetpacs-authoring-print trace 65536)
          jetpacs-notification-lab--section "preview")
    (jetpacs-flow-continue
     (lambda ()
       (ignore-errors (jetpacs-shell-push "app:jpnotifs"))))
    'accepted))

(defun jetpacs-notification-lab--on-source (args params)
  "Validate and apply inert notification plist source in ARGS on PARAMS."
  (when (and (jetpacs-notification-lab--live-p params)
             (equal (plist-get args :digest) (jetpacs-notification-lab--digest)))
    (condition-case err
        (let ((parsed (jetpacs-notification-lab-parse-source
                       (plist-get args :value))))
          (setq jetpacs-notification-lab--selected-id (plist-get parsed :id)
                jetpacs-notification-lab--draft (copy-tree parsed)
                jetpacs-notification-lab--draft-error nil)
          (jetpacs-shell-notify "Source validated and applied" "app:jpnotifs")
          (jetpacs-notification-lab--refresh params))
      (error (jetpacs-notification-lab--set-error err)
             (jetpacs-notification-lab--refresh params)))))

;;;; Registration & Lifecycle

(defconst jetpacs-notification-lab--verbs
  '("jpnotifs.section" "jpnotifs.select" "jpnotifs.meta" "jpnotifs.meta-bool"
    "jpnotifs.content" "jpnotifs.sample-var" "jpnotifs.add-var"
    "jpnotifs.delete-var" "jpnotifs.save" "jpnotifs.reset-preset"
    "jpnotifs.delete-user" "jpnotifs.scratch" "jpnotifs.scratch-reply"
    "jpnotifs.clone" "jpnotifs.new-blank" "jpnotifs.select-action"
    "jpnotifs.move-action" "jpnotifs.toggle-action" "jpnotifs.delete-action"
    "jpnotifs.add-action" "jpnotifs.action-prop" "jpnotifs.toggle-expand"
    "jpnotifs.sim-tap" "jpnotifs.test-surface" "jpnotifs.cancel-surface"
    "jpnotifs.test-reminder" "jpnotifs.clear-reminders"
    "jpnotifs.test-snackbar" "jpnotifs.live-callback" "jpnotifs.source")
  "Wire actions owned by `jetpacs-notification-lab'.")

(defun jetpacs-notification-lab-register ()
  "Register Notification Lab showcase presets, actions, surface, and app."
  (dolist (preset jetpacs-notification-lab--starter-presets)
    (jetpacs-notifications-register-preset preset))
  (with-jetpacs-owner jetpacs-notification-lab-owner
    (jetpacs-defaction
     "jpnotifs.section" #'jetpacs-notification-lab--on-section
     :args '((:name value :type "text" :required t))
     :doc "Switch active Jetpacs Notification Lab section tab")
    (jetpacs-defaction
     "jpnotifs.select" #'jetpacs-notification-lab--on-select
     :args '((:name id :type "text" :required t))
     :doc "Load a registered preset or user notification into Notification Lab")
    (jetpacs-defaction
     "jpnotifs.meta" #'jetpacs-notification-lab--on-meta
     :args '((:name digest :type "text" :required t)
             (:name key :type "text" :required t)
             (:name value :type "text" :required t))
     :doc "Update top-level notification kind, channel, priority, or timing")
    (jetpacs-defaction
     "jpnotifs.meta-bool" #'jetpacs-notification-lab--on-meta-bool
     :args '((:name digest :type "text" :required t)
             (:name key :type "text" :required t)
             (:name value :type "boolean" :required t))
     :doc "Toggle enabled or ongoing boolean flags on the active notification draft")
    (jetpacs-defaction
     "jpnotifs.content" #'jetpacs-notification-lab--on-content
     :args '((:name digest :type "text" :required t)
             (:name part :type "text" :required t)
             (:name value :type "text" :required t))
     :doc "Update notification title, body, or expanded extra-lines templates")
    (jetpacs-defaction
     "jpnotifs.sample-var" #'jetpacs-notification-lab--on-sample-var
     :args '((:name digest :type "text" :required t)
             (:name var :type "text" :required t)
             (:name value :type "text" :required t))
     :doc "Update one sample template variable value in Notification Lab")
    (jetpacs-defaction
     "jpnotifs.add-var" #'jetpacs-notification-lab--on-add-var
     :args '((:name digest :type "text" :required t))
     :doc "Add or update a sample template variable in Notification Lab")
    (jetpacs-defaction
     "jpnotifs.delete-var" #'jetpacs-notification-lab--on-delete-var
     :args '((:name digest :type "text" :required t)
             (:name var :type "text" :required t))
     :doc "Remove a sample template variable from the active draft")
    (jetpacs-defaction
     "jpnotifs.save" #'jetpacs-notification-lab--on-save
     :args '((:name digest :type "text" :required t))
     :doc "Save the active Notification Lab draft as a preset override or user spec")
    (jetpacs-defaction
     "jpnotifs.reset-preset" #'jetpacs-notification-lab--on-reset-preset
     :doc "Reset the selected notification preset to its default definition")
    (jetpacs-defaction
     "jpnotifs.delete-user" #'jetpacs-notification-lab--on-delete-user
     :doc "Delete the selected standalone user notification")
    (jetpacs-defaction
     "jpnotifs.scratch" #'jetpacs-notification-lab--on-scratch
     :args '((:name slot :type "text" :required t)
             (:name value :type "text" :required t))
     :doc "Update process-local scratch inputs in Notification Lab")
    (jetpacs-defaction
     "jpnotifs.scratch-reply" #'jetpacs-notification-lab--on-scratch-reply
     :args '((:name value :type "boolean" :required t))
     :doc "Toggle inline-reply scratch switch for adding a notification action")
    (jetpacs-defaction
     "jpnotifs.clone" #'jetpacs-notification-lab--on-clone
     :doc "Clone the current Notification Lab draft into a standalone user spec")
    (jetpacs-defaction
     "jpnotifs.new-blank" #'jetpacs-notification-lab--on-new-blank
     :doc "Create a new standalone user notification")
    (jetpacs-defaction
     "jpnotifs.select-action" #'jetpacs-notification-lab--on-select-action
     :args '((:name action :type "text" :required t))
     :doc "Focus a notification action in the Notification Lab Inspector")
    (jetpacs-defaction
     "jpnotifs.move-action" #'jetpacs-notification-lab--on-move-action
     :args '((:name digest :type "text" :required t)
             (:name action :type "text" :required t)
             (:name dir :type "number" :required t))
     :doc "Reorder one notification action up or down")
    (jetpacs-defaction
     "jpnotifs.toggle-action" #'jetpacs-notification-lab--on-toggle-action
     :args '((:name digest :type "text" :required t)
             (:name action :type "text" :required t)
             (:name flag :type "text" :required t))
     :doc "Toggle enabled, auto-dismiss, or inline-reply on a notification action")
    (jetpacs-defaction
     "jpnotifs.delete-action" #'jetpacs-notification-lab--on-delete-action
     :args '((:name digest :type "text" :required t)
             (:name action :type "text" :required t))
     :doc "Remove a user-added action from the active notification draft")
    (jetpacs-defaction
     "jpnotifs.add-action" #'jetpacs-notification-lab--on-add-action
     :args '((:name digest :type "text" :required t))
     :doc "Append a new shade action or inline-reply button to the active draft")
    (jetpacs-defaction
     "jpnotifs.action-prop" #'jetpacs-notification-lab--on-action-prop
     :args '((:name digest :type "text" :required t)
             (:name action :type "text" :required t)
             (:name prop :type "text" :required t)
             (:name value :type "text" :required t))
     :doc "Update one notification action property in the Inspector")
    (jetpacs-defaction
     "jpnotifs.toggle-expand" #'jetpacs-notification-lab--on-toggle-expand
     :doc "Toggle collapsed vs. expanded mode on the simulated shade preview")
    (jetpacs-defaction
     "jpnotifs.sim-tap" #'jetpacs-notification-lab--on-sim-tap
     :args '((:name action-id :type "text" :required t)
             (:name label :type "text" :required t)
             (:name has-reply :type "boolean" :required t))
     :doc "Simulate tapping a shade action or submitting an inline reply")
    (jetpacs-defaction
     "jpnotifs.test-surface" #'jetpacs-notification-lab--on-test-surface
     :doc "Publish the active draft to a live Companion notification surface")
    (jetpacs-defaction
     "jpnotifs.cancel-surface" #'jetpacs-notification-lab--on-cancel-surface
     :doc "Cancel the live Notification Lab test shade surface")
    (jetpacs-defaction
     "jpnotifs.test-reminder" #'jetpacs-notification-lab--on-test-reminder
     :doc "Schedule a 5-second live device reminder from the active draft")
    (jetpacs-defaction
     "jpnotifs.clear-reminders" #'jetpacs-notification-lab--on-clear-reminders
     :doc "Clear scheduled Notification Lab test reminders on the Companion")
    (jetpacs-defaction
     "jpnotifs.test-snackbar" #'jetpacs-notification-lab--on-test-snackbar
     :doc "Trigger a live in-app snackbar or toast from the active draft")
    (jetpacs-defaction
     "jpnotifs.live-callback" #'jetpacs-notification-lab--on-live-callback
     :any-surface t
     :args '((:name source :type "text")
             (:name spec_id :type "text")
             (:name action_id :type "text")
             (:name owner :type "text")
             (:name reminder_id :type "text"))
     :doc "Receive live shade action taps and RemoteInput replies for Notification Lab")
    (jetpacs-defaction
     "jpnotifs.source" #'jetpacs-notification-lab--on-source
     :args '((:name digest :type "text" :required t)
             (:name value :type "text" :required t))
     :doc "Validate and apply an inert notification spec plist from Source view")
    (jetpacs-chrome-define-root
     jetpacs-notification-lab-owner "home" #'jetpacs-notification-lab--screen :required t))
  (jetpacs-defapp
   jetpacs-notification-lab-owner
   :label jetpacs-notification-lab-title
   :icon "notifications_active"
   :surfaces (list jetpacs-notification-lab-owner)
   :dock #'jetpacs-notification-lab--dock-items
   :requires-extensions '("jetpacs.components")
   :order 94))

(defun jetpacs-notification-lab-unregister ()
  "Unregister Notification Lab actions, test shade surface, and app identity."
  (when jetpacs-notification-lab--live-surface-active
    (setq jetpacs-notification-lab--live-surface-active nil)
    (ignore-errors
      (jetpacs-shell-remove-root jetpacs-notification-lab-test-surface)))
  (dolist (v jetpacs-notification-lab--verbs)
    (jetpacs-undefaction v))
  (jetpacs-apps-unregister jetpacs-notification-lab-owner)
  (jetpacs-chrome-remove jetpacs-notification-lab-owner)
  (setq jetpacs-notification-lab--draft nil
        jetpacs-notification-lab--draft-error nil
        jetpacs-notification-lab--section "presets"
        jetpacs-notification-lab--selected-id "jetpacs:showcase.inline-reply"))

(jetpacs-notification-lab-register)

;;;###autoload
(defun jetpacs-notification-lab ()
  "Open Jetpacs Notification Lab on the connected Companion."
  (interactive)
  (jetpacs-chrome-reset-screens jetpacs-notification-lab-owner))

(defun jetpacs-notification-lab-unload-function ()
  "Unload Notification Lab cleanly."
  (jetpacs-notification-lab-unregister)
  nil)

(provide 'jetpacs-notification-lab)
;;; jetpacs-notification-lab.el ends here
