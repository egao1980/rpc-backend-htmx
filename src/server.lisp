(in-package #:rpc-backend-htmx)

;;; Server transport: a Clack app (http-server-protocol's app contract).
;;;
;;; (HTMX-APP transport handler &key stream-handler csp token token-name sessions
;;;           trusted-origins allowed-hosts context)
;;;   → (lambda (env) → response)
;;;   HANDLER: an HTMX-HANDLERS table, a function (method params) → (values result
;;;   response-headers) as rpc-protocol's BACKEND-RPC-SERVE takes, or NIL.
;;;   STREAM-HANDLER: a function (mode method params stream), as
;;;   BACKEND-RPC-SERVE-STREAM takes, or NIL.
;;;   CSP, TOKEN, TOKEN-NAME (0.3.0, #4), SESSIONS (0.5.0, #19),
;;;   TRUSTED-ORIGINS (0.9.0, #42): when supplied (NIL included) they replace
;;;   the transport's (HTMX-TRANSPORT-CSP …) for this app, validated as
;;;   MAKE-HTMX-TRANSPORT validates them (TYPE-ERROR when HTMX-APP is called).
;;;   SESSIONS T makes a fresh session manager for this app; not supplied, the
;;;   app uses the transport's manager (Sessions, below).
;;;   CONTEXT (0.8.0, #35): any object, default NIL, never checked or copied;
;;;   it belongs to this app (not the transport, not the table: two apps over
;;;   one transport and one table each have their own). Every message this app
;;;   hands to a callee carries it (HTMX-MESSAGE-CONTEXT), behind the gate and
;;;   the session layer, so (HTMX-CONTEXT) gives the same (EQ) object in every
;;;   mode: :call-response, :notify, a plain GET, function handlers, and the
;;;   :call-stream writer after the app returned. NIL outside a request.
;;;   Per request the app (1) runs the token gate when a token is in force
;;;   (Token gate, below); (2) when the gate lets the request through, refuses
;;;   an unsafe request from another origin (Trusted origins, below) and runs
;;;   the session layer when sessions are in force (session.lisp), which calls
;;;   (3) (HTMX-HANDLE-REQUEST transport handler stream-handler env), or calls
;;;   (3) directly when sessions are off; (4) adds the CSP header to whatever
;;;   (1), (2) or (3) answered (Content-Security-Policy, below).
;;;   HTMX-HANDLE-REQUEST called directly does none of (1), (2) and (4): they
;;;   belong to the app, so they cover the canvas asset route and the canvas
;;;   :around too. With no token, no sessions and no CSP in force, a request
;;;   that (2) does not refuse gets what HTMX-HANDLE-REQUEST answers.
;;;   Order (0.5.0, locked): CSP outermost, then the gate, then the cross-origin
;;;   check (every app since 0.9.0, #42), then sessions, then
;;;   HTMX-HANDLE-REQUEST. The gate stays FIRST, so an unauthenticated request
;;;   never begins a session, never reaches the store and never has its body
;;;   read; the CSP header is on every response, the gate's 303 and 403, the
;;;   cross-origin 403 and every response that sets a session cookie included
;;;   (the CSP stays the last header, after the session's Set-Cookie). The gate
;;;   is middleware-token-gate's TOKEN-GATE-HANDLER mixin (0.7.0, #20). The CSP
;;;   stays this app's own layer: since 0.6.0 (#13) each entry may set its own
;;;   policy, which the layer learns only after the inner request ran, and a
;;;   fixed-header middleware cannot carry that.
;;;
;;; Sessions (0.5.0, #19). SESSIONS, the option of MAKE-HTMX-TRANSPORT,
;;; MAKE-CANVAS-HTMX-TRANSPORT and HTMX-APP, is:
;;;   NIL (default) — no sessions: no session layer is built, no session code
;;;     runs, HTMX-SESSION is NIL in every handler. The cross-origin check
;;;     runs all the same (0.9.0, #42).
;;;   T — a fresh (STACK-SESSION:MAKE-SESSION-MANAGER): its store a
;;;     CACHE-SESSION-STORE over a fresh STACK-CACHE:IN-MEMORY-TTL-CACHE,
;;;     session-protocol's defaults (cookie "sid", SameSite=Lax, HttpOnly,
;;;     Path=/, Secure on https; idle TTL one day). Made ONCE, by
;;;     MAKE-HTMX-TRANSPORT for the transport (every app built from it shares
;;;     that manager and its store) or by HTMX-APP for that app. Process-local:
;;;     gone on restart, not shared between processes.
;;;   a STACK-SESSION:SESSION-MANAGER — used as given (a Redis-backed store, a
;;;     cookie policy, the lifetimes, an injected clock).
;;;   Anything else → TYPE-ERROR (CHECK-TYPE). There is no plist form: a
;;;   manager is one MAKE-SESSION-MANAGER call, which checks its own arguments.
;;;   HTMX-TRANSPORT-SESSIONS → NIL or the transport's SESSION-MANAGER.
;;; With sessions in force HTMX-APP builds the session layer once (session.lisp:
;;; S0b's SESSION-HANDLER on middleware-protocol), checking first, in order:
;;;   a. when a token is also in force, the session cookie's name
;;;      (STACK-SESSION:COOKIE-POLICY-NAME of the manager's cookie policy) must
;;;      differ (STRING=) from the gate's TOKEN-NAME, else HTMX-ERROR (status
;;;      500) whose message is exactly
;;;        Session cookie name <name> is the token gate's cookie name
;;;      (the two cookies coexist in one browser: the gate's holds the run's
;;;      secret, SameSite=Strict, the session's the visitor's id, SameSite=Lax);
;;;   b. no backend check: secrets-protocol (0.4.0, OS CSPRNG) and
;;;      json-protocol (0.17.0) have built-in backends, so a session needs
;;;      none loaded (rpc-backend-htmx#36).
;;; BACKEND-RPC-SERVE / BACKEND-RPC-SERVE-STREAM serve the transport's sessions.
;;;
;;; HTMX-HANDLE-REQUEST (default method), per request:
;;; 1. Decode ENV with the transport's codec. Any condition → step 5. The
;;;    message gets the context of the app making this call (0.8.0, #35).
;;; 2. Pick the callee:
;;;    - table: FIND-HTMX-HANDLER on the method; absent → RPC-METHOD-NOT-FOUND
;;;      (404, nothing called). The entry's mode decides the response kind; a
;;;      :call-stream entry requested without Accept: text/event-stream →
;;;      HTMX-NOT-ACCEPTABLE (406). Accept is otherwise ignored.
;;;    - function: message mode :call-stream → STREAM-HANDLER (absent → 404),
;;;      else HANDLER (absent → 404). The function signals RPC-METHOD-NOT-FOUND
;;;      itself for methods it does not know.
;;; 3. Call it with *HTMX-REQUEST* bound to the message (calling convention:
;;;    handlers.lisp). A table entry first takes the entry's key set (deriving
;;;    it again when a symbol was redefined) and accepts the request against it
;;;    (handlers.lisp, Accepting a request): refused → HTMX-UNKNOWN-PARAM, 400,
;;;    nothing called (for a :call-stream entry: before any stream opens, so a
;;;    plain 400 error response, not an SSE reply). 0.3.0 calls (apply fn
;;;    params), never with :allow-other-keys (#3).
;;;    A function handler is called (funcall handler method params): PARAMS as
;;;    decoded, unmapped names left out (they are on the message).
;;; 4. Respond:
;;;    :call-response → 200, body from HTMX-RESULT-NODES of the result, passed
;;;      through HTMX-FULL-PAGE when the request is a GET without HX-Request;
;;;      second value = response metadata headers (ENCODE-RESPONSE-USING-CODEC).
;;;    :notify → 204, no body, the response metadata headers, no content-type.
;;;    :call-stream → text/event-stream through sse-backend-clack
;;;      (MAKE-SSE-STREAM-APP with a writer; its headers), the callee gets an
;;;      HTMX-EVENT-STREAM over the response stream; returning (or RPC-CLOSE)
;;;      ends the response. A condition after the stream opened → one event
;;;      named +STREAM-ERROR-EVENT+ whose data is the error fragment, then close.
;;;      The writer runs after HTMX-HANDLE-REQUEST returned (the server calls
;;;      the streaming function), so it re-establishes the request's dynamic
;;;      context itself: *HTMX-REQUEST*, the condition boundary (the error
;;;      fragment is the body of HTMX-ERROR-RESPONSE; nothing escapes the
;;;      writer), and any specials a transport's :around bound (canvas resolver).
;;;      The stream is open once the writer starts: a condition before the
;;;      first event is still 200 + that single error event.
;;; 5. A condition before a response started → (HTMX-ERROR-RESPONSE transport c).
;;;    Conditions never escape the app (ERROR only; warnings pass through).
;;;
;;; HTMX-RESULT-NODES (transport result) → fresh list of html-protocol nodes.
;;;   Default: NIL → NIL; html-node → (node); string → one html-text node;
;;;   list → each element's nodes, flattened in order; anything else → HTMX-ERROR.
;;;   rpc-backend-htmx/canvas adds canvas-protocol RENDER.
;;; HTMX-FULL-PAGE (transport nodes message) → nodes or an html-document.
;;;   Default: NODES unchanged (fragment). /canvas wraps in canvas PAGE.
;;; HTMX-CONDITION-STATUS (transport condition) → HTTP status:
;;;   HTMX-ERROR → its status (0.3.0: HTMX-UNKNOWN-PARAM 400, HTMX-FORBIDDEN 403,
;;;   HTMX-TOO-MANY-PARAMS 413); RPC-METHOD-NOT-FOUND 404; RPC-INVALID-PARAMS
;;;   422; any other condition 500.
;;; HTMX-ERROR-RESPONSE (transport condition) → Clack response:
;;;   ENCODE-ERROR-RESPONSE-USING-CODEC with that status, the condition's report
;;;   (PRINC-TO-STRING) as the message, the transport's error target and swap.
;;;   HTMX-METHOD-NOT-ALLOWED adds :allow "GET, POST".
;;;
;;; HTMX-EVENT-STREAM: an rpc-stream (mode :call-stream) writing SSE to OUTPUT.
;;;   (rpc-send stream message): MESSAGE is (event-name . result) or a
;;;   STACK-SSE:SSE-EVENT (e.g. canvas-protocol FRAGMENT-EVENT). A pair becomes an
;;;   event of type EVENT-NAME whose data is the serialized HTMX-RESULT-NODES of
;;;   RESULT (the transport's; plain defaults when the stream has no transport).
;;;   Event names (a pair's or an sse-event's type) must match [A-Za-z0-9_.:-]+,
;;;   else HTMX-ERROR, and so are an id or retry holding CR or LF. Data and
;;;   comments go as they are: STACK-SSE:ENCODE-SSE-EVENT (sse-protocol 0.1.6)
;;;   splits them at CR LF, CR and LF, so data cannot end a line early (#31).
;;;   Each event is written with STACK-SSE:WRITE-SSE-EVENT and flushed.
;;;   Sending on a closed stream is rpc-protocol's RPC-ERROR.
;;;   (HTMX-STREAM-KEEPALIVE stream) writes one sse-protocol keepalive
;;;   (STACK-SSE:WRITE-SSE-KEEPALIVE, comment style) and flushes; for long
;;;   handlers between events.
;;;
;;; rpc-protocol GFs:
;;;   BACKEND-RPC-SERVE (htmx-transport handler &key host port backend stream-handler)
;;;   → (HTTP-SERVER-PROTOCOL:SERVE (htmx-app …) :host :port :backend), the server.
;;;   BACKEND-RPC-SERVE-STREAM (htmx-transport handler &key host port backend)
;;;   → the same with HANDLER as the stream handler and no unary handler.
;;;   Defaults: host "127.0.0.1", port 8080, backend HTTP-SERVER-PROTOCOL:*HTTP-SERVER-BACKEND*.
;;;   Both serve the transport's CSP, token and sessions (they call HTMX-APP
;;;   without overrides).
;;;
;;; Stream close event (0.6.0, rpc-backend-htmx#18). MAKE-HTMX-TRANSPORT and
;;;   MAKE-CANVAS-HTMX-TRANSPORT &key stream-close-event: NIL (default) or an
;;;   event name ([A-Za-z0-9_.:-]+, else TYPE-ERROR). When set, every stream
;;;   that ends with the +STREAM-ERROR-EVENT+ event (step 4) also sends that
;;;   event, data "", right after it, so a live region with (sse-close NAME)
;;;   closes its EventSource instead of reconnecting into the same error.
;;;   HTMX-TRANSPORT-STREAM-CLOSE-EVENT → NIL or the name.
;;;   Per-entry methods and CSP (0.6.0, #13): handlers.lisp, Entry options.
;;;
;;; MAKE-HTMX-TRANSPORT &key prefix max-body-bytes max-params trusted-proxies
;;;   error-target error-swap csp token token-name token-lifetime
;;;   on-token-replay sessions trusted-origins allowed-hosts.
;;;   MAX-PARAMS (0.3.0) and TRUSTED-PROXIES (0.5.0, #15) go to the codec
;;;   (codec.lisp, Params and Client address). CSP, TOKEN, TOKEN-NAME and
;;;   TRUSTED-ORIGINS below; SESSIONS above; readers
;;;   HTMX-TRANSPORT-CSP, HTMX-TRANSPORT-TOKEN, HTMX-TRANSPORT-TOKEN-NAME,
;;;   HTMX-TRANSPORT-SESSIONS, HTMX-TRANSPORT-TRUSTED-ORIGINS.
;;;
;;; Trusted origins (0.9.0, #42). Every app refuses an unsafe request (not GET,
;;; HEAD or OPTIONS) that a browser sent from another origin: 403,
;;; HTMX-CROSS-ORIGIN (the rule: session.lisp, Cross-origin requests).
;;; TRUSTED-ORIGINS, the option of MAKE-HTMX-TRANSPORT,
;;; MAKE-CANVAS-HTMX-TRANSPORT and HTMX-APP, is:
;;;   NIL (default) — only the app's own origin;
;;;   a list of origins as a browser sends them, "https://app.example" or
;;;     "http://localhost:3000" (no path, no wildcard, no default port),
;;;     compared whole with the Origin header, any case;
;;;   T — no check: any web page the user visits can run every handler that
;;;     takes POST. For an app that checks its requests itself.
;;;   Anything else → TYPE-ERROR (CHECK-TYPE).
;;;
;;; Allowed hosts (0.10.0, #45). Every app refuses a request, GET too, whose
;;; Host header is not a name of the server: 403, HTMX-HOST-NOT-ALLOWED. A page
;;; whose name is made to resolve to 127.0.0.1 (DNS rebinding) is same-origin for
;;; the browser; the name is what gives it away. ALLOWED-HOSTS, an option of the
;;; same three, is:
;;;   NIL (default) — a loopback peer (ENV :REMOTE-ADDR) must ask for localhost,
;;;     127.0.0.1 or [::1]; another peer's Host is not checked;
;;;   a list of "name" or "name:port" — every request must ask for one of these or
;;;     a loopback name. Needed behind a proxy on the same machine that passes the
;;;     public Host on, and wise on a LAN address;
;;;   :ANY — no check.
;;;   Anything else → TYPE-ERROR (CHECK-TYPE).
;;;
;;; Content-Security-Policy (0.3.0, rpc-backend-htmx#4). CSP is:
;;;   NIL (the default of MAKE-HTMX-TRANSPORT) — no header: the core serves
;;;     arbitrary handler HTML, so its policy is opt-in, and every response
;;;     stays byte-identical to 0.2.1, headers included.
;;;   T — +DEFAULT-CSP+, the canvas brief's policy (cl-stack
;;;     docs/capabilities/canvas.md § H4h-2), exactly:
;;;       default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'
;;;   a non-empty string holding no control character (code below 32, or 127)
;;;     — sent as given.
;;;   Anything else → TYPE-ERROR (CHECK-TYPE). HTMX-TRANSPORT-CSP → NIL or the
;;;   policy string (T already resolved). rpc-backend-htmx/canvas defaults it
;;;   to T (canvas.lisp, Security).
;;; With a policy in force the app adds (:content-security-policy POLICY) as
;;; the LAST header of every response it returns, whatever produced it:
;;; fragments, full pages, 204s, every error status (400 403 404 405 406 413
;;; 415 422 500, the fallback 500), the gate's 303 and 403, asset responses
;;; (octet bodies), and streams; 0.5.0: the cross-origin 403 and every
;;; response the session layer gave a Set-Cookie (the CSP after it, still
;;; last). A Clack streaming response (a function of a
;;; responder) is wrapped so the (status headers) it hands its responder gets
;;; the header the same way; the events are untouched. Exactly one such header
;;; per response; bodies are never changed.
;;;
;;; Token gate (0.3.0, #4). Two secrets, never the same value:
;;;   the BOOTSTRAP token — TOKEN, the caller's; it travels in the one-time URL,
;;;     and URLs leak (browser history, Referer, proxy and server logs,
;;;     terminal scrollback), so it is good for exactly one exchange;
;;;   the SESSION secret — the app's own, the only value the cookie ever
;;;     carries. Never in a URL, never derived from TOKEN.
;;; TOKEN is:
;;;   NIL (default) — no gate (0.2.1).
;;;   a string, or an HTTP-PROTOCOL:SECRET wrapping one, of 32 to 512
;;;     characters from [A-Za-z0-9_-] (base64url or hex: safe unencoded in a
;;;     URL). The caller makes it from a CSPRNG, once per run (e.g.
;;;     SECRETS-PROTOCOL:TOKEN-URLSAFE 32). Kept as an HTTP-PROTOCOL:SECRET
;;;     (prints redacted); HTMX-TRANSPORT-TOKEN returns that SECRET.
;;;   Anything else → TYPE-ERROR.
;;; The session secret: (SECRETS-PROTOCOL:TOKEN-URLSAFE 32) — 32 octets (256
;;;   bits) from the stack's CSPRNG, base64url without padding (43
;;;   characters) — made by HTMX-APP for each app it builds while a token is in
;;;   force, so a missing secrets backend fails there (SECRETS-PROTOCOL:
;;;   SECRETS-ERROR; loading crypto-backend-ironclad installs one), never at a
;;;   login. Kept as an HTTP-PROTOCOL:SECRET inside the app; sent only in the
;;;   exchange's Set-Cookie. rpc-backend-htmx depends on secrets-protocol, not
;;;   on a backend: the application picks it, as for every stack protocol.
;;; TOKEN-NAME (default +DEFAULT-TOKEN-NAME+, "canvas-token") — the cookie's
;;;   name and the one-time URL's query field: a non-empty string of
;;;   [A-Za-z0-9_-], else TYPE-ERROR. Cookies are not isolated by port (RFC
;;;   6265 §8.5): two gated apps on one host (two runs on 127.0.0.1) need
;;;   distinct names, or the second login replaces the first run's cookie.
;;; TOKEN-LIFETIME (0.12.0; default NIL) — NIL, or how many seconds after
;;;   HTMX-APP the one-time URL is good for, else TYPE-ERROR. Give one when
;;;   others can read the URL first: a browser opener's arguments are in the
;;;   process list. Then TOKEN used a second time in its lifetime, by a request
;;;   with no valid cookie, ends the session: every request is a 403 from then
;;;   on, and ON-TOKEN-REPLAY (NIL or a function of no arguments) is called once,
;;;   in the request's thread, to close what is still open, such as streams.
;;;   Both on the transport only.
;;; (HTMX-TOKEN-URL url token &key (token-name +default-token-name+)) → URL plus
;;;   the field "<token-name>=<token>" ("?" first when URL has no "?", else
;;;   "&"): the one-time URL to open in a browser. URL a string without "#";
;;;   TOKEN and TOKEN-NAME as above; else TYPE-ERROR.
;;; With a token in force every request the app gets is gated FIRST: an
;;; unauthenticated request never has its body read, its params decoded, a
;;; handler or an asset served (403, not 404 / 405 / 413). Reading the request:
;;;   query fields — ENV :QUERY-STRING split raw by quri
;;;     (URL-DECODE-PARAMS :lenient t :percent-decode nil);
;;;   cookies — the "cookie" request header split the same way with
;;;     :delimiter #\;, names trimmed of spaces and tabs;
;;;   values compared raw (no percent-decoding) and in constant time:
;;;     SECRETS-PROTOCOL:CONSTANT-TIME-EQUAL on the UTF-8 octets of both.
;;;   The cookie is VALID when some cookie named TOKEN-NAME has the SESSION
;;;   secret as its value. A cookie holding TOKEN is not valid.
;;; 1. The query has a field named TOKEN-NAME (exactly, raw) — the exchange:
;;;    a. exactly one such field, its value is TOKEN, and this app's bootstrap
;;;       token is unused → mark it used and answer 303, no body, with
;;;       headers, in this order:
;;;         :location L   :set-cookie C   :cache-control "no-store"
;;;       C is exactly
;;;         <TOKEN-NAME>=<SESSION>; Path=/; HttpOnly; SameSite=Strict
;;;       followed by "; Secure" when ENV :URL-SCHEME is "https" (any case), and
;;;       never otherwise: a loopback bind is plain http, where a Secure cookie
;;;       is not stored. No Domain (host-only), no Max-Age / Expires (a session
;;;       cookie; the secret dies with the run). Path=/ covers the method prefix
;;;       and the asset prefix alike. HttpOnly: no script reads it; SameSite=
;;;       Strict: no other site's page sends it. Another origin of the same
;;;       site (another port of 127.0.0.1, a sibling subdomain) does; the
;;;       cross-origin check refuses its unsafe requests (0.9.0, #42).
;;;    b. anything else → 403 (HTMX-FORBIDDEN): a used bootstrap token, a
;;;       wrong one, the session secret presented as one, the field twice —
;;;       even when the request also carries a valid cookie. A request that
;;;       fails here does not use the bootstrap token.
;;;    L, the clean URL, is the path of ENV :REQUEST-URI (all before "?") and,
;;;    when other fields remain, "?" and those fields raw, in order, each
;;;    "name=value" ("name" alone for a field without "="), joined by "&": the
;;;    token never stays in the address bar or reaches the handler. When that
;;;    path does not start with "/", starts with "//" or "/\", or holds a
;;;    control character or a space → 403 instead of a, so the redirect can
;;;    never leave the origin.
;;; 2. Otherwise: the cookie is valid → the request goes on (step 2 of HTMX-APP);
;;;    else → 403 (HTMX-FORBIDDEN).
;;; Since 0.7.0 (#20) the gate is middleware-token-gate's TOKEN-GATE-HANDLER
;;; (its file header holds these same rules), built once per HTMX-APP call. Rules
;;; 1 and 2 are its policy-protocol policy STACK-MIDDLEWARE-TOKEN-GATE:
;;; TOKEN-GATE-POLICY (here since 0.6.1, #10): its decision says which rule let
;;; a request through or refused it. The constant-time comparison and the locked
;;; use of the bootstrap stay outside it; the use is the last step of an
;;; exchange the policy permitted. This app adds the 403 below and its request
;;; boundary: an ERROR in the gate step → an error response, never a pass.
;;; The 403 is (HTMX-ERROR-RESPONSE transport condition): the error fragment
;;; with status 403, so a browser shows it in the error target. It never
;;; echoes a value the request sent.
;;; State is per app: each HTMX-APP call has its own session secret and its
;;; own bootstrap use (one transport can back several apps, each with one
;;; exchange; a cookie from one app is not valid on another). The use is
;;; marked under a lock (bordeaux-threads): of concurrent valid exchanges
;;; exactly one gets 1a.
;;; Threat model: a leaked one-time URL is worthless once used (the exchange
;;; consumed it, and it was never the cookie); a leaked unused one gives one
;;; session, so open it at once. The session secret stays in the browser's
;;; HttpOnly cookie jar. JSONRPC-HANDLER is not gated: the JSON-RPC server it
;;; runs in authenticates its own clients.
;;;
;;; JSONRPC-HANDLER (transport handlers &key context) → (lambda (method params)
;;;   → string), for
;;;   any JSON-RPC server (rpc-backend-http MAKE-RPC-APP, …). Same table, same
;;;   functions, same fragments: the result is the exact body string the htmx
;;;   :call-response would send (a fragment; never a full page). No session
;;;   (0.5.0): HTMX-SESSION is NIL there, and the message has no client address.
;;;   PARAMS: NIL, an
;;;   empty vector or a JSON object (hash table, string keys); values strings or
;;;   integers (→ decimal); anything else → RPC-INVALID-PARAMS. Unknown method or
;;;   a :call-stream entry → RPC-METHOD-NOT-FOUND. A :notify entry → "".
;;;   *HTMX-REQUEST* is bound to a message with no metadata.
;;;   CONTEXT (0.8.0, #35): as HTMX-APP's, on the message of every call and
;;;   notify; (HTMX-CONTEXT) reads it.
;;;   File params (0.2.0) have no JSON-RPC form: JSON-RPC handlers never see a
;;;   MIME-ENTITY. A value that is not a string or an integer (an object such
;;;   as {"filename": …, "content": …}, an array, a number with a fraction,
;;;   true, false, null) → RPC-INVALID-PARAMS whose message is exactly
;;;     Param <name> must be a string or an integer; JSON-RPC carries no file params
;;;   (<name> the JSON key as sent). A string stays a string, so a handler's
;;;   COERCE-PARAM :file refuses it ("<field> must be a file"). Uploads go
;;;   through the htmx multipart route.
;;;   Keys (0.3.0, #2 #3), in this order: (1) the PARAMS shape, as above;
;;;   (2) more members than the codec's MAX-PARAMS (the transport's) →
;;;   HTMX-TOO-MANY-PARAMS; (3) each member in sorted name order, empty names
;;;   dropped, its value checked as above; (4) the method: unknown or a
;;;   :call-stream entry → RPC-METHOD-NOT-FOUND; (5) names map to keywords as
;;;   the codec maps them (FIND-SYMBOL, never INTERN; unmapped names kept
;;;   apart) and the entry's key set accepts them (handlers.lisp, Accepting a
;;;   request): refused → HTMX-UNKNOWN-PARAM (code -32602, message
;;;   "Unknown param <name>"). The call is (apply fn plist), no
;;;   :allow-other-keys, so a canvas with no parameters answers over JSON-RPC
;;;   too. *HTMX-REQUEST*'s message has those params and unmapped names.

(defparameter +stream-error-event+ "canvas-error"
  "SSE event name for an error after a stream opened.")

(defvar *htmx-request* nil
  "The HTMX-MESSAGE being handled, bound while a handler runs.")

(defvar *%app-context* nil
  "0.8.0 (#35): the :CONTEXT of the HTMX-APP calling HTMX-HANDLE-REQUEST, for
that call only. The primary method takes it into the message and re-binds NIL;
handlers read the message (HTMX-CONTEXT), never this.")

(defun htmx-context ()
  "The :CONTEXT of the app serving the current request, or NIL; NIL outside a
request (0.8.0, #35). File header, HTMX-APP."
  (let ((message *htmx-request*))
    (and message (htmx-message-context message))))

(defparameter +default-csp+
  "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'"
  "The canvas brief's Content-Security-Policy (cl-stack docs/capabilities/canvas.md
§ H4h-2), exactly: what :CSP T sends.")

(defparameter +default-token-name+ "canvas-token"
  "Default cookie name and one-time URL field of the token gate.")

(defclass htmx-transport (rpc-protocol:rpc-transport)
  ((codec :initarg :codec :reader htmx-transport-codec)
   (error-target :initarg :error-target :initform +error-fragment-target+
                 :reader htmx-transport-error-target)
   (error-swap :initarg :error-swap :initform +error-fragment-swap+
               :reader htmx-transport-error-swap)
   (csp :initarg :csp :initform nil :reader htmx-transport-csp
        :documentation "NIL or the Content-Security-Policy string (0.3.0, #4).")
   (token :initarg :token :initform nil :reader htmx-transport-token
          :documentation "NIL or the per-run token as an HTTP-PROTOCOL:SECRET (0.3.0, #4).")
   (token-name :initarg :token-name :initform +default-token-name+
               :reader htmx-transport-token-name
               :documentation "Cookie name and one-time URL field of the token gate.")
   (token-lifetime :initarg :token-lifetime :initform nil
                   :reader htmx-transport-token-lifetime
                   :documentation "NIL or the seconds the one-time URL is good for (0.12.0).")
   (on-token-replay :initarg :on-token-replay :initform nil
                    :reader htmx-transport-on-token-replay
                    :documentation "NIL or a function of no arguments, called when a
replayed token ended the session (0.12.0).")
   (sessions :initarg :sessions :initform nil :reader htmx-transport-sessions
             :documentation "NIL or the STACK-SESSION:SESSION-MANAGER of the transport's
apps (0.5.0, #19).")
   (trusted-origins :initarg :trusted-origins :initform nil
                    :reader htmx-transport-trusted-origins
                    :documentation "NIL, a list of origins whose unsafe requests are let
through, or T for any (0.9.0, #42).")
   (allowed-hosts :initarg :allowed-hosts :initform nil
                  :reader htmx-transport-allowed-hosts
                  :documentation "NIL, a list of host names, or :ANY (0.10.0, #45).")
   (stream-close-event :initarg :stream-close-event :initform nil
                       :reader htmx-transport-stream-close-event
                       :documentation "NIL or the event sent after a stream's error event
(0.6.0, #18)."))
  (:documentation "htmx server transport: an HTMX-CODEC, error-fragment placement, and
the app's CSP, token gate, cross-origin check and sessions. See the file header."))

;;; Option validation (0.3.0). Each returns the value to store or signals
;;; TYPE-ERROR (CHECK-TYPE, so STORE-VALUE is offered). File header,
;;; Content-Security-Policy and Token gate. The character classes are ASCII
;;; ranges on purpose: ALPHANUMERICP is true for "é".

(defun %token-char-p (char)
  "True for a character of [A-Za-z0-9_-]."
  (or (char<= #\a char #\z) (char<= #\A char #\Z) (char<= #\0 char #\9)
      (char= char #\_) (char= char #\-)))

(defun %policy-string-p (object)
  "True for a non-empty string holding no control character (code below 32, or 127)."
  (and (stringp object) (plusp (length object))
       (notany #'%file-control-char-p object)))

(defun %token-string-p (object)
  "True for a string, or an HTTP-PROTOCOL:SECRET wrapping one, of 32 to 512
characters of [A-Za-z0-9_-]."
  (let ((value (http-protocol:reveal object)))
    (and (stringp value) (<= 32 (length value) 512)
         (every #'%token-char-p value))))

(defun %token-name-p (object)
  "True for a non-empty string of [A-Za-z0-9_-]."
  (and (stringp object) (plusp (length object))
       (every #'%token-char-p object)))

(defun %url-without-fragment-p (object)
  "True for a string holding no #."
  (and (stringp object) (not (find #\# object))))

(defun %csp-option (csp)
  "CSP (NIL, T or a policy string) → NIL or the policy string; else TYPE-ERROR."
  (check-type csp (or null (eql t) (satisfies %policy-string-p))
              "NIL, T or a non-empty policy string with no control character")
  (if (eq csp t) +default-csp+ csp))

(defun %token-option (token)
  "TOKEN (NIL, a string or an HTTP-PROTOCOL:SECRET) → NIL or a SECRET; else TYPE-ERROR."
  ;; The datum of the TYPE-ERROR is what the caller passed: a SECRET prints redacted.
  (check-type token (or null (satisfies %token-string-p))
              "NIL, or a string or SECRET of 32 to 512 characters of [A-Za-z0-9_-]")
  (http-protocol:make-secret token))   ; NIL stays NIL, a SECRET comes back unchanged

(defun %token-name-option (token-name)
  "TOKEN-NAME → itself when it is a non-empty string of [A-Za-z0-9_-]; else TYPE-ERROR."
  (check-type token-name (satisfies %token-name-p) "a non-empty string of [A-Za-z0-9_-]")
  token-name)

(defun %transport-csp (csp)
  "0.3.0 contract: NIL and T need no validation; anything else goes to %CSP-OPTION."
  (cond ((null csp) nil)
        ((eq csp t) +default-csp+)
        (t (%csp-option csp))))

(defun %sessions-option (sessions)
  "SESSIONS (NIL, T or a STACK-SESSION:SESSION-MANAGER) → NIL or a manager; T
makes a fresh one with session-protocol's defaults. Else TYPE-ERROR. File
header, Sessions."
  (check-type sessions (or null (eql t) stack-session:session-manager)
              "NIL, T or a STACK-SESSION:SESSION-MANAGER")
  (if (eq sessions t)
      (stack-session:make-session-manager)
      sessions))

(defun %stream-close-event-option (name)
  "STREAM-CLOSE-EVENT (NIL or an SSE event name) → itself; else TYPE-ERROR."
  (check-type name (or null (satisfies %event-name-p)) "NIL or an event name of [A-Za-z0-9_.:-]")
  name)

(defun %trusted-origins-option (trusted-origins)
  "TRUSTED-ORIGINS (NIL, T or a list of origin strings) → itself, a list fresh;
else TYPE-ERROR. File header, Trusted origins."
  (check-type trusted-origins stack-middleware-cross-origin:trusted-origins
              "NIL, T or a list of origins, each scheme://host or scheme://host:port")
  (if (listp trusted-origins) (copy-list trusted-origins) t))

(defun %allowed-hosts-option (allowed-hosts)
  "ALLOWED-HOSTS (NIL, :ANY or a list of host names) → itself, a list fresh; else
TYPE-ERROR. File header, Allowed hosts."
  (check-type allowed-hosts stack-middleware-cross-origin:allowed-hosts
              "NIL, :ANY or a list of \"name\" / \"name:port\" strings")
  (if (listp allowed-hosts) (copy-list allowed-hosts) allowed-hosts))

(defmethod initialize-instance :after ((transport htmx-transport) &key)
  "Checks the options that need no conversion by the makers, for every way a
transport is made."
  (with-slots (trusted-origins allowed-hosts token-lifetime on-token-replay) transport
    (check-type token-lifetime (or null (real (0))) "NIL or a positive number of seconds")
    (check-type on-token-replay (or null function))
    (setf trusted-origins (%trusted-origins-option trusted-origins)
          allowed-hosts (%allowed-hosts-option allowed-hosts))))

(defun make-htmx-transport (&key (prefix "/") (max-body-bytes +default-max-body-bytes+)
                              (max-params +default-max-params+) trusted-proxies index
                              (error-target +error-fragment-target+)
                              (error-swap +error-fragment-swap+)
                              csp token (token-name +default-token-name+)
                              token-lifetime
                              on-token-replay
                              sessions trusted-origins allowed-hosts stream-close-event)
  "An HTMX-TRANSPORT. See the file header (MAKE-HTMX-TRANSPORT)."
  (make-instance 'htmx-transport
                 :codec (make-htmx-codec :prefix prefix :max-body-bytes max-body-bytes
                                         :max-params max-params
                                         :trusted-proxies trusted-proxies
                                         :index index)
                 :stream-close-event (%stream-close-event-option stream-close-event)
                 :error-target error-target
                 :error-swap error-swap
                 :csp (%transport-csp csp)
                 :token-lifetime
                 token-lifetime
                 :on-token-replay
                 on-token-replay
                 :token (and token (%token-option token))
                 :token-name (if (equal token-name +default-token-name+)
                                 token-name
                                 (%token-name-option token-name))
                 :trusted-origins trusted-origins
                 :allowed-hosts allowed-hosts
                 :sessions (%sessions-option sessions)))

(defun htmx-token-url (url token &key (token-name +default-token-name+))
  "URL with \"<token-name>=<token>\" appended: the one-time URL of the token gate.
See the file header (Token gate)."
  (check-type url (satisfies %url-without-fragment-p) "a URL string with no #")
  (check-type token (satisfies %token-string-p)
              "a string or SECRET of 32 to 512 characters of [A-Za-z0-9_-]")
  (check-type token-name (satisfies %token-name-p) "a non-empty string of [A-Za-z0-9_-]")
  (concatenate 'string url (if (find #\? url) "&" "?")
               token-name "=" (http-protocol:reveal token)))

(defun htmx-transport-prefix (transport)
  "The codec prefix."
  (htmx-codec-prefix (htmx-transport-codec transport)))

(defgeneric htmx-handle-request (transport handler stream-handler env)
  (:documentation "Clack response for ENV. See the file header."))

(defgeneric htmx-result-nodes (transport result)
  (:documentation "RESULT → fresh list of html-protocol nodes."))

(defgeneric htmx-full-page (transport nodes message)
  (:documentation "NODES for a GET without HX-Request → nodes or an html-document."))

(defgeneric htmx-condition-status (transport condition)
  (:documentation "HTTP status for CONDITION."))

(defgeneric htmx-error-response (transport condition)
  (:documentation "Clack response for CONDITION (status + error fragment + HX headers)."))

(defgeneric htmx-public-paths (transport)
  (:documentation "0.11.0 (#43): the paths another site's page may load with GET
(middleware-cross-origin, PUBLIC-PATHS), such as assets. Read when HTMX-APP makes
the app.")
  (:method ((transport htmx-transport)) '()))

;;; App wrapping (0.3.0, 0.5.0). File header, HTMX-APP, Content-Security-Policy,
;;; Token gate and Sessions. HTMX-APP composes four layers once, leaving out a
;;; layer that is off: CSP outermost (so the gate's 303 / 403 carry it too),
;;; then the gate, then the session layer (%SESSION-LAYER, session.lisp), then
;;; HTMX-HANDLE-REQUEST. With none in force the app is 0.2.1's closure itself.

(defun %forbidden (transport)
  "The gate's 403: the error fragment of HTMX-FORBIDDEN, echoing nothing."
  (htmx-error-response transport (make-condition 'htmx-forbidden)))

(defclass %htmx-gate (stack-middleware-token-gate:token-gate-handler)
  ((%htmx-gate-transport :initarg :htmx-gate-transport :reader %htmx-gate-transport))
  (:documentation "The token gate of an HTMX-APP (file header, Token gate): middleware-token-gate's
mixin with the transport's 403 and the app's request boundary."))

(defmethod stack-middleware-token-gate:token-gate-forbidden ((gate %htmx-gate) request decision)
  (declare (ignore request decision))
  (%forbidden (%htmx-gate-transport gate)))

(defmethod stack-middleware-token-gate:token-gate-replayed ((gate %htmx-gate) request)
  (declare (ignore request))
  (let ((function (htmx-transport-on-token-replay (%htmx-gate-transport gate))))
    (when function (funcall function))))

(defun %with-csp (response csp)
  "RESPONSE (a list or a Clack streaming function) with
(:content-security-policy CSP) as its last header; RESPONSE itself when CSP is NIL."
  ;; Never destructive: a response may be a literal (sse-backend-clack's 404),
  ;; so the header list is copied by APPEND and the body is shared as it is.
  (flet ((add (reply)
           (list* (first reply)
                  (append (second reply) (list :content-security-policy csp))
                  (cddr reply))))
    (cond ((null csp) response)
          ((functionp response)
           ;; Clack streaming: the (status headers) handed to the responder.
           (lambda (responder)
             (funcall response (lambda (reply) (funcall responder (add reply))))))
          ((consp response) (add response))
          (t response))))

(defun %handler-app (transport handler stream-handler context)
  "The innermost layer: 0.2.1's app. 0.8.0 (#35): CONTEXT for the message."
  (lambda (env)
    (let ((*%app-context* context))
      (htmx-handle-request transport handler stream-handler env))))

(defun %gate-layer (app transport token token-name)
  "APP behind the token gate when TOKEN is in force, else APP itself. Each call
makes its own gate (middleware-token-gate): a session secret from the CSPRNG
(no secrets backend → SECRETS-PROTOCOL:SECRETS-ERROR here, not at a login) and
an unused bootstrap."
  (if (null token)
      app
      (stack-middleware-clack:clack-app
       (stack-middleware:make-handler '(%htmx-gate stack-middleware-clack:clack-handler)
                                      :app app
                                      :token-gate-token token
                                      :token-gate-name token-name
                                      :token-gate-lifetime
                                      (htmx-transport-token-lifetime transport)
                                      :htmx-gate-transport transport))))

(defvar *%entry-csp* nil
  "Bound by the CSP layer to a fresh (NIL): HTMX-HANDLE-REQUEST stores the
request's entry :CSP in its car (0.6.0, #13).")

(defun %split-policy (policy)
  "POLICY → fresh ((directive source …) …), directive names downcased, in order."
  (loop for piece in (uiop:split-string policy :separator ";")
        for words = (remove "" (uiop:split-string piece :separator '(#\Space #\Tab))
                            :test #'string=)
        when words
          collect (cons (string-downcase (first words)) (rest words))))

(defun %entry-policy (base entry)
  "The policy of a response whose entry has :CSP ENTRY, with BASE the app's (NIL
or a string). File header, Entry options."
  (cond ((null entry) base)
        ((stringp entry) entry)
        ((null base) nil)                 ; nothing to widen
        (t
         (let ((directives (%split-policy base)))
           (loop for (key sources) on entry by #'cddr
                 for name = (string-downcase (symbol-name key))
                 for cell = (assoc name directives :test #'string=)
                 do (if cell
                        (setf (cdr cell)
                              (append (cdr cell)
                                      (remove-if (lambda (s) (member s (cdr cell) :test #'string=))
                                                 sources)))
                        ;; A new fetch directive starts from default-src, which
                        ;; it replaces for that kind of resource.
                        (let ((fallback (and (> (length name) 4)
                                             (string= "-src" name :start2 (- (length name) 4))
                                             (rest (assoc "default-src" directives
                                                          :test #'string=)))))
                          (setf directives
                                (append directives
                                        (list (cons name
                                                    (append fallback
                                                            (remove-if (lambda (s)
                                                                         (member s fallback
                                                                                 :test #'string=))
                                                                       sources)))))))))
           (format nil "~{~{~A~^ ~}~^; ~}" directives)))))

(defun %entry-csp-p (handler)
  "True when HANDLER is a table with some entry declaring :CSP."
  (and (typep handler 'htmx-handlers)
       (some #'%entry-csp (%handler-entries handler))
       t))

(defun %csp-layer (app csp &optional entry-csp-p)
  "APP with CSP added to every response when a policy is in force, else APP
itself. ENTRY-CSP-P (0.6.0, #13): some entry has its own :CSP, so each
response gets %ENTRY-POLICY."
  (cond (entry-csp-p
         (lambda (env)
           (let* ((box (list nil))
                  (response (let ((*%entry-csp* box)) (funcall app env))))
             (%with-csp response (%entry-policy csp (car box))))))
        ((null csp) app)
        (t (lambda (env)
             (%with-csp (funcall app env) csp)))))

(defun htmx-app (transport handler &key stream-handler
                                     (csp nil csp-p) (token nil token-p)
                                     (token-name nil token-name-p)
                                     (sessions nil sessions-p)
                                     (trusted-origins nil trusted-origins-p)
                                     (allowed-hosts nil allowed-hosts-p)
                                     context)
  "Clack app serving HANDLER / STREAM-HANDLER through TRANSPORT, with its CSP,
token gate, cross-origin check and sessions (CSP, TOKEN, TOKEN-NAME, SESSIONS,
TRUSTED-ORIGINS, ALLOWED-HOSTS override the transport's when supplied). See the
file header."
  (check-type transport htmx-transport)
  (check-type handler (or htmx-handlers function null))
  (check-type stream-handler (or function null))
  (let ((policy (if csp-p (%transport-csp csp) (htmx-transport-csp transport)))
        (bootstrap (if token-p
                       (and token (%token-option token))
                       (htmx-transport-token transport)))
        (name (if token-name-p
                  (%token-name-option token-name)
                  (htmx-transport-token-name transport)))
        (origins (if trusted-origins-p
                     (%trusted-origins-option trusted-origins)
                     (htmx-transport-trusted-origins transport)))
        (hosts (if allowed-hosts-p
                   (%allowed-hosts-option allowed-hosts)
                   (htmx-transport-allowed-hosts transport)))
        (manager (if sessions-p
                     (%sessions-option sessions)
                     (htmx-transport-sessions transport))))
    (%csp-layer (%gate-layer (%cross-origin-layer
                              (%session-layer (%handler-app transport handler stream-handler context)
                                              transport manager (and bootstrap name))
                              transport origins hosts)
                             transport bootstrap name)
                policy
                (%entry-csp-p handler))))

;;; ---------------------------------------------------------------------------
;;; Condition boundaries
;;;
;;; The app's contract is that no ERROR escapes it. That overrides the usual
;;; "no catch-all ERROR in library code" rule at exactly two sites: the request
;;; boundary (%WITH-ERROR-RESPONSE) and the stream boundary (%STREAM-BOUNDARY,
;;; inside the streaming writer, which runs after HTMX-HANDLE-REQUEST returned).
;;; Inner handlers win: a handler's own HANDLER-BIND / restarts (canvas
;;; COERCE-FORM's USE-VALUE) and the codec's translations run first. Warnings
;;; pass through.
;;; ---------------------------------------------------------------------------

(defparameter +fallback-error-fragment+ (%error-fragment "Internal server error")
  "Serialized once at load time, so the fallback cannot fail.")

(defun %fallback-error-response (transport)
  "500 response built without calling any extension method: the last resort when
HTMX-ERROR-RESPONSE itself fails."
  (list 500
        (list :content-type "text/html; charset=utf-8"
              :hx-retarget (htmx-transport-error-target transport)
              :hx-reswap (htmx-transport-error-swap transport))
        (list +fallback-error-fragment+)))

(defun %safe-error-response (transport condition)
  "(HTMX-ERROR-RESPONSE transport condition), or the fallback 500 when that signals.
Called from inside a HANDLER-BIND handler, where only outer handlers are active
(CLHS 9.1.4.1), so the error response needs its own guard."
  (handler-case (htmx-error-response transport condition)
    (error () (%fallback-error-response transport))))

(defmacro %with-error-response ((transport) &body body)
  "Run BODY; an ERROR not handled inside it becomes (HTMX-ERROR-RESPONSE transport c).
HANDLER-BIND, so the error response is built in the signaller's dynamic
environment (*HTMX-REQUEST*, a transport's specials), then unwinds."
  (let ((boundary (gensym "BOUNDARY")) (tx (gensym "TRANSPORT")))
    `(let ((,tx ,transport))
       (block ,boundary
         (handler-bind ((error (lambda (c)
                                 (return-from ,boundary (%safe-error-response ,tx c)))))
           ,@body)))))

;;; The gate under the request boundary: an ERROR inside the gate step → an
;;; error response, never NIL, so the gate fails closed. The boundary's value
;;; is this method's value; the gate's HANDLE :AROUND tests it in its own OR
;;; (not the inline (or (block … (handler-bind …)) …) shape ECL 26.5.5
;;; miscompiles, %RUN-CAPTURING-ERROR below).
(defmethod stack-middleware-token-gate:token-gate-answer :around ((gate %htmx-gate) request)
  (declare (ignore request))
  (%with-error-response ((%htmx-gate-transport gate))
    (call-next-method)))

;;; ---------------------------------------------------------------------------
;;; Request flow
;;; ---------------------------------------------------------------------------

;;; A table entry: 404, then 406, then its key set (%ENTRY-KEY-SET, derived
;;; again after a redefinition) accepts the message's params and unmapped names
;;; (%ACCEPT-PARAMS), all before the thunk is made, so a refused :call-stream
;;; request is a plain 400 and no stream opens. The thunk calls (apply fn
;;; params) / (apply fn stream params), never with :allow-other-keys (#3).
;;; 0.8.0 (#35): before this, the default HTMX-HANDLE-REQUEST stores the app's
;;; context (*%APP-CONTEXT*, bound by %HANDLER-APP for that call only, then
;;; re-bound NIL) in the message; every callee, the stream writer included,
;;; reads it from the message, never from a binding around the app call.
(defun %resolve-callee (handler stream-handler message)
  "→ (values thunk mode). THUNK takes no argument (:call-response, :notify) or
the event stream (:call-stream) and applies the callee's calling convention."
  (let ((name (htmx-message-method message))
        (params (htmx-message-params message))
        (streamp (eq (htmx-message-mode message) :call-stream)))
    (etypecase handler
      (htmx-handlers
       (let ((entry (%find-entry handler name)))
         (unless entry (%method-not-found name))
         (setf (slot-value message 'title) (%entry-title entry))
         (let ((fn (%entry-callee entry))
               (mode (%entry-mode entry)))
           (when (and (eq mode :call-stream) (not streamp))
             (error 'htmx-not-acceptable))
           (%accept-params (%entry-key-set entry) params (htmx-message-unmapped-names message))
           (if (eq mode :call-stream)
               (values (lambda (stream) (apply fn stream params)) mode)
               (values (lambda () (apply fn params)) mode)))))
      ((or function null)
       (let ((fn (if streamp stream-handler handler)))
         (unless fn (%method-not-found name))
         (if streamp
             (values (lambda (stream) (funcall fn :call-stream name params stream))
                     :call-stream)
             (values (lambda () (funcall fn name params)) :call-response)))))))

(defun %plain-get-p (message)
  "A GET without HX-Request: the browser wants a page."
  (and (eq (htmx-message-http-method message) :get)
       (not (getf (htmx-message-metadata message) :request))))

(defun %respond-call (transport thunk message)
  (let ((*htmx-request* message))
    (multiple-value-bind (result headers) (funcall thunk)
      (if (typep result 'htmx-download)
          ;; 0.6.0 (#12): a file, never HTML and never a full page.
          (%download-response result headers)
          (let ((nodes (htmx-result-nodes transport result)))
            (rpc-protocol:encode-response-using-codec
             (htmx-transport-codec transport)
             (if (%plain-get-p message) (htmx-full-page transport nodes message) nodes)
             :headers headers))))))

(defun %respond-notify (transport thunk message)
  (declare (ignore transport))
  (let ((*htmx-request* message))
    (multiple-value-bind (result headers) (funcall thunk)
      (declare (ignore result))
      (list 204 (%hx-header-plist headers) '()))))

;;; A separate, NOTINLINE function on purpose: ECL 26.5.5 miscompiles
;;; (let ((c (block b (handler-bind ((error (lambda (x) (return-from b x)))) …))))
;;;   (when c …))
;;; — after the non-local exit C is bound to the condition, but the WHEN test
;;; takes the NIL branch, so the error event was never written. Returning the
;;; condition from its own function avoids it.
(declaim (notinline %run-capturing-error))
(defun %run-capturing-error (thunk stream)
  "Call THUNK on STREAM. → the ERROR it did not handle (unwound), or NIL."
  (block run
    (handler-bind ((error (lambda (c) (return-from run c))))
      (funcall thunk stream)
      nil)))

(defun %stream-boundary (transport stream thunk)
  "Run THUNK on STREAM. An ERROR it does not handle becomes one
+STREAM-ERROR-EVENT+ event carrying HTMX-ERROR-RESPONSE's fragment (the second
contract boundary; the response is already open)."
  (let ((condition (%run-capturing-error thunk stream)))
    (when (and condition (not (rpc-protocol:rpc-stream-closed-p stream)))
      (handler-case
          (progn
            (rpc-protocol:rpc-send
             stream
             (stack-sse:make-sse-event
              :event +stream-error-event+
              :data (format nil "~{~A~}" (third (%safe-error-response transport condition)))))
            ;; 0.6.0 (#18): then the live region's close event, so the
            ;; browser's EventSource stops instead of reconnecting.
            (let ((close (htmx-transport-stream-close-event transport)))
              (when close
                (rpc-protocol:rpc-send stream (stack-sse:make-sse-event :event close
                                                                        :data "")))))
        ;; The peer may be gone: nothing escapes the writer.
        (error () nil)))))

(defun %respond-stream (transport thunk message env)
  "text/event-stream response through sse-backend-clack. The writer runs later,
under the server (or CALL-SSE-APP), so it re-binds *HTMX-REQUEST* and has its
own condition boundary."
  (funcall (sse-backend-clack:make-sse-stream-app
            (lambda (env)
              (declare (ignore env))
              (lambda (out)
                (let* ((*htmx-request* message)
                       (stream (make-htmx-event-stream out :method (htmx-message-method message)
                                                           :transport transport)))
                  (%stream-boundary transport stream thunk)
                  (rpc-protocol:rpc-close stream)))))
           env))

(defun %entry-preflight (codec handler env)
  "0.6.0 (#13), before anything is decoded: the entry ENV names in a HANDLER
table stores its :CSP for the CSP layer, and refuses an HTTP method outside
its :METHODS (HTMX-METHOD-NOT-ALLOWED, Allow those methods)."
  (when (typep handler 'htmx-handlers)
    (let* ((name (%env-method-name codec env))
           (entry (and name (%find-entry handler name))))
      (when entry
        (when *%entry-csp*
          (setf (car *%entry-csp*) (%entry-csp entry)))
        (let ((methods (%entry-methods entry))
              (http-method (getf env :request-method)))
          (when (and methods
                     (member http-method '(:get :post))
                     (not (member http-method methods)))
            (error 'htmx-method-not-allowed
                   :allow methods
                   :message (format nil "Method not allowed (~{~A~^ or ~})" methods))))))))

(defmethod htmx-handle-request ((transport htmx-transport) handler stream-handler env)
  (let ((context *%app-context*)
        (*%app-context* nil))            ; taken: nothing below inherits it
    (%with-error-response (transport)
      (%entry-preflight (htmx-transport-codec transport) handler env)
      (let ((message (rpc-protocol:decode-message-using-codec
                      (htmx-transport-codec transport) env)))
        ;; 0.8.0 (#35): the message carries the app's context from here on.
        (setf (slot-value message 'context) context)
        (multiple-value-bind (thunk mode) (%resolve-callee handler stream-handler message)
          (ecase mode
            (:call-response (%respond-call transport thunk message))
            (:notify (%respond-notify transport thunk message))
            (:call-stream (%respond-stream transport thunk message env))))))))

(defmethod htmx-result-nodes ((transport t) result)
  (%plain-nodes result))

(defmethod htmx-full-page ((transport htmx-transport) nodes message)
  (declare (ignore message))
  nodes)

(defmethod htmx-condition-status ((transport htmx-transport) condition)
  (declare (ignore condition))
  500)

(defmethod htmx-condition-status ((transport htmx-transport) (condition htmx-error))
  (htmx-error-status condition))

(defmethod htmx-condition-status ((transport htmx-transport)
                                  (condition rpc-protocol:rpc-method-not-found))
  404)

(defmethod htmx-condition-status ((transport htmx-transport)
                                  (condition rpc-protocol:rpc-invalid-params))
  422)

(defmethod htmx-error-response ((transport htmx-transport) condition)
  (rpc-protocol:encode-error-response-using-codec
   (htmx-transport-codec transport)
   (htmx-condition-status transport condition)
   (princ-to-string condition)
   :target (htmx-transport-error-target transport)
   :swap (htmx-transport-error-swap transport)))

(defmethod htmx-error-response ((transport htmx-transport) (condition htmx-method-not-allowed))
  (destructuring-bind (status headers body) (call-next-method)
    (list status
          (append headers
                  (list :allow (format nil "~{~A~^, ~}" (htmx-method-not-allowed-allow condition))))
          body)))

;;; ---------------------------------------------------------------------------
;;; Event stream
;;; ---------------------------------------------------------------------------

(defclass htmx-event-stream (rpc-protocol:rpc-stream)
  ((output :initarg :output :reader htmx-event-stream-output
           :documentation "Character output stream of the event-stream response.")
   (owner :initarg :owner :initform nil :reader htmx-event-stream-owner
          :documentation "The HTMX-TRANSPORT (for HTMX-RESULT-NODES), or NIL."))
  (:default-initargs :mode :call-stream :transport nil :method nil)
  (:documentation "Server side of a :call-stream: RPC-SEND writes one SSE event."))

(defun make-htmx-event-stream (output &key method transport)
  "An HTMX-EVENT-STREAM writing to the character stream OUTPUT."
  (make-instance 'htmx-event-stream :output output :owner transport
                                    :transport transport :method method))

(defun %event-name-char-p (char)
  (or (char<= #\a char #\z) (char<= #\A char #\Z) (char<= #\0 char #\9)
      (member char '(#\_ #\. #\: #\-))))

(defun %event-name-p (name)
  "True for a string matching [A-Za-z0-9_.:-]+."
  (and (stringp name) (plusp (length name)) (every #'%event-name-char-p name)))

(defun %event-name (name)
  "NAME when it matches [A-Za-z0-9_.:-]+, else HTMX-ERROR."
  (unless (%event-name-p name)
    (error 'htmx-error :message (format nil "Refused SSE event name ~S" name)))
  name)

(defun %no-newline (value)
  "VALUE, else HTMX-ERROR when it holds CR or LF: an id or retry refused as
an event name is (sse-protocol 0.1.6 refuses them too, with SSE-ERROR)."
  (when (and value (find-if (lambda (c) (member c '(#\Return #\Linefeed))) (princ-to-string value)))
    (error 'htmx-error :message (format nil "Refused SSE field ~S" value)))
  value)

(defmethod rpc-protocol:backend-rpc-send ((stream htmx-event-stream) message &key)
  ;; Data and comment go as they are: sse-protocol 0.1.6 splits them at
  ;; CR LF, CR and LF (sse-protocol#10, rpc-backend-htmx#31).
  (let ((event
          (etypecase message
            (stack-sse:sse-event
             ;; A copy: the caller's event is never mutated.
             (let ((type (stack-sse:sse-event-type message)))
               (stack-sse:make-sse-event
                :event (and type (%event-name type))
                :data (or (stack-sse:sse-event-data message) "")
                :id (%no-newline (stack-sse:sse-event-id message))
                :retry (%no-newline (stack-sse:sse-event-retry message))
                :comment (stack-sse:sse-event-comment message))))
            (cons
             (stack-sse:make-sse-event
              :event (%event-name (car message))
              :data (%html-string
                     (htmx-result-nodes (htmx-event-stream-owner stream)
                                        (cdr message))))))))
    (stack-sse:write-sse-event (htmx-event-stream-output stream) event :flush t)
    message))

(defun htmx-stream-keepalive (stream)
  "Write one sse-protocol keepalive on STREAM and flush."
  (stack-sse:write-sse-keepalive (htmx-event-stream-output stream) :style :comment :flush t)
  stream)

;;; ---------------------------------------------------------------------------
;;; Serve, JSON-RPC parity
;;; ---------------------------------------------------------------------------

(defmethod rpc-protocol:backend-rpc-serve
    ((transport htmx-transport) handler &key (host "127.0.0.1") (port 8080)
                                          (backend http-server-protocol:*http-server-backend*)
                                          stream-handler)
  (http-server-protocol:serve (htmx-app transport handler :stream-handler stream-handler)
                              :host host :port port :backend backend))

(defmethod rpc-protocol:backend-rpc-serve-stream
    ((transport htmx-transport) handler &key (host "127.0.0.1") (port 8080)
                                          (backend http-server-protocol:*http-server-backend*))
  (http-server-protocol:serve (htmx-app transport nil :stream-handler handler)
                              :host host :port port :backend backend))

(defun %json-param-value (key value)
  "One JSON-RPC param VALUE under the JSON KEY → string; file params have no
JSON-RPC form (file header)."
  (typecase value
    (string value)
    (integer (format nil "~D" value))
    (t (error 'rpc-protocol:rpc-invalid-params
              :message (format nil "Param ~A must be a string or an integer; JSON-RPC carries no file params"
                               key)))))

;;; JSONRPC-HANDLER follows the header's Keys order: %JSON-PAIRS does (1) the
;;; shape, (2) the member cap and (3) the sorted, checked members; then (4) the
;;; method; then (5) the names through the codec's own %PARAMS-PLIST
;;; (FIND-SYMBOL, unmapped names kept apart) and the entry's key set.
(defun %json-pairs (params limit)
  "JSON-RPC PARAMS (NIL, an empty vector or an object) → ((name . string) …) in
sorted name order, empty names dropped; more than LIMIT members →
HTMX-TOO-MANY-PARAMS. File header, JSONRPC-HANDLER, Keys (1)–(3)."
  (cond ((null params) '())
        ((and (vectorp params) (not (stringp params)) (zerop (length params))) '())
        ((hash-table-p params)
         (let ((names '()))
           (maphash (lambda (k v) (declare (ignore v)) (push k names)) params)
           (unless (every #'stringp names)
             (error 'rpc-protocol:rpc-invalid-params :message "Param names must be strings"))
           (when (> (hash-table-count params) limit)
             (error 'htmx-too-many-params :limit limit))
           ;; Sorted: hash-table order never reaches the handler.
           (loop for name in (sort names #'string<)
                 unless (zerop (length name))
                   collect (cons name (%json-param-value name (gethash name params))))))
        (t (error 'rpc-protocol:rpc-invalid-params
                  :message "Params must be an object of strings or integers"))))

(defun jsonrpc-handler (transport handlers &key context)
  "JSON-RPC handler over the same HANDLERS table. See the file header."
  (check-type transport htmx-transport)
  (check-type handlers htmx-handlers)
  (let ((limit (htmx-codec-max-params (htmx-transport-codec transport))))
    (lambda (method params)
      (let* ((pairs (%json-pairs params limit))
             (entry (%find-entry handlers method)))
        (when (or (null entry) (eq (%entry-mode entry) :call-stream))
          (%method-not-found method))
        (multiple-value-bind (plist unmapped) (%params-plist pairs)
          (%accept-params (%entry-key-set entry) plist unmapped)
          (let ((*htmx-request* (make-instance 'htmx-message :method method :params plist
                                                             :unmapped-names unmapped
                                                             :mode :call-response
                                                             :http-method :post
                                                             :context context)))
            (multiple-value-bind (result headers) (apply (%entry-callee entry) plist)
              (when (and (typep result 'htmx-download) (not (eq (%entry-mode entry) :notify)))
                (error 'htmx-error :message "A download has no JSON-RPC form"))
              (if (eq (%entry-mode entry) :notify)
                  ""
                  (format nil "~{~A~}"
                          (third (rpc-protocol:encode-response-using-codec
                                  (htmx-transport-codec transport)
                                  (htmx-result-nodes transport result)
                                  :headers headers)))))))))))
