#!/usr/bin/env julia
# Ciro.jl benchmark server — mirrors khttp routes for apples-to-apples comparison.
#
# Run directly with:   julia --threads=4 --project=. benchmarks/ciro_bench.jl
# Or via run_bench.sh with CIRO_PORT / CIRO_BACKEND environment variables.
# CIRO_WORKERS selects the uring engine count (0 = server default = nthreads).
using Ciro

port = parse(Int, get(ENV, "CIRO_PORT", "8080"))
backend = Symbol(get(ENV, "CIRO_BACKEND", "auto"))
host = get(ENV, "CIRO_HOST", "0.0.0.0")
workers = parse(Int, get(ENV, "CIRO_WORKERS", "0"))
executor_name = Symbol(lowercase(get(ENV, "CIRO_EXECUTOR", "sync")))
executor = if executor_name === :async
    AsyncExecutor(;
        worker_threads=parse(Int, get(ENV, "CIRO_ASYNC_WORKERS", "2")),
        max_pending=parse(Int, get(ENV, "CIRO_ASYNC_PENDING", "256")))
elseif executor_name === :sync
    SyncExecutor()
else
    error("CIRO_EXECUTOR must be sync or async, got :$executor_name")
end

# Same semantics as khttp/src/main.rs: empty body on / and POST /user,
# parameter echo on GET /user/:id, Content-Type: text/plain.
const _PLAIN = ("Content-Type" => "text/plain",)
index(_) = Response(200, _PLAIN, "")
get_user(ctx) = Response(200, _PLAIN, String(param(ctx, :id)))
post_user(_) = Response(200, _PLAIN, "")

router = Trie()
get!(router, "/", index)
get!(router, "/user/:id", get_user)
post!(router, "/user", post_user)

server = Server(; router, port, host, backend, executor)
println("Ciro.jl benchmark server listening on :$port " *
        "(backend=:$backend, executor=:$executor_name, workers=$workers)")
start!(server; nworkers=workers)
