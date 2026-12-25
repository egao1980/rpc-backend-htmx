(in-package #:rpc-backend-htmx/tests)

;;; 0.8.0 (rpc-backend-htmx#35): a per-app context for handlers. HTMX-APP and
;;; JSONRPC-HANDLER take :CONTEXT (any object, default NIL); a handler of any
;;; mode reads it with (HTMX-CONTEXT), or HTMX-MESSAGE-CONTEXT of *HTMX-REQUEST*.
;;; A :call-stream handler runs after the app returned, so a dynamic binding
;;; around the app call cannot carry it: the context travels with the request.

(defvar *context-seen* :unset
  "What the last CTX-* handler read.")

(defvar *around-app* nil
  "Bound around an app call only: a stream handler must not depend on it.")

(defun ctx-call (&key)
  (setf *context-seen* (h:htmx-context))
  (elt* "p" nil "ok"))

(defun ctx-notify (&key)
  (setf *context-seen* (h:htmx-context))
  nil)

(defun ctx-stream (stream &key)
  (setf *context-seen* (list (h:htmx-context) *around-app*))
  (rpc:rpc-send stream (cons "row" (elt* "p" nil "ok"))))

(defun ctx-message (&key)
  (setf *context-seen* (h:htmx-message-context h:*htmx-request*))
  "ok")

(defun ctx-handlers ()
  (h:make-htmx-handlers 'ctx-call '(ctx-notify :mode :notify)
                        '(ctx-stream :mode :call-stream) 'ctx-message))

(defun ctx-client (context &key (transport (transport)) (handler (ctx-handlers)) stream-handler)
  (h:make-htmx-client (h:htmx-app transport handler :stream-handler stream-handler
                                                    :context context)
                      :codec (h:htmx-transport-codec transport)))

(defun ctx-get (c name &rest keys)
  "One htmx request of C for the handler NAME → the reply."
  (apply #'h:htmx-request c (m name) nil keys))

(defun ctx-events (c name &rest keys)
  "One :call-stream request of C for NAME → its events."
  (h:htmx-reply-events (apply #'h:htmx-request c (m name) nil :accept "text/event-stream" keys)))

(defmacro seen (&body body)
  "Run BODY → what the CTX-* handler it reached recorded (:UNSET: none ran)."
  `(progn (setf *context-seen* :unset)
          ,@body
          *context-seen*))

(deftest context-exports
  (ok (fboundp 'h:htmx-context))
  (ok (fboundp 'h:htmx-message-context))
  (ok (eq :external (nth-value 1 (find-symbol "HTMX-CONTEXT" :rpc-backend-htmx))))
  (ok (eq :external (nth-value 1 (find-symbol "HTMX-MESSAGE-CONTEXT" :rpc-backend-htmx)))))

(deftest context-in-every-mode
  (let* ((ctx (list :app "a"))
         (c (ctx-client ctx)))
    (ok (eq ctx (seen (ok (= 200 (h:htmx-reply-status (ctx-get c "CTX-CALL"))))))
        ":call-response")
    (ok (eq ctx (seen (ok (= 204 (h:htmx-reply-status (ctx-get c "CTX-NOTIFY" :http-method :post))))))
        ":notify")
    (ok (eq ctx (seen (h:htmx-request-url c (s+ +prefix+ (m "CTX-CALL")) :hx-request nil)))
        "a plain GET (full page)")
    (let* ((tx (transport))
           (app (h:htmx-app tx (ctx-handlers) :context ctx))
           ;; The binding the issue tried: around the app call only.
           (wrapped (h:make-htmx-client (lambda (env)
                                          (let ((*around-app* :bound))
                                            (funcall app env)))
                                        :codec (h:htmx-transport-codec tx)))
           (seen (seen (ok (equal '(("row" . "<p>ok</p>")) (ctx-events wrapped "CTX-STREAM"))))))
      (ok (eq ctx (first seen)) ":call-stream, after the app returned")
      (ok (null (second seen)) "(a binding around the app is gone by then)"))
    (ok (eq ctx (seen (ctx-get c "CTX-MESSAGE")))
        "HTMX-MESSAGE-CONTEXT of *HTMX-REQUEST*")))

(deftest context-is-the-same-object-each-request
  (let* ((ctx (make-hash-table))
         (c (ctx-client ctx)))
    (ctx-get c "CTX-CALL")
    (setf (gethash :n (seen (ctx-get c "CTX-CALL"))) 1)
    (ok (eql 1 (gethash :n ctx)) "EQ, never copied")))

(deftest context-defaults-to-nil
  (let ((c (client :handler (ctx-handlers))))
    (ok (null (seen (ctx-get c "CTX-CALL"))) "no :context")
    (ok (equal '(nil nil) (seen (ctx-events c "CTX-STREAM")))))
  (ok (null h:*htmx-request*))
  (ok (null (h:htmx-context)) "outside a request"))

(deftest two-apps-one-table-two-contexts
  (let* ((tx (transport))
         (table (ctx-handlers))
         (a (ctx-client :a :transport tx :handler table))
         (b (ctx-client :b :transport tx :handler table)))
    (ok (eq :a (seen (ctx-get a "CTX-CALL"))))
    (ok (eq :b (seen (ctx-get b "CTX-CALL"))))
    (ok (eq :b (first (seen (ctx-events b "CTX-STREAM")))))
    (ok (eq :a (first (seen (ctx-events a "CTX-STREAM"))))
        "no global table: each app its own")))

(deftest context-with-function-handlers
  (let ((c (ctx-client :fn
                       :handler (lambda (name params)
                                  (declare (ignore name params))
                                  (setf *context-seen* (h:htmx-context))
                                  "ok")
                       :stream-handler (lambda (mode name params stream)
                                         (declare (ignore mode name params))
                                         (setf *context-seen* (list (h:htmx-context)))
                                         (rpc:rpc-send stream (cons "row" "x"))))))
    (ok (eq :fn (seen (ctx-get c "ANY"))))
    (ok (eq :fn (first (seen (ctx-events c "ANY")))))))

(deftest context-behind-sessions-and-gate
  (let* ((tx (transport))
         (c (h:make-htmx-client (h:htmx-app tx (ctx-handlers) :sessions t :context :s)
                                :codec (h:htmx-transport-codec tx) :cookies t)))
    (ok (eq :s (seen (ctx-get c "CTX-CALL"))) "sessions on")
    (ok (eq :s (first (seen (ctx-events c "CTX-STREAM"))))))
  (let* ((tx (transport :token +token+))
         (c (h:make-htmx-client (h:htmx-app tx (ctx-handlers) :context :g)
                                :codec (h:htmx-transport-codec tx)))
         (secret (login c :url (s+ +prefix+ (m "CTX-CALL")))))
    (ok (stringp secret))
    (ok (eq :g (seen (ok (= 200 (h:htmx-reply-status
                                 (ctx-get c "CTX-CALL" :headers (cookie secret)))))))
        "token gate on")))

(deftest context-over-json-rpc
  (let ((fn (h:jsonrpc-handler (transport) (ctx-handlers) :context :j)))
    (ok (eq :j (seen (funcall fn (m "CTX-CALL") nil))))
    (ok (eq :j (seen (funcall fn (m "CTX-NOTIFY") nil))) ":notify"))
  (ok (null (seen (funcall (h:jsonrpc-handler (transport) (ctx-handlers)) (m "CTX-CALL") nil)))
      "default NIL"))
