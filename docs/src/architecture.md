# Architecture

```text
Interface   contracts and value types (Request, Response, RequestContext, traits)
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

## Module Structure

```
Ciro.jl
├── Interface   → Request/Response, RequestContext, Stream, telemetry, abstract traits
├── Router      → trie routing with typed parameters
├── Runtime     → single dispatch pipeline + AsyncExecutor
├── HTTP        → connection state machine, serialization, AbstractIO seam
├── Backend     → io_uring primitives (UringIO) + SocketsIO adapter
└── Core        → Server, worker/event loop, connection handling
```

## Testing

```bash
(cd lib && make)   # required for the io_uring backend
julia --project=. -e 'using Pkg; Pkg.test()'
```

The test suite includes Aqua, JET, and wire-level acceptance tests that start
real servers for both backends. The `julia` blocks in the README (except the
installation and server-start examples) are also executed by the tests.

## Status and Limitations

- io_uring is Linux-only and needs the native library; `backend=:auto` falls
  back to Sockets elsewhere. The Sockets backend uses one accept loop (ignores
  `nworkers`) and blocking writes without a send timeout.
- SIGTERM cannot be intercepted by Julia code; stop with `stop!` or SIGINT.
- HTTP/1.1 only; no TLS or HTTP/2 (terminate TLS at a reverse proxy).
- Streaming and SSE require `AsyncExecutor` and hold one worker per open
  stream. Request views are valid only during the handler; use `copy(ctx)` to
  retain them.
- Async handlers have no cancellation or per-handler timeout in 0.1.0:
  `stop_executor!` drains queued jobs with `503` but does not wait for running
  handlers, and `stream_timeout_ms` only bounds streaming responses. Enforce
  timeouts inside handlers for external calls.
