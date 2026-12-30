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

server = Server(; router, port, host, backend)
println("Ciro.jl benchmark server listening on :$port (backend=:$backend, workers=$workers)")
start!(server; nworkers=workers)
