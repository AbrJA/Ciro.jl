using Test
using Ciro
using Ciro.Runtime: Application, AbstractTransport, TransportToken, FakeTransport,
    dispatch, dispatch_async, handle, run_once!, serve!, enqueue!, response_for,
    send_response!, close!, transport_state, start_transport!, stop_transport!
using PicoHTTPParser

@testset "Runtime" begin

    @testset "Application construction" begin
        router = Trie()
        get!(router, "/ping", _ -> text("pong"))
        app = Application(; router)
        @test app.router === router
        @test app.executor isa SyncExecutor
        @test app.transport isa FakeTransport
        @test !app.frozen
        @test !app.running
    end

    @testset "Dispatch" begin
        router = Trie()
        get!(router, "/ok", _ -> text("fine"))
        get!(router, "/users/:id", ctx -> text(param(ctx, :id)))
        post!(router, "/submit", _ -> text("accepted"; status=201))
        app = Application(; router)

        r1 = dispatch(app, Request("GET", "/ok"))
        @test r1.status == 200
        @test String(r1.body) == "fine"

        r2 = dispatch(app, Request("GET", "/users/7"))
        @test r2.status == 200
        @test String(r2.body) == "7"

        r3 = dispatch(app, Request("GET", "/missing"))
        @test r3.status == 404

        r4 = dispatch(app, Request("PUT", "/ok"))
        @test r4.status == 405
        @test contains(header(r4, "Allow"), "GET")

        r5 = dispatch(app, Request("POST", "/submit"))
        @test r5.status == 201
    end

    @testset "Handler errors intercepted" begin
        router = Trie()
        get!(router, "/boom", _ -> error("internal"))
        app = Application(; router)
        resp = dispatch(app, Request("GET", "/boom"))
        @test resp.status == 500
        @test !contains(String(resp.body), "internal")
    end

    @testset "Non-Response handler returns text" begin
        router = Trie()
        get!(router, "/num", _ -> 42)
        app = Application(; router)
        resp = dispatch(app, Request("GET", "/num"))
        @test resp.status == 200
        @test String(resp.body) == "42"
    end

    @testset "Custom executor in runtime" begin
        struct TaggingExecutor <: AbstractExecutor end
        Ciro.Interface.execute!(::TaggingExecutor, endpoint, ctx) =
            text("tagged:$(String(raw_body(ctx)))")
        router = Trie()
        post!(router, "/echo", _ -> text("raw"))
        app = Application(; router, executor=TaggingExecutor())
        resp = dispatch(app, Request("POST", "/echo"; body=Vector{UInt8}("hello")))
        @test String(resp.body) == "tagged:hello"
    end

    @testset "Custom router contract" begin
        struct SingleRouteRouter <: AbstractRouter end
        Ciro.Interface.route(::SingleRouteRouter, method::UInt8, path::AbstractString) =
            (method == Methods.GET && path == "/only") ?
                RouteResult(Endpoint(_ -> text("only")), Pair{Symbol,String}[]) :
                RouteResult()
        app = Application(; router=SingleRouteRouter())
        @test dispatch(app, Request("GET", "/only")).status == 200
        @test dispatch(app, Request("GET", "/other")).status == 404
    end

    @testset "Custom routers can carry route limits" begin
        struct LimitedRouter <: AbstractRouter end
        Ciro.Interface.route(::LimitedRouter, method::UInt8, path::AbstractString) =
            (method == Methods.POST && path == "/limited") ?
                RouteResult(Endpoint(_ -> text("ok");
                                     limits=RouteLimits(max_body_size=3)), ()) :
                RouteResult()

        captures = Pair{Symbol,UnitRange{Int}}[]
        res = route!(LimitedRouter(), Methods.POST, "/limited", captures)
        @test route_limits(res.handler) == RouteLimits(max_body_size=3)

        # The default route! fallback preserves limits, so adapters that route
        # early through io_route enforce them for custom routers too.
        resp = dispatch(LimitedRouter(), SyncExecutor(), DefaultCatcher(),
                        Request("POST", "/limited"), captures)
        @test resp.status == 200
    end

    @testset "Freeze semantics" begin
        router = Trie()
        app = Application(; router)
        get!(router, "/before", _ -> text("ok"))
        freeze!(app)
        @test app.frozen
        @test_throws ArgumentError register!(app, Methods.GET, "/after", _ -> text("late"))
        @test freeze!(app) === app  # idempotent
    end

    @testset "FakeTransport" begin
        t = FakeTransport()
        @test transport_state(t) == :created

        token = enqueue!(t, Request("GET", "/x"))
        @test token.owner == t.owner
        @test !isempty(t.pending)

        router = Trie()
        get!(router, "/x", _ -> text("ok"))
        app = Application(; router, transport=t)
        @test run_once!(app)
        resp = response_for(t, token)
        @test resp !== nothing
        @test resp.status == 200
        @test !run_once!(app)
    end

    @testset "FakeTransport ownership and lifecycle" begin
        t1 = FakeTransport()
        t2 = FakeTransport()
        token = enqueue!(t1, Request("GET", "/x"))
        @test_throws ArgumentError send_response!(t2, token, text("bad"))
        @test_throws ArgumentError close!(t2, token)
        send_response!(t1, token, text("ok"))
        @test_throws ArgumentError send_response!(t1, token, text("duplicate"))
        close!(t1, token)
        token2 = enqueue!(t1, Request("GET", "/y"))
        close!(t1, token2)
        @test_throws ArgumentError send_response!(t1, token2, text("late"))
    end

    @testset "run_once! skips closed tokens" begin
        t = FakeTransport()
        token = enqueue!(t, Request("GET", "/x"))
        close!(t, token)
        router = Trie()
        get!(router, "/x", _ -> text("ok"))
        app = Application(; router, transport=t)
        @test run_once!(app)
        @test response_for(t, token) === nothing
    end

    @testset "serve! drains fake transport and stops" begin
        t = FakeTransport()
        router = Trie()
        get!(router, "/a", _ -> text("a"))
        get!(router, "/b", _ -> text("b"))
        app = Application(; router, transport=t)
        t1 = enqueue!(t, Request("GET", "/a"))
        t2 = enqueue!(t, Request("GET", "/b"))
        serve!(app)
        @test String(response_for(t, t1).body) == "a"
        @test String(response_for(t, t2).body) == "b"
        @test transport_state(t) == :stopped
        @test !app.running
        @test app.frozen
    end

    @testset "serve! freezes configuration" begin
        t = FakeTransport()
        router = Trie()
        get!(router, "/fixed", _ -> text("ok"))
        app = Application(; router, transport=t)
        serve!(app)
        @test_throws ArgumentError register!(app, Methods.GET, "/late", _ -> text("late"))
    end

    @testset "Duplicate response rejected" begin
        t = FakeTransport()
        token = enqueue!(t, Request("GET", "/x"))
        t.state = :running
        send_response!(t, token, text("first"))
        @test_throws ArgumentError send_response!(t, token, text("second"))
    end

    @testset "stop! is shared by Server and Application" begin
        router = Trie()
        get!(router, "/x", _ -> text("ok"))

        app = Application(; router)
        @test stop!(app) === app
        @test !app.running

        server = Server(; router)
        @test stop!(server) === server
        @test !server.runtime.running[]
    end

    @testset "Application and Server share one pipeline" begin
        router = Trie()
        get!(router, "/ok", _ -> text("fine"))
        get!(router, "/users/:id::Int", ctx -> json("{\"id\":$(param(ctx, Int, :id))}"))
        post!(router, "/only", _ -> text("posted"))

        app = Application(; router)
        server = Server(; router)

        for (m, target) in [("GET", "/ok"), ("GET", "/users/7"), ("GET", "/missing"),
                            ("GET", "/users/abc"), ("PUT", "/ok"), ("POST", "/only")]
            req = Request(m, target)
            a = dispatch(app, req)
            b = Ciro.Core._dispatch(server, req)
            @test a.status == b.status
            @test String(a.body) == String(b.body)
            @test header(a, "Allow") == header(b, "Allow")
        end
    end

    @testset "dispatch_async with a sync executor" begin
        router = Trie()
        get!(router, "/x", _ -> text("x"))
        replies = Channel{Any}(1)
        @test dispatch_async(router, SyncExecutor(), DefaultCatcher(),
                             Request("GET", "/x"), r -> put!(replies, r)) === false
        @test isready(replies)
        @test take!(replies).status == 200

        @test dispatch_async(router, SyncExecutor(), DefaultCatcher(),
                             Request("GET", "/missing"), r -> put!(replies, r)) === false
        @test take!(replies).status == 404
        @test dispatch_async(router, SyncExecutor(), DefaultCatcher(),
                             Request("PUT", "/x"), r -> put!(replies, r)) === false
        @test take!(replies).status == 405
    end

    @testset "AsyncExecutor" begin
        @test isasync(AsyncExecutor()) === true
        @test isasync(SyncExecutor()) === false
        @test_throws ArgumentError AsyncExecutor(worker_threads=0)
        @test_throws ArgumentError AsyncExecutor(max_pending=0)

        router = Trie()
        get!(router, "/slow", _ -> text("slow"))
        get!(router, "/num", _ -> 42)
        get!(router, "/users/:id::Int", ctx -> text("id=$(param(ctx, Int, :id))"))
        get!(router, "/boom", _ -> error("handler exploded"))

        ex = AsyncExecutor(worker_threads=2, max_pending=8)
        start_executor!(ex)
        try
            replies = Channel{Any}(8)

            # Deferred delivery: the call returns before the response exists.
            @test dispatch_async(router, ex, DefaultCatcher(), Request("GET", "/slow"),
                                 r -> put!(replies, r)) === true
            @test timedwait(() -> isready(replies), 5.0) == :ok
            resp = take!(replies)
            @test resp.status == 200 && String(resp.body) == "slow"
            @test timedwait(() -> Ciro.Runtime.pending_count(ex) == 0, 5.0) == :ok

            # Routing fallbacks also arrive through the callback, synchronously.
            @test dispatch_async(router, ex, DefaultCatcher(), Request("GET", "/missing"),
                                 r -> put!(replies, r)) === false
            @test take!(replies).status == 404
            @test dispatch_async(router, ex, DefaultCatcher(), Request("PUT", "/slow"),
                                 r -> put!(replies, r)) === false
            resp = take!(replies)
            @test resp.status == 405
            @test contains(header(resp, "Allow"), "GET")

            # Non-Response returns are normalized on the worker too.
            dispatch_async(router, ex, DefaultCatcher(), Request("GET", "/num"),
                           r -> put!(replies, r))
            resp = take!(replies)
            @test resp.status == 200 && String(resp.body) == "42"

            # Route params survive copy-on-escape: `param` must still find them.
            dispatch_async(router, ex, DefaultCatcher(), Request("GET", "/users/42"),
                           r -> put!(replies, r))
            resp = take!(replies)
            @test resp.status == 200 && String(resp.body) == "id=42"

            # Handler errors are intercepted on the worker thread.
            dispatch_async(router, ex, DefaultCatcher(), Request("GET", "/boom"),
                           r -> put!(replies, r))
            resp = take!(replies)
            @test resp.status == 500
            @test !contains(String(resp.body), "exploded")

            # copy-on-escape: the worker sees owned bytes even if the source
            # buffer is mutated after the handler started.
            gate = Channel{Nothing}(1)
            entered = Channel{Nothing}(1)
            post!(router, "/hold", ctx -> (put!(entered, nothing); take!(gate);
                                           text(String(ctx.request.body))))
            buf = Vector{UInt8}("hello")
            req = Ciro.Interface.Request("POST", "/hold", "/hold", "",
                                         Pair{String,String}[], view(buf, 1:5), UInt8(1))
            dispatch_async(router, ex, DefaultCatcher(), req, r -> put!(replies, r))
            @test timedwait(() -> isready(entered), 5.0) == :ok
            take!(entered)
            buf .= 0x00
            put!(gate, nothing)
            @test timedwait(() -> isready(replies), 5.0) == :ok
            @test String(take!(replies).body) == "hello"
        finally
            stop_executor!(ex)
        end
    end

    @testset "AsyncExecutor shedding" begin
        router = Trie()
        get!(router, "/hold", _ -> (sleep(0.5); text("held")))

        metrics = ServerMetrics()
        ex = AsyncExecutor(worker_threads=1, max_pending=1)
        start_executor!(ex, metrics)
        try
            replies = Channel{Any}(4)
            @test dispatch_async(router, ex, DefaultCatcher(), Request("GET", "/hold"),
                                 r -> put!(replies, r)) === true
            @test Ciro.Runtime.pending_count(ex) == 1
            @test metrics_snapshot(metrics).pending == 1

            @test dispatch_async(router, ex, DefaultCatcher(), Request("GET", "/hold"),
                                 r -> put!(replies, r)) === false
            @test timedwait(() -> isready(replies), 5.0) == :ok
            shed = take!(replies)
            @test shed.status == 503
            @test header(shed, "Retry-After") == "1"
            @test Ciro.Runtime.shed_count(ex) == 1
            @test metrics_snapshot(metrics).shed == 1

            @test timedwait(() -> isready(replies), 5.0) == :ok
            held = take!(replies)
            @test held.status == 200 && String(held.body) == "held"
            @test timedwait(() -> metrics_snapshot(metrics).pending == 0, 5.0) == :ok
        finally
            stop_executor!(ex)
        end
    end

    @testset "AsyncExecutor restart" begin
        router = Trie()
        get!(router, "/x", _ -> text("x"))
        ex = AsyncExecutor(worker_threads=1)
        start_executor!(ex)
        replies = Channel{Any}(2)
        dispatch_async(router, ex, DefaultCatcher(), Request("GET", "/x"),
                       r -> put!(replies, r))
        @test timedwait(() -> isready(replies), 5.0) == :ok
        @test take!(replies).status == 200
        stop_executor!(ex)

        start_executor!(ex)
        dispatch_async(router, ex, DefaultCatcher(), Request("GET", "/x"),
                       r -> put!(replies, r))
        @test timedwait(() -> isready(replies), 5.0) == :ok
        @test take!(replies).status == 200
        stop_executor!(ex)
    end

    @testset "AsyncExecutor submit race and stop drain" begin
        ex = AsyncExecutor(worker_threads=1, max_pending=4)
        ex.running[] = true
        close(ex.jobs)
        replies = Channel{Any}(1)
        ok = Ciro.Runtime._submit_async!(ex, DefaultCatcher(), ctx -> text("x"),
                                         RequestContext(Request("GET", "/")),
                                         r -> put!(replies, r))
        @test ok === false
        @test take!(replies).status == 503
        @test Ciro.Runtime.pending_count(ex) == 0
        @test Ciro.Runtime.shed_count(ex) == 1
        ex.running[] = false

        ex2 = AsyncExecutor(worker_threads=1, max_pending=4)
        ex2.running[] = true
        replies2 = Channel{Any}(1)
        @test Ciro.Runtime._submit_async!(ex2, DefaultCatcher(), ctx -> text("x"),
                                          RequestContext(Request("GET", "/")),
                                          r -> put!(replies2, r)) === true
        @test Ciro.Runtime.pending_count(ex2) == 1
        stop_executor!(ex2)
        @test take!(replies2).status == 503
        @test Ciro.Runtime.pending_count(ex2) == 0
        @test Ciro.Runtime.shed_count(ex2) == 1
    end

    @testset "AsyncExecutor requires the callback path" begin
        router = Trie()
        get!(router, "/x", _ -> text("x"))
        app = Application(; router, executor=AsyncExecutor())
        resp = dispatch(app, Request("GET", "/x"))
        @test resp.status == 500
    end
end
