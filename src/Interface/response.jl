# Response Type & Builders

"""
    Response

HTTP response with status code, headers, and body.

`headers` and `body` keep the container/string type they are given: the
builders (`text`, `html`, `json`, `fail`, `redirect`) return tuple headers and
`String` bodies without copying, and `Response(status, headers, body)` stores
whatever it receives (`String`, `SubString`, `StringView`, `Vector{UInt8}`,
...). Serialization copies the body bytes straight into the write buffer.

Header names must be RFC 9110 tokens and values must not contain CR, LF or NUL;
violations throw `ArgumentError` at construction, which closes the header
injection path before anything reaches the wire. The status must be in
`100:599` (otherwise `ArgumentError` is thrown). Use [`with_header`](@ref) to
derive a response with an extra header without mutating the original.
"""
@inline function _validate_status(status::Int)::Nothing
    100 <= status <= 599 ||
        throw(ArgumentError("response status must be in 100:599, got $status"))
    return nothing
end

struct Response{H,B}
    status  :: Int
    headers :: H
    body    :: B

    function Response{H,B}(status::Int, headers, body) where {H,B}
        _validate_status(status)
        _validate_headers(headers)
        return new{H,B}(status, headers, body)
    end

    function Response{H,B}(status::Int, headers, body, ::Val{:trusted}) where {H,B}
        _validate_status(status)
        return new{H,B}(status, headers, body)
    end
end

@inline Response(status::Int, headers, body) =
    Response{typeof(headers), typeof(body)}(status, headers, body)

@inline _response(status::Int, headers, body) =
    Response{typeof(headers), typeof(body)}(status, headers, body, Val(:trusted))

@inline function _is_token_byte(b::UInt8)::Bool
    (UInt8('a') <= b <= UInt8('z')) && return true
    (UInt8('A') <= b <= UInt8('Z')) && return true
    (UInt8('0') <= b <= UInt8('9')) && return true
    return b in (UInt8('!'), UInt8('#'), UInt8('$'), UInt8('%'), UInt8('&'),
                 UInt8('\''), UInt8('*'), UInt8('+'), UInt8('-'), UInt8('.'),
                 UInt8('^'), UInt8('_'), UInt8('`'), UInt8('|'), UInt8('~'))
end

@inline function _valid_header_name(k::AbstractString)::Bool
    isempty(k) && return false
    for i in 1:ncodeunits(k)
        _is_token_byte(@inbounds codeunit(k, i)) || return false
    end
    return true
end

@inline function _valid_header_value(v::AbstractString)::Bool
    for i in 1:ncodeunits(v)
        b = @inbounds codeunit(v, i)
        # RFC 9110 field-value: HTAB, SP, VCHAR and obs-text; no other CTLs/DEL.
        (b == 0x09 || (0x20 <= b <= 0x7e) || b >= 0x80) || return false
    end
    return true
end

@inline function _parse_content_length_value(v::AbstractString)::Int
    n = ncodeunits(v)
    n == 0 && throw(ArgumentError("invalid Content-Length value: $(repr(v))"))
    x = 0
    @inbounds for i in 1:n
        d = Int(codeunit(v, i)) - Int(UInt8('0'))
        (0 <= d <= 9) ||
            throw(ArgumentError("invalid Content-Length value: $(repr(v))"))
        x > (typemax(Int) - d) ÷ 10 &&
            throw(ArgumentError("Content-Length value out of range: $(repr(v))"))
        x = x * 10 + d
    end
    return x
end

function _validate_headers(headers)
    cl_seen = false
    for (k, v) in headers
        _valid_header_name(k) ||
            throw(ArgumentError("invalid HTTP header name: $(repr(k))"))
        _valid_header_value(v) ||
            throw(ArgumentError("invalid HTTP header value for '$k': CR/LF/NUL or control characters are not allowed"))
        if hdr_key_eq_ci(k, "Content-Length")
            cl_seen && throw(ArgumentError("multiple Content-Length headers are not allowed"))
            _parse_content_length_value(v)
            cl_seen = true
        elseif hdr_key_eq_ci(k, "Transfer-Encoding")
            throw(ArgumentError("Transfer-Encoding is not allowed in a Response; use stream() for chunked bodies"))
        end
    end
    return nothing
end

"Byte length of a response body (`AbstractString` or byte vector)."
@inline _body_length(body::AbstractString)::Int = ncodeunits(body)
@inline _body_length(body::AbstractVector{UInt8})::Int = length(body)

# Response Builders

const _TEXT_HEADERS = ("Content-Type" => "text/plain; charset=utf-8",)
const _HTML_HEADERS = ("Content-Type" => "text/html; charset=utf-8",)
const _JSON_HEADERS = ("Content-Type" => "application/json; charset=utf-8",)
const _PLAIN_HEADERS = ("Content-Type" => "text/plain",)

text(body::AbstractString; status::Int=200) = _response(status, _TEXT_HEADERS, body)
html(body::AbstractString; status::Int=200) = _response(status, _HTML_HEADERS, body)

"""
    json(body::AbstractString; status=200)
    json(body::AbstractVector{UInt8}; status=200)

Return a JSON response with `Content-Type: application/json; charset=utf-8`.
`body` must already be serialized JSON. Use `json(value, encoder)` or load
JSON.jl (`using Ciro, JSON`) to serialize values automatically.
"""
json(body::AbstractString; status::Int=200) = _response(status, _JSON_HEADERS, body)
json(body::AbstractVector{UInt8}; status::Int=200) = _response(status, _JSON_HEADERS, body)

"""
    json(value, encoder; status=200)

Serialize `value` with `encoder` (for example `JSON.json`) and return a JSON
response.
"""
json(value, encoder; status::Int=200) = json(encoder(value); status=status)

redirect(url::AbstractString; status::Int=302) = Response(status, ("Location" => url,), "")
fail(status::Int, message::AbstractString="") = _response(status, _PLAIN_HEADERS, message)

"""
    with_header(response::Response, header::Pair) -> Response

Return a new `Response` with `header` appended. Tuple headers are extended
into a new tuple; vector headers are copied first. The original response is
never mutated.
"""
function with_header(response::Response, header::Pair)
    return Response(response.status, _with_header(response.headers, header), response.body)
end

@inline _with_header(headers::Tuple, header::Pair) = (headers..., header)
function _with_header(headers::AbstractVector, header::Pair)
    out = copy(headers)
    push!(out, header)
    return out
end

export Response, text, html, json, redirect, fail, with_header

# Status Line Constants

const STATUS = let
    v = fill("", 600)
    v[200] = "HTTP/1.1 200 OK\r\n"
    v[201] = "HTTP/1.1 201 Created\r\n"
    v[204] = "HTTP/1.1 204 No Content\r\n"
    v[205] = "HTTP/1.1 205 Reset Content\r\n"
    v[301] = "HTTP/1.1 301 Moved Permanently\r\n"
    v[302] = "HTTP/1.1 302 Found\r\n"
    v[304] = "HTTP/1.1 304 Not Modified\r\n"
    v[400] = "HTTP/1.1 400 Bad Request\r\n"
    v[401] = "HTTP/1.1 401 Unauthorized\r\n"
    v[403] = "HTTP/1.1 403 Forbidden\r\n"
    v[404] = "HTTP/1.1 404 Not Found\r\n"
    v[405] = "HTTP/1.1 405 Method Not Allowed\r\n"
    v[408] = "HTTP/1.1 408 Request Timeout\r\n"
    v[413] = "HTTP/1.1 413 Content Too Large\r\n"
    v[417] = "HTTP/1.1 417 Expectation Failed\r\n"
    v[422] = "HTTP/1.1 422 Unprocessable Entity\r\n"
    v[429] = "HTTP/1.1 429 Too Many Requests\r\n"
    v[500] = "HTTP/1.1 500 Internal Server Error\r\n"
    v[501] = "HTTP/1.1 501 Not Implemented\r\n"
    v[502] = "HTTP/1.1 502 Bad Gateway\r\n"
    v[503] = "HTTP/1.1 503 Service Unavailable\r\n"
    Tuple(v)
end

@inline function status(code::Int)::String
    if 1 <= code <= 600
        @inbounds line = STATUS[code]
        line !== "" && return line
    end
    return string("HTTP/1.1 ", code, " \r\n")
end

export status
