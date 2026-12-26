(in-package #:rpc-backend-htmx/tests)

;;; 0.6.1 (#10): the token gate is a policy-protocol policy. The 0.6.0 COND form
;;; is kept here as the oracle. The cross-origin rule's: middleware-cross-origin.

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
