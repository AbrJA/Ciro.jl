if !isempty(PROGRAM_FILE) && abspath(PROGRAM_FILE) == @__FILE__
    using Pkg
    Pkg.activate(@__DIR__; io=devnull)
end

module CiroWebFrameworks

using Ciro
using JSON
using SHA
using Ciro.HTTP: HTTPConn, parse_request_head!, head_length, _build_request
using Ciro.Runtime: dispatch

const _MAX_ID = 1_000_000

function _request_media_type(ctx)::String
    raw = content_type(ctx)
    isempty(raw) && return ""
    media, _ = try
        parse_content_type(raw)
    catch
        return ""
    end
    return media
end

function _is_json_media_type(media::AbstractString)::Bool
    (media == "application/json" || media == "text/x-json" ||
     media == "application/jsonrequest") && return true
    endswith(media, "+json") || return false
    slash = findfirst('/', media)
    (slash !== nothing && slash > 1) || return false
    return ncodeunits(media) - slash > 5
end

@inline function _valid_user_id(id::AbstractString)::Bool
    ncodeunits(id) == 8 || return false
    @inbounds for i in 1:8
        b = codeunit(id, i)
        (UInt8('0') <= b <= UInt8('9')) || return false
    end
    return true
end

@inline function _valid_seed(seed::AbstractString)::Bool
    ncodeunits(seed) == 8 || return false
    @inbounds for i in 1:8
        b = codeunit(seed, i)
        (UInt8('a') <= b <= UInt8('z')) || return false
    end
    return true
end

function _query_pairs_or_nothing(ctx)
    return try
        query_pairs(ctx)
    catch
        nothing
    end
end

function _handle_user(ctx)
    id = try
        percent_decode(param(ctx, :id))
    catch
        return fail(400, "Bad Request")
    end
    _valid_user_id(id) || return fail(400, "Bad Request")
    return json((id = id,))
end

function _handle_serialization(ctx)
    pairs = _query_pairs_or_nothing(ctx)
    pairs === nothing && return fail(400, "Bad Request")
    length(pairs) == 1 || return fail(400, "Bad Request")
    pair = pairs[1]
    (pair.first == "seed" && _valid_seed(pair.second)) ||
        return fail(400, "Bad Request")
    seed = pair.second
    return json([(seed = seed,) for _ in 1:100])
end

function _handle_deserialization(ctx)
    _is_json_media_type(_request_media_type(ctx)) ||
        return fail(415, "Unsupported Media Type")
    pairs = _query_pairs_or_nothing(ctx)
    pairs === nothing && return fail(400, "Bad Request")
    isempty(pairs) || return fail(400, "Bad Request")
    doc = try
        json_body(ctx)
    catch
        return fail(400, "Bad Request")
    end
    doc isa AbstractDict || return fail(400, "Bad Request")
    haskey(doc, "items") || return fail(400, "Bad Request")
    items = doc["items"]
    items isa AbstractVector || return fail(400, "Bad Request")
    length(items) == 100 || return fail(400, "Bad Request")
    checksum = 0
    for item in items
        item isa AbstractDict || return fail(400, "Bad Request")
        haskey(item, "id") || return fail(400, "Bad Request")
        id = item["id"]
        if id isa Bool
            return fail(400, "Bad Request")
        elseif id isa Integer
            (0 <= id <= _MAX_ID) || return fail(400, "Bad Request")
            checksum += Int(id)
        elseif id isa AbstractFloat
            (isfinite(id) && isinteger(id) && 0 <= id <= _MAX_ID) ||
                return fail(400, "Bad Request")
            checksum += Int(id)
        else
            return fail(400, "Bad Request")
        end
    end
    return json((count = length(items), checksum = checksum))
end

function _handle_upload(ctx)
    _request_media_type(ctx) == "multipart/form-data" ||
        return fail(415, "Unsupported Media Type")
    form = try
        parse_multipart(ctx)
    catch
        return fail(400, "Bad Request")
    end
    selected = nothing
    for part in form.parts
        (part.name == "file" && part.filename !== nothing) || continue
        selected === nothing || return fail(400, "Bad Request")
        selected = part
    end
    selected === nothing && return fail(400, "Bad Request")
    data = selected.data
    first_byte = isempty(data) ? nothing : Int(data[1])
    last_byte = isempty(data) ? nothing : Int(data[end])
    checksum = bytes2hex(sha256(data))
    return json((first_byte = first_byte, last_byte = last_byte, checksum = checksum))
end

function build_router()
    router = Trie()
    get!(router, "/", _ -> Response(200, (), ""))
    get!(router, "/user/:id", _handle_user)
    post!(router, "/user", _ -> Response(200, (), ""))
    get!(router, "/serialization", _handle_serialization)
    post!(router, "/deserialization", _handle_deserialization)
    post!(router, "/upload", _handle_upload)
    return router
end

function _warmup_call(router::Trie, method::String, target::String,
                      headers::Vector{Pair{String,String}}, body::Vector{UInt8})
    io = IOBuffer()
    print(io, method, " ", target, " HTTP/1.1\r\nHost: 127.0.0.1\r\n")
    for (k, v) in headers
        print(io, k, ": ", v, "\r\n")
    end
    isempty(body) || print(io, "Content-Length: ", length(body), "\r\n")
    print(io, "\r\n")
    raw = take!(io)
    append!(raw, body)
    st = HTTPConn(nothing)
    append!(st.rbuf, raw)
    st.rlen = length(raw)
    parse_request_head!(st.hbuf, st.rbuf) === :done ||
        error("warmup request head parse failed")
    st.header_len = head_length(st.hbuf)
    st.body_need = length(body)
    req = _build_request(st)
    dispatch(router, SyncExecutor(), DefaultCatcher(), req)
    return nothing
end

"""Compile the six route handlers, JSON, and multipart code before listening."""
function warmup!(router::Trie)
    _warmup_call(router, "GET", "/", Pair{String,String}[], UInt8[])
    _warmup_call(router, "GET", "/user/00000042", Pair{String,String}[], UInt8[])
    _warmup_call(router, "GET", "/user/123", Pair{String,String}[], UInt8[])
    _warmup_call(router, "POST", "/user", ["Content-Type" => "text/plain"], UInt8[])
    _warmup_call(router, "GET", "/serialization?seed=abcdefgh",
                 Pair{String,String}[], UInt8[])
    _warmup_call(router, "GET", "/serialization?seed=bad",
                 Pair{String,String}[], UInt8[])
    items = join(("{\"id\":$i}" for i in 0:99), ",")
    jbody = Vector{UInt8}(codeunits("{\"items\":[" * items * "]}"))
    _warmup_call(router, "POST", "/deserialization",
                 ["Content-Type" => "application/json"], jbody)
    _warmup_call(router, "POST", "/deserialization",
                 ["Content-Type" => "application/json"],
                 Vector{UInt8}(codeunits("{")))
    _warmup_call(router, "POST", "/deserialization",
                 ["Content-Type" => "text/plain"], UInt8[])
    boundary = "warmup-boundary"
    mbody = Vector{UInt8}(codeunits(
        "--$boundary\r\n" *
        "Content-Disposition: form-data; name=\"file\"; filename=\"warmup.bin\"\r\n" *
        "Content-Type: application/octet-stream\r\n\r\nx\r\n" *
        "--$boundary--\r\n"))
    _warmup_call(router, "POST", "/upload",
                 ["Content-Type" => "multipart/form-data; boundary=$boundary"], mbody)
    _warmup_call(router, "POST", "/upload",
                 ["Content-Type" => "text/plain"], UInt8[])
    return nothing
end

function build_server(; router::Trie = build_router(),
                      port::Int = parse(Int, get(ENV, "PORT", "3000")),
                      host::AbstractString = "0.0.0.0",
                      backend::Symbol = :auto)
    return Server(; router = router, host = host, port = port, backend = backend)
end

function main()
    router = build_router()
    warmup!(router)
    server = build_server(; router = router)
    start!(server)
    return nothing
end

export build_router, build_server, warmup!, main

end # module

if !isempty(PROGRAM_FILE) && abspath(PROGRAM_FILE) == @__FILE__
    CiroWebFrameworks.main()
end
