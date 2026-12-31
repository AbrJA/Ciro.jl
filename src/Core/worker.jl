# UringIO — the io_uring adapter

const _MAX_POOLED_STATES = 256
const _SWEEP_INTERVAL    = 0.1   # seconds

"""Response bytes queued for one connection until the kernel reports them sent."""
mutable struct PendingWrite
    buf :: Vector{UInt8}
    len :: Int
    sent:: Int
end

"""Backend-side state for one accepted connection (fd + queued write)."""
mutable struct ConnEntry
    fd      :: Cint
    fd_open :: Bool
    pending :: Union{Nothing, PendingWrite}
    nodelay :: Bool
end

# Async outbound messages (worker → event loop)
# Workers may not touch connection state directly: every response, stream head,
# chunk and terminal event crosses through an adapter-owned thread-safe queue
# and is delivered on the event-loop thread.

abstract type _Outbound end

struct _Reply{S <: HTTPConn} <: _Outbound
    st      :: S
    gen     :: UInt64
    payload :: Response
end

struct _StreamBegin{S <: HTTPConn} <: _Outbound
    st     :: S
    gen    :: UInt64
    stream :: Stream
    ack    :: Channel{Bool}
end

struct _StreamChunk{S <: HTTPConn} <: _Outbound
    st    :: S
    gen   :: UInt64
    bytes :: Vector{UInt8}
    ack   :: Channel{Bool}
end

struct _StreamEnd{S <: HTTPConn} <: _Outbound
    st  :: S
    gen :: UInt64
end

const _OutboundMsg{S} = Union{_Reply{S}, _StreamBegin{S}, _StreamChunk{S}, _StreamEnd{S}}

@inline _close_ack(::_Outbound) = nothing
@inline function _close_ack(msg::_StreamBegin)
    isopen(msg.ack) && close(msg.ack)
    return
end
@inline function _close_ack(msg::_StreamChunk)
    isopen(msg.ack) && close(msg.ack)
    return
end

# Connection shedding (max_connections)
# Over-limit connections get an immediate 503 + Retry-After before the close,
# mirroring the async executor's overload behavior.

const _SHED_503_BYTES = let
    resp = Response(503, ["Content-Type" => "text/plain", "Retry-After" => "1",
                          "Connection" => "close"], "Service Unavailable")
    buf = Vector{UInt8}(undef, 256)
    n = serialize_response!(buf, resp)
    resize!(buf, n)
    buf
end

@inline function _telemetry_connection!(io::AbstractIO, delta::Int)
    t = io_telemetry(io)
    telemetry_active(t) || return
    telemetry_connection!(t, delta)
    return
end

@inline function _report_shed(io::AbstractIO)
    t = io_telemetry(io)
    telemetry_active(t) || return
    telemetry_shed!(t)
    telemetry_response!(t, Methods.UNKNOWN, "", 503, length(_SHED_503_BYTES), 0.0)
    return
end

struct _UringSink{I}
    io :: I
end

"""Worker-side destination for outbound stream messages: a bounded Channel
(sockets adapter / protocol tests) or the uring wake-aware sink."""
const _PostTarget = Union{Channel,_UringSink}

@inline function _post!(channel::Channel, msg::_Outbound)::Bool
    try
        put!(channel, msg)
        return true
    catch
        return false
    end
end

"""
    _run_stream(outbound, st, gen, stream, is_head)

Run a stream body on this worker thread, marshalling the head and every chunk
to the event loop and blocking for each flush (backpressure). Returns when the
body ends or the connection is gone; the event loop fails the handshake by
closing `ack`. `is_head` is captured on the event-loop thread so the worker
never reads connection state cross-thread.
"""
function _run_stream(outbound::_PostTarget, st::S, gen::UInt64, stream::Stream,
                     is_head::Bool) where {S <: HTTPConn}
    ack = Channel{Bool}(1)
    _post!(outbound, _StreamBegin(st, gen, stream, ack)) || return
    started = try
        take!(ack)
    catch
        false
    end
    started || return

    if is_head
        # HEAD: the head was sent without body framing; never run the body
        # (an SSE body would otherwise run forever discarding chunks).
        _post!(outbound, _StreamEnd(st, gen))
        return
    end

    send = bytes -> begin
        _post!(outbound, _StreamChunk(st, gen, bytes, ack)) || return false
        return try
            take!(ack)
        catch
            false
        end
    end
    finish = () -> begin
        _post!(outbound, _StreamEnd(st, gen))
        return nothing
    end

    w = StreamWriter(send, finish, :open)
    try
        stream.body(w)
    finally
        close(w)
    end
    return
end

"""
    UringIO <: AbstractIO

io_uring adapter: owns the ring, pools, pending writes, and the handle→state
tables. One per worker thread, never shared.
"""
mutable struct UringIO{S <: Server} <: AbstractIO
    server    :: S
    engine    :: Engine
    conn_pool :: ConnectionPool
    buf_pool  :: BufferPool
    cfg       :: HTTPConfig
    states    :: Dict{Ptr{Cvoid}, HTTPConn{Connection}}
    entries   :: Dict{Ptr{Cvoid}, ConnEntry}
    free      :: Vector{HTTPConn{Connection}}
    scratch   :: Vector{HTTPConn{Connection}}  # snapshot scratch for sweeps/drain
    last_sweep:: Float64
    stop_time :: Float64
    replies   :: Channel{_OutboundMsg{HTTPConn{Connection}}}
    owner_task :: Task
    replies_closed :: Bool
    wake_pending :: Threads.Atomic{Bool}
    wake_closed  :: Threads.Atomic{Bool}
    active_wakers:: Threads.Atomic{Int}
    wake_armed   :: Bool
    accept_conn :: Union{Nothing, Connection}
    accept_armed :: Bool
    accept_backoff_until :: Float64
end

const _IDLE_REPLY_CAPACITY = 64

"""Bound on queued worker→loop messages for one engine. Async replies are
bounded by `max_pending`; each worker can additionally hold one streaming
response plus its terminal message. Direct synchronous replies from the loop
thread are delivered inline and never enter the queue."""
function _reply_channel_capacity(server::Server, nworkers::Int)::Int
    ex = server.executor
    ex isa AsyncExecutor || return _IDLE_REPLY_CAPACITY
    return max(ex.max_pending + nworkers + 64, _IDLE_REPLY_CAPACITY)
end

function UringIO(server::S, engine::Engine; reply_capacity::Int=64) where {S <: Server}
    reply_capacity > 0 || throw(ArgumentError("reply_capacity must be positive"))
    cfg = HTTPConfig(server.config.max_header_bytes, server.config.max_body_size,
                     server.config.header_timeout_ms, server.config.body_timeout_ms,
                     server.config.idle_timeout_ms, server.config.max_headers,
                     server.config.stream_timeout_ms, server.config.write_timeout_ms)
    return UringIO{S}(server, engine, ConnectionPool(), BufferPool(), cfg,
                      Dict{Ptr{Cvoid}, HTTPConn{Connection}}(),
                      Dict{Ptr{Cvoid}, ConnEntry}(),
                      HTTPConn{Connection}[], HTTPConn{Connection}[], 0.0, 0.0,
                      Channel{_OutboundMsg{HTTPConn{Connection}}}(reply_capacity),
                      current_task(), false,
                      Threads.Atomic{Bool}(false), Threads.Atomic{Bool}(false),
                      Threads.Atomic{Int}(0), true,
                      nothing, false, 0.0)
end

# AbstractIO implementation

io_config(io::UringIO)          = io.cfg
io_running(io::UringIO)::Bool   = io.server.runtime.running[]
io_acquire_buffer(io::UringIO, ::HTTPConn) = acquire!(io.buf_pool)

function io_read(io::UringIO, st::HTTPConn)::Int
    if queue_read_reuse!(io.engine, st.handle) != 0
        return -1
    end
    st.inflight = :read
    return 0
end

function io_write(io::UringIO, st::HTTPConn, buf::Vector{UInt8}, len::Int)::Int
    entry = io.entries[st.handle.ptr]
    entry.pending = PendingWrite(buf, len, 0)
    queued = GC.@preserve buf queue_write!(io.engine, st.handle, pointer(buf), len)
    if queued != 0
        entry.pending = nothing
        release!(io.buf_pool, buf)
        return -1
    end
    st.inflight = :write
    return 0
end

function io_on_write(io::UringIO, st::HTTPConn, n::Int)::Symbol
    entry = io.entries[st.handle.ptr]
    pw = entry.pending
    pw === nothing && return :error
    n <= 0 && return :error

    sent = pw.sent + n
    if sent < pw.len
        pw.sent = sent
        buf = pw.buf
        queued = GC.@preserve buf queue_write!(
            io.engine, st.handle, pointer(buf, sent + 1), pw.len - sent)
        if queued != 0
            return :error
        end
        st.inflight = :write
        return :partial
    end

    entry.pending = nothing
    release!(io.buf_pool, pw.buf)
    return :done
end

function io_shutdown(io::UringIO, st::HTTPConn)
    entry = get(io.entries, st.handle.ptr, nothing)
    entry === nothing && return
    entry.fd_open && shutdown_fd!(entry.fd)
    return
end

function io_close(io::UringIO, st::HTTPConn)
    entry = pop!(io.entries, st.handle.ptr, nothing)
    entry === nothing && return
    entry.pending !== nothing && release!(io.buf_pool, entry.pending.buf)
    if entry.fd_open
        close_fd!(entry.fd)
        entry.fd_open = false
    end
    return
end

function io_release(io::UringIO, st::HTTPConn)
    haskey(io.states, st.handle.ptr) || return
    delete!(io.states, st.handle.ptr)
    release!(io.conn_pool, st.handle)
    Threads.atomic_sub!(io.server.runtime.conn_count, 1)
    _telemetry_connection!(io, -1)
    if length(io.free) < _MAX_POOLED_STATES
        _shrink_buffers!(st)
        push!(io.free, st)
    end
    return
end

@inline _catcher(io::UringIO) =
    _TelemetryCatcher(io.server.catcher, io.server.telemetry)

function io_dispatch(io::UringIO, req::Request)::Response
    return dispatch(io.server.router, io.server.executor, _catcher(io), req)
end

function io_dispatch(io::UringIO, req::Request,
                     captures::Vector{Pair{Symbol,UnitRange{Int}}})::Response
    return io_dispatch(io, req, captures, nothing)
end

function io_dispatch(io::UringIO, req::Request,
                     captures::Vector{Pair{Symbol,UnitRange{Int}}},
                     route_result::Union{Nothing,RouteResult})::Response
    return dispatch(io.server.router, io.server.executor, _catcher(io),
                    req, captures, route_result)
end

io_isasync(io::UringIO)::Bool = isasync(io.server.executor)

io_telemetry(io::UringIO) = io.server.telemetry

io_route(io::UringIO, method::UInt8, path::AbstractString, captures) =
    route!(io.server.router, method, path, captures)

const _TCP_NODELAY_ON = Ref{Cint}(1)

"""Enable `TCP_NODELAY` on the first keep-alive request of a connection.
`Connection: close` one-shots never pay the per-accept `setsockopt` syscall."""
function io_keepalive!(io::UringIO, st::HTTPConn)
    entry = get(io.entries, st.handle.ptr, nothing)
    entry === nothing && return
    entry.nodelay && return
    entry.fd >= 0 || return
    rc = ccall(:setsockopt, Cint, (Cint, Cint, Cint, Ref{Cint}, UInt32),
               entry.fd, Cint(6), Cint(1), _TCP_NODELAY_ON, UInt32(4))
    rc == 0 && (entry.nodelay = true)
    return
end

"""Async handlers run away from this thread; their responses and stream chunks
are posted to `io.replies` and delivered from `_worker_tick!`/the wake handler
(generation-checked, so messages for a recycled connection are dropped)."""
function io_dispatch_async(io::UringIO, st::HTTPConn{Connection}, req::Request)::Bool
    if isasync(io.server.executor)
        gen = st.gen
        is_head = st.stream_head
        reply = payload -> begin
            if payload isa Stream
                _run_stream(_UringSink(io), st, gen, payload, is_head)
            else
                _post_uring!(io, _Reply(st, gen, payload))
            end
        end
        return dispatch_async(io.server.router, io.server.executor, _catcher(io),
                              req, reply, st.captures, st.route)
    end
    http_deliver_response(io, st, io_dispatch(io, req, st.captures, st.route))
    return false
end

@inline _post!(sink::_UringSink, msg::_Outbound)::Bool = _post_uring!(sink.io, msg)

"""Wake the engine from a worker thread if a wake is not already pending."""
@inline function _notify_wake!(io::UringIO)
    Threads.atomic_add!(io.active_wakers, 1)
    try
        if !io.wake_closed[]
            if Threads.atomic_xchg!(io.wake_pending, true) == false
                wake_engine!(io.engine)
            end
        end
    finally
        Threads.atomic_sub!(io.active_wakers, 1)
    end
    return
end

"""Queue a worker message on the bounded loop channel and wake the event loop;
synchronous responses from the loop task itself are delivered inline.
Returns `false` when the queue is closed."""
function _post_uring!(io::UringIO, msg::_Outbound)::Bool
    if current_task() === io.owner_task
        _deliver_reply!(io, msg)
        return true
    end
    isopen(io.replies) || return false
    try
        put!(io.replies, msg)
    catch
        return false
    end
    _notify_wake!(io)
    return true
end

"""Stop future wake syscalls and wait until in-flight wake calls finish, so
`close_engine!` can safely tear down the eventfd afterwards."""
function _stop_wake!(io::UringIO)
    io.wake_closed[] = true
    while io.active_wakers[] != 0
        yield()
    end
    return
end

"""Rearm the eventfd wake read after a wake completion (or a failed attempt)."""
@inline function _rearm_wake!(io::UringIO)
    if !io.wake_armed && !io.wake_closed[]
        queue_wakeup_read!(io.engine) == 0 && (io.wake_armed = true)
    end
    return
end

function _log_engine_error!(io::UringIO, where::String, err)
    try
        _safe_log!(io.server.logger, Error,
             "Ciro uring $where error: $(_escape_log_field(sprint(showerror, err)))")
    catch
    end
    return
end

"""Deliver one worker→loop message; stale generations and retired connections
are dropped and their stream handshake is failed so the worker wakes up."""
function _deliver_reply!(io::UringIO, msg::_Outbound)
    st = msg.st
    live = !st.retired &&
           get(io.states, st.handle.ptr, nothing) === st &&
           st.gen == msg.gen
    if !live
        _close_ack(msg)
        return
    end

    try
        if msg isa _Reply
            http_deliver_response(io, st, msg.payload)
        elseif msg isa _StreamBegin
            http_stream_begin(io, st, msg.stream, msg.ack)
        elseif msg isa _StreamChunk
            http_stream_chunk(io, st, msg.bytes, msg.ack)
        else
            http_stream_end(io, st)
        end
    catch err
        _close_ack(msg)
        _log_engine_error!(io, "reply", err)
        if !st.retired
            try
                http_retire(io, st)
            catch
                try
                    http_finalize(io, st)
                catch
                end
            end
        end
    end
    return
end

"""Copy live connection states into the reusable snapshot scratch (retiring a
connection mutates `io.states`)."""
function _uring_snapshot!(io::UringIO)
    empty!(io.scratch)
    for (_, st) in io.states
        push!(io.scratch, st)
    end
    return io.scratch
end

function _shrink_buffers!(st::HTTPConn)
    length(st.rbuf) > 65_536 && (st.rbuf = Vector{UInt8}(undef, 0))
    length(st.body) > 65_536 && (st.body = Vector{UInt8}(undef, 0))
    length(st.chunkbuf) > 65_536 && (st.chunkbuf = Vector{UInt8}(undef, 0))
    length(st.carry) > 65_536 && (st.carry = Vector{UInt8}(undef, 0))
    resize!(st.rbuf, 0)
    resize!(st.body, 0)
    resize!(st.chunkbuf, 0)
    resize!(st.carry, 0)
    st.rlen = 0
    st.bodylen = 0
    st.chunklen = 0
    st.fed = 0
    st.carrylen = 0
    return
end

# Worker startup

function _start_workers(server::Server, queue_depth::Int, nworkers::Int, backend::Symbol)
    if backend === :sockets
        return _start_sockets_workers(server)
    end
    return _start_uring_workers(server, queue_depth, nworkers)
end

function _start_uring_workers(server::Server, queue_depth::Int, nworkers::Int)
    _safe_log!(server.logger, Info, "io_uring backend with $nworkers worker(s)")
    backend = IOUringBackend(; queue_depth, nworkers,
                             host=server.config.host, backlog=server.config.backlog)

    factory = function (engine, tid)
        _safe_log!(server.logger, Info, "[Thread $tid] io_uring engine ready")
        io = UringIO(server, engine; reply_capacity=_reply_channel_capacity(server, nworkers))
        accept_conn = create_connection()
        io.accept_conn = accept_conn
        status = queue_multishot_accept!(engine, accept_conn)
        status != 0 && error("[Thread $tid] failed to arm multishot accept")
        io.accept_armed = true

        handler = event -> _handle_event(io, event, accept_conn)
        tick = () -> _worker_tick!(io)
        drain = () -> _drain_done(io)
        on_close = eng -> _close_uring_io!(io, eng)
        return handler, tick, drain, on_close
    end

    start_backend!(backend, factory, server.config.port; running=server.runtime.running)
end

# Event pump

@inline function _handle_event(io::UringIO, event::CompletionEvent,
                               accept_conn::Connection)
    if event.op_type == WAKE
        if event.result < 0
            _log_engine_error!(io, "wake",
                ErrorException("eventfd wake read failed: $(event.result)"))
        end
        io.wake_armed = false
        # Clear before draining so a worker posting during the drain performs a
        # fresh wake write instead of being lost in the pending flag.
        Threads.atomic_xchg!(io.wake_pending, false)
        _drain_replies!(io)
        _rearm_wake!(io)
        return nothing
    end

    conn = Connection(event.conn)
    res = event.result

    if conn == accept_conn
        try
            if res < 0
                io.accept_armed = false
                io.accept_backoff_until = time() + 0.05
                return
            end
            _on_accept(io, Cint(res))
            if (event.flags & _CQE_F_MORE) == 0
                io.accept_armed = false
                io.accept_backoff_until = time()
            end
        catch err
            io.accept_armed = false
            io.accept_backoff_until = time() + 0.05
            _log_engine_error!(io, "accept", err)
        end
        return
    end

    st = get(io.states, conn.ptr, nothing)
    st === nothing && return          # completion for a dead connection

    try
        if st.retired
            http_finalize(io, st)     # awaited completion of a retired conn
            return
        end

        st.inflight = :none

        if res < 0
            http_retire(io, st)
            return
        end

        if event.op_type == READ
            http_on_read(io, st, conn_buffer(st.handle), Int(res))
        elseif event.op_type == WRITE
            http_on_write(io, st, Int(res))
        end
    catch err
        _log_engine_error!(io, "connection", err)
        if !st.retired
            try
                http_retire(io, st)
            catch
                try
                    http_finalize(io, st)
                catch
                end
            end
        end
    end
    nothing
end

const _MSG_NOSIGNAL = Cint(0x4000)   # Linux
const _CQE_F_MORE = UInt32(2)        # IORING_CQE_F_MORE

function _rearm_accept!(io::UringIO)
    if !io.accept_armed && io.accept_conn !== nothing &&
       io.server.runtime.running[] && time() >= io.accept_backoff_until
        conn = io.accept_conn::Connection
        if queue_multishot_accept!(io.engine, conn) == 0
            io.accept_armed = true
        else
            io.accept_backoff_until = time() + 0.05
        end
    end
    return
end

"""Answer an over-limit connection with 503 + Retry-After, then close it."""
function _shed_connection(io::UringIO, client_fd::Cint)
    _report_shed(io)
    n = length(_SHED_503_BYTES)
    GC.@preserve _SHED_503_BYTES begin
        ccall(:send, Cssize_t, (Cint, Ptr{UInt8}, Csize_t, Cint),
              client_fd, pointer(_SHED_503_BYTES), n, _MSG_NOSIGNAL)
    end
    close_fd!(client_fd)
    return
end

function _on_accept(io::UringIO, client_fd::Cint)
    if Threads.atomic_add!(io.server.runtime.conn_count, 1) + 1 > io.server.config.max_connections
        Threads.atomic_sub!(io.server.runtime.conn_count, 1)
        _shed_connection(io, client_fd)
        return
    end
    _telemetry_connection!(io, 1)

    c = acquire!(io.conn_pool)
    st = isempty(io.free) ? HTTPConn(c; max_headers=io.cfg.max_headers) : pop!(io.free)
    st.handle = c
    http_reset!(st)
    st.deadline = time() + io.cfg.header_timeout_ms / 1000
    io.states[c.ptr] = st
    io.entries[c.ptr] = ConnEntry(client_fd, true, nothing, false)

    if accept_and_queue_read!(io.engine, c, client_fd) != 0
        http_finalize(io, st)
        return
    end
    st.inflight = :read
    return
end

# Tick: drain and deadline sweep

"""Reply delivery, connection draining and deadline sweep, once per tick."""
function _worker_tick!(io::UringIO)
    _rearm_wake!(io)
    _rearm_accept!(io)
    _drain_replies!(io)
    if !io.server.runtime.running[]
        io.stop_time == 0.0 && (io.stop_time = time())
        _drain_connections!(io)
    end
    _sweep_expired!(io)
    return
end

"""Deliver responses and stream chunks produced by async executors on the
event-loop thread. Messages for retired or recycled connections are dropped,
failing their stream handshake so the worker does not block forever."""
function _drain_replies!(io::UringIO)
    while isready(io.replies)
        msg = try
            take!(io.replies)
        catch
            break
        end
        _deliver_reply!(io, msg)
    end
    return
end

"""Close connections during shutdown so the worker can exit: in-flight writes,
async handlers and streams are allowed to finish, everything else is retired.
After `shutdown_timeout` even those are dropped."""
function _drain_connections!(io::UringIO)
    forced = time() - io.stop_time > io.server.config.shutdown_timeout
    for st in _uring_snapshot!(io)
        st.retired && continue
        busy = st.inflight == :write || st.phase == :awaiting || st.phase == :streaming
        (forced || !busy) && http_retire(io, st)
    end
    return
end

"""Close the reply queue and fail buffered stream handshakes so blocked workers
wake up instead of waiting on a dead engine."""
function _close_reply_queue!(io::UringIO)
    io.replies_closed && return
    io.replies_closed = true
    isopen(io.replies) && close(io.replies)
    while isready(io.replies)
        msg = try
            take!(io.replies)
        catch
            break
        end
        _close_ack(msg)
    end
    return
end

"""Drain predicate for the event loop: true once every connection is released.
Closing the reply queue at that point wakes any worker blocked on `put!`
(its reply is for a gone connection) and fails buffered stream handshakes."""
function _drain_done(io::UringIO)::Bool
    isempty(io.states) || return false
    _close_reply_queue!(io)
    return true
end

"""Final teardown for one engine (normal drain or fatal loop error).

Ordering matters: first stop wake syscalls and unblock workers, then tear down
the ring (`close_engine!`) while pending SQEs still reference connection
buffers, and only then close fds/free pending buffers/conn_t and pooled native
connections. Called from the factory's `on_close` hook before the driver's
idempotent final `close_engine!`."""
function _close_uring_io!(io::UringIO, engine::Engine)
    _stop_wake!(io)
    _close_reply_queue!(io)
    # Ring exit cancels/drops pending SQEs before any conn_t/buffer is freed.
    close_engine!(engine)
    for st in _uring_snapshot!(io)
        try
            http_finalize(io, st)
        catch
            try io_close(io, st) catch end
            try io_release(io, st) catch end
        end
    end
    # Defensive: close any entry not tied to a live state.
    if !isempty(io.entries)
        for (_, entry) in collect(io.entries)
            entry.pending !== nothing && release!(io.buf_pool, entry.pending.buf)
            entry.fd_open && close_fd!(entry.fd)
        end
        empty!(io.entries)
    end
    acc = io.accept_conn
    if acc !== nothing
        io.accept_conn = nothing
        io.accept_armed = false
        free_connection!(acc)
    end
    for conn in io.conn_pool.pool
        free_connection!(conn)
    end
    empty!(io.conn_pool.pool)
    empty!(io.buf_pool.pool)
    empty!(io.free)
    empty!(io.scratch)
    return
end

"""Close connections past their phase deadline (idle, headers or body timeout)."""
function _sweep_expired!(io::UringIO)
    now = time()
    now - io.last_sweep < _SWEEP_INTERVAL && return
    io.last_sweep = now

    for st in _uring_snapshot!(io)
        st.retired && continue
        http_expired(st, now) && http_retire(io, st)
    end
    return
end

# Delegates to the single Runtime pipeline (also used directly by tests).

@inline _dispatch(server::Server, req::Request)::Response =
    dispatch(server.router, server.executor, server.catcher, req)

# Internal adapter for parser-level tests and backend code.
@inline _dispatch(server::Server, req::PicoHTTPParser.Request)::Response =
    _dispatch(server, Request(req))
