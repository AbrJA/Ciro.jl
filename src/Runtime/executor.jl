# AsyncExecutor — run slow handlers off the event-loop thread

"""
    AsyncExecutor(; worker_threads=2, max_pending=256)

Runs handlers on a bounded pool of worker tasks so slow handlers do not block
an event-loop thread. `Server` starts and stops the workers; requests are
copied before they cross the boundary. When more than `max_pending` handlers
are queued or running, new requests are shed with `503 Service Unavailable`
and `Retry-After: 1`.

Workers are ordinary Julia tasks, so run the server with more threads than
`nworkers` (for example `julia --threads=4` with `nworkers=2`) to reserve
capacity for handlers. `shed_count`/`pending_count` expose the executor's
counters for metrics and tests.

!!! note
    Handlers run to completion: 0.1.0 has no handler cancellation or per-handler
    timeout, and `stop_executor!` does not wait for running handlers (only
    queued jobs are drained with 503). `Server`'s `stream_timeout_ms` bounds
    streaming responses and `shutdown_timeout` bounds connection draining, not
    running handler tasks. Enforce timeouts inside handlers for external calls.

!!! note
    Handler code runs in the world age captured at `start!`. Redefining a
    handler method while a server is running does not affect that server;
    call `stop!` and `start!` again to pick up newly defined methods.
"""
struct AsyncJob{Ctx,Cat,Rep,H}
    handler :: H
    ctx     :: Ctx
    catcher :: Cat
    reply   :: Rep
end

mutable struct AsyncExecutor <: AbstractExecutor
    jobs        :: Channel{AsyncJob}
    running     :: Threads.Atomic{Bool}
    pending     :: Threads.Atomic{Int}
    max_pending :: Int
    shed        :: Threads.Atomic{Int}
    nworkers    :: Int
    workers     :: Vector{Task}
    telemetry   :: Union{Nothing,AbstractTelemetry}
end

_jobs_channel() = Channel{AsyncJob}(Inf)

function AsyncExecutor(; worker_threads::Int=2, max_pending::Int=256)
    worker_threads > 0 || throw(ArgumentError("worker_threads must be positive"))
    max_pending > 0 || throw(ArgumentError("max_pending must be positive"))
    return AsyncExecutor(_jobs_channel(), Threads.Atomic{Bool}(false),
                         Threads.Atomic{Int}(0), max_pending,
                         Threads.Atomic{Int}(0), worker_threads, Task[], nothing)
end

isasync(::AsyncExecutor)::Bool = true

"Number of requests shed with 503 since startup."
shed_count(ex::AsyncExecutor)::Int = ex.shed[]
shed_count(::AbstractExecutor)::Int = 0

"Number of handlers queued or running."
pending_count(ex::AsyncExecutor)::Int = ex.pending[]
pending_count(::AbstractExecutor)::Int = 0

@inline function _telemetry_pending!(ex::AsyncExecutor, delta::Int)
    t = ex.telemetry
    t === nothing && return
    telemetry_active(t) || return
    telemetry_pending!(t, delta)
    return
end

@inline function _telemetry_shed!(ex::AsyncExecutor)
    t = ex.telemetry
    t === nothing && return
    telemetry_active(t) || return
    telemetry_shed!(t)
    return
end

function _start_async_executor!(ex::AsyncExecutor)
    ex.running[] && return ex
    jobs = _jobs_channel()
    ex.jobs = jobs
    # Do not reset `pending` here: a handler from a previous start! may still
    # be running (stop_executor! does not await it) and will decrement it on
    # completion; resetting would let that decrement drive the counter negative.
    ex.running[] = true
    ex.workers = [Threads.@spawn _async_worker(ex, jobs) for _ in 1:ex.nworkers]
    return ex
end

start_executor!(ex::AsyncExecutor) = _start_async_executor!(ex)

function start_executor!(ex::AsyncExecutor, telemetry::AbstractTelemetry)
    ex.telemetry = telemetry isa NullTelemetry ? nothing : telemetry
    return _start_async_executor!(ex)
end

"""Stop accepting jobs and close the queue. Running handlers are not awaited;
hung handlers must not be able to wedge server shutdown. Jobs still queued at
stop time are shed with 503 so their callers are not left waiting."""
function stop_executor!(ex::AsyncExecutor)
    ex.running[] || return ex
    ex.running[] = false
    isopen(ex.jobs) && close(ex.jobs)
    while isready(ex.jobs)
        job = try
            take!(ex.jobs)
        catch
            break
        end
        reply = job.reply
        Threads.atomic_sub!(ex.pending, 1)
        _telemetry_pending!(ex, -1)
        Threads.atomic_add!(ex.shed, 1)
        _telemetry_shed!(ex)
        try
            # Replies are per-request callbacks and may be created after the
            # worker task; invoke in the latest world.
            Base.invokelatest(reply, _shed_response())
        catch
        end
    end
    empty!(ex.workers)
    return ex
end

@noinline function _execute_job(job::AsyncJob{Ctx,Cat,Rep,H}) where {Ctx,Cat,Rep,H}
    ctx = job.ctx
    catcher = job.catcher
    reply = job.reply
    return try
        r = job.handler(ctx)
        # `Stream` is handed to the adapter, which frames chunks.
        r isa Stream ? r : (r isa Response ? r : text(string(r)))
    catch err
        _safe_intercept(catcher, err, ctx.request)
    end
end

function _async_worker(ex::AsyncExecutor, jobs::Channel)
    while ex.running[]
        job = try
            take!(jobs)
        catch
            break
        end
        response = try
            _execute_job(job)
        catch
            fail(500, "Internal Server Error")
        end
        Threads.atomic_sub!(ex.pending, 1)
        _telemetry_pending!(ex, -1)
        try
            Base.invokelatest(job.reply, response)
        catch
        end
    end
    return
end

@noinline _shed_response()::Response =
    Response(503, ("Content-Type" => "text/plain", "Retry-After" => "1"),
             "Service Unavailable")

function _submit_async!(ex::AsyncExecutor, catcher, handler, ctx::RequestContext, reply)
    if !ex.running[]
        Threads.atomic_add!(ex.shed, 1)
        _telemetry_shed!(ex)
        reply(_shed_response())
        return false
    end
    queued = Threads.atomic_add!(ex.pending, 1) + 1
    if queued > ex.max_pending
        Threads.atomic_sub!(ex.pending, 1)
        Threads.atomic_add!(ex.shed, 1)
        _telemetry_shed!(ex)
        reply(_shed_response())
        return false
    end
    # Publish the pending gauge before the job can be taken and completed by
    # a worker, so the worker's `-1` cannot precede this `+1`.
    _telemetry_pending!(ex, 1)
    try
        put!(ex.jobs, AsyncJob(handler, ctx, catcher, reply))
    catch err
        Threads.atomic_sub!(ex.pending, 1)
        _telemetry_pending!(ex, -1)
        err isa InvalidStateException || rethrow()
        Threads.atomic_add!(ex.shed, 1)
        _telemetry_shed!(ex)
        reply(_shed_response())
        return false
    end
    return true
end

# Async execution needs the callback path (`dispatch_async` via `Server`), so
# fail loudly instead of silently blocking a synchronous dispatch call.
execute!(::AsyncExecutor, endpoint, ctx::RequestContext) =
    error("AsyncExecutor requires the callback dispatch path; use Server")
