# Ciro.jl

An HTTP/1.1 server framework for Julia with two I/O backends: an io_uring
backend for Linux and a portable Sockets backend that runs anywhere Julia
does. It is built for REST APIs and model serving, where handlers can be slow
and responses are often streamed.

[![Build Status](https://github.com/AbrJA/Ciro.jl/workflows/CI/badge.svg)](https://github.com/AbrJA/Ciro.jl/actions)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](#license)
[![Julia 1.10+](https://img.shields.io/badge/Julia-1.10%2B-9558B2.svg)](#requirements)

## Features

- **io_uring backend** (Linux): one ring per Julia thread, thread-per-core,
  `SO_REUSEPORT`, completion-based reads and writes.
- **Portable Sockets backend**: blocking sockets with one task per connection
  and no native dependencies. `backend=:auto` (the default) picks io_uring on
  Linux when the native library is present and Sockets everywhere else.
- **One request pipeline**: both servers and the transport-free `Application`
  call `Runtime.dispatch`, so the test surface and the served path stay the
  same.
- **Zero-copy request views**: method, target, headers and body point into the
  connection buffer. Handlers copy what they need to keep.
- **Async executor**: slow handlers run on a bounded worker pool, with
  automatic copy-on-escape and `503` shedding when the queue is full.
- **Streaming and Server-Sent Events**: chunked responses with per-chunk
  backpressure; a disconnected client releases its worker.
- **Telemetry**: `ServerMetrics` counters, `AccessLog`, and an
  `AbstractTelemetry` interface for custom metrics or tracing.
- **HTTP/1.1 checks and limits**: header/body/idle timeouts, body and
  connection caps, rejection of obs-fold, duplicate `Content-Length` and
  CL+TE, `Expect: 100-continue`, `Host` validation, absolute-form targets,
  `OPTIONS *`, `HEAD`/`204`/`304` handling, and `501` for unimplemented
  methods.
- **Graceful shutdown**: `stop!` (or SIGINT) stops accepting, flushes in-flight
  writes, closes idle connections, and drains within `shutdown_timeout`.
- **Trie router**: typed parameters, groups, wildcards, and `405` with `Allow`.

## Requirements

- Julia 1.10 or newer.
- For the io_uring backend: Linux 5.19+, liburing headers, and a C compiler.
- The Sockets backend has no native dependencies and is selected automatically
  on Windows and macOS (`backend=:auto`).

```bash
# Ubuntu/Debian
sudo apt install liburing-dev
```

## Installation

```julia
using Pkg
Pkg.add(url="https://github.com/AbrJA/Ciro.jl")
```

To use the io_uring backend, build the native library (not needed on
Windows/macOS, where `backend=:auto` uses the Sockets backend):

```bash
cd lib && make
```

## Quick Start

```julia
using Ciro

router = Trie()
get!(router, "/health", ctx -> json("""{"status":"healthy"}"""))
post!(router, "/predict", ctx -> json("""{"prediction":0.42}"""))

# backend=:auto uses io_uring on Linux when lib/ciro.so is built and the
# Sockets backend elsewhere.
server = Server(; router, port=8080)
start!(server)
```

### Playground example

[`examples/playground`](examples/playground) is a small app that exercises the
library end to end: routing, typed params, SSE and chunked streaming, async
and sync executors, per-route limits, telemetry, and admin endpoints. See
[`examples/README.md`](examples/README.md) for details.

```bash
julia --project=. --threads=8 examples/playground/server.jl
# async executor  http://localhost:8080
# sync executor   http://localhost:8081   (same routes; shows blocking)
```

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
    header_timeout_ms = 5_000,
    body_timeout_ms   = 30_000,
    idle_timeout_ms   = 60_000,
    max_connections   = 1024,
    shutdown_timeout  = 5.0,          # seconds
)
```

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
    qp = queryparams(ctx)
    ct = header(ctx, "Content-Type")
    data  = body(ctx)
    bytes = rawbody(ctx)
    json("{\"id\":$(param(ctx, Int, :id))}")
end)

text("Hello")
html("<h1>Hi</h1>")
json("""{"ok":true}""")
redirect("/login")
fail(404, "Not Found")
```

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

`body(ctx)` and `rawbody(ctx)` already return owned copies; retain one if the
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
run in parallel.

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
#  status_4xx = 0, status_5xx = 0, exceptions = 0, bytes_in = 0, bytes_out = 0)

Server(; router, telemetry=AccessLog())        # one line per response to stderr
Server(; router, telemetry=AccessLog(devnull)) # or any IO
# 2026-09-26T07:13:25.123 "GET /hello?x=1" 200 123 0.532ms
```

`AccessLog` lines contain the request target, status, response bytes, and
elapsed time (for streams, until the end of the body). Implement
`AbstractTelemetry` (`telemetry_request!`, `telemetry_response!`,
`telemetry_read!`, `telemetry_exception!`) to report to another system. The
default `NullTelemetry` compiles away.

### Middleware

Middleware is a callable struct that wraps a handler:

```julia
using Ciro

struct WithAuth{H}
    handler :: H
    token   :: String
end

function (m::WithAuth)(ctx::Context)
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

## Architecture

```text
Interface   contracts and value types (Request/Response/Context, traits)
    ↑
Router      trie matching, params, groups, HEAD/405
    ↑
Runtime     the one pipeline: dispatch → executor → catcher
    ↑
HTTP        transport-agnostic state machine: incremental parse, framing,
            limits, timeouts, pipelining, response queueing
    ↑
Backend     AbstractIO adapters: UringIO (io_uring) and SocketsIO
    ↑
Core        Server: config + runtime state, workers, accept, drain
```

The HTTP layer talks to a backend only through the `AbstractIO` interface, and
both adapters run the same wire acceptance suite.

## Testing

```bash
(cd lib && make)   # required for the io_uring backend
julia --project=. -e 'using Pkg; Pkg.test()'
```

The test suite includes Aqua, JET, and wire-level acceptance tests that start
real servers for both backends. The `julia` blocks in this README (except the
ones that start a server) are also executed by the tests.

## Status and Limitations

- io_uring is Linux-only. `backend=:auto` (the default) uses io_uring on Linux
  when `lib/ciro.so` is present and the Sockets backend elsewhere; force one
  with `backend=:uring` or `backend=:sockets`. The Sockets backend uses a
  single accept loop (ignores `nworkers`), blocking writes without a send
  timeout, and resolves IP literals or hostnames (preferring IPv4).
- SIGTERM cannot be intercepted by Julia code (the runtime swallows it). Stop
  with `stop!` from another task or SIGINT (`docker stop --signal=SIGINT`,
  systemd `KillSignal=SIGINT`).
- HTTP/1.1 only; no TLS or HTTP/2 in the core (terminate TLS at a reverse
  proxy).
- Route parameters are zero-allocation on the served path (ranges into the
  request path, resolved by `param`; use `copy(ctx)` to retain). The public
  `route` helper returns owned strings. Streaming and SSE require
  `AsyncExecutor` and hold one worker per open stream.
- The io_uring backend is currently built from source with `make -C lib`;
  prebuilt JLL artifacts are in progress.

## License

MIT — see [LICENSE](LICENSE).
