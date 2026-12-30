# Engine — io_uring instance lifecycle and I/O operations

"""
    init_engine(port; host="0.0.0.0", backlog=8192, queue_depth=4096) -> Union{Engine,Nothing}

Initialize an io_uring engine bound to `host:port`. `host` must be an IPv4
literal; `"0.0.0.0"` binds all interfaces. The server socket uses SO_REUSEADDR +
SO_REUSEPORT, so multiple engines can share one port (thread-per-core).

Returns `nothing` if initialization fails.
"""
function init_engine(port::Integer; host::AbstractString="0.0.0.0",
                     backlog::Integer=8192, queue_depth::Integer=4096)::Union{Engine,Nothing}
    _LIB_AVAILABLE[] || error(native_library_error())
    ptr = ccall((:init_engine, _LIB), Ptr{Cvoid}, (Cstring, Cint, Cint, Cint),
                host, Cint(port), Cint(backlog), Cint(queue_depth))
    ptr == C_NULL && return nothing
    return Engine(ptr, port)
end

"""
    close_engine!(engine::Engine)

Tear down the io_uring ring and close the server socket.
"""
function close_engine!(engine::Engine)
    engine.ptr == C_NULL && return nothing
    ccall((:cleanup_engine, _LIB), Cvoid, (Ptr{Cvoid},), engine.ptr)
    engine.ptr = C_NULL
    nothing
end

# Queue Operations
# All return 0 on success and -1 when the operation could not be queued;
# callers must treat -1 as a fatal connection error, never ignore it. Call
# submit!() to flush unless the operation submits internally (accepts do).

"""Queue a multishot accept (kernel 5.19+). One SQE serves multiple accepts."""
@inline function queue_multishot_accept!(engine::Engine, conn::Connection)::Cint
    ccall((:queue_multishot_accept, _LIB), Cint, (Ptr{Cvoid}, Ptr{Cvoid}), engine.ptr, conn.ptr)
end

"""
    queue_write!(engine, conn, data::Ptr{UInt8}, len) -> Cint

Queue a write from `data` (len bytes). The caller MUST keep the data alive
until the write completion (CQE): wrap the call in `GC.@preserve buf` and keep
the buffer referenced from the connection's pending write (so it cannot be
released back to the buffer pool while a queued/partial write still points at
it). Short writes re-queue with the same buffer; never release it before the
final CQE.
"""
@inline function queue_write!(engine::Engine, conn::Connection, data::Ptr{UInt8}, len::Integer)::Cint
    ccall((:queue_write, _LIB), Cint,
        (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{UInt8}, Cint),
        engine.ptr, conn.ptr, data, Cint(len))
end

"""
    queue_wakeup_read!(engine) -> Cint

Queue a read on the engine's wake eventfd. Call `submit!` afterwards (except
when rearming during event handling: the loop submits at the end of the batch).
"""
@inline function queue_wakeup_read!(engine::Engine)::Cint
    ccall((:queue_wakeup_read, _LIB), Cint, (Ptr{Cvoid},), engine.ptr)
end

"""
    wake_engine!(engine) -> Cint

Wake an engine blocked in `wait_completion` from any thread by writing the
eventfd. Non-blocking; a saturated counter (already awake) counts as success.
"""
@inline function wake_engine!(engine::Engine)::Cint
    ccall((:wake_engine, _LIB), Cint, (Ptr{Cvoid},), engine.ptr)
end

# Submission & Completion

"""Submit all pending SQEs to the kernel. Returns number submitted."""
@inline function submit!(engine::Engine)::Cint
    ccall((:submit_pending, _LIB), Cint, (Ptr{Cvoid},), engine.ptr)
end

"""
    wait_completion(engine; timeout_ms=10) -> Union{CompletionEvent, Nothing}

Block until a completion arrives or timeout expires.
Returns `nothing` on timeout (no event ready).
"""
@inline function wait_completion(engine::Engine; timeout_ms::Integer=10)::Union{CompletionEvent, Nothing}
    res = Ref{Cint}(0)
    flags = Ref{Cuint}(0)
    conn_ptr = ccall((:wait_completion, _LIB), Ptr{Cvoid},
        (Ptr{Cvoid}, Ref{Cint}, Ref{Cuint}, Cint), engine.ptr, res, flags, Cint(timeout_ms))
    conn_ptr == C_NULL && return nothing
    op = ccall((:get_conn_op_type, _LIB), Cint, (Ptr{Cvoid},), conn_ptr)
    return CompletionEvent(conn_ptr, res[], EventType(op), UInt32(flags[]))
end

"""
    poll_completion(engine) -> Union{CompletionEvent, Nothing}

Non-blocking peek at the next completion. Returns `nothing` if none ready.
"""
@inline function poll_completion(engine::Engine)::Union{CompletionEvent, Nothing}
    res = Ref{Cint}(0)
    flags = Ref{Cuint}(0)
    conn_ptr = ccall((:poll_completion, _LIB), Ptr{Cvoid},
        (Ptr{Cvoid}, Ref{Cint}, Ref{Cuint}), engine.ptr, res, flags)
    conn_ptr == C_NULL && return nothing
    op = ccall((:get_conn_op_type, _LIB), Cint, (Ptr{Cvoid},), conn_ptr)
    return CompletionEvent(conn_ptr, res[], EventType(op), UInt32(flags[]))
end

"""
    accept_and_queue_read!(engine, conn, client_fd) -> Cint

Combined: set fd on conn + queue read. One ccall instead of 3.
"""
@inline function accept_and_queue_read!(engine::Engine, conn::Connection, client_fd::Cint)::Cint
    ccall((:accept_and_queue_read, _LIB), Cint,
        (Ptr{Cvoid}, Ptr{Cvoid}, Cint), engine.ptr, conn.ptr, client_fd)
end

"""
    queue_read_reuse!(engine, conn) -> Cint

Queue read reusing same conn (keep-alive). One ccall.
"""
@inline function queue_read_reuse!(engine::Engine, conn::Connection)::Cint
    ccall((:queue_read_reuse, _LIB), Cint, (Ptr{Cvoid}, Ptr{Cvoid}), engine.ptr, conn.ptr)
end
