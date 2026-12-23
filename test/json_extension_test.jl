using Test
using Ciro
using JSON
using Ciro.HTTP: HTTPConn, _build_request, parse_request_head!, head_length

struct JSONPayload
    key::String
end

@testset "JSON.jl extension" begin
    @testset "json serialization" begin
        r = json((ok = true, n = 1))
        @test r.status == 200
        @test any(p -> p.first == "Content-Type" && contains(p.second, "application/json"),
                  r.headers)
        doc = JSON.parse(String(r.body))
        @test doc["ok"] == true
        @test doc["n"] == 1

        r2 = json([1, 2, 3]; status=201)
        @test r2.status == 201
        @test JSON.parse(String(r2.body)) == [1, 2, 3]

        raw = json("""{"raw":true}""")
        @test String(raw.body) == """{"raw":true}"""

        encoded = json("text", JSON.json)
        @test String(encoded.body) == "\"text\""
    end

    @testset "json_body with a real request view" begin
        payload = "{\"key\":\"val\"}"
        raw = Vector{UInt8}(
            "POST /json HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n" *
            "Content-Length: $(length(payload))\r\n\r\n" * payload)
        st = HTTPConn(nothing)
        append!(st.rbuf, raw)
        st.rlen = length(raw)
        parse_request_head!(st.hbuf, st.rbuf) === :done || error("parse failed")
        st.header_len = head_length(st.hbuf)
        st.body_need = length(payload)
        req = _build_request(st)
        @test req.body isa SubArray
        ctx = RequestContext(req)
        @test raw_body(ctx) == Vector{UInt8}(payload)
        @test json_body(ctx)["key"] == "val"
        @test json_body(ctx, JSONPayload) == JSONPayload("val")

        bad = RequestContext(Request("POST", "/json"; body=Vector{UInt8}("{bad")))
        @test_throws Exception json_body(bad)
    end
end
