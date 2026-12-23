"""
    Runtime

Transport-independent request pipeline and async executor. Composes router,
executor and error handling without depending on any I/O backend.
"""
module Runtime

using ..Interface
using ..Interface: Request, RequestContext, Response, RouteResult,
                   matched, not_found, method_not_allowed, Methods, text, fail,
                   route, route!, execute!, intercept
import ..Interface: execute!, isasync, start_executor!, stop_executor!
import PicoHTTPParser

export dispatch, dispatch_async
export AsyncExecutor, shed_count, pending_count

include("executor.jl")

const _ALLOW_ALL = Methods.allow_header(0x7f)

# Dispatch

"""
    dispatch(router, executor, catcher, request) -> Response

The single request→response pipeline: route lookup, executor invocation and
error interception. No I/O happens here; `Server` backends and direct callers
all go through this function.

The 5-argument form accepts a reusable route-capture scratch
(`Vector{Pair{Symbol,UnitRange{Int}}}`); backends pass their per-connection
scratch so routing does not allocate.
"""
function dispatch(router::AbstractRouter, executor::AbstractExecutor,
                  catcher::AbstractCatcher, request::Request)::Response
    return dispatch(router, executor, catcher, request,
                    Pair{Symbol,UnitRange{Int}}[])
end

function dispatch(router::AbstractRouter, executor::AbstractExecutor,
                  catcher::AbstractCatcher, request::Request,
                  captures::Vector{Pair{Symbol,UnitRange{Int}}})::Response
    return dispatch(router, executor, catcher, request, captures, nothing)
end

function dispatch(router::AbstractRouter, executor::AbstractExecutor,
                  catcher::AbstractCatcher, request::Request,
                  captures::Vector{Pair{Symbol,UnitRange{Int}}},
                  result::Union{Nothing,RouteResult})::Response
    method = Methods.from_string(request.method)
    if method == Methods.UNKNOWN
        return fail(501, "Not Implemented")
    end
    if request.path == "*"
        (isempty(request.query) && method == Methods.OPTIONS) ||
            return fail(400, "Bad Request")
        return Response(200, ("Allow" => _ALLOW_ALL,), "")
    end
    if result === nothing
        result = route!(router, method, request.path, captures)
    end

    not_found(result) && return fail(404, "Not Found")

    if method_not_allowed(result)
        allow_str = Methods.allow_header(result.allowed)
        return Response(405, ("Allow" => allow_str, "Content-Type" => "text/plain"),
                        "Method Not Allowed")
    end

    handler = result.handler
    params = result.params
    if params === ()
        return _invoke(executor, catcher, handler, RequestContext(request, ()))
    elseif params isa Vector{Pair{Symbol,UnitRange{Int}}}
        return _invoke(executor, catcher, handler, RequestContext(request, params))
    elseif params isa Vector{Pair{Symbol,String}}
        return _invoke(executor, catcher, handler, RequestContext(request, params))
    else
        return _invoke(executor, catcher, handler, RequestContext(request, params))
    end
end

dispatch(router::AbstractRouter, executor::AbstractExecutor,
         catcher::AbstractCatcher, request::PicoHTTPParser.Request)::Response =
    dispatch(router, executor, catcher, Request(request))

"""
    dispatch_async(router, executor, catcher, request, reply) -> Bool

Callback pipeline used by I/O backends. `reply` is called exactly once either
way. Returns `true` when the request was submitted to an asynchronous executor
and `reply` will be invoked later, possibly from another thread. Returns
`false` when `reply` was already invoked synchronously before this function
returned: synchronous executors, early 501/OPTIONS*/404/405 responses, or
overload/stopped-executor shedding. The request's views must remain valid for
the duration of this call; the asynchronous path copies the request before
returning.
"""
function dispatch_async(router::AbstractRouter, executor::AbstractExecutor,
                        catcher::AbstractCatcher, request::Request, reply)::Bool
    return dispatch_async(router, executor, catcher, request, reply,
                          Pair{Symbol,UnitRange{Int}}[])
end

function dispatch_async(router::AbstractRouter, executor::AbstractExecutor,
                        catcher::AbstractCatcher, request::Request, reply,
                        captures::Vector{Pair{Symbol,UnitRange{Int}}})::Bool
    return dispatch_async(router, executor, catcher, request, reply, captures, nothing)
end

function dispatch_async(router::AbstractRouter, executor::AbstractExecutor,
                        catcher::AbstractCatcher, request::Request, reply,
                        captures::Vector{Pair{Symbol,UnitRange{Int}}},
                        result::Union{Nothing,RouteResult})::Bool
    method = Methods.from_string(request.method)
    if method == Methods.UNKNOWN
        reply(fail(501, "Not Implemented"))
        return false
    end
    if request.path == "*"
        if isempty(request.query) && method == Methods.OPTIONS
            reply(Response(200, ("Allow" => _ALLOW_ALL,), ""))
        else
            reply(fail(400, "Bad Request"))
        end
        return false
    end
    if !isasync(executor)
        reply(dispatch(router, executor, catcher, request, captures, result))
        return false
    end

    if result === nothing
        result = route!(router, method, request.path, captures)
    end

    if not_found(result)
        reply(fail(404, "Not Found"))
        return false
    end

    if method_not_allowed(result)
        allow_str = Methods.allow_header(result.allowed)
        reply(Response(405, ("Allow" => allow_str, "Content-Type" => "text/plain"),
                       "Method Not Allowed"))
        return false
    end

    # Copy-on-escape: the request's views die when the connection buffer is
    # advanced, which the caller does right after this function returns.
    ctx = copy(RequestContext(request, result.params))
    return _submit_async!(executor, catcher, result.handler, ctx, reply)
end

dispatch_async(router::AbstractRouter, executor::AbstractExecutor,
               catcher::AbstractCatcher, request::PicoHTTPParser.Request,
               reply)::Bool =
    dispatch_async(router, executor, catcher, Request(request), reply)

@noinline function _invoke(executor::AbstractExecutor, catcher::AbstractCatcher,
                           endpoint, ctx::RequestContext)::Response
    try
        response = execute!(executor, endpoint, ctx)
        response isa Stream &&
            throw(ArgumentError("streaming responses require AsyncExecutor"))
        return response isa Response ? response : text(string(response))
    catch err
        return intercept(catcher,
                         err isa Exception ? err : ErrorException(string(err)),
                         ctx.request)
    end
end

end # module Runtime
