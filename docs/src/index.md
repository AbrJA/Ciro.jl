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
- **Telemetry and shutdown**: `ServerMetrics`, `AccessLog`, custom
  `AbstractTelemetry`, and graceful draining.
- **Small dependency footprint**: `PicoHTTPParser`, `StringViews`, and
  `PrecompileTools`, plus the `Dates` and `Sockets` standard libraries.

## Module Structure

```
Ciro.jl
├── Interface   → Context, Request/Response, Stream, telemetry, abstract traits
├── Router      → trie routing with typed parameters
├── Runtime     → single dispatch pipeline + AsyncExecutor
├── HTTP        → connection state machine, serialization, AbstractIO seam
├── Backend     → io_uring primitives (UringIO) + SocketsIO adapter
└── Core        → Server, worker/event loop, connection handling
```

## API

```@autodocs
Modules = [Ciro, Ciro.Interface, Ciro.Router, Ciro.Runtime, Ciro.HTTP, Ciro.Backend, Ciro.Core]
Private = false
```
