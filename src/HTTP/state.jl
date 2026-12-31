# HTTP connection state machine

# Entry points

"""Bytes `n`..end of a completed read are at `src` (adapter-owned memory)."""
function http_on_read(io::AbstractIO, st::HTTPConn, src::Ptr{UInt8}, n::Int)
    if n <= 0
        http_retire(io, st)
        return
    end
    if st.phase === :draining
        t = io_telemetry(io)
        telemetry_active(t) && telemetry_read!(t, n)
        if st.drain_chunked
            _drain_chunked!(io, st, src, n)
            return
        end
        if n >= st.drain_bytes
            st.drain_bytes = 0
            http_finalize(io, st)
            return
        end
        st.drain_bytes -= n
        st.deadline = time() + _effective_body_timeout(io, st) / 1000
        io_read(io, st) != 0 && http_finalize(io, st)
        return
    end
    t = io_telemetry(io)
    if telemetry_active(t)
        telemetry_read!(t, n)
        st.rlen == 0 && (st.t_start = time())
    end
    _append_read!(st, src, n)
    _set_deadline!(io, st)
    _pump(io, st)
    return
end

"""Append `n` bytes. `rbuf` length always equals `rlen` (capacity reserved with
`sizehint!`), so the parser and stored header offsets never move under them."""
function _append_read!(st::HTTPConn, src::Ptr{UInt8}, n::Int)
    need = st.rlen + n
    if need > length(st.rbuf)
        sizehint!(st.rbuf, max(need, 2 * st.rlen, _INITIAL_RBUF))
    end
    resize!(st.rbuf, need)
    GC.@preserve st unsafe_copyto!(pointer(st.rbuf, st.rlen + 1), src, n)
    st.rlen = need
    return
end

"""Queue another read while the request is incomplete; retire on failure."""
function _pump(io::AbstractIO, st::HTTPConn)
    result = _process(io, st)
    if result === :need_more && !st.retired && st.inflight == :none
        _set_deadline!(io, st)
        io_read(io, st) != 0 && http_retire(io, st)
    end
    return
end

@inline function _write_deadline(io::AbstractIO)::Float64
    t = io_config(io).write_timeout_ms
    return t > 0 ? time() + t / 1000 : 0.0
end

function _set_deadline!(io::AbstractIO, st::HTTPConn)
    cfg = io_config(io)
    if st.phase == :writing
        st.deadline = _write_deadline(io)
    elseif st.phase == :body
        st.deadline = time() + _effective_body_timeout(io, st) / 1000
    elseif st.rlen == 0
        st.deadline = time() + cfg.idle_timeout_ms / 1000
    else
        st.deadline = time() + cfg.header_timeout_ms / 1000
    end
    return
end

# Per-route limits (early routing)

"""Route the request as soon as its head is parsed, so per-route limits apply
before the body is read. The result is reused by dispatch (routing once)."""
@inline function _early_route(io::AbstractIO, st::HTTPConn)
    method = Methods.from_string(request_method(st.hbuf, st.rbuf))
    target = request_target(st.hbuf, st.rbuf)
    path, _ = Interface._split_target(target)
    return io_route(io, method, path, st.captures)
end

@inline function _route_limits(io::AbstractIO, st::HTTPConn)::Union{Nothing,RouteLimits}
    result = st.route
    result === nothing && return nothing
    return route_limits(result.handler)
end

@inline function _effective_max_body(io::AbstractIO, st::HTTPConn)::Int
    limits = _route_limits(io, st)
    cfg = io_config(io)
    return (limits === nothing || limits.max_body_size < 0) ?
           cfg.max_body_size : limits.max_body_size
end

@inline function _effective_body_timeout(io::AbstractIO, st::HTTPConn)::Int
    limits = _route_limits(io, st)
    cfg = io_config(io)
    return (limits === nothing || limits.body_timeout_ms < 0) ?
           cfg.body_timeout_ms : limits.body_timeout_ms
end

"""Whether the connection is past its phase deadline and must be retired."""
@inline http_expired(st::HTTPConn, now::Float64)::Bool =
    !st.retired && st.deadline != 0.0 && now > st.deadline

# Telemetry

"""Start observing the request whose head was just parsed."""
@inline function _telemetry_begin(io::AbstractIO, st::HTTPConn)
    t = io_telemetry(io)
    telemetry_active(t) || return
    st.t_method = Methods.from_string(request_method(st.hbuf, st.rbuf))
    st.t_start == 0.0 && (st.t_start = time())
    st.t_bytes = 0
    st.t_reported = false
    st.t_streaming = false
    target = request_target(st.hbuf, st.rbuf)
    telemetry_capture_path(t) && (st.t_path = String(target))
    telemetry_request!(t, st.t_method, target, UInt8(minor_version(st.hbuf)))
    return
end

"""Report the completed response once, with total bytes and elapsed time."""
@inline function _telemetry_report(io::AbstractIO, st::HTTPConn, status::Int, bytes::Int)
    t = io_telemetry(io)
    telemetry_active(t) || return
    st.t_reported && return
    st.t_reported = true
    elapsed = st.t_start == 0.0 ? 0.0 : time() - st.t_start
    telemetry_response!(t, st.t_method, st.t_path, status, bytes, elapsed)
    return
end

"""A completed write. Returns nothing; may retire or finalize the connection."""
function http_on_write(io::AbstractIO, st::HTTPConn, n::Int)
    result = io_on_write(io, st, n)

    if result === :error
        http_retire(io, st)
        return
    elseif result === :partial
        return
    end

    if st.phase == :streaming
        # Release the worker waiting on this chunk; a terminal chunk ends the
        # response and returns the connection to request handling.
        _put_ack!(st.stream_ack, true)
        st.stream_ack = nothing
        st.stream_final && _resume_connection(io, st)
        return
    elseif st.phase == :body
        # Interim 100-continue flushed: continue reading the body.
        _pump(io, st)
        return
    end

    _resume_connection(io, st)
    return
end

"""Discard an unread request body before closing, so an early rejection
(413) does not reset a client that is still uploading. `Content-Length`
bodies are counted; chunked bodies are fed through the decoder until the
terminal chunk (or `body_timeout_ms`)."""
function _start_drain!(io::AbstractIO, st::HTTPConn)
    if st.drain_chunked
        # Early validation rejections may already have part of the chunked
        # body buffered right after the head; feed it to the decoder first.
        if st.rlen > st.header_len
            n = st.rlen - st.header_len
            resize!(st.chunkbuf, n)
            copyto!(st.chunkbuf, 1, st.rbuf, st.header_len + 1, n)
            result = decode_chunked!(st.decoder, st.chunkbuf)
            if result.status !== :partial
                resize!(st.chunkbuf, 0)
                resize!(st.rbuf, 0)
                st.rlen = 0
                http_finalize(io, st)
                return
            end
        end
        st.phase = :draining
        st.deadline = time() + _effective_body_timeout(io, st) / 1000
        st.chunklen = 0
        resize!(st.chunkbuf, 0)
        resize!(st.rbuf, 0)
        st.rlen = 0
        st.hdr_scanned = 0
        io_read(io, st) != 0 && http_finalize(io, st)
        return
    end
    buffered = max(st.rlen - st.header_len, 0)
    remaining = st.drain_bytes - buffered
    if remaining <= 0
        st.drain_bytes = 0
        http_finalize(io, st)
        return
    end
    st.drain_bytes = remaining
    resize!(st.rbuf, 0)
    st.rlen = 0
    st.hdr_scanned = 0
    st.phase = :draining
    st.deadline = time() + _effective_body_timeout(io, st) / 1000
    io_read(io, st) != 0 && http_finalize(io, st)
    return
end

"""Decode and discard the remaining chunked framing after an early rejection."""
function _drain_chunked!(io::AbstractIO, st::HTTPConn, src::Ptr{UInt8}, n::Int)
    old = length(st.chunkbuf)
    resize!(st.chunkbuf, old + n)
    GC.@preserve st unsafe_copyto!(pointer(st.chunkbuf, old + 1), src, n)
    result = decode_chunked!(st.decoder, st.chunkbuf)
    if result.status !== :partial
        resize!(st.chunkbuf, 0)
        http_finalize(io, st)
        return
    end
    st.chunklen = 0
    resize!(st.chunkbuf, 0)
    st.deadline = time() + _effective_body_timeout(io, st) / 1000
    io_read(io, st) != 0 && http_finalize(io, st)
    return
end

"""Return the connection to request handling after a response is complete."""
function _resume_connection(io::AbstractIO, st::HTTPConn)
    st.stream_ack = nothing
    st.stream_final = false
    st.stream_chunked = false
    st.stream_head = false

    if st.close_after
        (st.drain_bytes > 0 || st.drain_chunked) ? _start_drain!(io, st) : http_finalize(io, st)
        return
    elseif !io_running(io)
        http_finalize(io, st)
        return
    end

    st.phase = :headers
    st.hdr_scanned = 0
    if st.rlen > 0
        _pump(io, st)   # pipelined request(s)
    else
        _set_deadline!(io, st)
        io_read(io, st) != 0 && http_retire(io, st)
    end
    return
end

# Response delivery

"""
    http_deliver_response(io, st, response)

Deliver the response for a request dispatched through `io_dispatch_async`.
Adapters call this on the event-loop thread once an asynchronous executor
reports back; it is a no-op when the connection was retired in the meantime.
"""
function http_deliver_response(io::AbstractIO, st::HTTPConn, response::Response)
    st.retired && return
    st.phase = :writing
    _queue_response(io, st, response)
    return
end

# Default async dispatch: backends without deferred execution answer inline.
# Async backends override this; see `AbstractIO` in io.jl.
function io_dispatch_async(io::AbstractIO, st::HTTPConn, req::Request)::Bool
    http_deliver_response(io, st, io_dispatch(io, req, st.captures, st.route))
    return false
end

# Streaming

"""Release a worker blocked on a stream handshake (`false` if it already left)."""
@inline function _put_ack!(ack::Union{Nothing, Channel{Bool}}, ok::Bool)
    ack === nothing && return
    isopen(ack) || return
    try
        put!(ack, ok)
    catch
    end
    return
end

"""Fail the stream handshake held by this connection, unblocking its worker."""
function _fail_stream!(st::HTTPConn)
    ack = st.stream_ack
    st.stream_ack = nothing
    ack !== nothing && isopen(ack) && close(ack)
    return
end

@inline function _has_header(headers::Vector{Pair{String,String}}, name::String)::Bool
    for (k, _) in headers
        hdr_key_eq_ci(k, name) && return true
    end
    return false
end

"""
    http_stream_begin(io, st, stream, ack)

Open a streaming response: serialize status line and headers (chunked when the
length is unknown and the protocol allows it) and queue the head write. The
worker is acked once the head is flushed.
"""
function http_stream_begin(io::AbstractIO, st::HTTPConn, stream::Stream,
                           ack::Channel{Bool})
    st.stream_ack = ack
    st.stream_final = false
    st.close_after |= _headers_request_close(stream.headers)
    no_content = _status_has_no_content(stream.status)
    # Frame ourselves only when the body length is unknown and the user did not
    # already provide framing headers.
    st.stream_chunked = st.http11 && !st.stream_head && !no_content &&
                        !_has_header(stream.headers, "Content-Length") &&
                        !_has_header(stream.headers, "Transfer-Encoding")
    (st.http11 && !no_content) || (st.close_after = true)
    cfg = io_config(io)
    st.deadline = cfg.stream_timeout_ms > 0 ?
                  time() + cfg.stream_timeout_ms / 1000 : 0.0
    st.phase = :streaming

    out = io_acquire_buffer(io, st)
    n = serialize_head!(out, stream.status, stream.headers,
                        st.stream_chunked, st.close_after)
    st.t_status = stream.status
    st.t_bytes = n
    st.t_streaming = true
    if io_write(io, st, out, n) != 0
        http_finalize(io, st)
    end
    return
end

"""
    http_stream_chunk(io, st, bytes, ack)

Frame and queue one body chunk; `ack` receives `true` when it is flushed, or
`false` when the stream is gone (retired, already terminal, or HEAD).
"""
function http_stream_chunk(io::AbstractIO, st::HTTPConn, bytes::Vector{UInt8},
                           ack::Channel{Bool})
    if st.retired || st.phase != :streaming || st.stream_final
        _put_ack!(ack, false)
        return
    end
    if isempty(bytes) || st.stream_head || _status_has_no_content(st.t_status)
        _put_ack!(ack, true)
        return
    end
    st.stream_ack = ack
    out = io_acquire_buffer(io, st)
    n = st.stream_chunked ? serialize_chunk!(out, bytes) : serialize_raw!(out, bytes)
    if io_write(io, st, out, n) != 0
        http_finalize(io, st)
    end
    st.t_bytes += n
    return
end

"""
    http_stream_end(io, st)

Terminate a streaming response: queue the last chunk (or finish immediately for
HEAD/`Content-Length` streams) and resume request handling.
"""
function http_stream_end(io::AbstractIO, st::HTTPConn)
    st.retired && return
    st.phase == :streaming || return
    st.stream_final = true

    if st.stream_chunked && !st.stream_head
        out = io_acquire_buffer(io, st)
        n = serialize_last_chunk!(out)
        if io_write(io, st, out, n) != 0
            http_finalize(io, st)
            return
        end
        st.t_bytes += n
        # Report when the terminating chunk is queued (includes framing bytes);
        # this intentionally excludes kernel ACK latency and prevents duplicate
        # reports if http_finalize runs afterwards.
        _telemetry_report(io, st, st.t_status, st.t_bytes)
        st.t_streaming = false
        return
    end

    _telemetry_report(io, st, st.t_status, st.t_bytes)
    st.t_streaming = false
    st.inflight == :none && _resume_connection(io, st)
    return
end

"""Close immediately if idle; otherwise shut the socket down (which wakes the
in-flight operation and FINs the peer) and wait for the completion before
recycling the connection state."""
function http_retire(io::AbstractIO, st::HTTPConn)
    if st.inflight == :none
        http_finalize(io, st)
        return
    end
    st.retired = true
    io_shutdown(io, st)
    return
end

function http_finalize(io::AbstractIO, st::HTTPConn)
    st.retired = true   # guards in-flight dispatch against the recycled state
    if st.t_streaming && !st.t_reported
        _telemetry_report(io, st, st.t_status, st.t_bytes)   # stream cut short
        st.t_streaming = false
    end
    _fail_stream!(st)
    io_close(io, st)
    io_release(io, st)
    return
end

# Parsing state machine

"""Returns `:need_more` when more input is required, `:done` otherwise."""
function _process(io::AbstractIO, st::HTTPConn)
    if st.phase == :headers
        status = parse_request_head!(st.hbuf, st.rbuf, st.hdr_scanned)
        if status === :partial
            if st.rlen > io_config(io).max_header_bytes
                _respond_and_close(io, st, fail(431, "Request Header Fields Too Large"))
                return :done
            end
            st.hdr_scanned = st.rlen
            return :need_more
        elseif status === :error
            _respond_and_close(io, st, fail(400, "Bad Request"))
            return :done
        end
        st.header_len = head_length(st.hbuf)
        if st.header_len > io_config(io).max_header_bytes
            _respond_and_close(io, st, fail(431, "Request Header Fields Too Large"))
            return :done
        end
        # Method/version drive framing decisions made before dispatch
        # (per-route limits, Expect, HEAD body suppression).
        st.http11 = UInt8(minor_version(st.hbuf)) >= 1
        st.stream_head = Methods.from_string(request_method(st.hbuf, st.rbuf)) == Methods.HEAD
        _telemetry_begin(io, st)
        _validate_request_head(io, st) || return :done
        st.route = _early_route(io, st)
        _prepare_body(io, st) || return :done
        st.phase = :body
    end

    if st.phase == :body
        if st.chunked
            decoded = _feed_chunked!(io, st)
            decoded === :error && return :done
            decoded === :partial && return :need_more
        elseif st.rlen < st.header_len + st.body_need
            return :need_more
        end
        # An interim 100-continue write may still be in flight; its completion
        # re-pumps and dispatches (http_on_write handles the :body phase).
        st.inflight == :none || return :need_more
        st.phase = :writing
    end

    if st.phase == :writing
        _complete_request(io, st)
    end
    return :done
end

@inline function _is_host_char(b::UInt8)::Bool
    (UInt8('a') <= b <= UInt8('z')) && return true
    (UInt8('A') <= b <= UInt8('Z')) && return true
    (UInt8('0') <= b <= UInt8('9')) && return true
    return b in (UInt8('-'), UInt8('.'), UInt8('_'), UInt8('~'),
                 UInt8('!'), UInt8('$'), UInt8('&'), UInt8('\''), UInt8('('), UInt8(')'),
                 UInt8('*'), UInt8('+'), UInt8(','), UInt8(';'), UInt8('='))
end

@inline _is_hex_byte(b::UInt8)::Bool =
    (UInt8('0') <= b <= UInt8('9')) || (UInt8('a') <= b <= UInt8('f')) ||
    (UInt8('A') <= b <= UInt8('F'))

@inline function _valid_port(s::AbstractString, lo::Int, hi::Int)::Bool
    lo > hi && return false
    @inbounds for i in lo:hi
        b = codeunit(s, i)
        (UInt8('0') <= b <= UInt8('9')) || return false
    end
    return true
end

"""RFC 9110 §7.2 `Host = uri-host [ ":" port ]` validation (no allocation)."""
function _valid_host_value(v::AbstractString)::Bool
    n = ncodeunits(v)
    n == 0 && return false
    if @inbounds(codeunit(v, 1)) == UInt8('[')
        close = 0
        for i in 2:n
            if @inbounds(codeunit(v, i)) == UInt8(']')
                close = i
                break
            end
        end
        close <= 2 && return false
        @inbounds for i in 2:(close - 1)
            b = codeunit(v, i)
            (_is_hex_byte(b) || b == UInt8(':') || b == UInt8('.') || b == UInt8('%') ||
             b == UInt8('-') || b == UInt8('_') || b == UInt8('~') ||
             b == UInt8('v') || b == UInt8('V')) || return false
        end
        close == n && return true
        @inbounds codeunit(v, close + 1) == UInt8(':') || return false
        return _valid_port(v, close + 2, n)
    end
    colon = 0
    for i in 1:n
        if @inbounds(codeunit(v, i)) == UInt8(':')
            colon = i
            break
        end
    end
    host_hi = colon == 0 ? n : colon - 1
    host_hi < 1 && return false
    i = 1
    while i <= host_hi
        b = @inbounds codeunit(v, i)
        if b == UInt8('%')
            (i + 2 <= host_hi && _is_hex_byte(codeunit(v, i + 1)) &&
             _is_hex_byte(codeunit(v, i + 2))) || return false
            i += 3
        elseif _is_host_char(b)
            i += 1
        else
            return false
        end
    end
    colon == 0 && return true
    for i in (colon + 1):n
        @inbounds codeunit(v, i) == UInt8(':') && return false
    end
    return _valid_port(v, colon + 1, n)
end

"""Validate Host and request-target (RFC 9112 §3.2). Returns `false` if answered."""
function _validate_request_head(io::AbstractIO, st::HTTPConn)::Bool
    hb = st.hbuf
    buf = st.rbuf
    host_count = 0
    host_val = nothing
    for i in 1:length(hb)
        name = header_name(hb, i, buf)
        hdr_key_eq_ci(name, "host") || continue
        host_count += 1
        if host_count > 1
            _respond_and_close(io, st, fail(400, "Bad Request"))
            return false
        end
        host_val = header_value(hb, i, buf)
    end
    if host_count == 0
        if st.http11
            _respond_and_close(io, st, fail(400, "Bad Request"))
            return false
        end
    elseif !_valid_host_value(host_val::AbstractString)
        _respond_and_close(io, st, fail(400, "Bad Request"))
        return false
    end
    target = request_target(hb, buf)
    tn = ncodeunits(target)
    authority_form = tn > 0 && findfirst(':', target) !== nothing &&
                     Methods._token_eq(request_method(hb, buf), "CONNECT")
    tform_ok = tn > 0 &&
               (@inbounds(codeunit(target, 1)) == UInt8('/') ||
                target == "*" || Interface._absolute_path_start(target) != 0 ||
                authority_form)
    if !tform_ok
        _respond_and_close(io, st, fail(400, "Bad Request"))
        return false
    end
    for i in 1:tn
        if @inbounds(codeunit(target, i)) == UInt8('#')
            _respond_and_close(io, st, fail(400, "Bad Request"))
            return false
        end
    end
    if Interface._absolute_path_start(target) != 0
        r = Interface._absolute_authority_range(target)
        authority = SubString(target, first(r), last(r))
        if isempty(r) || !_valid_host_value(authority)
            _respond_and_close(io, st, fail(400, "Bad Request"))
            return false
        end
        if host_val !== nothing &&
           !hdr_key_eq_ci(host_val::AbstractString, String(authority))
            _respond_and_close(io, st, fail(400, "Bad Request"))
            return false
        end
    end
    return true
end

@inline function _token_eq_ci(s::AbstractString, lo::Int, hi::Int, word::String)::Bool
    len = hi - lo + 1
    len == ncodeunits(word) || return false
    @inbounds for k in 1:len
        c = codeunit(s, lo + k - 1)
        c = (UInt8('A') <= c <= UInt8('Z')) ? (c | 0x20) : c
        c == codeunit(word, k) || return false
    end
    return true
end

"""Classify a request `Transfer-Encoding` value: 0 = chunked only, 400 = bad framing,
501 = unsupported transfer coding."""
function _classify_transfer_encoding(te::AbstractString)::Int
    n = ncodeunits(te)
    i = 1
    count = 0
    all_chunked = true
    last_chunked = false
    while i <= n
        while i <= n
            c = @inbounds codeunit(te, i)
            (c == UInt8(',') || c == UInt8(' ') || c == UInt8('\t')) || break
            i += 1
        end
        i > n && break
        start = i
        while i <= n
            c = @inbounds codeunit(te, i)
            (c == UInt8(',') || c == UInt8(';')) && break
            i += 1
        end
        stop = i - 1
        while stop >= start
            c = @inbounds codeunit(te, stop)
            (c == UInt8(' ') || c == UInt8('\t')) && (stop -= 1; continue)
            break
        end
        stop < start && return 400
        chunked = _token_eq_ci(te, start, stop, "chunked")
        count += 1
        all_chunked &= chunked
        last_chunked = chunked
        while i <= n && @inbounds(codeunit(te, i)) != UInt8(',')
            i += 1
        end
        i <= n && (i += 1)
    end
    count == 0 && return 400
    last_chunked || return 400
    all_chunked || return 501
    count == 1 ? 0 : 400
end

"""Parse framing headers. Returns `false` (and answers) on an invalid request."""
function _prepare_body(io::AbstractIO, st::HTTPConn)
    # Obs-fold continuation lines surface as empty header names (picohttpparser
    # reports them with a NULL name). RFC 9112 allows only reject or replace;
    # reject rather than implicitly re-frame the message.
    for i in 1:length(st.hbuf)
        if isempty(header_name(st.hbuf, i, st.rbuf))
            _respond_and_close(io, st, fail(400, "Bad Request"))
            return false
        end
    end

    te = nothing
    for i in 1:length(st.hbuf)
        hdr_key_eq_ci(header_name(st.hbuf, i, st.rbuf), "transfer-encoding") || continue
        if te !== nothing
            _respond_and_close(io, st, fail(400, "Bad Request"))
            return false
        end
        te = header_value(st.hbuf, i, st.rbuf)
    end
    cl = try
        content_length(st.hbuf, st.rbuf)
    catch err
        err isa HTTPParseError || rethrow(err)
        _respond_and_close(io, st, fail(400, "Bad Request"))
        return false
    end

    if te !== nothing && cl !== nothing
        # RFC 9112 smuggling defense: never accept both.
        _respond_and_close(io, st, fail(400, "Bad Request"))
        return false
    end

    if te !== nothing
        kind = _classify_transfer_encoding(te)
        if kind == 400
            _respond_and_close(io, st, fail(400, "Bad Request"))
            return false
        elseif kind == 501
            _respond_and_close(io, st, fail(501, "Not Implemented"))
            return false
        end
        st.chunked = true
        st.body_need = 0
        st.bodylen = 0
        st.chunklen = 0
        st.fed = st.header_len
        _reset_decoder!(st.decoder)
    elseif cl !== nothing
        if cl > _effective_max_body(io, st)
            response = fail(413, "Content Too Large")
            if _expect_100_continue(st)
                # The client is waiting for 100 Continue and has not started
                # uploading; closing after the 413 is safe and avoids holding
                # the connection for a body that may never arrive.
                _respond_and_close(io, st, response; arm_drain=false)
            else
                # The client may already be uploading: answer, then drain the
                # declared body (bounded by body timeout) before closing.
                st.drain_bytes = cl
                _respond_and_close(io, st, response)
            end
            return false
        end
        st.body_need = cl
    else
        st.body_need = 0
    end

    # Expect: 100-continue — invite the body. Rejections above (400/413/501)
    # are final responses and deliberately skip the interim 100.
    expect = nothing
    for i in 1:length(st.hbuf)
        hdr_key_eq_ci(header_name(st.hbuf, i, st.rbuf), "expect") || continue
        if expect !== nothing
            _respond_and_close(io, st, fail(400, "Bad Request"))
            return false
        end
        expect = header_value(st.hbuf, i, st.rbuf)
    end
    if expect !== nothing
        if !(st.http11 && _expect_100_only(expect))
            _respond_and_close(io, st, fail(417, "Expectation Failed"); arm_drain=false)
            return false
        end
        if st.chunked || st.body_need > 0
            _queue_continue(io, st) || return false
        end
    end
    return true
end

"""Whether the request validly expects `100 Continue` (and will wait for it)."""
function _expect_100_continue(st::HTTPConn)::Bool
    found = false
    for i in 1:length(st.hbuf)
        hdr_key_eq_ci(header_name(st.hbuf, i, st.rbuf), "expect") || continue
        found && return false
        found = true
        _expect_100_only(header_value(st.hbuf, i, st.rbuf)) || return false
    end
    return found && st.http11
end

@inline function _expect_100_only(v::AbstractString)::Bool
    n = ncodeunits(v)
    i = 1
    found = false
    while i <= n
        while i <= n
            c = @inbounds codeunit(v, i)
            (c == UInt8(',') || c == UInt8(' ') || c == UInt8('\t')) || break
            i += 1
        end
        i > n && break
        start = i
        while i <= n
            c = @inbounds codeunit(v, i)
            (c == UInt8(',') || c == UInt8(' ') || c == UInt8('\t')) && break
            i += 1
        end
        found = true
        _token_eq_ci(v, start, i - 1, "100-continue") || return false
    end
    return found
end

const _CONTINUE_BYTES = Vector{UInt8}(codeunits("HTTP/1.1 100 Continue\r\n\r\n"))

"""Queue the interim `100 Continue` so the client starts sending the body."""
function _queue_continue(io::AbstractIO, st::HTTPConn)::Bool
    out = io_acquire_buffer(io, st)
    n = length(_CONTINUE_BYTES)
    length(out) < n && resize!(out, n)
    copyto!(out, 1, _CONTINUE_BYTES, 1, n)
    if io_write(io, st, out, n) != 0
        http_finalize(io, st)
        return false
    end
    return true
end

"""Feed newly arrived raw bytes to the chunked decoder.
Returns `:partial`, `:done` or `:error` (error already answered)."""
function _feed_chunked!(io::AbstractIO, st::HTTPConn)
    if st.rlen > st.fed
        n = st.rlen - st.fed
        old = st.chunklen
        st.chunklen += n
        length(st.chunkbuf) < st.chunklen &&
            resize!(st.chunkbuf, max(st.chunklen, 2 * length(st.chunkbuf), 1024))
        GC.@preserve st begin
            unsafe_copyto!(pointer(st.chunkbuf, old + 1), pointer(st.rbuf, st.fed + 1), n)
        end
        st.fed = st.rlen
    end

    resize!(st.chunkbuf, st.chunklen)
    result = decode_chunked!(st.decoder, st.chunkbuf)

    if result.status === :error
        _respond_and_close(io, st, fail(400, "Bad Request"); arm_drain=false)
        return :error
    end

    if result.decoded_len > 0
        old = st.bodylen
        st.bodylen += result.decoded_len
        length(st.body) < st.bodylen &&
            resize!(st.body, max(st.bodylen, 2 * length(st.body), 1024))
        GC.@preserve st begin
            unsafe_copyto!(pointer(st.body, old + 1), pointer(st.chunkbuf), result.decoded_len)
        end
    end

    if st.bodylen > _effective_max_body(io, st)
        st.drain_bytes = 0
        st.drain_chunked = result.status === :partial
        st.chunklen = 0
        resize!(st.chunkbuf, 0)
        if st.drain_chunked
            # The decoder already consumed everything in rbuf; drop it so the
            # drain does not feed the same framed body a second time.
            resize!(st.rbuf, 0)
            st.rlen = 0
            st.header_len = 0
        end
        _respond_and_close(io, st, fail(413, "Content Too Large"); arm_drain=false)
        return :error
    end

    if result.status === :partial
        st.chunklen = 0
        resize!(st.chunkbuf, 0)
        return :partial
    end

    # Keep them in `carry`, not `rbuf`: the request head still has to be read
    # from `rbuf` by `_complete_request`, and overwriting it here would corrupt
    # the method/target views.
    leftover = result.leftover
    st.carrylen = leftover
    if leftover > 0
        length(st.carry) < leftover &&
            resize!(st.carry, max(leftover, 2 * length(st.carry), _INITIAL_RBUF))
        GC.@preserve st begin
            unsafe_copyto!(pointer(st.carry), pointer(st.chunkbuf, result.decoded_len + 1), leftover)
        end
    end
    st.hdr_scanned = 0
    st.chunklen = 0
    resize!(st.chunkbuf, 0)
    return :done
end

# Request completion and response

function _complete_request(io::AbstractIO, st::HTTPConn)
    req = _build_request(st)
    st.close_after = wants_close(req)
    st.close_after || io_keepalive!(io, st)
    st.stream_chunked = false
    st.stream_final = false
    st.stream_ack = nothing

    # Dispatch while the request views are still valid; a synchronous backend
    # serializes the response here, an asynchronous one only queues the job
    # (dispatch_async copies the request before returning). Handler execution
    # has no deadline of its own, so clear any header/body phase deadline until
    # a response is actually queued (which sets the write deadline).
    st.phase = :writing
    st.deadline = 0.0
    deferred = io_dispatch_async(io, st, req)
    st.retired && return   # a failed synchronous write may have finalized us

    if st.chunked
        # The head was materialized above; now make the stream start with the
        # carried bytes of the next (pipelined) request.
        n = st.carrylen
        st.carrylen = 0
        if n > 0
            length(st.rbuf) < n && sizehint!(st.rbuf, max(n, _INITIAL_RBUF))
            resize!(st.rbuf, n)
            GC.@preserve st unsafe_copyto!(pointer(st.rbuf), pointer(st.carry), n)
        else
            resize!(st.rbuf, 0)
        end
        st.rlen = n
    else
        consumed = st.header_len + st.body_need
        leftover = st.rlen - consumed
        leftover > 0 && copyto!(st.rbuf, 1, st.rbuf, consumed + 1, leftover)
        st.rlen = max(leftover, 0)
        resize!(st.rbuf, st.rlen)
    end

    st.hdr_scanned = 0
    st.header_len = 0
    st.body_need = 0
    st.chunked = false
    st.bodylen = 0

    if deferred
        # Deferred: no read is armed and the phase deadline is disabled until
        # the executor reports back through `http_deliver_response`.
        st.phase = :awaiting
        st.deadline = 0.0
    end
    return
end

function _build_request(st::HTTPConn)
    hb = st.hbuf
    buf = st.rbuf
    method = request_method(hb, buf)   # views into `buf`; valid during dispatch
    target = request_target(hb, buf)
    path, query = Interface._split_target(target)

    headers = Headers(hb, buf, length(hb))

    body = if st.chunked
        view(st.body, 1:st.bodylen)
    else
        view(buf, st.header_len + 1:st.header_len + st.body_need)
    end

    return Request(method, target, path, query, headers, body,
                   UInt8(minor_version(hb)))
end

"""Serialize and queue a response. Returns `false` if it could not be queued."""
@inline function _headers_request_close(headers)::Bool
    for (k, v) in headers
        hdr_key_eq_ci(k, "connection") && contains_token_ci(v, "close") && return true
    end
    return false
end

function _queue_response(io::AbstractIO, st::HTTPConn, response::Response)
    st.close_after |= _headers_request_close(response.headers)
    st.deadline = _write_deadline(io)
    out_buf = io_acquire_buffer(io, st)
    status = response.status
    nbytes = try
        serialize_response!(out_buf, response; close = st.close_after,
                            head = st.stream_head,
                            keepalive = !st.http11 && !st.close_after)
    catch
        # A handler can return a Response that fails serialization (e.g. a
        # user-supplied Content-Length that does not match the body). One bad
        # response must not kill the event loop: answer 500 and close.
        st.close_after = true
        status = 500
        t = io_telemetry(io)
        telemetry_active(t) && telemetry_exception!(t)
        serialize_response!(out_buf, fail(500, "Internal Server Error");
                            close=true, head=st.stream_head)
    end

    if io_write(io, st, out_buf, nbytes) != 0
        http_finalize(io, st)
        return false
    end
    _telemetry_report(io, st, status, nbytes)
    return true
end

"""Arm body draining for an early rejection when the parsed head still gives
unambiguous framing (`Content-Length`, or a single valid `chunked` coding).
Malformed/conflicting framing closes immediately instead of guessing."""
function _arm_body_drain!(st::HTTPConn)
    (st.drain_bytes > 0 || st.drain_chunked) && return
    st.header_len > 0 || return
    te_count = 0
    te_val = nothing
    cl_count = 0
    for i in 1:length(st.hbuf)
        name = header_name(st.hbuf, i, st.rbuf)
        if hdr_key_eq_ci(name, "transfer-encoding")
            te_count += 1
            te_val = header_value(st.hbuf, i, st.rbuf)
        elseif hdr_key_eq_ci(name, "content-length")
            cl_count += 1
        end
    end
    if te_count == 1 && cl_count == 0
        if _classify_transfer_encoding(te_val::AbstractString) == 0
            st.drain_chunked = true
        end
        return
    elseif te_count == 0 && cl_count == 1
        cl = try
            content_length(st.hbuf, st.rbuf)
        catch
            nothing
        end
        if cl !== nothing && cl > 0
            st.drain_bytes = cl
        end
    end
    return
end

function _respond_and_close(io::AbstractIO, st::HTTPConn, response::Response;
                            arm_drain::Bool=true)
    arm_drain && _arm_body_drain!(st)
    st.close_after = true
    st.phase = :writing
    _queue_response(io, st, response)
    return
end

# Connection close detection

@inline wants_close(req::PicoHTTPParser.Request)::Bool = wants_close(Request(req))
@inline wants_close(::Nothing)::Bool = true

@inline function wants_close(req::Request)::Bool
    http11_or_newer = req.minor_version >= 1

    found = false
    keep_alive = false
    for (k, v) in req.headers
        hdr_key_eq_ci(k, "connection") || continue
        found = true
        contains_token_ci(v, "close") && return true
        contains_token_ci(v, "keep-alive") && (keep_alive = true)
    end
    found || return !http11_or_newer
    return !http11_or_newer && !keep_alive
end

"""ASCII token match for comma-separated header values (no allocations)."""
@inline function contains_token_ci(v, token::String)::Bool
    n = ncodeunits(v)
    tlen = ncodeunits(token)
    i = 1
    while i <= n
        while i <= n
            c = @inbounds codeunit(v, i)
            ((c == UInt8(',')) | (c == UInt8(' ')) | (c == UInt8('\t'))) || break
            i += 1
        end
        start = i
        while i <= n
            c = @inbounds codeunit(v, i)
            ((c == UInt8(',')) | (c == UInt8(' ')) | (c == UInt8('\t'))) && break
            i += 1
        end
        seglen = i - start
        if seglen == tlen
            matched = true
            @inbounds for j in 1:tlen
                ca = codeunit(v, start + j - 1)
                cb = codeunit(token, j)
                ca_lower = (UInt8('A') <= ca <= UInt8('Z')) ? (ca | 0x20) : ca
                cb_lower = (UInt8('A') <= cb <= UInt8('Z')) ? (cb | 0x20) : cb
                if ca_lower != cb_lower
                    matched = false
                    break
                end
            end
            matched && return true
        end
    end
    return false
end
