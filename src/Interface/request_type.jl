# Public request value owned by Ciro; views die when the handler returns — copy to retain.

using StringViews: StringView

const BufferView = StringView{SubArray{UInt8,1,Vector{UInt8},Tuple{UnitRange{Int}},true}}

"""
    Headers{H,B}

Lazy view of a parsed field section: `length`, iteration and indexing yield
`name => value` pairs of views into the connection buffer, without
materializing the list. Valid while the request is being handled (synchronous
dispatch); `collect(req.headers)` materializes owned `Pair{String,String}`
pairs.
"""
struct Headers{H,B}
    hbuf :: H
    buf  :: B
    n    :: Int
end

Base.length(h::Headers)::Int = h.n
Base.isempty(h::Headers)::Bool = h.n == 0

@inline function Base.getindex(h::Headers, i::Integer)::Pair{BufferView,BufferView}
    return PicoHTTPParser.header_name(h.hbuf, i, h.buf) =>
           PicoHTTPParser.header_value(h.hbuf, i, h.buf)
end

function Base.iterate(h::Headers, state::Int=1)
    state > h.n && return nothing
    return (h[state], state + 1)
end

function Base.collect(h::Headers)::Vector{Pair{String,String}}
    out = Vector{Pair{String,String}}(undef, h.n)
    @inbounds for i in 1:h.n
        pair = h[i]
        out[i] = String(pair.first) => String(pair.second)
    end
    return out
end

"""
    Request{M,T,P,Q,H,B}

A parsed request. Fields are abstract-string/vector-like so the same type
serves both the zero-copy path (views into the connection buffer) and the
materialized `Request(method, target; ...)` convenience constructor.
"""
struct Request{M <: AbstractString, T <: AbstractString,
               P <: AbstractString, Q <: AbstractString, H, B}
    method        :: M
    target        :: T
    path          :: P
    query         :: Q
    headers       :: H
    body          :: B
    minor_version :: UInt8
end

@inline _is_alpha_byte(b::UInt8)::Bool =
    (UInt8('a') <= b <= UInt8('z')) || (UInt8('A') <= b <= UInt8('Z'))

@inline function _is_scheme_byte(b::UInt8)::Bool
    _is_alpha_byte(b) && return true
    (UInt8('0') <= b <= UInt8('9')) && return true
    return b == UInt8('+') || b == UInt8('-') || b == UInt8('.')
end

"""Index of the path start when `target` is an absolute-form URI, else 0."""
@inline function _absolute_path_start(target::AbstractString)::Int
    n = ncodeunits(target)
    n < 4 && return 0
    @inbounds _is_alpha_byte(codeunit(target, 1)) || return 0
    i = 2
    while i <= n
        c = @inbounds codeunit(target, i)
        c == UInt8(':') && break
        _is_scheme_byte(c) || return 0
        i += 1
    end
    (i + 2 <= n) || return 0
    @inbounds (codeunit(target, i + 1) == UInt8('/') &&
               codeunit(target, i + 2) == UInt8('/')) || return 0
    j = i + 3
    while j <= n
        c = @inbounds codeunit(target, j)
        (c == UInt8('/') || c == UInt8('?')) && break
        j += 1
    end
    return j
end

"""Authority byte range of an absolute-form target (caller checked it is one)."""
@inline function _absolute_authority_range(target::AbstractString)::UnitRange{Int}
    n = ncodeunits(target)
    i = 2
    while i <= n && @inbounds(codeunit(target, i)) != UInt8(':')
        i += 1
    end
    first_idx = i + 3
    j = first_idx
    while j <= n
        c = @inbounds codeunit(target, j)
        (c == UInt8('/') || c == UInt8('?')) && break
        j += 1
    end
    return first_idx:(j - 1)
end

@inline function _split_target(target::AbstractString)
    n = lastindex(target)
    if n > 0 && @inbounds(codeunit(target, 1)) != UInt8('/')
        start = _absolute_path_start(target)
        if start != 0
            # Empty path in an absolute-form URI is equivalent to "/": reuse the
            # second slash of "scheme://" so the view keeps the same type.
            slash2 = first(_absolute_authority_range(target)) - 1
            q = findfirst('?', target)
            if q === nothing
                path = start > n ? SubString(target, slash2, slash2) :
                                   SubString(target, start, n)
                return (path, SubString(target, 1, 0))
            end
            path_end = prevind(target, q)
            path = start > path_end ? SubString(target, slash2, slash2) :
                                      SubString(target, start, path_end)
            return (path, SubString(target, nextind(target, q), n))
        end
    end
    q = findfirst('?', target)
    q === nothing && return (SubString(target, 1, n), SubString(target, 1, 0))
    return (SubString(target, 1, prevind(target, q)), SubString(target, nextind(target, q), n))
end

function Request(raw::PicoHTTPParser.Request)
    target = String(raw.target)
    path, query = _split_target(target)
    headers = Pair{String,String}[String(k) => String(v) for (k, v) in raw.headers]
    body = Vector{UInt8}(raw.body)
    return Request(String(raw.method), target, path, query, headers, body,
                   UInt8(raw.minor_version))
end

"""
    copy(request::Request) -> Request

Owned, materialized copy of a request. Use this to retain anything past the
handler's return: the request a handler receives points into the connection
buffer, which is reused for the next request.
"""
function Base.copy(req::Request)
    return Request(String(req.method), String(req.target),
                   String(req.path), String(req.query),
                   Pair{String,String}[String(k) => String(v) for (k, v) in req.headers],
                   Vector{UInt8}(req.body), req.minor_version)
end

function Request(method::AbstractString, target::AbstractString;
                 headers::AbstractVector{<:Pair}=Pair{String,String}[],
                 body::AbstractVector{UInt8}=UInt8[],
                 minor_version::Integer=1)
    target_string::String = String(target)
    isempty(method) && throw(ArgumentError("request method cannot be empty"))
    startswith(target_string, '/') || throw(ArgumentError("request target must start with '/'"))
    path, query = _split_target(target_string)
    return Request(String(method), target_string, path, query,
                   Pair{String,String}[String(k) => String(v) for (k, v) in headers],
                   Vector{UInt8}(body), UInt8(minor_version))
end
