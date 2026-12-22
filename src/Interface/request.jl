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

export header, hasheader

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

"""Parse query string into key-value pairs."""
function query_params(req::Request)::Dict{String,String}
    qs = query(req)
    result = Dict{String,String}()
    isempty(qs) && return result
    for pair in split(qs, '&')
        eq = findfirst('=', pair)
        eq === nothing && (result[pair] = ""; continue)
        result[pair[1:eq-1]] = pair[eq+1:end]
    end
    return result
end

query_params(req::PicoHTTPParser.Request)::Dict{String,String} = query_params(Request(req))

@inline path(ctx::RequestContext)                             = path(ctx.request)
@inline query(ctx::RequestContext)::String                    = query(ctx.request)
query_params(ctx::RequestContext)::Dict{String,String}         = query_params(ctx.request)

export path, query, query_params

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
