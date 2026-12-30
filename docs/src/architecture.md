# Architecture

```text
Interface   contracts and value types (Request, Response, RequestContext, traits)
    ↑
Backend     io_uring native FFI (Engine, Connection, pools), ABI-checked, lazy
    ↑
Router      trie matching, params, groups, HEAD/405
    ↑
Runtime     the one pipeline: dispatch → executor → catcher
    ↑
HTTP        transport-agnostic state machine: incremental parse, framing,
            limits, timeouts, pipelining, response queueing/streaming
    ↑
Core        Server: config + runtime state, UringIO/SocketsIO adapters,
            event loops, accept, drain
```

The strict include order is documented in `src/Ciro.jl`
(`Interface → Backend → Router → Runtime → HTTP → Core`). The HTTP layer talks
to an adapter only through the `AbstractIO` interface, and both `UringIO` and
`SocketsIO` run the same wire acceptance suite. `Backend` loads even when no
native library is available; on Linux it resolves `CIRO_LIB_PATH` first,
otherwise `Ciro_jll.libciro`, and elsewhere uses none (`:auto` falls back to
`:sockets`).

## Module Structure

```
Ciro.jl
├── Interface   → Request/Response, RequestContext, Stream, telemetry, abstract traits
├── Backend     → io_uring engine/connection primitives, buffer/connection pools
├── Router      → trie routing with typed parameters
├── Runtime     → single dispatch pipeline + AsyncExecutor
├── HTTP        → connection state machine, serialization, AbstractIO seam
├── Core        → Server, UringIO/SocketsIO adapters, event loop, drain
```

## Concurrency model

- One `UringIO` per event-loop worker. Its ring, pools, connection tables and
  reply queue are owned by that worker; engine tasks are pinned to a Julia
  thread with `Threads.@threads :static` (`nworkers <= Threads.nthreads()`),
  so state is never shared across threads except the explicit channels.
- `AsyncExecutor` runs handlers on a bounded set of worker tasks. Requests cross
  the boundary as a compact owned snapshot (one byte copy of the head/body plus
  views and route-param ranges; `copy(ctx)` still materializes plain strings);
  `AsyncJob` tracks the concrete handler type, and handler/catcher execution is
  pinned to the world age captured at `start!` (redefinition requires
  `stop!`/`start!`; per-request reply callbacks use `Base.invokelatest` because
  callers may create them after workers start). Replies/stream chunks come back
  through a bounded per-engine queue (capacity `max_pending + workers + margin`)
  and are delivered on the event-loop thread with a connection generation
  check.
  Synchronous replies (early 404/405/501 and shed responses) are delivered
  inline on the loop thread instead of entering the queue.
- Streaming is backpressured per chunk: the worker blocks on an `ack` channel
  until the event loop flushes (or fails) the chunk.
- Shutdown drains in-flight writes/streams until `shutdown_timeout`, then
  retires remaining connections and closes the reply queue to unblock workers.
  On fatal engine errors the `on_close(engine)` hook quiesces wakes, exits the
  ring before freeing connection buffers, finalizes active connections and
  frees pooled native `conn_t` objects.

## Native ABI

`Backend.__init__` resolves the native library once with strict precedence:
`CIRO_LIB_PATH` (`:env`, no fallback when invalid), else `Ciro_jll.libciro` on
Linux (`:jll`), else none (`:none`, Sockets). It opens the selected library with
`Libdl.dlopen`, resolves all symbols once via `dlsym` into a cached function
pointer table, and only publishes them if `ciro_abi_version()` matches the
Julia-side `_EXPECTED_ABI_VERSION` (1); otherwise it closes the handle, warns on
Linux and `:auto` uses Sockets. No artifact path is baked into precompile
caches and the io_uring hot path performs no symbol lookup. `Ciro_jll` is
versioned independently from Ciro.jl; its major tracks native ABI compatibility
(first public ABI is 1, `Ciro_jll` v1.0.0). Changing C signatures or layout
assumptions requires bumping the version in `lib/ciro.c` and
`src/Backend/Backend.jl`. Buffers passed to `queue_write!` must stay alive
until their write CQE (`GC.@preserve` plus pending-write ownership); never
release a pooled buffer before the final completion.

## Testing and measurement

```bash
make -C lib                         # optional: test local C changes
CIRO_LIB_PATH="$PWD/lib/ciro.so" JULIA_NUM_THREADS=4 \
  julia --project=. -e 'using Pkg; Pkg.test()'
julia --project=. -e 'using Pkg; Pkg.test()'  # Linux uses Ciro_jll by default
julia --project=. benchmarks/alloc_bench.jl   # strict allocation budgets
julia --project=. benchmarks/e2e_bench.jl     # informational latency/throughput
julia --project=. benchmarks/soak.jl --backend=uring --duration=60
```

The test suite includes Aqua, JET, wire-level acceptance tests that start real
servers for both backends, and a deterministic fuzz/property suite
(`test/fuzz_test.jl`; scale it with `CIRO_FUZZ_ITERS`/`CIRO_FUZZ_SEED`). The
`julia` blocks in the README (except the installation and server-start
examples) are also executed by the tests. Local baselines and methodology live
in `docs/BENCHMARKS.md`; the scheduled CI workflow runs extended fuzz and
mixed-traffic soak against both backends.

## Status and Limitations

- io_uring is Linux-only; `backend=:auto` falls back to Sockets elsewhere. The
  Sockets backend uses one `@async` accept loop (ignores `nworkers`) and bounds
  ordinary response writes with `write_timeout_ms`.
- The Linux native library is distributed via `Ciro_jll` (v1.0.0+0, ABI 1);
  `CIRO_LIB_PATH` explicitly overrides it for local/debug builds. Other
  platforms use Sockets and do not load a native library.
- AOT/`--trim` is not supported or tested in 0.1.0; the package relies on
  normal Julia compilation/precompilation. A `juliac --trim=unsafe-warn` spike
  reports unresolved dynamic calls (`Endpoint` construction,
  `RouteResult.handler/params::Any`, error-path `repr`/show and trim-safe
  native-loading/error formatting) and its binary fails at runtime. Making
  this work requires a compiled/static router path and trim-safe error/loading
  paths (`Ciro_jll` already provides the Linux artifact).
- Handler/catcher code is pinned to the world age at `start!`: redefine a
  handler and `stop!`/`start!` to activate it. Per-request reply callbacks
  remain latest-world via `Base.invokelatest`; dynamic router fields
  (`RouteResult.handler/params::Any`) remain for router generality.
- SIGTERM cannot be intercepted by Julia code; stop with `stop!` or SIGINT.
- HTTP/1.1 only; no TLS or HTTP/2 (terminate TLS at a reverse proxy).
- Streaming and SSE require `AsyncExecutor` and hold one worker per open
  stream. Request views are valid only during the handler; use `copy(ctx)` to
  retain them.
- Async handlers have no cancellation or per-handler timeout in 0.1.0:
  `stop_executor!` drains queued jobs with `503` but does not wait for running
  handlers, and `stream_timeout_ms` only bounds streaming responses. Enforce
  timeouts inside handlers for external calls.
- On Linux io_uring, `TCP_NODELAY` is enabled lazily on the first keep-alive
  request (`io_keepalive!`); `Connection: close` one-shots avoid the per-accept
  `setsockopt`.
- Worker→loop notifications use a per-engine `eventfd(EFD_NONBLOCK|CLOEXEC)`
  with an armed `IORING_OP_READ` (8-byte wake), a `wake_pending` coalescing
  flag and explicit SQE rearm; `WAKE` has a dedicated completion sentinel (not
  C_NULL, which means timeout in `wait_completion`). `timeout_ms=5` remains for
  deadline sweeps.
- Early rejections (`400`/`413`/`431`) drain unambiguous body framing before
  closing: `Content-Length` is counted, valid chunked bodies are decoded and
  discarded until the terminal chunk (or `body_timeout_ms`), including bytes
  already buffered after the head. Malformed/conflicting framing closes
  immediately.
- The portable Sockets adapter uses `Base.wait_readnb`/`readbytes!` for its
  reusable read path. It is a single event loop, so a write blocked on a slow
  reader still occupies the loop until `write_timeout_ms` (default 30 s, 0
  disables) shuts the socket down.
- `write_timeout_ms` applies to ordinary response writes on both backends;
  streaming/SSE responses use only `stream_timeout_ms` (0 disables) in 0.1.0.
