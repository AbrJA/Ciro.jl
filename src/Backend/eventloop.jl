# Event Loop — composable, users provide their own handler

"""
    run_eventloop!(handler, engine; running=Ref(true), batch_size=64,
                   on_tick=nothing, drain=nothing)

Run the io_uring completion loop. For each completion, calls:

    handler(event::CompletionEvent)

Additionally, after every loop iteration (including timeouts), calls
`on_tick()` if provided, then submits any operations it queued. `on_tick`
enables deadline sweeps, heartbeats, and cross-thread reply delivery without
a second task.

When `running[]` becomes false the loop exits immediately, unless a `drain`
function is provided: then it keeps running until `drain()` returns true
(typically because every connection has been released), letting in-flight
writes flush before the engine is closed.

The handler is responsible for interpreting events (accept → configure + read,
read → parse + write, write → recycle or close).
"""
@inline function _submit!(engine::Engine)::Nothing
    status = submit!(engine)
    status < 0 && error("Ciro: io_uring_submit failed with error $status")
    return nothing
end

function run_eventloop!(handler::H, engine::Engine;
                        running::Threads.Atomic{Bool}=Threads.Atomic{Bool}(true),
                        batch_size::Int=64,
                        on_tick::T=nothing,
                        drain::D=nothing) where {H, T, D}
    while running[] || (drain !== nothing && !drain())
        event = wait_completion(engine; timeout_ms=5)

        if event !== nothing
            handler(event)
            for _ in 2:batch_size
                next = poll_completion(engine)
                next === nothing && break
                handler(next)
            end
            _submit!(engine)
        end

        on_tick === nothing || on_tick()

        # `on_tick` may queue new operations (e.g. responses produced by worker
        # threads); submit them even when no completion arrived this iteration.
        _submit!(engine)

        # Yield so the Julia scheduler can run other tasks (interrupts, GC,
        # test clients) on this thread. The 5ms wait timeout bounds latency.
        yield()
    end
    nothing
end

"""
    run_eventloop_threaded!(handler_factory, port; nthreads=Threads.nthreads(),
                            queue_depth=4096, host="0.0.0.0", backlog=8192,
                            running=Threads.Atomic{Bool}(true))

Multi-threaded event loop: spawns one io_uring engine per thread (each bound to
the same port via SO_REUSEPORT). The kernel distributes connections across
engines.

The `handler_factory` is called once per thread as `handler_factory(engine, tid)`
and must return a tuple `(handler, on_tick, drain)` or
`(handler, on_tick, drain, on_close)`, where `handler` is called for each
`CompletionEvent`, `on_tick` (may be `nothing`) is called after every loop
iteration, `drain` (may be `nothing`) is polled instead of exiting once
`running[]` is false — return `true` when shutdown is complete — and `on_close`
(optional, may be `nothing`) runs before the engine is closed (on both normal
exit and fatal error). The hook receives the engine, must not mask the original
error, and may call `close_engine!` itself to sequence ring teardown before
releasing buffers that pending SQEs referenced; the driver still guarantees a
final idempotent `close_engine!`.

# Example
```julia
running = Threads.Atomic{Bool}(true)
run_eventloop_threaded!(port=8080, running=running) do engine, tid
    pool = ConnectionPool()
    accept_conn = create_connection()
    queue_multishot_accept!(engine, accept_conn)

    handler = event -> begin
        # per-event handling with captured thread-local state
    end
    on_tick = () -> nothing
    drain = () -> true
    return handler, on_tick, drain
end
```
"""
function run_eventloop_threaded!(handler_factory::F, port::Integer;
                                nthreads::Int=Threads.nthreads(),
                                queue_depth::Int=4096,
                                host::AbstractString="0.0.0.0",
                                backlog::Int=8192,
                                running::Threads.Atomic{Bool}=Threads.Atomic{Bool}(true)) where {F}
    nthreads > 0 || throw(ArgumentError("nthreads must be positive"))
    nthreads <= Threads.nthreads() ||
        throw(ArgumentError("nthreads=$nthreads exceeds Julia threads=$(Threads.nthreads())"))

    errors = Vector{Any}(undef, nthreads)
    fill!(errors, nothing)
    errlock = ReentrantLock()

    # `:static` keeps each engine task on its own Julia thread across the
    # loop's `yield()` points (plain `@spawn` tasks may migrate). Each engine
    # owns its ring, pools and connection tables, so thread-per-core is a real
    # invariant here, not just a scheduling hope.
    Threads.@threads :static for tid in 1:nthreads
        engine = nothing
        on_close = nothing
        try
            engine = init_engine(port; host, backlog, queue_depth)
            engine === nothing && error("[Thread $tid] Failed to init io_uring engine")
            hooks = handler_factory(engine, tid)
            if length(hooks) == 4
                handler, on_tick, drain, on_close = hooks
            elseif length(hooks) == 3
                handler, on_tick, drain = hooks
            else
                error("[Thread $tid] handler_factory must return 3 or 4 values")
            end
            run_eventloop!(handler, engine; running, on_tick, drain)
        catch err
            lock(errlock) do
                errors[tid] === nothing && (errors[tid] = err)
            end
            # Stop the sibling engines; they finish their drain and exit.
            running[] = false
        finally
            if on_close !== nothing
                try
                    on_close(engine)
                catch err
                    lock(errlock) do
                        errors[tid] === nothing && (errors[tid] = err)
                    end
                end
            end
            if engine !== nothing
                try
                    close_engine!(engine)
                catch err
                    lock(errlock) do
                        errors[tid] === nothing && (errors[tid] = err)
                    end
                end
            end
        end
    end

    for err in errors
        err === nothing || throw(err)
    end
    nothing
end
