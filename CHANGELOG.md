# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and this project
adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- Native ABI handshake: `ciro_abi_version()` in `lib/ciro.c` is checked by
  `Backend.__init__`; a missing/mismatched library disables `:uring` with a
  clear warning and `:auto` falls back to `:sockets`.
- Native io_uring distribution via `Ciro_jll` v1.0.0+0 (Linux, first public ABI
  version 1). `Backend.__init__` resolves `CIRO_LIB_PATH` (explicit override,
  no silent fallback), else `Ciro_jll.libciro` on Linux, else none (`:none`,
  Sockets); it dlopens and resolves all native symbols once into a cached
  function-pointer table, ABI-checks version 1, and closes the handle on
  failure. No path is frozen at precompile time and the hot path has no symbol
  lookup. `Ciro.jl` requires `[compat] Ciro_jll = "1"`; Linux CI covers both a
  `jll-linux` job without local build and source-build jobs with
  `CIRO_LIB_PATH`.
- Versioned design standard and benchmark baselines (`docs/DESIGN_LESSONS.md`,
  `docs/BENCHMARKS.md`, `benchmarks/`); internal gap/plan notes stay local and
  ignored. `.gitignore` tracks the harness while keeping build and scratch
  artifacts out.
- the-benchmarker/web-frameworks v2 reference app in
  `benchmarks/web_frameworks/` (`server.jl`, `Project.toml`, `deps.jl`,
  `config.yaml`, `README.md`) and the `test/scenario_test.jl` contract suite
  covering all six routes on both `:sockets` and `:uring`; `SHA` is a test
  extra. `main()` warms the route handlers, JSON, and multipart code before
  listening so the first contract request does not time out on JIT
  compilation, and `config.yaml` requests `--security-opt seccomp=unconfined`
  for io_uring inside Docker.
- `parse_content_type` splits parameters outside quoted strings and unescapes
  quoted values using shared `_split_quoted`/`_unquote_header_value` helpers.
- `benchmarks/e2e_bench.jl`: self-contained keep-alive benchmark reporting
  throughput, p50/p95/p99 and errors (informational, not a CI gate).
- Strict end-to-end allocation budgets in `benchmarks/alloc_bench.jl`
  (`pipeline static` / `pipeline param`).
- CI gates for allocation budgets, docs build, a single-thread test job and an
  informational benchmark job; Linux CI asserts that the native backend is
  active instead of silently skipped.
- Deterministic fuzz/property suite (`test/fuzz_test.jl`): HTTP state-machine
  chunk-split invariance, randomized valid/malformed request bytes, multipart
  randomized forms/mutations, and frozen-vs-generic router parity. Iteration
  count/seed are configurable via `CIRO_FUZZ_ITERS`/`CIRO_FUZZ_SEED`.
- `benchmarks/soak.jl` mixed-traffic soak (keep-alive, close, CL/chunked POST,
  streams, async, early rejections, partial headers and peer RSTs) with
  `/status`, RSS and fd checks; scheduled/extended fuzz workflow in
  `.github/workflows/soak.yml`.

### Changed

- io_uring engine tasks are pinned to one Julia thread each with
  `Threads.@threads :static`; `run_eventloop_threaded!` rejects
  `nworkers > Threads.nthreads()`.
- Worker→loop reply queue (`UringIO.replies`) is bounded
  (`max_pending + workers + 64`); synchronous early/shed replies are delivered
  inline on the loop thread and the queue is closed/drained on shutdown.
- `ServerMetrics` counters are sharded per thread (snapshot sums shards) to
  avoid global atomic contention per request.
- `AsyncJob` is parametric over context/catcher/reply and handler types with a
  function barrier in the async worker. Handler/catcher execution is pinned to
  the world age captured at `start!`; redefining handler methods requires
  `stop!`/`start!`. Per-request reply callbacks remain invoked via
  `Base.invokelatest` because callers may create them after workers start.
- `SocketsIO` reuses a per-connection read buffer and a sweep snapshot scratch
  (no `readavailable`/`collect` allocations in the socket loop); `AccessLog`
  reuses lock-protected path and line buffers and emits each line with one
  `write` call.
- `ServerRuntime` pads `running` and `conn_count` onto separate cache lines;
  the global connection admission counter stays global to preserve the exact
  server-wide `max_connections` cap.
- `json_body`, `parse_multipart(req/ctx)`, and `parse_urlencoded(ctx)` parse
  the request body view directly without an intermediate `raw_body` copy.
- `with_cookie` validates cookie names, values, and attributes (RFC 6265) and
  `cookies` unquotes DQUOTE-wrapped values.
- `docs/DESIGN_LESSONS.md` resynced with the current API and gates;
  `docs/PROBLEMAS_PENDIENTES.md` and `docs/INFRA_BLOCKED_FEATURES.md` marked
  historical; README and architecture docs document threading, ABI, benchmark
  and AOT/`--trim` status.

### Fixed

- Streaming heads enforce the 205 zero-length rule like regular responses
  (`Content-Length: 0`, non-zero `Content-Length` rejected), and an unused
  local in async job execution was removed.
- Wire tests lock rejection of request field-value CTLs other than HTAB and
  chunked trailer handling (pipelined request after a trailer, incomplete
  trailer section).
- Data race in the cached HTTP `Date` header: publication now uses atomic
  acquire/release fields instead of an unsynchronised `Ref{String}`.
- Buffers passed to `queue_write!` are explicitly kept alive with
  `GC.@preserve` (alongside pending-write ownership) until their CQE.
- `Methods.from_string` now matches the exact method token (`GEX`, `POSX`,
  etc. are `UNKNOWN`/501 instead of being misread as GET/POST).
- Request targets are validated as origin-form, absolute-form, `*`, or
  CONNECT authority-form; response/stream header values reject all control
  characters (RFC 9110 field-value) at construction and again at
  serialization; `methods.allow_header` uses a precomputed table.
- Unsynchronized response serialization failures (e.g., mismatched
  `Content-Length`), throwing catchers/loggers and per-connection errors are
  contained as `500`/connection close instead of killing an event loop or
  worker; `AsyncExecutor` workers survive catcher failures and keep pending
  accounting consistent across `stop!`/`start!` with an in-flight handler.
- Chunked request bodies on a reused keep-alive connection could lose their
  body after the first request because the `ChunkedDecoder` state was not
  reset; every new chunked request now resets the decoder before feeding the
  body (found by the fuzz/soak harness; regression tests in fuzz and async
  wire acceptance).
- Early `413` on an oversized `Content-Length` drains the declared body before
  closing (bounded by `body_timeout`), avoiding RST mid-upload; handler/stream
  `Connection: close` headers are honored.
- Early rejections on chunked bodies and parsed-head `400`/`431` responses
  drain the declared `Content-Length` or valid chunked framing (decoding and
  discarding, including bytes already buffered) before closing, bounded by
  `body_timeout_ms`; malformed or conflicting framing closes immediately.
- Wildcard `GET` routes auto-generate `HEAD` like static/param routes; invalid
  route parameter types/names fail at registration; `text`/`html`/`fail`/
  `redirect` accept any `AbstractString`; SSE event/id/comment values reject
  CR/LF/NUL injection.
- Oversized uring response buffers are no longer retained by `BufferPool`;
  connection sweeps/drain reuse scratch snapshots; `io_uring_submit` errors are
  surfaced; pool release is guarded against duplicate finalization.
- `_validate_headers` is re-run before serializing responses, so a mutated
  mutable header vector cannot inject CRLF on the wire.
- io_uring worker→loop wakeup: per-engine `eventfd(EFD_NONBLOCK|CLOEXEC)` with
  an armed `IORING_OP_READ`, a coalescing `wake_pending` flag, a
  dedicated `WAKE` completion sentinel and explicit SQE rearm. Async replies
  and stream chunks no longer wait for the 5 ms completion-wait timeout when
  the loop is otherwise idle; `io_post!`/`_UringSink` centralize all outbound
  messages.
- Async request boundary uses a compact owned snapshot (`_async_request_context`:
  one byte copy + header/target views into it, Trie params kept as ranges)
  instead of materializing every method/target/header/body string. Async
  keep-alive throughput +11–30% and CPU/request −15–20% in external tests;
  `copy(ctx)` public behavior is unchanged.
- `benchmarks/ciro_bench.jl` supports `CIRO_EXECUTOR=sync|async` and
  `benchmarks/http_loadgen.rs` replaces the close-only helper with close and
  keep-alive modes for request-path profiling.
- Lazy `TCP_NODELAY`: the uring adapter no longer issues `setsockopt` on every
  accepted socket; it enables `TCP_NODELAY` on the first keep-alive request
  (`io_keepalive!`), so `Connection: close` one-shots skip the syscall
  (~4–6% less server CPU per connection) while keep-alive behavior is
  unchanged.
- Close-mode profiling artifacts: `CIRO_WORKERS` in `ciro_bench.jl`,
  `benchmarks/http_loadgen.rs` (minimal Rust HTTP/1.1 close/keep-alive load
  generator) and fair CPU-pinning results in `docs/BENCHMARKS.md` (the earlier
  khttp close lead was a pinning/thread-count artifact; equal-core throughput
  is parity).
- Fatal engine cleanup: `run_eventloop_threaded!` accepts an optional 4-tuple
  factory `on_close(engine)` hook; the uring adapter stops wake syscalls, exits
  the ring first (cancelling pending SQEs), then finalizes active connections
  (fds, pending buffers, `conn_t`) and frees pooled native connections so a
  fatal loop error does not leak resources.
- Handler execution no longer inherits the header/body phase deadline: the
  deadline is cleared while dispatch runs and replaced by the write deadline
  once a response is queued (a slow sync handler on `:sockets` could otherwise
  be retired by `header_timeout_ms` while yielding in `sleep`).
- `write_timeout_ms` (default `30_000`, `0` disables): ordinary response
  writes now get a write-phase deadline on both backends (fixing the stale
  header/body deadline during `:writing`); the Sockets adapter marks the write
  in flight before yielding and aborts a wedged write via socket `shutdown`
  on timeout. Streaming/SSE remains governed only by `stream_timeout_ms`.

### Known limitations

- `Ciro_jll` currently publishes Linux artifacts only; Windows and macOS use the
  portable Sockets backend.
- AOT/`--trim` is not supported or tested in 0.1.0. A Julia 1.13 `juliac
  --trim=unsafe-warn` spike currently reports unresolved dynamic calls
  (`Endpoint` construction, `RouteResult.handler/params::Any`, `repr`/show on
  error paths, trim-safe native-loading error formatting) and its binary fails
  at runtime; a compiled/static router and trim-safe error/loading paths are
  prerequisites (`Ciro_jll` provides the Linux artifact).
- Handler/catcher code runs in the world age captured at `start!`: redefine a
  handler and call `stop!`/`start!` to activate it (per-request reply callbacks
  are still invoked in the latest world).
- Early rejections without unambiguous framing (partial oversized headers or
  malformed `Content-Length`/`Transfer-Encoding`) close immediately.
