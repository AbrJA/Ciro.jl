#!/usr/bin/env julia
# End-to-end latency/throughput benchmark (informational, local baseline).
#
# Spawns a real Ciro server subprocess and drives it with keep-alive HTTP/1.1
# connections from a Julia client using libuv sockets. Reports throughput,
# p50/p95/p99 latency and client errors. This is intentionally dependency-free
# (no oha/wrk) and not a hard CI gate: shared runners are too noisy for latency
# ceilings. Use benchmarks/run_bench.sh + oha for cross-server comparisons.
#
# Usage:
#   julia --project=. benchmarks/e2e_bench.jl [options]
# Options (also accepted as --key=value):
#   --backend=auto|uring|sockets   server backend (default: auto)
#   --threads=4                    server Julia threads
#   --workers=0                    server event-loop workers (0 = server default)
#   --connections=64               concurrent keep-alive connections
#   --duration=5                   measurement seconds
#   --warmup=1                     warmup seconds
#   --path=/users/42               request path (routes: / and /users/:id)
#   --port=0                       listen port (0 = pick a free-ish port)
#   --timeout=10                   client grace seconds after duration

using Sockets

function parse_args(args)
    opts = Dict{String,String}(
        "backend" => "auto",
        "threads" => "4",
        "workers" => "0",
        "connections" => "64",
        "duration" => "5",
        "warmup" => "1",
        "path" => "/users/42",
        "port" => "0",
        "timeout" => "10",
    )
    i = 1
    while i <= length(args)
        a = args[i]
        if startswith(a, "--")
            body = a[3:end]
            if occursin('=', body)
                k, v = split(body, '='; limit=2)
                haskey(opts, k) || error("unknown option --$k")
                opts[k] = v
            else
                haskey(opts, body) || error("unknown option --$body")
                i < length(args) || error("missing value for --$body")
                opts[body] = args[i + 1]
                i += 1
            end
        else
            error("unexpected argument $a")
        end
        i += 1
    end
    return opts
end

const _CL_RE = r"(?i)content-length:\s*(\d+)"

function read_response(sock)
    head = readuntil(sock, "\r\n\r\n")
    m = match(_CL_RE, head)
    n = m === nothing ? 0 : parse(Int, m.captures[1])
    n > 0 && read(sock, n)
    return nothing
end

function wait_ready(port::Int, proc, path::String, timeout::Float64=15.0)
    deadline = time() + timeout
    while time() < deadline
        process_exited(proc) && error("server subprocess exited before listening on :$port")
        sock = try
            connect(IPv4("127.0.0.1"), port)
        catch
            nothing
        end
        if sock !== nothing
            try
                write(sock, "GET $path HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
                read_response(sock)
                close(sock)
                return
            catch
                try
                    close(sock)
                catch
                end
            end
        end
        sleep(0.05)
    end
    error("server did not answer on :$port within $(timeout)s")
end

const _SERVER_SRC = """
using Ciro
router = Trie()
get!(router, "/", _ -> text("ok"))
get!(router, "/users/:id", ctx -> text("User: " * String(param(ctx, :id))))
server = Server(; router, port=\$PORT, host="127.0.0.1", backend=:\$BACKEND)
start!(server; nworkers=\$WORKERS)
"""

function start_server(port::Int, backend::String, threads::Int, workers::Int)
    project = Base.active_project()
    project === nothing && error("no active project; run from the Ciro checkout")
    src = replace(_SERVER_SRC,
                  "\$PORT" => string(port),
                  "\$BACKEND" => backend,
                  "\$WORKERS" => string(workers))
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$project --threads=$threads -e $src`
    return run(pipeline(cmd; stdout=devnull, stderr=devnull); wait=false)
end

function client_loop(port::Int, path::String, warmup::Float64, duration::Float64)
    sock = connect(IPv4("127.0.0.1"), port)
    samples = Float64[]
    errors = 0
    request = "GET $path HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n"
    try
        start_time = time()
        measure_at = start_time + warmup
        stop_at = measure_at + duration
        while true
            now = time()
            now >= stop_at && break
            t0 = time_ns()
            try
                write(sock, request)
                read_response(sock)
            catch
                errors += 1
                break
            end
            dt_ms = (time_ns() - t0) / 1e6
            now >= measure_at && push!(samples, dt_ms)
        end
    finally
        close(sock)
    end
    return samples, errors
end

function percentile(sorted::Vector{Float64}, p::Float64)
    isempty(sorted) && return NaN
    idx = clamp(ceil(Int, p * length(sorted)), 1, length(sorted))
    return sorted[idx]
end

function main(args)
    opts = parse_args(args)
    port = parse(Int, opts["port"])
    port == 0 && (port = 18000 + (getpid() % 20000))
    backend = opts["backend"]
    threads = parse(Int, opts["threads"])
    workers = parse(Int, opts["workers"])
    connections = parse(Int, opts["connections"])
    duration = parse(Float64, opts["duration"])
    warmup = parse(Float64, opts["warmup"])
    timeout = parse(Float64, opts["timeout"])
    path = opts["path"]

    connections > 0 || error("connections must be positive")
    duration > 0 || error("duration must be positive")
    warmup >= 0 || error("warmup must be >= 0")

    proc = start_server(port, backend, threads, workers)
    try
        wait_ready(port, proc, path)
        tasks = [(@async client_loop(port, path, warmup, duration))
                 for _ in 1:connections]
        deadline = duration + warmup + timeout
        timedwait(() -> all(istaskdone, tasks), deadline) == :ok ||
            error("benchmark client timed out after $(deadline)s")

        all_samples = Float64[]
        errors = 0
        for t in tasks
            samples, errs = fetch(t)
            append!(all_samples, samples)
            errors += errs
        end
        sort!(all_samples)
        n = length(all_samples)
        rps = n / duration
        println("backend=", backend, " threads=", threads, " workers=", workers,
                " connections=", connections, " path=", path,
                " duration=", duration, "s")
        println("requests=", n, " errors=", errors, " throughput=",
                round(rps; digits=1), " req/s")
        println("latency_ms p50=", round(percentile(all_samples, 0.50); digits=3),
                " p95=", round(percentile(all_samples, 0.95); digits=3),
                " p99=", round(percentile(all_samples, 0.99); digits=3),
                " max=", isempty(all_samples) ? NaN :
                    round(maximum(all_samples); digits=3))
        (n > 0 && errors == 0) || exit(1)
    finally
        kill(proc, 9)
        try
            wait(proc)
        catch
        end
    end
end

main(ARGS)
