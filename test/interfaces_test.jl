using Test
using Ciro
using Ciro.Backend: IOUringBackend
using PicoHTTPParser

const _status = Ciro.Interface.status

mutable struct CatcherLogger <: AbstractLogger
    messages :: Vector{Tuple{Severity,String}}
end
CatcherLogger() = CatcherLogger(Tuple{Severity,String}[])
Ciro.Interface.log!(l::CatcherLogger, level::Severity, msg::String) =
    (push!(l.messages, (level, msg)); nothing)

struct ThrowingLogger <: AbstractLogger end
Ciro.Interface.log!(::ThrowingLogger, ::Severity, ::String) = error("logger down")

@testset "Interface" begin

    @testset "Methods" begin
        @test Methods.from_string("GET") == Methods.GET
        @test Methods.from_string("POST") == Methods.POST
        @test Methods.from_string("PUT") == Methods.PUT
        @test Methods.from_string("DELETE") == Methods.DELETE
        @test Methods.from_string("PATCH") == Methods.PATCH
        @test Methods.from_string("HEAD") == Methods.HEAD
        @test Methods.from_string("OPTIONS") == Methods.OPTIONS
        @test Methods.from_string("INVALID") == Methods.UNKNOWN
        @test Methods.from_string("") == Methods.UNKNOWN
        # Only the exact method token counts; shared prefixes are unknown.
        for bad in ("GEX", "GE", "PUTX", "POSX", "POSTX", "HEAX", "HEADX",
                    "PATC", "PATCHX", "DELET", "DELETEX", "OPTION", "OPTIONSX", "get")
            @test Methods.from_string(bad) == Methods.UNKNOWN
        end

        @test Methods.to_string(Methods.GET) == "GET"
        @test Methods.to_string(Methods.POST) == "POST"
        @test Methods.to_string(Methods.UNKNOWN) == "UNKNOWN"
    end

    @testset "Response builders" begin
        r = text("hello")
        @test r.status == 200
        @test String(r.body) == "hello"
        @test any(p -> p.first == "Content-Type" && contains(p.second, "text/plain"), r.headers)
        @test_throws ArgumentError Response(99, (), "")
        @test_throws ArgumentError Response(600, (), "")
        @test_throws ArgumentError text("x"; status=99)
        @test_throws ArgumentError fail(600)
        @test Response(100, (), "").status == 100
        @test Response(599, (), "").status == 599

        r = text("error"; status=500)
        @test r.status == 500

        r = html("<h1>Hi</h1>")
        @test r.status == 200
        @test any(p -> contains(p.second, "text/html"), r.headers)

        r = json("""{"ok":true}""")
        @test r.status == 200
        @test any(p -> contains(p.second, "application/json"), r.headers)
        @test String(r.body) == """{"ok":true}"""

        r = json("""{"ok":true}"""; status=201)
        @test r.status == 201

        r = json("raw", value -> """{"encoded":true}""")
        @test String(r.body) == """{"encoded":true}"""
        @test any(p -> contains(p.second, "application/json"), r.headers)

        err = try
            json_body(nothing)
            nothing
        catch e
            e
        end
        @test err isa ErrorException
        @test occursin("JSON", err.msg)

        r = redirect("/login")
        @test r.status == 302
        @test any(p -> p.first == "Location" && p.second == "/login", r.headers)

        r = redirect("/new"; status=301)
        @test r.status == 301

        r = fail(404, "Not Found")
        @test r.status == 404
        @test String(r.body) == "Not Found"

        r = fail(500)
        @test r.status == 500
        @test isempty(r.body)

        # Builders accept any AbstractString and preserve it.
        sub = SubString("hello world", 1, 5)
        @test text(sub).body === sub
        @test html(sub).body === sub
        @test fail(400, sub).body === sub
        @test redirect(sub).headers == ("Location" => sub,)

        # Header values follow RFC 9110 field-value bytes: HTAB is allowed,
        # other control characters/DEL are rejected.
        @test Response(200, ("X-Tab" => "a\tb",), "").status == 200
        for bad in ("a\x00b", "a\x01b", "a\nb", "a\rb", "a\x1fb", "a\x7fb")
            @test_throws ArgumentError Response(200, ("X-Bad" => bad,), "")
        end
    end

    @testset "Response header utilities" begin
        r = Response(200, ["Content-Type" => "text/plain", "X-Custom" => "val"], "")
        @test hasheader(r, "Content-Type")
        @test !hasheader(r, "X-Missing")
        @test header(r, "X-Custom") == "val"
        @test header(r, "X-Missing", "default") == "default"
    end

    @testset "Status lines" begin
        @test _status(200) == "HTTP/1.1 200 OK\r\n"
        @test _status(404) == "HTTP/1.1 404 Not Found\r\n"
        @test _status(500) == "HTTP/1.1 500 Internal Server Error\r\n"
        @test _status(201) == "HTTP/1.1 201 Created\r\n"
        @test _status(204) == "HTTP/1.1 204 No Content\r\n"
        @test contains(_status(418), "HTTP/1.1 418")
    end

    @testset "Request header access" begin
        raw = Vector{UInt8}("GET /test HTTP/1.1\r\nHost: localhost\r\nX-Custom: hello\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        @test header(req, "Host") == "localhost"
        @test header(req, "X-Custom") == "hello"
        @test header(req, "Missing", "nope") == "nope"
    end

    @testset "Path/query utilities" begin
        raw = Vector{UInt8}("GET /path?foo=bar&baz=1 HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        @test path(req) == "/path"
        @test query(req) == "foo=bar&baz=1"

        raw2 = Vector{UInt8}("GET /noquery HTTP/1.1\r\nHost: x\r\n\r\n")
        req2 = PicoHTTPParser.parse_request(raw2)
        @test path(req2) == "/noquery"
        @test query(req2) == ""
    end

    @testset "NullLogger" begin
        logger = NullLogger()
        log!(logger, Info, "test")
        log!(logger, Error, "error")
    end

    @testset "DefaultCatcher" begin
        catcher = DefaultCatcher()
        resp = intercept(catcher, ErrorException("secret internal info"), nothing)
        @test resp.status == 500
        @test !contains(String(resp.body), "secret internal info")
        @test String(resp.body) == "Internal Server Error"
    end

    @testset "RequestContext construction" begin
        raw = Vector{UInt8}("GET /hello?x=1 HTTP/1.1\r\nHost: localhost\r\nX-Foo: bar\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)

        ctx = RequestContext(req)
        @test isempty(ctx.params)
        @test ctx.request isa Request
        @test ctx.request.target == "/hello?x=1"

        params = [:id => "42", :name => "Julia"]
        ctx2 = RequestContext(req, params)
        @test length(ctx2.params) == 2
    end

    @testset "RequestContext param access" begin
        raw = Vector{UInt8}("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        ctx = RequestContext(req, [:id => "99", :score => "3.14", :tag => "hello"])

        @test param(ctx, :id) == "99"
        @test param(ctx, :missing) == ""
        @test param(ctx, :missing, "default") == "default"

        @test param(ctx, Int, :id) == 99
        @test param(ctx, Int, :score) === nothing
        @test param(ctx, Int, :missing) === nothing

        @test param(ctx, Float64, :score) == 3.14
    end

    @testset "RequestContext request utility forwarding" begin
        raw = Vector{UInt8}("GET /path?a=1&b=2 HTTP/1.1\r\nHost: x\r\nX-Key: val\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        ctx = RequestContext(req)

        @test header(ctx, "X-Key") == "val"
        @test header(ctx, "Missing", "def") == "def"
        @test hasheader(ctx, "Host")
        @test !hasheader(ctx, "Ghost")
        @test path(ctx) == "/path"
        @test query(ctx) == "a=1&b=2"
        qp = query_params(ctx)
        @test qp["a"] == "1"
        @test qp["b"] == "2"
    end

    @testset "Body utilities" begin
        let
            raw_local = Vector{UInt8}("POST /data HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 13\r\n\r\n{\"key\":\"val\"}")
            req_local = PicoHTTPParser.parse_request(raw_local)
            @test body(req_local) == "{\"key\":\"val\"}"
            @test raw_body(req_local) == Vector{UInt8}("{\"key\":\"val\"}")
            @test content_type(req_local) == "application/json"
        end
    end

    @testset "Query params - edge cases" begin
        raw = Vector{UInt8}("GET /p?flag&k=v HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        qp = query_params(req)
        @test qp["flag"] == ""
        @test qp["k"] == "v"

        raw2 = Vector{UInt8}("GET /p? HTTP/1.1\r\nHost: x\r\n\r\n")
        req2 = PicoHTTPParser.parse_request(raw2)
        @test query_params(req2) == Dict{String,String}()
    end

    @testset "Methods - bitmask operations" begin
        @test Methods.bitmask(Methods.GET) == 0x01
        @test Methods.bitmask(Methods.POST) == 0x02
        @test Methods.bitmask(Methods.PUT) == 0x04
        @test Methods.bitmask(Methods.DELETE) == 0x08
        @test Methods.bitmask(Methods.UNKNOWN) == 0x00
        @test Methods.bitmask(UInt8(8)) == 0x00
        @test Methods.bitmask(UInt8(255)) == 0x00

        mask = Methods.bitmask(Methods.GET) | Methods.bitmask(Methods.POST)
        hdr = Methods.allow_header(mask)
        @test contains(hdr, "GET")
        @test contains(hdr, "POST")
        @test !contains(hdr, "DELETE")
    end

    @testset "Methods - to_string edge cases" begin
        @test Methods.to_string(UInt8(99)) == "UNKNOWN"
        @test Methods.to_string(Methods.PUT) == "PUT"
        @test Methods.to_string(Methods.DELETE) == "DELETE"
        @test Methods.to_string(Methods.PATCH) == "PATCH"
        @test Methods.to_string(Methods.HEAD) == "HEAD"
        @test Methods.to_string(Methods.OPTIONS) == "OPTIONS"
    end

    @testset "Status lines - all codes" begin
        @test _status(302) == "HTTP/1.1 302 Found\r\n"
        @test _status(301) == "HTTP/1.1 301 Moved Permanently\r\n"
        @test _status(304) == "HTTP/1.1 304 Not Modified\r\n"
        @test _status(400) == "HTTP/1.1 400 Bad Request\r\n"
        @test _status(401) == "HTTP/1.1 401 Unauthorized\r\n"
        @test _status(403) == "HTTP/1.1 403 Forbidden\r\n"
        @test _status(405) == "HTTP/1.1 405 Method Not Allowed\r\n"
        @test _status(408) == "HTTP/1.1 408 Request Timeout\r\n"
        @test _status(413) == "HTTP/1.1 413 Content Too Large\r\n"
        @test _status(422) == "HTTP/1.1 422 Unprocessable Entity\r\n"
        @test _status(429) == "HTTP/1.1 429 Too Many Requests\r\n"
        @test _status(502) == "HTTP/1.1 502 Bad Gateway\r\n"
        @test _status(503) == "HTTP/1.1 503 Service Unavailable\r\n"
        @test contains(_status(999), "HTTP/1.1 999")
        @test contains(_status(0), "HTTP/1.1 0")
    end

    @testset "RouteResult constructors" begin
        r = RouteResult()
        @test r.handler === nothing
        @test isempty(r.params)
        @test r.allowed == 0x00
        @test not_found(r)
        @test !matched(r)
        @test !method_not_allowed(r)

        r2 = RouteResult(UInt8(0x03))
        @test r2.handler === nothing
        @test r2.allowed == 0x03
        @test method_not_allowed(r2)
        @test !matched(r2)
        @test !not_found(r2)

        handler = ctx -> text("ok")
        r3 = RouteResult(handler, Pair{Symbol,String}[])
        @test matched(r3)
        @test !not_found(r3)
        @test !method_not_allowed(r3)
    end

    @testset "Severity levels" begin
        @test Severity === Base.CoreLogging.LogLevel
        @test Debug === Base.CoreLogging.Debug
        @test Info === Base.CoreLogging.Info
        @test Warn === Base.CoreLogging.Warn
        @test Error === Base.CoreLogging.Error
        @test Fatal.level == 3000
    end

    @testset "Response with binary body" begin
        body_bytes = UInt8[0x89, 0x50, 0x4E, 0x47]
        r = Response(200, ["Content-Type" => "image/png"], body_bytes)
        @test r.status == 200
        @test r.body == body_bytes
    end

    @testset "json with byte vector body" begin
        data = Vector{UInt8}("{\"a\":1}")
        r = json(data; status=201)
        @test r.status == 201
        @test r.body == data
        @test any(p -> contains(p.second, "application/json"), r.headers)
    end

    @testset "Case-insensitive header matching" begin
        raw = Vector{UInt8}("GET / HTTP/1.1\r\nhost: example.com\r\ncontent-type: text/plain\r\nX-Custom-Header: value\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)

        @test header(req, "Host") == "example.com"
        @test header(req, "host") == "example.com"
        @test header(req, "HOST") == "example.com"
        @test header(req, "Content-Type") == "text/plain"
        @test header(req, "content-type") == "text/plain"
        @test header(req, "X-Custom-Header") == "value"
        @test header(req, "x-custom-header") == "value"

        @test hasheader(req, "Host")
        @test hasheader(req, "HOST")
        @test hasheader(req, "host")
        @test !hasheader(req, "X-Missing")
    end

    @testset "body() single allocation (no redundant copy)" begin
        # body() should return String without double-copying
        raw = Vector{UInt8}("POST /x HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello")
        req = PicoHTTPParser.parse_request(raw)
        b1 = body(req)
        b2 = body(req)
        @test b1 == b2 == "hello"
        @test b1 isa String
        # raw_body returns a copy as Vector{UInt8}
        rb = raw_body(req)
        @test rb == Vector{UInt8}("hello")
        @test rb isa Vector{UInt8}
    end

    @testset "Methods - all methods covered" begin
        @test Methods.from_string("OPTIONS") == Methods.OPTIONS
        @test Methods.from_string("PATCH")   == Methods.PATCH
        # Round-trip: to_string ∘ from_string = identity for known methods
        for (s, m) in [("GET", Methods.GET), ("POST", Methods.POST),
                       ("PUT", Methods.PUT), ("DELETE", Methods.DELETE),
                       ("PATCH", Methods.PATCH), ("HEAD", Methods.HEAD),
                       ("OPTIONS", Methods.OPTIONS)]
            @test Methods.from_string(s) == m
            @test Methods.to_string(m) == s
        end
    end

    @testset "Methods - allow_header all methods" begin
        full_mask = reduce(|, Methods.bitmask(m) for m in UInt8(1):UInt8(7))
        hdr = Methods.allow_header(full_mask)
        @test contains(hdr, "GET")
        @test contains(hdr, "POST")
        @test contains(hdr, "PUT")
        @test contains(hdr, "DELETE")
        @test contains(hdr, "PATCH")
        @test contains(hdr, "HEAD")
        @test contains(hdr, "OPTIONS")
        @test Methods.allow_header(0x00) == ""
    end

    @testset "Severity ordering" begin
        @test Debug.level < Info.level < Warn.level < Error.level < Fatal.level
    end

    @testset "Logger severity all levels" begin
        logger = NullLogger()
        for level in [Debug, Info, Warn, Error, Fatal]
            log!(logger, level, "test")
        end
    end

    @testset "DefaultCatcher - all exception types" begin
        catcher = DefaultCatcher()
        # Must return 500 regardless of exception type
        @test intercept(catcher, ArgumentError("arg"), nothing).status == 500
        @test intercept(catcher, BoundsError(), nothing).status == 500
        @test intercept(catcher, DivideError(), nothing).status == 500
        # Body must NOT contain exception message (OWASP)
        resp = intercept(catcher, ErrorException("secret token: xyz123"), nothing)
        @test !contains(String(resp.body), "xyz123")

        # Optional error logging through the catcher's logger.
        logger = CatcherLogger()
        logging_catcher = DefaultCatcher(logger)
        req = Request("GET", "/boom\"x")
        resp = intercept(logging_catcher, ErrorException("secret token: xyz123"), req)
        @test resp.status == 500
        @test !contains(String(resp.body), "xyz123")
        @test length(logger.messages) == 1
        level, msg = logger.messages[1]
        @test level == Error
        @test occursin("Ciro handler error on GET /boom\\\"x", msg)
        @test occursin("secret token: xyz123", msg)

        # Server wires its logger into the default catcher automatically.
        router = Trie()
        slogger = CatcherLogger()
        server = Server(; router, logger=slogger)
        @test server.catcher isa DefaultCatcher{CatcherLogger}
        @test intercept(server.catcher, ErrorException("boom"), req).status == 500
        @test length(slogger.messages) == 1

        # A logger failure must not escape the catcher: still answer 500.
        @test intercept(DefaultCatcher(ThrowingLogger()), ErrorException("boom"), req).status == 500
    end

    @testset "query_params - various edge cases" begin
        # Key without value (flag param)
        raw = Vector{UInt8}("GET /p?verbose HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        qp = query_params(req)
        @test qp["verbose"] == ""

        raw2 = Vector{UInt8}("GET /p?a=1&b=2&c=3 HTTP/1.1\r\nHost: x\r\n\r\n")
        req2 = PicoHTTPParser.parse_request(raw2)
        qp2 = query_params(req2)
        @test qp2["a"] == "1"
        @test qp2["b"] == "2"
        @test qp2["c"] == "3"

        # URL-encoded values passed through as-is (no decoding in core)
        raw3 = Vector{UInt8}("GET /p?q=hello%20world HTTP/1.1\r\nHost: x\r\n\r\n")
        req3 = PicoHTTPParser.parse_request(raw3)
        qp3 = query_params(req3)
        @test haskey(qp3, "q")
    end

    @testset "RouteResult predicates" begin
        r404 = RouteResult()
        @test not_found(r404)
        @test !matched(r404)
        @test !method_not_allowed(r404)

        r405 = RouteResult(0x03)  # GET + POST allowed
        @test method_not_allowed(r405)
        @test !matched(r405)
        @test !not_found(r405)

        rOk = RouteResult(ctx -> text("ok"), Pair{Symbol,String}[])
        @test matched(rOk)
        @test !not_found(rOk)
        @test !method_not_allowed(rOk)
    end

    @testset "Response builders keep body/header types" begin
        @test text("hello").body isa String
        @test html("<p>x</p>").body isa String
        @test json("{}").body isa String
        @test json(UInt8[0x7b, 0x7d]).body isa Vector{UInt8}
        @test redirect("/x").body isa String
        @test fail(500).body isa String
        @test fail(400, "bad").body isa String
        @test text("hello").headers isa Tuple
        @test text("hello").headers == ("Content-Type" => "text/plain; charset=utf-8",)
    end

    @testset "Response constructor keeps types" begin
        r = Response(200, ["X" => "Y"], "hello")
        @test r.body === "hello"
        @test r.body isa String
        @test r.status == 200

        sub = SubString("prefix-body", 8, 11)
        rsub = Response(200, ("X" => "Y",), sub)
        @test rsub.body === sub
        @test rsub.headers == ("X" => "Y",)

        r2 = Response(204, Pair{String,String}[], "")
        @test isempty(r2.body)
    end

    @testset "Response header lookup is case-insensitive" begin
        r = text("ok")
        @test header(r, "content-type") == "text/plain; charset=utf-8"
        @test header(r, "CONTENT-TYPE") == "text/plain; charset=utf-8"
        @test hasheader(r, "content-type")
        @test header(r, "x-missing", "d") == "d"
        @test !hasheader(r, "x-missing")
    end

    @testset "Response rejects invalid framing headers" begin
        @test_throws ArgumentError Response(200,
            [("Content-Length" => "1"), ("content-length" => "1")], "a")
        @test_throws ArgumentError Response(200, ("Transfer-Encoding" => "chunked",), "a")
        @test_throws ArgumentError with_header(Response(200, ("Content-Length" => "1",), "a"),
                                               "Content-Length" => "2")
    end

    @testset "with_header" begin
        base = text("hi")
        tagged = with_header(base, "X-Test" => "1")
        @test tagged isa Response
        @test tagged !== base
        @test header(tagged, "X-Test") == "1"
        @test header(tagged, "Content-Type") == "text/plain; charset=utf-8"
        @test tagged.body === base.body
        @test length(base.headers) == 1
        @test header(base, "X-Test") == ""

        vec = Response(200, ["A" => "1"], "b")
        vec2 = with_header(vec, "B" => "2")
        @test vec2.headers isa Vector{Pair{String,String}}
        @test header(vec2, "B") == "2"
        @test length(vec.headers) == 1

        @test_throws ArgumentError with_header(base, "Bad\nName" => "x")
        @test_throws ArgumentError with_header(base, "X" => "bad\nvalue")
    end

    @testset "Methods - from_string disambiguation" begin
        # Ensure similar-length methods don't collide
        @test Methods.from_string("GET") != Methods.from_string("PUT")
        @test Methods.from_string("POST") != Methods.from_string("HEAD")
        @test Methods.from_string("PATCH") != Methods.from_string("DELETE")

        @test Methods.from_string("G") == Methods.UNKNOWN
        @test Methods.from_string("P") == Methods.UNKNOWN
        @test Methods.from_string("GETS") == Methods.UNKNOWN
        @test Methods.from_string("POSTS") == Methods.UNKNOWN
    end

    @testset "Methods - allow_header formatting" begin
        @test Methods.allow_header(Methods.bitmask(Methods.GET)) == "GET"
        # Multiple methods preserved in order
        mask = Methods.bitmask(Methods.GET) | Methods.bitmask(Methods.POST) | Methods.bitmask(Methods.DELETE)
        hdr = Methods.allow_header(mask)
        @test contains(hdr, "GET")
        @test contains(hdr, "POST")
        @test contains(hdr, "DELETE")
        @test Methods.allow_header(0x00) == ""
    end

    @testset "Status line coverage" begin
        @test _status(301) == "HTTP/1.1 301 Moved Permanently\r\n"
        @test _status(302) == "HTTP/1.1 302 Found\r\n"
        @test _status(304) == "HTTP/1.1 304 Not Modified\r\n"
        @test _status(400) == "HTTP/1.1 400 Bad Request\r\n"
        @test _status(401) == "HTTP/1.1 401 Unauthorized\r\n"
        @test _status(403) == "HTTP/1.1 403 Forbidden\r\n"
        @test _status(405) == "HTTP/1.1 405 Method Not Allowed\r\n"
        @test _status(408) == "HTTP/1.1 408 Request Timeout\r\n"
        @test _status(413) == "HTTP/1.1 413 Content Too Large\r\n"
        @test _status(422) == "HTTP/1.1 422 Unprocessable Entity\r\n"
        @test _status(429) == "HTTP/1.1 429 Too Many Requests\r\n"
        @test _status(502) == "HTTP/1.1 502 Bad Gateway\r\n"
        @test _status(503) == "HTTP/1.1 503 Service Unavailable\r\n"
        @test contains(_status(0), "HTTP/1.1 0")
        @test contains(_status(999), "HTTP/1.1 999")
    end

    @testset "Header case insensitivity" begin
        raw = Vector{UInt8}("GET / HTTP/1.1\r\ncontent-type: text/html\r\nX-CUSTOM: val\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        @test header(req, "Content-Type") == "text/html"
        @test header(req, "CONTENT-TYPE") == "text/html"
        @test header(req, "x-custom") == "val"
        @test header(req, "X-Custom") == "val"
        @test hasheader(req, "Content-Type")
        @test hasheader(req, "x-custom")
    end

    @testset "Param with various types" begin
        raw = Vector{UInt8}("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        ctx = RequestContext(req, [:val => "3.14", :neg => "-42", :empty => ""])

        @test param(ctx, Float64, :val) == 3.14
        @test param(ctx, Float64, :neg) == -42.0
        @test param(ctx, Float64, :empty) === nothing

        @test param(ctx, Int, :neg) == -42
        @test param(ctx, Int, :empty) === nothing
    end

    @testset "IOUringBackend construction" begin
        backend = IOUringBackend()
        @test backend.queue_depth == 4096
        @test backend.nworkers == Threads.nthreads()

        backend2 = IOUringBackend(; queue_depth=2048, nworkers=2)
        @test backend2.queue_depth == 2048
        @test backend2.nworkers == 2
    end
end
