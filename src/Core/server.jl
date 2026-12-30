# Server — immutable Config + mutable Runtime + collaborators

"""
    ServerConfig

Everything that is decided once and never changes while serving: bind address,
limits, deadlines, and shutdown budget. Validated at construction, so config
errors are startup errors.
"""
struct ServerConfig
    backend           :: Symbol
    host              :: String
    port              :: Int
    backlog           :: Int
    max_body_size     :: Int
    max_header_bytes  :: Int
    max_headers       :: Int
    header_timeout_ms :: Int
    body_timeout_ms   :: Int
    idle_timeout_ms   :: Int
    stream_timeout_ms :: Int
    write_timeout_ms  :: Int
    max_connections   :: Int
    shutdown_timeout  :: Float64
end

function ServerConfig(;
    backend::Symbol             = :auto,
    host::AbstractString        = "0.0.0.0",
    port::Int                   = 8080,
    backlog::Int                = 8192,
    max_body_size::Int          = 1_048_576,
    max_header_bytes::Int       = 65_536,
    max_headers::Int            = 64,
    header_timeout_ms::Int      = 5_000,
    body_timeout_ms::Int        = 30_000,
    idle_timeout_ms::Int        = 60_000,
    stream_timeout_ms::Int      = 0,
    write_timeout_ms::Int       = 30_000,
    max_connections::Int        = 1024,
    shutdown_timeout::Float64   = 5.0,
)
    host_str = String(host)
    backend in (:auto, :uring, :sockets) ||
        throw(ArgumentError("backend must be :auto, :uring or :sockets, got :$backend"))
    isempty(host_str) && throw(ArgumentError("host must not be empty"))
    1 <= port <= 65535 || throw(ArgumentError("port must be in 1:65535, got $port"))
    backlog > 0 || throw(ArgumentError("backlog must be positive, got $backlog"))
    max_body_size >= 0 || throw(ArgumentError("max_body_size must be >= 0, got $max_body_size"))
    max_header_bytes > 0 || throw(ArgumentError("max_header_bytes must be positive, got $max_header_bytes"))
    max_headers > 0 || throw(ArgumentError("max_headers must be positive, got $max_headers"))
    header_timeout_ms > 0 || throw(ArgumentError("header_timeout_ms must be positive, got $header_timeout_ms"))
    body_timeout_ms > 0 || throw(ArgumentError("body_timeout_ms must be positive, got $body_timeout_ms"))
    idle_timeout_ms > 0 || throw(ArgumentError("idle_timeout_ms must be positive, got $idle_timeout_ms"))
    stream_timeout_ms >= 0 || throw(ArgumentError("stream_timeout_ms must be >= 0, got $stream_timeout_ms"))
    write_timeout_ms >= 0 || throw(ArgumentError("write_timeout_ms must be >= 0, got $write_timeout_ms"))
    max_connections > 0 || throw(ArgumentError("max_connections must be positive, got $max_connections"))
    shutdown_timeout >= 0 || throw(ArgumentError("shutdown_timeout must be >= 0, got $shutdown_timeout"))
    return ServerConfig(backend, host_str, port, backlog, max_body_size, max_header_bytes,
                        max_headers, header_timeout_ms, body_timeout_ms, idle_timeout_ms,
                        stream_timeout_ms, write_timeout_ms, max_connections, shutdown_timeout)
end

"""Log without letting a buggy custom logger take down serving/shutdown."""
@inline function _safe_log!(logger::AbstractLogger, level::Severity, msg::String)
    try
        log!(logger, level, msg)
    catch
    end
    return nothing
end

"""Mutable per-process state: whether we are serving and how many connections
are open. Shared by the workers through the `Server` object.

`running` is read on every response; `conn_count` is written only when a
connection is accepted/released. Padding keeps them off the same cache line
so accept churn does not invalidate the hot `running` reads. The global
admission counter is intentional: `max_connections` is a server-wide exact
cap, so it cannot be replaced by per-engine shards without changing that
contract."""
struct ServerRuntime
    running    :: Threads.Atomic{Bool}
    _pad1      :: NTuple{7,UInt64}
    conn_count :: Threads.Atomic{Int}
    _pad2      :: NTuple{7,UInt64}
end

ServerRuntime() = ServerRuntime(Threads.Atomic{Bool}(false),
                                ntuple(_ -> UInt64(0), 7),
                                Threads.Atomic{Int}(0),
                                ntuple(_ -> UInt64(0), 7))

struct Server{
    R <: AbstractRouter,
    L <: AbstractLogger,
    C <: AbstractCatcher,
    E <: AbstractExecutor,
    T <: AbstractTelemetry,
}
    router    :: R
    logger    :: L
    catcher   :: C
    executor  :: E
    telemetry :: T
    config    :: ServerConfig
    runtime   :: ServerRuntime
    on_start  :: Union{Nothing,Function}
    on_stop   :: Union{Nothing,Function}
end

"""
    Server(; router, logger, catcher, executor, telemetry, on_start, on_stop, ...)

Build an immutable server. If `catcher` is omitted, it defaults to
`DefaultCatcher(logger)` so handler exceptions are logged through `logger`
(`NullLogger` by default). `on_start(server)` and `on_stop(server)` are
optional lifecycle hooks: `on_start` runs before the event loops start, and
`on_stop` runs during shutdown after the executor stops (hook errors are logged
and do not mask shutdown). Use [`server_status`](@ref) for a status snapshot.
"""
function Server(;
    router::AbstractRouter,
    logger::AbstractLogger      = NullLogger(),
    catcher::AbstractCatcher    = DefaultCatcher(logger),
    executor::AbstractExecutor  = SyncExecutor(),
    telemetry::AbstractTelemetry = NullTelemetry(),
    backend::Symbol             = :auto,
    host::AbstractString        = "0.0.0.0",
    port::Int                   = 8080,
    backlog::Int                = 8192,
    max_body_size::Int          = 1_048_576,
    max_header_bytes::Int       = 65_536,
    max_headers::Int            = 64,
    header_timeout_ms::Int      = 5_000,
    body_timeout_ms::Int        = 30_000,
    idle_timeout_ms::Int        = 60_000,
    stream_timeout_ms::Int      = 0,
    write_timeout_ms::Int       = 30_000,
    max_connections::Int        = 1024,
    shutdown_timeout::Float64   = 5.0,
    on_start                    = nothing,
    on_stop                     = nothing,
)
    on_start === nothing || on_start isa Function ||
        throw(ArgumentError("on_start must be a function or nothing"))
    on_stop === nothing || on_stop isa Function ||
        throw(ArgumentError("on_stop must be a function or nothing"))
    config = ServerConfig(; backend, host, port, backlog, max_body_size, max_header_bytes,
                          max_headers, header_timeout_ms, body_timeout_ms, idle_timeout_ms,
                          stream_timeout_ms, write_timeout_ms, max_connections, shutdown_timeout)
    return Server(router, logger, catcher, executor, telemetry, config, ServerRuntime(),
                  on_start, on_stop)
end

"""
Event-loop workers that can safely run alongside an executor. An async executor
needs at least one thread that is not occupied by an engine loop: with
`nworkers == nthreads` (and more than one thread) the engine loops starve the
executor's tasks and handlers never run. `SyncExecutor` is unaffected.
"""
function _effective_nworkers(executor::AbstractExecutor, nworkers::Int, nthreads::Int)::Int
    (isasync(executor) && nthreads > 1 && nworkers >= nthreads) || return nworkers
    return nthreads - 1
end

"""Resolve `:auto` to the best backend for this platform: io_uring on Linux when
the native library is loaded, the portable Sockets backend everywhere else."""
function _resolve_backend(backend::Symbol)::Symbol
    if backend === :auto
        return Backend.io_uring_available() ? :uring : :sockets
    end
    if backend === :uring
        Sys.islinux() ||
            error("io_uring backend is Linux-only; use backend=:sockets or backend=:auto")
        Backend.io_uring_available() ||
            error(Backend.native_library_error() * " (or use backend=:sockets)")
    end
    return backend
end

"""
    start!(server; queue_depth=4096, nworkers=0)

Start the server. Blocks until [`stop!`](@ref) is called or an interrupt
(SIGINT / Ctrl-C) is received. Shutdown is graceful: accepting stops
immediately, in-flight writes are flushed, idle keep-alive connections are
closed, and workers exit once every connection is released (or after
`config.shutdown_timeout` seconds). The optional `on_start(server)` hook runs
before the event loops start; `on_stop(server)` runs in the shutdown `finally`
path (hook failures are logged).

`nworkers` defaults to `nthreads()` for `:uring` and `1` for `:sockets` (the
Sockets backend uses a single accept loop and ignores `nworkers`). With
`backend=:auto`, io_uring is chosen on Linux when a local `lib/ciro.so` or the
`Ciro_jll` artifact is available, and the portable Sockets backend is used
otherwise.

!!! note
    SIGTERM cannot be intercepted by ordinary Julia code; send SIGINT instead
    (`docker stop --signal=SIGINT`, systemd `KillSignal=SIGINT`) or call
    [`stop!`](@ref) from another task.
"""
function start!(server::Server; queue_depth::Int=4096, nworkers::Int=0)
    server.runtime.running[] && throw(ArgumentError("server is already running"))
    queue_depth > 0 || throw(ArgumentError("queue_depth must be positive"))
    nworkers >= 0 || throw(ArgumentError("nworkers must be non-negative"))
    backend = _resolve_backend(server.config.backend)
    freeze!(server.router)
    server.runtime.running[] = true
    nworkers == 0 && (nworkers = backend === :uring ? nthreads() : 1)
    if backend === :uring
        requested = nworkers
        nworkers = _effective_nworkers(server.executor, nworkers, nthreads())
        if nworkers != requested
            _safe_log!(server.logger, Warn,
                 "async executor: reducing nworkers from $requested to $nworkers so a " *
                 "thread stays free for handlers (run Julia with more threads than workers)")
        end
    elseif nworkers > 1
        _safe_log!(server.logger, Warn,
             "sockets backend ignores nworkers=$nworkers (single accept loop)")
        nworkers = 1
    end
    start_executor!(server.executor, server.telemetry)
    _safe_log!(server.logger, Info,
         "Ciro starting on $(server.config.host):$(server.config.port) (backend=:$backend)")
    try
        server.on_start === nothing || server.on_start(server)
        _start_workers(server, queue_depth, nworkers, backend)
    catch e
        if e isa InterruptException
            # graceful interrupt: fall through to finally
        else
            _safe_log!(server.logger, Error,
                 "Ciro server error: $(_escape_log_field(sprint(showerror, e)))")
            rethrow(e)
        end
    finally
        server.runtime.running[] = false
        stop_executor!(server.executor)
        if server.on_stop !== nothing
            try
                server.on_stop(server)
            catch err
                _safe_log!(server.logger, Error,
                     "Ciro on_stop hook failed: $(_escape_log_field(sprint(showerror, err)))")
            end
        end
        _safe_log!(server.logger, Info, "Ciro stopped")
    end
end

"""Request a graceful stop; `start!` drains and returns."""
function stop!(server::Server)
    server.runtime.running[] = false
    _safe_log!(server.logger, Info, "Ciro stop requested")
    return server
end

"""Whether the server is currently running."""
@inline isrunning(server::Server)::Bool = server.runtime.running[]

"""
    server_status(server) -> NamedTuple

Point-in-time status snapshot for health checks and dashboards: `running`,
`connections` (currently accepted connections), `pending` and `shed` from the
executor, and `max_connections`. Values are independent atomic reads (not a
transactional snapshot). `pending`/`shed` are 0 for synchronous executors.
"""
function server_status(server::Server)
    return (running         = server.runtime.running[],
            connections     = server.runtime.conn_count[],
            pending         = pending_count(server.executor),
            shed            = shed_count(server.executor),
            max_connections = server.config.max_connections)
end
