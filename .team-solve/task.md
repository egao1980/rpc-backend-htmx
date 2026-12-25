---
system: rpc-backend-htmx
test-system: rpc-backend-htmx/tests
---

# rpc-backend-htmx#35: a per-app context for handlers

https://github.com/egao1980/rpc-backend-htmx/issues/35

A dynamic binding made around an app call is not visible in a `:call-stream`
handler: the stream writer runs after the app function has returned. So a
handler has no per-app context it can read in every mode, and
ui-backend-webview keeps a global transport-to-backend table.

Contract (sealed tests: `tests/app-context-test.lisp`):

## API

- `(htmx-app transport handler &key stream-handler csp token token-name sessions context)`:
  new `:context`, any object, default NIL. Not type-checked, never copied.
- `(jsonrpc-handler transport handlers &key context)`: same `:context`, default NIL.
- `(htmx-context)` (new export): the context of the app serving the current
  request; NIL when the app has none, and NIL outside a request
  (`*htmx-request*` NIL), as `htmx-session` does.
- `(htmx-message-context message)` (new export): reader on `htmx-message`;
  `(htmx-context)` is `(htmx-message-context *htmx-request*)` during a request.

## Locked decisions

1. The context belongs to the app (one `htmx-app` / `jsonrpc-handler` call),
   not to the transport or the handler table: no `make-htmx-transport :context`.
   Two apps over one transport and one table each see their own context.
2. Readable from handlers of every mode: `:call-response`, `:notify`, a plain
   GET (full page), `:call-stream` (in the stream writer, after the app
   returned), function handlers and stream-handlers, JSON-RPC (call and notify).
3. It travels with the request (the message), not with a binding around the
   app call: a stream handler sees it after that binding is gone.
4. Visible behind the session layer and the token gate.
5. The same object (EQ) on every request of an app.
6. Version 0.8.0 (minor: new API), README section, file-header rules in
   `src/server.lisp` (HTMX-APP, Request flow) and the message slot doc in
   `src/codec.lisp`. No change to other behaviour; all existing tests stay green.

Out of scope (left on the issue): `canvas:sse-swap` with a comma list of events
(canvas-protocol), handler entries as global symbols.
