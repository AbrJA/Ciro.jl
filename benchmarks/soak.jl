#!/usr/bin/env julia
# Mixed-traffic soak test (leak / recovery / wire stress).
#
# Spawns a real Ciro server subprocess and drives it with concurrent clients
# mixing keep-alive, close, CL/chunked POSTs, streams, async handlers,
# 404/400/413/431 rejections, partial-header aborts and peer RSTs. Samples the
# server's /status metrics, RSS and fd count, then verifies that clients saw
# no unexpected errors and connections/pending drain cleanly at the end.
#
# Usage:
#   julia --project=. benchmarks/soak.jl [options]
# Options (also accepted as --key=value):
#   --backend=auto|uring|sockets   server backend (default: auto)
#   --duration=60                  soak seconds
#   --connections=8                concurrent client tasks
#   --threads=4                    server Julia threads
#   --workers=2                    server event-loop workers
#   --port=0                       listen port (0 = pick a free-ish port)
#   --seed=20261230                deterministic client RNG seed
#   --timeout=15                   client grace seconds after duration
#
# On Linux it also checks RSS (/proc/<pid>/status) and fd count leak bounds.
# Run longer durations locally or via the scheduled CI workflow.

using Random
using Sockets
using Ciro

function parse_args(args)
    opts = Dict{String,String}(
        "backend" => "auto",
        "duration" => "60",
        "connections" => "8",
        "threads" => "4",
        "workers" => "2",
        "port" => "0",
        "seed" => "20261230",
        "timeout" => "15",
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

const _CL_RE = r"(?i)content-length:\s*(\d+)"i
const _CHUNKED_RE = r"(?i)transfer-encoding:\s*chunked"i
const _STATUS_RE = r"^HTTP/1\.[01] (\d{3})"

function _status_code(head::AbstractString)::Int
    m = match(_STATUS_RE, head)
    m === nothing && error("malformed response status line: $(repr(first(head, 40)))")
    return parse(Int, m.captures[1])
end

function _read_response(sock)
    head = readuntil(sock, "\r\n\r\n")
    isempty(head) && error("connection closed before response head")
    hs = String(head)
    if occursin(_CHUNKED_RE, hs)
        body = UInt8[]
        while true
            line = String(readuntil(sock, "\r\n"))
            isempty(line) && error("unexpected EOF in chunked response")
            n = parse(Int, strip(split(line, ';'; limit=2)[1]); base=16)
            if n == 0
                while !isempty(readuntil(sock, "\r\n"))
                end
                break
            end
            chunk = read(sock, n)
            length(chunk) == n || error("short chunked response")
            append!(body, chunk)
            readuntil(sock, "\r\n")
        end
        return hs, body
    end
    m = match(_CL_RE, hs)
    n = m === nothing ? 0 : parse(Int, m.captures[1])
    body = n > 0 ? read(sock, n) : UInt8[]
    n > 0 && length(body) != n && error("short Content-Length response")
    return hs, body
end

function _chunked_request(path::AbstractString, payload::String)
    body = UInt8[]; io = IOBuffer()
    n = ncodeunits(payload)
    if n == 0
        print(io, "0\r\n\r\n")
    else
        cut = max(1, n ÷ 2)
        first = payload[1:cut]
        second = payload[cut + 1:end]
        print(io, string(sizeof(first); base=16), "\r\n", first, "\r\n")
        isempty(second) || print(io, string(sizeof(second); base=16), "\r\n", second, "\r\n")
        print(io, "0\r\n\r\n")
    end
    return "POST $path HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n" *
           String(take!(io))
end

function _client_task(port::Int, id::Int, stop_at::Float64, seed::Int)
    rng = MersenneTwister(seed + id)
    ops = zeros(Int, 9)
    reqs = 0
    errs = 0
    sock = nothing
    while time() < stop_at
        op = rand(rng, 1:9)
        close_after = false
        expected = 200
        expected_body = nothing
        if op == 1
            raw = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            expected_body = "ok"
        elseif op == 2
            n = rand(rng, -1000:1000)
            raw = "GET /users/$n HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            expected_body = "id=$n"
        elseif op == 3
            raw = "GET /slow HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            expected_body = "slow"
        elseif op == 4
            raw = "GET /stream HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            expected_body = "chunk1\nchunk2\nchunk3\n"
        elseif op == 5
            raw = "GET /missing HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            expected = 404
        elseif op == 6
            payload = "echo-" * string(id) * "-" * string(reqs + 1)
            raw = "POST /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: " *
                  string(sizeof(payload)) * "\r\n\r\n" * payload
            expected_body = payload
        elseif op == 7
            payload = "chunk-" * string(id) * "-" * string(reqs + 1)
            raw = _chunked_request("/echo", payload)
            expected_body = payload
        elseif op == 8
            raw = "POST /tiny HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 32\r\n\r\n" *
                  repeat("x", 32)
            expected = 413
            close_after = true
        else
            if rand(rng, Bool)
                raw = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Big: " *
                      repeat("a", 2048) * "\r\n\r\n"
                expected = 431
            else
                raw = "GET / HTTP/1.1\r\n\r\n"
                expected = 400
            end
            close_after = true
        end

        try
            if sock === nothing || !isopen(sock)
                sock = Sockets.connect(IPv4("127.0.0.1"), port)
            end
            write(sock, raw)
            flush(sock)
            head, body = _read_response(sock)
            code = _status_code(head)
            code == expected || error("expected $expected got $code")
            if expected_body !== nothing && String(body) != expected_body
                get(ENV, "SOAK_DEBUG", "") == "1" &&
                    println("soak debug op=$op raw=$(repr(raw)) head=$(repr(head)) body=$(repr(String(body)))")
                error("body mismatch for op $op: $(repr(String(body)))")
            end
            reqs += 1
            ops[op] += 1
        catch err
            errs += 1
            get(ENV, "SOAK_DEBUG", "") == "1" &&
                println("soak client op=$op error: ", sprint(showerror, err))
            if sock !== nothing
                try close(sock) catch end
            end
            sock = nothing
        end
        if close_after && sock !== nothing
            try close(sock) catch end
            sock = nothing
        end
    end
    sock !== nothing && (try close(sock) catch end)
    return reqs, errs, ops
end

# Linux-only raw socket helpers for peer RST and partial-header aborts.
const _SOAK_AF_INET = Cint(2)
const _SOAK_SOCK_STREAM = Cint(1)
const _SOAK_SOL_SOCKET = Cint(1)
const _SOAK_SO_LINGER = Cint(13)

struct _SoakSockAddrIn
    family::UInt16
    port::UInt16
    addr::UInt32
    zero::NTuple{8,UInt8}
end

struct _SoakLinger
    onoff::Cint
    linger::Cint
end

function _rst_once(port::Int, payload::String)
    Sys.islinux() || return false
    fd = ccall(:socket, Cint, (Cint, Cint, Cint),
               _SOAK_AF_INET, _SOAK_SOCK_STREAM, 0)
    fd < 0 && return false
    addr = _SoakSockAddrIn(UInt16(_SOAK_AF_INET),
                           ccall(:htons, UInt16, (UInt16,), UInt16(port)),
                           ccall(:inet_addr, UInt32, (Cstring,), "127.0.0.1"),
                           ntuple(_ -> UInt8(0), 8))
    r = ccall(:connect, Cint, (Cint, Ref{_SoakSockAddrIn}, UInt32),
              fd, addr, UInt32(sizeof(_SoakSockAddrIn)))
    if r == 0 && !isempty(payload)
        bytes = Vector{UInt8}(codeunits(payload))
        off = 0
        while off < length(bytes)
            n = ccall(:send, Cssize_t, (Cint, Ptr{UInt8}, Csize_t, Cint),
                      fd, pointer(bytes, off + 1), length(bytes) - off, 0)
            n <= 0 && break
            off += Int(n)
        end
    end
    opt = Ref(_SoakLinger(Cint(1), Cint(0)))
    ccall(:setsockopt, Cint, (Cint, Cint, Cint, Ref{_SoakLinger}, UInt32),
          fd, _SOAK_SOL_SOCKET, _SOAK_SO_LINGER, opt, UInt32(sizeof(_SoakLinger)))
    ccall(:close, Cint, (Cint,), fd)
    return r == 0
end

function _abuse_task(port::Int, stop_at::Float64, seed::Int)
    rng = MersenneTwister(seed + 999)
    count = 0
    while time() < stop_at
        # Partial header then FIN: server must time out / retire cleanly.
        sock = try
            Sockets.connect(IPv4("127.0.0.1"), port)
        catch
            sleep(0.01)
            continue
        end
        try
            write(sock, "GET / HTTP/1.1\r\nHo")
            flush(sock)
        catch
        end
        sleep(0.002)
        try close(sock) catch end
        count += 1

        if rand(rng, Bool) && Sys.islinux()
            payload = if rand(rng, Bool)
                "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\nabc"
            else
                "GET / HTTP/1.1\r\nHost: x\r\n\r\n"
            end
            _rst_once(port, payload) && (count += 1)
        end
        sleep(rand(rng, 0.001:0.01))
    end
    return count
end

function _int_field(fields, key::String)::Int
    haskey(fields, key) || error("missing status field $key")
    value = tryparse(Int, fields[key])
    value === nothing && error("non-integer status field $key=$(fields[key])")
    return value
end

function _query_status(port::Int)
    sock = Sockets.connect(IPv4("127.0.0.1"), port)
    try
        write(sock, "GET /status HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        flush(sock)
        head, body = _read_response(sock)
        _status_code(head) == 200 || error("status endpoint returned $( _status_code(head) )")
        fields = Dict{String,String}()
        for kv in split(strip(String(body)))
            occursin('=', kv) || continue
            k, v = split(kv, '='; limit=2)
            fields[k] = v
        end
        return fields
    finally
        try close(sock) catch end
    end
end

function _proc_metrics(pid::Integer)
    rss = nothing
    fds = nothing
    if Sys.islinux()
        status = try read("/proc/$pid/status", String) catch; "" end
        for line in split(status, '\n')
            startswith(line, "VmRSS:") || continue
            m = match(r"(\d+)", line)
            m !== nothing && (rss = parse(Int, m.captures[1]))
        end
        fds = try length(readdir("/proc/$pid/fd")) catch; nothing end
    end
    return rss, fds
end

const _SOAK_SERVER_SRC = """
using Ciro
router = Trie()
metrics = ServerMetrics()
server_ref = Ref{Any}(nothing)
get!(router, "/", _ -> text("ok"))
get!(router, "/users/:id::Int", ctx -> text("id=" * string(param(ctx, :id))))
post!(router, "/echo", ctx -> text(body(ctx)))
post!(router, "/tiny", ctx -> text(body(ctx)); limits=RouteLimits(max_body_size=16))
get!(router, "/slow", _ -> (sleep(0.002); text("slow")))
get!(router, "/stream", _ -> stream() do w
    for i in 1:3
        print(w, "chunk", i, "\\n")
        sleep(0.0005)
    end
end)
get!(router, "/status", _ -> begin
    s = server_ref[]
    st = server_status(s)
    m = metrics_snapshot(metrics)
    text("running=\$(st.running) connections=\$(st.connections) pending=\$(st.pending) " *
         "shed=\$(st.shed) requests=\$(m.requests) responses=\$(m.responses) " *
         "exceptions=\$(m.exceptions) gc=\$(Base.gc_live_bytes())")
end)
server = Server(;
    router,
    host="127.0.0.1",
    port=__PORT__,
    backend=:__BACKEND__,
    executor=AsyncExecutor(worker_threads=2, max_pending=32),
    telemetry=metrics,
    max_body_size=1024,
    max_header_bytes=1024,
    max_headers=32,
    header_timeout_ms=500,
    body_timeout_ms=1000,
    idle_timeout_ms=2000,
    stream_timeout_ms=2000,
    write_timeout_ms=1000,
    max_connections=256,
    shutdown_timeout=2.0)
server_ref[] = server
start!(server; nworkers=__WORKERS__)
"""

function _start_server(port::Int, backend::String, threads::Int, workers::Int)
    project = Base.active_project()
    project === nothing && error("no active project; run from the Ciro checkout")
    src = replace(_SOAK_SERVER_SRC,
                  "__PORT__" => string(port),
                  "__BACKEND__" => backend,
                  "__WORKERS__" => string(workers))
    logpath = tempname()
    logfd = open(logpath, "w+")
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$project --threads=$threads -e $src`
    proc = run(pipeline(cmd; stdout=logfd, stderr=logfd); wait=false)
    return proc, logfd, logpath
end

function _wait_ready(port::Int, proc, timeout::Float64=30.0)
    deadline = time() + timeout
    while time() < deadline
        process_exited(proc) && error("soak server exited before listening on :$port")
        sock = try
            Sockets.connect(IPv4("127.0.0.1"), port)
        catch
            sleep(0.05)
            continue
        end
        try
            write(sock, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            flush(sock)
            head, _ = _read_response(sock)
            _status_code(head) == 200 && return
        catch
        finally
            try close(sock) catch end
        end
        sleep(0.05)
    end
    error("soak server did not answer on :$port within $(timeout)s")
end

function _kill(proc)
    proc === nothing && return
    try
        kill(proc, 9)
    catch
    end
    try
        wait(proc)
    catch
    end
    return
end

function main(args)
    opts = parse_args(args)
    duration = parse(Float64, opts["duration"])
    connections = parse(Int, opts["connections"])
    threads = parse(Int, opts["threads"])
    workers = parse(Int, opts["workers"])
    timeout = parse(Float64, opts["timeout"])
    seed = parse(Int, opts["seed"])
    backend = opts["backend"]
    port = parse(Int, opts["port"])

    duration > 0 || error("duration must be positive")
    connections > 0 || error("connections must be positive")
    threads > 0 || error("threads must be positive")
    workers > 0 || error("workers must be positive")
    backend in ("auto", "uring", "sockets") || error("unknown backend $backend")
    if backend == "uring" && !Ciro.io_uring_available()
        error("io_uring backend unavailable: $(Ciro.Backend.native_library_error())")
    end
    port == 0 && (port = 18000 + (getpid() % 20000))

    proc, logfd, logpath = _start_server(port, backend, threads, workers)
    try
        _wait_ready(port, proc)
        stop_at = time() + duration
        clients = [(@async _client_task(port, i, stop_at, seed)) for i in 1:connections]
        abuse = @async _abuse_task(port, stop_at, seed)

        server_pid = getpid(proc)
        baseline = nothing
        next_sample = time() + 1.0
        while time() < stop_at
            sleep(min(1.0, max(0.05, stop_at - time())))
            now = time()
            now >= next_sample || continue
            next_sample = now + 1.0
            status = _query_status(port)
            rss, fds = _proc_metrics(server_pid)
            elapsed = duration - max(0.0, stop_at - now)
            println("soak t=", round(elapsed; digits=1), "s",
                    " requests=", get(status, "requests", "?"),
                    " responses=", get(status, "responses", "?"),
                    " exceptions=", get(status, "exceptions", "?"),
                    " connections=", get(status, "connections", "?"),
                    " pending=", get(status, "pending", "?"),
                    " gc=", get(status, "gc", "?"),
                    " rss_kb=", something(rss, "?"),
                    " fds=", something(fds, "?"))
            flush(stdout)
            if baseline === nothing
                baseline = (rss = rss, fds = fds)
            end
        end

        timedwait(() -> all(istaskdone, clients) && istaskdone(abuse), timeout) == :ok ||
            error("soak client tasks did not finish within $(timeout)s")
        total_requests = 0
        total_errors = 0
        total_ops = zeros(Int, 9)
        for t in clients
            reqs, errs, ops = fetch(t)
            total_requests += reqs
            total_errors += errs
            total_ops .+= ops
        end
        abuse_count = fetch(abuse)

        # The /status request itself is one active connection and one pending
        # async job while its handler runs, so the idle target is <= 1.
        final_status = _query_status(port)
        drain_deadline = time() + 5.0
        while time() < drain_deadline
            final_status = _query_status(port)
            _int_field(final_status, "connections") <= 1 &&
                _int_field(final_status, "pending") <= 1 && break
            sleep(0.1)
        end
        rss_final, fds_final = _proc_metrics(server_pid)

        total_errors == 0 ||
            error("soak saw $total_errors client errors (requests=$total_requests)")
        total_requests > 0 || error("soak completed no requests")
        get(final_status, "running", "?") == "true" ||
            error("server not running at soak end: $final_status")
        _int_field(final_status, "connections") <= 1 ||
            error("connections did not drain: $(final_status["connections"])")
        _int_field(final_status, "pending") <= 1 ||
            error("pending did not drain: $(final_status["pending"])")
        _int_field(final_status, "exceptions") == 0 ||
            error("server recorded exceptions: $(final_status["exceptions"])")

        if baseline !== nothing && baseline.fds !== nothing && fds_final !== nothing
            fds_final <= baseline.fds + 8 ||
                error("fd growth during soak: baseline=$(baseline.fds) final=$fds_final")
        end
        if baseline !== nothing && baseline.rss !== nothing && rss_final !== nothing
            # Generous cap to avoid CI GC-heap noise; the fd/state checks above
            # are the strict leak gates.
            rss_final <= max(baseline.rss * 3, baseline.rss + 262_144) ||
                error("RSS grew from $(baseline.rss) KB to $rss_final KB during soak")
        end

        println("SOAK OK backend=", backend, " duration=", duration,
                " connections=", connections, " client_requests=", total_requests,
                " errors=", total_errors, " abuse_ops=", abuse_count,
                " ops=", total_ops,
                " final_connections=", get(final_status, "connections", "?"),
                " final_pending=", get(final_status, "pending", "?"),
                " final_exceptions=", get(final_status, "exceptions", "?"),
                " rss_kb=", something(rss_final, "?"),
                " fds=", something(fds_final, "?"))
        flush(stdout)
    catch err
        try
            close(logfd)
            log = read(logpath, String)
            if !isempty(log)
                println("--- soak server log ---")
                print(log)
                println("-----------------------")
            end
        catch
        end
        rethrow()
    finally
        _kill(proc)
        try close(logfd) catch end
        try rm(logpath; force=true) catch end
    end
end

main(ARGS)
