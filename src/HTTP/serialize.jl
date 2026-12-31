# Zero-copy response serialization

# Cached Date Header (refreshed every second, RFC 5322 format)
# Thread-safety: both fields are atomic (acquire/release), so readers never
# race with the string publication. `_DATE_LOCK` only serialises refreshes so
# concurrent requests in the same second format the date once.

const _HTTP_DATE_FMT = DateFormat("e, dd u yyyy HH:MM:SS")  # stdlib Dates
const _DATE_LOCK     = ReentrantLock()

mutable struct _DateCache
    @atomic sec::Int
    @atomic str::String
end

const _DATE_CACHE = _DateCache(0, "")

"""Get the current HTTP Date header value (cached per-second, thread-safe)."""
@inline function _http_date()::String
    sec = round(Int, time())
    published = (@atomic :acquire _DATE_CACHE.sec)
    if published == sec
        return (@atomic :acquire _DATE_CACHE.str)
    end
    lock(_DATE_LOCK) do
        if (@atomic :acquire _DATE_CACHE.sec) != sec
            value = format(unix2datetime(sec), _HTTP_DATE_FMT) * " GMT"
            @atomic :release _DATE_CACHE.str = value
            @atomic :release _DATE_CACHE.sec = sec   # publish string first
        end
    end
    return (@atomic :acquire _DATE_CACHE.str)
end

"1xx, 204, 304 and 205 responses have no content (RFC 9110 §6.4.1, §15.3.6)."
@inline _status_has_no_content(code::Int)::Bool =
    (100 <= code < 200) || code == 204 || code == 304 || code == 205

"A server MUST NOT send Content-Length in 1xx or 204 responses (RFC 9110 §8.6)."
@inline _status_forbids_content_length(code::Int)::Bool =
    (100 <= code < 200) || code == 204

"Whether a Content-Length header may be generated automatically (not 1xx/204/304)."
@inline _status_auto_content_length(code::Int)::Bool =
    !((100 <= code < 200) || code == 204 || code == 304)

"""
    serialize_response!(buf::Vector{UInt8}, response::Response;
                        close::Bool=false, head::Bool=false) -> Int

Serialize HTTP response into pre-allocated buffer. Returns bytes written.
The body may be an `AbstractString` or an `AbstractVector{UInt8}`; bytes are
copied straight into `buf`. With `close=true` any user `Connection` header is
replaced by `Connection: close`. With `head=true` the body is suppressed while
its length still frames the headers, as required for HEAD.
"""
function serialize_response!(buf::Vector{UInt8}, response::Response;
                             close::Bool=false, head::Bool=false,
                             keepalive::Bool=false)::Int
    _validate_headers(response.headers)
    code = response.status
    sl = status(code)
    sl_len = sizeof(sl)

    body_data = response.body
    no_content = _status_has_no_content(code)
    forbid_cl = _status_forbids_content_length(code)
    body_len = no_content ? 0 : _body_length(body_data)
    has_cl = hasheader(response, "Content-Length")
    if has_cl && !head && !no_content
        cl_len = _parse_content_length_value(header(response, "Content-Length"))
        cl_len == body_len ||
            throw(ArgumentError(
                "Content-Length header ($cl_len) does not match body length ($body_len)"))
    elseif has_cl && code == 205
        _parse_content_length_value(header(response, "Content-Length")) == 0 ||
            throw(ArgumentError("205 responses cannot carry a non-zero Content-Length"))
    end

    headers_len = 0
    has_connection = false
    for (k, v) in response.headers
        if hdr_key_eq_ci(k, "connection")
            has_connection = true
            close && continue
        end
        forbid_cl && hdr_key_eq_ci(k, "content-length") && continue
        headers_len += sizeof(k) + 2 + sizeof(v) + 2  # "key: value\r\n"
    end
    if close
        headers_len += sizeof("Connection: close\r\n")
    elseif keepalive && !has_connection
        headers_len += sizeof("Connection: keep-alive\r\n")
    end

    has_cl = hasheader(response, "Content-Length")
    has_date = hasheader(response, "Date")
    date_str = has_date ? "" : _http_date()

    if !has_cl && _status_auto_content_length(code)
        headers_len += 16 + _ndigits(body_len) + 2  # "Content-Length: N\r\n"
    end
    if !has_date
        headers_len += 6 + sizeof(date_str) + 2  # "Date: ...\r\n"
    end
    headers_len += 2  # final "\r\n"

    total = sl_len + headers_len + body_len

    length(buf) < total && resize!(buf, total)

    cursor = 1

    cursor = _write_str!(buf, cursor, sl)

    for (k, v) in response.headers
        close && hdr_key_eq_ci(k, "connection") && continue
        forbid_cl && hdr_key_eq_ci(k, "content-length") && continue
        cursor = _write_str!(buf, cursor, k)
        cursor = _write_lit!(buf, cursor, ": ")
        cursor = _write_str!(buf, cursor, v)
        cursor = _write_lit!(buf, cursor, "\r\n")
    end

    if close
        cursor = _write_lit!(buf, cursor, "Connection: close\r\n")
    elseif keepalive && !has_connection
        cursor = _write_lit!(buf, cursor, "Connection: keep-alive\r\n")
    end

    if !has_cl && _status_auto_content_length(code)
        cursor = _write_lit!(buf, cursor, "Content-Length: ")
        cursor = _write_int!(buf, cursor, body_len)
        cursor = _write_lit!(buf, cursor, "\r\n")
    end

    if !has_date
        cursor = _write_lit!(buf, cursor, "Date: ")
        cursor = _write_str!(buf, cursor, date_str)
        cursor = _write_lit!(buf, cursor, "\r\n")
    end

    cursor = _write_lit!(buf, cursor, "\r\n")

    if !no_content && !head && body_len > 0
        cursor = _write_body!(buf, cursor, body_data)
    end

    return cursor - 1  # bytes written
end

# Streaming serialization

"""
    serialize_head!(buf, code, headers, chunked, close) -> Int

Serialize a status line and header section only (no body, no Content-Length),
adding `Transfer-Encoding: chunked` when `chunked`. With `close=true` any user
`Connection` header is replaced by `Connection: close`, matching
`serialize_response!`. Used to open a streaming response.
"""
function serialize_head!(buf::Vector{UInt8}, code::Int,
                         headers::Vector{Pair{String,String}},
                         chunked::Bool, close::Bool)::Int
    _validate_headers(headers)
    sl = status(code)
    sl_len = sizeof(sl)
    chunked = chunked && !_status_has_no_content(code)
    forbid_cl = _status_forbids_content_length(code)

    headers_len = 0
    has_cl = false
    for (k, v) in headers
        if hdr_key_eq_ci(k, "content-length")
            has_cl = true
            if code == 205
                _parse_content_length_value(v) == 0 ||
                    throw(ArgumentError("205 responses cannot carry a non-zero Content-Length"))
            end
        end
        close && hdr_key_eq_ci(k, "connection") && continue
        forbid_cl && hdr_key_eq_ci(k, "content-length") && continue
        headers_len += sizeof(k) + 2 + sizeof(v) + 2
    end
    add_zero_cl = code == 205 && !has_cl
    add_zero_cl && (headers_len += sizeof("Content-Length: 0\r\n"))

    has_date = false
    for (k, _) in headers
        hdr_key_eq_ci(k, "date") && (has_date = true)
    end
    date_str = has_date ? "" : _http_date()

    if chunked
        headers_len += sizeof("Transfer-Encoding: chunked\r\n")
    end
    if close
        headers_len += sizeof("Connection: close\r\n")
    end
    if !has_date
        headers_len += 6 + sizeof(date_str) + 2
    end
    headers_len += 2

    total = sl_len + headers_len
    length(buf) < total && resize!(buf, total)

    cursor = 1
    cursor = _write_str!(buf, cursor, sl)

    for (k, v) in headers
        close && hdr_key_eq_ci(k, "connection") && continue
        forbid_cl && hdr_key_eq_ci(k, "content-length") && continue
        cursor = _write_str!(buf, cursor, k)
        cursor = _write_lit!(buf, cursor, ": ")
        cursor = _write_str!(buf, cursor, v)
        cursor = _write_lit!(buf, cursor, "\r\n")
    end

    if add_zero_cl
        cursor = _write_lit!(buf, cursor, "Content-Length: 0\r\n")
    end
    if chunked
        cursor = _write_lit!(buf, cursor, "Transfer-Encoding: chunked\r\n")
    end
    if close
        cursor = _write_lit!(buf, cursor, "Connection: close\r\n")
    end
    if !has_date
        cursor = _write_lit!(buf, cursor, "Date: ")
        cursor = _write_str!(buf, cursor, date_str)
        cursor = _write_lit!(buf, cursor, "\r\n")
    end
    cursor = _write_lit!(buf, cursor, "\r\n")

    return cursor - 1
end

"""
    serialize_chunk!(buf, data) -> Int

Frame `data` as one HTTP/1.1 chunk: `<hex-size>\\r\\n<data>\\r\\n`.
"""
function serialize_chunk!(buf::Vector{UInt8}, data::Vector{UInt8})::Int
    n = length(data)
    total = _hexdigits(n) + 2 + n + 2
    length(buf) < total && resize!(buf, total)
    cursor = _write_hex!(buf, 1, n)
    cursor = _write_lit!(buf, cursor, "\r\n")
    if n > 0
        GC.@preserve data unsafe_copyto!(pointer(buf, cursor), pointer(data), n)
        cursor += n
    end
    cursor = _write_lit!(buf, cursor, "\r\n")
    return cursor - 1
end

"""Write the terminating zero-length chunk (`0\\r\\n\\r\\n`)."""
function serialize_last_chunk!(buf::Vector{UInt8})::Int
    length(buf) < 5 && resize!(buf, 5)
    @inbounds begin
        buf[1] = UInt8('0')
        buf[2] = UInt8('\r')
        buf[3] = UInt8('\n')
        buf[4] = UInt8('\r')
        buf[5] = UInt8('\n')
    end
    return 5
end

"""Copy `data` for a raw streaming write (user supplied `Content-Length`)."""
function serialize_raw!(buf::Vector{UInt8}, data::Vector{UInt8})::Int
    n = length(data)
    length(buf) < n && resize!(buf, n)
    GC.@preserve data unsafe_copyto!(pointer(buf), pointer(data), n)
    return n
end

# Zero-copy write helpers

@inline function _write_str!(buf::Vector{UInt8}, cursor::Int,
                             s::Union{String,SubString{String}})::Int
    n = ncodeunits(s)
    n == 0 && return cursor
    GC.@preserve s unsafe_copyto!(pointer(buf, cursor), pointer(s), n)
    return cursor + n
end

@inline function _write_str!(buf::Vector{UInt8}, cursor::Int, s::AbstractString)::Int
    n = ncodeunits(s)
    n == 0 && return cursor
    @inbounds for i in 1:n
        buf[cursor + i - 1] = codeunit(s, i)
    end
    return cursor + n
end

@inline _write_body!(buf::Vector{UInt8}, cursor::Int, body::AbstractString)::Int =
    _write_str!(buf, cursor, body)

@inline function _write_body!(buf::Vector{UInt8}, cursor::Int, body::Vector{UInt8})::Int
    n = length(body)
    n == 0 && return cursor
    GC.@preserve body unsafe_copyto!(pointer(buf, cursor), pointer(body), n)
    return cursor + n
end

@inline function _write_body!(buf::Vector{UInt8}, cursor::Int,
                              body::AbstractVector{UInt8})::Int
    n = length(body)
    n == 0 && return cursor
    pos = cursor
    @inbounds for b in body
        buf[pos] = b
        pos += 1
    end
    return cursor + n
end

@inline _write_lit!(buf::Vector{UInt8}, cursor::Int, s::String) = _write_str!(buf, cursor, s)

@inline function _write_int!(buf::Vector{UInt8}, cursor::Int, val::Int)::Int
    val == 0 && (@inbounds buf[cursor] = UInt8('0'); return cursor + 1)
    n = _ndigits(val)
    pos = cursor + n - 1
    v = val
    while v > 0
        @inbounds buf[pos] = UInt8('0') + UInt8(v % 10)
        v = div(v, 10)
        pos -= 1
    end
    return cursor + n
end

@inline function _ndigits(n::Int)::Int
    n <= 0 && return 1
    d = 0
    v = n
    while v > 0
        v = div(v, 10)
        d += 1
    end
    return d
end

@inline function _hexdigits(n::Int)::Int
    d = 1
    v = n
    while v >= 16
        v >>= 4
        d += 1
    end
    return d
end

"""Write `n` as lowercase hex digits (chunk-size encoding)."""
@inline function _write_hex!(buf::Vector{UInt8}, cursor::Int, n::Int)::Int
    d = _hexdigits(n)
    pos = cursor + d - 1
    v = n
    @inbounds for _ in 1:d
        digit = v & 0xf
        buf[pos] = digit < 10 ? (UInt8('0') + digit) : (UInt8('a') + digit - 10)
        v >>= 4
        pos -= 1
    end
    return cursor + d
end
