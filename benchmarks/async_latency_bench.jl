#!/usr/bin/env julia
# Idle async reply latency + SSE chunk cadence probe.
#
# Measures the worker -> event-loop wake latency when the io_uring loop is
# otherwise idle: baseline relies on the completion-wait timeout (up to ~5 ms),
# so these numbers expose the wakeup path directly (informational, local).
#
# Usage:
#   julia --project=. benchmarks/async_latency_bench.jl [options]
# Options:
#   --backend=auto|uring|sockets
#   --threads=4
#   --requests=100
#   --handler-ms=2
#   --sse-chunks=8
#   --sse-delay-ms=2
#   --port=0

using Sockets

function parse_args(args)
    opts = Dict{String,String}(
        "backend" => "auto",
        "threads" => "4",
        "requests" => "100",
        "handler-ms" => "2",
        "sse-chunks" => "8",
        "sse-delay-ms" => "2",
        "port" => "0",
    )
    i = 1
    while i <= length(args)
        a = args[i]
        startswith(a, "--") || error("unexpected argument $a")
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
        i += 1
    end
    return opts
end

const _SRC = """
using Ciro
const HANDLER_MS = \$HANDLER_MS
const SSE_CHUNKS = \$SSE_CHUNKS
const SSE_DELAY_MS = \$SSE_DELAY_MS
router = Trie()
get!(router, "/", _ -> text("ok"))
get!(router, "/wake", _ -> (sleep(HANDLER_MS / 1000); text("ok")))
get!(router, "/ticks", _ -> sse() do send
    for i in 1:SSE_CHUNKS
        send("tick \$i"; event="tick")
        sleep(SSE_DELAY_MS / 1000)
    end
end)
server = Server(; router, port=\$PORT, host="127.0.0.1", backend=:\$BACKEND,
                executor=AsyncExecutor(worker_threads=2, max_pending=8))
start!(server; nworkers=2)
"""

function start_server(port, backend, threads, handler_ms, sse_chunks, sse_delay_ms)
    project = Base.active_project()
    project === nothing && error("run from the Ciro checkout")
    src = replace(_SRC,
                  "\$HANDLER_MS" => string(handler_ms),
                  "\$SSE_CHUNKS" => string(sse_chunks),
                  "\$SSE_DELAY_MS" => string(sse_delay_ms),
                  "\$PORT" => string(port),
                  "\$BACKEND" => backend)
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$project --threads=$threads -e $src`
    return run(pipeline(cmd; stdout=devnull, stderr=devnull); wait=false)
end

const _CL_RE = r"(?i)content-length:\s*(\d+)"

function read_http_response(sock)
    head = readuntil(sock, "\r\n\r\n")
    m = match(_CL_RE, head)
    n = m === nothing ? 0 : parse(Int, m.captures[1])
    n > 0 && read(sock, n)
    return nothing
end

function wait_ready(port, proc, timeout=20.0)
    deadline = time() + timeout
    while time() < deadline
        process_exited(proc) && error("server exited before listening on :$port")
        sock = try
            connect(IPv4("127.0.0.1"), port)
        catch
            nothing
        end
        if sock !== nothing
            try
                write(sock, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
                read_http_response(sock)
                close(sock)
                return
            catch
                try close(sock) catch end
            end
        end
        sleep(0.05)
    end
    error("server did not answer on :$port")
end

function percentile(sorted, p)
    isempty(sorted) && return NaN
    idx = clamp(ceil(Int, p * length(sorted)), 1, length(sorted))
    return sorted[idx]
end

function idle_latency(port, requests, pause=0.01)
    sock = connect(IPv4("127.0.0.1"), port)
    lat = Float64[]
    try
        req = "GET /wake HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n"
        for i in 1:requests
            t0 = time_ns()
            write(sock, req)
            read_http_response(sock)
            push!(lat, (time_ns() - t0) / 1e6)
            i < requests && sleep(pause)
        end
    finally
        close(sock)
    end
    sort!(lat)
    return lat
end

function sse_cadence(port, chunks)
    sock = connect(IPv4("127.0.0.1"), port)
    arrivals = Float64[]
    try
        write(sock, "GET /ticks HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
        readuntil(sock, "\r\n\r\n")
        while length(arrivals) < chunks
            line = try
                readline(sock)
            catch
                break
            end
            occursin("data: tick", line) && push!(arrivals, time())
        end
    finally
        close(sock)
    end
    gaps = diff(arrivals) .* 1000
    return arrivals, gaps
end

function main(args)
    opts = parse_args(args)
    port = parse(Int, opts["port"])
    port == 0 && (port = 18500 + getpid() % 15000)
    backend = opts["backend"]
    threads = parse(Int, opts["threads"])
    requests = parse(Int, opts["requests"])
    handler_ms = parse(Int, opts["handler-ms"])
    sse_chunks = parse(Int, opts["sse-chunks"])
    sse_delay_ms = parse(Int, opts["sse-delay-ms"])

    proc = start_server(port, backend, threads, handler_ms, sse_chunks, sse_delay_ms)
    try
        wait_ready(port, proc)
        lat = idle_latency(port, requests)
        arrivals, gaps = sse_cadence(port, sse_chunks)
        sort!(gaps)
        println("backend=", backend, " threads=", threads,
                " handler_ms=", handler_ms, " requests=", requests)
        println("idle_async_ms p50=", round(percentile(lat, 0.50); digits=3),
                " p95=", round(percentile(lat, 0.95); digits=3),
                " p99=", round(percentile(lat, 0.99); digits=3),
                " max=", round(maximum(lat); digits=3))
        println("sse_chunks=", length(arrivals),
                " inter_chunk_ms p50=", isempty(gaps) ? NaN : round(percentile(gaps, 0.50); digits=3),
                " p95=", isempty(gaps) ? NaN : round(percentile(gaps, 0.95); digits=3),
                " max=", isempty(gaps) ? NaN : round(maximum(gaps); digits=3),
                " expected_delay_ms=", sse_delay_ms)
        length(arrivals) == sse_chunks || exit(1)
        isempty(lat) && exit(1)
    finally
        kill(proc, 9)
        try wait(proc) catch end
    end
end

main(ARGS)
