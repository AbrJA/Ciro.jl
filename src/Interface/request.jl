# Request Utilities — headers, cookies, body, path, query, params

# Header Utilities

"""Zero-allocation case-insensitive ASCII header key comparison."""
@inline function hdr_key_eq_ci(a, b::String)::Bool
    ncodeunits(a) != ncodeunits(b) && return false
    for i in 1:ncodeunits(b)
        ca = @inbounds codeunit(a, i)
        cb = @inbounds codeunit(b, i)
        # ASCII lowercase: set bit 5 for alpha chars
        ca_lower = (UInt8('A') <= ca <= UInt8('Z')) ? (ca | 0x20) : ca
        cb_lower = (UInt8('A') <= cb <= UInt8('Z')) ? (cb | 0x20) : cb
        ca_lower != cb_lower && return false
    end
    return true
end

const _hdr_key_eq = hdr_key_eq_ci

@inline function header(resp::Response, key::String, default::String="")::String
    for (k, v) in resp.headers
        _hdr_key_eq(k, key) && return v
    end
    return default
end

@inline function header(req::Request, key::String, default::String="")::String
    for (k, v) in req.headers
        _hdr_key_eq(k, key) && return String(v)
    end
    return default
end

@inline header(req::PicoHTTPParser.Request, key::String, default::String="")::String =
    header(Request(req), key, default)

@inline function hasheader(resp::Response, key::String)::Bool
    for (k, _) in resp.headers
        _hdr_key_eq(k, key) && return true
    end
    return false
end

@inline function hasheader(req::Request, key::String)::Bool
    for (k, _) in req.headers
        _hdr_key_eq(k, key) && return true
    end
    return false
end

@inline hasheader(req::PicoHTTPParser.Request, key::String)::Bool =
    hasheader(Request(req), key)

header(ctx::RequestContext, key::String, default::String="")::String  = header(ctx.request, key, default)
hasheader(ctx::RequestContext, key::String)::Bool                       = hasheader(ctx.request, key)

"""Owned `name => value` pairs of the request headers (safe to retain)."""
function headers(req::Request)::Vector{Pair{String,String}}
    return collect(req.headers)
end

headers(req::PicoHTTPParser.Request)::Vector{Pair{String,String}} = headers(Request(req))
headers(ctx::RequestContext)::Vector{Pair{String,String}} = headers(ctx.request)

"""Owned `name => value` pairs of the response headers."""
function headers(resp::Response)::Vector{Pair{String,String}}
    out = Vector{Pair{String,String}}()
    for (k, v) in resp.headers
        push!(out, String(k) => String(v))
    end
    return out
end

export header, hasheader, headers

# Body Utilities

"""Get request body as String (one owned copy, safe to retain)."""
function body(req::Request)::String
    String(Vector{UInt8}(req.body))
end

body(req::PicoHTTPParser.Request)::String = body(Request(req))

"""Get raw request body bytes (one owned copy, safe to retain)."""
function raw_body(req::Request)::Vector{UInt8}
    Vector{UInt8}(req.body)
end

raw_body(req::PicoHTTPParser.Request)::Vector{UInt8} = raw_body(Request(req))

"""Get Content-Type of request."""
function content_type(req::Request)::String
    header(req, "Content-Type")
end

content_type(req::PicoHTTPParser.Request)::String = content_type(Request(req))

body(ctx::RequestContext)::String         = body(ctx.request)
raw_body(ctx::RequestContext)::Vector{UInt8} = raw_body(ctx.request)
content_type(ctx::RequestContext)::String  = content_type(ctx.request)

"""
    json_body(ctx::RequestContext)
    json_body(ctx::RequestContext, ::Type{T})

Parse the request body as JSON. Requires loading JSON.jl (`using JSON`), which
activates the `CiroJSONExt` extension.
"""
function json_body(args...; kwargs...)
    error("JSON support requires loading JSON.jl: add JSON to your project and run `using JSON`")
end

export body, raw_body, content_type, json_body

# Path & Query

"""Get the path portion (before `?`) from a request."""
@inline path(req::Request) = req.path

@inline path(req::PicoHTTPParser.Request) = path(Request(req))

"""Get the query string (after `?`) from a request."""
@inline query(req::Request) = req.query

@inline query(req::PicoHTTPParser.Request)::String = query(Request(req))

"""Parse query string into key-value pairs (decoded, duplicates preserved)."""
function query_pairs(qs::AbstractString)::Vector{Pair{String,String}}
    out = Pair{String,String}[]
    isempty(qs) && return out
    for part in split(qs, '&')
        isempty(part) && continue
        pieces = split(part, '='; limit=2)
        key = percent_decode(pieces[1]; plus=true)
        value = length(pieces) == 2 ? percent_decode(pieces[2]; plus=true) : ""
        push!(out, key => value)
    end
    return out
end

@inline query_pairs(req::Request) = query_pairs(query(req))
@inline query_pairs(req::PicoHTTPParser.Request) = query_pairs(query(Request(req)))
@inline query_pairs(ctx::RequestContext) = query_pairs(query(ctx))

"""Parse query string into a `Dict` (decoded; the last duplicate wins)."""
function query_params(req::Request)::Dict{String,String}
    result = Dict{String,String}()
    for (k, v) in query_pairs(req)
        result[k] = v
    end
    return result
end

query_params(req::PicoHTTPParser.Request)::Dict{String,String} = query_params(Request(req))

@inline path(ctx::RequestContext)                             = path(ctx.request)
@inline query(ctx::RequestContext)::String                    = query(ctx.request)
query_params(ctx::RequestContext)::Dict{String,String}         = query_params(ctx.request)

@inline function _hex_value(b::UInt8)::Int
    (UInt8('0') <= b <= UInt8('9')) && return Int(b - UInt8('0'))
    (UInt8('a') <= b <= UInt8('f')) && return Int(b - UInt8('a')) + 10
    (UInt8('A') <= b <= UInt8('F')) && return Int(b - UInt8('A')) + 10
    return -1
end

"""
    percent_decode(s; plus=false) -> String

Decode `%HH` escapes in `s`. With `plus=true`, `+` is decoded as a space
(application/x-www-form-urlencoded). Malformed escapes throw `ArgumentError`.
"""
function percent_decode(s::AbstractString; plus::Bool=false)::String
    io = IOBuffer()
    n = ncodeunits(s)
    i = 1
    while i <= n
        b = @inbounds codeunit(s, i)
        if b == UInt8('%')
            i + 2 <= n ||
                throw(ArgumentError("invalid percent-encoding in $(repr(s))"))
            hi = _hex_value(@inbounds codeunit(s, i + 1))
            lo = _hex_value(@inbounds codeunit(s, i + 2))
            (hi < 0 || lo < 0) &&
                throw(ArgumentError("invalid percent-encoding in $(repr(s))"))
            write(io, UInt8((hi << 4) | lo))
            i += 3
        elseif plus && b == UInt8('+')
            write(io, UInt8(' '))
            i += 1
        else
            write(io, b)
            i += 1
        end
    end
    return String(take!(io))
end

"""
    parse_content_type(value) -> (media_type::String, params::Vector{Pair{String,String}})

Parse a `Content-Type` header into its lower-cased media type and parameters.
Quoted parameter values are unquoted.
"""
function parse_content_type(value::AbstractString)
    parts = split(String(value), ';')
    media = lowercase(strip(parts[1]))
    params = Pair{String,String}[]
    for i in 2:length(parts)
        token = strip(parts[i])
        isempty(token) && continue
        kv = split(token, '='; limit=2)
        key = lowercase(strip(kv[1]))
        val = length(kv) == 2 ? String(strip(kv[2])) : ""
        if length(val) >= 2 && first(val) == '"' && last(val) == '"'
            val = val[2:end-1]
        end
        push!(params, String(key) => val)
    end
    return (String(media), params)
end

"""Parse an `application/x-www-form-urlencoded` body into decoded pairs."""
@inline parse_urlencoded(body::AbstractString) = query_pairs(body)
@inline parse_urlencoded(body::AbstractVector{UInt8}) = query_pairs(String(copy(body)))
@inline parse_urlencoded(ctx::RequestContext) = parse_urlencoded(raw_body(ctx))

"""Parse all `Cookie` request headers into `name => value` pairs."""
function cookies(req::Request)::Vector{Pair{String,String}}
    out = Pair{String,String}[]
    for (k, v) in req.headers
        hdr_key_eq_ci(k, "cookie") || continue
        for part in split(v, ';')
            token = strip(part)
            isempty(token) && continue
            kv = split(token, '='; limit=2)
            name = strip(kv[1])
            isempty(name) && continue
            value = length(kv) == 2 ? strip(kv[2]) : ""
            push!(out, String(name) => String(value))
        end
    end
    return out
end

cookies(req::PicoHTTPParser.Request) = cookies(Request(req))
cookies(ctx::RequestContext) = cookies(ctx.request)

"""Return the value of cookie `name`, or `default` when absent."""
function cookie(req::Request, name::AbstractString, default::String="")::String
    for (k, v) in cookies(req)
        k == name && return v
    end
    return default
end

cookie(req::PicoHTTPParser.Request, name::AbstractString, default::String="") =
    cookie(Request(req), name, default)
cookie(ctx::RequestContext, name::AbstractString, default::String="") =
    cookie(ctx.request, name, default)

"""
    with_cookie(response, name, value; path="/", domain=nothing, max_age=nothing,
                secure=false, http_only=false, same_site=nothing)

Return a new `Response` with a `Set-Cookie` header appended.
"""
function with_cookie(response::Response, name::AbstractString, value::AbstractString;
                     path::Union{Nothing,AbstractString}="/",
                     domain::Union{Nothing,AbstractString}=nothing,
                     max_age::Union{Nothing,Integer}=nothing,
                     secure::Bool=false,
                     http_only::Bool=false,
                     same_site::Union{Nothing,AbstractString}=nothing)
    buf = IOBuffer()
    print(buf, name, "=", value)
    path === nothing || print(buf, "; Path=", path)
    domain === nothing || print(buf, "; Domain=", domain)
    max_age === nothing || print(buf, "; Max-Age=", max_age)
    secure && print(buf, "; Secure")
    http_only && print(buf, "; HttpOnly")
    same_site === nothing || print(buf, "; SameSite=", same_site)
    return with_header(response, "Set-Cookie" => String(take!(buf)))
end

export path, query, query_params, query_pairs, percent_decode, parse_content_type,
       parse_urlencoded, cookies, cookie, with_cookie

# Route Parameter Access

# Trie captures are byte ranges into `ctx.request.path`; custom routers and
# manual contexts may supply strings or views directly.
@inline function _span_view(s::AbstractString, range::UnitRange{Int})
    return SubString(s, first(range), prevind(s, last(range) + 1))
end

@inline _capture(::RequestContext, value) = value
@inline _capture(ctx::RequestContext, range::UnitRange{Int}) =
    _span_view(path(ctx.request), range)

"""Get a route parameter by name as `String`. Returns `default` if not present."""
@inline function param(ctx::RequestContext, name::Symbol, default::String="")::String
    for (k, v) in ctx.params
        k === name && return String(_capture(ctx, v))
    end
    return default
end

"""Get a route parameter parsed to `T`. Returns `nothing` if missing or unparseable."""
@inline function param(ctx::RequestContext, ::Type{T}, name::Symbol)::Union{T,Nothing} where T
    for (k, v) in ctx.params
        k === name || continue
        return tryparse(T, _capture(ctx, v))
    end
    return nothing
end

"""Owned `name => value` pairs, used by `copy(ctx)` to retain values.
Keys stay as supplied (Symbols for Trie matches), so `param` still finds them."""
function _materialize_params(ctx::RequestContext)
    isempty(ctx.params) && return ()
    return [k => String(_capture(ctx, v)) for (k, v) in ctx.params]
end

export param
