# Multipart/form-data parsing (RFC 7578 / RFC 2046), in-memory and dependency-free.

"""
    MultipartPart

One part of a `multipart/form-data` body. `data` holds the exact bytes of the
part body (owned copy, binary-safe). `filename` is `nothing` for plain form
fields and for file inputs with an empty filename (`filename=""`).
`content_type` defaults to `"text/plain"` (RFC 7578 §4.4) when the part has no
`Content-Type` header.
"""
struct MultipartPart
    name         :: String
    filename     :: Union{Nothing,String}
    content_type :: String
    headers      :: Vector{Pair{String,String}}
    data         :: Vector{UInt8}
end

"""
    MultipartForm

Parsed `multipart/form-data` body. `parts` preserves wire order and duplicate
field names (RFC 7578 §4.3); `boundary` is the validated boundary parameter.
Iteration/indexing with an integer yields parts in order; `form[name]` returns
the first part named `name`, and [`multipart_parts`](@ref) returns all matches.
"""
struct MultipartForm
    boundary :: String
    parts    :: Vector{MultipartPart}
end

Base.length(form::MultipartForm)::Int = length(form.parts)
Base.isempty(form::MultipartForm)::Bool = isempty(form.parts)
Base.iterate(form::MultipartForm, state::Int=1) = iterate(form.parts, state)
Base.getindex(form::MultipartForm, i::Integer) = form.parts[i]
function Base.getindex(form::MultipartForm, name::AbstractString)
    for part in form.parts
        part.name == name && return part
    end
    throw(KeyError(name))
end
function Base.get(form::MultipartForm, name::AbstractString, default=nothing)
    for part in form.parts
        part.name == name && return part
    end
    return default
end
function Base.haskey(form::MultipartForm, name::AbstractString)::Bool
    for part in form.parts
        part.name == name && return true
    end
    return false
end

@inline function _valid_boundary(boundary::AbstractString)::Bool
    n = ncodeunits(boundary)
    (n == 0 || n > 70) && return false
    @inbounds for i in 1:n
        c = codeunit(boundary, i)
        valid = (UInt8('0') <= c <= UInt8('9')) ||
                (UInt8('A') <= c <= UInt8('Z')) ||
                (UInt8('a') <= c <= UInt8('z')) ||
                c == UInt8('\'') || c == UInt8('(') || c == UInt8(')') ||
                c == UInt8('+') || c == UInt8('_') || c == UInt8(',') ||
                c == UInt8('-') || c == UInt8('.') || c == UInt8('/') ||
                c == UInt8(':') || c == UInt8('=') || c == UInt8('?') ||
                c == UInt8(' ')
        valid || return false
    end
    @inbounds codeunit(boundary, n) == UInt8(' ') && return false
    return true
end

@inline function _find_bytes(haystack::AbstractVector{UInt8}, needle::Vector{UInt8},
                             start::Int)::Int
    n = length(haystack)
    m = length(needle)
    last_start = n - m + 1
    i = start
    @inbounds while i <= last_start
        matched = true
        for j in 1:m
            if haystack[i + j - 1] != needle[j]
                matched = false
                break
            end
        end
        matched && return i
        i += 1
    end
    return 0
end

@inline function _boundary_suffix_ok(body::AbstractVector{UInt8}, after::Int)::Bool
    n = length(body)
    after + 1 <= n || return false
    @inbounds b1 = body[after]
    @inbounds b2 = body[after + 1]
    return (b1 == 0x0d && b2 == 0x0a) || (b1 == 0x2d && b2 == 0x2d)
end

function _split_quoted(s::AbstractString, delim::Char)
    out = String[]
    buf = IOBuffer()
    in_quote = false
    escaped = false
    for c in s
        if escaped
            write(buf, c)
            escaped = false
        elseif in_quote && c == '\\'
            write(buf, c)
            escaped = true
        elseif c == '"'
            in_quote = !in_quote
            write(buf, c)
        elseif c == delim && !in_quote
            push!(out, String(take!(buf)))
        else
            write(buf, c)
        end
    end
    push!(out, String(take!(buf)))
    return out
end

function _unquote_header_value(value::AbstractString)::String
    s = strip(value)
    n = ncodeunits(s)
    (n >= 2 && @inbounds(codeunit(s, 1)) == UInt8('"') &&
     @inbounds(codeunit(s, n)) == UInt8('"')) || return String(s)
    n == 2 && return ""
    inner = SubString(s, nextind(s, firstindex(s)), prevind(s, lastindex(s)))
    out = IOBuffer()
    i = firstindex(inner)
    last = lastindex(inner)
    while i <= last
        c = inner[i]
        if c == '\\' && i < last
            i = nextind(inner, i)
            write(out, inner[i])
        else
            write(out, c)
        end
        i = nextind(inner, i)
    end
    return String(take!(out))
end

function _parse_part_headers(body::AbstractVector{UInt8}, start::Int, stop::Int)
    headers = Pair{String,String}[]
    start > stop && return headers
    text = String(Vector{UInt8}(body[start:stop]))
    for line in split(text, "\r\n")
        isempty(line) && throw(ArgumentError("empty multipart part header line"))
        (line[1] == ' ' || line[1] == '\t') &&
            throw(ArgumentError("folded multipart part header"))
        colon = findfirst(':', line)
        colon === nothing && throw(ArgumentError("malformed multipart part header"))
        name = colon == firstindex(line) ? "" :
               String(strip(SubString(line, firstindex(line), prevind(line, colon))))
        isempty(name) && throw(ArgumentError("empty multipart part header name"))
        value = colon == lastindex(line) ? "" :
                String(strip(SubString(line, nextind(line, colon), lastindex(line))))
        push!(headers, name => value)
    end
    return headers
end

function _build_part(headers::Vector{Pair{String,String}}, data::Vector{UInt8})
    disposition = nothing
    content_type = "text/plain"
    for (k, v) in headers
        if hdr_key_eq_ci(k, "content-disposition")
            disposition === nothing ||
                throw(ArgumentError("duplicate Content-Disposition in multipart part"))
            disposition = v
        elseif hdr_key_eq_ci(k, "content-type")
            content_type = String(v)
        end
    end
    disposition === nothing &&
        throw(ArgumentError("multipart part missing Content-Disposition"))

    tokens = _split_quoted(disposition, ';')
    kind = lowercase(strip(tokens[1]))
    kind == "form-data" ||
        throw(ArgumentError("unsupported multipart disposition $(repr(kind))"))

    name = nothing
    filename = nothing
    for i in 2:length(tokens)
        token = strip(tokens[i])
        isempty(token) && continue
        pieces = split(token, '='; limit=2)
        length(pieces) == 2 ||
            throw(ArgumentError("malformed Content-Disposition parameter"))
        key = lowercase(strip(pieces[1]))
        val = _unquote_header_value(pieces[2])
        if key == "name"
            name === nothing ||
                throw(ArgumentError("duplicate name parameter in multipart part"))
            name = val
        elseif key == "filename"
            filename = isempty(val) ? nothing : val
        end
    end
    name === nothing && throw(ArgumentError("multipart part missing name parameter"))
    return MultipartPart(name, filename, content_type, headers, data)
end

"""
    parse_multipart(boundary, body; max_parts=1024, max_part_size=typemax(Int)) -> MultipartForm
    parse_multipart(request_or_context; max_parts=1024, max_part_size=typemax(Int)) -> MultipartForm

Parse a `multipart/form-data` body. The two-argument form takes the boundary
parameter value and the raw body bytes/string. The one-argument form validates
the request `Content-Type` (`multipart/form-data` with a non-empty, RFC 2046
valid `boundary`). Parts are returned in wire order with duplicate names
preserved; `filename=""` is normalized to `nothing`. Malformed framing, missing
or invalid boundaries, and missing `Content-Disposition`/`name` throw
`ArgumentError`.
"""
function parse_multipart(boundary::AbstractString, body::AbstractVector{UInt8};
                         max_parts::Int=1024,
                         max_part_size::Int=typemax(Int))::MultipartForm
    _valid_boundary(boundary) ||
        throw(ArgumentError("invalid multipart boundary $(repr(boundary))"))
    max_parts >= 0 || throw(ArgumentError("max_parts must be >= 0, got $max_parts"))
    max_part_size >= 0 ||
        throw(ArgumentError("max_part_size must be >= 0, got $max_part_size"))

    nb = ncodeunits(boundary)
    marker = Vector{UInt8}(undef, 2 + nb)
    marker[1] = 0x2d
    marker[2] = 0x2d
    @inbounds for i in 1:nb
        marker[2 + i] = codeunit(boundary, i)
    end
    delimiter = Vector{UInt8}(undef, 2 + length(marker))
    delimiter[1] = 0x0d
    delimiter[2] = 0x0a
    copyto!(delimiter, 3, marker, 1, length(marker))
    crlfcrlf = UInt8[0x0d, 0x0a, 0x0d, 0x0a]

    n = length(body)
    pos = _find_bytes(body, marker, 1)
    while pos != 0
        at_line_start = pos == 1 ||
            (pos >= 3 && @inbounds(body[pos - 2] == 0x0d && body[pos - 1] == 0x0a))
        if at_line_start && _boundary_suffix_ok(body, pos + length(marker))
            break
        end
        pos = _find_bytes(body, marker, pos + 1)
    end
    pos == 0 && throw(ArgumentError("multipart boundary not found in body"))

    parts = MultipartPart[]
    cursor = pos + length(marker)
    while true
        if cursor + 1 <= n &&
           @inbounds(body[cursor] == 0x2d && body[cursor + 1] == 0x2d)
            break   # closing delimiter; epilogue is ignored
        end
        if cursor + 1 <= n &&
           @inbounds(body[cursor] == 0x0d && body[cursor + 1] == 0x0a)
            cursor += 2
        else
            throw(ArgumentError("malformed multipart boundary delimiter"))
        end
        length(parts) >= max_parts &&
            throw(ArgumentError("multipart body exceeds max_parts=$max_parts"))

        header_end = _find_bytes(body, crlfcrlf, cursor)
        header_end == 0 && throw(ArgumentError("malformed multipart part headers"))
        headers = _parse_part_headers(body, cursor, header_end - 1)
        data_start = header_end + 4

        dpos = _find_bytes(body, delimiter, data_start)
        while dpos != 0 && !_boundary_suffix_ok(body, dpos + length(delimiter))
            dpos = _find_bytes(body, delimiter, dpos + 1)
        end
        dpos == 0 && throw(ArgumentError("unterminated multipart part"))
        data_end = dpos - 1
        part_len = data_end - data_start + 1
        part_len > max_part_size &&
            throw(ArgumentError("multipart part exceeds max_part_size=$max_part_size"))
        data = part_len > 0 ? Vector{UInt8}(body[data_start:data_end]) : UInt8[]
        push!(parts, _build_part(headers, data))
        cursor = dpos + length(delimiter)
    end
    return MultipartForm(String(boundary), parts)
end

parse_multipart(boundary::AbstractString, body::AbstractString; kwargs...) =
    parse_multipart(boundary, Vector{UInt8}(codeunits(String(body))); kwargs...)

function parse_multipart(req::Request; max_parts::Int=1024,
                         max_part_size::Int=typemax(Int))::MultipartForm
    ct = content_type(req)
    isempty(ct) && throw(ArgumentError("missing Content-Type header"))
    media, params = parse_content_type(ct)
    media == "multipart/form-data" ||
        throw(ArgumentError("expected multipart/form-data, got $(repr(media))"))
    boundary = nothing
    for (k, v) in params
        k == "boundary" && (boundary = v)
    end
    (boundary === nothing || isempty(boundary)) &&
        throw(ArgumentError("multipart/form-data missing boundary parameter"))
    return parse_multipart(boundary, raw_body(req);
                           max_parts=max_parts, max_part_size=max_part_size)
end

parse_multipart(req::PicoHTTPParser.Request; kwargs...) =
    parse_multipart(Request(req); kwargs...)

parse_multipart(ctx::RequestContext; kwargs...) =
    parse_multipart(ctx.request; kwargs...)

"""
    multipart_parts(form::MultipartForm) -> Vector{MultipartPart}
    multipart_parts(form::MultipartForm, name) -> Vector{MultipartPart}
    multipart_parts(request_or_context; kwargs...) -> Vector{MultipartPart}

All parsed parts in wire order, or all parts with the given field name.
"""
multipart_parts(form::MultipartForm) = form.parts
multipart_parts(form::MultipartForm, name::AbstractString) =
    MultipartPart[p for p in form.parts if p.name == name]
multipart_parts(req::Request; kwargs...) = parse_multipart(req; kwargs...).parts
multipart_parts(req::PicoHTTPParser.Request; kwargs...) =
    multipart_parts(Request(req); kwargs...)
multipart_parts(ctx::RequestContext; kwargs...) =
    multipart_parts(ctx.request; kwargs...)

export MultipartPart, MultipartForm, parse_multipart, multipart_parts
