;;; jetpacs-forms-test.el --- ERT suite for jetpacs-forms & jetpacs-org-forms -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org)
(require 'jetpacs-forms)
(require 'jetpacs-org-forms)
(require 'jetpacs-material3)

(ert-deftest jetpacs-forms-validates-all-builtin-field-types ()
  "Every built-in field type coerces valid inputs and rejects invalid ones."
  (should (equal (jetpacs-forms-validate-value
                  '(:id "title" :type "text" :label "Title" :required t)
                  "  Clean Title  ")
                 '(ok . "Clean Title")))
  (should (eq (car (jetpacs-forms-validate-value
                    '(:id "title" :type "text" :label "Title" :required t)
                    "   "))
              'error))
  (should (equal (jetpacs-forms-validate-value
                  '(:id "qty" :type "integer" :label "Qty" :min 1 :max 10)
                  "7")
                 '(ok . 7)))
  (should (eq (car (jetpacs-forms-validate-value
                    '(:id "qty" :type "integer" :label "Qty" :min 1 :max 10)
                    "15"))
              'error))
  (should (equal (jetpacs-forms-validate-value
                  '(:id "price" :type "currency" :label "Price")
                  "$19.95")
                 '(ok . "19.95")))
  (should (eq (car (jetpacs-forms-validate-value
                    '(:id "price" :type "currency" :label "Price")
                    "abc"))
              'error))
  (should (equal (jetpacs-forms-validate-value
                  '(:id "dur" :type "duration" :label "Duration")
                  "1h 30m")
                 '(ok . 90)))
  (should (equal (jetpacs-forms-validate-value
                  '(:id "mail" :type "email" :label "Email")
                  "user@example.org")
                 '(ok . "user@example.org")))
  (should (eq (car (jetpacs-forms-validate-value
                    '(:id "mail" :type "email" :label "Email")
                    "not-an-email"))
              'error))
  (should (equal (jetpacs-forms-validate-value
                  '(:id "link" :type "url" :label "URL")
                  "https://example.org/item")
                 '(ok . "https://example.org/item")))
  (should (equal (jetpacs-forms-validate-value
                  '(:id "bday" :type "month-day" :label "Birthday")
                  "02-29")
                 '(ok . "02-29")))
  (should (eq (car (jetpacs-forms-validate-value
                    '(:id "bday" :type "month-day" :label "Birthday")
                    "02-31"))
              'error))
  (should (equal (jetpacs-forms-validate-value
                  '(:id "times" :type "time-list" :label "Times")
                  '("18:00" "08:30" "18:00"))
                 '(ok . ("08:30" "18:00")))))

(ert-deftest jetpacs-forms-non-destructive-validation-preserves-drafts-and-reshows ()
  "Invalid submission re-shows under a fresh dialog_id with errors and user input intact."
  (let* ((form '(:schema-version 1
                 :id "test:item"
                 :owner "test-owner"
                 :title "New Item"
                 :style "sheet"
                 :fields
                 ((:id "name" :type "text" :label "Name" :required t)
                  (:id "kind" :type "segmented" :label "Kind" :default "wish"
                       :options ("wish" "gift"))
                  (:id "recipient" :type "text" :label "Recipient" :required t
                       :when (:field "kind" :eq "gift"))
                  (:id "price" :type "currency" :label "Price")
                  (:id "sku" :type "text" :label "SKU" :org-property "SKU"))))
         (shown nil)
         (committed nil))
    (unwind-protect
        (cl-letf (((symbol-function 'jetpacs-client) (lambda () 'fake))
                  ((symbol-function 'ebp-client-abandon) #'ignore)
                  ((symbol-function 'jetpacs-node-advertised-p)
                   (lambda (_type _target) t))
                  ((symbol-function 'ebp-client-dialog-show)
                   (lambda (_client id spec &rest keys)
                     (push (list :id id :spec spec :style (plist-get keys :style))
                           shown)
                     (format "req-%d" (length shown)))))
          (jetpacs-forms-open
           form
           :owner "test-owner"
           :initial '(:name "Mechanical Keyboard")
           :on-submit (lambda (vals _params) (setq committed vals)))
          (should (= (length shown) 1))
          (should (equal (plist-get (car shown) :style) "sheet"))
          ;; Recipient is hidden while kind == "wish".
          (let ((first-json (jetpacs-node->canonical-json (plist-get (car shown) :spec))))
            (should (string-search "Mechanical Keyboard" first-json))
            (should-not (string-search "Recipient" first-json)))

          ;; Flip kind -> "gift": re-shows with Recipient visible and Name preserved!
          (let* ((session (gethash "test-owner" jetpacs-forms--sessions))
                 (sid (plist-get session :session-id)))
            (jetpacs-forms--on-change
             (list :args (list :owner "test-owner" :session sid
                               :field "kind" :value "gift")
                   :fields (list (intern (concat ":" (jetpacs-wire-id "jpf" "name")))
                                 "Custom Keycaps"
                                 (intern (concat ":" (jetpacs-wire-id "jpf" "price")))
                                 "bad-price"))))
          (should (= (length shown) 2))
          (should-not (equal (plist-get (nth 0 shown) :id)
                             (plist-get (nth 1 shown) :id)))
          (let ((second-json (jetpacs-node->canonical-json (plist-get (car shown) :spec))))
            (should (string-search "Recipient *" second-json))
            (should (string-search "Custom Keycaps" second-json)))

          ;; Submit with missing required Recipient & invalid Price -> re-shows with
          ;; `:is_error':true while keeping "Custom Keycaps" and NOT calling on-submit!
          (let* ((session (gethash "test-owner" jetpacs-forms--sessions))
                 (sid (plist-get session :session-id)))
            (jetpacs-forms--on-submit
             (list :args (list :owner "test-owner" :session sid)
                   :fields (list (intern (concat ":" (jetpacs-wire-id "jpf" "name")))
                                 "Custom Keycaps"
                                 (intern (concat ":" (jetpacs-wire-id "jpf" "recipient")))
                                 ""
                                 (intern (concat ":" (jetpacs-wire-id "jpf" "price")))
                                 "bad-price"))))
          (should (= (length shown) 3))
          (should-not committed)
          (let ((err-json (jetpacs-node->canonical-json (plist-get (car shown) :spec))))
            (should (string-search "\"is_error\":true" err-json))
            (should (string-search "Recipient is required" err-json))
            (should (string-search "Custom Keycaps" err-json)))

          ;; Fix Recipient & Price and add SKU -> commits cleanly!
          (let* ((session (gethash "test-owner" jetpacs-forms--sessions))
                 (sid (plist-get session :session-id)))
            (jetpacs-forms--on-submit
             (list :args (list :owner "test-owner" :session sid)
                   :fields (list (intern (concat ":" (jetpacs-wire-id "jpf" "name")))
                                 "Custom Keycaps"
                                 (intern (concat ":" (jetpacs-wire-id "jpf" "recipient")))
                                 "Alex"
                                 (intern (concat ":" (jetpacs-wire-id "jpf" "price")))
                                 "$45.50"
                                 (intern (concat ":" (jetpacs-wire-id "jpf" "sku")))
                                 "KC-99"))))
          (should committed)
          (should (equal (plist-get committed :name) "Custom Keycaps"))
          (should (equal (plist-get committed :recipient) "Alex"))
          (should (equal (plist-get committed :price) "45.50"))
          (should (equal (plist-get committed :extra-org-properties)
                         '(("SKU" . "KC-99")))))
      (jetpacs-forms-unregister-owner "test-owner"))))

(ert-deftest jetpacs-forms-emits-material3-controls-and-degrades-cleanly ()
  "Material 3 form controls emit when advertised and fall back to core nodes otherwise."
  (let ((form '(:schema-version 1
                :id "test:m3"
                :title "Controls"
                :fields
                ((:id "qty" :type "stepper" :label "Qty" :default 3 :min 1 :max 10)
                 (:id "score" :type "rating" :label "Score" :default 4 :max 5)
                 (:id "tags" :type "chips" :label "Tags" :default ("a") :allow-add t)
                 (:id "col" :type "color" :label "Color" :default "teal"
                      :options ((:value "teal" :color "#00897B" :label "Teal")))))))
    (cl-letf (((symbol-function 'jetpacs-node-advertised-p)
               (lambda (_type _target) t)))
      (let ((json (jetpacs-node->canonical-json
                   (jetpacs-forms-render-preview form))))
        (should (string-search "\"material3.stepper\"" json))
        (should (string-search "\"material3.rating_bar\"" json))
        (should (string-search "\"material3.chip_input\"" json))
        (should (string-search "\"material3.color_swatches\"" json))))
    (cl-letf (((symbol-function 'jetpacs-node-advertised-p)
               (lambda (type _target)
                 (not (string-prefix-p "material3." type)))))
      (let ((json (jetpacs-node->canonical-json
                   (jetpacs-forms-render-preview form))))
        (should-not (string-search "\"material3." json))
        (should (string-search "\"text_input\"" json))
        (should (string-search "\"dropdown\"" json))))))

(ert-deftest jetpacs-org-forms-round-trips-extra-org-properties ()
  "User-added `:org-property' fields write and read Org `:PROPERTIES:' drawers."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Example Heading\n")
    (goto-char (point-min))
    (jetpacs-org-forms-apply-extra-properties
     '(:extra-org-properties (("STEAM_ID" . "413150") ("EMPTY_PROP" . ""))))
    (should (equal (org-entry-get (point) "STEAM_ID") "413150"))
    (should-not (org-entry-get (point) "EMPTY_PROP"))
    (let ((initial
           (jetpacs-org-forms-read-properties-at-point
            '(:schema-version 1 :id "x" :title "X"
              :fields ((:id "steam" :type "text" :org-property "STEAM_ID"))))))
      (should (equal initial '(("steam" . "413150")))))))

(provide 'jetpacs-forms-test)
;;; jetpacs-forms-test.el ends here
