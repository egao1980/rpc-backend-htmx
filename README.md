# rpc-backend-htmx

htmx requests as rpc-protocol calls (slice H4h-1b): hx-get / hx-post → `:call-response`, HX-Trigger with no swap → `:notify`, the htmx SSE extension → `:call-stream` (one HTML fragment per SSE event). A canvas function is a method named `<PACKAGE>::<NAME>` in the path; the handler table is the allowlist.

- `rpc-backend-htmx` — `htmx-codec` (Clack env ↔ message, fragment ↔ response, `HX-*` headers as metadata, bounded request bodies), `htmx-transport` / `htmx-app` (Clack app via `backend-rpc-serve` / `backend-rpc-serve-stream` on http-server-protocol), `htmx-client` (in-process browser stand-in, also an rpc-protocol transport), `jsonrpc-handler` (the same handlers over JSON-RPC).
- `rpc-backend-htmx/canvas` — canvas-protocol's resolver GF (`htmx-resolver`), canvas `render`, full `page` for plain GETs (optionally loading `canvas-keys.js`), the asset route.

Uploads (0.2.0): a multipart part with a filename reaches the handler as its mime-protocol entity (several under one name: a list), ready for canvas-protocol's `coerce-param :file`; an empty file input is a missing param. `htmx-request … :http-method :post :encoding :multipart` sends file values `(:filename "a.svg" :content octets :content-type "image/svg+xml")` as raw binary parts. JSON-RPC carries no file params.

0.2.1 requires mime-protocol 0.3.1: a part's `name` and `filename` reach the handler as a browser writes them, raw UTF-8 (`Ünïcödé — 楽譜.svg`), a backslash kept, `%22 %0D %0A` read as `"` CR LF (mime-protocol#14).

0.3.0:

- Request keys (#2): names map to keywords with `find-symbol`, never `intern`, so a client cannot grow the KEYWORD package. Each handler accepts its key set, from its lambda list or a declared `:params` (`(people :params (:sort :page))`, `:params t` for any); a param it does not take is a 400 (`htmx-unknown-param`). At most `:max-params` fields per request (default 1000; 413).
- Zero-arg canvases (#3): `(defun dashboard () …)` is called with no arguments; params sent to it are a 400. A lambda list the server cannot call (a required or `&optional` parameter) is an `htmx-error` when the table is built.
- CSP and token gate (#4): `:csp` on `make-htmx-transport`, `make-canvas-htmx-transport` and `htmx-app` adds `Content-Security-Policy` to every response, streams and assets included (the canvas transport sends the brief's policy by default; the core is opt-in). `:token` gates the app: `htmx-token-url` gives a one-time URL whose single-use bootstrap token is exchanged for a separate, freshly generated session secret (secrets-protocol CSPRNG) in an HttpOnly, SameSite=Strict cookie; a used token, or any request without that cookie, is a 403. The secret comes from secrets-protocol's built-in CSPRNG, or a loaded backend (e.g. crypto-backend-ironclad).

0.4.0 (canvas-protocol#15, requires canvas-protocol 0.3.0): the asset route serves an app's own assets registered with `canvas:define-asset` / `canvas:register-asset` (names with `/`, e.g. `vendor/kit/kit.wasm`), with their content type (`application/wasm` for `.wasm`) and exact bytes, without a copy per request. `make-canvas-htmx-transport :page-scripts` picks the scripts per full page: rules `(selection . scripts)`, the selection `t` (every page) or a list of handler names as for `:page-keys`, the scripts `canvas:page :scripts` entries (`"app/main.js"`, `("vendor/kit/kit.mjs" :module t)`):

```lisp
(hc:make-canvas-htmx-transport
 :page-scripts '((t "app/main.js")
                 ((editor) ("vendor/kit/kit.mjs" :module t) "app/editor.js")))
```

The scripts are same-origin, so the default CSP holds; a WASM toolkit that compiles its module needs `'wasm-unsafe-eval'` in `script-src` (pass `:csp` a policy string).

0.5.0 (slice S1 of [session.md](https://github.com/egao1980/cl-stack/blob/main/docs/capabilities/session.md); #19, #15): visitor sessions and request context. The rules are in `src/session.lisp`, `src/server.lisp` (Sessions), `src/codec.lisp` (Client address) and `src/client.lisp` (Cookie jar); the S1 tests are the spec.

| Feature | API | State |
|---------|-----|-------|
| Sessions (#19) | `:sessions` on `make-htmx-transport`, `make-canvas-htmx-transport`, `htmx-app`: `nil` (default, off), `t` (an in-memory store per transport), or a session-protocol `session-manager`. Built with session-protocol/middleware's `session-handler` on middleware-protocol, inside the token gate; the CSP header stays outermost and last | implemented |
| Handler access | `(htmx-context)` (0.8.0, #35: the app's `:context`, every mode), `(htmx-session)`, `(htmx-session-value key &optional default)` and its `setf`, `(htmx-session-regenerate)`, `(htmx-session-end)`; a `:call-stream` handler reads the session (committed at the stream's head), a write there is session-protocol's `session-write-error` | implemented |
| Cross-origin check | an unsafe request from another origin (Sec-Fetch-Site, then Origin against Host, as Go's `CrossOriginProtection`) is a 403 (`htmx-cross-origin`) before any session or body; until 0.8.0 only with sessions on, since 0.9.0 in every app. 0.10.0: a `Host` that is not the server's is a 403 too (`htmx-host-not-allowed`, `:allowed-hosts`). 0.11.0: also a GET from another origin that is not a navigation | implemented |
| Client address (#15) | `htmx-message-client-address`: `:remote-addr`, or with `:trusted-proxies` (addresses and CIDR networks, ip-protocol) the right-most untrusted `X-Forwarded-For` hop; spoofed headers ignored otherwise | implemented |
| `Last-Event-ID` (#15) | `:last-event-id` in the message metadata, for a reconnecting `:call-stream` | implemented |
| Test client | `make-htmx-client :cookies t` (a cookie jar: Set-Cookie in, Cookie out, per client), `:remote-addr`; `htmx-client-cookies`, `htmx-client-cookie` | implemented |

```lisp
(hc:make-canvas-htmx-transport
 :sessions (stack-session:make-session-manager :idle-ttl 3600)
 :trusted-proxies '("10.0.0.0/8"))

(defun wizard-step (&key answer)
  (push answer (h:htmx-session-value "answers"))
  (canvas:el :p nil (format nil "~D answers" (length (h:htmx-session-value "answers")))))
```

Sessions need no backend loaded (0.7.2, #36): secrets-protocol 0.4.0 makes ids with its built-in OS CSPRNG and json-protocol 0.17.0 stores the record with its built-in JSON backend. A loaded backend (crypto-backend-ironclad, json-backend-jzon) is used when present.

0.6.1: the cross-origin rule (#21) and the token gate (#10) are policy-protocol policies; behaviour unchanged, and each decision names the rule that refused a request. New deps: `policy-protocol` 0.4.1, `logic-protocol` + `logic-backend-datalog` 0.5.0.

0.7.0 (#20): the token gate is [middleware-token-gate](https://github.com/egao1980/middleware-token-gate)'s `token-gate-handler` mixin, with this app's 403 and request boundary; same rules, same responses. The CSP stays the app's own layer, because each entry may set its own policy (0.6.0, #13). New dep: `middleware-token-gate` 0.1.0.

0.7.2: sessions and the token gate need no backend loaded (#36; secrets-protocol 0.4.0, json-protocol 0.17.0). SSE data and comments go to sse-protocol 0.1.6 as they are, its encoder splits them at CR LF, CR and LF (#31); an id or retry with CR or LF is still an `htmx-error`.

0.8.0 (#35): a per-app context. `(htmx-app transport handler :context object)` and `(jsonrpc-handler transport handlers :context object)` take any object (default `nil`, not checked, not copied). Every handler of that app reads it with `(htmx-context)`, or `(htmx-message-context h:*htmx-request*)`: `:call-response`, `:notify`, a plain GET, function handlers, JSON-RPC, and a `:call-stream` writer after the app returned. It travels on the message, so it needs no global table and no binding around the app. Two apps over one transport and one table each see their own; behind sessions and the token gate too. `nil` outside a request.

```lisp
(defvar *app* (h:htmx-app transport handlers :context backend))

(defun progress (stream &key)              ; a :call-stream entry
  (let ((backend (h:htmx-context)))        ; still BACKEND here
    (rpc-protocol:rpc-send stream (cons "row" (status-of backend)))))
```

0.11.0 (#43, security): **a GET from another page no longer runs a handler.**

- A GET or HEAD that a browser sends for another origin and that is not a navigation (`Sec-Fetch-Mode` present, not `navigate`) is a 403 (`htmx-cross-origin`): `<img src="http://127.0.0.1:8080/canvas/APP::DELETE-IT?id=1">`, a script's `fetch`. Links, `window.open`, the canvas assets and requests without `Sec-Fetch` headers pass as before. The rule is middleware-cross-origin 0.2.0.
- `:notify` entries take POST only. `hx-get` to one is a 405; use `hx-post`, or declare `:methods (:get :post)`.
- `htmx-public-paths` (generic, on the transport) lists the paths other sites may load. The canvas transport gives its asset prefix.
- **Still open to a link, a GET form and an `<iframe>`**: they are navigations. Give every `:call-response` handler that changes something `:methods (:post)`:

```lisp
(h:make-htmx-handlers 'dashboard '(delete-it :methods (:post)))
```

0.12.1 (#50): Miser, CCL and ABCL report a handler's lambda list, so its `&key` parameters are accepted there without `:params` (on ABCL a compiled closure is not reported and still needs it).

0.12.0: `:token-lifetime` (seconds) and `:on-token-replay` (a function) on both transports, for a one-time URL that others can read before the browser uses it (a browser opener's arguments are in the process list). The URL is refused after the lifetime. Its second use without the session cookie ends the session and calls the function once, so an app can close its open streams. Without a lifetime nothing changes. Needs `middleware-token-gate` 0.2.0.

0.10.0 (#45, security): **a name that is not the server's is refused** (403, `htmx-host-not-allowed`), GET too. Until 0.9.0 an app without a token answered any `Host`: a page whose name was made to resolve to 127.0.0.1 (DNS rebinding) is same-origin for the browser, so it could run every handler and read the answers. The token gate stopped it.

- By default a request from this machine must ask for `localhost`, `127.0.0.1` or `[::1]`; a request from another machine is not checked.
- `:allowed-hosts` on `make-htmx-transport`, `make-canvas-htmx-transport` and `htmx-app`: a list such as `("app.example")`, then every request must ask for one of these or a loopback name. `:any` turns the check off.
- **Breaking behind a proxy on the same machine** that passes the public `Host` on: list that name.
- The rules moved to [middleware-cross-origin](https://github.com/egao1980/middleware-cross-origin); the cross-origin behaviour of 0.9.0 is unchanged.

0.9.0 (#42, security): **every app refuses a POST from another origin**, with `:sessions` and `:token` or without. Until 0.8.0 the check ran only with sessions on, so:

- the default app (no sessions, no token) ran a handler for a form posted by any web page the user visited, on a loopback address too;
- behind the token gate, a page on another port of the same host or on a sibling subdomain could do the same: `SameSite=Strict` stops other sites, and those are the same site.

The answer is a 403 (`htmx-cross-origin`). Requests with neither `Sec-Fetch-Site` nor `Origin` (curl, scripts) pass as before; only the token gate stops those.

`:trusted-origins` on `make-htmx-transport`, `make-canvas-htmx-transport` and `htmx-app` lets other origins post: a list such as `("https://app.example" "http://localhost:3000")`. List the public origin when a reverse proxy rewrites `Host`. `t` turns the check off.

0.6.0: request and response options.

| Feature | API | State |
|---------|-----|-------|
| Index route (#14) | `:index` (a handler symbol or `"PKG::NAME"`) on `make-htmx-transport`, `make-canvas-htmx-transport`, `make-htmx-codec`: a GET for exactly the prefix calls it, the query string as params | implemented |
| Downloads (#12) | a `:call-response` handler returns `(make-htmx-download octets :content-type … :filename … :cache-control …)`: 200, the octets, `Content-Disposition: attachment` through mime-protocol (`filename*` when not ASCII), `Cache-Control: no-store` by default; never a full page; CSP and token gate as usual | implemented |
| Per-entry options (#13) | handler entries take `:methods (:post)` (the default of a `:notify` entry since 0.11.0; else 405 with `Allow`, before anything is decoded), `:title "…"` (canvas full page), `:csp` (a policy string, or `(:script-src ("'wasm-unsafe-eval'"))` added to the app's policy for that entry's responses only) | implemented |
| Stream close event (#18) | `:stream-close-event "done"` on both transports: after a stream's `canvas-error` event the server sends that event too, so a live region with `sse-close "done"` stops reconnecting | implemented |
| Asset validators (#17) | the canvas asset route sends `ETag` (the asset's SHA-256), answers `If-None-Match` with 304 and `HEAD` with headers only; `:asset-cache-control` sets `Cache-Control`. No `Range` yet | implemented |
| Query decoding (#27) | query strings and urlencoded bodies go through http-server-protocol `query-params`; quri stays only for raw splitting in the token gate and the test client's URL parsing | implemented |

```lisp
(h:make-htmx-handlers
 '(create-job :methods (:post))
 '(editor :title "Editor" :csp (:script-src ("'wasm-unsafe-eval'")))
 'export-csv)                           ; returns (h:make-htmx-download …)
```

Design: [cl-stack/docs/capabilities/canvas.md](https://github.com/egao1980/cl-stack/blob/main/docs/capabilities/canvas.md) § H4h-1b and H4h-2. 0.2.0 implements #5 (uploads) and #6 (page keys, `make-canvas-htmx-transport :page-keys`); 0.3.0 #2, #3 and #4; 0.4.0 canvas-protocol#15 (app assets, page scripts); 0.5.0 #19 and #15; 0.6.0 #12, #13, #14, #17, #18, #27. The exact rules are the file headers in `src/`.

```sh
cl-repo test --system rpc-backend-htmx
```

## License

MIT — see [LICENSE](LICENSE).
