# Guide

See the [project README](https://github.com/AbrJA/Ciro.jl#readme) for
requirements, installation, and a quick start. This guide covers configuration,
routing, request/response helpers, streaming, observability, and lifecycle
hooks.

## Configuration and Limits

`Server` validates its configuration at construction, so configuration errors
show up when the server is created:

```julia
router = Trie()
server = Server(;
    router,
    backend           = :auto,        # :auto, :uring (Linux), or :sockets
    host              = "0.0.0.0",
    port              = 8080,
    backlog           = 8192,
    max_body_size     = 1_048_576,    # bytes
    max_header_bytes  = 65_536,
    max_headers       = 64,
    header_timeout_ms = 5_000,
    body_timeout_ms   = 30_000,
    idle_timeout_ms   = 60_000,
    stream_timeout_ms = 0,            # max stream duration; 0 disables
    write_timeout_ms  = 30_000,       # normal response write deadline; 0 disables
    max_connections   = 1024,
    shutdown_timeout  = 5.0,          # seconds
)
```

`write_timeout_ms` bounds ordinary (non-streaming) response writes on both
backends: a client that stops reading is disconnected once a response write
cannot complete in time. Streaming/SSE responses are governed only by
`stream_timeout_ms` (0 = disabled) in 0.1.0.

### Per-route limits

Body size and body timeout can be overridden for a single route. Body limits
are checked from the framing headers before the body is read, so an oversized
upload is rejected with `413` immediately:

```julia
router = Trie()
upload_handler = ctx -> text("uploaded")
report_handler = ctx -> text("report")

post!(router, "/upload", upload_handler; limits=RouteLimits(max_body_size=8_000_000))
get!(router, "/report", report_handler; limits=RouteLimits(body_timeout_ms=120_000))
```

Routes without limits inherit the server configuration; `-1` means inherit.

## Routing

```julia
router = Trie()
handler = ctx -> text("ok")

get!(router,     "/path", handler)
post!(router,    "/path", handler)
put!(router,     "/path", handler)
delete!(router,  "/path", handler)
patch!(router,   "/path", handler)
head!(router,    "/path", handler)
options!(router, "/path", handler)
```

### Typed parameters, wildcards and groups

```julia
router = Trie()

get!(router, "/models/:name",       ctx -> text(param(ctx, :name)))
get!(router, "/users/:id::Int",     ctx -> text("id=$(param(ctx, Int, :id))"))
get!(router, "/scores/:n::Float64", ctx -> text("n=$(param(ctx, Float64, :n))"))
get!(router, "/files/*",            ctx -> text("serving: $(path(ctx))"))

group!(router, "/api/v1") do g
    get!(g,  "/models",      ctx -> text("models"))
    post!(g, "/predict/:id", ctx -> text("predicted $(param(ctx, :id))"))
end
```

### Request and response helpers

```julia
router = Trie()

get!(router, "/echo/:id::Int", ctx -> begin
    p  = path(ctx)
    q  = query(ctx)
    qp = query_params(ctx)
    pairs = query_pairs(ctx)       # decoded, duplicates preserved
    ct = header(ctx, "Content-Type")
    data  = body(ctx)
    bytes = raw_body(ctx)
    form  = parse_multipart(ctx)   # MultipartForm; parts have name/filename/data
    fields = parse_urlencoded(ctx)
    cookie(ctx, "session", "guest")
    json("{\"id\":$(param(ctx, Int, :id))}")
end)

text("Hello")
html("<h1>Hi</h1>")
json("""{"ok":true}""")
redirect("/login")
fail(404, "Not Found")
with_cookie(text("ok"), "session", "abc"; http_only=true, same_site="Lax")
headers(text("Hello"))             # owned Vector{Pair{String,String}}
```

`percent_decode(s; plus=false)` decodes `%HH` escapes;
`parse_content_type(value)` returns `(media_type, params)` with quoted values
unquoted and semicolons inside quotes preserved. `parse_multipart` validates
the boundary, preserves part order and duplicate names, keeps binary part
bodies exact, maps `filename=""` to `nothing`, and rejects malformed framing
with `ArgumentError`. `query_params` returns a `Dict` (last duplicate wins)
built from `query_pairs`. `with_cookie` validates names, values, and attributes
against RFC 6265, and `cookies` unquotes DQUOTE-wrapped values.

### JSON

`json(body)` writes an already-serialized JSON `String` or `Vector{UInt8}`.
Loading JSON.jl activates the optional extension, which adds `json(value)` for
automatic serialization and `json_body(ctx)` for parsing:

```julia
using Ciro, JSON

router = Trie()
get!(router, "/health", ctx -> json((status = "healthy",)))
post!(router, "/echo", ctx -> json(json_body(ctx)))
```

Without JSON.jl, use `json("""{"ok":true}""")` directly or pass an encoder:
`json(value, JSON.json)`.

### Strict validation and media types

Validation-heavy endpoints should check the media type before parsing the body
and return `415` for unsupported types and `400` for malformed input:

```julia
using Ciro, JSON

function is_json_media(media)
    (media == "application/json" || media == "text/x-json" ||
     media == "application/jsonrequest") && return true
    return endswith(media, "+json")
end

post!(router, "/deserialization", ctx -> begin
    media, _ = parse_content_type(content_type(ctx))
    is_json_media(media) || return fail(415, "Unsupported Media Type")
    isempty(query_pairs(ctx)) || return fail(400, "Bad Request")
    doc = try
        json_body(ctx)
    catch
        return fail(400, "Bad Request")
    end
    return json(doc)
end)
```

Path parameters are raw path segments: call `percent_decode(param(ctx, :id))`
before validating them. `parse_multipart(ctx)` validates the boundary and maps
`filename=""` to `nothing`; select uploaded file parts explicitly. A complete
the-benchmarker/web-frameworks v2 reference app lives in
`benchmarks/web_frameworks/`.

### Zero-copy views and retention

Handlers receive views into the connection buffer: `ctx.request.path`,
`ctx.request.headers` and the body are valid only until the handler returns,
because the buffer is reused for the next request. Use `copy(ctx)` to keep a
request past that point:

```julia
using Ciro

function log_request(req)
    @info "request" method=req.method target=req.target
end

router = Trie()
get!(router, "/audit", ctx -> begin
    saved = copy(ctx)           # owned request and params
    @async log_request(saved.request)
    text("ok")
end)
```

`body(ctx)` and `raw_body(ctx)` already return owned copies; retain one if the
request must outlive the handler.

### Async handlers

With an `AsyncExecutor`, slow handlers run on a bounded worker pool instead of
occupying the event loop. Requests are copied across the worker boundary, and
overload is answered with `503 Service Unavailable` and `Retry-After`:

```julia
using Ciro

router = Trie()
get!(router, "/slow", ctx -> (sleep(1); text("done")))

server = Server(; router,
                executor = AsyncExecutor(worker_threads=4, max_pending=256))
start!(server; nworkers=2)
```

Run Julia with more threads than event-loop workers (for example
`julia --threads=6` for `nworkers=2` and `worker_threads=4`) so handlers can
run in parallel. io_uring engine workers are pinned one per Julia thread, so
`nworkers` must not exceed `Threads.nthreads()`; the default (`nworkers=0`)
uses one engine per thread and reduces it automatically when `AsyncExecutor`
is active.

Handlers run to completion: there is no handler cancellation or per-handler
timeout in 0.1.0. `stop_executor!` drains queued jobs with `503` but does not
wait for running handlers, and `stream_timeout_ms` only bounds streaming
responses. Enforce timeouts inside handlers for external calls.

Handler and catcher code runs in the world age captured at `start!`. Redefining
a handler method while a server is running does not affect that server; call
`stop!` and `start!` again to pick up newly defined methods. Per-request reply
callbacks are not subject to this restriction.

### Streaming and Server-Sent Events

A streaming body runs on an async worker; each write is flushed with
backpressure. `close(w)` ends the response early, and the stream ends when the
body returns:

```julia
using Ciro

router = Trie()

get!(router, "/ticks", ctx -> stream() do w
    for i in 1:10
        println(w, "tick ", i)
        sleep(0.5)
    end
end)                                  # Transfer-Encoding: chunked

get!(router, "/events", ctx -> sse() do send
    send("connected"; event="open")
    for i in 1:3
        send("tick $i"; event="heartbeat")
        sleep(1)
    end
end)                                  # Content-Type: text/event-stream

server = Server(; router, executor = AsyncExecutor())
```

Streaming requires `AsyncExecutor`; returning a `Stream` from a synchronous
handler is a `500`. If the client disconnects, the next write throws
`StreamClosedError` and the worker is released. Supplying a `Content-Length`
header sends the body raw instead of chunked.

### Metrics and access logs

```julia
using Ciro

router = Trie()
get!(router, "/hello", ctx -> text("hello"))

metrics = ServerMetrics()
server = Server(; router, telemetry=metrics)
metrics_snapshot(metrics)
# (requests = 0, responses = 0, status_1xx = 0, status_2xx = 0, status_3xx = 0,
#  status_4xx = 0, status_5xx = 0, exceptions = 0, bytes_in = 0, bytes_out = 0,
#  active_connections = 0, pending = 0, shed = 0)

Server(; router, telemetry=AccessLog())        # one line per response to stderr
Server(; router, telemetry=AccessLog(devnull)) # or any IO
# 2026-09-26T07:13:25.123 "GET /hello?x=1" 200 123 0.532ms
```

`AccessLog` lines contain the escaped request target, status, response bytes,
and elapsed time (for streams, until the end of the body); quotes, backslashes
and control/non-ASCII bytes are escaped so one response is one log line. Each
line is assembled in a reusable buffer and emitted with one `write` call under
an internal lock.
Implement `AbstractTelemetry` (`telemetry_request!`, `telemetry_response!`,
`telemetry_read!`, `telemetry_exception!`, `telemetry_connection!`,
`telemetry_pending!`, `telemetry_shed!`) to report to another system. The
default `NullTelemetry` compiles away.

Handler exceptions go to the server logger through `DefaultCatcher(logger)`
(wired automatically from `Server(; logger=...)`); `NullLogger` keeps them
silent, and a custom `AbstractCatcher` replaces the behavior.

### Server status and lifecycle hooks

```julia
using Ciro

router = Trie()
get!(router, "/hello", ctx -> text("hello"))

server = Server(;
    router,
    on_start = s -> @info("server starting", port = s.config.port),
    on_stop  = s -> @info("server stopped"),
)
# start!(server) in one task, then from another:
# isrunning(server)       -> true
# server_status(server)   -> (running=true, connections=0, pending=0, shed=0,
#                             max_connections=1024)
# stop!(server)
```

`on_start(server)` runs before the event loops start; `on_stop(server)` runs in
the shutdown `finally` path after the executor stops. Errors in `on_stop` are
logged without masking shutdown; `on_start` errors are logged and rethrown.

### Middleware

Middleware is a callable struct that wraps a handler:

```julia
using Ciro

struct WithAuth{H}
    handler :: H
    token   :: String
end

function (m::WithAuth)(ctx::RequestContext)
    header(ctx, "Authorization") == "Bearer $(m.token)" || return fail(401, "Unauthorized")
    return m.handler(ctx)
end

router = Trie()
admin = WithAuth(ctx -> text("admin"), "secret")
get!(router, "/admin", admin)
```

`with_header(response, "X-Service" => "api")` returns a new response with an
extra header without mutating the original; `headers` are immutable tuples on
builder responses (`text`, `html`, `json`, `fail`, `redirect`).
