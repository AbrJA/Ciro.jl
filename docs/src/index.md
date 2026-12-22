# Ciro.jl

An HTTP/1.1 server framework for Julia with two I/O backends: io_uring on
Linux and a portable Sockets backend that runs anywhere Julia does. It is built
for REST APIs and model serving, where handlers can be slow and responses are
often streamed.

## Overview

- **Two I/O backends**: io_uring on Linux (thread-per-core, `SO_REUSEPORT`)
  and portable Sockets elsewhere. `backend=:auto` (the default) selects the
  best available backend.
- **Zero-copy request views**: method, target, headers and body point into the
  connection buffer.
- **Async execution and streaming**: a bounded worker pool with `503` shedding,
  chunked streaming, Server-Sent Events, and per-chunk backpressure.
- **HTTP/1.1 checks and limits**: timeouts, body/connection caps, `Host` and
  framing validation, `Expect: 100-continue`, `HEAD`/`204`/`304` handling, and
  `501` for unimplemented methods.
- **Trie router**: typed parameters, groups, wildcards, and `405` with `Allow`.
- **Telemetry and shutdown**: `ServerMetrics` (requests, status buckets,
  active connections, pending/shed), `AccessLog` with escaped targets, error
  logging through `DefaultCatcher(logger)`, `server_status`/`isrunning`,
  `on_start`/`on_stop` hooks, and graceful draining.
- **Small dependency footprint**: `PicoHTTPParser`, `StringViews`, and
  `PrecompileTools`, plus the `Dates` and `Sockets` standard libraries.

## Quick Start

```julia
using Ciro

router = Trie()
get!(router, "/health", ctx -> json("""{"status":"healthy"}"""))
post!(router, "/predict", ctx -> json("""{"prediction":0.42}"""))

server = Server(; router, port=8080)
start!(server)
```

See the Guide for configuration, routing, streaming, and middleware; the
Architecture page for internals and limitations; and the API page for the
public reference.
