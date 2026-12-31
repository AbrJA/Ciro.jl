# Streaming responses — chunked bodies and Server-Sent Events

"""
    Stream(body; status=200, headers=Pair{String,String}[])

A response produced incrementally. `body` is called with a
[`StreamWriter`](@ref); each write becomes a response chunk. Only
`AsyncExecutor` can serve a `Stream`: a synchronous executor would block the
event loop for the whole body. Returning a `Stream` from a sync handler is an
error (500).

Prefer [`stream`](@ref) or [`sse`](@ref) over constructing this directly.
"""
struct Stream{F}
    status  :: Int
    headers :: Vector{Pair{String,String}}
    body    :: F

    function Stream{F}(status::Int, headers::Vector{Pair{String,String}}, body) where {F}
        _validate_status(status)
        _validate_headers(headers)
        return new{F}(status, headers, body)
    end
end

Stream(status::Int, headers::Vector{Pair{String,String}}, body::F) where {F} =
    Stream{F}(status, headers, body)

function Stream(body::F; status::Int=200,
                headers::AbstractVector{<:Pair}=Pair{String,String}[]) where {F}
    return Stream{F}(status,
                     Pair{String,String}[String(k) => String(v) for (k, v) in headers],
                     body)
end

"""
    stream(body; status=200, headers=..., content_type=nothing) -> Stream

Build a chunked streaming response. `body` receives a [`StreamWriter`](@ref)
and runs on an async-executor worker:

```julia
server = Server(; router, executor=AsyncExecutor())
get!(router, "/ticks", ctx -> stream() do w
    for i in 1:10
        println(w, "tick ", i)
        sleep(0.5)
    end
end)   # the response ends when `body` returns
```

`close(w)` ends the response early; writing after the client leaves throws
[`StreamClosedError`](@ref). If `headers` include `Content-Length`, bytes are
sent raw instead of chunked (the byte count is the caller's responsibility).
"""
function stream(body::F; status::Int=200,
                headers::AbstractVector{<:Pair}=Pair{String,String}[],
                content_type::Union{Nothing,AbstractString}=nothing) where {F}
    hs = Pair{String,String}[String(k) => String(v) for (k, v) in headers]
    content_type === nothing || pushfirst!(hs, "Content-Type" => String(content_type))
    return Stream{F}(status, hs, body)
end

"""
    StreamWriter <: IO

Write-only handle passed to a [`Stream`](@ref) body. Writes block until the
chunk is flushed to the socket, which provides backpressure; `close(w)` ends
the response. `print`/`println`/`write` work as on any `IO`.

Writing after the peer disconnected (or during shutdown) throws
[`StreamClosedError`](@ref), which unwinds the body and ends the stream.
"""
mutable struct StreamWriter{S,F} <: IO
    send   :: S          # (Vector{UInt8}) -> Bool
    finish :: F          # () -> Nothing
    state  :: Symbol     # :open | :closed
end

"""Raised when writing to a [`StreamWriter`](@ref) whose peer is gone."""
struct StreamClosedError <: Exception end

Base.showerror(io::IO, ::StreamClosedError) =
    print(io, "stream closed: the client disconnected or the server is shutting down")

# The IO contract calls `unsafe_write` with both `Int` (String/Vector writes)
# and `UInt` (single-byte/Char writes through `Ref`); support both or
# `print(w, ' ')` falls back to "does not support byte I/O".
@inline function _stream_unsafe_write(w::StreamWriter, p::Ptr{UInt8}, n::Integer)::Int
    w.state === :closed && throw(StreamClosedError())
    n <= 0 && return 0
    len = Int(n)
    bytes = Vector{UInt8}(undef, len)
    GC.@preserve bytes unsafe_copyto!(pointer(bytes), p, len)
    w.send(bytes) || throw(StreamClosedError())
    return len
end

Base.unsafe_write(w::StreamWriter, p::Ptr{UInt8}, n::UInt)::Int =
    _stream_unsafe_write(w, p, n)
Base.unsafe_write(w::StreamWriter, p::Ptr{UInt8}, n::Int)::Int =
    _stream_unsafe_write(w, p, n)

# Base's generic `write(::IO, ::UInt8)` errors; concrete IOs specialize it, and
# Char writes (e.g. `print(w, ' ')`) route through it.
function Base.write(w::StreamWriter, x::UInt8)::Int
    w.state === :closed && throw(StreamClosedError())
    w.send(UInt8[x]) || throw(StreamClosedError())
    return 1
end

function Base.close(w::StreamWriter)
    w.state === :closed && return
    w.state = :closed
    w.finish()
    return
end

Base.isopen(w::StreamWriter) = w.state === :open

"""
    SSESender

Callable passed to an [`sse`](@ref) body. `send(data; event=..., id=..., retry=...)`
writes one Server-Sent Event; `data` may contain newlines, each becoming its own
`data:` line.
"""
struct SSESender{W}
    io  :: W
    buf :: Vector{UInt8}
end

SSESender(io::W) where {W} = SSESender{W}(io, Vector{UInt8}(undef, 0))

@inline function _sse_append!(buf::Vector{UInt8}, s::AbstractString)
    n = ncodeunits(s)
    n == 0 && return buf
    old = length(buf)
    resize!(buf, old + n)
    @inbounds for i in 1:n
        buf[old + i] = codeunit(s, i)
    end
    return buf
end

@inline function _sse_append_range!(buf::Vector{UInt8}, s::AbstractString,
                                    first_byte::Int, last_byte::Int)
    n = last_byte - first_byte + 1
    n <= 0 && return buf
    old = length(buf)
    resize!(buf, old + n)
    @inbounds for i in 0:(n - 1)
        buf[old + 1 + i] = codeunit(s, first_byte + i)
    end
    return buf
end

@inline function _sse_append_int!(buf::Vector{UInt8}, x::Integer)
    if x < 0
        push!(buf, UInt8('-'))
        return _sse_append_int!(buf, -x)
    end
    x == 0 && (push!(buf, UInt8('0')); return buf)
    start = length(buf) + 1
    v = x
    while v > 0
        push!(buf, UInt8('0') + UInt8(v % 10))
        v = div(v, 10)
    end
    reverse!(buf, start, length(buf))
    return buf
end

@inline function _valid_sse_field(s::AbstractString)::Bool
    for i in 1:ncodeunits(s)
        b = @inbounds codeunit(s, i)
        (b == 0x00 || b == 0x0a || b == 0x0d) && return false
    end
    return true
end

function (s::SSESender)(data::AbstractString;
                        event::Union{Nothing,AbstractString}=nothing,
                        id::Union{Nothing,AbstractString}=nothing,
                        retry::Union{Nothing,Integer}=nothing)
    id === nothing || _valid_sse_field(id) ||
        throw(ArgumentError("SSE event id must not contain CR, LF or NUL"))
    event === nothing || _valid_sse_field(event) ||
        throw(ArgumentError("SSE event name must not contain CR, LF or NUL"))
    buf = s.buf
    empty!(buf)
    id === nothing    || (_sse_append!(buf, "id: "); _sse_append!(buf, id); _sse_append!(buf, "\n"))
    event === nothing || (_sse_append!(buf, "event: "); _sse_append!(buf, event); _sse_append!(buf, "\n"))
    retry === nothing || (_sse_append!(buf, "retry: "); _sse_append_int!(buf, retry); _sse_append!(buf, "\n"))

    n = ncodeunits(data)
    if n == 0
        _sse_append!(buf, "data: \n")
    else
        i = 1
        while true
            j = i
            while j <= n && @inbounds(codeunit(data, j)) != UInt8('\n')
                j += 1
            end
            line_end = j - 1
            if line_end >= i && @inbounds(codeunit(data, line_end)) == UInt8('\r')
                line_end -= 1
            end
            _sse_append!(buf, "data: ")
            line_end >= i && _sse_append_range!(buf, data, i, line_end)
            _sse_append!(buf, "\n")
            j > n && break
            i = j + 1
        end
    end
    _sse_append!(buf, "\n")
    write(s.io, buf)
    return nothing
end

"""
    sse(body; status=200, headers=...) -> Stream

Build a Server-Sent Events response (`Content-Type: text/event-stream`).
`body` receives an [`SSESender`](@ref); **each call to the sender emits one
event** — do not include SSE framing (`event:`/`data:` lines) yourself:

```julia
get!(router, "/events", ctx -> sse() do send
    send("connected"; event="open")
    while true
        send("tick"; event="tick")
        sleep(1)
    end
end)
```

Use [`sse_comment`](@ref) for keepalive comments.
"""
function sse(body::F; status::Int=200,
             headers::AbstractVector{<:Pair}=Pair{String,String}[]) where {F}
    hs = Pair{String,String}[
        "Content-Type" => "text/event-stream",
        "Cache-Control" => "no-cache",
    ]
    for (k, v) in headers
        push!(hs, String(k) => String(v))
    end
    framed = w -> body(SSESender(w))
    return Stream(status, hs, framed)
end

"""
    sse_comment(s::SSESender, text)

Write an SSE comment line (`: text`) — useful as a keepalive so proxies and
clients see traffic while no events are flowing.
"""
function sse_comment(s::SSESender, text::AbstractString)
    _valid_sse_field(text) ||
        throw(ArgumentError("SSE comment must not contain CR, LF or NUL"))
    buf = s.buf
    empty!(buf)
    _sse_append!(buf, ": ")
    _sse_append!(buf, text)
    _sse_append!(buf, "\n\n")
    write(s.io, buf)
    return nothing
end

export Stream, StreamWriter, StreamClosedError, stream, sse, SSESender, sse_comment
