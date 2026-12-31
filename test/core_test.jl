using Test
using Ciro
using PicoHTTPParser
using Sockets

struct CustomString <: AbstractString
    data::String
end
Base.ncodeunits(s::CustomString) = ncodeunits(s.data)
Base.codeunit(s::CustomString, i::Integer) = codeunit(s.data, i)

@testset "Core" begin

    @testset "Response serialization" begin
        buf = Vector{UInt8}(undef, 4096)

        resp = text("Hello")
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test startswith(output, "HTTP/1.1 200 OK\r\n")
        @test contains(output, "Content-Type: text/plain; charset=utf-8\r\n")
        @test contains(output, "Content-Length: 5\r\n")
        @test endswith(output, "\r\n\r\nHello")

        resp = fail(404, "Not Found")
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test startswith(output, "HTTP/1.1 404 Not Found\r\n")
        @test contains(output, "Content-Length: 9\r\n")

        resp = Response(204, Pair{String,String}[], UInt8[])
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test startswith(output, "HTTP/1.1 204 No Content\r\n")
        @test !contains(output, "Content-Length")

        resp = Response(200, [
            "Content-Type" => "text/html",
            "X-Custom" => "value",
            "Cache-Control" => "no-cache",
        ], Vector{UInt8}("<h1>Hi</h1>"))
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test contains(output, "X-Custom: value\r\n")
        @test contains(output, "Cache-Control: no-cache\r\n")
        @test endswith(output, "<h1>Hi</h1>")

        # Explicit Content-Length (should not add duplicate)
        resp = Response(200, ["Content-Length" => "3"], Vector{UInt8}("abc"))
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test count("Content-Length", output) == 1

        # Content-Length must be digits and match the body for normal responses.
        @test_throws ArgumentError Response(200, ("Content-Length" => "abc",), "hi")
        @test_throws ArgumentError Response(200, ("Content-Length" => "-1",), "hi")
        resp = Response(200, ("Content-Length" => "5",), "hi")
        @test_throws ArgumentError Ciro.Core.serialize_response!(buf, resp)
        resp = Response(205, ("Content-Length" => "5",), "ignored")
        @test_throws ArgumentError Ciro.Core.serialize_response!(buf, resp)

        # A Response whose mutable headers were changed after construction is
        # re-validated at serialization (prevents CRLF injection at the wire).
        mutated = Pair{String,String}["Content-Type" => "text/plain"]
        resp_mut = Response(200, mutated, "hi")
        push!(mutated, "X-Bad" => "a\r\nInjected: 1")
        @test_throws ArgumentError Ciro.Core.serialize_response!(buf, resp_mut)

        # Buffer auto-resize for large response
        big_body = repeat("x", 100_000)
        resp = text(big_body)
        small_buf = Vector{UInt8}(undef, 64)
        n = Ciro.Core.serialize_response!(small_buf, resp)
        @test n > 100_000
        @test length(small_buf) >= n

        # String and view bodies: Content-Length is byte length.
        resp = text("héllo")
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test contains(output, "Content-Length: 6\r\n")
        @test endswith(output, "\r\n\r\nhéllo")

        sub = SubString("prefix-body", 8, 11)
        resp = Response(200, ("X" => "Y",), sub)
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test endswith(output, "\r\n\r\nbody")

        # Non-contiguous views and generic AbstractString bodies use safe fallbacks.
        bytes = Vector{UInt8}(codeunits("abcdef"))
        resp = Response(200, Pair{String,String}[], view(bytes, 1:2:6))
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test contains(output, "Content-Length: 3\r\n")
        @test endswith(output, "\r\n\r\nace")

        resp = Response(200, Pair{String,String}[], CustomString("héllo"))
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test contains(output, "Content-Length: 6\r\n")
        @test endswith(output, "\r\n\r\nhéllo")

        # close=true emits one Connection: close, replacing a user Connection header.
        resp = Response(200, ("Connection" => "keep-alive", "X" => "1"), "ok")
        n = Ciro.Core.serialize_response!(buf, resp; close = true)
        output = String(copy(buf[1:n]))
        @test count("Connection: close", output) == 1
        @test !contains(output, "keep-alive")

        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test contains(output, "Connection: keep-alive\r\n")
        @test !contains(output, "Connection: close")

        n = Ciro.Core.serialize_response!(buf, resp; keepalive=true)
        output = String(copy(buf[1:n]))
        @test count("Connection: keep-alive", output) == 1
        resp2 = Response(200, (), "ok")
        n = Ciro.Core.serialize_response!(buf, resp2; keepalive=true)
        output = String(copy(buf[1:n]))
        @test contains(output, "Connection: keep-alive\r\n")
    end

    @testset "Server construction" begin
        router = Trie()
        get!(router, "/", req -> text("hi"))

        server = Server(; router)
        @test server.config.host == "0.0.0.0"
        @test server.config.port == 8080
        @test server.config.backlog == 8192
        @test server.config.max_body_size == 1_048_576
        @test server.logger isa NullLogger
        @test server.catcher isa DefaultCatcher
        @test server.executor isa SyncExecutor
        @test server.runtime.running[] == false
        @test !isrunning(server)
        @test server_status(server) == (running = false, connections = 0,
                                       pending = 0, shed = 0, max_connections = 1024)
        @test server.on_start === nothing && server.on_stop === nothing
        @test_throws ArgumentError Server(; router, on_start=1)
        @test_throws ArgumentError Server(; router, on_stop="not callable")
        hooked = Server(; router, on_start = _ -> nothing, on_stop = _ -> nothing)
        @test hooked.on_start isa Function && hooked.on_stop isa Function

        server2 = Server(; router, port=3000, host="127.0.0.1", max_body_size=5_000_000)
        @test server2.config.port == 3000
        @test server2.config.host == "127.0.0.1"
        @test server2.config.max_body_size == 5_000_000
    end

    @testset "Custom executor" begin
        struct TestExecutor <: AbstractExecutor end
        Ciro.Interface.execute!(::TestExecutor, endpoint, ctx::RequestContext) =
            text("executed:$(endpoint.metadata)")

        router = Trie()
        get!(router, "/run", Endpoint(_ -> text("handler"); metadata=:custom))
        server = Server(; router, executor=TestExecutor())
        raw = Vector{UInt8}("GET /run HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        response = Ciro.Core._dispatch(server, req)

        @test response.status == 200
        @test String(response.body) == "executed:custom"
    end

    @testset "Dispatch logic" begin
        router = Trie()
        get!(router, "/ok", req -> text("200"))
        get!(router, "/error", req -> error("boom"))
        get!(router, "/bad-return", req -> 42)  # non-Response return

        server = Server(; router, port=19998)

        raw = Vector{UInt8}("GET /ok HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        resp = Ciro.Core._dispatch(server, req)
        @test resp.status == 200
        @test String(resp.body) == "200"

        raw2 = Vector{UInt8}("GET /missing HTTP/1.1\r\nHost: x\r\n\r\n")
        req2 = PicoHTTPParser.parse_request(raw2)
        resp2 = Ciro.Core._dispatch(server, req2)
        @test resp2.status == 404

        raw3 = Vector{UInt8}("GET /error HTTP/1.1\r\nHost: x\r\n\r\n")
        req3 = PicoHTTPParser.parse_request(raw3)
        resp3 = Ciro.Core._dispatch(server, req3)
        @test resp3.status == 500
        @test !contains(String(resp3.body), "boom")

        # Non-Response returns get text() wrapped
        raw4 = Vector{UInt8}("GET /bad-return HTTP/1.1\r\nHost: x\r\n\r\n")
        req4 = PicoHTTPParser.parse_request(raw4)
        resp4 = Ciro.Core._dispatch(server, req4)
        @test resp4.status == 200
        @test String(resp4.body) == "42"

        raw5 = Vector{UInt8}("POST /ok HTTP/1.1\r\nHost: x\r\n\r\n")
        req5 = PicoHTTPParser.parse_request(raw5)
        resp5 = Ciro.Core._dispatch(server, req5)
        @test resp5.status == 405
        @test contains(header(resp5, "Allow"), "GET")
    end

    @testset "Query string stripped from routing" begin
        router = Trie()
        get!(router, "/search", req -> text("found"))

        server = Server(; router, port=19997)

        raw = Vector{UInt8}("GET /search?q=test&page=1 HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        resp = Ciro.Core._dispatch(server, req)
        @test resp.status == 200
        @test String(resp.body) == "found"
    end

    @testset "Connection close detection" begin
        # Connection: close header should trigger close
        raw_close = Vector{UInt8}("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        req_close = PicoHTTPParser.parse_request(raw_close)
        @test Ciro.HTTP.wants_close(req_close) == true

        # No Connection header → keep alive
        raw_keep = Vector{UInt8}("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        req_keep = PicoHTTPParser.parse_request(raw_keep)
        @test Ciro.HTTP.wants_close(req_keep) == false

        # HTTP/1.0 defaults to close
        raw_10 = Vector{UInt8}("GET / HTTP/1.0\r\nHost: x\r\n\r\n")
        req_10 = PicoHTTPParser.parse_request(raw_10)
        @test Ciro.HTTP.wants_close(req_10) == true

        # HTTP/1.0 with keep-alive token stays open
        raw_10_keep = Vector{UInt8}("GET / HTTP/1.0\r\nHost: x\r\nConnection: Keep-Alive\r\n\r\n")
        req_10_keep = PicoHTTPParser.parse_request(raw_10_keep)
        @test Ciro.HTTP.wants_close(req_10_keep) == false

        # Comma-separated tokens are parsed correctly
        raw_tokens = Vector{UInt8}("GET / HTTP/1.1\r\nHost: x\r\nConnection: upgrade, close\r\n\r\n")
        req_tokens = PicoHTTPParser.parse_request(raw_tokens)
        @test Ciro.HTTP.wants_close(req_tokens) == true

        # nothing request → close
        @test Ciro.HTTP.wants_close(nothing) == true
    end

    @testset "Serialization - large response" begin
        buf = Vector{UInt8}(undef, 64)
        big_body = repeat("A", 200_000)
        resp = text(big_body)
        n = Ciro.Core.serialize_response!(buf, resp)
        @test n > 200_000
        @test length(buf) >= n
        output = String(copy(buf[1:n]))
        @test endswith(output, big_body)
    end

    @testset "Serialization - empty headers" begin
        buf = Vector{UInt8}(undef, 4096)
        resp = Response(204, Pair{String,String}[], UInt8[])
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test startswith(output, "HTTP/1.1 204")
        @test !contains(output, "Content-Length")
        @test endswith(output, "\r\n\r\n")
    end

    @testset "Serialization - no-content statuses and HEAD" begin
        buf = Vector{UInt8}(undef, 4096)

        # 204/304 carry no Content-Length or body (RFC 9110 §8.6).
        for code in (204, 304)
            resp = Response(code, (), "ignored")
            n = Ciro.Core.serialize_response!(buf, resp)
            output = String(copy(buf[1:n]))
            @test !contains(output, "Content-Length")
            @test endswith(output, "\r\n\r\n")
            @test !contains(output, "ignored")
        end

        # 1xx/204 drop even a user-supplied Content-Length.
        resp = Response(204, ("Content-Length" => "5",), "ignored")
        n = Ciro.Core.serialize_response!(buf, resp)
        @test !contains(String(copy(buf[1:n])), "Content-Length")

        # 205 has no body; Content-Length: 0 is allowed.
        resp = Response(205, (), "ignored")
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test contains(output, "Content-Length: 0\r\n")
        @test endswith(output, "\r\n\r\n")

        # HEAD suppresses the body but still frames headers with the length.
        resp = text("hello")
        n = Ciro.Core.serialize_response!(buf, resp; head = true)
        output = String(copy(buf[1:n]))
        @test contains(output, "Content-Length: 5\r\n")
        @test endswith(output, "\r\n\r\n")
        @test !contains(output, "hello")
    end

    @testset "Serialization - many headers" begin
        buf = Vector{UInt8}(undef, 4096)
        headers = ["H$i" => "value$i" for i in 1:20]
        resp = Response(200, headers, Vector{UInt8}("body"))
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test contains(output, "H1: value1")
        @test contains(output, "H20: value20")
        @test endswith(output, "body")
    end

    @testset "Dispatch with route params" begin
        router = Trie()
        get!(router, "/users/:id::Int", ctx -> json("""{"id":$(param(ctx, Int, :id))}"""))

        server = Server(; router, port=19995)

        raw = Vector{UInt8}("GET /users/42 HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        resp = Ciro.Core._dispatch(server, req)
        @test resp.status == 200
        @test String(resp.body) == """{"id":42}"""
    end

    @testset "Custom catcher" begin
        struct TestCatcher <: AbstractCatcher end
        Ciro.Interface.intercept(::TestCatcher, err::Exception, _) =
            json("""{"error":"$(typeof(err))"}"""; status=503)

        router = Trie()
        get!(router, "/crash", ctx -> error("oops"))

        server = Server(; router, catcher=TestCatcher(), port=19994)

        raw = Vector{UInt8}("GET /crash HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        resp = Ciro.Core._dispatch(server, req)
        @test resp.status == 503
        @test contains(String(resp.body), "ErrorException")
    end

    @testset "HTTP Date header format" begin
        buf = Vector{UInt8}(undef, 4096)
        resp = text("hello")
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        # Date header must be present and follow RFC 5322 HTTP-date format:
        # e.g.  Date: Fri, 30 May 2026 12:00:00 GMT
        @test contains(output, "Date: ")
        m = match(r"Date: (\w+, \d{2} \w+ \d{4} \d{2}:\d{2}:\d{2} GMT)", output)
        @test m !== nothing
    end

    @testset "Date header not duplicated" begin
        buf = Vector{UInt8}(undef, 4096)
        resp = Response(200, ["Date" => "Thu, 01 Jan 2026 00:00:00 GMT"], "hi")
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test count("Date:", output) == 1
    end

    @testset "_http_date caching" begin
        # Two consecutive calls in the same second must return the same object
        d1 = Ciro.Core._http_date()
        d2 = Ciro.Core._http_date()
        @test d1 == d2
        @test d1 isa String
        # Format check: 29 chars minimum: "Mon, 01 Jan 2000 00:00:00 GMT"
        @test length(d1) >= 29
        @test endswith(d1, " GMT")
    end

    @testset "Dispatch - PATCH and OPTIONS" begin
        router = Trie()
        patch!(router,   "/r", ctx -> text("patched"))
        options!(router, "/r", ctx -> text("options"))
        server = Server(; router, port=19993)

        raw_patch = Vector{UInt8}("PATCH /r HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw_patch)
        resp = Ciro.Core._dispatch(server, req)
        @test resp.status == 200
        @test String(resp.body) == "patched"

        raw_opts = Vector{UInt8}("OPTIONS /r HTTP/1.1\r\nHost: x\r\n\r\n")
        req2 = PicoHTTPParser.parse_request(raw_opts)
        resp2 = Ciro.Core._dispatch(server, req2)
        @test resp2.status == 200
        @test String(resp2.body) == "options"
    end

    @testset "Async executor worker cap" begin
        # Sync executors may use every thread.
        @test Ciro.Core._effective_nworkers(SyncExecutor(), 8, 8) == 8
        # An async executor must leave a thread free for handlers.
        @test Ciro.Core._effective_nworkers(AsyncExecutor(), 8, 8) == 7
        @test Ciro.Core._effective_nworkers(AsyncExecutor(), 8, 16) == 8
        @test Ciro.Core._effective_nworkers(AsyncExecutor(), 1, 1) == 1
        @test Ciro.Core._effective_nworkers(AsyncExecutor(), 1, 2) == 1
    end

    @testset "Server stop! flag" begin
        router = Trie()
        server = Server(; router, port=19992)
        @test server.runtime.running[] == false
        stop!(server)
        @test server.runtime.running[] == false  # stop! sets it false; start! sets it true
    end

    @testset "Dispatch - HEAD auto-generated" begin
        router = Trie()
        get!(router, "/page", ctx -> text("content"))
        server = Server(; router, port=19991)

        raw_head = Vector{UInt8}("HEAD /page HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw_head)
        resp = Ciro.Core._dispatch(server, req)
        @test resp.status == 200
        @test isempty(resp.body)
    end

    @testset "Dispatch - body exceeds max_body_size" begin
        router = Trie()
        post!(router, "/upload", ctx -> text("ok"))
        server = Server(; router, port=19990, max_body_size=10)

        # Body-size enforcement lives in _handle_read, not _dispatch; this only
        # verifies the 413 response builder used there.
        resp_413 = fail(413, "Content Too Large")
        @test resp_413.status == 413
        @test String(resp_413.body) == "Content Too Large"
    end

    @testset "wants_close - case insensitive" begin
        raw = Vector{UInt8}("GET / HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        @test Ciro.HTTP.wants_close(req) == true

        raw2 = Vector{UInt8}("GET / HTTP/1.1\r\nHost: x\r\nConnection: Close\r\n\r\n")
        req2 = PicoHTTPParser.parse_request(raw2)
        @test Ciro.HTTP.wants_close(req2) == true

        raw3 = Vector{UInt8}("GET / HTTP/1.1\r\nHost: x\r\nConnection: keep-alive\r\n\r\n")
        req3 = PicoHTTPParser.parse_request(raw3)
        @test Ciro.HTTP.wants_close(req3) == false
    end

    @testset "Serialization - json bytes body" begin
        buf = Vector{UInt8}(undef, 4096)
        data = Vector{UInt8}("{\"key\":\"value\"}")
        resp = json(data)
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test contains(output, "application/json")
        @test endswith(output, "{\"key\":\"value\"}")
    end

    @testset "Serialization - redirect response" begin
        buf = Vector{UInt8}(undef, 4096)
        resp = redirect("/new-location")
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test startswith(output, "HTTP/1.1 302 Found\r\n")
        @test contains(output, "Location: /new-location\r\n")
        @test contains(output, "Content-Length: 0\r\n")
    end

    @testset "Serialization - custom status codes" begin
        buf = Vector{UInt8}(undef, 4096)
        resp = Response(201, ["Content-Type" => "text/plain"], "created")
        n = Ciro.Core.serialize_response!(buf, resp)
        output = String(copy(buf[1:n]))
        @test startswith(output, "HTTP/1.1 201 Created\r\n")

        # Unknown status (falls back to generic)
        resp2 = Response(418, Pair{String,String}[], "teapot")
        n2 = Ciro.Core.serialize_response!(buf, resp2)
        output2 = String(copy(buf[1:n2]))
        @test contains(output2, "HTTP/1.1 418")
    end

    @testset "Dispatch - wildcard routes" begin
        router = Trie()
        get!(router, "/static/*", ctx -> text("static: $(path(ctx))"))

        server = Server(; router, port=19989)

        raw = Vector{UInt8}("GET /static/js/app.js HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        resp = Ciro.Core._dispatch(server, req)
        @test resp.status == 200
    end

    @testset "Backend selection (:auto)" begin
        router = Trie()
        @test Server(; router).config.backend === :auto
        @test Server(; router, backend=:sockets).config.backend === :sockets
        @test_throws ArgumentError Server(; router, backend=:bogus)
        @test Ciro.Core._resolve_backend(:sockets) === :sockets
        expected = Ciro.Backend.io_uring_available() ? :uring : :sockets
        @test Ciro.Core._resolve_backend(:auto) === expected
        @test io_uring_available() === (Sys.islinux() && Ciro.Backend._LIB_AVAILABLE[])
        if Sys.islinux() && Ciro.Backend._LIB_AVAILABLE[]
            @test Ciro.Core._resolve_backend(:uring) === :uring
        else
            @test_throws ErrorException Ciro.Core._resolve_backend(:uring)
        end
        @test Ciro.Core._resolve_listen_addr("127.0.0.1") == Sockets.IPv4("127.0.0.1")
        @test Ciro.Core._resolve_listen_addr("localhost") isa Sockets.IPAddr

        server = Server(; router, port=19991, backend=:sockets)
        @test_throws ArgumentError start!(server; nworkers=-1)
        @test_throws ArgumentError start!(server; queue_depth=0)
        @test_throws ArgumentError Server(; router, max_headers=0)
        @test_throws ArgumentError Server(; router, stream_timeout_ms=-1)
        @test_throws ArgumentError Server(; router, write_timeout_ms=-1)
        @test Server(; router, max_headers=128).config.max_headers == 128
        @test Server(; router, stream_timeout_ms=500).config.stream_timeout_ms == 500
        @test Server(; router, write_timeout_ms=0).config.write_timeout_ms == 0
        @test Server(; router).config.write_timeout_ms == 30_000
        @test length(Ciro.HTTP.HTTPConn(nothing; max_headers=128).hbuf.raw) == 128
        server.runtime.running[] = true
        @test_throws ArgumentError start!(server)
        server.runtime.running[] = false
    end

    @testset "Host validation" begin
        for ok in ("example.com", "example.com:8080", "127.0.0.1:80", "[::1]",
                   "[2001:db8::1]:443", "xn--bcher-kva.example", "a%20b")
            @test Ciro.HTTP._valid_host_value(ok)
        end
        for bad in ("", "a b", "a@b", "a/b", "a:b:c", "[::1", "[::1]x", "host:",
                    "host:abc", ":80", "a\nb")
            @test !Ciro.HTTP._valid_host_value(bad)
        end

        req = Request("GET", "/"; headers=[
            "Connection" => "keep-alive", "Connection" => "close"])
        @test Ciro.HTTP.wants_close(req)
        req2 = Request("GET", "/"; headers=[
            "Connection" => "keep-alive", "Connection" => "upgrade"])
        @test !Ciro.HTTP.wants_close(req2)
    end

    @testset "Transfer-Encoding classification" begin
        @test Ciro.HTTP._classify_transfer_encoding("chunked") == 0
        @test Ciro.HTTP._classify_transfer_encoding("Chunked") == 0
        @test Ciro.HTTP._classify_transfer_encoding("chunked;q=1") == 0
        @test Ciro.HTTP._classify_transfer_encoding("gzip, chunked") == 501
        @test Ciro.HTTP._classify_transfer_encoding("chunked, gzip") == 400
        @test Ciro.HTTP._classify_transfer_encoding("gzip") == 400
        @test Ciro.HTTP._classify_transfer_encoding("chunked, chunked") == 400
        @test Ciro.HTTP._classify_transfer_encoding("") == 400
        @test Ciro.HTTP._classify_transfer_encoding(",") == 400
    end

    @testset "Dispatch - unknown method and asterisk target" begin
        router = Trie()
        get!(router, "/test", ctx -> text("ok"))

        server = Server(; router, port=19988)

        for method in ("TRACE", "FOO", "CONNECT")
            target = method == "CONNECT" ? "example.com:443" : "/test"
            raw = Vector{UInt8}("$method $target HTTP/1.1\r\nHost: x\r\n\r\n")
            req = PicoHTTPParser.parse_request(raw)
            resp = Ciro.Core._dispatch(server, req)
            @test resp.status == 501
        end

        raw = Vector{UInt8}("OPTIONS * HTTP/1.1\r\nHost: x\r\n\r\n")
        resp = Ciro.Core._dispatch(server, PicoHTTPParser.parse_request(raw))
        @test resp.status == 200
        @test contains(header(resp, "Allow"), "GET")

        raw = Vector{UInt8}("GET * HTTP/1.1\r\nHost: x\r\n\r\n")
        resp = Ciro.Core._dispatch(server, PicoHTTPParser.parse_request(raw))
        @test resp.status == 400
    end

    @testset "Multiple serial dispatches" begin
        router = Trie()
        counter = Ref(0)
        get!(router, "/count", ctx -> (counter[] += 1; text("$(counter[])")))

        server = Server(; router, port=19987)

        for i in 1:10
            raw = Vector{UInt8}("GET /count HTTP/1.1\r\nHost: x\r\n\r\n")
            req = PicoHTTPParser.parse_request(raw)
            resp = Ciro.Core._dispatch(server, req)
            @test resp.status == 200
            @test String(resp.body) == "$i"
        end
    end

    @testset "Dispatch with query string preservation" begin
        router = Trie()
        get!(router, "/api", ctx -> begin
            qp = query_params(ctx)
            json("{\"count\":$(length(qp))}")
        end)

        server = Server(; router, port=19986)

        raw = Vector{UInt8}("GET /api?a=1&b=2&c=3 HTTP/1.1\r\nHost: x\r\n\r\n")
        req = PicoHTTPParser.parse_request(raw)
        resp = Ciro.Core._dispatch(server, req)
        @test resp.status == 200
        @test String(resp.body) == "{\"count\":3}"
    end

    @testset "Custom logger integration" begin
        messages = String[]
        # Not `TestLogger`: `Test` exports that name and defining it errors on LTS.
        struct CustomLogger <: AbstractLogger end
        Ciro.Interface.log!(::CustomLogger, level::Severity, msg::String) =
            push!(messages, "[$level] $msg")

        router = Trie()
        server = Server(; router, logger=CustomLogger(), port=19985)
        @test server.logger isa CustomLogger
    end

    @testset "Server with all custom params" begin
        router = Trie()
        server = Server(;
            router,
            host="127.0.0.1",
            port=9999,
            backlog=256,
            max_body_size=512,
            shutdown_timeout=1.0,
        )
        @test server.config.host == "127.0.0.1"
        @test server.config.port == 9999
        @test server.config.backlog == 256
        @test server.config.max_body_size == 512
        @test server.config.shutdown_timeout == 1.0
    end

    @testset "zero-copy request construction (allocation budget)" begin
        raw = Vector{UInt8}("GET /users/42 HTTP/1.1\r\nHost: x\r\nAccept: */*\r\n\r\n")
        st = Ciro.HTTP.HTTPConn(nothing)
        append!(st.rbuf, raw)
        st.rlen = length(raw)
        @test Ciro.HTTP.parse_request_head!(st.hbuf, st.rbuf) === :done
        st.header_len = Ciro.HTTP.head_length(st.hbuf)

        Ciro.HTTP._build_request(st)   # warmup
        @test (@allocated Ciro.HTTP._build_request(st)) < 800

        req = Ciro.HTTP._build_request(st)
        @test req.path == "/users/42"
        @test header(req, "Host") == "x"
        @test isempty(body(req))
    end

    @testset "HTTP date cache publication" begin
        date_re = r"^[A-Z][a-z]{2}, \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}:\d{2} GMT$"
        @test occursin(date_re, Ciro.HTTP._http_date())
        tasks = [Threads.@spawn begin
                     ok = true
                     for _ in 1:200
                         s = Ciro.HTTP._http_date()
                         ok &= occursin(date_re, s)
                     end
                     ok
                 end for _ in 1:4]
        @test all(fetch, tasks)
    end

    @testset "uring reply queue is bounded and closes on drain" begin
        router = Trie()
        sync_server = Server(; router)
        @test Ciro.Core._reply_channel_capacity(sync_server, 2) == 64
        async_server = Server(; router, executor=AsyncExecutor(; max_pending=10))
        @test Ciro.Core._reply_channel_capacity(async_server, 4) == 10 + 4 + 64

        fake_engine = Ciro.Backend.Engine(Ptr{Cvoid}(0), 0)
        io = Ciro.Core.UringIO(async_server, fake_engine; reply_capacity=2)
        @test Ciro.Core._drain_done(io) == true
        @test !isopen(io.replies)
    end

    @testset "uring enables TCP_NODELAY lazily for keep-alive" begin
        if Sys.islinux() && Ciro.Backend._LIB_AVAILABLE[]
            router = Trie()
            server = Server(; router)
            engine = Ciro.Backend.Engine(Ptr{Cvoid}(0), 0)
            io = Ciro.Core.UringIO(server, engine; reply_capacity=2)
            conn = Ciro.Backend.create_connection()
            fd = ccall(:socket, Cint, (Cint, Cint, Cint), 2, 1, 0)
            @test fd >= 0
            st = Ciro.HTTP.HTTPConn(conn)
            entry = Ciro.Core.ConnEntry(Cint(fd), true, nothing, false)
            io.entries[conn.ptr] = entry
            val = Ref{Cint}(0)
            len = Ref{UInt32}(4)
            @test ccall(:getsockopt, Cint,
                        (Cint, Cint, Cint, Ref{Cint}, Ref{UInt32}),
                        fd, 6, 1, val, len) == 0
            @test val[] == 0

            Ciro.Core.io_keepalive!(io, st)
            @test entry.nodelay
            len[] = 4
            @test ccall(:getsockopt, Cint,
                        (Cint, Cint, Cint, Ref{Cint}, Ref{UInt32}),
                        fd, 6, 1, val, len) == 0
            @test val[] != 0
            Ciro.Core.io_keepalive!(io, st)  # idempotent

            ccall(:close, Cint, (Cint,), fd)
            Ciro.Backend.free_connection!(conn)
        end
    end

    @testset "uring engine teardown finalizes active connections" begin
        if Sys.islinux() && Ciro.Backend._LIB_AVAILABLE[]
            router = Trie()
            server = Server(; router)
            engine = Ciro.Backend.init_engine(0)
            @test engine !== nothing
            io = Ciro.Core.UringIO(server, engine; reply_capacity=2)
            conn = Ciro.Backend.create_connection()
            fd = ccall(:open, Cint, (Cstring, Cint), "/dev/null", 0)
            @test fd >= 0
            st = Ciro.HTTP.HTTPConn(conn)
            io.states[conn.ptr] = st
            io.entries[conn.ptr] = Ciro.Core.ConnEntry(Cint(fd), true, nothing, false)
            Threads.atomic_add!(server.runtime.conn_count, 1)
            io.accept_conn = Ciro.Backend.create_connection()

            Ciro.Core._close_uring_io!(io, engine)
            @test engine.ptr == C_NULL
            @test isempty(io.states)
            @test isempty(io.entries)
            @test isempty(io.conn_pool.pool)
            @test io.accept_conn === nothing
            @test server.runtime.conn_count[] == 0
            # The connection fd was closed (F_GETFD returns -1/EBADF).
            @test ccall(:fcntl, Cint, (Cint, Cint), Cint(fd), Cint(1)) == -1
        end
    end
end
