(in-package #:rpc-backend-htmx/tests)

;;; 0.6.0: index route (#14), stream close event (#18), downloads (#12),
;;; per-entry options (#13), asset validators and HEAD (#17), query decoding
;;; through http-server-protocol (#27).

;;; #14 index route

(deftest index-route
  (let ((c (client :transport (transport :index 'greet))))
    (let ((r (h:htmx-request-env c (env :path +prefix+ :query "name=you"))))
      (ok (= 200 (h:htmx-reply-status r)))
      (ok (equal "<p>Hello, you</p>" (h:htmx-reply-body r)) "query string as params"))
    (ok (= 404 (h:htmx-reply-status (h:htmx-request-env c (env :method :post :path +prefix+))))
        "GET only"))
  (ok (= 404 (h:htmx-reply-status (h:htmx-request-env (client) (env :path +prefix+))))
      "no :index: unchanged")
  (ok (equal (m "GREET") (h:htmx-codec-index (h:htmx-transport-codec (transport :index 'greet)))))
  (ok (equal "A::B" (h:htmx-codec-index (codec :index "A::B"))))
  (ok (signals (transport :index :greet) 'type-error))
  (ok (signals (transport :index "nope") 'type-error)))

(deftest index-route-canvas
  (let* ((tx (hc:make-canvas-htmx-transport :index 'people))
         (c (h:make-htmx-client (h:htmx-app tx (canvas-handlers)) :codec (h:htmx-transport-codec tx)))
         (page (h:htmx-reply-body (h:htmx-request-env c (env :path "/canvas/" :query "sort=a"))))
         (frag (h:htmx-reply-body (h:htmx-request-env
                                   c (env :path "/canvas/" :query "sort=a"
                                          :headers '(("hx-request" . "true")))))))
    (ok (contains "<html" page) "a full page without HX-Request")
    (ok (contains "sort=a page=NIL" page))
    (ok (equal "<p>sort=a page=NIL</p>" frag) "a fragment with it")))

;;; #18 stream close event

(deftest stream-close-event
  (let* ((c (client :transport (transport :stream-close-event "done")))
         (r (h:htmx-request c (m "TICKER-FAIL-FIRST") nil :accept "text/event-stream")))
    (ok (= 200 (h:htmx-reply-status r)))
    (ok (equal '("canvas-error" "done") (mapcar #'car (h:htmx-reply-events r))))
    (ok (contains (format nil "event: done~%data") (h:htmx-reply-body r))
        "a data line, so EventSource dispatches it"))
  (let* ((c (client :transport (transport :stream-close-event "done")))
         (r (h:htmx-request c (m "TICKER") '(:n "1") :accept "text/event-stream")))
    (ok (equal '("row") (mapcar #'car (h:htmx-reply-events r))) "only after an error"))
  (ok (equal "done" (h:htmx-transport-stream-close-event (transport :stream-close-event "done"))))
  (ok (signals (transport :stream-close-event "a b") 'type-error))
  (ok (equal "done" (h:htmx-transport-stream-close-event
                     (hc:make-canvas-htmx-transport :stream-close-event "done")))))

;;; #12 downloads

(defun download-csv (&key (name "report.csv"))
  (h:make-htmx-download (octets "a,b") :content-type "text/csv" :filename name))

(defun download-plain (&key)
  (values (h:make-htmx-download "x" :cache-control nil)
          '(("HX-Trigger" . "downloaded"))))

(defun download-handlers ()
  (h:make-htmx-handlers 'download-csv 'download-plain 'greet))

(defun download-client (&rest keys)
  (client :transport (apply #'transport keys) :handler (download-handlers)))

(deftest downloads
  (let ((r (h:htmx-request (download-client) (m "DOWNLOAD-CSV") nil)))
    (ok (= 200 (h:htmx-reply-status r)))
    (ok (equal "text/csv" (hdr r "Content-Type")))
    (ok (member (hdr r "Content-Disposition")
                '("attachment; filename=report.csv" "attachment; filename=\"report.csv\"")
                :test #'equal))
    (ok (equal "no-store" (hdr r "Cache-Control")))
    (ok (equalp (octets "a,b") (h:htmx-reply-body r)) "the exact octets"))
  (let ((r (h:htmx-request (download-client) (m "DOWNLOAD-CSV") '(:name "отчёт.csv"))))
    (ok (contains "filename*=" (hdr r "Content-Disposition")) "non-ASCII → filename*"))
  (let ((r (h:htmx-request (download-client) (m "DOWNLOAD-CSV") nil :hx-request t)))
    (ok (equalp (octets "a,b") (h:htmx-reply-body r)) "an HX request still gets the file"))
  (let ((r (h:htmx-request (download-client) (m "DOWNLOAD-PLAIN") nil :http-method :post)))
    (ok (= 200 (h:htmx-reply-status r)) "POST too")
    (ok (equal "attachment" (hdr r "Content-Disposition")))
    (ok (null (hdr r "Cache-Control")))
    (ok (equal "downloaded" (hdr r "HX-Trigger")))
    (ok (equal "application/octet-stream" (hdr r "Content-Type"))))
  (let ((r (h:htmx-request (download-client :csp t) (m "DOWNLOAD-CSV") nil)))
    (ok (equal h:+default-csp+ (hdr r "Content-Security-Policy")) "with the CSP"))
  (let ((r (h:htmx-request (download-client :token +token+) (m "DOWNLOAD-CSV") nil)))
    (ok (= 403 (h:htmx-reply-status r)) "behind the token gate"))
  (ok (signals (funcall (h:jsonrpc-handler (transport) (download-handlers)) (m "DOWNLOAD-CSV") nil)
               'h:htmx-error)
      "no JSON-RPC form")
  (ok (signals (h:make-htmx-download "x" :content-type "not a type") 'type-error))
  (ok (signals (h:make-htmx-download "x" :filename (format nil "a~Cb" #\Newline)) 'type-error))
  (ok (signals (h:make-htmx-download 42) 'type-error)))


;;; #13 per-entry options

(defvar *post-only-calls* 0)

(defun post-only (&key)
  (incf *post-only-calls*)
  "done")

(defun entry-handlers ()
  (h:make-htmx-handlers '(post-only :methods (:post))
                        '(people :title "People")
                        'linker
                        '(greet :csp (:script-src ("'wasm-unsafe-eval'") :worker-src ("blob:")))
                        '(echo-attr :csp "default-src 'none'")
                        '(ticker :mode :call-stream :csp (:script-src ("'wasm-unsafe-eval'")))))

(deftest entry-methods
  (setf *post-only-calls* 0)
  (let* ((c (client :handler (entry-handlers)))
         (r (h:htmx-request c (m "POST-ONLY") nil)))
    (ok (= 405 (h:htmx-reply-status r)))
    (ok (equal "POST" (hdr r "Allow")))
    (ok (= 0 *post-only-calls*) "nothing called")
    (ok (= 200 (h:htmx-reply-status (h:htmx-request c (m "POST-ONLY") nil :http-method :post))))
    (ok (= 1 *post-only-calls*)))
  (ok (equal "GET, POST" (hdr (h:htmx-request-env (client) (env :method :put)) "Allow"))
      "other methods as before")
  (ok (signals (h:make-htmx-handlers '(greet :methods (:put))) 'h:htmx-error))
  (ok (signals (h:make-htmx-handlers '(greet :methods ())) 'h:htmx-error)))

(deftest notify-entries-take-post-only
  (let ((get (h:htmx-request (client) (m "BUMP") nil)))
    (ok (= 405 (h:htmx-reply-status get)))
    (ok (equal "POST" (hdr get "Allow"))))
  (ok (= 204 (h:htmx-reply-status (h:htmx-request (client) (m "BUMP") nil :http-method :post))))
  (let ((both (client :handler (h:make-htmx-handlers '(bump :mode :notify :methods (:get :post))))))
    (ok (= 204 (h:htmx-reply-status (h:htmx-request both (m "BUMP") nil))) "declared")
    (ok (= 204 (h:htmx-reply-status (h:htmx-request both (m "BUMP") nil :http-method :post))))))

(deftest entry-title
  (let* ((tx (hc:make-canvas-htmx-transport))
         (c (h:make-htmx-client (h:htmx-app tx (entry-handlers)) :codec (h:htmx-transport-codec tx))))
    (ok (contains "<title>People</title>"
                  (h:htmx-reply-body (h:htmx-request-env c (env :path (s+ "/canvas/" (m "PEOPLE")))))))
    (ok (contains "<title>canvas</title>"
                  (h:htmx-reply-body (h:htmx-request-env c (env :path (s+ "/canvas/" (m "LINKER")))))))
    (ok (signals (h:make-htmx-handlers '(greet :title 3)) 'h:htmx-error))))

(deftest entry-csp
  (let ((c (client :transport (transport :csp t) :handler (entry-handlers))))
    (ok (equal (s+ "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self'; "
                   "img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; "
                   "worker-src 'self' blob:")
               (hdr (h:htmx-request c (m "GREET") nil) "Content-Security-Policy"))
        "additions to the app's policy; a new -src starts from default-src")
    (ok (equal "default-src 'none'" (hdr (h:htmx-request c (m "ECHO-ATTR") nil) "Content-Security-Policy"))
        "a string replaces it")
    (ok (equal h:+default-csp+ (hdr (h:htmx-request c (m "LINKER") nil) "Content-Security-Policy"))
        "other entries unchanged")
    (ok (equal h:+default-csp+ (hdr (h:htmx-request-env c (env :path (s+ +prefix+ "X::NOPE")))
                                    "Content-Security-Policy"))
        "a 404 unchanged")
    (let ((r (h:htmx-request c (m "TICKER") '(:n "1") :accept "text/event-stream")))
      (ok (contains "'wasm-unsafe-eval'" (hdr r "Content-Security-Policy")) "streams too")
      (ok (= 1 (count "content-security-policy" (h:htmx-reply-headers r)
                      :key #'car :test #'string-equal)))))
  (let ((c (client :handler (entry-handlers))))
    (ok (null (hdr (h:htmx-request c (m "GREET") nil) "Content-Security-Policy"))
        "no app policy: nothing to widen")
    (ok (equal "default-src 'none'" (hdr (h:htmx-request c (m "ECHO-ATTR") nil) "Content-Security-Policy"))))
  (ok (signals (h:make-htmx-handlers '(greet :csp (:script-src "x"))) 'h:htmx-error))
  (ok (signals (h:make-htmx-handlers '(greet :csp (:script-src ("a;b")))) 'h:htmx-error)))

;;; #17 asset validators, Cache-Control, HEAD

(deftest asset-validators
  (let* ((tx (hc:make-canvas-htmx-transport :asset-cache-control "max-age=3600"))
         (c (h:make-htmx-client (h:htmx-app tx (canvas-handlers)) :codec (h:htmx-transport-codec tx)))
         (path "/canvas-assets/htmx.min.js")
         (etag (s+ "\"" (canvas:asset-sha256 "htmx.min.js") "\""))
         (r (h:htmx-request-env c (env :path path))))
    (ok (= 200 (h:htmx-reply-status r)))
    (ok (equal etag (hdr r "ETag")))
    (ok (equal "max-age=3600" (hdr r "Cache-Control")))
    (let ((again (h:htmx-request-env c (env :path path :headers (list (cons "if-none-match" etag))))))
      (ok (= 304 (h:htmx-reply-status again)))
      (ok (equalp "" (h:htmx-reply-body again)) "no body")
      (ok (equal etag (hdr again "ETag")))
      (ok (equal h:+default-csp+ (hdr again "Content-Security-Policy")) "the CSP still applies"))
    (ok (= 304 (h:htmx-reply-status
                (h:htmx-request-env c (env :path path
                                           :headers (list (cons "if-none-match"
                                                                (s+ "\"x\", W/" etag))))))))
    (ok (= 200 (h:htmx-reply-status
                (h:htmx-request-env c (env :path path :headers '(("if-none-match" . "\"x\"")))))))
    (let ((head (h:htmx-request-env c (env :method :head :path path))))
      (ok (= 200 (h:htmx-reply-status head)))
      (ok (equalp "" (h:htmx-reply-body head)))
      (ok (equal (length (canvas:asset-octets "htmx.min.js")) (hdr head "Content-Length")))
      (ok (equal etag (hdr head "ETag")))))
  (ok (null (hdr (h:htmx-request-env (canvas-client) (env :path "/canvas-assets/htmx.min.js"))
                 "Cache-Control"))
      "no Cache-Control by default")
  (let ((gated (h:make-htmx-client (h:htmx-app (gated-transport) (gated-handlers)))))
    (ok (= 403 (h:htmx-reply-status
                (h:htmx-request-env gated (env :path "/canvas-assets/htmx.min.js"
                                               :headers '(("if-none-match" . "*"))))))
        "the token gate first"))
  (ok (signals (hc:make-canvas-htmx-transport :asset-cache-control 1) 'type-error)))

;;; #27 query decoding through http-server-protocol QUERY-PARAMS

(deftest query-params-decoding
  (ok (equal '(:name "€ x") (h:htmx-message-params (decode (env :query "name=%E2%82%AC+x")))))
  (ok (equal '(:name "a") (h:htmx-message-params (decode (env :query "=z&name=a&&")))) "empty names dropped")
  (ok (signals (decode (env :query "name=%ZZ")) 'h:htmx-bad-request))
  (ok (signals (decode (env :query "name=%FF")) 'h:htmx-bad-request) "bad UTF-8")
  (ok (signals (decode (env :method :post :content-type "application/x-www-form-urlencoded"
                            :body (octets "name=é")))
               'h:htmx-bad-request)
      "a raw non-ASCII octet in a form body"))
