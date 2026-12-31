# Wire-level acceptance tests: executable spec for the transport contract,
# talking to a real server over real sockets. Known P0 defects are pinned with
# @test_broken and promoted to @test when a fix lands.
#
# Requires Linux + lib/ciro.so (skipped otherwise). The server runs in a
# separate Julia process because the current event loop never yields, which
# would deadlock an in-process client occupying the scheduler's thread.

using Test
using Ciro
using Sockets

mutable struct AcceptanceLogger <: AbstractLogger
    messages :: Vector{Tuple{Severity,String}}
    lock     :: ReentrantLock
end
AcceptanceLogger() = AcceptanceLogger(Tuple{Severity,String}[], ReentrantLock())
Ciro.Interface.log!(l::AcceptanceLogger, level::Severity, msg::String) =
    (lock(l.lock) do
        push!(l.messages, (level, msg))
    end; nothing)

const _LIB_OK = Sys.islinux() && Ciro.Backend._LIB_AVAILABLE[]

if !_LIB_OK
    @info "Skipping wire acceptance tests" linux=Sys.islinux() lib_available=_LIB_OK
end

# raw blocking socket test client

const _AF_INET = Cint(2)
const _SOCK_STREAM = Cint(1)
const _SOL_SOCKET = Cint(1)
const _SO_RCVTIMEO = Cint(20)   # Linux x86_64
const _SO_SNDTIMEO = Cint(21)   # Linux x86_64

struct _TimeVal
    sec::Clong
    usec::Clong
end

struct _SockAddrIn
    family::UInt16
    port::UInt16
    addr::UInt32
    zero::NTuple{8,UInt8}
end

mutable struct TestClient
    fd::Cint
end

function TestClient(port::Integer; timeout::Float64=2.0, rcvbuf::Int=0)
    fd = ccall(:socket, Cint, (Cint, Cint, Cint), _AF_INET, _SOCK_STREAM, 0)
    fd < 0 && error("socket() failed")
    tv = _TimeVal(Clong(floor(Int, timeout)), Clong(round(Int, (timeout - floor(timeout)) * 1e6)))
    for opt in (_SO_RCVTIMEO, _SO_SNDTIMEO)
        ccall(:setsockopt, Cint, (Cint, Cint, Cint, Ref{_TimeVal}, UInt32),
              fd, _SOL_SOCKET, opt, tv, UInt32(sizeof(_TimeVal)))
    end
    if rcvbuf > 0
        sz = Ref{Cint}(Cint(rcvbuf))
        ccall(:setsockopt, Cint, (Cint, Cint, Cint, Ref{Cint}, UInt32),
              fd, _SOL_SOCKET, Cint(8), sz, UInt32(sizeof(Cint)))   # SO_RCVBUF
    end
    addr = _SockAddrIn(UInt16(_AF_INET),   # sin_family is host byte order
                       ccall(:htons, UInt16, (UInt16,), UInt16(port)),
                       ccall(:inet_addr, UInt32, (Cstring,), "127.0.0.1"),
                       ntuple(_ -> UInt8(0), 8))
    r = ccall(:connect, Cint, (Cint, Ref{_SockAddrIn}, UInt32), fd, addr, UInt32(sizeof(_SockAddrIn)))
    if r != 0
        ccall(:close, Cint, (Cint,), fd)
        error("connect to port $port failed")
    end
    return TestClient(fd)
end

function _close(c::TestClient)
    c.fd >= 0 && ccall(:close, Cint, (Cint,), c.fd)
    c.fd = -1
    return nothing
end

struct _Linger
    onoff::Cint
    linger::Cint
end

"""Close with SO_LINGER=0 so the peer sees an RST instead of an orderly FIN."""
function _close_rst(c::TestClient)
    if c.fd >= 0
        opt = Ref(_Linger(Cint(1), Cint(0)))
        ccall(:setsockopt, Cint, (Cint, Cint, Cint, Ref{_Linger}, UInt32),
              c.fd, _SOL_SOCKET, Cint(13), opt, UInt32(sizeof(_Linger)))
        ccall(:close, Cint, (Cint,), c.fd)
    end
    c.fd = -1
    return nothing
end

function _send(c::TestClient, data::AbstractString)
    bytes = Vector{UInt8}(codeunits(data))
    off = 0
    while off < length(bytes)
        n = ccall(:send, Cssize_t, (Cint, Ptr{UInt8}, Csize_t, Cint),
                  c.fd, pointer(bytes, off + 1), length(bytes) - off, 0)
        n <= 0 && error("send failed")
        off += Int(n)
    end
    return nothing
end

"""Non-blocking recv: returns `(nread, errno)`; `nread == -1` with EAGAIN
(11) means the connection is still open and has no data ready."""
function _try_recv(c::TestClient)
    buf = Vector{UInt8}(undef, 1)
    r = ccall(:recv, Cssize_t, (Cint, Ptr{UInt8}, Csize_t, Cint),
              c.fd, pointer(buf), Csize_t(1), Cint(0x40))   # MSG_DONTWAIT (Linux)
    err = r < 0 ? unsafe_load(ccall(:__errno_location, Ptr{Cint}, ())) : 0
    return Int(r), Int(err)
end

"""Receive up to `n` bytes; returns short data on timeout or peer close."""
function _recv(c::TestClient, n::Integer)
    buf = Vector{UInt8}(undef, n)
    got = 0
    while got < n
        r = ccall(:recv, Cssize_t, (Cint, Ptr{UInt8}, Csize_t, Cint),
                  c.fd, pointer(buf, got + 1), n - got, 0)
        r <= 0 && break
        got += Int(r)
    end
    return buf[1:got]
end

function _recv_until_headers(c::TestClient)
    buf = UInt8[]
    while length(buf) < 65536
        chunk = _recv(c, 1)
        isempty(chunk) && break
        append!(buf, chunk)
        length(buf) >= 4 && buf[end-3:end] == UInt8['\r', '\n', '\r', '\n'] && break
    end
    return buf
end

"""Read one HTTP response (headers + Content-Length body). `nothing` on timeout."""
function read_response(c::TestClient; expect_body::Bool=true)
    head = _recv_until_headers(c)
    isempty(head) && return nothing
    head_str = String(copy(head))
    expect_body || return head_str
    m = match(r"(?i)content-length:\s*(\d+)", head_str)
    n = m === nothing ? 0 : parse(Int, m.captures[1])
    n == 0 && return head_str
    body = _recv(c, n)
    return head_str * String(copy(body))
end

"""Read one CRLF-terminated line (without the CRLF)."""
function _recv_line(c::TestClient)
    buf = UInt8[]
    while length(buf) < 8192
        ch = _recv(c, 1)
        isempty(ch) && break
        push!(buf, ch[1])
        if length(buf) >= 2 && buf[end-1] == UInt8('\r') && buf[end] == UInt8('\n')
            return String(copy(buf[1:end-2]))
        end
    end
    return String(copy(buf))
end

"""Read a chunked response body (headers must already be consumed)."""
function _read_chunked_body(c::TestClient)
    body = UInt8[]
    while true
        line = _recv_line(c)
        isempty(line) && break
        n = try
            parse(Int, split(line, ";")[1], base=16)
        catch
            break
        end
        if n == 0
            while !isempty(_recv_line(c))   # trailers
            end
            break
        end
        append!(body, _recv(c, n))
        _recv(c, 2)   # CRLF after chunk data
    end
    return String(copy(body))
end

"""
Blocking (yielding) client for in-process servers. The raw `TestClient` would
stall the Julia scheduler while the server shares this process, so in-process
tests use libuv sockets, which yield while the server tasks run.
"""
function _julia_request(port::Integer, data::AbstractString; full::Bool=false)
    sock = Sockets.connect(Sockets.IPv4("127.0.0.1"), port)
    try
        write(sock, data)
        result = Ref("")
        task = @async begin
            head = readuntil(sock, "\r\n\r\n")
            rest = full ? read(sock) : UInt8[]
            result[] = String(head) * String(rest)
        end
        timedwait(() -> istaskdone(task), 10.0) == :ok ||
            error("in-process request to port $port timed out")
        return result[]
    finally
        close(sock)
    end
end

"""Wait until a server accepts TCP connections (portable Julia Sockets client)."""
function _wait_ready_julia(port::Integer; timeout::Float64=10.0)
    deadline = time() + timeout
    while time() < deadline
        sock = try
            Sockets.connect(Sockets.IPv4("127.0.0.1"), port)
        catch
            sleep(0.05)
            continue
        end
        close(sock)
        return
    end
    error("server did not become ready on port $port")
end

"""Read one Content-Length response from a libuv socket."""
function _julia_read_response(sock; expect_body::Bool=true)
    head = readuntil(sock, "\r\n\r\n")
    isempty(head) && return ""
    head_str = String(head)
    expect_body || return head_str
    m = match(r"(?i)content-length:\s*(\d+)", head_str)
    n = m === nothing ? 0 : parse(Int, m.captures[1])
    n == 0 && return head_str
    return head_str * String(read(sock, n))
end

"""Send a full request on a fresh connection and read one response."""
function roundtrip(port::Integer, data::AbstractString; timeout::Float64=2.0, expect_body::Bool=true)
    c = TestClient(port; timeout)
    try
        _send(c, data)
        return read_response(c; expect_body)
    finally
        _close(c)
    end
end

function _fd_count()::Int
    Sys.islinux() || return 0
    return length(readdir("/proc/self/fd"))
end

function _wait_ready(port::Integer)
    for _ in 1:400
        try
            _close(TestClient(port; timeout=0.5))
            return
        catch
            sleep(0.05)
        end
    end
    error("wire test server did not become ready on port $port")
end

# server subprocess

const _SERVER_SRC = raw"""
using Ciro
router = Trie()
get!(router, "/hello", _ -> text("hello"))
get!(router, "/head", _ -> text("content"))
get!(router, "/num", _ -> 42)
post!(router, "/echo", ctx -> text(body(ctx)))
get!(router, "/bad-response", _ -> Response(200, ("Content-Length" => "5",), "hi"))
get!(router, "/close", _ -> Response(200, ("Connection" => "close",), "bye"))
get!(router, "/stream-close", _ -> stream(; headers=["Connection" => "close"]) do w
    write(w, "bye")
end)
get!(router, "/inject", _ -> redirect("/x\r\nX-Injected: yes"))
get!(router, "/nocontent", _ -> Response(204, (), ""))
get!(router, "/notmodified", _ -> Response(304, (), ""))
get!(router, "/reset", _ -> Response(205, (), "ignored"))
get!(router, "/explicit-head", _ -> text("GET-body"))
head!(router, "/explicit-head", _ -> text("HEAD-body"))
get!(router, "/slow", _ -> (sleep(0.3); text("slow")))
get!(router, "/hold", _ -> (sleep(0.6); text("held")))
get!(router, "/stream", _ -> stream() do w
    for i in 1:3
        println(w, "chunk", i)
        sleep(0.05)
    end
end)
get!(router, "/events", _ -> sse() do send
    send("one"; event="tick", id="1")
    send("two\nlines"; event="tick", id="2")
end)
get!(router, "/stream-cl", _ -> stream(; headers=["Content-Length" => "5"]) do w
    write(w, "hello")
end)
get!(router, "/stream-slow", _ -> stream() do w
    write(w, "one\n")
    sleep(0.15)
    write(w, "two\n")
end)
get!(router, "/huge", _ -> text(repeat("x", 8_000_000)))
get!(router, "/forever", _ -> stream() do w
    while true
        write(w, "tick")
        sleep(0.05)
    end
end)
post!(router, "/tiny", ctx -> text(body(ctx)); limits=RouteLimits(max_body_size=8))
post!(router, "/big", ctx -> text(body(ctx)); limits=RouteLimits(max_body_size=1024))
post!(router, "/quick", ctx -> text(body(ctx)); limits=RouteLimits(body_timeout_ms=150))
post!(router, "/tiny/:name", ctx -> text(body(ctx)); limits=RouteLimits(max_body_size=4))
post!(router, "/tinyfile/*", ctx -> text("wild"); limits=RouteLimits(max_body_size=4))
post!(router, "/form", ctx -> begin
    pairs = try
        parse_urlencoded(ctx)
    catch
        return fail(400, "bad form")
    end
    return text(join([string(k, "=", v) for (k, v) in pairs], ","))
end)
post!(router, "/upload", ctx -> begin
    form = try
        parse_multipart(ctx)
    catch
        return fail(400, "bad multipart")
    end
    files = multipart_parts(form, "file")
    length(files) == 1 || return fail(400, "expected one file")
    f = files[1]
    f.filename === nothing && return fail(400, "missing filename")
    return text(string(f.name, "|", f.filename, "|", f.content_type, "|", length(f.data)))
end)
post!(router, "/upload-small", ctx -> begin
    form = try
        parse_multipart(ctx; max_part_size=8)
    catch
        return fail(413, "part too large")
    end
    return text(string(join([length(p.data) for p in form.parts], ",")))
end)
start!(Server(; router, port=PORT EXTRA); nworkers=2)
"""

function _start_server(port::Integer; extra::AbstractString="", threads::Int=2)
    project = Base.active_project()
    project === nothing && error("no active project; cannot start test server")
    src = replace(_SERVER_SRC, "PORT" => string(port), "EXTRA" => extra)
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$project --threads=$threads -e $src`
    return run(pipeline(cmd; stdout=devnull, stderr=devnull); wait=false)
end

function _kill_server(proc)
    proc === nothing && return
    kill(proc, 9)
    try
        wait(proc)
    catch
    end
    return
end

@testset "Wire acceptance" begin
    if !_LIB_OK
        @test_skip true
    else
        port = 20000 + (getpid() % 20000)
        proc = _start_server(port)

        try
            _wait_ready(port)

            @testset "routing anchors" begin
                @test startswith(roundtrip(port, "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 200")
                @test startswith(roundtrip(port, "GET /missing HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 404")
                resp405 = roundtrip(port, "DELETE /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                @test startswith(resp405, "HTTP/1.1 405")
                @test occursin("Allow:", resp405)
                @test occursin("GET", resp405)
                # streaming needs AsyncExecutor; the sync server answers 500
                @test startswith(roundtrip(port, "GET /stream HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 500")
            end

            @testset "RFC 9110/9112 request checks" begin
                # Host validation (RFC 9112 §3.2)
                @test startswith(roundtrip(port, "GET /hello HTTP/1.1\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 400")
                @test startswith(roundtrip(port, "GET /hello HTTP/1.1\r\nHost: a\r\nHost: b\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 400")
                @test startswith(roundtrip(port, "GET /hello HTTP/1.1\r\nHost: a b\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 400")

                # Validation rejections with known framing drain the body
                # before closing (no RST while the client is still uploading).
                for (hdr, body) in (
                    ("Content-Length: 10\r\n\r\n", "0123456789"),
                    ("Transfer-Encoding: chunked\r\n\r\n", "5\r\nhello\r\n0\r\n\r\n"),
                )
                    c = TestClient(port; timeout=5.0)
                    try
                        _send(c, "POST /echo HTTP/1.1\r\nHost: a b\r\n" * hdr)
                        resp = read_response(c)
                        @test startswith(resp, "HTTP/1.1 400")
                        sleep(0.05)
                        n, err = _try_recv(c)
                        @test n == -1 && err == 11   # EAGAIN: open, draining

                        _send(c, body)
                        saw_eof = false
                        reset_err = 0
                        for _ in 1:100
                            n, err = _try_recv(c)
                            if n == 0
                                saw_eof = true
                                break
                            elseif n == -1 && err == 11
                                sleep(0.02)
                            elseif n == -1
                                reset_err = err
                                break
                            end
                        end
                        @test saw_eof
                        @test reset_err == 0
                    finally
                        _close(c)
                    end
                end

                # absolute-form request target (RFC 9112 §3.2.2)
                r = roundtrip(port, "GET http://example.com/hello?x=1 HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n")
                @test startswith(r, "HTTP/1.1 200")
                @test occursin("hello", r)
                @test startswith(roundtrip(port,
                    "GET http://example.com/hello HTTP/1.1\r\nHost: other\r\nConnection: close\r\n\r\n"),
                    "HTTP/1.1 400")
                @test startswith(roundtrip(port,
                    "GET http://example.com/hello HTTP/1.1\r\nHost: EXAMPLE.COM\r\nConnection: close\r\n\r\n"),
                    "HTTP/1.1 200")

                # fragments and other malformed request-target forms are rejected
                @test startswith(roundtrip(port, "GET /hello#frag HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 400")
                @test startswith(roundtrip(port, "GET not-a-target HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 400")

                # asterisk-form (RFC 9112 §3.2.4)
                r = roundtrip(port, "OPTIONS * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                @test startswith(r, "HTTP/1.1 200")
                @test occursin("Allow:", r)
                @test startswith(roundtrip(port, "GET * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 400")

                # unknown / unimplemented methods -> 501 (RFC 9110 §9.1)
                @test startswith(roundtrip(port, "TRACE /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 501")
                # A method sharing a prefix with a known one is still unknown.
                @test startswith(roundtrip(port, "GEX /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 501")
                @test startswith(roundtrip(port, "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 501")

                # Request field values reject CTLs other than HTAB (RFC 9110 §5.5).
                for bad in ("\x00", "\x01", "\x7f")
                    @test startswith(roundtrip(port,
                        "GET /hello HTTP/1.1\r\nHost: x\r\nX-Bad: a" * bad *
                        "b\r\nConnection: close\r\n\r\n"),
                        "HTTP/1.1 400")
                end
                @test startswith(roundtrip(port,
                    "GET /hello HTTP/1.1\r\nHost: x\r\nX-Ok: a\tb\r\nConnection: close\r\n\r\n"),
                    "HTTP/1.1 200")

                # Transfer-Encoding validation (RFC 9112 §6.1/§6.3)
                @test startswith(roundtrip(port,
                    "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\nConnection: close\r\n\r\n0\r\n\r\n"),
                    "HTTP/1.1 501")
                @test startswith(roundtrip(port,
                    "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked, gzip\r\nConnection: close\r\n\r\n0\r\n\r\n"),
                    "HTTP/1.1 400")
                @test startswith(roundtrip(port,
                    "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\nConnection: close\r\n\r\n"),
                    "HTTP/1.1 400")
                @test startswith(roundtrip(port,
                    "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n" *
                    "Transfer-Encoding: gzip\r\nConnection: close\r\n\r\n0\r\n\r\n"),
                    "HTTP/1.1 400")

                # no-content statuses and HEAD (RFC 9110 §6.4.1, §8.6, §9.3.2)
                r = roundtrip(port, "GET /nocontent HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"; expect_body=false)
                @test startswith(r, "HTTP/1.1 204")
                @test !occursin("Content-Length", r)
                r = roundtrip(port, "GET /notmodified HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"; expect_body=false)
                @test startswith(r, "HTTP/1.1 304")
                @test !occursin("Content-Length", r)
                r = roundtrip(port, "HEAD /explicit-head HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"; expect_body=false)
                @test startswith(r, "HTTP/1.1 200")
                @test occursin("Content-Length: 9", r)
                @test !occursin("HEAD-body", r)
                r = roundtrip(port, "GET /reset HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"; expect_body=false)
                @test startswith(r, "HTTP/1.1 205")
                @test occursin("Content-Length: 0", r)
                @test !occursin("ignored", r)
            end

            @testset "keep-alive" begin
                c = TestClient(port)
                try
                    _send(c, "GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
                    r1 = read_response(c)
                    _send(c, "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                    r2 = read_response(c)
                    @test startswith(r1, "HTTP/1.1 200")
                    @test occursin("hello", r1)
                    @test startswith(r2, "HTTP/1.1 200")
                    @test occursin("hello", r2)
                finally
                    _close(c)
                end

                # HTTP/1.0 keep-alive is signaled in the response.
                c10 = TestClient(port)
                try
                    _send(c10, "GET /hello HTTP/1.0\r\nHost: x\r\nConnection: keep-alive\r\n\r\n")
                    r10 = read_response(c10)
                    @test startswith(r10, "HTTP/1.1 200")
                    @test occursin("Connection: keep-alive", r10)
                    _send(c10, "GET /hello HTTP/1.0\r\nHost: x\r\nConnection: close\r\n\r\n")
                    @test startswith(read_response(c10), "HTTP/1.1 200")
                finally
                    _close(c10)
                end

                # A handler-supplied Connection: close is honored by the server.
                cclose = TestClient(port)
                try
                    _send(cclose, "GET /close HTTP/1.1\r\nHost: x\r\n\r\n")
                    rclose = read_response(cclose)
                    @test startswith(rclose, "HTTP/1.1 200")
                    @test occursin("Connection: close", rclose)
                    saw_eof = false
                    for _ in 1:100
                        n, err = _try_recv(cclose)
                        if n == 0
                            saw_eof = true
                            break
                        elseif n == -1 && err == 11
                            sleep(0.01)
                        else
                            break
                        end
                    end
                    @test saw_eof
                finally
                    _close(cclose)
                end
            end

            @testset "forms and multipart upload" begin
                # application/x-www-form-urlencoded (decoded, duplicates preserved)
                form_body = "a=1&b=hello+world&a=2"
                r = roundtrip(port,
                    "POST /form HTTP/1.1\r\nHost: x\r\n" *
                    "Content-Type: application/x-www-form-urlencoded\r\n" *
                    "Content-Length: $(ncodeunits(form_body))\r\nConnection: close\r\n\r\n" * form_body)
                @test startswith(r, "HTTP/1.1 200")
                @test endswith(r, "a=1,b=hello world,a=2")

                # multipart/form-data with a single binary-safe file part
                mpbody = "--B\r\n" *
                         "Content-Disposition: form-data; name=\"file\"; filename=\"a.bin\"\r\n" *
                         "Content-Type: application/octet-stream\r\n\r\n" *
                         "he\0llo\r\n--B--\r\n"
                r = roundtrip(port,
                    "POST /upload HTTP/1.1\r\nHost: x\r\n" *
                    "Content-Type: multipart/form-data; boundary=B\r\n" *
                    "Content-Length: $(ncodeunits(mpbody))\r\nConnection: close\r\n\r\n" * mpbody)
                @test startswith(r, "HTTP/1.1 200")
                @test endswith(r, "file|a.bin|application/octet-stream|6")

                # same upload framed with chunked transfer-encoding
                chunk = string(ncodeunits(mpbody), base=16) * "\r\n" * mpbody * "\r\n0\r\n\r\n"
                r = roundtrip(port,
                    "POST /upload HTTP/1.1\r\nHost: x\r\n" *
                    "Content-Type: multipart/form-data; boundary=B\r\n" *
                    "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n" * chunk)
                @test startswith(r, "HTTP/1.1 200")
                @test endswith(r, "file|a.bin|application/octet-stream|6")

                # filename="" (unselected file input) has no file
                empty_name = "--B\r\n" *
                             "Content-Disposition: form-data; name=\"file\"; filename=\"\"\r\n\r\n" *
                             "\r\n--B--\r\n"
                @test startswith(roundtrip(port,
                    "POST /upload HTTP/1.1\r\nHost: x\r\n" *
                    "Content-Type: multipart/form-data; boundary=B\r\n" *
                    "Content-Length: $(ncodeunits(empty_name))\r\nConnection: close\r\n\r\n" * empty_name),
                    "HTTP/1.1 400")

                # duplicate file parts are preserved by the parser and rejected
                dup = "--B\r\n" *
                      "Content-Disposition: form-data; name=\"file\"; filename=\"a\"\r\n\r\n" *
                      "x\r\n--B\r\n" *
                      "Content-Disposition: form-data; name=\"file\"; filename=\"b\"\r\n\r\n" *
                      "y\r\n--B--\r\n"
                @test startswith(roundtrip(port,
                    "POST /upload HTTP/1.1\r\nHost: x\r\n" *
                    "Content-Type: multipart/form-data; boundary=B\r\n" *
                    "Content-Length: $(ncodeunits(dup))\r\nConnection: close\r\n\r\n" * dup),
                    "HTTP/1.1 400")

                # malformed multipart and missing boundary
                bad = "--B\r\nnope"
                @test startswith(roundtrip(port,
                    "POST /upload HTTP/1.1\r\nHost: x\r\n" *
                    "Content-Type: multipart/form-data; boundary=B\r\n" *
                    "Content-Length: $(ncodeunits(bad))\r\nConnection: close\r\n\r\n" * bad),
                    "HTTP/1.1 400")
                @test startswith(roundtrip(port,
                    "POST /upload HTTP/1.1\r\nHost: x\r\n" *
                    "Content-Type: multipart/form-data\r\n" *
                    "Content-Length: 0\r\nConnection: close\r\n\r\n"),
                    "HTTP/1.1 400")

                # per-part size limit
                small = "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a\"\r\n\r\n12345\r\n--B--\r\n"
                r = roundtrip(port,
                    "POST /upload-small HTTP/1.1\r\nHost: x\r\n" *
                    "Content-Type: multipart/form-data; boundary=B\r\n" *
                    "Content-Length: $(ncodeunits(small))\r\nConnection: close\r\n\r\n" * small)
                @test startswith(r, "HTTP/1.1 200") && endswith(r, "5")
                big = replace(small, "12345" => "123456789")
                @test startswith(roundtrip(port,
                    "POST /upload-small HTTP/1.1\r\nHost: x\r\n" *
                    "Content-Type: multipart/form-data; boundary=B\r\n" *
                    "Content-Length: $(ncodeunits(big))\r\nConnection: close\r\n\r\n" * big),
                    "HTTP/1.1 413")
            end

            @testset "complete POST in one segment" begin
                resp = roundtrip(port,
                    "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nConnection: close\r\n\r\n12345")
                @test startswith(resp, "HTTP/1.1 200")
                @test endswith(resp, "12345")
            end

            @testset "invalid response serialization is contained" begin
                r = roundtrip(port,
                    "GET /bad-response HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                @test startswith(r, "HTTP/1.1 500")
                @test occursin("Connection: close", r)
                @test startswith(roundtrip(port,
                    "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                    "HTTP/1.1 200")
            end

            @testset "malformed framing rejected" begin
                # obs-fold continuation lines must not be silently re-framed
                @test startswith(roundtrip(port,
                    "GET /hello HTTP/1.1\r\nHost: x\r\nX-A: 1\r\n\tcontinued\r\nConnection: close\r\n\r\n"),
                    "HTTP/1.1 400")

                # duplicate / invalid Content-Length and CL+TE are smuggling hazards
                @test startswith(roundtrip(port,
                    "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nContent-Length: 1\r\nConnection: close\r\n\r\na"),
                    "HTTP/1.1 400")
                @test startswith(roundtrip(port,
                    "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: abc\r\nConnection: close\r\n\r\n"),
                    "HTTP/1.1 400")
                @test startswith(roundtrip(port,
                    "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nContent-Length: 1\r\nConnection: close\r\n\r\na"),
                    "HTTP/1.1 400")
            end

            @testset "chunked request bodies" begin
                resp = roundtrip(port,
                    "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" *
                    "5\r\nhello\r\n0\r\n\r\n")
                @test startswith(resp, "HTTP/1.1 200")
                @test endswith(resp, "hello")

                # Chunks split across writes.
                c = TestClient(port)
                try
                    _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
                    _send(c, "5\r\nhel")
                    sleep(0.1)
                    _send(c, "lo\r\n0\r\n\r\n")
                    resp = read_response(c)
                    @test startswith(resp, "HTTP/1.1 200")
                    @test endswith(resp, "hello")
                finally
                    _close(c)
                end

                # Trailer section is consumed, body is complete.
                resp = roundtrip(port,
                    "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" *
                    "3\r\nabc\r\n0\r\nX-Trailer: v\r\n\r\n")
                @test startswith(resp, "HTTP/1.1 200")
                @test endswith(resp, "abc")

                # A pipelined request follows the chunked message in the same buffer.
                c = TestClient(port)
                try
                    _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" *
                             "2\r\nhi\r\n0\r\n\r\n" *
                             "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                    r1 = read_response(c)
                    r2 = read_response(c)
                    @test startswith(r1, "HTTP/1.1 200") && endswith(r1, "hi")
                    @test startswith(r2, "HTTP/1.1 200") && occursin("hello", r2)
                finally
                    _close(c)
                end

                # Trailers are consumed before the next pipelined request.
                c = TestClient(port)
                try
                    _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" *
                             "2\r\nhi\r\n0\r\nX-Trailer: v\r\n\r\n" *
                             "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                    r1 = read_response(c)
                    r2 = read_response(c)
                    @test startswith(r1, "HTTP/1.1 200") && endswith(r1, "hi")
                    @test startswith(r2, "HTTP/1.1 200") && occursin("hello", r2)
                finally
                    _close(c)
                end

                # An incomplete trailer section must not dispatch early.
                c = TestClient(port)
                try
                    _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n" *
                             "Connection: close\r\n\r\n3\r\nabc\r\n0\r\nX-Trailer: v\r\n")
                    sleep(0.15)
                    @test _try_recv(c)[1] == -1
                    _send(c, "\r\n")
                    resp = read_response(c)
                    @test startswith(resp, "HTTP/1.1 200")
                    @test endswith(resp, "abc")
                finally
                    _close(c)
                end
            end

            @testset "split headers (P0: must buffer incrementally)" begin
                c = TestClient(port)
                try
                    _send(c, "GET /hello HTTP/1.1\r\nHo")
                    sleep(0.1)
                    _send(c, "st: x\r\nConnection: close\r\n\r\n")
                    resp = read_response(c)
                    @test startswith(resp, "HTTP/1.1 200")
                finally
                    _close(c)
                end
            end

            @testset "split body (P0: must wait for Content-Length)" begin
                c = TestClient(port)
                try
                    _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\nConnection: close\r\n\r\n12345")
                    sleep(0.1)
                    _send(c, "67890")
                    resp = read_response(c)
                    @test startswith(resp, "HTTP/1.1 200")
                finally
                    _close(c)
                end
            end

            @testset "Expect: 100-continue" begin
                @test startswith(roundtrip(port,
                    "POST /echo HTTP/1.1\r\nHost: x\r\nExpect: something-else\r\n" *
                    "Content-Length: 0\r\nConnection: close\r\n\r\n"),
                    "HTTP/1.1 417")
                @test startswith(roundtrip(port,
                    "POST /echo HTTP/1.1\r\nHost: x\r\nExpect: 100-continue, foo\r\n" *
                    "Content-Length: 0\r\nConnection: close\r\n\r\n"),
                    "HTTP/1.1 417")

                # Content-Length body: the client waits for the interim 100.
                c = TestClient(port; timeout=10.0)
                try
                    _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n" *
                             "Expect: 100-continue\r\nConnection: close\r\n\r\n")
                    @test startswith(read_response(c), "HTTP/1.1 100 Continue")
                    _send(c, "hello")
                    resp = read_response(c)
                    @test startswith(resp, "HTTP/1.1 200") && endswith(resp, "hello")
                finally
                    _close(c)
                end

                c = TestClient(port; timeout=10.0)
                try
                    _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n" *
                             "Expect: 100-continue\r\nConnection: close\r\n\r\n")
                    @test startswith(read_response(c), "HTTP/1.1 100 Continue")
                    _send(c, "5\r\nhello\r\n0\r\n\r\n")
                    resp = read_response(c)
                    @test startswith(resp, "HTTP/1.1 200") && endswith(resp, "hello")
                finally
                    _close(c)
                end
            end

            @testset "body larger than one read buffer (P0)" begin
                payload = repeat("a", 70_000)
                c = TestClient(port; timeout=5.0)
                try
                    _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 70000\r\nConnection: close\r\n\r\n" * payload)
                    resp = read_response(c)
                    @test startswith(resp, "HTTP/1.1 200")
                finally
                    _close(c)
                end
            end

            @testset "pipelining (P0: must carry leftover bytes)" begin
                c = TestClient(port; timeout=1.0)
                try
                    _send(c, "GET /hello HTTP/1.1\r\nHost: x\r\n\r\n" *
                             "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                    r1 = read_response(c)
                    r2 = read_response(c)
                    got = (r1 !== nothing && occursin("HTTP/1.1 200", r1)) +
                          (r2 !== nothing && occursin("HTTP/1.1 200", r2))
                    @test got == 2
                finally
                    _close(c)
                end
            end

            @testset "HEAD reports GET entity length (P0)" begin
                resp = roundtrip(port, "HEAD /head HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
                                 expect_body=false)
                @test startswith(resp, "HTTP/1.1 200")
                @test !occursin("content", resp)
                @test occursin("Content-Length: 7", resp)

                # Auto-HEAD normalizes non-Response GET handlers instead of 500.
                resp = roundtrip(port, "HEAD /num HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
                                 expect_body=false)
                @test startswith(resp, "HTTP/1.1 200")
                @test occursin("Content-Length: 2", resp)

                # A streaming GET on a sync server is a 500 for HEAD too.
                @test startswith(roundtrip(port, "HEAD /stream HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
                                           expect_body=false),
                                 "HTTP/1.1 500")
            end

            @testset "CRLF header injection (P0 security)" begin
                resp = roundtrip(port, "GET /inject HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                @test !occursin("X-Injected", resp)
            end

            @testset "no fd growth across closed connections" begin
                GC.gc()
                before = _fd_count()
                for _ in 1:20
                    c = TestClient(port)
                    try
                        _send(c, "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                        read_response(c)
                    finally
                        _close(c)
                    end
                end
                sleep(0.2)
                GC.gc()
                @test _fd_count() - before <= 5
            end

            @testset "abrupt partial clients do not leak state" begin
                GC.gc()
                before = _fd_count()
                for _ in 1:25
                    # Full request answered while the peer resets without reading.
                    c = TestClient(port)
                    _send(c, "GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
                    _close_rst(c)
                    # Partial body still pending when the peer resets.
                    c2 = TestClient(port)
                    _send(c2, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\nabc")
                    _close_rst(c2)
                end
                sleep(0.3)   # let reset completions drain
                @test startswith(roundtrip(port, "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                                 "HTTP/1.1 200")
                sleep(0.2)
                GC.gc()
                @test _fd_count() - before <= 5
            end

            @testset "limits and timeouts" begin
                limited_port = port + 1
                limited = _start_server(limited_port;
                    extra=", max_header_bytes=1024, max_body_size=64, " *
                          "header_timeout_ms=400, body_timeout_ms=400, idle_timeout_ms=400")
                try
                    _wait_ready(limited_port)

                    @testset "431 header limit" begin
                        c = TestClient(limited_port; timeout=3.0)
                        try
                            _send(c, "GET / HTTP/1.1\r\nX-Big: " * "a"^2000)
                            resp = read_response(c)
                            @test startswith(resp, "HTTP/1.1 431")
                        finally
                            _close(c)
                        end
                        @test startswith(roundtrip(limited_port,
                            "GET / HTTP/1.1\r\nHost: x\r\nX-Big: " * "a"^2000 *
                            "\r\n\r\n"; timeout=5.0),
                            "HTTP/1.1 431")
                    end

                    @testset "413 body limit" begin
                        @test startswith(roundtrip(limited_port,
                            "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\nConnection: close\r\n\r\n"),
                            "HTTP/1.1 413")
                    end

                    @testset "early 413 drains upload without reset" begin
                        c = TestClient(limited_port; timeout=5.0)
                        try
                            _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\n")
                            resp = read_response(c)
                            @test startswith(resp, "HTTP/1.1 413")
                            @test occursin("Connection: close", resp)

                            # Declared body is still pending: the server must
                            # keep draining instead of closing/resetting now.
                            sleep(0.15)
                            n, err = _try_recv(c)
                            @test n == -1 && err == 11   # EAGAIN: open, no data

                            _send(c, repeat("a", 1000))
                            saw_eof = false
                            reset_err = 0
                            for _ in 1:100
                                n, err = _try_recv(c)
                                if n == 0
                                    saw_eof = true
                                    break
                                elseif n == -1 && err == 11
                                    sleep(0.02)
                                elseif n == -1
                                    reset_err = err
                                    break
                                end
                            end
                            @test saw_eof
                            @test reset_err == 0   # clean EOF, not ECONNRESET
                        finally
                            _close(c)
                        end
                    end

                    @testset "early 431 drains declared body without reset" begin
                        c = TestClient(limited_port; timeout=5.0)
                        try
                            _send(c, "GET / HTTP/1.1\r\nHost: x\r\n" *
                                     "X-Big: " * "a"^1100 * "\r\nContent-Length: 5\r\n\r\n")
                            resp = read_response(c)
                            @test startswith(resp, "HTTP/1.1 431")
                            n, err = _try_recv(c)
                            @test n == -1 && err == 11   # open, draining

                            _send(c, "hello")
                            saw_eof = false
                            reset_err = 0
                            for _ in 1:100
                                n, err = _try_recv(c)
                                if n == 0
                                    saw_eof = true
                                    break
                                elseif n == -1 && err == 11
                                    sleep(0.02)
                                elseif n == -1
                                    reset_err = err
                                    break
                                end
                            end
                            @test saw_eof
                            @test reset_err == 0
                        finally
                            _close(c)
                        end
                    end

                    @testset "413 chunked body limit" begin
                        chunk = repeat("a", 50)   # 0x32 bytes; two chunks exceed max_body_size=64
                        resp = roundtrip(limited_port,
                            "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" *
                            "32\r\n" * chunk * "\r\n32\r\n" * chunk * "\r\n0\r\n\r\n")
                        @test startswith(resp, "HTTP/1.1 413")
                    end

                    @testset "early 413 drains chunked upload without reset" begin
                        c = TestClient(limited_port; timeout=5.0)
                        try
                            _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" *
                                     "50\r\n" * repeat("a", 80))
                            resp = read_response(c)
                            @test startswith(resp, "HTTP/1.1 413")
                            @test occursin("Connection: close", resp)

                            # Remaining chunk framing is still pending: the
                            # server must keep the socket open and drain instead
                            # of closing/resetting mid-upload.
                            sleep(0.15)
                            n, err = _try_recv(c)
                            @test n == -1 && err == 11   # EAGAIN: open, no data

                            _send(c, "\r\n0\r\n\r\n")
                            saw_eof = false
                            reset_err = 0
                            for _ in 1:100
                                n, err = _try_recv(c)
                                if n == 0
                                    saw_eof = true
                                    break
                                elseif n == -1 && err == 11
                                    sleep(0.02)
                                elseif n == -1
                                    reset_err = err
                                    break
                                end
                            end
                            @test saw_eof
                            @test reset_err == 0   # clean EOF, not ECONNRESET
                        finally
                            _close(c)
                        end
                    end

                    @testset "chunked rejection drain is bounded by body timeout" begin
                        c = TestClient(limited_port; timeout=5.0)
                        try
                            _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" *
                                     "50\r\n" * repeat("a", 80))
                            @test startswith(read_response(c), "HTTP/1.1 413")

                            # The client never finishes the chunked message:
                            # body_timeout_ms closes the draining connection.
                            saw_close = false
                            reset_err = 0
                            for _ in 1:150
                                n, err = _try_recv(c)
                                if n == 0
                                    saw_close = true
                                    break
                                elseif n == -1 && err == 11
                                    sleep(0.02)
                                elseif n == -1
                                    reset_err = err
                                    break
                                end
                            end
                            @test saw_close
                            @test reset_err == 0
                        finally
                            _close(c)
                        end
                    end

                    @testset "Expect: 100-continue with a final 413" begin
                        # Over the limit: the final response comes without the
                        # interim 100 (RFC 9110 allows rejecting early).
                        c = TestClient(limited_port; timeout=3.0)
                        try
                            _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n" *
                                     "Expect: 100-continue\r\nConnection: close\r\n\r\n")
                            @test startswith(read_response(c), "HTTP/1.1 413")
                        finally
                            _close(c)
                        end
                    end

                    @testset "per-route body limit" begin
                        # Stricter than the server-wide 64: rejected early.
                        @test startswith(roundtrip(limited_port,
                            "POST /tiny HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nConnection: close\r\n\r\n12345"),
                            "HTTP/1.1 200")
                        @test startswith(roundtrip(limited_port,
                            "POST /tiny HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\nConnection: close\r\n\r\n123456789"),
                            "HTTP/1.1 413")
                        chunk = repeat("a", 32)
                        @test startswith(roundtrip(limited_port,
                            "POST /tiny HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" *
                            "20\r\n" * chunk * "\r\n0\r\n\r\n"),
                            "HTTP/1.1 413")
                        # Looser than the server-wide 64: accepted for this route.
                        @test startswith(roundtrip(limited_port,
                            "POST /big HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\nConnection: close\r\n\r\n" *
                            repeat("b", 100)),
                            "HTTP/1.1 200")
                        # Param and wildcard routes carry their own limits.
                        @test startswith(roundtrip(limited_port,
                            "POST /tiny/x HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc"),
                            "HTTP/1.1 200")
                        @test startswith(roundtrip(limited_port,
                            "POST /tiny/x HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nConnection: close\r\n\r\nabcde"),
                            "HTTP/1.1 413")
                        @test startswith(roundtrip(limited_port,
                            "POST /tinyfile/a/b HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nConnection: close\r\n\r\nabcde"),
                            "HTTP/1.1 413")
                    end

                    @testset "per-route body timeout" begin
                        c = TestClient(limited_port; timeout=3.0)
                        try
                            _send(c, "POST /quick HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\n12345")
                            t0 = time()
                            resp = read_response(c)
                            @test resp === nothing
                            @test time() - t0 < 0.35   # route timeout 150ms vs server 400ms
                        finally
                            _close(c)
                        end
                    end

                    @testset "header timeout" begin
                        c = TestClient(limited_port; timeout=3.0)
                        try
                            _send(c, "GET / HTTP/1.1\r\nHos")
                            t0 = time()
                            resp = read_response(c)
                            @test resp === nothing
                            @test time() - t0 < 2.0
                        finally
                            _close(c)
                        end
                    end

                    @testset "body timeout" begin
                        c = TestClient(limited_port; timeout=3.0)
                        try
                            _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\n12345")
                            t0 = time()
                            resp = read_response(c)
                            @test resp === nothing
                            @test time() - t0 < 2.0
                        finally
                            _close(c)
                        end
                    end

                    @testset "idle timeout" begin
                        c = TestClient(limited_port; timeout=3.0)
                        try
                            _send(c, "GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
                            @test startswith(read_response(c), "HTTP/1.1 200")
                            t0 = time()
                            resp = read_response(c)
                            @test resp === nothing
                            @test time() - t0 < 2.0
                        finally
                            _close(c)
                        end
                    end
                finally
                    _kill_server(limited)
                end
            end

            @testset "max_headers limit" begin
                mh_port = port + 14
                mh = _start_server(mh_port; extra=", max_headers=4")
                try
                    _wait_ready(mh_port)
                    @test startswith(roundtrip(mh_port,
                        "GET /hello HTTP/1.1\r\nHost: x\r\nA: 1\r\nB: 2\r\nConnection: close\r\n\r\n"),
                        "HTTP/1.1 200")
                    @test startswith(roundtrip(mh_port,
                        "GET /hello HTTP/1.1\r\nHost: x\r\nA: 1\r\nB: 2\r\nC: 3\r\nConnection: close\r\n\r\n"),
                        "HTTP/1.1 400")
                finally
                    _kill_server(mh)
                end
            end

            @testset "sockets backend (portable seam proof)" begin
                sock_port = port + 3
                sp = _start_server(sock_port; extra=", backend=:sockets")
                try
                    _wait_ready(sock_port)

                    @test startswith(roundtrip(sock_port,
                        "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"; timeout=10.0),
                        "HTTP/1.1 200")

                    # keep-alive then a split-header request on the same connection
                    c = TestClient(sock_port; timeout=10.0)
                    try
                        _send(c, "GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
                        @test startswith(read_response(c), "HTTP/1.1 200")
                        _send(c, "GET /head HTTP/1.1\r\nHo")
                        sleep(0.1)
                        _send(c, "st: x\r\nConnection: close\r\n\r\n")
                        @test startswith(read_response(c), "HTTP/1.1 200")
                    finally
                        _close(c)
                    end

                    resp = roundtrip(sock_port,
                        "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" *
                        "5\r\nhello\r\n0\r\n\r\n")
                    @test startswith(resp, "HTTP/1.1 200")
                    @test endswith(resp, "hello")

                    # framing defenses hold on this backend too
                    @test startswith(roundtrip(sock_port,
                        "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nContent-Length: 1\r\nConnection: close\r\n\r\na"),
                        "HTTP/1.1 400")

                    # ... and so do per-route limits
                    @test startswith(roundtrip(sock_port,
                        "POST /tiny HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\nConnection: close\r\n\r\n123456789"),
                        "HTTP/1.1 413")

                    # Expect: 100-continue on this backend too
                    c = TestClient(sock_port; timeout=10.0)
                    try
                        _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n" *
                                 "Expect: 100-continue\r\nConnection: close\r\n\r\n")
                        @test startswith(read_response(c), "HTTP/1.1 100 Continue")
                        _send(c, "hello")
                        resp = read_response(c)
                        @test startswith(resp, "HTTP/1.1 200") && endswith(resp, "hello")
                    finally
                        _close(c)
                    end
                finally
                    _kill_server(sp)
                end
            end

            @testset "async executor (both backends)" begin
                for backend in (:uring, :sockets)
                    async_port = port + (backend === :uring ? 4 : 5)
                    ap = _start_server(async_port; threads=4,
                        extra=", executor=AsyncExecutor(worker_threads=2, max_pending=8), backend=:$backend")
                    try
                        _wait_ready(async_port)

                        # A slow handler is answered correctly, off the loop.
                        t0 = time()
                        resp = roundtrip(async_port,
                            "GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
                            timeout=10.0)
                        @test startswith(resp, "HTTP/1.1 200")
                        @test endswith(resp, "slow")
                        @test time() - t0 >= 0.25

                        # ... and does not block other connections.
                        cslow = TestClient(async_port; timeout=10.0)
                        cfast = TestClient(async_port; timeout=10.0)
                        try
                            _send(cslow, "GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            sleep(0.05)
                            _send(cfast, "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            t0 = time()
                            fast = read_response(cfast)
                            elapsed = time() - t0
                            slow = read_response(cslow)
                            @test startswith(fast, "HTTP/1.1 200") && endswith(fast, "hello")
                            @test startswith(slow, "HTTP/1.1 200") && endswith(slow, "slow")
                            @test elapsed < 0.25
                        finally
                            _close(cslow)
                            _close(cfast)
                        end

                        # Keep-alive and pipelining after a deferred response.
                        c = TestClient(async_port; timeout=10.0)
                        try
                            _send(c, "GET /slow HTTP/1.1\r\nHost: x\r\n\r\n" *
                                     "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            r1 = read_response(c)
                            r2 = read_response(c)
                            @test startswith(r1, "HTTP/1.1 200") && endswith(r1, "slow")
                            @test startswith(r2, "HTTP/1.1 200") && endswith(r2, "hello")
                        finally
                            _close(c)
                        end

                        # Synchronous early answers from an async executor (404)
                        # keep the connection usable for the next request.
                        c = TestClient(async_port; timeout=10.0)
                        try
                            _send(c, "GET /missing HTTP/1.1\r\nHost: x\r\n\r\n")
                            @test startswith(read_response(c), "HTTP/1.1 404")
                            _send(c, "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            @test startswith(read_response(c), "HTTP/1.1 200")
                        finally
                            _close(c)
                        end

                        # Repeated chunked requests on one keep-alive connection
                        # reset the decoder between messages.
                        c = TestClient(async_port; timeout=10.0)
                        try
                            _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\n" *
                                     "Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n")
                            r1 = read_response(c)
                            _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\n" *
                                     "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n" *
                                     "5\r\nworld\r\n0\r\n\r\n")
                            r2 = read_response(c)
                            @test startswith(r1, "HTTP/1.1 200") && endswith(r1, "hello")
                            @test startswith(r2, "HTTP/1.1 200") && endswith(r2, "world")
                        finally
                            _close(c)
                        end

                        # Chunked streaming: incremental body, chunked framing.
                        c = TestClient(async_port; timeout=10.0)
                        try
                            _send(c, "GET /stream HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            hs = String(copy(_recv_until_headers(c)))
                            @test startswith(hs, "HTTP/1.1 200")
                            @test occursin("Transfer-Encoding: chunked", hs)
                            @test _read_chunked_body(c) == "chunk1\nchunk2\nchunk3\n"
                        finally
                            _close(c)
                        end

                        # Server-Sent Events.
                        c = TestClient(async_port; timeout=10.0)
                        try
                            _send(c, "GET /events HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            hs = String(copy(_recv_until_headers(c)))
                            @test occursin("Content-Type: text/event-stream", hs)
                            body = _read_chunked_body(c)
                            @test occursin("id: 1\nevent: tick\ndata: one\n\n", body)
                            @test occursin("data: two\ndata: lines\n\n", body)
                        finally
                            _close(c)
                        end

                        # A user-supplied Content-Length switches off chunking.
                        c = TestClient(async_port; timeout=10.0)
                        try
                            _send(c, "GET /stream-cl HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            hs = String(copy(_recv_until_headers(c)))
                            @test occursin("Content-Length: 5", hs)
                            @test !occursin("chunked", hs)
                            @test String(copy(_recv(c, 5))) == "hello"
                        finally
                            _close(c)
                        end

                        # A stream header Connection: close closes after the stream.
                        c = TestClient(async_port; timeout=10.0)
                        try
                            _send(c, "GET /stream-close HTTP/1.1\r\nHost: x\r\n\r\n")
                            hs = String(copy(_recv_until_headers(c)))
                            @test occursin("Connection: close", hs)
                            @test _read_chunked_body(c) == "bye"
                            saw_eof = false
                            for _ in 1:100
                                n, err = _try_recv(c)
                                if n == 0
                                    saw_eof = true
                                    break
                                elseif n == -1 && err == 11
                                    sleep(0.01)
                                else
                                    break
                                end
                            end
                            @test saw_eof
                        finally
                            _close(c)
                        end

                        # A pipelined request is answered after the stream ends.
                        c = TestClient(async_port; timeout=10.0)
                        try
                            _send(c, "GET /stream HTTP/1.1\r\nHost: x\r\n\r\n" *
                                     "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            _recv_until_headers(c)
                            @test _read_chunked_body(c) == "chunk1\nchunk2\nchunk3\n"
                            r = read_response(c)
                            @test startswith(r, "HTTP/1.1 200") && endswith(r, "hello")
                        finally
                            _close(c)
                        end

                        # HEAD: non-Response normalized, stream headers only and
                        # the connection stays usable afterwards.
                        c = TestClient(async_port; timeout=10.0)
                        try
                            _send(c, "HEAD /num HTTP/1.1\r\nHost: x\r\n\r\n")
                            hs = String(copy(_recv_until_headers(c)))
                            @test startswith(hs, "HTTP/1.1 200")
                            @test occursin("Content-Length: 2", hs)

                            _send(c, "HEAD /stream HTTP/1.1\r\nHost: x\r\n\r\n")
                            hs = String(copy(_recv_until_headers(c)))
                            @test startswith(hs, "HTTP/1.1 200")
                            @test !occursin("chunked", lowercase(hs))

                            _send(c, "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            r = read_response(c)
                            @test startswith(r, "HTTP/1.1 200") && endswith(r, "hello")
                        finally
                            _close(c)
                        end

                        # Per-route limits are enforced before dispatch on async
                        # routes too (the request never reaches a worker).
                        @test startswith(roundtrip(async_port,
                            "POST /tiny HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\nConnection: close\r\n\r\n123456789";
                            timeout=10.0),
                            "HTTP/1.1 413")

                        # Expect: 100-continue works with async handlers as well.
                        c = TestClient(async_port; timeout=10.0)
                        try
                            _send(c, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n" *
                                     "Expect: 100-continue\r\nConnection: close\r\n\r\n")
                            @test startswith(read_response(c), "HTTP/1.1 100 Continue")
                            _send(c, "hello")
                            r = read_response(c)
                            @test startswith(r, "HTTP/1.1 200") && endswith(r, "hello")
                        finally
                            _close(c)
                        end
                    finally
                        _kill_server(ap)
                    end
                end
            end

            @testset "async executor shedding (both backends)" begin
                for backend in (:uring, :sockets)
                    shed_port = port + (backend === :uring ? 6 : 7)
                    sp = _start_server(shed_port; threads=4,
                        extra=", executor=AsyncExecutor(worker_threads=1, max_pending=1), backend=:$backend")
                    try
                        _wait_ready(shed_port)
                        c1 = TestClient(shed_port; timeout=10.0)
                        c2 = TestClient(shed_port; timeout=10.0)
                        try
                            _send(c1, "GET /hold HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            _send(c2, "GET /hold HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            r1 = read_response(c1)
                            r2 = read_response(c2)
                            codes = sort([parse(Int, split(r, " ")[2]) for r in (r1, r2)])
                            @test codes == [200, 503]
                            shed_resp = startswith(r1, "HTTP/1.1 503") ? r1 : r2
                            @test occursin("Retry-After: 1", shed_resp)
                        finally
                            _close(c1)
                            _close(c2)
                        end

                        # A client that vanishes mid-stream releases its worker:
                        # with max_pending=1 the next request would be shed if
                        # the interrupted stream still held the only slot.
                        c = TestClient(shed_port; timeout=10.0)
                        try
                            _send(c, "GET /forever HTTP/1.1\r\nHost: x\r\n\r\n")
                            hs = String(copy(_recv_until_headers(c)))
                            @test startswith(hs, "HTTP/1.1 200")
                        finally
                            _close(c)
                        end
                        sleep(0.5)
                        @test startswith(roundtrip(shed_port,
                            "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"; timeout=10.0),
                            "HTTP/1.1 200")

                        # HEAD on an infinite stream answers immediately and
                        # frees the only worker (otherwise the next request
                        # would be shed with 503).
                        c = TestClient(shed_port; timeout=10.0)
                        try
                            _send(c, "HEAD /forever HTTP/1.1\r\nHost: x\r\n\r\n")
                            hs = String(copy(_recv_until_headers(c)))
                            @test startswith(hs, "HTTP/1.1 200")
                        finally
                            _close(c)
                        end
                        sleep(0.2)
                        @test startswith(roundtrip(shed_port,
                            "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"; timeout=10.0),
                            "HTTP/1.1 200")
                    finally
                        _kill_server(sp)
                    end
                end
            end

            @testset "stream timeout (both backends)" begin
                for backend in (:uring, :sockets)
                    st_port = port + (backend === :uring ? 15 : 16)
                    stp = _start_server(st_port; threads=4,
                        extra=", stream_timeout_ms=150, backend=:$backend, " *
                              "executor=AsyncExecutor(worker_threads=1, max_pending=8)")
                    try
                        _wait_ready(st_port)
                        c = TestClient(st_port; timeout=10.0)
                        try
                            t0 = time()
                            _send(c, "GET /forever HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            head = String(copy(_recv_until_headers(c)))
                            @test startswith(head, "HTTP/1.1 200")
                            while !isempty(_recv(c, 4096))
                            end
                            elapsed = time() - t0
                            @test elapsed >= 0.05
                            @test elapsed < 5.0
                        finally
                            _close(c)
                        end
                    finally
                        _kill_server(stp)
                    end
                end
            end

            @testset "telemetry (in-process sockets)" begin
                metrics = ServerMetrics()
                mport = port + 8
                mrouter = Trie()
                get!(mrouter, "/hello", _ -> text("hello"))
                get!(mrouter, "/boom", _ -> error("kaboom"))
                mserver = Server(; router=mrouter, port=mport, backend=:sockets,
                                 telemetry=metrics)
                mtask = Threads.@spawn start!(mserver; nworkers=1)
                try
                    _wait_ready(mport)
                    @test startswith(_julia_request(mport,
                        "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                        "HTTP/1.1 200")
                    @test startswith(_julia_request(mport,
                        "GET /missing HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                        "HTTP/1.1 404")
                    @test startswith(_julia_request(mport,
                        "GET /boom HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                        "HTTP/1.1 500")
                    @test startswith(_julia_request(mport, "BAD REQUEST\r\n\r\n"),
                                     "HTTP/1.1 400")

                    @test timedwait(() -> metrics_snapshot(metrics).responses >= 4, 5.0) == :ok
                    s = metrics_snapshot(metrics)
                    @test s.requests == 3      # the malformed head never became a request
                    @test s.responses == 4
                    @test s.status_2xx == 1 && s.status_4xx == 2 && s.status_5xx == 1
                    @test s.exceptions == 1    # /boom, counted by the catcher wrapper
                    @test s.bytes_in > 0 && s.bytes_out > 0
                finally
                    stop!(mserver)
                    timedwait(() -> istaskdone(mtask), 5.0)
                end

                logbuf = IOBuffer()
                lport = port + 9
                lrouter = Trie()
                get!(lrouter, "/hello", _ -> text("hello"))
                lserver = Server(; router=lrouter, port=lport, backend=:sockets,
                                 telemetry=AccessLog(logbuf))
                ltask = Threads.@spawn start!(lserver; nworkers=1)
                try
                    _wait_ready(lport)
                    @test startswith(_julia_request(lport,
                        "GET /hello?x=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                        "HTTP/1.1 200")
                    @test timedwait(() ->
                        occursin("\"GET /hello?x=1\" 200", String(copy(logbuf.data))), 5.0) == :ok
                    line = String(take!(logbuf))
                    @test occursin("\"GET /hello?x=1\" 200", line)
                    @test occursin("ms", line)
                finally
                    stop!(lserver)
                    timedwait(() -> istaskdone(ltask), 5.0)
                end

                # Async executor + streams: metrics cover the async delivery
                # path, a 3xx, a completed stream, and an aborted stream.
                ametrics = ServerMetrics()
                aport = port + 12
                arouter = Trie()
                get!(arouter, "/hello", _ -> text("hello"))
                get!(arouter, "/redirect", _ -> redirect("/x"))
                get!(arouter, "/stream", _ -> stream() do w
                    print(w, "abc")
                end)
                get!(arouter, "/forever", _ -> stream() do w
                    while true
                        write(w, "x")
                        sleep(0.05)
                    end
                end)
                aserver = Server(; router=arouter, port=aport, backend=:sockets,
                                 telemetry=ametrics,
                                 executor=AsyncExecutor(worker_threads=2, max_pending=8))
                atask = Threads.@spawn start!(aserver; nworkers=1)
                try
                    _wait_ready(aport)
                    @test startswith(_julia_request(aport,
                        "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"; full=true),
                        "HTTP/1.1 200")
                    @test startswith(_julia_request(aport,
                        "GET /redirect HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"; full=true),
                        "HTTP/1.1 302")
                    @test startswith(_julia_request(aport,
                        "GET /stream HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"; full=true),
                        "HTTP/1.1 200")

                    # Abort a stream mid-body: the server reports it on retire.
                    _julia_request(aport, "GET /forever HTTP/1.1\r\nHost: x\r\n\r\n")
                    @test timedwait(() -> metrics_snapshot(ametrics).responses >= 4, 8.0) == :ok
                    s = metrics_snapshot(ametrics)
                    @test s.requests == 4
                    @test s.status_2xx == 3    # hello, completed stream, aborted stream
                    @test s.status_3xx == 1    # redirect
                    @test s.responses == 4
                    @test s.bytes_out > 0
                finally
                    stop!(aserver)
                    timedwait(() -> istaskdone(atask), 5.0)
                end
            end

            @testset "lifecycle hooks, status, and metrics (in-process sockets)" begin
                hport = port + 17
                events = String[]
                logger = AcceptanceLogger()
                metrics = ServerMetrics()
                hrouter = Trie()
                get!(hrouter, "/hello", _ -> text("hello"))
                get!(hrouter, "/boom", _ -> error("kaboom"))
                get!(hrouter, "/slow", _ -> (sleep(0.3); text("slow")))
                hserver = Server(; router=hrouter, port=hport, backend=:sockets,
                                 logger=logger, telemetry=metrics,
                                 executor=AsyncExecutor(worker_threads=1, max_pending=1),
                                 on_start = s -> push!(events, "start:$(isrunning(s))"),
                                 on_stop = s -> push!(events, "stop:$(isrunning(s))"))
                htask = Threads.@spawn start!(hserver; nworkers=1)
                try
                    _wait_ready(hport)
                    @test timedwait(() -> isrunning(hserver), 5.0) == :ok
                    @test server_status(hserver).running
                    @test startswith(_julia_request(hport,
                        "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                        "HTTP/1.1 200")
                    @test startswith(_julia_request(hport,
                        "GET /boom HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                        "HTTP/1.1 500")
                    @test timedwait(() -> length(logger.messages) >= 1, 5.0) == :ok
                    @test any(m -> m[1] == Error &&
                                   occursin("Ciro handler error on GET /boom", m[2]),
                              logger.messages)
                    @test timedwait(() -> metrics_snapshot(metrics).responses >= 2, 5.0) == :ok
                    @test timedwait(() ->
                        metrics_snapshot(metrics).active_connections == 0, 5.0) == :ok

                    # pending gauge and shed counter from the async executor
                    t1 = @async _julia_request(hport,
                        "GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
                        full=true)
                    @test timedwait(() ->
                        metrics_snapshot(metrics).pending == 1, 5.0) == :ok
                    t2 = @async _julia_request(hport,
                        "GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
                        full=true)
                    r1 = fetch(t1)
                    r2 = fetch(t2)
                    codes = sort([parse(Int, split(r, " ")[2]) for r in (r1, r2)])
                    @test codes == [200, 503]
                    @test timedwait(() ->
                        metrics_snapshot(metrics).shed >= 1, 5.0) == :ok
                    @test timedwait(() ->
                        metrics_snapshot(metrics).pending == 0, 5.0) == :ok
                    st = server_status(hserver)
                    @test st.pending == 0
                    @test st.shed == 1
                    @test st.max_connections == 1024
                finally
                    stop!(hserver)
                    timedwait(() -> istaskdone(htask), 5.0)
                end
                @test !isrunning(hserver)
                @test events == ["start:true", "stop:false"]
                @test !server_status(hserver).running
                @test server_status(hserver).connections == 0
            end

            @testset "async executor with nworkers == nthreads" begin
                # Default nworkers (2) equals the server's thread count: start!
                # must leave a thread free for handlers, otherwise this request
                # hangs and times out.
                cap_port = port + 13
                cap = _start_server(cap_port; threads=2,
                    extra=", executor=AsyncExecutor(worker_threads=2, max_pending=8)")
                try
                    _wait_ready(cap_port)
                    resp = roundtrip(cap_port,
                        "GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
                        timeout=10.0)
                    @test resp !== nothing && startswith(resp, "HTTP/1.1 200")
                finally
                    _kill_server(cap)
                end
            end

            @testset "sync handler time is not bounded by header timeout" begin
                slowp = port + 18
                sslow = _start_server(slowp; threads=2,
                    extra=", header_timeout_ms=100, backend=:sockets")
                try
                    _wait_ready(slowp)
                    resp = roundtrip(slowp,
                        "GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
                        timeout=5.0)
                    @test resp !== nothing && startswith(resp, "HTTP/1.1 200") &&
                          endswith(resp, "slow")
                finally
                    _kill_server(sslow)
                end
            end

            @testset "write_timeout_ms (both backends)" begin
                for backend in (:uring, :sockets)
                    wp = port + (backend === :uring ? 14 : 15)
                    ws = _start_server(wp; threads=4,
                        extra=", write_timeout_ms=100, executor=AsyncExecutor(worker_threads=2, max_pending=8), backend=:$backend")
                    try
                        _wait_ready(wp)

                        # Streaming is governed by stream_timeout_ms, not
                        # write_timeout_ms: a slow stream still completes.
                        c = TestClient(wp; timeout=5.0)
                        try
                            _send(c, "GET /stream-slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            hs = String(copy(_recv_until_headers(c)))
                            @test startswith(hs, "HTTP/1.1 200")
                            @test _read_chunked_body(c) == "one\ntwo\n"
                        finally
                            _close(c)
                        end

                        # Warm the huge-response route so JIT compilation cannot
                        # consume the client's sleep window before the write starts.
                        warm = TestClient(wp; timeout=5.0)
                        try
                            _send(warm, "GET /huge HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            @test length(_recv(warm, 9_000_000)) > 8_000_000
                        finally
                            _close(warm)
                        end

                        # A response blocked on a non-reading client is cut by
                        # write_timeout_ms; the server keeps serving others.
                        slow = TestClient(wp; timeout=2.0, rcvbuf=4096)
                        try
                            _send(slow, "GET /huge HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
                            sleep(0.6)
                            got = _recv(slow, 9_000_000)
                            @test length(got) < 8_000_000
                            resp = roundtrip(wp,
                                "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
                                timeout=5.0)
                            @test resp !== nothing && startswith(resp, "HTTP/1.1 200")
                        finally
                            _close(slow)
                        end
                    finally
                        _kill_server(ws)
                    end
                end
            end

            @testset "max_connections shedding (both backends)" begin
                for backend in (:uring, :sockets)
                    cap_port = port + (backend === :uring ? 10 : 11)
                    cap = _start_server(cap_port;
                        extra=", max_connections=1, backend=:$backend")
                    try
                        _wait_ready(cap_port)
                        # Hold one connection open (retrying in case the
                        # readiness probe's close has not been released yet).
                        held = nothing
                        for _ in 1:20
                            c = TestClient(cap_port; timeout=10.0)
                            try
                                _send(c, "GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
                                if startswith(read_response(c), "HTTP/1.1 200")
                                    held = c
                                    break
                                end
                            catch
                            end
                            _close(c)
                            sleep(0.1)
                        end
                        @test held !== nothing
                        try
                            resp = roundtrip(cap_port,
                                "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
                                timeout=10.0)
                            @test startswith(resp, "HTTP/1.1 503")
                            @test occursin("Retry-After: 1", resp)
                        finally
                            held === nothing || _close(held)
                        end
                    finally
                        _kill_server(cap)
                    end
                end
            end

            @testset "stop! drains and returns" begin
                # Exercise the supported API directly: start a server, then
                # stop it from another task and require start! to return after
                # the drain; socket-free keeps it deterministic under Pkg.test.
                drain_port = port + 2
                router = Trie()
                get!(router, "/hello", _ -> text("hello"))
                server = Server(; router, port=drain_port, backend=:sockets)
                task = Threads.@spawn start!(server; nworkers=1)
                try
                    _wait_ready(drain_port)
                    stop!(server)
                    @test timedwait(() -> istaskdone(task), 8.0) == :ok
                    @test !server.runtime.running[]
                finally
                    stop!(server)
                    timedwait(() -> istaskdone(task), 5.0)
                end
            end
        finally
            _kill_server(proc)
        end
    end
end

# Portable sockets-backend acceptance: runs on Windows/macOS/Linux without the
# native io_uring library, using Julia's libuv Sockets client.
@testset "Portable sockets acceptance" begin
    port = 20000 + (getpid() % 20000) + 100
    proc = _start_server(port; extra=", backend=:sockets")
    try
        _wait_ready_julia(port)

        req(data) = _julia_request(port, data; full=true)

        r = req("GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        @test startswith(r, "HTTP/1.1 200")
        @test occursin("hello", r)
        @test startswith(req("GET /bad-response HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                         "HTTP/1.1 500")
        @test startswith(req("GET /missing HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                         "HTTP/1.1 404")
        r405 = req("DELETE /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        @test startswith(r405, "HTTP/1.1 405")
        @test occursin("Allow:", r405)

        # RFC 9110/9112 request checks on the portable backend
        @test startswith(req("GET /hello HTTP/1.1\r\nConnection: close\r\n\r\n"), "HTTP/1.1 400")
        @test startswith(req("GET /hello HTTP/1.1\r\nHost: a\r\nHost: b\r\nConnection: close\r\n\r\n"),
                         "HTTP/1.1 400")
        r = req("GET http://example.com/hello?x=1 HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n")
        @test startswith(r, "HTTP/1.1 200")
        @test occursin("hello", r)
        @test startswith(req("GET /hello#frag HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                         "HTTP/1.1 400")
        @test startswith(req("GET not-a-target HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                         "HTTP/1.1 400")
        r = req("OPTIONS * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        @test startswith(r, "HTTP/1.1 200")
        @test occursin("Allow:", r)
        @test startswith(req("GET * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                         "HTTP/1.1 400")
        @test startswith(req("TRACE /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                         "HTTP/1.1 501")
        @test startswith(req("GEX /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"),
                         "HTTP/1.1 501")
        @test startswith(req("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\nConnection: close\r\n\r\n0\r\n\r\n"),
                         "HTTP/1.1 501")
        @test startswith(req("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked, gzip\r\nConnection: close\r\n\r\n0\r\n\r\n"),
                         "HTTP/1.1 400")

        # no-content statuses and HEAD
        r = req("GET /nocontent HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        @test startswith(r, "HTTP/1.1 204")
        @test !occursin("Content-Length", r)
        r = req("GET /notmodified HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        @test startswith(r, "HTTP/1.1 304")
        @test !occursin("Content-Length", r)
        r = req("HEAD /explicit-head HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        @test startswith(r, "HTTP/1.1 200")
        @test occursin("Content-Length: 9", r)
        @test !occursin("HEAD-body", r)

        # chunked request body
        r = req("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n")
        @test startswith(r, "HTTP/1.1 200")
        @test endswith(r, "hello")

        # keep-alive: two requests on one connection
        sock = Sockets.connect(Sockets.IPv4("127.0.0.1"), port)
        try
            write(sock, "GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
            flush(sock)
            r1 = _julia_read_response(sock)
            write(sock, "GET /head HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            flush(sock)
            r2 = _julia_read_response(sock)
            @test startswith(r1, "HTTP/1.1 200")
            @test occursin("hello", r1)
            @test startswith(r2, "HTTP/1.1 200")
            @test occursin("content", r2)
        finally
            close(sock)
        end
    finally
        _kill_server(proc)
    end

    # Streaming/SSE on the sockets backend with AsyncExecutor
    stream_port = port + 1
    sproc = _start_server(stream_port; threads=4,
        extra=", executor=AsyncExecutor(worker_threads=2, max_pending=8), backend=:sockets")
    try
        _wait_ready_julia(stream_port)
        r = _julia_request(stream_port,
            "GET /stream HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"; full=true)
        @test startswith(r, "HTTP/1.1 200")
        @test occursin("Transfer-Encoding: chunked", r)
        @test count("chunk\r\n", r) == 3
        @test endswith(r, "0\r\n\r\n")
        r = _julia_request(stream_port,
            "GET /events HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"; full=true)
        @test startswith(r, "HTTP/1.1 200")
        @test occursin("event: tick", r)
    finally
        _kill_server(sproc)
    end

    # In-process sockets server: graceful stop! drains and returns
    drain_port = port + 2
    drouter = Trie()
    get!(drouter, "/hello", _ -> text("hello"))
    dserver = Server(; router=drouter, port=drain_port, backend=:sockets)
    dtask = Threads.@spawn start!(dserver; nworkers=1)
    try
        _wait_ready_julia(drain_port)
        stop!(dserver)
        @test timedwait(() -> istaskdone(dtask), 8.0) == :ok
        @test !dserver.runtime.running[]
    finally
        stop!(dserver)
        timedwait(() -> istaskdone(dtask), 5.0)
    end
end
