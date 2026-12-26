(in-package #:rpc-backend-htmx/tests)

;;; 0.6.1 (#21, #10): the cross-origin rule and the token gate are
;;; policy-protocol policies. The 0.6.0 COND forms are kept here as oracles.

(defun %old-cross-origin-verdict (&key method fetch-site origin host)
  (let ((separator (and origin (search "://" origin))))
    (cond ((member method '(:get :head :options)) :allow)
          (fetch-site
           (if (or (string= fetch-site "same-origin") (string= fetch-site "none"))
               :allow
               :refuse))
          ((null origin) :allow)
          ((and separator host
                (string-equal origin host :start1 (+ separator 3)))
           :allow)
          (t :refuse))))

(deftest cross-origin-policy-matches-the-old-cond
  (let ((cases 0) (mismatches '()))
    (dolist (method '(:get :head :options :post :put :delete :patch))
      (dolist (fetch-site '(nil "" "same-origin" "none" "same-site" "cross-site"
                            "Same-Origin" "NONE" "sideways"))
        (dolist (origin '(nil "" "null" "localhost" "http://localhost" "http://LOCALHOST"
                          "https://localhost" "http://localhost:8080" "https://evil.example"))
          (dolist (host '(nil "" "localhost" "localhost:8080" "LocalHost"))
            (incf cases)
            (let ((old (%old-cross-origin-verdict :method method :fetch-site fetch-site
                                                  :origin origin :host host))
                  (new (h::%cross-origin-verdict :method method :fetch-site fetch-site
                                                 :origin origin :host host)))
              (unless (eq old new)
                (push (list method fetch-site origin host old new) mismatches)))))))
    (ok (= 2835 cases))
    (ok (null mismatches) (format nil "mismatches: ~s" (reverse mismatches)))))

(deftest cross-origin-refusal-explains-itself
  (multiple-value-bind (verdict decision)
      (h::%cross-origin-verdict :method :post :origin "https://evil.example" :host "localhost")
    (ok (eq :refuse verdict))
    (ok (equal "origin-not-host"
               (stack-policy:policy-rule-id (stack-policy:decision-rule decision))))
    (ok (search "Origin's host is not the Host header"
                (stack-policy:decision-feedback decision))))
  (multiple-value-bind (verdict decision)
      (h::%cross-origin-verdict :method :post :fetch-site "cross-site")
    (ok (eq :refuse verdict))
    (ok (equal "fetch-site-not-same-origin"
               (stack-policy:policy-rule-id (stack-policy:decision-rule decision))))
    (ok (plusp (length (stack-policy:policy-explain decision))))))

(deftest cross-origin-trusted-origin-verdict
  (dolist (fetch-site '(nil "same-site" "cross-site"))
    (flet ((verdict (origin)
             (values (h::%cross-origin-verdict :method :post :fetch-site fetch-site :origin origin
                                               :host "localhost"
                                               :trusted-origins '("https://app.example")))))
      (ok (eq :allow (verdict "https://app.example")))
      (ok (eq :refuse (verdict "https://app.example.evil.example")))
      (ok (eq :refuse (verdict "https://evil.example"))))))

;;; The token gate: the decision from the gate's facts, then the bootstrap use.

(defun %old-gate (count token-ok location cookie unused)
  "0.6.0's %TOKEN-GATE COND over its facts → :303 :pass or :403."
  (cond ((plusp count)
         (if (and (= count 1) token-ok location unused) :303 :403))
        (cookie :pass)
        (t :403)))

(defun %new-gate (count token-ok location cookie unused)
  "The same facts through the gate's policy (middleware-token-gate since
0.7.0, #20), then the bootstrap use, as the gate does."
  (let ((decision (stack-policy:evaluate-policy
                   'stack-middleware-token-gate:token-gate-policy
                   (list :action "request"
                         :context (cond ((zerop count) (when cookie (list '(valid-cookie))))
                                        ((and (= count 1) token-ok location)
                                         (list '(exchange) '(exchange-valid)))
                                        (t (list '(exchange)))))
                   :obligations '("use-bootstrap"))))
    (values (cond ((not (eq :permit (stack-policy:decision-effect decision))) :403)
                  ((null (stack-policy:decision-obligations decision)) :pass)
                  (unused :303)
                  (t :403))
            decision)))

(deftest token-gate-policy-matches-the-old-cond
  (let ((mismatches '()))
    (dolist (count '(0 1 2))
      (dolist (token-ok '(nil t))
        (dolist (location '(nil "/"))
          (dolist (cookie '(nil t))
            (dolist (unused '(nil t))
              (let ((old (%old-gate count token-ok location cookie unused))
                    (new (%new-gate count token-ok location cookie unused)))
                (unless (eq old new)
                  (push (list count token-ok location cookie unused old new)
                        mismatches))))))))
    (ok (null mismatches) (format nil "mismatches: ~s" mismatches))))

(deftest token-gate-explains-itself
  (multiple-value-bind (outcome decision) (%new-gate 1 nil "/" t t)
    (ok (eq :403 outcome) "a failed exchange, even with a valid cookie")
    (ok (equal "bad-exchange"
               (stack-policy:policy-rule-id (stack-policy:decision-rule decision)))))
  (multiple-value-bind (outcome decision) (%new-gate 0 nil nil nil t)
    (ok (eq :403 outcome))
    (ok (equal "no-session"
               (stack-policy:policy-rule-id (stack-policy:decision-rule decision))))
    (ok (stack-policy:decision-default-p decision)))
  (multiple-value-bind (outcome decision) (%new-gate 0 nil nil t t)
    (ok (eq :pass outcome))
    (ok (equal "session-cookie"
               (stack-policy:policy-rule-id (stack-policy:decision-rule decision))))))
