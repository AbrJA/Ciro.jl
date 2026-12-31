#!/usr/bin/env julia
# Hot-path allocation budgets. Exits non-zero on regression.
# Run with: julia --project=. benchmarks/alloc_bench.jl
using Ciro
using Ciro.HTTP: HTTPConn, _build_request, parse_request_head!, head_length, http_reset!
using Ciro.Runtime: dispatch
using Ciro.Interface: NullLogger, DefaultCatcher, SyncExecutor

failed = Ref(false)

function check(name::String, budget::Int, f)
    f()                     # warmup
    bytes = @allocated f()
    status = bytes <= budget ? "ok" : "OVER BUDGET"
    println(rpad(name, 28), lpad(bytes, 6), " B   budget ", lpad(budget, 5), " B   ", status)
    bytes <= budget || (failed[] = true)
    return
end

# Routing

router = Trie()
get!(router, "/fixed", _ -> text("ok"))
get!(router, "/users/:id::Int", _ -> text("u"))
post!(router, "/data", _ -> text("created"; status=201))
freeze!(router)

# Consume the result inside the measured closure: returning the non-isbits
# RouteResult across the measurement boundary boxes it on Julia < 1.12, which
# would measure the harness rather than routing.
check("route static", 64, () -> (res = route(router, Methods.GET, "/fixed"); matched(res) ? 1 : 0))
check("route param", 256, () -> (res = route(router, Methods.GET, "/users/42"); length(res.params)))

# The served path reuses a per-connection scratch: no allocation at all.
const _CAPTURES = Pair{Symbol,UnitRange{Int}}[]
check("route! static", 16, () -> (res = route!(router, Methods.GET, "/fixed", _CAPTURES); matched(res) ? 1 : 0))
check("route! param", 16, () -> (res = route!(router, Methods.GET, "/users/42", _CAPTURES); length(res.params)))

# Request construction (zero-copy views)

raw = Vector{UInt8}(
    "GET /users/42 HTTP/1.1\r\nHost: x\r\nAccept: */*\r\nUser-Agent: bench\r\n\r\n")
st = HTTPConn(nothing)
append!(st.rbuf, raw)
st.rlen = length(raw)
parse_request_head!(st.hbuf, st.rbuf) === :done || error("parse failed")
st.header_len = head_length(st.hbuf)

check("request build (views)", 800, () -> _build_request(st))

# Response builders

check("text response", 512, () -> text("hello"))
check("fail response", 512, () -> fail(404, "Not Found"))

# End-to-end synchronous pipeline: parse head + build request views + dispatch
# + serialize into a reused buffer. One budget per complete request so a
# regression anywhere on the path is caught even if no single microbench moves.

const _PIPE_ST = HTTPConn(nothing)
const _PIPE_BUF = Vector{UInt8}(undef, 4096)
const _PIPE_CATCHER = DefaultCatcher(NullLogger())
const _PIPE_EXEC = SyncExecutor()

function _pipeline_once(raw::Vector{UInt8}, router)
    st = _PIPE_ST
    http_reset!(st)
    append!(st.rbuf, raw)
    st.rlen = length(raw)
    parse_request_head!(st.hbuf, st.rbuf) === :done || error("parse failed")
    st.header_len = head_length(st.hbuf)
    req = _build_request(st)
    resp = dispatch(router, _PIPE_EXEC, _PIPE_CATCHER, req, st.captures)
    return Ciro.Core.serialize_response!(_PIPE_BUF, resp)
end

const _PIPE_GET_FIXED = Vector{UInt8}(
    "GET /fixed HTTP/1.1\r\nHost: x\r\nAccept: */*\r\nUser-Agent: bench\r\n\r\n")
const _PIPE_GET_PARAM = Vector{UInt8}(
    "GET /users/42 HTTP/1.1\r\nHost: x\r\nAccept: */*\r\nUser-Agent: bench\r\n\r\n")

check("pipeline static", 512, () -> _pipeline_once(_PIPE_GET_FIXED, router))
check("pipeline param", 512, () -> _pipeline_once(_PIPE_GET_PARAM, router))

# Native io_uring hot path: function pointers are resolved once in __init__,
# so per-call completion polling/submission stays allocation-free.
if Sys.islinux() && Ciro.io_uring_available()
    be = Ciro.Backend
    engine = be.init_engine(0)
    if engine !== nothing
        try
            be.wait_completion(engine; timeout_ms=0)
            be.poll_completion(engine)
            be.submit!(engine)
            check("uring wait_completion", 0,
                  () -> be.wait_completion(engine; timeout_ms=0))
            check("uring poll_completion", 0,
                  () -> be.poll_completion(engine))
            check("uring submit!", 0, () -> be.submit!(engine))
        finally
            be.close_engine!(engine)
        end
    end
end

exit(failed[] ? 1 : 0)
