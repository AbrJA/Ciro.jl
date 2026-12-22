"""
    HTTP

Transport-agnostic HTTP/1.1 layer: the byte-transport contract (`AbstractIO`),
per-connection state, framing/limits/timeouts, pipelining, and response
serialization. This module knows nothing about fds, io_uring, or worker pools.
"""
module HTTP

using Dates: DateFormat, format, unix2datetime
import PicoHTTPParser
import ..Interface
using ..Interface
using ..Interface: Request, Response, status, hasheader, header, fail, Headers,
                   _body_length, hdr_key_eq_ci, _parse_content_length_value,
                   _validate_headers
using PicoHTTPParser: HeaderBuffer, ChunkedDecoder, decode_chunked!,
                      parse_request_head!, head_length, request_method,
                      request_target, minor_version, header_name, header_value,
                      content_length, HTTPParseError

export AbstractIO,
       io_config, io_running, io_read, io_acquire_buffer, io_write, io_on_write,
       io_shutdown, io_close, io_release, io_dispatch,
       io_isasync, io_dispatch_async
export serialize_response!, serialize_head!, http_deliver_response,
       http_stream_begin, http_stream_chunk, http_stream_end

include("config.jl")
include("io.jl")
include("conn.jl")
include("serialize.jl")
include("state.jl")

end # module HTTP
