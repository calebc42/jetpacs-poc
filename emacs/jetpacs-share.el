;;; jetpacs-share.el --- Sanitized inbound platform share intake -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "30.1"))

;;; Commentary:

;; Foundation receiver seam for sanitized Android Share Sheet (`ACTION_SEND')
;; payloads delivered by the Companion (`jetpacs.share.intake').
;;
;; Downstream apps attach handlers to `jetpacs-share-functions' (called with
;; `(MIME TEXT SUBJECT PARAMS)') to claim shared URLs, quotes, or vCards.
;; When no downstream handler claims a share, the built-in fallback copies the
;; sanitized text onto the Emacs kill ring and presents a confirmation toast.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'jetpacs-surfaces)
(require 'jetpacs-shell)

(defgroup jetpacs-share nil
  "Sanitized inbound platform share intake."
  :group 'jetpacs)

(defconst jetpacs-share-owner "jetpacs.share"
  "Reserved foundation owner for the inbound share intake verb.")

(defvar jetpacs-share-functions nil
  "Abnormal hook run when the Companion delivers a sanitized share payload.
Each function is called with `(MIME TEXT SUBJECT PARAMS)' until one returns
non-nil to claim the share.")

(defun jetpacs-share--on-intake (args params)
  "Handle inbound `jetpacs.share.intake' payload ARGS on PARAMS."
  (let* ((raw-mime (plist-get args :mime))
         (raw-text (plist-get args :text))
         (raw-subj (plist-get args :subject))
         (mime (and (stringp raw-mime)
                    (downcase (string-trim raw-mime))))
         (text (and (stringp raw-text)
                    (string-trim (jetpacs-scalar-text raw-text))))
         (subject (and (stringp raw-subj)
                       (let ((s (string-trim (jetpacs-scalar-text raw-subj))))
                         (unless (string-empty-p s) s)))))
    (if (or (null mime) (string-empty-p mime)
            (null text) (string-empty-p text))
        'rejected
      (unless (run-hook-with-args-until-success
               'jetpacs-share-functions mime text subject params)
        (kill-new text)
        (jetpacs-toast
         (if (equal mime "text/x-vcard")
             "Shared contact card copied to Emacs kill ring"
           "Shared text copied to Emacs kill ring")))
      'accepted)))

(with-jetpacs-owner jetpacs-share-owner
  (jetpacs-defaction
   "jetpacs.share.intake" #'jetpacs-share--on-intake
   :any-surface t
   :strict t
   :args '((:name mime :type "text" :required t)
           (:name text :type "text" :required t)
           (:name subject :type "text")
           (:name filename :type "text"))
   :doc "Deliver a sanitized Android Share Sheet payload to registered handlers"))

(defun jetpacs-share-unload-function ()
  "Unload hygiene: drop the foundation share intake action."
  (jetpacs-undefaction "jetpacs.share.intake")
  nil)

(provide 'jetpacs-share)
;;; jetpacs-share.el ends here
