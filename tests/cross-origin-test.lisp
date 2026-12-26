(in-package #:rpc-backend-htmx/tests)

;;; 0.5.0: with sessions in force, an unsafe request a browser sent from
;;; another origin is refused (403, HTMX-CROSS-ORIGIN) before any session is
;;; begun or any body read. The rule is Go's CrossOriginProtection:
;;; Sec-Fetch-Site first, then Origin against Host. Rules: src/session.lisp
;;; (Cross-origin requests).

(defparameter +cross-origin-fragment+
  "<p role=\"alert\">htmx error 403: Cross-origin request</p>")

(defun origin-headers (fetch-site origin host)
  (append (when fetch-site (list (cons "sec-fetch-site" fetch-site)))
          (when origin (list (cons "origin" origin)))
          (when host (list (cons "host" host)))))

(deftest-parametrize cross-origin-rule
    ((http-method fetch-site origin host allowed)
     :ids ("post-no-headers" "same-origin" "none" "same-site" "cross-site" "fetch-site-wins-over-origin"
           "same-origin-wins-over-a-foreign-origin" "unknown-fetch-site" "fetch-site-is-exact"
           "origin-matches-host" "origin-with-port" "origin-host-any-case" "foreign-origin"
           "other-port" "null-origin" "origin-without-host" "origin-without-scheme"
           "get-is-safe" "get-cross-site-is-safe")
     (:post nil nil nil t)
     (:post "same-origin" nil nil t)
     (:post "none" nil nil t)
     (:post "same-site" nil nil nil)
     (:post "cross-site" nil nil nil)
     (:post "cross-site" "http://localhost" "localhost" nil)
     (:post "same-origin" "https://evil.example" "localhost" t)
     (:post "sideways" nil nil nil)
     (:post "Same-Origin" nil nil nil)
     (:post nil "http://localhost" "localhost" t)
     (:post nil "http://localhost:8080" "localhost:8080" t)
     (:post nil "http://LOCALHOST" "localhost" t)
     (:post nil "https://evil.example" "localhost" nil)
     (:post nil "http://localhost:8080" "localhost" nil)
     (:post nil "null" "localhost" nil)
     (:post nil "http://localhost" nil nil)
     (:post nil "localhost" "localhost" nil)
     (:get nil "https://evil.example" "localhost" t)
     (:get "cross-site" nil nil t))
  (with-clock ()
    (let* ((mgr (test-manager))
           (c (session-client (session-transport :sessions mgr)))
           (r (h:htmx-request c (m "REMEMBER") '(:note "x") :http-method http-method
                                                            :headers (origin-headers fetch-site origin host))))
      (if allowed
          (progn
            (ok (= 200 (h:htmx-reply-status r)) "allowed")
            (ok (equal "<p>saved</p>" (h:htmx-reply-body r))))
          (progn
            (ok (= 403 (h:htmx-reply-status r)) "refused")
            (ok (equal +cross-origin-fragment+ (h:htmx-reply-body r)))
            (ok (equal "#canvas-error" (hdr r "HX-Retarget")))
            (ok (null (set-cookies r)) "no session")
            (ok (= 0 (store-count (manager-store mgr))) "no store call"))))))

(deftest cross-origin-condition
  (let ((c (make-condition 'h:htmx-cross-origin)))
    (ok (typep c 'h:htmx-forbidden))
    (ok (= 403 (h:htmx-error-status c)))
    (ok (equal "htmx error 403: Cross-origin request" (princ-to-string c)))))

(deftest cross-origin-refusal-comes-first
  (with-clock ()
    (let* ((mgr (test-manager))
           (store (manager-store mgr))
           (c (session-client (hc:make-canvas-htmx-transport :sessions mgr)))
           (foreign '(("origin" . "https://evil.example") ("host" . "localhost"))))
      (call c "REMEMBER" :note "x")
      (let ((calls (store-count store)))
        (dolist (case (list (list "too large a body, never read (not 413)"
                                  (h:htmx-request-env
                                   c (env :method :post :path (s+ "/canvas/" (m "REMEMBER"))
                                          :headers foreign
                                          :content-type "application/x-www-form-urlencoded"
                                          :body "note=y" :content-length 100000000)))
                            (list "PUT (not 405)"
                                  (h:htmx-request-env c (env :method :put :path (s+ "/canvas/" (m "REMEMBER"))
                                                             :headers foreign)))
                            (list "outside the prefix (not 404)"
                                  (h:htmx-request-env c (env :method :post :path "/elsewhere" :headers foreign)))
                            (list "a stream"
                                  (h:htmx-request c (m "STREAM-RECALL") nil :http-method :post
                                                                            :accept "text/event-stream"
                                                                            :headers foreign))))
          (destructuring-bind (label reply) case
            (ok (= 403 (h:htmx-reply-status reply)) label)
            (ok (equal +cross-origin-fragment+ (h:htmx-reply-body reply)) label)
            (ok (equal +brief-csp+ (csp-of reply)) (s+ label ": with the CSP"))
            (ok (null (set-cookies reply)) (s+ label ": no Set-Cookie"))))
        (ok (= calls (store-count store)) "no session begun for a refused request"))
      (ok (equal "<p>x</p>" (call-body c "RECALL")) "the session is untouched"))))

;;; 0.9.0 (#42): the check runs in every app, sessions or not, behind the token
;;; gate or not; :TRUSTED-ORIGINS names the origins it lets through.

(defun cross-origin-post (client headers)
  "BUMP posted through CLIENT with HEADERS → (values status ran-p body)."
  (let* ((before *bumps*)
         (reply (h:htmx-request client (m "BUMP") nil :http-method :post :headers headers)))
    (values (h:htmx-reply-status reply) (/= before *bumps*) (h:htmx-reply-body reply))))

(defun logged-in-headers (client headers)
  "HEADERS plus the gate's cookie CLIENT gets for the one-time URL."
  (append headers
          (cookie (set-cookie-value
                   (visit client (h:htmx-token-url (canvas-url-of "BUMP") +token+))))))

(deftest-parametrize cross-origin-without-sessions
    ((fetch-site origin allowed)
     :ids ("cross-site" "same-site" "foreign-origin" "null-origin" "other-port"
           "same-origin" "typed" "own-origin" "no-headers")
     ("cross-site" "https://evil.example" nil)
     ("same-site" "http://localhost:3000" nil)
     (nil "http://evil.example" nil)
     (nil "null" nil)
     (nil "http://localhost:3000" nil)
     ("same-origin" "http://localhost" t)
     ("none" nil t)
     (nil "http://localhost" t)
     (nil nil t))
  (let ((headers (origin-headers fetch-site origin "localhost"))
        (gated (gated-transport)))
    (loop for (label client extra) in (list (list "core" (client))
                                            (list "canvas" (client :transport (canvas-transport)))
                                            (list "token gate" (client :transport gated) t))
          do (multiple-value-bind (status ran body)
                 (cross-origin-post client (if extra (logged-in-headers client headers) headers))
               (if allowed
                   (progn (ok (= 204 status) label)
                     (ok ran (s+ label ": the handler ran")))
                   (progn (ok (= 403 status) label)
                     (ok (not ran) (s+ label ": the handler did not run"))
                     (ok (equal +cross-origin-fragment+ body) label)))))))

(deftest cross-origin-gate-refuses-first
  (multiple-value-bind (status ran body)
      (cross-origin-post (client :transport (gated-transport))
                         (origin-headers "cross-site" "https://evil.example" "localhost"))
    (ok (= 403 status))
    (ok (not ran))
    (ok (search "Forbidden" body) "no cookie: the gate's 403")))

(deftest cross-origin-get-without-sessions
  (ok (= 200 (h:htmx-reply-status
              (h:htmx-request (client) (m "GREET") nil
                              :headers (origin-headers "cross-site" nil "localhost"))))
      "a link from another site opens the page"))

;;; 0.11.0 (#43): a GET another origin's page makes that is not a navigation.
(deftest-parametrize cross-origin-get
    ((fetch-site fetch-mode allowed)
     :ids ("link" "img" "fetch" "sibling-port" "own-page" "typed-url" "no-mode" "no-metadata")
     ("cross-site" "navigate" t)
     ("cross-site" "no-cors" nil)
     ("cross-site" "cors" nil)
     ("same-site" "cors" nil)
     ("same-origin" "cors" t)
     ("none" "navigate" t)
     ("cross-site" nil t)
     (nil nil t))
  (let ((r (h:htmx-request (client) (m "GREET") nil
                           :headers (append (origin-headers fetch-site nil "localhost")
                                            (when fetch-mode
                                              (list (cons "sec-fetch-mode" fetch-mode)))))))
    (ok (= (if allowed 200 403) (h:htmx-reply-status r)))
    (unless allowed
      (ok (equal +cross-origin-fragment+ (h:htmx-reply-body r))))))

(deftest cross-origin-get-of-an-asset
  (flet ((status (path)
           (h:htmx-reply-status
            (h:htmx-request-env (canvas-client)
                                (env :path path :headers '(("sec-fetch-site" . "cross-site")
                                                           ("sec-fetch-mode" . "no-cors")))))))
    (ok (= 200 (status "/canvas-assets/htmx.min.js")) "a sandboxed frame may load it")
    (ok (= 403 (status "/canvas/X::Y")))))

(deftest public-paths
  (ok (null (h:htmx-public-paths (h:make-htmx-transport))))
  (ok (equal '("/a/") (h:htmx-public-paths (hc:make-canvas-htmx-transport :asset-prefix "/a/")))))

(deftest-parametrize trusted-origins
    ((trusted fetch-site origin allowed)
     :ids '("listed" "listed-any-case" "listed-no-fetch-metadata" "second" "other-origin"
            "other-port" "other-scheme" "no-origin" "null" "any" "any-null")
     :rows '((("https://app.example") "cross-site" "https://app.example" t)
             (("https://App.example") "cross-site" "https://app.example" t)
             (("https://app.example") nil "https://app.example" t)
             (("https://a.example" "http://localhost:3000") "same-site" "http://localhost:3000" t)
             (("https://app.example") "cross-site" "https://evil.example" nil)
             (("https://app.example") "cross-site" "https://app.example:8443" nil)
             (("https://app.example") "cross-site" "http://app.example" nil)
             (("https://app.example") "cross-site" nil nil)
             (("https://app.example") "cross-site" "null" nil)
             (t "cross-site" "https://evil.example" t)
             (t nil "null" t)))
  (let ((headers (origin-headers fetch-site origin "localhost")))
    (loop for (label client)
            in (list (list "core" (client :transport (transport :trusted-origins trusted)))
                     (list "canvas" (client :transport (canvas-transport :trusted-origins trusted)))
                     (list "htmx-app" (h:make-htmx-client
                                       (h:htmx-app (transport) (handlers) :trusted-origins trusted)
                                       :prefix +prefix+)))
          do (multiple-value-bind (status ran) (cross-origin-post client headers)
               (ok (= (if allowed 204 403) status) label)
               (ok (eq allowed ran) label)))))

(deftest trusted-origins-option
  (ok (null (h:htmx-transport-trusted-origins (transport))) "none by default")
  (ok (null (h:htmx-transport-trusted-origins (canvas-transport))))
  (ok (equal '("https://a.example")
             (h:htmx-transport-trusted-origins (transport :trusted-origins '("https://a.example")))))
  (ok (= 403 (cross-origin-post
              (h:make-htmx-client (h:htmx-app (transport :trusted-origins t) (handlers)
                                              :trusted-origins nil)
                                  :prefix +prefix+)
              (origin-headers "cross-site" "https://evil.example" "localhost")))
      "NIL on the app replaces the transport's")
  (dolist (bad '("https://a.example" ("a.example") ("null") ("*") ("https://") ("https://a.example/")
                 ("https://a.example/x") ("https://u@a.example") ("https://*.example") ("https://a b")
                 (:any) ("https://a.example" . "x") :any))
    (ok (signals (transport :trusted-origins bad) 'type-error) (format nil "transport ~s" bad))
    (ok (signals (canvas-transport :trusted-origins bad) 'type-error) (format nil "canvas ~s" bad))
    (ok (signals (h:htmx-app (transport) (handlers) :trusted-origins bad) 'type-error)
        (format nil "app ~s" bad))))
