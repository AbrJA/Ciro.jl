# Ciro.jl

An HTTP/1.1 server framework for Julia with two I/O backends: io_uring on
Linux and a portable Sockets backend that runs anywhere Julia does. It is built
for REST APIs and model serving, where handlers can be slow and responses are
often streamed.

[![Build Status](https://github.com/AbrJA/Ciro.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/AbrJA/Ciro.jl/actions/workflows/CI.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Julia 1.10+](https://img.shields.io/badge/Julia-1.10%2B-9558B2.svg)](#requirements)

## Features

- **Two I/O backends**: io_uring on Linux (thread-per-core) and portable
  Sockets elsewhere; `backend=:auto` (the default) selects the best available.
- **Zero-copy request views**: method, target, headers and body point into the
  connection buffer.
- **Async execution and streaming**: a bounded worker pool with `503` shedding,
  chunked streaming, Server-Sent Events, and backpressure.
- **HTTP/1.1 compliance and limits**: timeouts, per-route limits,
  body/connection caps, framing validation, and safe handling of `HEAD` and
  no-content responses.
- **Trie router**: typed parameters, groups, wildcards, and `405` with `Allow`.
- **Observability and lifecycle**: `ServerMetrics`, `AccessLog`, custom
  telemetry, error logging, `server_status`/`isrunning`, and shutdown hooks.

## Requirements

- Julia 1.10 or newer.
- On Linux, the io_uring backend uses the prebuilt `Ciro_jll` artifact
  (liburing included), so no compiler or system liburing is required. The
  portable Sockets backend has no native dependencies and is selected
  automatically on Windows and macOS.

## Installation

```julia
using Pkg
Pkg.add(url="https://github.com/AbrJA/Ciro.jl")
```

On Linux, `Ciro_jll` provides the native io_uring library automatically. To
develop or test the C source in a checkout (or run an ASAN/UBSAN debug build),
set the explicit `CIRO_LIB_PATH` override; it takes precedence over `Ciro_jll`
and does not fall back silently if invalid:

```bash
sudo apt install liburing-dev   # Ubuntu/Debian, only for local C builds
make -C lib
CIRO_LIB_PATH="$PWD/lib/ciro.so" julia --project=. your_app.jl
```

On Windows and macOS, `backend=:auto` uses the Sockets backend and no native
build is needed.

## Quick Start

```julia
using Ciro

router = Trie()
get!(router, "/health", ctx -> json("""{"status":"healthy"}"""))
post!(router, "/predict", ctx -> json("""{"prediction":0.42}"""))
```

```julia
server = Server(; router, port=8080)
start!(server)
```

## Documentation

- **[Guide](docs/src/guide.md)** — configuration, per-route limits, routing,
  typed parameters and groups, request/response helpers, JSON, zero-copy
  retention, async handlers, streaming/SSE, metrics, logging, status/hooks,
  and middleware.
- **[Architecture](docs/src/architecture.md)** — module layout, the `AbstractIO`
  seam, testing strategy, and detailed limitations.
- **[API reference](docs/src/api.md)** — public types, functions, and extension
  points.

## Status and Limitations

- io_uring is Linux-only; `backend=:auto` falls back to Sockets elsewhere.
  The Sockets backend uses one `@async` accept loop (ignores `nworkers`) and
  bounds ordinary response writes with `write_timeout_ms`.
- The native library is ABI-checked at load time (`ciro_abi_version`) and
  distributed on Linux via `Ciro_jll`. `CIRO_LIB_PATH` explicitly overrides it
  for local or debug builds; it is resolved once at load time and does not fall
  back to `Ciro_jll` when invalid.
- io_uring engines are pinned one per Julia thread, so `nworkers` must not
  exceed `Threads.nthreads()`; leave a thread free when using `AsyncExecutor`.
- AOT/`--trim` is not supported or tested in 0.1.0 (a Julia 1.13 `juliac`
  spike still hits dynamic handler/route dispatch and trim-safe error/loading
  paths; `Ciro_jll` provides the Linux native artifact).
- SIGTERM cannot be intercepted by Julia code; stop with `stop!` or SIGINT.
- HTTP/1.1 only; no TLS or HTTP/2 (terminate TLS at a reverse proxy).
- Streaming and SSE require `AsyncExecutor` and hold one worker per open
  stream; async handlers have no cancellation or per-handler timeout in 0.1.0
  (see [Architecture](docs/src/architecture.md#status-and-limitations)).
- Handlers/catchers run in the world age captured at `start!`: redefine a
  handler and call `stop!`/`start!` to activate it.
- Performance: `benchmarks/alloc_bench.jl` is a strict CI allocation gate;
  latency/throughput baselines and methodology are in
  [docs/BENCHMARKS.md](docs/BENCHMARKS.md).

## License

MIT — see [LICENSE](LICENSE).
