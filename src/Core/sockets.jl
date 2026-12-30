# SocketsIO — portable blocking-socket adapter
# All tasks are `@async` (single-threaded), so the handle tables are plain
# Dicts without locks.

const _SocketsConn = HTTPConn{Sockets.TCPSocket}
const _SOCKETS_READ_CHUNK = 8192

mutable struct SocketsEntry
    sock     :: Sockets.TCPSocket
    wrote    :: Int          # bytes of the last response written synchronously
    released :: Bool
    reply    :: Channel{_OutboundMsg{_SocketsConn}}  # async replies/chunks; closed to wake the task
    wbuf     :: Vector{UInt8}       # per-connection response scratch
    rbuf     :: Vector{UInt8}       # per-connection read scratch (reused)
end

mutable struct SocketsIO{S <: Server} <: AbstractIO
    server   :: S
    listener :: Sockets.TCPServer
    cfg      :: HTTPConfig
    states   :: Dict{UInt64, HTTPConn{Sockets.TCPSocket}}
    entries  :: Dict{UInt64, SocketsEntry}
    free     :: Vector{HTTPConn{Sockets.TCPSocket}}
    scratch  :: Vector{HTTPConn{Sockets.TCPSocket}}  # sweep snapshot scratch
    stop_time:: Float64
end

function SocketsIO(server::S, listener::Sockets.TCPServer) where {S <: Server}
    cfg = HTTPConfig(server.config.max_header_bytes, server.config.max_body_size,
                     server.config.header_timeout_ms, server.config.body_timeout_ms,
                     server.config.idle_timeout_ms, server.config.max_headers,
                     server.config.stream_timeout_ms, server.config.write_timeout_ms)
    return SocketsIO{S}(server, listener, cfg,
                        Dict{UInt64, HTTPConn{Sockets.TCPSocket}}(),
                        Dict{UInt64, SocketsEntry}(),
                        HTTPConn{Sockets.TCPSocket}[],
                        HTTPConn{Sockets.TCPSocket}[], 0.0)
end

"""Copy live connection states into the reusable sweep scratch; retiring a
connection mutates `io.states`, so sweeps cannot iterate it directly."""
function _sockets_snapshot!(io::SocketsIO)
    empty!(io.scratch)
    for (_, st) in io.states
        push!(io.scratch, st)
    end
    return io.scratch
end

# AbstractIO implementation

io_config(io::SocketsIO)        = io.cfg
io_running(io::SocketsIO)::Bool = io.server.runtime.running[]
io_acquire_buffer(io::SocketsIO, st::HTTPConn) =
    io.entries[objectid(st.handle)].wbuf

# The connection task waits in `wait_readnb`; arming a read is a no-op.
function io_read(::SocketsIO, st::HTTPConn)::Int
    st.inflight = :read
    return 0
end

function io_write(io::SocketsIO, st::HTTPConn, buf::Vector{UInt8}, len::Int)::Int
    entry = get(io.entries, objectid(st.handle), nothing)
    entry === nothing && return -1
    # Mark the write in flight before yielding inside libuv so sweep/drain
    # retire cleanly (shutdown/close the socket to abort) instead of
    # finalizing early.
    st.inflight = :write
    try
        written = write(entry.sock, view(buf, 1:len))
        if written != len
            st.inflight = :none
            return -1
        end
        flush(entry.sock)
    catch
        st.inflight = :none
        return -1
    end
    entry.wrote = len
    return 0
end

"""Shut down the OS socket under a wedged libuv write: `close(::TCPSocket)`
waits for in-flight writes (and blocks acquiring the socket lock), while
`shutdown` makes the pending write fail so the event loop stays responsive."""
@inline function _shutdown_socket!(sock::Sockets.TCPSocket)
    fd = Base._fd(sock)   # public Sockets.fd is missing on Julia 1.10
    @static if Sys.iswindows()
        ccall((:shutdown, "ws2_32"), Cint,
              (Base.Libc.WindowsRawSocket, Cint), fd, Cint(2))
    else
        ccall(:shutdown, Cint, (Cint, Cint), Cint(reinterpret(Cint, fd)), Cint(2))
    end
    return nothing
end

# The write already happened synchronously; completion is a no-op.
io_on_write(::SocketsIO, ::HTTPConn, ::Int)::Symbol = :done

io_shutdown(io::SocketsIO, st::HTTPConn) = (_sockets_close(io, st); nothing)
io_close(io::SocketsIO, st::HTTPConn)    = (_sockets_close(io, st); nothing)

function _sockets_close(io::SocketsIO, st::HTTPConn)
    entry = get(io.entries, objectid(st.handle), nothing)
    entry === nothing && return
    if isopen(entry.sock)
        if st.inflight == :write
            try
                _shutdown_socket!(entry.sock)
            catch
            end
        end
        try
            close(entry.sock)
        catch
        end
    end
    # Close the channel first so late workers fail their put! instead of
    # enqueueing into a channel nobody will drain; then fail any stream acks
    # already buffered so blocked workers wake up.
    isopen(entry.reply) && close(entry.reply)
    while isready(entry.reply)
        _close_ack(take!(entry.reply))
    end
    return
end

function io_release(io::SocketsIO, st::HTTPConn)
    id = objectid(st.handle)
    haskey(io.states, id) || return
    delete!(io.states, id)
    delete!(io.entries, id)
    Threads.atomic_sub!(io.server.runtime.conn_count, 1)
    _telemetry_connection!(io, -1)
    if length(io.free) < _MAX_POOLED_STATES
        _shrink_buffers!(st)
        push!(io.free, st)
    end
    return
end

@inline _catcher(io::SocketsIO) =
    _TelemetryCatcher(io.server.catcher, io.server.telemetry)

io_dispatch(io::SocketsIO, req::Request)::Response =
    dispatch(io.server.router, io.server.executor, _catcher(io), req)

io_dispatch(io::SocketsIO, req::Request,
            captures::Vector{Pair{Symbol,UnitRange{Int}}})::Response =
    io_dispatch(io, req, captures, nothing)

function io_dispatch(io::SocketsIO, req::Request,
                     captures::Vector{Pair{Symbol,UnitRange{Int}}},
                     route_result::Union{Nothing,RouteResult})::Response
    return dispatch(io.server.router, io.server.executor, _catcher(io),
                    req, captures, route_result)
end

io_isasync(io::SocketsIO)::Bool = isasync(io.server.executor)

io_telemetry(io::SocketsIO) = io.server.telemetry

io_route(io::SocketsIO, method::UInt8, path::AbstractString, captures) =
    route!(io.server.router, method, path, captures)

"""Async handlers reply from another thread through the connection's channel;
only this connection task touches `st`, so no state is shared."""
function io_dispatch_async(io::SocketsIO, st::HTTPConn{Sockets.TCPSocket}, req::Request)::Bool
    if isasync(io.server.executor)
        entry = io.entries[objectid(st.handle)]
        gen = st.gen
        is_head = st.stream_head
        reply = payload -> begin
            if payload isa Stream
                _run_stream(entry.reply, st, gen, payload, is_head)
            else
                try
                    put!(entry.reply, _Reply(st, gen, payload))
                catch
                end
            end
        end
        deferred = dispatch_async(io.server.router, io.server.executor, _catcher(io),
                                  req, reply, st.captures, st.route)
        if !deferred && isready(entry.reply)
            # dispatch_async answered synchronously (early 404/405/501 or
            # shed): deliver it now instead of leaving it for an await phase
            # that this request will never enter.
            _sockets_deliver(io, st, take!(entry.reply))
        end
        return deferred
    end
    http_deliver_response(io, st, io_dispatch(io, req, st.captures, st.route))
    return false
end

"""Handle one worker→loop message for a connection under this task's control."""
function _sockets_deliver(io::SocketsIO, st::HTTPConn{Sockets.TCPSocket}, msg::_Outbound)
    st.gen == msg.gen || (_close_ack(msg); return)
    if msg isa _Reply
        http_deliver_response(io, st, msg.payload)
    elseif msg isa _StreamBegin
        http_stream_begin(io, st, msg.stream, msg.ack)
    elseif msg isa _StreamChunk
        http_stream_chunk(io, st, msg.bytes, msg.ack)
    else
        http_stream_end(io, st)
    end
    return
end

function _sockets_connection(io::SocketsIO, st::HTTPConn{Sockets.TCPSocket},
                             entry::SocketsEntry)
    id = objectid(st.handle)
    try
        while !st.retired && io.server.runtime.running[]
            if st.phase == :streaming
                # Consume the next head/chunk/terminal message; the write below
                # completes it and acks the worker.
                _sockets_deliver(io, st, take!(entry.reply))
            elseif st.phase != :awaiting
                buf = entry.rbuf
                nread = try
                    Base.wait_readnb(entry.sock, 1)
                    avail = bytesavailable(entry.sock)
                    avail <= 0 ? 0 :
                        readbytes!(entry.sock, buf, min(avail, length(buf)))
                catch
                    break
                end
                nread == 0 && break

                st.inflight = :none
                GC.@preserve buf http_on_read(io, st, pointer(buf), nread)
            end

            # A handler may run on a worker thread; wait for its reply before
            # touching this connection's state again.
            if st.phase == :awaiting && !st.retired
                _sockets_deliver(io, st, take!(entry.reply))
            end

            # Clear `inflight` first, mirroring the uring adapter's completion
            # handler: `http_on_write`/`http_stream_end` treat `:none` as "no
            # operation outstanding" when deciding to resume the connection.
            while entry.wrote > 0 && !st.retired
                n = entry.wrote
                entry.wrote = 0
                st.inflight = :none
                http_on_write(io, st, n)
            end
        end
    catch err
        if io.server.runtime.running[]
            _safe_log!(io.server.logger, Warn,
                 "sockets connection error: $(sprint(showerror, err))")
        end
    finally
        if !entry.released && haskey(io.states, id)
            entry.released = true
            http_finalize(io, st)
        end
    end
    return
end

# Driver

function _sockets_accept_loop(io::SocketsIO)
    while io.server.runtime.running[]
        sock = try
            Sockets.accept(io.listener)
        catch
            break
        end

        if Threads.atomic_add!(io.server.runtime.conn_count, 1) + 1 >
           io.server.config.max_connections
            Threads.atomic_sub!(io.server.runtime.conn_count, 1)
            _report_shed(io)
            try
                write(sock, _SHED_503_BYTES)
                flush(sock)
            catch
            end
            close(sock)
            continue
        end
        _telemetry_connection!(io, 1)

        st = isempty(io.free) ? HTTPConn(sock; max_headers=io.cfg.max_headers) : pop!(io.free)
        st.handle = sock
        http_reset!(st)
        st.deadline = time() + io.cfg.header_timeout_ms / 1000
        st.inflight = :read

        id = objectid(sock)
        entry = SocketsEntry(sock, 0, false,
                             Channel{_OutboundMsg{_SocketsConn}}(1), UInt8[],
                             Vector{UInt8}(undef, _SOCKETS_READ_CHUNK))
        io.states[id] = st
        io.entries[id] = entry
        @async _sockets_connection(io, st, entry)
    end
    return
end

"""Sweeps deadlines, then on shutdown stops accepting, retires every
connection, and waits for release (forced after `shutdown_timeout`)."""
function _sockets_drain_loop(io::SocketsIO)
    while io.server.runtime.running[]
        now = time()
        for st in _sockets_snapshot!(io)
            (st.retired || !http_expired(st, now)) || http_retire(io, st)
        end
        sleep(0.1)
    end

    isopen(io.listener) && close(io.listener)
    io.stop_time = time()
    deadline = io.stop_time + io.server.config.shutdown_timeout

    # Retire everything except handlers/streams still running on an async
    # executor; those get until the deadline to report back.
    while !isempty(io.states) && time() < deadline
        for st in _sockets_snapshot!(io)
            (st.retired || st.phase == :awaiting || st.phase == :streaming) && continue
            http_retire(io, st)
        end
        sleep(0.05)
    end
    for st in _sockets_snapshot!(io)
        st.retired || http_finalize(io, st)
    end
    return
end

"""Resolve a listen host: an IP literal directly, or a hostname preferring IPv4."""
function _resolve_listen_addr(host::AbstractString)
    try
        return parse(Sockets.IPAddr, host)
    catch
    end
    for T in (Sockets.IPv4, Sockets.IPv6)
        try
            return Sockets.getaddrinfo(String(host), T)
        catch
        end
    end
    error("sockets backend could not resolve host $(repr(host))")
end

function _start_sockets_workers(server::Server)
    addr = _resolve_listen_addr(server.config.host)
    listener = try
        Sockets.listen(addr, server.config.port; backlog=server.config.backlog)
    catch e
        error("sockets backend failed to listen on " *
              "$(server.config.host):$(server.config.port): $e")
    end
    _safe_log!(server.logger, Info,
         "sockets backend listening on $(server.config.host):$(server.config.port)")

    io = SocketsIO(server, listener)
    accept_task = @async _sockets_accept_loop(io)
    drain_task = @async _sockets_drain_loop(io)
    wait(accept_task)
    wait(drain_task)
    return
end
