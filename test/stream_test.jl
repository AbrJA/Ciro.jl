using Test
using Ciro
using Ciro.Runtime: dispatch

@testset "Streaming" begin

    @testset "Stream builders" begin
        s = stream() do w
            write(w, "x")
        end
        @test s isa Ciro.Stream
        @test s.status == 200
        @test isempty(s.headers)

        s2 = stream(; status=201, headers=["X-Test" => "1"], content_type="text/plain") do w
            write(w, "x")
        end
        @test s2.status == 201
        @test ("Content-Type" => "text/plain") in s2.headers
        @test ("X-Test" => "1") in s2.headers

        e = sse() do send
            send("hi")
        end
        @test ("Content-Type" => "text/event-stream") in e.headers
        @test ("Cache-Control" => "no-cache") in e.headers

        @test_throws ArgumentError Stream(() -> nothing; headers=["X" => "a\r\nB: b"])
        @test_throws ArgumentError Stream(() -> nothing; status=99)
        @test_throws ArgumentError stream(() -> nothing; status=600)
        @test_throws ArgumentError sse(() -> nothing; status=99)
        @test_throws ArgumentError Stream(() -> nothing; headers=["Content-Length" => "1",
                                                                   "Content-Length" => "2"])
        @test_throws ArgumentError Stream(() -> nothing; headers=["Transfer-Encoding" => "chunked"])
        buf = Vector{UInt8}(undef, 128)
        @test_throws ArgumentError Ciro.HTTP.serialize_head!(
            buf, 200, ["X" => "a\r\nB: b"], false, false)
    end

    @testset "sync executor rejects Stream" begin
        router = Trie()
        get!(router, "/s", _ -> stream() do w
            write(w, "x")
        end)
        resp = dispatch(router, SyncExecutor(), DefaultCatcher(), Request("GET", "/s"))
        @test resp.status == 500
    end

    @testset "SSE framing" begin
        io = IOBuffer()
        strm = sse() do send
            send("one"; event="tick", id="1")
            send("two\nlines"; retry=1000)
            send("")
        end
        w = Ciro.StreamWriter(b -> (write(io, b); true), () -> nothing, :open)
        strm.body(w)
        out = String(take!(io))
        @test out == "id: 1\nevent: tick\ndata: one\n\nretry: 1000\ndata: two\ndata: lines\n\ndata: \n\n"

        # Keepalive comments are written raw, not framed as data.
        io2 = IOBuffer()
        strm2 = sse() do send
            sse_comment(send, "keepalive")
        end
        w2 = Ciro.StreamWriter(b -> (write(io2, b); true), () -> nothing, :open)
        strm2.body(w2)
        @test String(take!(io2)) == ": keepalive\n\n"

        # The reusable sender buffer avoids per-event IOBuffer/String/split allocs.
        io3 = IOBuffer()
        sender = Ciro.SSESender(io3)
        emit() = sender("tick"; event="tick", id="1", retry=1000)
        emit(); emit()
        @test (@allocated emit()) <= 128

        # CR/LF/NUL cannot inject extra SSE fields or comments.
        @test_throws ArgumentError sender("x"; event="a\nb")
        @test_throws ArgumentError sender("x"; id="a\rb")
        @test_throws ArgumentError sender("x"; event="a\0b")
        @test_throws ArgumentError sse_comment(sender, "a\nb")
    end

    @testset "StreamWriter contract" begin
        sent = Vector{UInt8}[]
        closed = Ref(false)
        w = Ciro.StreamWriter(b -> (push!(sent, b); true), () -> (closed[] = true), :open)
        @test isconcretetype(typeof(w))
        println(w, "hello")
        @test !closed[]
        @test String(reduce(vcat, sent)) == "hello\n"
        close(w)
        @test closed[]
        @test !isopen(w)
        @test_throws Ciro.StreamClosedError write(w, "late")

        failing = Ciro.StreamWriter(_ -> false, () -> nothing, :open)
        @test_throws Ciro.StreamClosedError write(failing, "x")
    end

    @testset "StreamWriter IO contract (Char/byte writes)" begin
        sent = Vector{UInt8}[]
        w = Ciro.StreamWriter(b -> (push!(sent, b); true), () -> nothing, :open)
        print(w, "a")          # String write -> Ptr/UInt path
        print(w, ' ')          # Char write -> Ref/UInt path
        write(w, UInt8('!'))   # single byte
        println(w, "b")        # String + newline
        close(w)
        @test String(reduce(vcat, sent)) == "a !b\n"
    end

    @testset "worker/loop stream protocol" begin
        st = Ciro.HTTP.HTTPConn(nothing)
        outbound = Channel{Ciro.Core._OutboundMsg{typeof(st)}}(Inf)
        strm = stream() do w
            write(w, "a")
            write(w, "b")
            close(w)
        end
        task = Threads.@spawn Ciro.Core._run_stream(outbound, st, st.gen, strm, false)

        msg = take!(outbound)
        @test msg isa Ciro.Core._StreamBegin
        @test msg.stream === strm
        put!(msg.ack, true)

        msg = take!(outbound)
        @test msg isa Ciro.Core._StreamChunk && String(msg.bytes) == "a"
        put!(msg.ack, true)

        msg = take!(outbound)
        @test msg isa Ciro.Core._StreamChunk && String(msg.bytes) == "b"
        put!(msg.ack, true)

        msg = take!(outbound)
        @test msg isa Ciro.Core._StreamEnd
        @test timedwait(() -> istaskdone(task), 5.0) == :ok
    end

    @testset "client disconnect stops the worker" begin
        st = Ciro.HTTP.HTTPConn(nothing)
        outbound = Channel{Ciro.Core._Outbound}(Inf)
        strm = stream() do w
            for _ in 1:1000
                write(w, "x")
            end
        end
        task = Threads.@spawn Ciro.Core._run_stream(outbound, st, st.gen, strm, false)

        msg = take!(outbound)   # stream head
        put!(msg.ack, true)
        msg = take!(outbound)   # first chunk
        @test msg isa Ciro.Core._StreamChunk
        close(msg.ack)          # peer went away: next flush fails

        @test timedwait(() -> istaskdone(task), 5.0) == :ok
    end

    @testset "worker/loop stream HEAD flag" begin
        st = Ciro.HTTP.HTTPConn(nothing)
        st.stream_head = false
        outbound = Channel{Ciro.Core._Outbound}(Inf)
        ran = Ref(false)
        strm = stream() do w
            ran[] = true
            write(w, "x")
        end
        task = Threads.@spawn Ciro.Core._run_stream(outbound, st, st.gen, strm, true)
        msg = take!(outbound)
        @test msg isa Ciro.Core._StreamBegin
        put!(msg.ack, true)
        msg2 = take!(outbound)
        @test msg2 isa Ciro.Core._StreamEnd
        @test timedwait(() -> istaskdone(task), 5.0) == :ok
        @test !ran[]
    end

    @testset "worker/loop stream closed outbound" begin
        st = Ciro.HTTP.HTTPConn(nothing)
        outbound = Channel{Ciro.Core._Outbound}(1)
        close(outbound)
        strm = stream() do w
            write(w, "x")
        end
        @test Ciro.Core._run_stream(outbound, st, st.gen, strm, false) === nothing
    end

    @testset "chunk framing helpers" begin
        buf = Vector{UInt8}(undef, 64)
        n = Ciro.HTTP.serialize_chunk!(buf, Vector{UInt8}("hello"))
        @test String(buf[1:n]) == "5\r\nhello\r\n"
        n = Ciro.HTTP.serialize_chunk!(buf, Vector{UInt8}(repeat("x", 255)))
        @test startswith(String(buf[1:n]), "ff\r\n")
        n = Ciro.HTTP.serialize_last_chunk!(buf)
        @test String(buf[1:n]) == "0\r\n\r\n"
        n = Ciro.HTTP.serialize_head!(buf, 200, Pair{String,String}[], true, false)
        head = String(buf[1:n])
        @test startswith(head, "HTTP/1.1 200 OK\r\n")
        @test occursin("Transfer-Encoding: chunked", head)
        @test endswith(head, "\r\n\r\n")

        # close=true replaces a user Connection header, matching serialize_response!.
        headers = ["Connection" => "keep-alive", "X-Test" => "1"]
        n = Ciro.HTTP.serialize_head!(buf, 200, headers, true, true)
        head = String(buf[1:n])
        @test count("Connection: close", head) == 1
        @test !occursin("keep-alive", head)
        @test occursin("X-Test: 1", head)

        # 205 streaming heads never carry content or chunked framing.
        n = Ciro.HTTP.serialize_head!(buf, 205, Pair{String,String}[], true, false)
        head = String(buf[1:n])
        @test startswith(head, "HTTP/1.1 205 Reset Content\r\n")
        @test occursin("Content-Length: 0\r\n", head)
        @test !occursin("Transfer-Encoding", head)
        @test endswith(head, "\r\n\r\n")
        n = Ciro.HTTP.serialize_head!(buf, 205, ["Content-Length" => "0"], false, false)
        head = String(buf[1:n])
        @test count("Content-Length", head) == 1
        @test_throws ArgumentError Ciro.HTTP.serialize_head!(
            buf, 205, ["Content-Length" => "5"], false, false)
    end
end
