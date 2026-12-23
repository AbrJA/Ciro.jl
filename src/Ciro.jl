"""
    Ciro

A minimal, blazing-fast, extensible HTTP framework for Julia.
Built on Linux io_uring for maximum throughput with thread-per-core scaling.

# Quick Start
```julia
using Ciro

router = Trie()
get!(router, "/hello", ctx -> text("Hello, World!"))

server = Server(; router)
start!(server)
```

# Extension
- Low-level io_uring: `using Ciro.Backend`
"""
module Ciro

# Strict include order: each layer only depends on the ones above it.
# Runtime must precede Core (Core delegates to the Runtime pipeline).
include("Interface/Interface.jl")
include("Backend/Backend.jl")
include("Router/Router.jl")
include("Runtime/Runtime.jl")
include("HTTP/HTTP.jl")
include("Core/Core.jl")

using .Interface
using .Core
using .Router
using .Runtime
using .Backend: IOUringBackend, io_uring_available
import PicoHTTPParser

# Public API
# Types
export RequestContext, Request, Response, Endpoint, RouteResult, Methods
export RouteLimits, route_limits

# Response builders
export text, html, json, redirect, fail, with_header
export Stream, StreamWriter, StreamClosedError, stream, sse, sse_comment

# Request access
export header, hasheader, headers, body, raw_body, content_type, json_body
export path, query, query_params, query_pairs, percent_decode, parse_content_type
export parse_urlencoded, cookies, cookie, with_cookie
export MultipartPart, MultipartForm, parse_multipart, multipart_parts
export param

# Routing
export Trie, register!, route, route!, freeze!
export matched, not_found, method_not_allowed
export post!, patch!, head!, options!, group!

# Server
export Server, start!, stop!, server_status, isrunning

# Extension points (abstract types + functions)
export AbstractRouter, AbstractLogger, AbstractCatcher, AbstractBackend
export AbstractExecutor, SyncExecutor, AsyncExecutor, execute!
export isasync, start_executor!, stop_executor!, pending_count, shed_count
export AbstractTelemetry, NullTelemetry, ServerMetrics, AccessLog
export telemetry_request!, telemetry_response!, telemetry_read!, telemetry_exception!
export telemetry_connection!, telemetry_pending!, telemetry_shed!
export telemetry_active, telemetry_capture_path, metrics_snapshot
export IOUringBackend, io_uring_available
export NullLogger, DefaultCatcher
export Severity, Debug, Info, Warn, Error, Fatal
export log!, intercept, start_backend!, stop_backend!

# Precompilation
using PrecompileTools

@setup_workload begin
    @compile_workload begin
        router = Trie()
        register!(router, Methods.GET, "/", ctx -> text("ok"))
        register!(router, Methods.GET, "/users/:id::Int", ctx -> json("{\"id\":1}"))
        register!(router, Methods.POST, "/data", ctx -> text("created"; status=201))

        raw = Vector{UInt8}("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        server = Server(; router, port=19999)
        resp = Core._dispatch(server, req)

        buf = Vector{UInt8}(undef, 4096)
        Core.serialize_response!(buf, resp)

        raw2 = Vector{UInt8}("GET /users/42 HTTP/1.1\r\nHost: localhost\r\n\r\n")
        req2 = PicoHTTPParser.parse_request(raw2)
        Core._dispatch(server, req2)
    end
end

end
