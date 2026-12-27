(defpackage #:rpc-backend-htmx
  (:use #:cl)
  (:nicknames #:stack-rpc-htmx)
  (:export
   ;; conditions
   #:htmx-error #:htmx-error-status
   #:htmx-bad-request
   #:htmx-unknown-param #:htmx-unknown-param-name
   #:htmx-forbidden
   #:htmx-method-not-allowed #:htmx-method-not-allowed-allow
   #:htmx-not-acceptable
   #:htmx-body-too-large #:htmx-body-limit #:htmx-body-size
   #:htmx-too-many-params #:htmx-params-limit
   #:htmx-unsupported-media-type #:htmx-error-content-type
   #:htmx-cross-origin
   ;; handler table (the allowlist)
   #:htmx-handlers #:make-htmx-handlers #:find-htmx-handler #:htmx-handler-names
   #:htmx-handler-keys
   #:htmx-method-name #:+htmx-handler-modes+
   ;; codec
   #:htmx-codec #:make-htmx-codec #:htmx-codec-prefix #:htmx-codec-max-body-bytes
   #:htmx-codec-max-params #:htmx-codec-trusted-proxies #:htmx-codec-index
   #:+default-max-body-bytes+ #:+default-max-params+ #:+request-metadata-headers+
   #:htmx-message #:htmx-message-method #:htmx-message-params #:htmx-message-metadata
   #:htmx-message-mode #:htmx-message-http-method #:htmx-message-unmapped-names
   #:htmx-message-client-address #:htmx-message-session #:htmx-message-title
   #:+error-fragment-target+ #:+error-fragment-swap+
   ;; server transport
   #:htmx-transport #:make-htmx-transport #:htmx-transport-codec #:htmx-transport-prefix
   #:htmx-transport-error-target #:htmx-transport-error-swap
   #:htmx-transport-csp #:htmx-transport-token #:htmx-transport-token-name
   #:htmx-transport-sessions #:htmx-transport-stream-close-event
   ;; downloads (0.6.0, #12)
   #:htmx-download #:make-htmx-download #:htmx-download-octets
   #:htmx-download-content-type #:htmx-download-filename #:htmx-download-cache-control
   #:+default-csp+ #:+default-token-name+ #:htmx-token-url
   ;; sessions (0.5.0, #19): the request's session, for handlers
   #:htmx-session #:htmx-session-value #:htmx-session-regenerate #:htmx-session-end
   #:htmx-app #:*htmx-request*
   #:htmx-handle-request #:htmx-result-nodes #:htmx-full-page
   #:htmx-condition-status #:htmx-error-response
   #:htmx-event-stream #:make-htmx-event-stream #:htmx-stream-keepalive
   #:+stream-error-event+
   #:jsonrpc-handler
   ;; client (tests, snapshots)
   #:htmx-client #:make-htmx-client #:htmx-client-app #:htmx-client-codec
   #:htmx-client-remote-addr #:htmx-client-cookies #:htmx-client-cookie
   #:htmx-request #:htmx-request-url #:htmx-request-env
   #:htmx-reply #:htmx-reply-status #:htmx-reply-headers #:htmx-reply-header
   #:htmx-reply-body #:htmx-reply-fragment #:htmx-reply-events #:htmx-message-context #:htmx-context #:htmx-transport-trusted-origins #:htmx-host-not-allowed #:htmx-transport-allowed-hosts #:htmx-public-paths #:htmx-transport-token-lifetime #:htmx-transport-on-token-replay))

(in-package #:rpc-backend-htmx)
