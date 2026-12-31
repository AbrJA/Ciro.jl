module Router

using ..Interface
using ..Interface: Request, Response, Methods, AbstractRouter, RouteResult,
                   route!, Endpoint, matched, not_found,
                   method_not_allowed, text, fail, _body_length, _span_view,
                   hdr_key_eq_ci

export Trie, post!, patch!, head!, options!, group!, freeze!

import Base: get!, put!, delete!

# Parameter Spec — parsed at registration time, validated at match time

struct ParamSpec
    name :: Symbol
    type :: Symbol  # :String, :Int, :Float64, :UUID
end

const _PARAM_TYPES = (:String, :Int, :Float64, :UUID)

function _parse_param(seg::String)::ParamSpec
    parts = split(seg[2:end], "::", limit=2)
    name_str = parts[1]
    (isempty(name_str) || occursin(':', name_str)) &&
        throw(ArgumentError("invalid route parameter name in $(repr(seg))"))
    type = length(parts) == 2 ? Symbol(parts[2]) : :String
    type in _PARAM_TYPES ||
        throw(ArgumentError("unsupported route parameter type $(repr(type)) in " *
                            "$(repr(seg)); expected :String, :Int, :Float64 or :UUID"))
    return ParamSpec(Symbol(name_str), type)
end

@inline function _validate_param(value::AbstractString, spec::ParamSpec)::Bool
    spec.type === :String && return true
    spec.type === :Int && return _is_integer(value)
    spec.type === :Float64 && return _is_number(value)
    spec.type === :UUID && return _is_uuid(value)
    return false
end

@inline function _is_integer(s::AbstractString)::Bool
    isempty(s) && return false
    start = @inbounds(codeunit(s, 1)) == UInt8('-') ? 2 : 1
    start > ncodeunits(s) && return false
    for i in start:ncodeunits(s)
        b = @inbounds codeunit(s, i)
        (b < UInt8('0') || b > UInt8('9')) && return false
    end
    return true
end

@inline function _is_number(s::AbstractString)::Bool
    n = ncodeunits(s)
    n == 0 && return false
    i = 1
    if @inbounds(codeunit(s, i)) == UInt8('-')
        i += 1
        i > n && return false
    end
    digits = 0
    while i <= n
        b = @inbounds codeunit(s, i)
        (UInt8('0') <= b <= UInt8('9')) || break
        digits += 1
        i += 1
    end
    if i <= n && @inbounds(codeunit(s, i)) == UInt8('.')
        i += 1
        while i <= n
            b = @inbounds codeunit(s, i)
            (UInt8('0') <= b <= UInt8('9')) || break
            digits += 1
            i += 1
        end
    end
    digits > 0 || return false
    if i <= n
        b = @inbounds codeunit(s, i)
        if b == UInt8('e') || b == UInt8('E')
            i += 1
            if i <= n
                b = @inbounds codeunit(s, i)
                (b == UInt8('+') || b == UInt8('-')) && (i += 1)
            end
            expdigits = 0
            while i <= n
                b = @inbounds codeunit(s, i)
                (UInt8('0') <= b <= UInt8('9')) || break
                expdigits += 1
                i += 1
            end
            expdigits > 0 || return false
        end
    end
    return i > n
end

@inline function _is_uuid(s::AbstractString)::Bool
    ncodeunits(s) == 36 || return false
    @inbounds for i in 1:36
        b = codeunit(s, i)
        if i == 9 || i == 14 || i == 19 || i == 24
            b == UInt8('-') || return false
        elseif !((UInt8('0') <= b <= UInt8('9')) ||
                 (UInt8('a') <= b <= UInt8('f')) ||
                 (UInt8('A') <= b <= UInt8('F')))
            return false
        end
    end
    return true
end

const _NO_METHODS = (nothing, nothing, nothing, nothing, nothing, nothing, nothing)::NTuple{7, Any}

@inline _method_index(method::UInt8)::Int =
    (method == 0x00 || method > 0x07) ? 0 : Int(method)

@inline function _get_method(handlers::NTuple{7, Any}, method::UInt8)
    i = _method_index(method)
    i == 0 && return nothing
    return @inbounds handlers[i]
end

function _set_method(handlers::NTuple{7, Any}, method::UInt8, value)::NTuple{7, Any}
    i = _method_index(method)
    i == 0 && return handlers
    return ntuple(j -> j == i ? value : handlers[j], 7)
end

mutable struct TrieNode
    children    :: Dict{String, TrieNode}
    param_child :: Union{Nothing, Tuple{ParamSpec, TrieNode}}
    wildcard    :: NTuple{7, Any}
    wmask       :: UInt8
    handlers    :: NTuple{7, Any}
    hmask       :: UInt8
end

TrieNode() = TrieNode(Dict{String, TrieNode}(), nothing, _NO_METHODS, 0x00, _NO_METHODS, 0x00)

mutable struct Trie <: AbstractRouter
    root   :: TrieNode
    frozen :: Bool
    static :: NTuple{7, Dict{String, Any}}
    smask  :: UInt8
end

Trie() = Trie(TrieNode(), false, ntuple(_ -> Dict{String, Any}(), 7), 0x00)

# Route Registration

function Interface.register!(trie::Trie, method::UInt8, pattern::String, handler;
                             limits::Union{Nothing,RouteLimits}=nothing)
    _method_index(method) == 0 &&
        throw(ArgumentError("invalid HTTP method id: $(Int(method))"))
    trie.frozen && throw(ArgumentError("cannot register routes on a frozen router"))
    endpoint = handler isa Endpoint ? handler : Endpoint(handler; limits=limits)
    segments = _split_path(pattern)
    node = trie.root

    for seg in segments
        if startswith(seg, ':')
            spec = _parse_param(seg)
            if node.param_child === nothing
                node.param_child = (spec, TrieNode())
            else
                existing = node.param_child::Tuple{ParamSpec, TrieNode}
                if existing[1].name != spec.name || existing[1].type != spec.type
                    throw(ArgumentError(
                        "conflicting parameter spec at segment " *
                        "':$(existing[1].name)::$(existing[1].type)' vs " *
                        "':$(spec.name)::$(spec.type)'"))
                end
            end
            node = (node.param_child::Tuple{ParamSpec, TrieNode})[2]
        elseif seg == "*"
            node.wildcard = _set_method(node.wildcard, method, endpoint)
            node.wmask |= Methods.bitmask(method)
            if method == Methods.GET && _get_method(node.wildcard, Methods.HEAD) === nothing
                node.wildcard = _set_method(node.wildcard, Methods.HEAD, _head_endpoint(endpoint))
                node.wmask |= Methods.bitmask(Methods.HEAD)
            end
            return trie
        else
            if !haskey(node.children, seg)
                node.children[seg] = TrieNode()
            end
            node = node.children[seg]
        end
    end

    node.handlers = _set_method(node.handlers, method, endpoint)
    node.hmask |= Methods.bitmask(method)

    # Auto-generate HEAD from GET (RFC 9110 §9.3.2): the GET handler runs, but
    # the response is sent without a body and with the GET entity's
    # Content-Length, which is what HEAD must report.
    if method == Methods.GET && _get_method(node.handlers, Methods.HEAD) === nothing
        node.handlers = _set_method(node.handlers, Methods.HEAD, _head_endpoint(endpoint))
        node.hmask |= Methods.bitmask(Methods.HEAD)
    end

    return trie
end

"""Wrap a GET endpoint as its automatic HEAD endpoint (same metadata/limits)."""
function _head_endpoint(endpoint::Endpoint)
    handler = function(ctx)
        resp = endpoint(ctx)
        # A stream is passed through: the HTTP layer sends headers only for
        # HEAD and never runs the body. Non-Response returns are normalized
        # exactly like dispatch does, so auto-HEAD cannot 500 on them.
        resp isa Stream && return resp
        resp isa Response || (resp = text(string(resp)))
        headers = Pair{String,String}[k => v for (k, v) in resp.headers]
        _set_content_length!(headers, _body_length(resp.body))
        return Response(resp.status, headers, UInt8[])
    end
    return Endpoint(handler; metadata=endpoint.metadata, limits=endpoint.limits)
end

function _set_content_length!(headers::Vector{Pair{String,String}}, n::Int)
    for i in eachindex(headers)
        hdr_key_eq_ci(headers[i].first, "Content-Length") || continue
        headers[i] = "Content-Length" => string(n)
        return
    end
    push!(headers, "Content-Length" => string(n))
    return
end

function Interface.freeze!(trie::Trie)
    trie.frozen && return trie
    trie.frozen = true
    trie.smask = _collect_static!(trie.static, trie.root, String[])
    return trie
end

function _collect_static!(out::NTuple{7, Dict{String, Any}}, node::TrieNode,
                          segs::Vector{String})::UInt8
    mask = node.hmask
    if mask != 0x00
        key = isempty(segs) ? "/" : "/" * join(segs, "/")
        for i in 1:7
            handler = node.handlers[i]
            handler === nothing || (out[i][key] = handler)
        end
    end
    for (seg, child) in node.children
        push!(segs, seg)
        mask |= _collect_static!(out, child, segs)
        pop!(segs)
    end
    return mask
end

# Convenience registration

Base.get!(r::Trie, p::String, h; limits=nothing)     = (register!(r, Methods.GET, p, h; limits); r)
post!(r::Trie, p::String, h; limits=nothing)    = (register!(r, Methods.POST, p, h; limits); r)
Base.put!(r::Trie, p::String, h; limits=nothing)     = (register!(r, Methods.PUT, p, h; limits); r)
Base.delete!(r::Trie, p::String, h; limits=nothing)  = (register!(r, Methods.DELETE, p, h; limits); r)
patch!(r::Trie, p::String, h; limits=nothing)   = (register!(r, Methods.PATCH, p, h; limits); r)
head!(r::Trie, p::String, h; limits=nothing)    = (register!(r, Methods.HEAD, p, h; limits); r)
options!(r::Trie, p::String, h; limits=nothing) = (register!(r, Methods.OPTIONS, p, h; limits); r)

# Route Groups — prefix-based organization

"""
    group!(router, prefix) do r
        get!(r, "/items", handler)
        post!(r, "/items", handler)
    end

Register routes under a common prefix. The block receives a scoped
registration proxy.
"""
function group!(f::Function, trie::Trie, prefix::String)
    proxy = _GroupProxy(trie, _normalize_prefix(prefix))
    f(proxy)
    return trie
end

struct _GroupProxy
    trie   :: Trie
    prefix :: String
end

Base.get!(g::_GroupProxy, p::String, h; limits=nothing)     = (register!(g.trie, Methods.GET, g.prefix * p, h; limits); g)
post!(g::_GroupProxy, p::String, h; limits=nothing)    = (register!(g.trie, Methods.POST, g.prefix * p, h; limits); g)
Base.put!(g::_GroupProxy, p::String, h; limits=nothing)     = (register!(g.trie, Methods.PUT, g.prefix * p, h; limits); g)
Base.delete!(g::_GroupProxy, p::String, h; limits=nothing)  = (register!(g.trie, Methods.DELETE, g.prefix * p, h; limits); g)
patch!(g::_GroupProxy, p::String, h; limits=nothing)   = (register!(g.trie, Methods.PATCH, g.prefix * p, h; limits); g)
head!(g::_GroupProxy, p::String, h; limits=nothing)    = (register!(g.trie, Methods.HEAD, g.prefix * p, h; limits); g)
options!(g::_GroupProxy, p::String, h; limits=nothing) = (register!(g.trie, Methods.OPTIONS, g.prefix * p, h; limits); g)

group!(f::Function, g::_GroupProxy, prefix::String) = group!(f, g.trie, g.prefix * _normalize_prefix(prefix))

function _normalize_prefix(prefix::String)::String
    p = startswith(prefix, '/') ? prefix : "/" * prefix
    endswith(p, '/') ? p[1:end-1] : p
end

# Route Dispatch — returns RouteResult (type-stable)

function Interface.route(trie::Trie, method::UInt8, path::AbstractString)::RouteResult
    # Owned string captures: the result is self-contained and safe to keep.
    return Interface.route!(trie, method, path, Pair{Symbol,String}[])
end

function Interface.route!(trie::Trie, method::UInt8, path::AbstractString,
                          captures::C)::RouteResult where {C <: AbstractVector}
    empty!(captures)

    if trie.frozen
        i = _method_index(method)
        if i != 0 && (trie.smask & Methods.bitmask(method)) != 0x00
            handler = get(@inbounds(trie.static[i]), path, nothing)
            handler !== nothing && return RouteResult(handler, ())
        end
    end

    len = ncodeunits(path)
    handler = _match_path(trie.root, path, 1, len, method, captures)

    if handler !== nothing
        # No captures: shared empty params, never the scratch (a later request
        # would overwrite it). A range scratch resolves against `ctx.request.path`;
        # a string scratch is already self-contained.
        return isempty(captures) ? RouteResult(handler, ()) :
                                   RouteResult(handler, captures)
    end

    allowed_mask = _find_allowed_path(trie.root, path, 1, len)
    if allowed_mask != 0x00
        return RouteResult(allowed_mask)
    end

    return RouteResult()
end

# Internal: Zero-alloc Trie Matching (inline segment iteration)

# Captured values: ranges (zero-alloc scratch) or owned strings (public route).
@inline _capture_value(::AbstractVector{Pair{Symbol,UnitRange{Int}}}, path, span) = span
@inline _capture_value(::AbstractVector{Pair{Symbol,String}}, path, span) =
    String(_span_view(path, span))

function _match_path(node::TrieNode, path::AbstractString, pos::Int, len::Int,
                     method::UInt8, captured::C) where {C <: AbstractVector}
    while pos <= len && @inbounds(codeunit(path, pos)) == UInt8('/')
        pos += 1
    end

    if pos > len
        return _get_method(node.handlers, method)
    end

    seg_start = pos
    while pos <= len && @inbounds(codeunit(path, pos)) != UInt8('/')
        pos += 1
    end
    seg = SubString(path, seg_start, prevind(path, pos))

    # Priority 1: exact static match (Dict lookup with SubString works via hash/isequal)
    child = get(node.children, seg, nothing)
    if child !== nothing
        result = _match_path(child, path, pos, len, method, captured)
        result !== nothing && return result
    end

    # Priority 2: typed parameter
    if node.param_child !== nothing
        (spec, pchild) = node.param_child
        if _validate_param(seg, spec)
            span = seg_start:(pos - 1)
            push!(captured, spec.name => _capture_value(captured, path, span))
            result = _match_path(pchild, path, pos, len, method, captured)
            result !== nothing && return result
            pop!(captured)
        end
    end

    # Priority 3: wildcard
    wildcard_handler = _get_method(node.wildcard, method)
    if wildcard_handler !== nothing
        return wildcard_handler
    end

    return nothing
end

"""Build a bitmask of all methods registered for a path (for 405 Allow header)."""
function _find_allowed_path(node::TrieNode, path::AbstractString, pos::Int, len::Int)::UInt8
    while pos <= len && @inbounds(codeunit(path, pos)) == UInt8('/')
        pos += 1
    end

    pos > len && return node.hmask

    seg_start = pos
    while pos <= len && @inbounds(codeunit(path, pos)) != UInt8('/')
        pos += 1
    end
    seg = SubString(path, seg_start, prevind(path, pos))

    child = get(node.children, seg, nothing)
    if child !== nothing
        result = _find_allowed_path(child, path, pos, len)
        result != 0x00 && return result
    end

    if node.param_child !== nothing
        (spec, pchild) = node.param_child
        if _validate_param(seg, spec)
            result = _find_allowed_path(pchild, path, pos, len)
            result != 0x00 && return result
        end
    end

    return node.wmask
end

# Path Splitting (used only at registration time, not in hot path)

function _split_path(path::String)::Vector{String}
    segments = String[]
    n = sizeof(path)
    i = 1
    while i <= n
        while i <= n && @inbounds(codeunit(path, i)) == UInt8('/')
            i += 1
        end
        i > n && break
        j = i
        while j <= n && @inbounds(codeunit(path, j)) != UInt8('/')
            j += 1
        end
        push!(segments, String(SubString(path, i, prevind(path, j))))
        i = j
    end
    return segments
end

end # module Router
