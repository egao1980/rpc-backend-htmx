(in-package #:rpc-backend-htmx/tests)

;;; 0.10.0 (#45): DNS rebinding. A page whose name was made to resolve to
;;; 127.0.0.1 is same-origin for the browser: Host, Origin and Sec-Fetch-Site all
;;; agree. A loopback peer must ask for a loopback name, or one of
;;; :ALLOWED-HOSTS. The rule and its table: middleware-cross-origin.

(defparameter +host-fragment+
  "<p role=\"alert\">htmx error 403: Host not allowed: list it in :allowed-hosts</p>")

(defparameter +rebound+ (origin-headers "same-origin" "http://attacker.example:8080"
                                        "attacker.example:8080"))

(defun greet-from (client headers)
  (let ((reply (h:htmx-request client (m "GREET") nil :headers headers)))
    (values (h:htmx-reply-status reply) (h:htmx-reply-body reply))))

(deftest a-rebound-name-runs-nothing
  (with-clock ()
    (loop for (label client extra)
            in (list (list "core" (client))
                     (list "canvas" (client :transport (canvas-transport)))
                     (list "sessions" (client :transport (transport :sessions t)))
                     (list "every origin trusted" (client :transport (transport :trusted-origins t)))
                     (list "token gate" (client :transport (gated-transport)) t))
          for headers = (if extra (logged-in-headers client +rebound+) +rebound+)
          do (multiple-value-bind (status ran body) (cross-origin-post client headers)
               (ok (= 403 status) label)
               (ok (not ran) (s+ label ": the handler did not run"))
               (ok (equal +host-fragment+ body) label))
             (multiple-value-bind (status body) (greet-from client headers)
               (ok (= 403 status) (s+ label ": GET"))
               (ok (equal +host-fragment+ body) (s+ label ": GET"))))))

(deftest a-rebound-name-begins-no-session
  (with-clock ()
    (let* ((mgr (test-manager))
           (c (session-client (session-transport :sessions mgr)))
           (r (h:htmx-request c (m "REMEMBER") '(:note "x") :http-method :post :headers +rebound+)))
      (ok (= 403 (h:htmx-reply-status r)))
      (ok (null (set-cookies r)))
      (ok (= 0 (store-count (manager-store mgr))) "no store call"))))

(deftest-parametrize allowed-hosts
    ((allowed-hosts host allowed)
     :ids '("localhost" "address" "forwarded-port" "no-host" "listed" "loopback-stays" "other" "any")
     :rows '((nil "localhost:8080" t)
             (nil "127.0.0.1:8080" t)
             (nil "localhost:9000" t)
             (nil nil t)
             (("app.example") "app.example" t)
             (("app.example") "localhost" t)
             (("app.example") "attacker.example" nil)
             (:any "attacker.example" t)))
  (let ((headers (origin-headers nil nil host)))
    (loop for (label client)
            in (list (list "core" (client :transport (transport :allowed-hosts allowed-hosts)))
                     (list "canvas" (client :transport (canvas-transport :allowed-hosts allowed-hosts)))
                     (list "sessions" (client :transport (transport :sessions t
                                                                    :allowed-hosts allowed-hosts)))
                     (list "htmx-app" (h:make-htmx-client
                                       (h:htmx-app (transport) (handlers) :allowed-hosts allowed-hosts)
                                       :prefix +prefix+)))
          do (ok (= (if allowed 200 403) (greet-from client headers)) label))))

(deftest sessions-take-the-app-s-trusted-origins
  ;; SESSION-HANDLER has the check of its own; the app's decides.
  (with-clock ()
    (let ((c (client :transport (transport :sessions t :trusted-origins '("http://localhost:3000")))))
      (ok (= 204 (cross-origin-post c (origin-headers "same-site" "http://localhost:3000" "localhost")))))))

(deftest allowed-hosts-option
  (ok (null (h:htmx-transport-allowed-hosts (transport))) "NIL by default")
  (ok (null (h:htmx-transport-allowed-hosts (canvas-transport))))
  (ok (equal '("app.example")
             (h:htmx-transport-allowed-hosts (transport :allowed-hosts '("app.example")))))
  (ok (= 403 (greet-from (h:make-htmx-client (h:htmx-app (transport :allowed-hosts :any) (handlers)
                                                         :allowed-hosts nil)
                                             :prefix +prefix+)
                         +rebound+))
      "NIL on the app replaces the transport's")
  (dolist (bad '("app.example" t ("bad host!") (42)))
    (ok (signals (transport :allowed-hosts bad) 'type-error) (format nil "transport ~s" bad))
    (ok (signals (canvas-transport :allowed-hosts bad) 'type-error) (format nil "canvas ~s" bad))
    (ok (signals (h:htmx-app (transport) (handlers) :allowed-hosts bad) 'type-error)
        (format nil "app ~s" bad))))

(deftest host-not-allowed-condition
  (let ((c (make-condition 'h:htmx-host-not-allowed)))
    (ok (typep c 'h:htmx-forbidden))
    (ok (= 403 (h:htmx-error-status c)))))
