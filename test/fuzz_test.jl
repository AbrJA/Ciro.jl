using Test
using Random
using Ciro
import Ciro.HTTP: AbstractIO, HTTPConfig, HTTPConn, http_on_read, http_on_write,
                 io_config, io_running, io_read, io_acquire_buffer, io_write,
                 io_on_write, io_shutdown, io_close, io_release, io_dispatch

# Deterministic, fast fuzz/property checks. Longer runs can be requested with
# CIRO_FUZZ_ITERS / CIRO_FUZZ_SEED (used by the nightly soak workflow).

const _FUZZ_ITERS = max(1, parse(Int, get(ENV, "CIRO_FUZZ_ITERS", "120")))
const _FUZZ_SEED = parse(Int, get(ENV, "CIRO_FUZZ_SEED", "20261230"))

mutable struct FuzzMemIO <: AbstractIO
    router :: Ciro.Interface.AbstractRouter
    cfg    :: HTTPConfig
    output :: Vector{UInt8}
    writes :: Vector{Tuple{HTTPConn,Int}}
    closed :: Bool
    released :: Bool
end

function FuzzMemIO(router; max_body_size::Int=64, max_header_bytes::Int=512,
                   max_headers::Int=16)
    cfg = HTTPConfig(max_header_bytes, max_body_size, 5_000, 5_000, 5_000,
                     max_headers, 0, 0)
    return FuzzMemIO(router, cfg, UInt8[], Tuple{HTTPConn,Int}[], false, false)
end

io_config(io::FuzzMemIO) = io.cfg
io_running(::FuzzMemIO) = true
io_read(io::FuzzMemIO, st::HTTPConn) = (st.inflight = :read; 0)
io_acquire_buffer(::FuzzMemIO, ::HTTPConn) = UInt8[]

function io_write(io::FuzzMemIO, st::HTTPConn, buf::Vector{UInt8}, len::Int)::Int
    append!(io.output, @view buf[1:len])
    push!(io.writes, (st, len))
    st.inflight = :write
    return 0
end

io_on_write(::FuzzMemIO, ::HTTPConn, ::Int) = :done
io_shutdown(io::FuzzMemIO, ::HTTPConn) = (io.closed = true; nothing)
io_close(io::FuzzMemIO, ::HTTPConn) = (io.closed = true; nothing)
io_release(io::FuzzMemIO, ::HTTPConn) = (io.released = true; nothing)

function io_dispatch(io::FuzzMemIO, req::Ciro.Interface.Request)
    return Ciro.Runtime.dispatch(io.router, SyncExecutor(), DefaultCatcher(), req)
end

function _fuzz_router()
    router = Trie()
    get!(router, "/", _ -> text("ok"))
    get!(router, "/users/:id::Int", ctx -> text("id=" * string(param(ctx, :id))))
    post!(router, "/echo", ctx -> text(body(ctx)))
    get!(router, "/files/*", ctx -> text(path(ctx)))
    post!(router, "/tiny", ctx -> text(body(ctx));
          limits=RouteLimits(max_body_size=8))
    return router
end

function _fuzz_complete_writes!(io::FuzzMemIO)
    while !isempty(io.writes) && !io.closed && !io.released
        st, n = popfirst!(io.writes)
        st.inflight = :none
        http_on_write(io, st, n)
    end
    return nothing
end

function _fuzz_run(router, chunks::Vector{Vector{UInt8}}; cfg=FuzzMemIO(router))
    io = cfg
    st = HTTPConn(nothing; max_headers=io.cfg.max_headers)
    for chunk in chunks
        _fuzz_complete_writes!(io)
        (io.closed || io.released) && break
        isempty(chunk) && continue
        st.inflight = :none
        GC.@preserve chunk http_on_read(io, st, pointer(chunk), length(chunk))
        _fuzz_complete_writes!(io)
    end
    _fuzz_complete_writes!(io)
    out = String(copy(io.output))
    # The Date header changes every second; normalize it so split-invariance
    # comparisons do not flake when a test crosses a second boundary.
    out = replace(out, r"Date: [^\r\n]*\r\n" => "Date: <fixed>\r\n")
    return out, io.closed, io.released
end

function _fuzz_split(rng::AbstractRNG, data::Vector{UInt8}; max_chunk::Int=17)
    out = Vector{UInt8}[]
    pos = 1
    n = length(data)
    while pos <= n
        take = rand(rng, 1:min(max_chunk, n - pos + 1))
        push!(out, data[pos:pos + take - 1])
        pos += take
    end
    return out
end

function _fuzz_chunked(rng::AbstractRNG, body::Vector{UInt8})
    io = IOBuffer()
    pos = 1
    while pos <= length(body)
        take = rand(rng, 1:min(7, length(body) - pos + 1))
        hex = string(take; base=16)
        print(io, rand(rng, Bool) ? uppercase(hex) : hex, "\r\n")
        write(io, @view body[pos:pos + take - 1])
        print(io, "\r\n")
        pos += take
    end
    print(io, "0\r\n")
    rand(rng, Bool) && print(io, "X-Trailer: ok\r\n")
    print(io, "\r\n")
    return Vector{UInt8}(take!(io))
end

function _fuzz_connection_header(rng::AbstractRNG)
    mode = rand(rng, 1:3)
    mode == 1 && return "Connection: close\r\n"
    mode == 2 && return "Connection: keep-alive\r\n"
    return ""
end

function _fuzz_random_request(rng::AbstractRNG)
    kind = rand(rng, 1:5)
    conn = _fuzz_connection_header(rng)
    extra = rand(rng, Bool) ? "X-Fuzz: $(rand(rng, 1:9999))\r\n" : ""
    if kind == 1
        target = rand(rng, Bool) ? "/" : "/?q=$(rand(rng, 1:999))"
        raw = "GET $target HTTP/1.1\r\nHost: x\r\n" * conn * extra * "\r\n"
        return Vector{UInt8}(raw), 200
    elseif kind == 2
        id = rand(rng, -1000:1000)
        target = "/users/$id" * (rand(rng, Bool) ? "?x=1" : "")
        raw = "GET $target HTTP/1.1\r\nHost: x\r\n" * conn * extra * "\r\n"
        return Vector{UInt8}(raw), 200
    elseif kind == 3
        segs = [rand(rng, ["a", "b", "c", "d"]) for _ in 1:rand(rng, 1:3)]
        target = "/files/" * join(segs, "/")
        raw = "GET $target HTTP/1.1\r\nHost: x\r\n" * conn * extra * "\r\n"
        return Vector{UInt8}(raw), 200
    elseif kind == 4
        n = rand(rng, 0:40)
        payload = Vector{UInt8}(rand(rng, UInt8('a'):UInt8('z'), n))
        if rand(rng, Bool)
            raw = "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: $n\r\n" *
                  conn * extra * "\r\n"
            raw = Vector{UInt8}(raw)
            append!(raw, payload)
        else
            raw = Vector{UInt8}("POST /echo HTTP/1.1\r\nHost: x\r\n" *
                                "Transfer-Encoding: chunked\r\n" * conn * extra * "\r\n")
            append!(raw, _fuzz_chunked(rng, payload))
        end
        return raw, 200
    else
        id = rand(rng, 0:99)
        raw = "GET / HTTP/1.1\r\nHost: x\r\n" * conn * extra * "\r\n" *
              "GET /users/$id HTTP/1.1\r\nHost: x\r\n" *
              (rand(rng, Bool) ? "Connection: close\r\n" : "") * "\r\n"
        return Vector{UInt8}(raw), 200
    end
end

function _fuzz_params(res, path::AbstractString)
    res.params === () && return ()
    out = Pair{Symbol,String}[]
    for (k, v) in res.params
        if v isa UnitRange
            push!(out, k => String(path[v]))
        else
            push!(out, k => String(v))
        end
    end
    return out
end

function _fuzz_contains_bytes(haystack::Vector{UInt8}, needle::Vector{UInt8})::Bool
    m = length(needle)
    m == 0 && return true
    last = length(haystack) - m + 1
    @inbounds for i in 1:last
        matched = true
        for j in 1:m
            if haystack[i + j - 1] != needle[j]
                matched = false
                break
            end
        end
        matched && return true
    end
    return false
end

function _fuzz_route_sig(router, method::UInt8, path::String, captures)
    r = route(router, method, path)
    r! = route!(router, method, path, captures)
    sig(rr) = (matched(rr), not_found(rr), method_not_allowed(rr),
               rr.allowed, _fuzz_params(rr, path))
    return sig(r), sig(r!)
end

const _FUZZ_FIXED = [
    "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
    "GET /users/42 HTTP/1.1\r\nHost: x\r\n\r\n",
    "HEAD / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
    "GET /missing HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
    "DELETE / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
    "GET / HTTP/1.1\r\nConnection: close\r\n\r\n",
    "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello",
    "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" *
        "3\r\nabc\r\n2\r\nde\r\n0\r\nX-T: 1\r\n\r\n",
    "POST /echo HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello",
    "POST /tiny HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\nConnection: close\r\n\r\n123456789",
    "POST /tiny HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" *
        "5\r\nhello\r\n5\r\nworld\r\n0\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: x\r\n\r\nGET /users/7 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
    "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" *
        "3\r\nabc\r\n0\r\n\r\n" *
        "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" *
        "3\r\ndef\r\n0\r\n\r\n",
    "BAD REQUEST\r\n\r\n",
]

@testset "Fuzz / property tests" begin
    rng = MersenneTwister(_FUZZ_SEED)
    router = _fuzz_router()

    @testset "HTTP state machine is chunk-split invariant" begin
        for raw in _FUZZ_FIXED
            data = Vector{UInt8}(raw)
            ref, ref_closed, ref_released = _fuzz_run(router, [data])
            @test !isempty(ref)
            @test startswith(ref, "HTTP/1.1 ")
            if occursin("3\r\nabc\r\n0\r\n\r\n", raw) && occursin("3\r\ndef\r\n0\r\n\r\n", raw)
                @test occursin("abc", ref)
                @test occursin("def", ref)
            end

            for _ in 1:3
                chunks = _fuzz_split(rng, data)
                out, closed, released = _fuzz_run(router, chunks)
                @test out == ref
                @test closed == ref_closed
                @test released == ref_released
            end
            # Byte-at-a-time is the most adversarial split.
            byte_chunks = [data[i:i] for i in eachindex(data)]
            out, closed, released = _fuzz_run(router, byte_chunks)
            @test out == ref
            @test closed == ref_closed && released == ref_released
        end
    end

    @testset "Random valid requests across random splits" begin
        for _ in 1:_FUZZ_ITERS
            data, expected_status = _fuzz_random_request(rng)
            ref, ref_closed, ref_released = _fuzz_run(router, [data])
            @test startswith(ref, "HTTP/1.1 $expected_status")

            for _ in 1:2
                out, closed, released =
                    _fuzz_run(router, _fuzz_split(rng, data))
                @test out == ref
                @test closed == ref_closed
                @test released == ref_released
            end
        end
    end

    @testset "Malformed and arbitrary bytes never crash the state machine" begin
        for _ in 1:_FUZZ_ITERS
            n = rand(rng, 0:160)
            data = Vector{UInt8}(rand(rng, UInt8(0):UInt8(255), n))
            chunks = isempty(data) ? [data] : _fuzz_split(rng, data)
            out, _, _ = _fuzz_run(router, chunks)
            @test isempty(out) || startswith(out, "HTTP/1.1 ")
            @test sizeof(out) <= 65_536
        end
    end

    @testset "Multipart random forms and mutations" begin
        for _ in 1:_FUZZ_ITERS
            boundary = "FuzzBoundary" * string(rand(rng, 100_000:999_999))
            nparts = rand(rng, 0:4)
            parts = NamedTuple[]
            blob = UInt8[]
            for i in 1:nparts
                name = "field" * string(rand(rng, 1:99))
                filename = rand(rng, Bool) ? nothing : "file" * string(i) * ".bin"
                ctype = rand(rng, Bool) ? nothing : "application/octet-stream"
                data = Vector{UInt8}(rand(rng, UInt8(0):UInt8(255), rand(rng, 0:48)))
                append!(blob, data)
                push!(parts, (; name, filename, ctype, data))
            end
            while _fuzz_contains_bytes(blob, Vector{UInt8}(boundary))
                boundary = "FuzzBoundary" * string(rand(rng, 100_000:999_999))
            end

            io = IOBuffer()
            rand(rng, Bool) && write(io, "preamble\r\n")
            for p in parts
                print(io, "--", boundary, "\r\nContent-Disposition: form-data; name=\"",
                      p.name, "\"")
                p.filename === nothing || print(io, "; filename=\"", p.filename, "\"")
                print(io, "\r\n")
                p.ctype === nothing || print(io, "Content-Type: ", p.ctype, "\r\n")
                print(io, "\r\n")
                write(io, p.data)
                print(io, "\r\n")
            end
            print(io, "--", boundary, "--\r\n")
            rand(rng, Bool) && write(io, "epilogue")
            body = take!(io)

            form = parse_multipart(boundary, body)
            @test form.boundary == boundary
            @test length(form) == nparts
            for (i, p) in enumerate(parts)
                part = form[i]
                @test part.name == p.name
                @test part.filename == p.filename
                @test part.data == p.data
                @test part.content_type ==
                      (p.ctype === nothing ? "text/plain" : p.ctype)
            end
            if nparts >= 1
                @test_throws ArgumentError parse_multipart(boundary, body; max_parts=0)
            end

            # Mutations must either parse or throw ArgumentError, never crash.
            mutated = copy(body)
            if !isempty(mutated)
                op = rand(rng, 1:4)
                if op == 1
                    deleteat!(mutated, rand(rng, eachindex(mutated)))
                elseif op == 2
                    insert!(mutated, rand(rng, 1:length(mutated) + 1),
                            rand(rng, UInt8(0):UInt8(255)))
                elseif op == 3
                    mutated[rand(rng, eachindex(mutated))] = rand(rng, UInt8(0):UInt8(255))
                else
                    resize!(mutated, rand(rng, 0:length(mutated)))
                end
            end
            try
                parse_multipart("FuzzBoundary" * string(rand(rng, 1:9)), mutated)
            catch err
                @test err isa ArgumentError
            end
        end
    end

    @testset "Frozen router matches generic trie (route / route! parity)" begin
        r = Trie()
        patterns = ["/a", "/a/b", "/a/:id::Int", "/a/:name", "/b/*", "/b/c",
                    "/c/:id::UUID", "/:x/end"]
        for _ in 1:15
            pattern = rand(rng, patterns)
            method = rand(rng, (Methods.GET, Methods.POST, Methods.PUT,
                                Methods.DELETE, Methods.PATCH, Methods.HEAD))
            try
                register!(r, method, pattern, _ -> text("ok"))
            catch err
                err isa ArgumentError || rethrow()
            end
        end
        paths = ["/", "/a", "/a/b", "/a/42", "/a/hello", "/b", "/b/c",
                 "/b/x/y", "/c/550e8400-e29b-41d4-a716-446655440000",
                 "//a//b", "/a/", "/x/end", "/upload", "/nope"]
        methods = [Methods.GET, Methods.POST, Methods.PUT, Methods.DELETE,
                   Methods.PATCH, Methods.HEAD, Methods.OPTIONS]
        for _ in 1:_FUZZ_ITERS
            path = rand(rng, paths)
            method = rand(rng, methods)
            captures = Pair{Symbol,UnitRange{Int}}[]
            before = _fuzz_route_sig(r, method, path, captures)
            freeze!(r)
            after = _fuzz_route_sig(r, method, path, captures)
            @test before == after
        end
    end
end
