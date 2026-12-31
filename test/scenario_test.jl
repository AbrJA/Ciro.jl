using Test
using Ciro
using Sockets
using JSON
using SHA

const _WF_SERVER_PATH = normpath(joinpath(@__DIR__, "..", "benchmarks",
                                          "web_frameworks", "server.jl"))
include(_WF_SERVER_PATH)

const _WF_PART = Tuple{String, Union{Nothing,String}, Union{Nothing,String}, Vector{UInt8}}

struct _WfResponse
    status::Int
    headers::Vector{Pair{String,String}}
    body::String
end

_wf_bytes(s::AbstractString) = Vector{UInt8}(codeunits(String(s)))

function _wf_header(resp::_WfResponse, name::String)
    lname = lowercase(name)
    for (k, v) in resp.headers
        lowercase(k) == lname && return v
    end
    return nothing
end

_wf_headers_all(resp::_WfResponse, name::String) =
    [v for (k, v) in resp.headers if lowercase(k) == lowercase(name)]

function _wf_response(port::Integer, req::Vector{UInt8}; timeout::Float64=15.0)
    sock = Sockets.connect(Sockets.IPv4("127.0.0.1"), port)
    result = Ref{Any}(nothing)
    task = @async begin
        try
            head = readuntil(sock, "\r\n\r\n")
            if isempty(head)
                result[] = :eof
                return
            end
            lines = split(String(head), "\r\n")
            m = match(r"^HTTP/1\.1 (\d{3})", lines[1])
            m === nothing && (result[] = ErrorException("bad status line: $(repr(lines[1]))"); return)
            status = parse(Int, m.captures[1])
            headers = Pair{String,String}[]
            for line in lines[2:end]
                kv = split(line, ':' ; limit=2)
                length(kv) == 2 || continue
                push!(headers, String(strip(kv[1])) => String(strip(kv[2])))
            end
            cl = 0
            for (k, v) in headers
                lowercase(k) == "content-length" && (cl = parse(Int, strip(v)))
            end
            body = cl > 0 ? String(read(sock, cl)) : ""
            result[] = _WfResponse(status, headers, body)
        catch err
            result[] = err
        end
    end
    try
        write(sock, req)
        flush(sock)
        timedwait(() -> istaskdone(task), timeout; pollint=0.001) == :ok ||
            error("scenario request timed out on port $port")
        r = result[]
        r isa Exception && throw(r)
        r === :eof && error("connection closed before a response")
        resp = r::_WfResponse
        @test _wf_header(resp, "Content-Encoding") === nothing
        if 200 <= resp.status <= 299
            dates = _wf_headers_all(resp, "Date")
            @test length(dates) == 1
            if length(dates) == 1
                @test occursin(r"^[A-Z][a-z]{2}, \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}:\d{2} GMT$", dates[1])
            end
        end
        return resp
    finally
        close(sock)
    end
end

function _wf_request(port::Integer, method::String, target::String;
                     body::Union{Nothing,Vector{UInt8}}=nothing,
                     content_type::Union{Nothing,String}=nothing,
                     headers::Vector{Pair{String,String}}=Pair{String,String}[],
                     chunked::Bool=false)
    io = IOBuffer()
    print(io, method, " ", target, " HTTP/1.1\r\n")
    print(io, "Host: 127.0.0.1\r\n")
    for (k, v) in headers
        print(io, k, ": ", v, "\r\n")
    end
    content_type === nothing || print(io, "Content-Type: ", content_type, "\r\n")
    if body !== nothing
        if chunked
            print(io, "Transfer-Encoding: chunked\r\n")
        else
            print(io, "Content-Length: ", length(body), "\r\n")
        end
    end
    print(io, "Connection: close\r\n\r\n")
    if body !== nothing
        if chunked
            if isempty(body)
                print(io, "0\r\n\r\n")
            else
                print(io, string(length(body), base=16), "\r\n")
                write(io, body)
                print(io, "\r\n0\r\n\r\n")
            end
        else
            write(io, body)
        end
    end
    return _wf_response(port, take!(io))
end

function _wf_expect_json(resp::_WfResponse, expected::String)
    @test resp.status == 200
    ct = _wf_header(resp, "Content-Type")
    @test ct !== nothing
    if ct !== nothing
        media, params = Ciro.parse_content_type(ct)
        @test media == "application/json"
        for (k, v) in params
            k == "charset" && @test lowercase(v) == "utf-8"
        end
    end
    @test resp.body == expected
    return resp
end

_wf_expect_status(resp::_WfResponse, status::Int) = (@test resp.status == status; resp)

function _wf_multipart(boundary::String, parts::Vector)::Vector{UInt8}
    io = IOBuffer()
    for (name, filename, ctype, data) in parts
        print(io, "--", boundary, "\r\n")
        print(io, "Content-Disposition: form-data; name=\"", name, "\"")
        filename === nothing || print(io, "; filename=\"", filename, "\"")
        print(io, "\r\n")
        ctype === nothing || print(io, "Content-Type: ", ctype, "\r\n")
        print(io, "\r\n")
        write(io, data)
        print(io, "\r\n")
    end
    print(io, "--", boundary, "--\r\n")
    return take!(io)
end

_wf_file_part(bytes::Vector{UInt8}; name::String="file",
              filename::Union{Nothing,String}="payload.bin",
              ctype::Union{Nothing,String}="application/octet-stream") =
    (name, filename, ctype, bytes)

function _wf_upload_expected(bytes::Vector{UInt8})::String
    first_byte = isempty(bytes) ? "null" : string(Int(bytes[1]))
    last_byte = isempty(bytes) ? "null" : string(Int(bytes[end]))
    return "{\"first_byte\":" * first_byte * ",\"last_byte\":" * last_byte *
           ",\"checksum\":\"" * bytes2hex(sha256(bytes)) * "\"}"
end

function _wf_deser_payload(n::Int)::Vector{UInt8}
    records = join(("{\"id\":$i}" for i in 0:(n - 1)), ",")
    return _wf_bytes("{\"items\":[$records]}")
end

_wf_deser_ids(ids) = _wf_bytes("{\"items\":[" *
    join(("{\"id\":$i}" for i in ids), ",") * "]}")
_wf_deser_raw(id::String) = _wf_bytes("{\"items\":[" * join(fill("{\"id\":$id}", 100), ",") * "]}")

function _wf_start_server(port::Int, backend::Symbol)
    project = Base.active_project()
    project === nothing && error("no active project; cannot start scenario server")
    src = "using Ciro; include($(repr(_WF_SERVER_PATH))); " *
          "start!(CiroWebFrameworks.build_server(; port=$port, backend=:$backend))"
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$project --threads=2 -e $src`
    return run(pipeline(cmd; stdout=devnull, stderr=devnull); wait=false)
end

function _wf_wait_ready(port::Integer; timeout::Float64=20.0)
    deadline = time() + timeout
    while time() < deadline
        sock = try
            Sockets.connect(Sockets.IPv4("127.0.0.1"), port)
        catch
            sleep(0.05)
            continue
        end
        close(sock)
        return
    end
    error("scenario server did not become ready on port $port")
end

function _wf_kill_server(proc)
    proc === nothing && return
    kill(proc, 9)
    try
        wait(proc)
    catch
    end
    return
end

function _wf_run_contract(port::Int)
    @testset "routing" begin
        r = _wf_request(port, "GET", "/")
        @test r.status == 200
        @test r.body == ""

        r = _wf_request(port, "POST", "/user"; body=UInt8[])
        @test r.status == 200
        @test r.body == ""

        for (target, id) in (("/user/00000000", "00000000"),
                             ("/user/00000042", "00000042"),
                             ("/user/12345678", "12345678"),
                             ("/user/99999999", "99999999"),
                             ("/user/%30%30%30%30%30%30%34%32", "00000042"),
                             ("/user/000000%34%32", "00000042"))
            r = _wf_request(port, "GET", target)
            _wf_expect_json(r, "{\"id\":\"$id\"}")
        end

        for bad in ("0", "0000042", "000000042", "abcdefgh", "1234abcd",
                    "12345.67", "-1234567", "+1234567", "1234567%20",
                    "1234567%0A", "12345678%0A", "%0A12345678",
                    "1234567%C3%A9",
                    "%D9%A0%D9%A1%D9%A2%D9%A3%D9%A4%D9%A5%D9%A6%D9%A7")
            r = _wf_request(port, "GET", "/user/" * bad)
            @test r.status in (400, 404)
        end

        for q in ("id=99999999", "id[]=99999999")
            r = _wf_request(port, "GET", "/user/00000042?" * q)
            _wf_expect_json(r, "{\"id\":\"00000042\"}")
        end
        r = _wf_request(port, "GET", "/user/invalid?id=00000042")
        @test r.status in (400, 404)

        for id in ("00000042", "99999999", "00000000", "00000042")
            r = _wf_request(port, "GET", "/user/" * id)
            _wf_expect_json(r, "{\"id\":\"$id\"}")
        end
    end

    @testset "JSON serialization" begin
        for (q, seed) in (("seed=abcdefgh", "abcdefgh"),
                          ("seed=aaaaaaaa", "aaaaaaaa"),
                          ("seed=zzzzzzzz", "zzzzzzzz"),
                          ("seed=azbycxdw", "azbycxdw"),
                          ("%73eed=abcdefgh", "abcdefgh"),
                          ("seed=%61%62%63%64%65%66%67%68", "abcdefgh"))
            r = _wf_request(port, "GET", "/serialization?" * q)
            expected = "[" * join(fill("{\"seed\":\"$seed\"}", 100), ",") * "]"
            _wf_expect_json(r, expected)
        end

        for q in ("", "?", "?seed", "?seed=", "?seed=abcdefg", "?seed=abcdefghi",
                  "?seed=12345678", "?seed=abcdefg1", "?seed=ABCDEFGH",
                  "?seed=abcd-fgh", "?seed=abcd+fgh", "?seed=abcd%C3%A9fgh",
                  "?seed=abcdefgh%0A", "?seed=%0Aabcdefgh", "?seed[]=abcdefgh",
                  "?seed[value]=abcdefgh", "?seed%5B%5D=abcdefgh",
                  "?Seed=abcdefgh", "?seed=abcdefgh&seed[]=zzzzzzzz",
                  "?seed=abcdefgh&count=100", "?seed=abcdefgh&other=",
                  "?seed=abcdefgh&%73eed=zzzzzzzz")
            r = _wf_request(port, "GET", "/serialization" * q)
            _wf_expect_status(r, 400)
        end

        for seed in ("abcdefgh", "zzzzzzzz", "abcdefgh")
            r = _wf_request(port, "GET", "/serialization?seed=" * seed)
            expected = "[" * join(fill("{\"seed\":\"$seed\"}", 100), ",") * "]"
            _wf_expect_json(r, expected)
        end
    end

    @testset "JSON deserialization" begin
        fixture = _wf_deser_payload(100)
        minimal = fixture
        extra = _wf_bytes("{\"items\":[" *
            join(("{\"id\":$i,\"name\":\"example\",\"nested\":{\"id\":1000000}}" for i in 0:99), ",") *
            "],\"id\":1000000,\"metadata\":{\"items\":[1,2,3]}}")
        cases = [
            (fixture, 4950),
            (minimal, 4950),
            (_wf_deser_raw("0"), 0),
            (_wf_deser_raw("1000000"), 100_000_000),
            (_wf_deser_raw("2.0"), 200),
            (_wf_deser_raw("2e0"), 200),
            (extra, 4950),
            (_wf_deser_ids(vcat(collect(0:98), 999999)), 1_004_850),
        ]
        for chunked in (false, true)
            for (payload, checksum) in cases
                r = _wf_request(port, "POST", "/deserialization";
                                body=payload, content_type="application/json",
                                chunked=chunked)
                _wf_expect_json(r, "{\"count\":100,\"checksum\":$checksum}")
            end
        end

        for ctype in ("application/json",
                      "application/json; charset=utf-8",
                      "application/problem+json",
                      "application/vnd.api+json",
                      "application/vnd.benchmark+json; charset=utf-8",
                      "text/x-json",
                      "application/jsonrequest")
            for chunked in (false, true)
                r = _wf_request(port, "POST", "/deserialization";
                                body=minimal, content_type=ctype, chunked=chunked)
                _wf_expect_json(r, "{\"count\":100,\"checksum\":4950}")
            end
        end

        for ctype in ("application/json", "application/problem+json", "text/x-json")
            for chunked in (false, true)
                r = _wf_request(port, "POST", "/deserialization";
                                body=_wf_bytes("{"), content_type=ctype, chunked=chunked)
                _wf_expect_status(r, 400)
            end
        end

        invalid_payloads = [
            _wf_bytes(""), _wf_bytes(" \r\n\t"), _wf_bytes("{"),
            _wf_bytes("{\"items\":["), _wf_bytes("{}"), _wf_bytes("null"),
            _wf_bytes("[]"), _wf_bytes("true"), _wf_bytes("42"),
            _wf_bytes("\"text\""), _wf_bytes("{\"items\":[]} garbage"),
            _wf_bytes("{}{}"), _wf_bytes("{items:[]}"),
            _wf_bytes("{\"items\":[],}"), _wf_bytes("{\"items\":[{\"id\":0}]}"),
            _wf_deser_payload(0), _wf_deser_payload(1), _wf_deser_payload(99),
            _wf_deser_payload(101), _wf_deser_payload(200),
            _wf_bytes("{\"items\":null}"), _wf_bytes("{\"items\":false}"),
            _wf_bytes("{\"items\":true}"), _wf_bytes("{\"items\":100}"),
            _wf_bytes("{\"items\":{}}"), _wf_bytes("{\"items\":\"items\"}"),
            _wf_bytes("{\"items\":[null]}"), _wf_bytes("{\"items\":[false]}"),
            _wf_bytes("{\"items\":[true]}"), _wf_bytes("{\"items\":[[]]}"),
            _wf_bytes("{\"items\":[\"item\"]}"), _wf_bytes("{\"items\":[7]}"),
            _wf_bytes("{\"items\":[{}]}"),
            _wf_bytes("{\"items\":[{\"id\":null}]}"),
            _wf_bytes("{\"items\":[{\"id\":false}]}"),
            _wf_bytes("{\"items\":[{\"id\":true}]}"),
            _wf_bytes("{\"items\":[{\"id\":\"2\"}]}"),
            _wf_bytes("{\"items\":[{\"id\":1.5}]}"),
            _wf_bytes("{\"items\":[{\"id\":-1}]}"),
            _wf_bytes("{\"items\":[{\"id\":1000001}]}"),
            _wf_bytes("{\"items\":[{\"id\":[]}]}"),
            _wf_bytes("{\"items\":[{\"id\":{}}]}"),
            _wf_deser_ids(vcat(collect(0:98), 1_000_001)),
        ]
        for payload in invalid_payloads
            for chunked in (false, true)
                r = _wf_request(port, "POST", "/deserialization";
                                body=payload, content_type="application/json",
                                chunked=chunked)
                _wf_expect_status(r, 400)
            end
        end

        for q in ("seed=abcdefgh", "items=100", "other=value", "format=json",
                  "%73eed=abcdefgh", "other=", "other", "items[0][id]=1")
            for chunked in (false, true)
                r = _wf_request(port, "POST", "/deserialization?" * q;
                                body=minimal, content_type="application/json",
                                chunked=chunked)
                _wf_expect_status(r, 400)
            end
        end

        accept = ["Accept" => "application/json"]
        for ctype in (nothing, "text/plain", "application/xml",
                      "application/x-www-form-urlencoded", "application/jsonp")
            for payload in (minimal, _wf_bytes("{"), UInt8[])
                for chunked in (false, true)
                    r = _wf_request(port, "POST", "/deserialization";
                                    body=payload, content_type=ctype,
                                    headers=accept, chunked=chunked)
                    _wf_expect_status(r, 415)
                end
            end
        end

        for chunked in (false, true)
            _wf_expect_status(_wf_request(port, "POST", "/deserialization";
                                          body=_wf_bytes("{}"),
                                          content_type="application/json",
                                          chunked=chunked), 400)
            _wf_expect_json(_wf_request(port, "POST", "/deserialization";
                                        body=_wf_deser_ids(vcat(collect(0:98), 999999)),
                                        content_type="application/json",
                                        chunked=chunked),
                            "{\"count\":100,\"checksum\":1004850}")
            _wf_expect_json(_wf_request(port, "POST", "/deserialization";
                                        body=_wf_deser_ids(vcat(collect(0:98), 0)),
                                        content_type="application/json",
                                        chunked=chunked),
                            "{\"count\":100,\"checksum\":4851}")
            _wf_expect_json(_wf_request(port, "POST", "/deserialization";
                                        body=_wf_deser_ids(vcat(collect(0:98), 42)),
                                        content_type="application/json",
                                        chunked=chunked),
                            "{\"count\":100,\"checksum\":4893}")
        end
    end

    @testset "multipart upload" begin
        fixture = repeat(_wf_bytes("abcd"), 1024)
        @test length(fixture) == 4096
        @test bytes2hex(sha256(fixture)) ==
              "1f91053dcf43206eb082c0962785d35d86d4f629345f8bff25be7394416db908"
        boundary = "benchmark-boundary"
        default_body = _wf_multipart(boundary, [_wf_file_part(fixture)])

        for chunked in (false, true)
            r = _wf_request(port, "POST", "/upload"; body=default_body,
                            content_type="multipart/form-data; boundary=" * boundary,
                            chunked=chunked)
            _wf_expect_json(r, _wf_upload_expected(fixture))
        end
        _wf_expect_json(_wf_request(port, "POST", "/upload"; body=default_body,
                                    content_type="multipart/form-data; boundary=" * boundary),
                        "{\"first_byte\":97,\"last_byte\":100,\"checksum\":\"1f91053dcf43206eb082c0962785d35d86d4f629345f8bff25be7394416db908\"}")

        payloads = [
            ("empty file", UInt8[]),
            ("one byte", UInt8[0xff]),
            ("unsigned edge bytes", UInt8[0x80, 0x00, 0xff]),
            ("every byte value", UInt8.(0:255)),
            ("embedded newlines", _wf_bytes("\r\nhello\r\n")),
            ("boundary-like data", _wf_bytes("prefix--benchmark-boundary-suffix")),
            ("middle byte changed", vcat(fixture[1:2047], UInt8[fixture[2048] ⊻ 0xff], fixture[2049:end])),
            ("load token 123456", let b = repeat(fixture, 64)
                b[1:30] .= _wf_bytes(repeat("123456", 5))
                b
            end),
        ]
        for (label, bytes) in payloads
            body = _wf_multipart(boundary, [_wf_file_part(bytes)])
            for chunked in (false, true)
                r = _wf_request(port, "POST", "/upload"; body=body,
                                content_type="multipart/form-data; boundary=" * boundary,
                                chunked=chunked)
                _wf_expect_json(r, _wf_upload_expected(bytes))
            end
        end

        for (label, filename) in (("sample.txt", "sample.txt"),
                                   ("another-file.dat", "another-file.dat"))
            bytes = _wf_bytes("different contents")
            body = _wf_multipart(boundary, [_wf_file_part(bytes; filename=filename,
                                                          ctype="text/plain")])
            r = _wf_request(port, "POST", "/upload"; body=body,
                            content_type="multipart/form-data; boundary=" * boundary)
            _wf_expect_json(r, _wf_upload_expected(bytes))
        end

        let bytes = _wf_bytes("no part media type")
            body = _wf_multipart(boundary, [_wf_file_part(bytes; ctype=nothing)])
            r = _wf_request(port, "POST", "/upload"; body=body,
                            content_type="multipart/form-data; boundary=" * boundary)
            _wf_expect_json(r, _wf_upload_expected(bytes))
        end

        for (bnd, header_bnd) in (("another-boundary", "another-boundary"),
                                  ("boundary:boundary", "\"boundary:boundary\""),
                                  ("x", "x"))
            bytes = _wf_bytes("boundary variation")
            body = _wf_multipart(bnd, [_wf_file_part(bytes)])
            r = _wf_request(port, "POST", "/upload"; body=body,
                            content_type="multipart/form-data; boundary=" * header_bnd)
            _wf_expect_json(r, _wf_upload_expected(bytes))
        end

        let bytes = _wf_bytes("text fields around file")
            body = _wf_multipart(boundary, [
                ("description", nothing, nothing, _wf_bytes("before")),
                _wf_file_part(bytes),
                ("note", nothing, nothing, _wf_bytes("after")),
            ])
            r = _wf_request(port, "POST", "/upload"; body=body,
                            content_type="multipart/form-data; boundary=" * boundary)
            _wf_expect_json(r, _wf_upload_expected(bytes))
        end

        invalid_bodies = [
            ("no file", _wf_multipart(boundary, Tuple{String,Union{Nothing,String},Union{Nothing,String},Vector{UInt8}}[]),
             "multipart/form-data; boundary=" * boundary),
            ("wrong field", _wf_multipart(boundary, [_wf_file_part(fixture; name="other")]),
             "multipart/form-data; boundary=" * boundary),
            ("text file field", _wf_multipart(boundary, [_wf_file_part(_wf_bytes("text"); ctype=nothing, filename=nothing)]),
             "multipart/form-data; boundary=" * boundary),
            ("text file field named file", _wf_multipart(boundary, [("file", nothing, nothing, _wf_bytes("text"))]),
             "multipart/form-data; boundary=" * boundary),
            ("one unselected", _wf_multipart(boundary, [_wf_file_part(UInt8[]; filename="")]),
             "multipart/form-data; boundary=" * boundary),
            ("two unselected", _wf_multipart(boundary, [_wf_file_part(UInt8[]; filename=""), _wf_file_part(UInt8[]; filename="")]),
             "multipart/form-data; boundary=" * boundary),
            ("empty body", UInt8[], "multipart/form-data; boundary=" * boundary),
            ("incomplete delimiter", _wf_bytes("--" * boundary * "\r\n"),
             "multipart/form-data; boundary=" * boundary),
            ("mismatched boundary", _wf_bytes("--wrong-boundary--\r\n"),
             "multipart/form-data; boundary=" * boundary),
            ("truncated headers", _wf_bytes("--" * boundary * "\r\nContent-Disposition: form-data; name=\"file\""),
             "multipart/form-data; boundary=" * boundary),
            ("missing boundary", default_body, "multipart/form-data"),
            ("empty boundary", default_body, "multipart/form-data; boundary="),
            ("quoted empty boundary", default_body, "multipart/form-data; boundary=\"\""),
            ("invalid boundary", _wf_multipart("a@b", [_wf_file_part(fixture)]),
             "multipart/form-data; boundary=a@b"),
            ("quoted invalid boundary", _wf_multipart("a@b", [_wf_file_part(fixture)]),
             "multipart/form-data; boundary=\"a@b\""),
        ]
        for (label, body, ctype) in invalid_bodies
            for chunked in (false, true)
                r = _wf_request(port, "POST", "/upload"; body=body,
                                content_type=ctype, chunked=chunked)
                _wf_expect_status(r, 400)
            end
        end

        let body = _wf_multipart(boundary, Tuple{String,Union{Nothing,String},Union{Nothing,String},Vector{UInt8}}[])
            for chunked in (false, true)
                r = _wf_request(port, "POST", "/upload?file=payload.bin";
                                body=body,
                                content_type="multipart/form-data; boundary=" * boundary,
                                chunked=chunked)
                _wf_expect_status(r, 400)
            end
        end

        accept = ["Accept" => "application/json"]
        for ctype in (nothing, "application/json", "text/plain",
                      "application/x-www-form-urlencoded", "multipart/mixed")
            for body in (default_body, _wf_bytes("{"), UInt8[])
                for chunked in (false, true)
                    r = _wf_request(port, "POST", "/upload"; body=body,
                                    content_type=ctype, headers=accept,
                                    chunked=chunked)
                    _wf_expect_status(r, 415)
                end
            end
        end

        for chunked in (false, true)
            _wf_expect_status(_wf_request(port, "POST", "/upload";
                                          body=_wf_bytes("{"),
                                          content_type="multipart/form-data; boundary=" * boundary,
                                          chunked=chunked), 400)
            _wf_expect_status(_wf_request(port, "POST", "/upload";
                                          body=_wf_multipart(boundary, Tuple{String,Union{Nothing,String},Union{Nothing,String},Vector{UInt8}}[]),
                                          content_type="multipart/form-data; boundary=" * boundary,
                                          chunked=chunked), 400)
            _wf_expect_json(_wf_request(port, "POST", "/upload"; body=default_body,
                                        content_type="multipart/form-data; boundary=" * boundary,
                                        chunked=chunked),
                            _wf_upload_expected(fixture))
            changed = copy(fixture)
            changed[2049] ⊻= 0xff
            body_changed = _wf_multipart(boundary, [_wf_file_part(changed)])
            _wf_expect_json(_wf_request(port, "POST", "/upload"; body=body_changed,
                                        content_type="multipart/form-data; boundary=" * boundary,
                                        chunked=chunked),
                            _wf_upload_expected(changed))
            _wf_expect_json(_wf_request(port, "POST", "/upload"; body=default_body,
                                        content_type="multipart/form-data; boundary=" * boundary,
                                        chunked=chunked),
                            _wf_upload_expected(fixture))
        end
    end
    return nothing
end

@testset "the-benchmarker v2 contract" begin
    @testset "server module loads" begin
        @test CiroWebFrameworks.build_router() isa Trie
    end

    base_port = 24000 + (getpid() % 15000)
    offset = 0
    for backend in (:sockets, :uring)
        if backend === :uring && !Ciro.io_uring_available()
            @test_skip true
            continue
        end
        port = base_port + offset
        offset += 1
        proc = _wf_start_server(port, backend)
        try
            _wf_wait_ready(port)
            @testset "$backend" begin
                _wf_run_contract(port)
            end
        finally
            _wf_kill_server(proc)
        end
    end
end
