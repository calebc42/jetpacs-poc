;;; jetpacs-section-patch-test.el --- Section update recovery -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:
;; Acknowledgements, fallback, and stable chrome section boundaries.
;;; Code:
(require 'ert)
(require 'jetpacs-shell)
(require 'jetpacs-chrome)
(require 'jetpacs-material3)

(defun jetpacs-section-patch-test--spec (text)
  "A sizable unchanged chrome sibling beside TEXT's identified section."
  (list :t "column" :children
        (vector (list :t "text" :text (make-string 2000 ?x))
                (list :t "text" :id "body" :text text))))

(defmacro jetpacs-section-patch-test--with (&rest body)
  "Run BODY with an attached client and captured asynchronous sends."
  (declare (indent 0))
  `(let* ((client (ebp-client-create))
          (jetpacs--client client)
          (jetpacs-shell--section-bases (make-hash-table :test #'equal))
          (jetpacs-shell--in-barrier nil)
          (jetpacs-shell--roots nil)
          sends deferred (revision 0))
     (setf (ebp-client-state client) 'ready
           (ebp-client-profiles client) '(:app (:features ["surface.patch"])))
     (cl-letf (((symbol-function 'ebp-client-surface-update)
                (lambda (_client surface spec &rest keys)
                  (push (list :kind 'snapshot :surface surface :spec spec
                              :callback (plist-get keys :callback)) sends)
                  (cl-incf revision)))
               ((symbol-function 'ebp-client-surface-patch)
                (lambda (_client surface base ops &rest keys)
                  (push (list :kind 'patch :surface surface :base base :ops ops
                              :callback (plist-get keys :callback)) sends)
                  (cl-incf revision)))
               ((symbol-function 'jetpacs-flow-continue)
                (lambda (fn) (push fn deferred))))
       ,@body)))

(ert-deftest jetpacs-section-patch-diff-uses-deepest-safe-anchor ()
  (let* ((old (jetpacs-section-patch-test--spec "old"))
         (new (jetpacs-section-patch-test--spec "new"))
         (ops (jetpacs-shell--section-diff old new)))
    (should (equal (mapcar (lambda (op) (plist-get op :id)) ops) '("body"))))
  (should (eq :whole (jetpacs-shell--section-diff
                     '(:t "text" :text "a") '(:t "text" :text "b"))))
  ;; A fake Node in action data is never a patch target.
  (should (eq :whole (jetpacs-shell--section-diff
                     '(:t "button" :text "x" :on_tap (:action "demo.test" :args (:t "text" :id "fake" :text "a")))
                     '(:t "button" :text "x" :on_tap (:action "demo.test" :args (:t "text" :id "fake" :text "b")))))))

(ert-deftest jetpacs-section-patch-only-patch-acknowledged-same-metadata ()
  (jetpacs-section-patch-test--with
    (jetpacs-shell--send-snapshot client "app:test" (jetpacs-section-patch-test--spec "one"))
    (let ((first (plist-get (car sends) :callback)))
      ;; A second send before acknowledgement must be a whole snapshot.
      (jetpacs-shell--send-snapshot client "app:test" (jetpacs-section-patch-test--spec "two"))
      (should (eq 'snapshot (plist-get (car sends) :kind)))
      (funcall first "applied" nil)
      (should-not (plist-get (gethash "app:test" jetpacs-shell--section-bases) :revision))
      (funcall (plist-get (car sends) :callback) "applied" nil))
    (jetpacs-shell--send-snapshot client "app:test" (jetpacs-section-patch-test--spec "three"))
    (should (eq 'patch (plist-get (car sends) :kind)))
    (should (= 2 (plist-get (car sends) :base)))
    (funcall (plist-get (car sends) :callback) "applied" nil)
    ;; A metadata change is outside the section contract.
    (jetpacs-shell--send-snapshot client "app:test" (jetpacs-section-patch-test--spec "four") :data '(:x 1))
    (should (eq 'snapshot (plist-get (car sends) :kind)))))

(ert-deftest jetpacs-section-patch-refusal-recovers-once-and-late-failure-cannot-overwrite ()
  (jetpacs-section-patch-test--with
    (jetpacs-shell--send-snapshot client "app:test" (jetpacs-section-patch-test--spec "one"))
    (funcall (plist-get (car sends) :callback) "applied" nil)
    (jetpacs-shell--send-snapshot client "app:test" (jetpacs-section-patch-test--spec "two"))
    (funcall (plist-get (car sends) :callback) nil '(:code 1201))
    (should (= 1 (length deferred)))
    (let (recovery)
      (cl-letf (((symbol-function 'jetpacs-shell-push-caught)
                 (lambda (&rest _args) (setq recovery jetpacs-shell--force-snapshot))))
        (funcall (pop deferred))
        (should recovery)))
    ;; A new send supersedes the older failed patch's recovery timer.
    (jetpacs-shell--send-snapshot client "app:test" (jetpacs-section-patch-test--spec "three"))
    (funcall (plist-get (car sends) :callback) "applied" nil)
    (jetpacs-shell--send-snapshot client "app:test" (jetpacs-section-patch-test--spec "four"))
    (let ((late (plist-get (car sends) :callback)))
      (jetpacs-shell--send-snapshot client "app:test" (jetpacs-section-patch-test--spec "five"))
      (funcall (plist-get (car sends) :callback) "applied" nil)
      (funcall late nil '(:code 1201))
      (cl-letf (((symbol-function 'jetpacs-shell-push-caught)
                 (lambda (&rest _args) (ert-fail "obsolete recovery"))))
        (mapc #'funcall deferred)))))

(ert-deftest jetpacs-section-patch-legacy-navigation-and-barrier-use-snapshots ()
  (jetpacs-section-patch-test--with
    (dolist (mode '(legacy navigation barrier))
      (setf (ebp-client-profiles client) '(:app (:features ["surface.patch"])))
      (jetpacs-shell--send-snapshot client "app:test" (jetpacs-section-patch-test--spec "seed"))
      (funcall (plist-get (car sends) :callback) "applied" nil)
      (when (eq mode 'legacy) (setf (ebp-client-profiles client) '(:app (:features []))))
      (let ((jetpacs-shell--in-barrier (eq mode 'barrier)))
        (apply #'jetpacs-shell--send-snapshot client "app:test" (jetpacs-section-patch-test--spec "changed")
               (when (eq mode 'navigation) '(:current-view "next"))))
      (should (eq 'snapshot (plist-get (car sends) :kind))))))

(ert-deftest jetpacs-section-patch-chrome-ids-stable-and-authored-ids-preserved ()
  (jetpacs-section-patch-test--with
    (let* ((jetpacs-node-id-claims nil)
           (screen (jetpacs-chrome-screen "Test" (jetpacs-column (jetpacs-text "hi"))))
           (a (jetpacs-chrome--section-ids screen "view"))
           (b (jetpacs-chrome--section-ids screen "view")))
      (should (equal a b))
      (should (stringp (plist-get (plist-get a :body) :id)))
      (should (equal (plist-get (plist-get (jetpacs-chrome--section-ids
                                           (plist-put (copy-sequence screen) :body
                                                      '(:t "text" :text "x" :id "authored")) "view") :body) :id)
                     "authored")))))

(ert-deftest jetpacs-section-patch-requires-explicit-profile-and-detach-clears-base ()
  (let ((jetpacs--client nil))
    (should-not (jetpacs-feature-advertised-p "surface.patch" :app)))
  (jetpacs-section-patch-test--with
    (setf (ebp-client-profiles client) nil)
    (should-not (jetpacs-feature-advertised-p "surface.patch" :app))
    (puthash "app:test" '(:revision 1) jetpacs-shell--section-bases)
    (jetpacs-detach client)
    (should (= 0 (hash-table-count jetpacs-shell--section-bases)))))

(provide 'jetpacs-section-patch-test)
;;; jetpacs-section-patch-test.el ends here
