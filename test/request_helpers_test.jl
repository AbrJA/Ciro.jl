using Test
using Ciro

@testset "Request helpers" begin
    @testset "percent_decode" begin
        @test percent_decode("hello%20world") == "hello world"
        @test percent_decode("a+b") == "a+b"
        @test percent_decode("a+b"; plus=true) == "a b"
        @test percent_decode("%2F%3F%26%3D") == "/?&="
        @test percent_decode("%C3%A9") == "é"
        @test percent_decode("plain") == "plain"
        @test_throws ArgumentError percent_decode("%2")
        @test_throws ArgumentError percent_decode("%GG")
        @test_throws ArgumentError percent_decode("abc%")
    end

    @testset "query_pairs and query_params" begin
        @test isempty(query_pairs(""))
        @test query_pairs("a=1&a=2") == ["a" => "1", "a" => "2"]
        @test query_pairs("flag") == ["flag" => ""]
        @test query_pairs("a=hello+world&b=%C3%A9") == ["a" => "hello world", "b" => "é"]
        @test query_pairs("=v&k=") == ["" => "v", "k" => ""]
        @test query_pairs("a=1&&b=2") == ["a" => "1", "b" => "2"]

        req = Request("GET", "/p?a=1&a=2&q=hello%20world")
        @test query_pairs(req) == ["a" => "1", "a" => "2", "q" => "hello world"]
        @test query_pairs(RequestContext(req)) == query_pairs(req)
        qp = query_params(req)
        @test qp["a"] == "2"
        @test qp["q"] == "hello world"
        @test_throws ArgumentError query_pairs("x=%ZZ")
    end

    @testset "parse_content_type" begin
        media, params = parse_content_type("Application/JSON; Charset=utf-8")
        @test media == "application/json"
        @test params == ["charset" => "utf-8"]

        media, params = parse_content_type("multipart/form-data; boundary=\"abc def\"")
        @test media == "multipart/form-data"
        @test params == ["boundary" => "abc def"]

        media, params = parse_content_type("text/plain")
        @test media == "text/plain"
        @test isempty(params)

        media, params = parse_content_type("")
        @test media == ""
        @test isempty(params)

        # Semicolons inside quoted parameter values do not split parameters.
        media, params = parse_content_type(
            "application/json; profile=\"a;b\"; charset=\"utf-8\"")
        @test media == "application/json"
        @test params == ["profile" => "a;b", "charset" => "utf-8"]

        # Quoted strings unescape backslash escapes.
        media, params = parse_content_type("text/plain; note=\"a\\\"b\"")
        @test media == "text/plain"
        @test params == ["note" => "a\"b"]

        media, params = parse_content_type("multipart/form-data; boundary=\"\"")
        @test params == ["boundary" => ""]

        media, params = parse_content_type(" application/json ; charset = utf-8 ")
        @test media == "application/json"
        @test params == ["charset" => "utf-8"]

        media, params = parse_content_type("text/plain; flag")
        @test params == ["flag" => ""]
    end

    @testset "parse_urlencoded" begin
        @test parse_urlencoded("a=1&b=hello+world") == ["a" => "1", "b" => "hello world"]
        @test parse_urlencoded(Vector{UInt8}("x=%C3%A9")) == ["x" => "é"]
        req = Request("POST", "/form";
                      headers=["Content-Type" => "application/x-www-form-urlencoded"],
                      body=Vector{UInt8}("k=v%20w&k=2"))
        @test parse_urlencoded(RequestContext(req)) == ["k" => "v w", "k" => "2"]
    end

    @testset "owned headers" begin
        req = Request("GET", "/"; headers=["X-A" => "1", "X-B" => "2"])
        hs = headers(req)
        @test hs == ["X-A" => "1", "X-B" => "2"]
        @test all(p -> p.first isa String && p.second isa String, hs)
        @test headers(RequestContext(req)) == hs
        resp = with_header(text("ok"), "X-Test" => "v")
        rh = headers(resp)
        @test ("X-Test" => "v") in rh
        @test all(p -> p.first isa String && p.second isa String, rh)
    end

    @testset "cookies and with_cookie" begin
        req = Request("GET", "/";
                      headers=["Cookie" => "a=1; b=hello world",
                               "cookie" => "c=3; empty="])
        @test cookies(req) == ["a" => "1", "b" => "hello world", "c" => "3", "empty" => ""]
        @test cookie(req, "b") == "hello world"
        @test cookie(req, "missing") == ""
        @test cookie(req, "missing", "fallback") == "fallback"
        @test cookie(RequestContext(req), "a") == "1"

        resp = with_cookie(text("ok"), "session", "abc";
                           path="/app", domain="example.com", max_age=3600,
                           secure=true, http_only=true, same_site="Lax")
        value = header(resp, "Set-Cookie")
        @test value == "session=abc; Path=/app; Domain=example.com; Max-Age=3600; Secure; HttpOnly; SameSite=Lax"
        resp2 = with_cookie(resp, "second", "2")
        @test length([p for p in resp2.headers if p.first == "Set-Cookie"]) == 2
        @test_throws ArgumentError with_cookie(text("ok"), "bad", "v\r\nX: y")
        @test header(with_cookie(text("ok"), "k", "v"; path=nothing), "Set-Cookie") == "k=v"

        # DQUOTE-wrapped cookie values are unquoted when parsing.
        quoted = Request("GET", "/"; headers=["Cookie" => "q=\"v\"; empty=\"\"; plain=x"])
        @test cookies(quoted) == ["q" => "v", "empty" => "", "plain" => "x"]

        # Invalid Set-Cookie names/values/attributes are rejected instead of
        # injecting extra attributes or malformed headers.
        for (cname, cval) in (("", "v"), ("bad name", "v"), ("a;b", "v"),
                              ("ok", "a;b"), ("ok", "a b"), ("ok", "a,b"),
                              ("ok", "a\"b"), ("ok", "a\\b"), ("ok", "a\nb"))
            @test_throws ArgumentError with_cookie(text("ok"), cname, cval)
        end
        @test_throws ArgumentError with_cookie(text("ok"), "k", "v"; path="/a;b")
        @test_throws ArgumentError with_cookie(text("ok"), "k", "v"; domain="a;b")
        @test_throws ArgumentError with_cookie(text("ok"), "k", "v"; same_site="Lax;HttpOnly")
        @test header(with_cookie(text("ok"), "k", "a-b_c.d~e"), "Set-Cookie") == "k=a-b_c.d~e; Path=/"
    end

    @testset "Multipart parsing" begin
        boundary = "----ciroBoundary"
        function mp(parts...)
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

        @testset "binary, duplicates, empty file" begin
            binary = UInt8[0x00, 0xff, 0x0d, 0x0a, 0x20, 0x0d, 0x0a]
            body = mp(("field", nothing, nothing, Vector{UInt8}("value")),
                      ("file", "a.bin", "application/octet-stream", binary),
                      ("file", "", "application/octet-stream", UInt8[]),
                      ("field", nothing, nothing, Vector{UInt8}("second")))
            form = parse_multipart(boundary, body)
            @test form.boundary == boundary
            @test length(form) == 4
            @test form[1].name == "field"
            @test form[1].filename === nothing
            @test form[1].content_type == "text/plain"
            @test form[1].data == Vector{UInt8}("value")
            @test form[2].filename == "a.bin"
            @test form[2].content_type == "application/octet-stream"
            @test form[2].data == binary
            @test form[3].filename === nothing
            @test isempty(form[3].data)
            @test length(multipart_parts(form, "file")) == 2
            @test form["field"].data == Vector{UInt8}("value")
            @test haskey(form, "file")
            @test !haskey(form, "missing")
            @test get(form, "missing") === nothing
            @test get(form, "missing", :default) === :default
            @test_throws KeyError form["missing"]
            @test collect(form) == form.parts
        end

        @testset "binary-safe content and boundary-like data" begin
            data = Vector{UInt8}("  leading and trailing \r\n\r\n--$(boundary)X still data\n")
            body = mp(("f", "x.txt", "text/plain", data))
            form = parse_multipart(boundary, body)
            @test form[1].data == data
        end

        @testset "preamble and epilogue" begin
            body = vcat(Vector{UInt8}("preamble\r\n"),
                        mp(("a", nothing, nothing, Vector{UInt8}("1"))),
                        Vector{UInt8}("epilogue"))
            form = parse_multipart(boundary, body)
            @test length(form) == 1 && form[1].data == Vector{UInt8}("1")
        end

        @testset "context and string overloads" begin
            body = mp(("a", nothing, nothing, Vector{UInt8}("1")))
            req = Request("POST", "/upload";
                          headers=["Content-Type" => "multipart/form-data; boundary=$(boundary)"],
                          body=body)
            @test parse_multipart(req).parts[1].name == "a"
            @test parse_multipart(RequestContext(req)).parts[1].name == "a"
            @test multipart_parts(req)[1].data == Vector{UInt8}("1")
            @test multipart_parts(RequestContext(req))[1].data == Vector{UInt8}("1")
            @test parse_multipart(boundary, String(copy(body))).parts[1].name == "a"
        end

        @testset "malformed inputs" begin
            @test_throws ArgumentError parse_multipart("a@b", mp(("a", nothing, nothing, UInt8[])))
            @test_throws ArgumentError parse_multipart("", mp(("a", nothing, nothing, UInt8[])))
            @test_throws ArgumentError parse_multipart(repeat("a", 71), mp(("a", nothing, nothing, UInt8[])))
            @test_throws ArgumentError parse_multipart("bad ", mp(("a", nothing, nothing, UInt8[])))
            @test_throws ArgumentError parse_multipart(boundary, Vector{UInt8}("no boundary"))
            @test_throws ArgumentError parse_multipart(boundary,
                Vector{UInt8}("--$(boundary)\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nx"))
            @test_throws ArgumentError parse_multipart(boundary,
                Vector{UInt8}("--$(boundary)\r\nContent-Disposition: form-data; name=\"a\"\r\nx\r\n--$(boundary)--\r\n"))
            @test_throws ArgumentError parse_multipart(boundary,
                Vector{UInt8}("--$(boundary)\r\nContent-Type: text/plain\r\n\r\nx\r\n--$(boundary)--\r\n"))
            @test_throws ArgumentError parse_multipart(boundary,
                Vector{UInt8}("--$(boundary)\r\nContent-Disposition: form-data\r\n\r\nx\r\n--$(boundary)--\r\n"))
            @test_throws ArgumentError parse_multipart(boundary,
                Vector{UInt8}("--other\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nx\r\n--other--\r\n"))
            @test_throws ArgumentError parse_multipart(boundary,
                Vector{UInt8}("--$(boundary)\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nx\r\n--$(boundary)-"))

            req = Request("POST", "/upload"; headers=["Content-Type" => "text/plain"],
                          body=Vector{UInt8}("x"))
            @test_throws ArgumentError parse_multipart(req)
            req2 = Request("POST", "/upload";
                           headers=["Content-Type" => "multipart/form-data"],
                           body=Vector{UInt8}("x"))
            @test_throws ArgumentError parse_multipart(req2)
            req3 = Request("POST", "/upload"; body=Vector{UInt8}("x"))
            @test_throws ArgumentError parse_multipart(req3)
        end

        @testset "limits" begin
            body = mp(("a", nothing, nothing, Vector{UInt8}("1234")),
                      ("b", nothing, nothing, Vector{UInt8}("5678")))
            @test_throws ArgumentError parse_multipart(boundary, body; max_parts=1)
            @test_throws ArgumentError parse_multipart(boundary, body; max_part_size=3)
            form = parse_multipart(boundary, body; max_parts=2, max_part_size=4)
            @test length(form) == 2
        end

        @testset "quoted boundary and escaped filename" begin
            body = mp(("f", "a\"b.txt", "text/plain", Vector{UInt8}("x")))
            req = Request("POST", "/upload";
                          headers=["Content-Type" => "multipart/form-data; boundary=\"$(boundary)\""],
                          body=body)
            form = parse_multipart(req)
            @test form[1].filename == "a\"b.txt"
        end
    end
end
