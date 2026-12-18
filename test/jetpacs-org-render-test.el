;;; jetpacs-org-render-test.el --- JA-5b: the org render skin -*- lexical-binding: t; -*-

;;; Commentary:

;; JA-5b's slice of the JA-5 exit gate (docs/PLAN-jetpacs-apps.md JA-5):
;; a fontified org fixture renders to a byte-asserted golden
;; (test/goldens/org-render.golden — regenerate by evaluating
;; `jetpacs-org-render-test--write-golden' after a reviewed change);
;; native upgrades charge the shared budgets (table cells against the
;; A2 aggregate, bytes against the frame allowance) and truncate
;; truthfully; images ship as data: URIs through the org root allowlist
;; with every refusal a silent degrade; the span-action arms mint taps
;; only where intended; and the two verbs run the sections gate order.
;; The TRAP fixture distills org_parser's test corpus — the render and
;; every span arm must survive all of it without signaling.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'ebp)
(require 'jetpacs-org-render)

(ert-deftest jetpacs-org-render-context-is-surface-local-and-resettable ()
  "Two hosts can render one buffer without replacing each other's links."
  (let ((buffer (generate-new-buffer " *org-context-test*"))
        (presenter-a (lambda (&rest _) 'a))
        (presenter-b (lambda (&rest _) 'b))
        observed)
    (unwind-protect
        (progn
          (with-current-buffer buffer (org-mode))
          (cl-letf (((symbol-function 'jetpacs-org-render)
                     (lambda (_buffer)
                       (setq observed
                             (list jetpacs-org-render-reader-typography
                                   jetpacs-org-render-hide-widen))
                       '(rendered))))
            (should
             (equal (jetpacs-org-render-in-context
                     buffer :surface "app:a"
                     :follow-destination presenter-a
                     :reader-typography t :hide-widen t)
                    '(rendered)))
            (should (equal observed '(t t)))
            (jetpacs-org-render-in-context
             buffer :surface "app:b" :follow-destination presenter-b))
          (should (equal observed '(nil nil)))
          (should (eq (jetpacs-org-render--presenter-for
                       (buffer-name buffer) "app:a")
                      presenter-a))
          (should (eq (jetpacs-org-render--presenter-for
                       (buffer-name buffer) "app:b")
                      presenter-b))
          (should (= (jetpacs-org-render-clear-context nil "app:a") 1))
          (should-not (jetpacs-org-render--presenter-for
                       (buffer-name buffer) "app:a"))
          (should (eq (jetpacs-org-render--presenter-for
                       (buffer-name buffer) "app:b")
                      presenter-b))
          (jetpacs-org-render-reset)
          (should-not (jetpacs-org-render--presenter-for
                       (buffer-name buffer) "app:a")))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest jetpacs-org-render-indented-drawers-and-blocks-fold-on-tap ()
  "Indented drawer and block lines carry `jetpacs.buffer.fold' at column 0 too."
  (with-temp-buffer
    (insert "* Heading\n  :PROPERTIES:\n  :ID: x\n  :END:\n  #+begin_src python\n  1\n  #+end_src\n")
    (org-mode)
    (goto-char (point-min))
    (search-forward ":PROPERTIES:")
    (let ((bol (line-beginning-position)))
      (should (equal (plist-get (jetpacs-org-render--span-action bol (buffer-name))
                                :action)
                     "jetpacs.buffer.fold")))
    (search-forward "#+begin_src")
    (let ((bol (line-beginning-position)))
      (should (equal (plist-get (jetpacs-org-render--span-action bol (buffer-name))
                                :action)
                     "jetpacs.buffer.fold")))))

(ert-deftest jetpacs-org-render-drawers-share-controls-and-revalidate-ranges ()
  "Real drawers expose tonal controls; forged extents cannot hide other text."
  (with-temp-buffer
    (insert "* Parent\n:PROPERTIES:\n:ID: parent\n:END:\n:logbook:\nEntry\n:end:\n#+begin_src text\n:LOGBOOK:\nExample\n:END:\n#+end_src\n** Child\n:PROPERTIES:\n:ID: child\n:END:\n")
    (org-mode)
    (let* ((jetpacs-buffer-exposed (make-hash-table :test #'equal))
           (drawers (jetpacs-org-render-heading-drawers (point-min)))
           (controls (jetpacs-org-render-drawer-controls drawers (buffer-name)))
           (args (plist-get (plist-get (car controls) :on_tap) :args)))
      (should (equal (mapcar (lambda (drawer) (plist-get drawer :name)) drawers)
                     '("PROPERTIES" "LOGBOOK")))
      (should (equal (mapcar (lambda (control) (plist-get control :variant)) controls)
                     '("tonal" "tonal")))
      (should (eq (jetpacs-org-render--toggle-drawer
                   (plist-put (copy-sequence args) :end (point-max)) nil)
                  'stale))
      (should-not (overlays-in (point-min) (point-max))))))

(ert-deftest jetpacs-org-render-exclusive-drawers-switch-and-close ()
  "Exclusive selection normalizes legacy visibility without changing source."
  (with-temp-buffer
    (insert "* Parent\n:PROPERTIES:\n:ID: parent\n:END:\n:LOGBOOK:\nEntry\n:END:\n** Child\n:PROPERTIES:\n:ID: child\n:END:\n")
    (org-mode)
    (let* ((original (buffer-string))
           (jetpacs-buffer-exposed (make-hash-table :test #'equal))
           (drawers (jetpacs-org-render-heading-drawers 1))
           (snapshot (copy-tree drawers))
           (controls (jetpacs-org-render-drawer-controls drawers (buffer-name) t))
           (props (plist-get (plist-get (car controls) :on_tap) :args))
           (log (plist-get (plist-get (cadr controls) :on_tap) :args))
           (child (save-excursion (goto-char 1) (re-search-forward "^\*\* Child")
                                  (line-beginning-position))))
      (should (equal drawers snapshot))
      (should-not (overlays-in 1 (point-max)))
      (should (equal (mapcar (lambda (node) (plist-get node :variant)) controls)
                     '("tonal" nil)))
      (cl-letf (((symbol-function 'jetpacs-buffer-defer-refresh) #'ignore))
        (dolist (step (list (cons log '(t nil)) (cons log '(t t))
                           (cons props '(nil t)) (cons props '(t t))))
          (should (eq (jetpacs-org-render--toggle-drawer (car step) nil) 'accepted))
          (should (equal (mapcar (lambda (drawer) (and (plist-get drawer :hidden) t))
                                (jetpacs-org-render-heading-drawers 1))
                         (cdr step)))
          (should-not (plist-get (car (jetpacs-org-render-heading-drawers child)) :hidden)))
        ;; A missing exposure never grants permission to modify a sibling.
        (jetpacs-buffer-forget-exposed (buffer-name))
        (jetpacs-org-render-drawer-controls (list (cadr drawers)) (buffer-name) t)
        (should (eq (jetpacs-org-render--toggle-drawer log nil) 'accepted))
        (should (plist-get (car (jetpacs-org-render-heading-drawers 1)) :hidden)))
      (should (equal original (buffer-string))))))

;;;; Fixtures

(defconst jetpacs-org-render-test--png
  (base64-decode-string
   "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")
  "A 1x1 PNG, the deterministic image fixture.")

(defmacro jetpacs-org-render-test--with-file (var content &rest body)
  "Write CONTENT to a temp .org file in a fresh root; bind VAR; run BODY.
The file's directory becomes the sole `ebp-org-roots' entry and
gains an `img.png' (the constant 1x1 PNG).  The visiting buffer is
renamed deterministically so descriptor args and exposure keys are
byte-stable.  State is reset around BODY."
  (declare (indent 2))
  `(let* ((dir (file-name-as-directory
                (file-truename (make-temp-file "ja5-render" t))))
          (,var (expand-file-name "fixture.org" dir))
          (ebp-org-roots (list dir)))
     (with-temp-file ,var (insert ,content))
     (let ((coding-system-for-write 'binary))
       (write-region jetpacs-org-render-test--png nil
                     (expand-file-name "img.png" dir)))
     (unwind-protect
         (progn ,@body)
       (when-let* ((buf (find-buffer-visiting ,var)))
         (with-current-buffer buf (set-buffer-modified-p nil))
         (kill-buffer buf))
       (delete-directory dir t)
       (jetpacs-buffer-forget-exposed)
       (ebp-org-reset))))

(defun jetpacs-org-render-test--buffer (file)
  "The org buffer visiting FILE, fontified, deterministically named."
  (let ((buf (find-file-noselect file)))
    (with-current-buffer buf
      (unless (derived-mode-p 'org-mode) (org-mode))
      (rename-buffer "*ja5-golden*" t)
      (font-lock-ensure (point-min) (point-max)))
    buf))

(defmacro jetpacs-org-render-test--with-client (spec &rest body)
  "Attach a stub READY client per SPEC (:limits L :profiles P), run BODY."
  (declare (indent 1))
  `(let ((client (ebp-client-create
                  :receipt-file (make-temp-file "ja5-receipts"))))
     (setf (ebp-client-state client) 'ready)
     (when ,(plist-get spec :limits)
       (setf (ebp-client-limits client) ,(plist-get spec :limits)))
     (when ,(plist-get spec :profiles)
       (setf (ebp-client-profiles client) ,(plist-get spec :profiles)))
     (unwind-protect
         (progn (jetpacs-attach client) ,@body)
       (jetpacs-detach))))

(defconst jetpacs-org-render-test--rich-profile
  '(:app (:node_types ["text" "rich_text" "image" "divider" "table"
                       "button" "icon_button" "row" "column"]
          :features ["image.data" "image.https"]))
  "A profile advertising everything the skin can emit.")

(defconst jetpacs-org-render-test--golden-content
  (concat "* Head\n"
          ":PROPERTIES:\n:ID: golden-1\n:END:\n"
          "Prose with *bold* words.\n\n"
          "- [ ] task one\n"
          "- [X] task two\n\n"
          "| Name | N |\n|------+---|\n| a    | 1 |\n| b    | 22 |\n\n"
          "-----\n\n"
          "#+CAPTION: The picture\n"
          "[[file:img.png][A picture]]\n")
  "The golden fixture: drawer, emphasis, checkboxes, table, rule, image.")

(defconst jetpacs-org-render-test--golden
  (expand-file-name "goldens/org-render.golden"
                    (file-name-directory
                     (or load-file-name buffer-file-name)))
  "The byte-asserted rendering golden.")

(defun jetpacs-org-render-test--render-golden ()
  "The golden fixture rendered to canonical JSON (offline: richer forms)."
  (jetpacs-org-render-test--with-file f jetpacs-org-render-test--golden-content
    (jetpacs-node->canonical-json
     (vconcat (jetpacs-org-render (jetpacs-org-render-test--buffer f))))))

(defun jetpacs-org-render-test--write-golden ()
  "Regenerate the golden from the fixture (run after a reviewed change).
The canonical JSON is a UNIBYTE string (UTF-8 bytes — the fold arrows
are multibyte content), so it is written and read back as raw bytes."
  (let ((coding-system-for-write 'binary))
    (with-temp-file jetpacs-org-render-test--golden
      (set-buffer-multibyte nil)
      (insert (jetpacs-org-render-test--render-golden)))))

(defun jetpacs-org-render-test--nodes-of (nodes type)
  "The members of NODES whose :t is TYPE."
  (seq-filter (lambda (n) (equal (plist-get n :t) type)) nodes))

(defun jetpacs-org-render-test--heading-keys (nodes)
  "The source keys of the heading rows in NODES."
  (mapcar (lambda (node) (plist-get node :key))
          (seq-filter #'jetpacs-org-render--heading-node-p nodes)))

(defun jetpacs-org-render-test--exposed-position (buffer action)
  "One exposed position in BUFFER for ACTION, or nil."
  (let ((table (gethash (buffer-name buffer) jetpacs-buffer-exposed))
        found)
    (when table
      (maphash (lambda (pos actions)
                 (when (and (null found) (member action actions))
                   (setq found pos)))
               table))
    found))

;;;; The golden and the degrade guarantee

(ert-deftest jetpacs-org-render-golden ()
  "The fixture renders byte-identically to the reviewed golden."
  (should (file-readable-p jetpacs-org-render-test--golden))
  (should (equal (jetpacs-org-render-test--render-golden)
                 (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (insert-file-contents-literally
                    jetpacs-org-render-test--golden)
                   (buffer-string)))))

(ert-deftest jetpacs-org-render-golden-shape ()
  "Structural spot-checks so a golden regen can't silently bless a hole:
one native table, one divider, one data: image with its caption, and
the app profile passes."
  (jetpacs-org-render-test--with-file f jetpacs-org-render-test--golden-content
    (let ((nodes (jetpacs-org-render (jetpacs-org-render-test--buffer f))))
      (let ((keys (mapcar (lambda (node) (plist-get node :key)) nodes)))
        (should (cl-every #'jetpacs-identifier-p keys))
        (should (= (length keys)
                   (length (delete-dups (copy-sequence keys))))))
      (should (= 1 (length (jetpacs-org-render-test--nodes-of nodes "table"))))
      (should (= 1 (length (jetpacs-org-render-test--nodes-of nodes "divider"))))
      (let ((imgs (jetpacs-org-render-test--nodes-of nodes "image")))
        (should (= 1 (length imgs)))
        (should (string-prefix-p "data:image/png;base64,"
                                 (plist-get (car imgs) :url)))
        ;; RFC 4648: no whitespace anywhere in the wire form.
        (should-not (string-match-p "[ \t\n]" (plist-get (car imgs) :url))))
      (should (seq-find (lambda (n) (equal (plist-get n :text) "The picture"))
                        nodes))
      (should (jetpacs-check-profile (vconcat nodes) 'app)))))

(ert-deftest jetpacs-org-render-keys-survive-global-visibility-changes ()
  "Unchanged headings retain identity when Org inserts/removes body rows."
  (jetpacs-org-render-test--with-file f
      "* One\nBody one\n\n* Two\nBody two\n"
    (let ((buf (jetpacs-org-render-test--buffer f)) all overview)
      (with-current-buffer buf
        (org-fold-show-all)
        (setq all (jetpacs-org-render-test--heading-keys
                   (jetpacs-org-render buf)))
        (org-cycle-overview)
        (setq overview (jetpacs-org-render-test--heading-keys
                        (jetpacs-org-render buf))))
      (should (= 2 (length all)))
      (should (equal all overview)))))

(ert-deftest jetpacs-org-render-tier0-fallback-on-parse-error ()
  "A signaling upgrade pass degrades to the pure Tier-0 render —
the skin can subtract nothing."
  (jetpacs-org-render-test--with-file f jetpacs-org-render-test--golden-content
    (let ((buf (jetpacs-org-render-test--buffer f)))
      (cl-letf (((symbol-function 'org-element-parse-buffer)
                 (lambda (&rest _) (error "boom"))))
        (let ((nodes (jetpacs-org-render buf)))
          (should nodes)
          (should-not (jetpacs-org-render-test--nodes-of nodes "table"))
          (should (jetpacs-org-render-test--nodes-of nodes "rich_text")))))))

;;;; Budgets

(ert-deftest jetpacs-org-render-table-cells-spend-aggregate ()
  "A table the A2 cell allowance refuses is DROPPED with a truthful
caption — never emitted into GATE 5's whole-push refusal."
  (jetpacs-org-render-test--with-client
      (:limits '(:max_table_cells 4)
       :profiles jetpacs-org-render-test--rich-profile)
    (jetpacs-org-render-test--with-file f
        "| a | b | c |\n| d | e | f |\n"
      (let ((nodes (jetpacs-org-render (jetpacs-org-render-test--buffer f))))
        (should-not (jetpacs-org-render-test--nodes-of nodes "table"))
        (should (seq-find (lambda (n)
                            (equal (plist-get n :text)
                                   "… output truncated (surface budget)"))
                          nodes))))))

(ert-deftest jetpacs-org-render-span-budget-truncates-with-caption ()
  "The skin joins the shared span aggregate: many lines under a tiny
`max_rich_spans' truncate with the Tier-0 caption, never over-emit."
  (jetpacs-org-render-test--with-client
      (:limits '(:max_rich_spans 3)
       :profiles jetpacs-org-render-test--rich-profile)
    (jetpacs-org-render-test--with-file f
        "line one\nline two\nline three\nline four\nline five\n"
      (let* ((nodes (jetpacs-org-render (jetpacs-org-render-test--buffer f)))
             (spans (apply #'+ (mapcar (lambda (n)
                                         (length (append (plist-get n :spans)
                                                         nil)))
                                       (jetpacs-org-render-test--nodes-of
                                        nodes "rich_text")))))
        (should (<= spans 3))
        (should (seq-find (lambda (n)
                            (equal (plist-get n :text)
                                   "… output truncated (surface budget)"))
                          nodes))))))

(ert-deftest jetpacs-org-render-table-spends-span-aggregate ()
  "AUDIT-ja5 P2: the Companion counts table-CELL spans against
`max_rich_spans' too; a table the span allowance cannot cover is
dropped with the caption, and an emitted table spends the aggregate."
  (jetpacs-org-render-test--with-client
      (:limits '(:max_rich_spans 5 :max_table_cells 100)
       :profiles jetpacs-org-render-test--rich-profile)
    (jetpacs-org-render-test--with-file f
        "| a | b | c |\n| d | e | f |\n"
      ;; 6 cells > 5 spans: dropped, captioned.
      (let ((nodes (jetpacs-org-render (jetpacs-org-render-test--buffer f))))
        (should-not (jetpacs-org-render-test--nodes-of nodes "table"))
        (should (seq-find (lambda (n)
                            (equal (plist-get n :text)
                                   "… output truncated (surface budget)"))
                          nodes)))))
  (jetpacs-org-render-test--with-client
      (:limits '(:max_rich_spans 200 :max_table_cells 100)
       :profiles jetpacs-org-render-test--rich-profile)
    (jetpacs-org-render-test--with-file f
        "| a | b | c |\n| d | e | f |\n"
      ;; Emitted: the 6 cell spans came out of the shared allowance.
      (jetpacs-buffer-with-budget
        (let ((before (car jetpacs-buffer-budget)))
          (should (jetpacs-org-render-test--nodes-of
                   (jetpacs-org-render (jetpacs-org-render-test--buffer f))
                   "table"))
          (should (<= (- before (car jetpacs-buffer-budget)) before))
          (should (>= (- before (car jetpacs-buffer-budget)) 6)))))))

(ert-deftest jetpacs-org-render-exposure-only-for-shipped-nodes ()
  "A checkbox whose line never survived the span budget is NOT exposed:
records mirror the wire, not the builder's attempt (SPEC 23.1)."
  (jetpacs-org-render-test--with-client
      (:limits '(:max_rich_spans 1)
       :profiles jetpacs-org-render-test--rich-profile)
    (jetpacs-org-render-test--with-file f
        "padding line\nmore padding\n- [ ] deep task\n"
      (let* ((buf (jetpacs-org-render-test--buffer f))
             (name (buffer-name buf))
             (pos (with-current-buffer buf
                    (goto-char (point-min))
                    (search-forward "[ ]")
                    (match-beginning 0))))
        (jetpacs-org-render buf)
        (should-not (jetpacs-buffer-exposed-p
                     name pos "jetpacs.org.checkbox"))))))

;;;; Tables

(ert-deftest jetpacs-org-render-public-table-budgets-and-formatting ()
  "The reusable table builder hides only cookie rows and shares budgets."
  (with-temp-buffer
    (insert "| <l18> | <r12> |\n| Name | Count |\n|------+-------|\n| A | 12 |\n| | |\n")
    (org-mode)
    (goto-char (point-min))
    (let* ((source (buffer-string))
           (element (org-element-at-point))
           (jetpacs-buffer-budget (cons 6 100000))
           (jetpacs-buffer-extra-budget (list (cons :max_table_cells 6)))
           (node (jetpacs-org-render-table element t)))
      (should (equal (plist-get node :aligns) ["start" "end"]))
      (should (equal (mapcar (lambda (row) (plist-get row :kind))
                            (append (plist-get node :rows) nil))
                     '("header" "rule" "data" "data")))
      (should (= (car jetpacs-buffer-budget) 0))
      (should (= (cdr (assq :max_table_cells jetpacs-buffer-extra-budget)) 0))
      (let ((before (copy-tree (list jetpacs-buffer-budget jetpacs-buffer-extra-budget))))
        (should-not (jetpacs-org-render-table element t))
        (should (equal before (list jetpacs-buffer-budget jetpacs-buffer-extra-budget))))
      (let ((jetpacs-buffer-budget nil) (jetpacs-buffer-extra-budget nil))
        ;; Opt-in formatting leaves the stock conversion untouched.
        (should (= (length (plist-get (jetpacs-org-render-table element) :rows)) 5))
        (cl-letf (((symbol-function 'jetpacs-node-advertised-p) (lambda (&rest _) nil)))
          (should-not (jetpacs-org-render-table element t))))
      (should (equal source (buffer-string))))))

(ert-deftest jetpacs-org-render-table-aligns-cookie ()
  "Explicit <l>/<c>/<r> cookies win over the numeric heuristic."
  (should (equal (jetpacs-org-render--table-aligns
                  '(("h1" "h2" "h3") hline ("<l>" "<c>" "<r>")))
                 '("start" "center" "end"))))

(ert-deftest jetpacs-org-render-table-aligns-numeric-heuristic ()
  "Org's own rule: a mostly-numeric column right-aligns; all-start
collapses to nil so the node stays minimal."
  (should (equal (jetpacs-org-render--table-aligns
                  '(("name" "n") hline ("a" "1") ("b" "22") ("c" "x")))
                 '("start" "end")))
  (should-not (jetpacs-org-render--table-aligns
               '(("a" "b") hline ("c" "d")))))

(ert-deftest jetpacs-org-render-tablel-table-degrades-not-signals ()
  "A table.el table (even the 0-column `+-+') stays Tier-0 text."
  (jetpacs-org-render-test--with-file f
      "+---+---+\n| a | b |\n+---+---+\n\n+-+\n"
    (let ((nodes (jetpacs-org-render (jetpacs-org-render-test--buffer f))))
      (should-not (jetpacs-org-render-test--nodes-of nodes "table"))
      (should (jetpacs-org-render-test--nodes-of nodes "rich_text")))))

;;;; Images

(ert-deftest jetpacs-org-render-source-play-saves-and-rejects-stale ()
  "Play executes Babel once, saves results, and rejects changed source."
  (jetpacs-org-render-test--with-file f
      "#+begin_src emacs-lisp\n(+ 2 3)\n#+end_src\n"
    (let ((buffer (jetpacs-org-render-test--buffer f))
          (jetpacs-buffer-exposed (make-hash-table :test #'equal)))
      (with-current-buffer buffer
        (goto-char 1)
        (let* ((node (jetpacs-org-render-source-block (org-element-at-point)))
               (header (aref (plist-get node :children) 0))
               (button (aref (plist-get header :children) 1))
               (args (plist-get (plist-get button :on_tap) :args)))
          (cl-letf (((symbol-function 'jetpacs-buffer-defer-refresh) #'ignore)
                    ((symbol-function 'jetpacs-shell-notify) #'ignore))
            (should (eq (jetpacs-org-render--execute-src-block args nil) 'accepted))
            (should-not (buffer-modified-p))
            (should (string-search ": 5" (with-temp-buffer
                                           (insert-file-contents f) (buffer-string))))
            (cl-letf (((symbol-function 'org-babel-execute-src-block)
                       (lambda (&rest _) (ert-fail "Stale block executed"))))
              (should (eq (jetpacs-org-render--execute-src-block args nil) 'stale)))))))))

(ert-deftest jetpacs-org-render-public-image-caption-and-budget ()
  "Reusable images retain captions and spend only available shared bytes."
  (with-temp-buffer
    (insert "#+CAPTION: A picture\n#+ATTR_ORG: :width 640\n[[https://picsum.photos/seed/glasspane-org/640/320.jpg]]\n")
    (org-mode)
    (goto-char (point-min))
    (let* ((source (buffer-string))
           (element (org-element-at-point))
           (jetpacs-buffer-budget (cons 100 10000))
           (node (jetpacs-org-render-image element))
           (children (plist-get node :children)))
      (should (equal (plist-get (aref children 0) :t) "image"))
      (should (equal (plist-get (aref children 1) :text) "A picture"))
      (should (equal (plist-get (aref children 1) :style) "caption"))
      (should (< (cdr jetpacs-buffer-budget) 10000))
      (should (= (car jetpacs-buffer-budget) 100))
      (let ((jetpacs-buffer-budget (cons 100 1)))
        (should-not (jetpacs-org-render-image element))
        (should (equal jetpacs-buffer-budget '(100 . 1))))
      (cl-letf (((symbol-function 'jetpacs-feature-advertised-p) (lambda (&rest _) nil)))
        (should-not (jetpacs-org-render-image element)))
      (should (equal source (buffer-string))))))

(ert-deftest jetpacs-org-render-image-https-passthrough ()
  "An https image link passes through for the device to fetch; http
never upgrades."
  (jetpacs-org-render-test--with-file f
      "[[https://example.org/pic.png]]\n\n[[http://example.org/pic.png]]\n"
    (let* ((nodes (jetpacs-org-render (jetpacs-org-render-test--buffer f)))
           (imgs (jetpacs-org-render-test--nodes-of nodes "image")))
      (should (= 1 (length imgs)))
      (should (equal (plist-get (car imgs) :url)
                     "https://example.org/pic.png")))))

(ert-deftest jetpacs-org-render-attachment-image-uses-org-resolver ()
  "An attachment image resolves in the containing entry through Org.
The expanded file still passes through the same root allowlist and
bounded data-URI path as an ordinary local image."
  (jetpacs-org-render-test--with-file f
      "* Entry\n[[attachment:img.png][Attached picture]]\n"
    (let ((expanded nil)
          (expected (expand-file-name "img.png" (file-name-directory f))))
      (cl-letf (((symbol-function 'org-attach-expand)
                 (lambda (path)
                   (setq expanded path)
                   expected)))
        (let* ((nodes (jetpacs-org-render
                       (jetpacs-org-render-test--buffer f)))
               (imgs (jetpacs-org-render-test--nodes-of nodes "image")))
          (should (equal expanded "img.png"))
          (should (= 1 (length imgs)))
          (should (equal (plist-get (car imgs) :content_description)
                         "Attached picture"))
          (should (string-prefix-p "data:image/png;base64,"
                                   (plist-get (car imgs) :url))))))))

(ert-deftest jetpacs-org-render-image-outside-roots-degrades ()
  "A link to an image OUTSIDE the org roots is never read: the
paragraph stays text.  The allowlist governs what the render may
touch, not what the file may mention."
  (jetpacs-org-render-test--with-file f "[[file:img.png]]\n"
    ;; Rebind roots elsewhere AFTER fixture creation: the file itself
    ;; now sits outside the allowlist, so its image must not resolve.
    (let* ((other (file-name-as-directory
                   (file-truename (make-temp-file "ja5-other" t))))
           (ebp-org-roots (list other)))
      (unwind-protect
          (let ((nodes (jetpacs-org-render
                        (jetpacs-org-render-test--buffer f))))
            (should-not (jetpacs-org-render-test--nodes-of nodes "image")))
        (delete-directory other t)))))

(ert-deftest jetpacs-org-render-image-oversize-degrades ()
  "An image over `max_image_bytes' degrades to text (bounded pre-read)."
  (jetpacs-org-render-test--with-client
      (:limits '(:max_image_bytes 8)
       :profiles jetpacs-org-render-test--rich-profile)
    (jetpacs-org-render-test--with-file f "[[file:img.png]]\n"
      (let ((nodes (jetpacs-org-render (jetpacs-org-render-test--buffer f))))
        (should-not (jetpacs-org-render-test--nodes-of nodes "image"))))))

(ert-deftest jetpacs-org-render-missing-image-file-degrades ()
  "A link to a file that is not there degrades; it does not SIGNAL.
The most ordinary thing an org document can contain — a link to a
renamed or not-yet-created image — raises `ebp-org-unresolved',
and the data: URI path caught `ebp-org-refused' alone, so the
condition escaped up through the whole upgrade scan.  The blast radius
is the DOCUMENT, not the link: `jetpacs-org-render' catches an
escaping scan and falls back to a pure Tier-0 render, so one dead link
silently cost every OTHER native node in the file.  Hence the table —
it is the witness that the scan ran to the end.

Driven with the rich profile ATTACHED on purpose: the advertisement
gates refuse ahead of the allowlist otherwise, and the assertions
would pass without the seam ever being reached."
  (jetpacs-org-render-test--with-client
      (:profiles jetpacs-org-render-test--rich-profile)
    (jetpacs-org-render-test--with-file f
        (concat "| Name | N |\n|------+---|\n| a    | 1 |\n\n"
                "#+CAPTION: The caption\n"
                "[[file:./does-not-exist.png][A picture]]\n")
      (let* ((nodes (jetpacs-org-render (jetpacs-org-render-test--buffer f)))
             (text (mapconcat
                    (lambda (n)
                      (mapconcat (lambda (s) (or (plist-get s :text) ""))
                                 (append (plist-get n :spans) nil) ""))
                    (jetpacs-org-render-test--nodes-of nodes "rich_text")
                    "\n")))
        ;; The dead link degrades to text…
        (should-not (jetpacs-org-render-test--nodes-of nodes "image"))
        (should (string-search "The caption" text))
        (should (string-search "A picture" text))
        ;; …and it costs the document NOTHING else: the native table
        ;; ahead of it survived the scan.
        (should (= 1 (length (jetpacs-org-render-test--nodes-of
                              nodes "table"))))))))

(ert-deftest jetpacs-org-render-image-non-regular-file-guarded ()
  "The `file-regular-p' guard is consulted before any read — a FIFO
under a root would hang `insert-file-contents' forever (JA-6 P1-4)."
  (jetpacs-org-render-test--with-file f "[[file:img.png]]\n"
    (let ((read-attempted nil))
      (cl-letf (((symbol-function 'file-regular-p) (lambda (_) nil))
                ((symbol-function 'jetpacs-hypertext-file-bytes)
                 (lambda (_) (setq read-attempted t) nil)))
        (let ((nodes (jetpacs-org-render (jetpacs-org-render-test--buffer f))))
          (should-not (jetpacs-org-render-test--nodes-of nodes "image"))
          (should-not read-attempted))))))

;;;; Span-action arms

(ert-deftest jetpacs-org-render-links-do-not-capture-following-prose ()
  "Link actions stop at the link boundary, including punctuation and spaces."
  (dolist (link '("[[https://example.com][first]]"
                  "https://example.com" "[[#target][first]]"))
    (jetpacs-org-render-test--with-file f
        (concat "Before " link ", after [[https://example.org][second]] tail.\n")
      (let* ((buf (jetpacs-org-render-test--buffer f))
             (node (car (jetpacs-org-render buf)))
             (spans (append (plist-get node :spans) nil)))
        (dolist (text '("Before " ", after " " tail."))
          (let ((span (seq-find (lambda (s) (equal (plist-get s :text) text)) spans)))
            (should span)
            (should-not (plist-get span :on_tap))
            (should-not (plist-get span :color))))
        (should (seq-some (lambda (span) (plist-get span :on_tap)) spans))))))

(ert-deftest jetpacs-org-render-heading-after-link-remains-a-fold-target ()
  "The heading suffix must not inherit the preceding hyperlink action."
  (jetpacs-org-render-test--with-file f "* [[https://example.com][Link]] suffix\nBody\n"
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (heading (car (jetpacs-org-render buf)))
           (row (aref (plist-get heading :children) 0))
           (headline (aref (plist-get row :children) 0))
           (suffix (seq-find (lambda (s) (equal (plist-get s :text) " suffix"))
                             (plist-get headline :spans))))
      (should suffix)
      (should (equal (plist-get (plist-get suffix :on_tap) :action)
                     "jetpacs.buffer.fold")))))

(ert-deftest jetpacs-org-render-heading-tap-folds-and-overflow-opens-actions ()
  "Headline text folds; long press narrows; more_vert owns heading actions."
  (jetpacs-org-render-test--with-file f
      "* [[https://example.com][Parent]]\nBody\n** Child\n"
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf))
           (nodes (jetpacs-org-render buf))
           (heading (car nodes))
           (row (car (append (plist-get heading :children) nil)))
           (children (append (plist-get row :children) nil))
           (headline (car children))
           (overflow (cadr children))
           (spans (append (plist-get headline :spans) nil))
           (text (mapconcat (lambda (span) (plist-get span :text)) spans "")))
      (should (equal (plist-get heading :t) "box"))
      (should (equal (plist-get row :t) "row"))
      (should (equal
               (plist-get (plist-get heading :on_long_tap) :action)
               "jetpacs.org.narrow"))
      (should (equal (plist-get headline :t) "rich_text"))
      (should (equal (plist-get overflow :t) "menu"))
      (should (equal (plist-get overflow :icon) "more_vert"))
      (should
       (seq-some
        (lambda (item)
          (equal (plist-get (plist-get item :on_tap) :action)
                 "jetpacs.org.heading"))
        (append (plist-get overflow :items) nil)))
      ;; The link keeps its more-specific action — a web link opens on the
      ;; device (EBP #208) — and ordinary headline runs become the larger
      ;; fold target.
      (should (seq-some
               (lambda (span)
                 (equal (plist-get span :on_tap)
                        '(:builtin "uri.open" :uri "https://example.com")))
               spans))
      (should (seq-some
               (lambda (span)
                 (equal (plist-get (plist-get span :on_tap) :action)
                        "jetpacs.buffer.fold"))
               spans))
      (should-not (string-match-p "[▸▾]" text))
      ;; Recursive final-node exposure authorizes exactly both visible
      ;; controls after the line has survived its budgets.
      (should (jetpacs-buffer-exposed-p
               name (with-current-buffer buf (point-min))
               "jetpacs.buffer.fold"))
      (should (jetpacs-buffer-exposed-p
               name (with-current-buffer buf (point-min))
               "jetpacs.org.heading")))))

(ert-deftest jetpacs-org-render-fold-taps-on-drawer-and-block ()
  "Drawer and block header lines mint `jetpacs.buffer.fold' taps —
the collapse affordance Tier-0's outline detection cannot see."
  (jetpacs-org-render-test--with-file f
      (concat "* H\n"
              ":LOGBOOK:\n- Note taken\n:END:\n"
              "#+begin_example\nbody\n#+end_example\n")
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf)))
      (jetpacs-org-render buf)
      (with-current-buffer buf
        (org-with-wide-buffer
         (goto-char (point-min))
         (search-forward ":LOGBOOK:")
         (should (jetpacs-buffer-exposed-p
                  name (match-beginning 0) "jetpacs.buffer.fold"))
         (search-forward "#+begin_example")
         (should (jetpacs-buffer-exposed-p
                  name (match-beginning 0) "jetpacs.buffer.fold")))))))

(ert-deftest jetpacs-org-render-checkbox-tap-exposed-brackets-only ()
  "The checkbox arm exposes the bracket run; cookies, footnote refs and
timestamps in the same bracket zoo mint nothing (their arms come later,
and the cookie is never a checkbox)."
  (jetpacs-org-render-test--with-file f
      "* Zoo [1/2]\n- [ ] real one\n- done [50%] [2026-01-01 Thu]\n"
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf)))
      (jetpacs-org-render buf)
      (with-current-buffer buf
        (org-with-wide-buffer
         (goto-char (point-min))
         (search-forward "[ ]")
         (should (jetpacs-buffer-exposed-p
                  name (match-beginning 0) "jetpacs.org.checkbox"))
         (goto-char (point-min))
         (search-forward "[1/2]")
         (should-not (jetpacs-buffer-exposed-p
                      name (match-beginning 0) "jetpacs.org.checkbox"))
         (search-forward "[50%]")
         (should-not (jetpacs-buffer-exposed-p
                      name (match-beginning 0) "jetpacs.org.checkbox")))))))

;;;; The trap fixture (org_parser's distilled corpus)

(defconst jetpacs-org-render-test--trap
  (concat
   "* AB:CD: not tags\n"
   "* real :tags: here :a:b:\n"
   "** \n"
   "* A $1\nbody\n* B\n1$ more\n"
   "a/b\nc/d not italic\n"
   "+foo\nbar+ one-newline strike\n"
   "+- Some text here+\n- Some text here\n"
   "~foo *bar* baz~ opaque\n"
   "/foo *bar /baz// nest\n"
   "30. [@30] foo\n"
   "   - bar :: baz\n"
   "     blah\n"
   "   - [ ] *bazinga*\n"
   "- foo\n  #+begin_src\n"
   "- drawer item\n  :foo:\n\n\n  :end:\n"
   "SCHEDULED: \n"
   "* stamps\nSCHEDULED: <2026-07-05 Sun 8:34 +1w/2w>\n"
   "[2026-07-04 Sat .+1w --12d]\n"
   "<2026-07-05 Sun 18:34-19:35>\n"
   "[2026-07-01 Wed]--[2026-07-03 Fri]\n"
   "<%%(diary-float t 4 2)>\n"
   ":LOGBOOK:\n"
   "CLOCK: [2026-07-23 Thu 09:30]--[2026-07-23 Thu 10:19] =>  0:49\n"
   ":END:\n"
   ":PROPERTIES:\n:foo:bar\n:good: value\n:あ: unicode\n:END:\n"
   ":outer:\n:inner:\n:end:\n:end:\n"
   "- [ ] zoo [X] [-] [1/2] [50%] [fn:1] [fn::inline] [cite:@k] "
   "[[l][d]] [2020-01-01] [@30] [] [1/2%] [50%50]\n"
   "-----BEGIN PGP MESSAGE-----\n"
   "not a rule above\n"
   "[[*\\[wtf\\] what?][boxes\u200b]]\n"
   "a_a..a sub a_{a1_{b2}} nest a_* star \\sup1 \\frac12 \\foobar{}\n"
   "[fn:1] a definition\n\nstill the definition\n")
  "org_parser's distilled edge cases — render must survive all of it.")

(ert-deftest jetpacs-org-render-trap-fixture-never-signals ()
  "The full skin over the trap fixture: no signal, taps only where
intended.  `-----BEGIN PGP' must NOT become a divider; the one real
checkbox in the bracket zoo is the only checkbox exposure on its line."
  (jetpacs-org-render-test--with-file f jetpacs-org-render-test--trap
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf))
           (nodes (jetpacs-org-render buf)))
      (should nodes)
      ;; No horizontal rule in the fixture: the PGP armor is text.
      (should-not (jetpacs-org-render-test--nodes-of nodes "divider"))
      (with-current-buffer buf
        (org-with-wide-buffer
         ;; The bracket zoo line is a list item, so exactly ONE checkbox
         ;; exists on it — the item's own leading box; the mid-line
         ;; brackets ([X] [-] cookies footnotes links dates) mint nothing.
         (goto-char (point-min))
         (search-forward "- [ ] zoo")
         (let* ((eol (line-end-position))
                (bol (line-beginning-position))
                (exposed 0))
           (cl-loop for p from bol below eol
                    do (when (jetpacs-buffer-exposed-p
                              name p "jetpacs.org.checkbox")
                         (cl-incf exposed)))
           (should (= exposed 1))))))))

(ert-deftest jetpacs-org-render-folded-upgrades-skipped ()
  "A table inside a FOLDED subtree never upgrades — Tier 0 drops the
hidden lines and the upgrade pass must not resurrect them — while a
caption-less standalone image link (whose element BEGINS at org's
hidden `[[' bracket) still upgrades: hidden-ness is judged over the
whole content extent, not the first char."
  (jetpacs-org-render-test--with-file f
      (concat "* Open\n[[file:img.png]]\n"
              "* Folded\n| hidden | table |\n| a | b |\n")
    (let ((buf (jetpacs-org-render-test--buffer f)))
      (with-current-buffer buf
        (org-with-wide-buffer
         (goto-char (point-min))
         (search-forward "* Folded")
         (org-fold-hide-subtree))
        (font-lock-ensure (point-min) (point-max)))
      (let ((nodes (jetpacs-org-render buf)))
        (should (= 1 (length (jetpacs-org-render-test--nodes-of
                              nodes "image"))))
        (should-not (jetpacs-org-render-test--nodes-of nodes "table"))))))

;;;; The two verbs

(defconst jetpacs-org-render-test--params '(:surface "app:ja5-test")
  "Minimal event params for driving handlers directly.")

(ert-deftest jetpacs-org-render-checkbox-effect-and-cookie-update ()
  "An exposed checkbox tap toggles the box, updates the parent cookie
through org itself, and the change is on disk before `accepted'."
  (jetpacs-org-render-test--with-file f
      "* Tasks [/]\n- [ ] one\n- [X] two\n"
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf))
           (pos (with-current-buffer buf
                  (goto-char (point-min))
                  (search-forward "[ ]")
                  (match-beginning 0))))
      (jetpacs-org-render buf)
      (should (eq 'accepted
                  (jetpacs-org-render--checkbox
                   (list :buffer name :pos pos)
                   jetpacs-org-render-test--params)))
      (with-current-buffer buf
        (org-with-wide-buffer
         (goto-char (point-min))
         (should (search-forward "- [X] one" nil t))
         (goto-char (point-min))
         (should (search-forward "[2/2]" nil t))))
      ;; Flush the idle save by hand (batch has no idle time) and
      ;; confirm the mutation reached disk.
      (ebp-org--save-now buf)
      (with-temp-buffer
        (insert-file-contents f)
        (goto-char (point-min))
        (should (search-forward "- [X] one" nil t))))))

(ert-deftest jetpacs-org-render-checkbox-tick-state-and-synchronous-save ()
  "A `:tick' binds the gesture to the rendered snapshot (a later edit answers
`stale'), `:state' \"indeterminate\" marks in progress idempotently, the
record names the item, a live region toggles only its own item, and a
refused write rolls back to `rejected'."
  (jetpacs-org-render-test--with-file f "* Tasks [0/2]\n- [ ] One\n- [ ] Two\n"
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf))
           (pos (with-current-buffer buf
                  (goto-char (point-min))
                  (search-forward "[ ] One")
                  (match-beginning 0))))
      (cl-flet ((disk () (with-temp-buffer (insert-file-contents f) (buffer-string)))
                (tap (&rest extra)
                  (jetpacs-org-render buf)
                  (jetpacs-org-render--checkbox
                   (append (list :buffer name :pos pos
                                 :tick (with-current-buffer buf
                                         (buffer-chars-modified-tick)))
                           extra)
                   jetpacs-org-render-test--params)))
        (with-current-buffer buf
          (let ((record (jetpacs-org-render-checkbox-record pos)))
            (should (= pos (plist-get record :pos)))
            (should (equal (plist-get record :state) "off"))
            (should (equal (plist-get record :label) "One"))
            (should (equal (plist-get record :bullet) "-"))
            (should (= 0 (plist-get record :indent))))
          (should-not (jetpacs-org-render-checkbox-record (point-min))))
        ;; Shape: a non-integer tick or an unknown state rejects.
        (should (eq 'rejected (jetpacs-org-render--checkbox
                               (list :buffer name :pos pos :tick "1")
                               jetpacs-org-render-test--params)))
        (should (eq 'rejected (jetpacs-org-render--checkbox
                               (list :buffer name :pos pos :state "on")
                               jetpacs-org-render-test--params)))
        ;; A live region must not toggle the second item too.
        (with-current-buffer buf
          (set-mark (point-max))
          (setq mark-active t))
        (should (eq 'accepted (tap)))
        (should (string-search "- [X] One" (disk)))
        (should (string-search "- [ ] Two" (disk)))
        (should (string-search "[1/2]" (disk)))
        (should-not (buffer-modified-p buf))
        (should (eq 'accepted (tap :state "indeterminate")))
        (should (string-search "- [-] One" (disk)))
        ;; Idempotent: already in progress stays in progress.
        (should (eq 'accepted (tap :state "indeterminate")))
        (should (string-search "- [-] One" (disk)))
        (should (eq 'accepted (tap)))
        (should (string-search "- [X] One" (disk)))
        ;; A refused write rolls the toggle back.
        (let ((before (with-current-buffer buf (buffer-string))))
          (require 'jetpacs-org-save)
          (cl-letf (((symbol-function 'jetpacs-org-save-policy)
                     (lambda (&rest _) (error "Write refused"))))
            (should (eq 'rejected (tap))))
          (should (equal before (with-current-buffer buf (buffer-string))))
          (should (equal before (disk))))
        ;; A stale tick: the snapshot moved on since render.
        (jetpacs-org-render buf)
        (let ((tick (with-current-buffer buf (buffer-chars-modified-tick))))
          (with-current-buffer buf
            (goto-char (point-max))
            (insert "Changed after render.\n"))
          (should (eq 'stale (jetpacs-org-render--checkbox
                              (list :buffer name :pos pos :tick tick)
                              jetpacs-org-render-test--params))))))))

(ert-deftest jetpacs-org-render-checkbox-stale-when-moved ()
  "An armed position that no longer holds a checkbox answers `stale' —
the re-verify runs before any mutation."
  (jetpacs-org-render-test--with-file f "- [ ] one\n"
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf))
           (pos (with-current-buffer buf
                  (goto-char (point-min))
                  (search-forward "[ ]")
                  (match-beginning 0))))
      (jetpacs-org-render buf)
      (with-current-buffer buf
        (goto-char (point-min))
        (insert "shift everything\n"))
      (should (eq 'stale
                  (jetpacs-org-render--checkbox
                   (list :buffer name :pos pos)
                   jetpacs-org-render-test--params))))))

(ert-deftest jetpacs-org-render-checkbox-rejected-when-unexposed ()
  "A position this render never offered is outside the trust boundary."
  (jetpacs-org-render-test--with-file f "- [ ] one\n"
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf))
           (pos (with-current-buffer buf
                  (goto-char (point-min))
                  (search-forward "[ ]")
                  (match-beginning 0))))
      (ignore buf)
      ;; No render ran since the last reset: nothing is exposed.
      (jetpacs-buffer-forget-exposed)
      (should (eq 'rejected
                  (jetpacs-org-render--checkbox
                   (list :buffer name :pos pos)
                   jetpacs-org-render-test--params)))
      ;; Shape gates: a float pos is rejected outright (integerp, the
      ;; sections lesson), as is a dead buffer name.
      (should (eq 'rejected
                  (jetpacs-org-render--checkbox
                   (list :buffer name :pos (float pos))
                   jetpacs-org-render-test--params)))
      (should (eq 'rejected
                  (jetpacs-org-render--checkbox
                   (list :buffer "*no such buffer*" :pos pos)
                   jetpacs-org-render-test--params))))))

(ert-deftest jetpacs-org-render-widen-affordance-and-gate ()
  "A narrowed buffer renders the widen button and exposes the verb;
the handler widens only what the render offered."
  (jetpacs-org-render-test--with-file f
      "* One\nbody one\n* Two\nbody two\n"
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf)))
      ;; Unexposed first: rejected.
      (jetpacs-buffer-forget-exposed)
      (should (eq 'rejected
                  (jetpacs-org-render--widen
                   (list :buffer name)
                   jetpacs-org-render-test--params)))
      (with-current-buffer buf
        (goto-char (point-min))
        (org-narrow-to-subtree))
      (let ((nodes (jetpacs-org-render buf)))
        (should (equal (plist-get (car nodes) :t) "button"))
        (should (jetpacs-buffer-exposed-buffer-p name "jetpacs.org.widen")))
      (should (eq 'accepted
                  (jetpacs-org-render--widen
                   (list :buffer name)
                   jetpacs-org-render-test--params)))
      (with-current-buffer buf
        (should-not (buffer-narrowed-p))))))

;;;; LaTeX on jetpacs-async (JA-5c)

(defconst jetpacs-org-render-test--latex-content
  "before\n\\begin{equation}\ne = mc^2\n\\end{equation}\nafter\n"
  "One LaTeX environment between two prose lines.")

(defmacro jetpacs-org-render-test--with-latex-stub (counter &rest body)
  "Stub `org-create-formula-image' to write the constant PNG; run BODY.
COUNTER (a symbol) is bound to a counter cell incremented per compile."
  (declare (indent 1))
  `(let ((,counter (list 0)))
     (cl-letf (((symbol-function 'org-create-formula-image)
                (lambda (_string tofile _options _buffer &optional _type)
                  (cl-incf (car ,counter))
                  (let ((coding-system-for-write 'binary))
                    (write-region jetpacs-org-render-test--png nil tofile))))
               ;; Pin the process config so the png gate passes without
               ;; a TeX toolchain installed.
               ((symbol-value 'org-preview-latex-default-process) 'dvipng))
       (unwind-protect
           (progn ,@body)
         (jetpacs-async-reset)
         (jetpacs-org-render-reset)))))

(ert-deftest jetpacs-org-render-latex-off-dispatch-extent-then-ready ()
  "The render never compiles inline: the first pass splices a pending
affordance and queues the compile; the drain (a timer in production)
compiles ONCE; the re-render ships the width-capped data: image."
  (jetpacs-org-render-test--with-latex-stub compiles
    (jetpacs-org-render-test--with-file f
        jetpacs-org-render-test--latex-content
      (let* ((buf (jetpacs-org-render-test--buffer f))
             (nodes (jetpacs-org-render buf)))
        ;; Pending: no compile ran on the render stack.
        (should (= 0 (car compiles)))
        (should (= 1 (length jetpacs-org-render--latex-queue)))
        (should-not (jetpacs-org-render-test--nodes-of nodes "image"))
        ;; One drain tick = one compile.
        (jetpacs-org-render--latex-drain)
        (should (= 1 (car compiles)))
        (let* ((nodes (jetpacs-org-render buf))
               (imgs (jetpacs-org-render-test--nodes-of nodes "image")))
          (should (= 1 (length imgs)))
          (should (string-prefix-p "data:image/png;base64,"
                                   (plist-get (car imgs) :url)))
          ;; 1x1 fixture PNG: width 1, under the 340 cap.
          (should (equal 1 (plist-get (car imgs) :width))))))))

(ert-deftest jetpacs-org-render-latex-memo-survives-async-eviction ()
  "The module memo, not the async table, is the durable cache: after a
full async reset (the global eviction sweep's worst case) the loader
answers from the memo without recompiling."
  (jetpacs-org-render-test--with-latex-stub compiles
    (jetpacs-org-render-test--with-file f
        jetpacs-org-render-test--latex-content
      (let ((buf (jetpacs-org-render-test--buffer f)))
        (jetpacs-org-render buf)
        (jetpacs-org-render--latex-drain)
        (jetpacs-org-render buf)          ; ready
        (should (= 1 (car compiles)))
        ;; The sweep: async cache gone, memo intact.
        (jetpacs-async-reset)
        ;; First post-sweep render re-reports pending by the async
        ;; contract, but the loader resolved synchronously from the
        ;; memo — no queue entry, no compile.
        (jetpacs-org-render buf)
        (should (= 0 (length jetpacs-org-render--latex-queue)))
        (should (= 1 (car compiles)))
        (let ((nodes (jetpacs-org-render buf)))
          (should (= 1 (length (jetpacs-org-render-test--nodes-of
                                nodes "image")))))))))

(ert-deftest jetpacs-org-render-latex-fail-memoised ()
  "A failed compile memoises `fail': the environment renders a truthful
caption and the toolchain is never re-run for that fragment."
  (jetpacs-org-render-test--with-latex-stub compiles
    (cl-letf (((symbol-function 'org-create-formula-image)
               (lambda (&rest _)
                 (cl-incf (car compiles))
                 (error "no toolchain"))))
      (jetpacs-org-render-test--with-file f
          jetpacs-org-render-test--latex-content
        (let ((buf (jetpacs-org-render-test--buffer f)))
          (jetpacs-org-render buf)
          (jetpacs-org-render--latex-drain)
          (should (= 1 (car compiles)))
          (let ((nodes (jetpacs-org-render buf)))
            (should (seq-find (lambda (n)
                                (equal (plist-get n :text) "[LaTeX failed]"))
                              nodes)))
          ;; Async swept, memo remembers the failure: no second attempt.
          (jetpacs-async-reset)
          (jetpacs-org-render buf)
          (should (= 0 (length jetpacs-org-render--latex-queue)))
          (should (= 1 (car compiles))))))))

(ert-deftest jetpacs-org-render-latex-png-only-gate ()
  "A non-PNG preview process leaves the environment as styled text —
SVG is an active format SPEC 17.2 rejects, and the user's configured
process is never silently overridden."
  (jetpacs-org-render-test--with-latex-stub compiles
    (let ((org-preview-latex-default-process 'dvisvgm))
      (jetpacs-org-render-test--with-file f
          jetpacs-org-render-test--latex-content
        (let* ((buf (jetpacs-org-render-test--buffer f))
               (nodes (jetpacs-org-render buf)))
          (should (= 0 (car compiles)))
          (should-not jetpacs-org-render--latex-queue)
          (should-not (jetpacs-org-render-test--nodes-of nodes "image"))
          (should (seq-find
                   (lambda (n)
                     (seq-find (lambda (s)
                                 (string-match-p "\\\\begin{equation}"
                                                 (or (plist-get s :text) "")))
                               (append (plist-get n :spans) nil)))
                   (jetpacs-org-render-test--nodes-of nodes "rich_text"))))))))

(ert-deftest jetpacs-org-render-latex-eviction-cleanup-dequeues ()
  "An evicted async entry dequeues its un-started compile via the
cleanup thunk — the drain never burns a tick on a view nobody shows."
  (jetpacs-org-render-test--with-latex-stub compiles
    (jetpacs-org-render-test--with-file f
        jetpacs-org-render-test--latex-content
      (let ((buf (jetpacs-org-render-test--buffer f)))
        (jetpacs-org-render buf)
        (should (= 1 (length jetpacs-org-render--latex-queue)))
        (jetpacs-async-reset)             ; sweep runs the cancel thunks
        (should (= 0 (length jetpacs-org-render--latex-queue)))
        (should (= 0 (car compiles)))))))

(ert-deftest jetpacs-org-render-link-follows-and-scrolls-to-target ()
  "Without a document host, an Org link uses the generic drill fallback."
  (jetpacs-org-render-test--with-file f
      "* Target\nDestination body.\n\n[[*Target][Jump]]\n"
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf))
           (surface "app:org-link-test")
           captured)
      (jetpacs-org-render buf)
      (let ((pos (jetpacs-org-render-test--exposed-position
                  buf "jetpacs.org.follow"))
            (jetpacs-navigate-drill-function
             (lambda (target builder label)
               (setq captured (list target builder label))
               t)))
        (should (integerp pos))
        (should (eq 'accepted
                    (jetpacs-org-render--follow
                     (list :buffer name :pos pos)
                     (list :surface surface))))
        (should (equal (nth 0 captured) surface))
        (should (equal (nth 2 captured) "Org link"))
        (with-current-buffer buf
          (should (looking-at-p "\\* Target")))
        (let ((nodes (funcall (nth 1 captured))))
          (should (seq-some (lambda (node)
                              (plist-get node :scroll_here))
                            nodes)))))))

(ert-deftest jetpacs-org-render-id-link-indexes-the-org-roots ()
  "An `id:' link into a file Org has never indexed still follows: the
roots are scanned first, as Revived searches every notebook."
  (jetpacs-org-render-test--with-file f "See [[id:abc-123][the target]] or [[id:gone][nowhere]].\n"
    (let* ((dir (file-name-directory f))
           (org-id-locations-file (expand-file-name ".ids" dir))
           (org-id-locations nil)
           (org-id-files nil)
           (org-id--locations-checksum nil)
           presented)
      (with-temp-file (expand-file-name "other.org" dir)
        (insert "* Elsewhere\n:PROPERTIES:\n:ID: abc-123\n:END:\nBody\n"))
      (let ((buf (jetpacs-org-render-test--buffer f)))
        (jetpacs-org-render buf)
        (let ((pos (jetpacs-org-render-test--exposed-position
                    buf "jetpacs.org.follow"))
              (jetpacs-navigate-drill-function (lambda (&rest _) t))
              (jetpacs-org-render-follow-destination-function
               (lambda (_source destination position _target)
                 (setq presented (list destination position))
                 t)))
          (should (eq 'accepted
                      (jetpacs-org-render--follow
                       (list :buffer (buffer-name buf) :pos pos)
                       (list :surface "app:org-id-test"))))
          (should presented)
          (with-current-buffer (nth 0 presented)
            (should (equal (file-name-nondirectory buffer-file-name) "other.org"))
            (save-excursion
              (goto-char (nth 1 presented))
              (should (looking-at-p "\\* Elsewhere"))))
          (kill-buffer (nth 0 presented))
          ;; An ID no file declares is refused and told, never followed.
          (let* ((missing (with-current-buffer buf
                            (goto-char (point-min))
                            (search-forward "id:gone")
                            (match-beginning 0)))
                 (pos (cl-find-if (lambda (p) (and (> p (- missing 3)) (< p (+ missing 10))))
                                  (hash-table-keys (gethash (buffer-name buf) jetpacs-buffer-exposed))))
                 notices)
            (setq presented nil)
            (should pos)
            (cl-letf (((symbol-function 'jetpacs-shell-notify)
                       (lambda (text &rest _) (push text notices))))
              (should (eq 'rejected
                          (jetpacs-org-render--follow
                           (list :buffer (buffer-name buf) :pos pos)
                           (list :surface "app:org-id-test")))))
            (should (equal notices '("No such link target")))
            (should-not presented)))))))

(ert-deftest jetpacs-org-render-link-offers-org-destination-to-host ()
  "A document host sees Org's exact destination and suppresses drilling."
  (jetpacs-org-render-test--with-file f
      "* Target\nDestination body.\n\n[[*Target][Jump]]\n"
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf))
           (surface "app:org-link-host-test")
           presented
           drilled)
      (jetpacs-org-render buf)
      (let ((pos (jetpacs-org-render-test--exposed-position
                  buf "jetpacs.org.follow"))
            (jetpacs-org-render-follow-destination-function
             (lambda (source destination destination-position target)
               (setq presented
                     (list source destination destination-position target))
               t))
            (jetpacs-navigate-drill-function
             (lambda (&rest args) (setq drilled args) t)))
        (should (integerp pos))
        (should (eq 'accepted
                    (jetpacs-org-render--follow
                     (list :buffer name :pos pos)
                     (list :surface surface))))
        (should-not drilled)
        (should (eq (nth 0 presented) buf))
        (should (eq (nth 1 presented) buf))
        (should (equal (nth 3 presented) surface))
        (with-current-buffer (nth 1 presented)
          (save-excursion
            (goto-char (nth 2 presented))
            (should (looking-at-p "\\* Target"))))))))

(ert-deftest jetpacs-org-render-link-follow-hook-precedes-global-and-checks-tick ()
  "Follow hooks see the link position and run before the global presenter;
a declining hook falls through, and an edited buffer answers `stale'."
  (jetpacs-org-render-test--with-file f
      "* Target\nDestination body.\n\n[[*Target][Jump]]\n"
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf))
           (surface "app:org-link-hook-test")
           (claim t)
           hooked globaled)
      (jetpacs-org-render buf)
      (let* ((pos (jetpacs-org-render-test--exposed-position
                   buf "jetpacs.org.follow"))
             (tick (with-current-buffer buf (buffer-chars-modified-tick)))
             (jetpacs-org-render-follow-functions
              (list (lambda (source destination position target link-pos)
                      (push (list source destination position target link-pos)
                            hooked)
                      claim)))
             (jetpacs-org-render-follow-destination-function
              (lambda (&rest args) (push args globaled) t))
             (jetpacs-navigate-drill-function (lambda (&rest _) t)))
        (should (eq 'accepted
                    (jetpacs-org-render--follow
                     (list :buffer name :pos pos :tick tick)
                     (list :surface surface))))
        (should (equal (nth 4 (car hooked)) pos))
        (should (equal (nth 3 (car hooked)) surface))
        (should-not globaled)
        (setq claim nil)
        (jetpacs-org-render--follow (list :buffer name :pos pos :tick tick)
                                    (list :surface surface))
        (should (= (length hooked) 2))
        (should (= (length globaled) 1))
        (with-current-buffer buf
          (goto-char (point-min))
          (insert " "))
        (should (eq 'stale
                    (jetpacs-org-render--follow
                     (list :buffer name :pos pos :tick tick)
                     (list :surface surface))))
        (should (eq 'rejected
                    (jetpacs-org-render--follow
                     (list :buffer name :pos pos :tick "soon")
                     (list :surface surface))))))))

(ert-deftest jetpacs-org-render-footnote-definition-returns-to-reference ()
  "A definition label jumps back and scrolls to its previous reference."
  (jetpacs-org-render-test--with-file f
      "Text before[fn:note] after.\n\n[fn:note] The definition.\n"
    (let* ((buf (jetpacs-org-render-test--buffer f))
           (name (buffer-name buf))
           (surface "app:org-footnote-test")
           captured)
      (jetpacs-org-render buf)
      (let ((pos (jetpacs-org-render-test--exposed-position
                  buf "jetpacs.org.footnote-return"))
            (jetpacs-navigate-drill-function
             (lambda (target builder label)
               (setq captured (list target builder label))
               t)))
        (should (integerp pos))
        (should (eq 'accepted
                    (jetpacs-org-render--footnote-return
                     (list :buffer name :pos pos)
                     (list :surface surface))))
        (should (equal (nth 0 captured) surface))
        (with-current-buffer buf
          (should (org-footnote-at-reference-p)))
        (let ((nodes (funcall (nth 1 captured))))
          (should (seq-some (lambda (node)
                              (plist-get node :scroll_here))
                            nodes)))))))

;;;; The toolbar port (JA-5f)

(require 'jetpacs-org-toolbar)

(ert-deftest jetpacs-org-toolbar-builds-and-shapes ()
  "The toolbar builds (every item passing the §17.7 builder), splits into
`top' and `bottom' rails, carries contextual outline/heading items, uses
one-tap `heading'/`todo' line ops with long-press level menus, and carries
no `:command' ops."
  (let ((items (jetpacs-org-toolbar)))
    (should (< 10 (length items)))
    (should (cl-some (lambda (it) (equal (plist-get it :bar) "top")) items))
    (should (cl-some (lambda (it) (equal (plist-get it :bar) "bottom")) items))
    (should (cl-some (lambda (it) (equal (plist-get it :context) "outline")) items))
    (should (cl-some (lambda (it) (equal (plist-get it :context) "heading")) items))
    (let ((h (cl-find "H" items :key (lambda (it) (plist-get it :label)) :test #'equal))
          (todo (cl-find "TODO" items :key (lambda (it) (plist-get it :label)) :test #'equal)))
      (should (equal (plist-get h :line) "heading"))
      (should (= 6 (length (plist-get (plist-get h :long_press) :menu))))
      (should (equal (plist-get todo :line) "todo"))
      (should (= 6 (length (plist-get (plist-get todo :long_press) :menu)))))
    (cl-labels
        ((walk (item)
           (should-not (plist-get item :command))
           (when-let* ((lp (plist-get item :long_press)))
             (should (or (plist-get lp :snippet)
                         (plist-get lp :menu)))
             (dolist (sub (append (plist-get lp :menu) nil))
               (should-not (plist-get sub :menu))
               (should-not (plist-get sub :long_press))
               (walk sub)))
           (dolist (sub (append (plist-get item :menu) nil))
             (should-not (plist-get sub :menu))
             (walk sub))))
      (mapc #'walk items))))

(ert-deftest jetpacs-org-toolbar-legal-on-plain-editor ()
  "No `:command' ops means the plain (non-:document) editor accepts it."
  (should (jetpacs-editor "tb-test" :value "x"
                          :toolbar (jetpacs-org-toolbar))))

;;;; Saving through the policy

(ert-deftest jetpacs-org-render-encrypt-saves-through-the-policy ()
  "Encrypting an entry saves now, through `jetpacs-org-save-policy'."
  (let* ((file (make-temp-file "jetpacs-render-crypt" nil ".org" "* A\n"))
         (buf (find-file-noselect file))
         (saved nil))
    (unwind-protect
        (cl-letf (((symbol-function 'jetpacs-org-save-policy)
                   (lambda (b)
                     (push b saved)
                     (with-current-buffer b (set-buffer-modified-p nil))))
                  ((symbol-function 'org-encrypt-entry)
                   (lambda () (insert "-----BEGIN PGP MESSAGE-----\n")))
                  ((symbol-function 'jetpacs-event-stale-p) #'ignore)
                  ((symbol-function 'jetpacs-buffer-defer-refresh) #'ignore)
                  ((symbol-function 'jetpacs-shell-notify) #'ignore))
          (should (eq (jetpacs-org-render--encrypt
                       (list :buffer (buffer-name buf)) '(:surface "app:x"))
                      'accepted))
          (should (equal saved (list buf))))
      (with-current-buffer buf (set-buffer-modified-p nil))
      (kill-buffer buf)
      (delete-file file))))

(provide 'jetpacs-org-render-test)
;;; jetpacs-org-render-test.el ends here
