using Test
using Ciro

mutable struct CountingWriter <: IO
    inner :: IOBuffer
    calls :: Int
end

CountingWriter() = CountingWriter(IOBuffer(), 0)

function Base.unsafe_write(w::CountingWriter, p::Ptr{UInt8}, n::UInt)
    w.calls += 1
    return Base.unsafe_write(w.inner, p, n)
end

@testset "Telemetry" begin

    @testset "NullTelemetry is inert" begin
        t = NullTelemetry()
        @test telemetry_active(t) == false
        @test telemetry_capture_path(t) == false
        @test telemetry_request!(t, Methods.GET, "/x", UInt8(1)) === nothing
        @test telemetry_response!(t, Methods.GET, "/x", 200, 1, 0.0) === nothing
        @test telemetry_read!(t, 1) === nothing
        @test telemetry_exception!(t) === nothing
        @test telemetry_connection!(t, 1) === nothing
        @test telemetry_pending!(t, 1) === nothing
        @test telemetry_shed!(t) === nothing
    end

    @testset "ServerMetrics counters" begin
        m = ServerMetrics()
        @test telemetry_active(m) == true
        @test telemetry_capture_path(m) == false

        telemetry_request!(m, Methods.GET, "/a", UInt8(1))
        telemetry_request!(m, Methods.POST, "/b", UInt8(1))
        telemetry_read!(m, 120)
        telemetry_response!(m, Methods.GET, "/a", 204, 10, 0.001)
        telemetry_response!(m, Methods.POST, "/b", 404, 20, 0.002)
        telemetry_response!(m, Methods.POST, "/b", 500, 30, 0.003)
        telemetry_exception!(m)
        telemetry_connection!(m, 1)
        telemetry_connection!(m, 1)
        telemetry_connection!(m, -1)
        telemetry_pending!(m, 1)
        telemetry_shed!(m)

        s = metrics_snapshot(m)
        @test s.requests == 2
        @test s.responses == 3
        @test s.status_1xx == 0 && s.status_2xx == 1 && s.status_3xx == 0
        @test s.status_4xx == 1 && s.status_5xx == 1
        @test s.exceptions == 1
        @test s.bytes_in == 120 && s.bytes_out == 60
        @test s.active_connections == 1
        @test s.pending == 1
        @test s.shed == 1
    end

    @testset "AccessLog format" begin
        buf = IOBuffer()
        log = AccessLog(buf)
        @test telemetry_active(log) == true
        @test telemetry_capture_path(log) == true

        telemetry_response!(log, Methods.GET, "/hello?x=1", 200, 123, 0.001234)
        out = String(take!(buf))
        @test occursin("\"GET /hello?x=1\" 200 123 1.234ms", out)

        telemetry_response!(log, Methods.UNKNOWN, "", 400, 9, 0.0)
        @test occursin("\"UNKNOWN \" 400 9 0.0ms", String(take!(buf)))
    end

    @testset "AccessLog escapes request targets" begin
        buf = IOBuffer()
        log = AccessLog(buf)
        telemetry_response!(log, Methods.GET, "/a\"b\\c\nd\te\x7f", 200, 1, 0.0)
        out = String(take!(buf))
        @test count(==('\n'), out) == 1
        @test occursin("\"GET /a\\\"b\\\\c\\x0Ad\\x09e\\x7F\" 200", out)

        telemetry_response!(log, Methods.GET, "/café", 200, 1, 0.0)
        out = String(take!(buf))
        @test occursin("\"GET /caf\\xC3\\xA9\" 200", out)
        @test count(==('\n'), out) == 1
    end

    @testset "AccessLog serializes concurrent writers" begin
        buf = IOBuffer()
        log = AccessLog(buf)
        tasks = [Threads.@spawn begin
                     for _ in 1:50
                         telemetry_response!(log, Methods.GET, "/x", 200, 1, 0.0)
                     end
                 end for _ in 1:4]
        foreach(wait, tasks)
        @test count(==('\n'), String(take!(buf))) == 200
    end

    @testset "AccessLog writes each line in one call" begin
        out = CountingWriter()
        log = AccessLog(out)
        for i in 1:10
            telemetry_response!(log, Methods.POST, "/item/$i", 201, i, 0.001)
        end
        @test out.calls == 10
        text = String(take!(out.inner))
        @test count(==('\n'), text) == 10
        @test all(occursin("\"POST /item/$i\" 201 $i 1.0ms\n", text) for i in 1:10)
    end

    @testset "catcher wrapper counts and delegates" begin
        m = ServerMetrics()
        c = Ciro.Interface._TelemetryCatcher(DefaultCatcher(), m)
        resp = intercept(c, ErrorException("boom"), nothing)
        @test resp.status == 500
        @test metrics_snapshot(m).exceptions == 1
    end

    @testset "ServerMetrics aggregates thread shards" begin
        m = ServerMetrics()
        n = 50
        tasks = [Threads.@spawn begin
                     for _ in 1:n
                         telemetry_request!(m, Methods.GET, "/x", UInt8(1))
                         telemetry_read!(m, 2)
                         telemetry_response!(m, Methods.GET, "/x", 200, 3, 0.0)
                     end
                 end for _ in 1:8]
        foreach(wait, tasks)
        s = metrics_snapshot(m)
        @test s.requests == 8 * n
        @test s.responses == 8 * n
        @test s.status_2xx == 8 * n
        @test s.bytes_in == 8 * n * 2
        @test s.bytes_out == 8 * n * 3
    end
end
