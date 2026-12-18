;;; jetpacs-document-test.el --- Large document regressions -*- lexical-binding: t; -*-
(require 'jetpacs-files-test)
(require 'jetpacs-document)

(defmacro jetpacs-document-test--with-file (content &rest body)
  "Evaluate BODY in a paged file containing CONTENT."
  (declare (indent 1))
  `(jetpacs-files-test--with-tree root
     (let* ((path (concat root "large.org"))
            (jetpacs-files--edit nil)
            (jetpacs-files-before-buffer-save-hook nil)
            (jetpacs-files-after-save-hook nil))
       (write-region ,content nil path nil 'silent)
       (unwind-protect
           (cl-letf (((symbol-function 'jetpacs-chrome-push-screen) (lambda (&rest _) t))
                     ((symbol-function 'jetpacs-shell-notify) (lambda (&rest _) nil))
                     ((symbol-function 'jetpacs-flow-continue) (lambda (&rest _) nil)))
             (should (jetpacs-document-open path "app:jetpacs.files"))
             ,@body)
         (when-let* ((buffer (get-file-buffer path)))
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer))))))

(defun jetpacs-document-test--args (&rest args)
  "Add current draft identity to ARGS."
  (append (list :binding (plist-get jetpacs-files--edit :binding)
                :tick (plist-get jetpacs-files--edit :tick)
                :token (plist-get (plist-get jetpacs-files--edit :draft) :token)) args))

(ert-deftest jetpacs-document-unicode-pages-cover-whole-document ()
  (jetpacs-document-test--with-file
      (concat (apply #'concat (make-list 18000 "* TODO 日本語 🛰\n"))
              (make-string 12000 ?界) "\nEND\n")
    (let* ((buffer (plist-get jetpacs-files--edit :buffer))
           (pages (plist-get jetpacs-files--edit :pages)) pieces)
      (should (> (length pages) 300))
      (with-current-buffer buffer
        (dotimes (i (1- (length pages)))
          (let ((text (buffer-substring-no-properties (aref pages i) (aref pages (1+ i)))))
            (should (<= (length text) 4096))
            (push text pieces)))
        (should (equal (apply #'concat (nreverse pieces)) (buffer-string))))
      (cl-letf (((symbol-function 'jetpacs-document--index)
                 (lambda (&rest _) (error "Unchanged pages must reuse index"))))
        (jetpacs-document--refresh)
        (should (eq pages (plist-get jetpacs-files--edit :pages)))))))

(ert-deftest jetpacs-document-edit-preserves-prefix-suffix-and-coding ()
  (jetpacs-document-test--with-file (apply #'concat (make-list 300 "* TODO café 🛰\n"))
    (setf (plist-get jetpacs-files--edit :page) 2)
    (should (eq 'accepted (jetpacs-document--edit (jetpacs-document-test--args) nil)))
    (let* ((draft (plist-get jetpacs-files--edit :draft))
           (expected (with-current-buffer (plist-get jetpacs-files--edit :buffer)
                       (concat (buffer-substring-no-properties 1 (plist-get draft :start))
                               "* DONE replaced 🛰\n"
                               (buffer-substring-no-properties (plist-get draft :end) (point-max))))))
      (should (eq 'accepted (jetpacs-document--save
                            (jetpacs-document-test--args :value "* DONE replaced 🛰\n") nil)))
      (should (equal expected (with-temp-buffer (insert-file-contents path) (buffer-string))))
      (should-not (buffer-modified-p (plist-get jetpacs-files--edit :buffer)))
      (should-not (plist-get jetpacs-files--edit :seed)))))

(ert-deftest jetpacs-document-stale-buffer-and-disk-cannot-overwrite ()
  (dolist (where '(buffer disk binding))
    (jetpacs-document-test--with-file "* TODO original\n"
      (jetpacs-document--edit (jetpacs-document-test--args) nil)
      (let ((args (jetpacs-document-test--args :value "incorrect")))
        (pcase where
          ('buffer (with-current-buffer (plist-get jetpacs-files--edit :buffer)
                     (goto-char (point-max)) (insert "external edit")))
          ('disk (write-region "external file changed\n" nil path nil 'silent))
          ('binding (setq args (plist-put args :binding "old-document"))))
        (should (eq 'stale (jetpacs-document--save args nil)))
        (should-not (string-search "incorrect" (with-temp-buffer (insert-file-contents path) (buffer-string))))))))

(ert-deftest jetpacs-document-prewrite-failure-rolls-back-buffer ()
  (jetpacs-document-test--with-file "* TODO original\n"
    (jetpacs-document--edit (jetpacs-document-test--args) nil)
    (let ((jetpacs-files-before-buffer-save-hook
           (list (lambda (_path buffer)
                   (with-current-buffer buffer (insert "hook edit"))
                   (error "Cannot encrypt")))))
      (should (eq 'rejected (jetpacs-document--save
                            (jetpacs-document-test--args :value "replacement") nil))))
    (should (equal "* TODO original\n" (with-current-buffer (plist-get jetpacs-files--edit :buffer) (buffer-string))))
    (should (equal "* TODO original\n" (with-temp-buffer (insert-file-contents path) (buffer-string))))))

(ert-deftest jetpacs-document-refuses-oversized-drafts ()
  (jetpacs-document-test--with-file "original"
    (jetpacs-document--edit (jetpacs-document-test--args) nil)
    (should (eq 'rejected (jetpacs-document--save
                          (jetpacs-document-test--args :value (make-string 8193 ?x)) nil)))
    (should (equal "original" (with-temp-buffer (insert-file-contents path) (buffer-string))))))

(ert-deftest jetpacs-document-postwrite-failure-remains-accepted ()
  (jetpacs-document-test--with-file "original"
    (jetpacs-document--edit (jetpacs-document-test--args) nil)
    (cl-letf (((symbol-function 'jetpacs-files--repush) (lambda (&rest _) (error "UI unavailable"))))
      (should (eq 'accepted (jetpacs-document--save
                            (jetpacs-document-test--args :value "saved") nil))))
    (should (equal "saved" (with-temp-buffer (insert-file-contents path) (buffer-string))))))

(ert-deftest jetpacs-document-source-screen-is-bounded-and-pure ()
  (jetpacs-document-test--with-file (make-string (* 1024 1024) ?x)
    (let* ((before (copy-tree jetpacs-files--edit))
           (screen (jetpacs-document-screen nil))
           (texts (jetpacs-files-test--collect screen :text)))
      (should (equal before jetpacs-files--edit))
      (should (cl-every (lambda (text) (<= (length text) 4096)) texts)))))

(ert-deftest jetpacs-document-edit-growth-repaginates ()
  (jetpacs-document-test--with-file (make-string 4096 ?x)
    (jetpacs-document--edit (jetpacs-document-test--args) nil)
    (should (eq 'accepted (jetpacs-document--save
                          (jetpacs-document-test--args :value (make-string 5000 ?界)) nil)))
    (should (= 3 (length (plist-get jetpacs-files--edit :pages))))))


(ert-deftest jetpacs-document-save-buffer-requires-current-binding ()
  (jetpacs-document-test--with-file "original"
    (let* ((buffer (plist-get jetpacs-files--edit :buffer))
           (stamp (plist-get jetpacs-files--edit :mtime))
           (handler (gethash "jetpacs.files.save-buffer" jetpacs-action-handlers))
           (jetpacs-files--edit (list :path path :buffer buffer :document "doc:test.org"
                                     :editor-id "editor" :binding "current" :mtime stamp)))
      (with-current-buffer buffer (goto-char (point-max)) (insert " saved from buffer"))
      (cl-letf (((symbol-function 'jetpacs-files--synced-buffer) (lambda (_) buffer)))
        (should (eq 'stale (funcall handler
                                   (list :path path :document "doc:test.org" :editor-id "editor"
                                         :binding "old" :mtime stamp) nil)))
        (should (equal "original" (with-temp-buffer (insert-file-contents path) (buffer-string))))
        ;; No :value is supplied at all: the authority is the active buffer.
        (should (eq 'accepted (funcall handler
                                      (list :path path :document "doc:test.org" :editor-id "editor"
                                            :binding "current" :mtime stamp) nil))))
      (should (equal "original saved from buffer"
                     (with-temp-buffer (insert-file-contents path) (buffer-string)))))))

(ert-deftest jetpacs-document-edit-refuses-a-stale-visible-page ()
  (jetpacs-document-test--with-file "original"
    (let ((args (jetpacs-document-test--args)))
      (with-current-buffer (plist-get jetpacs-files--edit :buffer) (insert "other edit"))
      (should (eq 'stale (jetpacs-document--edit args nil)))
      (should-not (plist-get jetpacs-files--edit :draft)))))

(ert-deftest jetpacs-document-reopen-restores-owner-actions ()
  (jetpacs-document-test--with-file "original"
    (jetpacs-document-unload-function)
    (should-not (gethash "jetpacs.document.page" jetpacs-action-handlers))
    (should (jetpacs-document-open path "app:jetpacs.files"))
    (should (gethash "jetpacs.document.page" jetpacs-action-handlers))
    (should (gethash "jetpacs.document.edit" jetpacs-action-handlers))
    (should (gethash "jetpacs.document.save" jetpacs-action-handlers))))


(ert-deftest jetpacs-document-large-reader-reuses-the-existing-adapter-and-chrome ()
  (jetpacs-document-test--with-file "* A heading\nBody\n"
    (let ((jetpacs-files-editor-actions-functions
           (list (lambda (_) (list (jetpacs-text "Existing reader action")))))
          (jetpacs-files-editor-fab-functions
           (list (lambda (_) (jetpacs-text "Existing FAB"))))
          rendered-context)
      (cl-letf (((symbol-function 'jetpacs-reader-active-p) (lambda (_) t))
                ((symbol-function 'jetpacs-reader--files-body)
                 (lambda (_)
                   (setq rendered-context jetpacs-files-editor-context)
                   (jetpacs-text "Existing rich Org reader"))))
        (let* ((screen (jetpacs-document-screen nil))
               (texts (jetpacs-files-test--collect screen :text)))
          (should (member "Existing rich Org reader" texts))
          (should (member "Existing reader action" texts))
          (should (member "Existing FAB" texts))
          (should-not (cl-some (lambda (text) (string-prefix-p "Source · Page" text)) texts))
          (should (plist-get rendered-context :paged))
          (should (equal path (plist-get rendered-context :path))))))))

(ert-deftest jetpacs-document-region-draft-preserves-an-exact-org-unit ()
  (jetpacs-document-test--with-file "* Lab\nBefore.\n\n#+begin_src emacs-lisp\n(+ 1 2)\n#+end_src\n\nAfter.\n"
    (let* ((buffer (plist-get jetpacs-files--edit :buffer))
           (bounds (with-current-buffer buffer
                     (goto-char (point-min)) (search-forward "#+begin_src")
                     (let ((start (line-beginning-position)))
                       (search-forward "#+end_src") (forward-line)
                       (cons start (point)))))
           (before (with-current-buffer buffer (buffer-string))))
      (should (eq 'accepted (jetpacs-document-edit-region (car bounds) (cdr bounds) nil "Edit source block")))
      (let ((replacement (string-replace "(+ 1 2)" "(+ 2 3)"
                                         (plist-get (plist-get jetpacs-files--edit :draft) :text))))
        (should (eq 'accepted (jetpacs-document--save (jetpacs-document-test--args :value replacement) nil)))
        (should (equal (string-replace "(+ 1 2)" "(+ 2 3)" before)
                       (with-temp-buffer (insert-file-contents path) (buffer-string))))))))

(provide 'jetpacs-document-test)
;;; jetpacs-document-test.el ends here
