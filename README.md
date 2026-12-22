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
- **Trie router**: typed parameters, groups, and wildcards.
- **Telemetry and graceful shutdown**: `ServerMetrics`, `AccessLog`, custom
  telemetry, and draining.

## Requirements

- Julia 1.10 or newer.
- For the io_uring backend: Linux with liburing and a C compiler. The Sockets
  backend has no native dependencies and is selected automatically on Windows
  and macOS.

## Installation

```julia
using Pkg
Pkg.add(url="https://github.com/AbrJA/Ciro.jl")
```

On Linux, build the native library to enable the io_uring backend:

```bash
sudo apt install liburing-dev   # Ubuntu/Debian
cd lib && make
```

On Windows and macOS, `backend=:auto` uses the Sockets backend and no native
build is needed.

## Quick Start

```julia
using Ciro

router = Trie()
get!(router, "/health", ctx -> json("""{"status":"healthy"}"""))
post!(router, "/predict", ctx -> json("""{"prediction":0.42}"""))

server = Server(; router, port=8080)
start!(server)
```

## Routing

```julia
router = Trie()
get!(router, "/models/:name", ctx -> text(param(ctx, :name)))
get!(router, "/users/:id::Int", ctx -> text("id=$(param(ctx, Int, :id))"))
get!(router, "/files/*", ctx -> text("serving: $(path(ctx))"))

group!(router, "/api/v1") do g
    get!(g, "/health", ctx -> json("""{"ok":true}"""))
end
```

## Async and streaming

```julia
router = Trie()
get!(router, "/ticks", ctx -> stream() do w
    for i in 1:10
        println(w, "tick ", i)
        sleep(0.5)
    end
end)

server = Server(; router, executor = AsyncExecutor())
```

Streaming requires `AsyncExecutor`; the guide also covers SSE, metrics,
middleware, and per-route limits.

## Documentation

See [`docs/src/index.md`](docs/src/index.md) for the full guide, architecture
notes, and API reference.

## License

MIT — see [LICENSE](LICENSE).
