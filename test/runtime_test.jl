using Test
using Ciro
using Ciro.Runtime: dispatch, dispatch_async
using Ciro.HTTP: HTTPConn, _build_request, parse_request_head!, head_length
using PicoHTTPParser
using Sockets

function _world_age_handler_sync end
function _world_age_handler_async end

function _world_age_wait_ready(port::Int; timeout::Float64=10.0)
    deadline = time() + timeout
    while time() < deadline
        try
            sock = Sockets.connect(Sockets.IPv4("127.0.0.1"), port)
            close(sock)
            return
        catch
            sleep(0.05)
        end
    end
    error("world-age test server not ready on $port")
end

function _world_age_request(port::Int)
    sock = Sockets.connect(Sockets.IPv4("127.0.0.1"), port)
    try
        write(sock, "GET /world HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        flush(sock)
        head = String(readuntil(sock, "\r\n\r\n"))
        sm = match(r"^HTTP/1\.[01] (\d{3})", head)
        code = sm === nothing ? 0 : parse(Int, sm.captures[1])
        m = match(r"(?i)content-length:\s*(\d+)", head)
        n = m === nothing ? 0 : parse(Int, m.captures[1])
        return code, n > 0 ? String(read(sock, n)) : ""
    finally
        close(sock)
    end
end

struct ThrowingCatcher <: AbstractCatcher end
Ciro.Interface.intercept(::ThrowingCatcher, err, req) = error("catcher down")

@testset "Runtime" begin

    @testset "Dispatch" begin
        router = Trie()
        get!(router, "/ok", _ -> text("fine"))
        get!(router, "/users/:id", ctx -> text(param(ctx, :id)))
        post!(router, "/submit", _ -> text("accepted"; status=201))

        r1 = dispatch(router, SyncExecutor(), DefaultCatcher(), Request("GET", "/ok"))
        @test r1.status == 200
        @test String(r1.body) == "fine"

        r2 = dispatch(router, SyncExecutor(), DefaultCatcher(), Request("GET", "/users/7"))
        @test r2.status == 200
        @test String(r2.body) == "7"

        r3 = dispatch(router, SyncExecutor(), DefaultCatcher(), Request("GET", "/missing"))
        @test r3.status == 404

        r4 = dispatch(router, SyncExecutor(), DefaultCatcher(), Request("PUT", "/ok"))
        @test r4.status == 405
        @test contains(header(r4, "Allow"), "GET")

        r5 = dispatch(router, SyncExecutor(), DefaultCatcher(), Request("POST", "/submit"))
        @test r5.status == 201
    end

    @testset "Handler errors intercepted" begin
        router = Trie()
        get!(router, "/boom", _ -> error("internal"))
        resp = dispatch(router, SyncExecutor(), DefaultCatcher(), Request("GET", "/boom"))
        @test resp.status == 500
        @test !contains(String(resp.body), "internal")
    end

    @testset "Non-Response handler returns text" begin
        router = Trie()
        get!(router, "/num", _ -> 42)
        resp = dispatch(router, SyncExecutor(), DefaultCatcher(), Request("GET", "/num"))
        @test resp.status == 200
        @test String(resp.body) == "42"
    end

    @testset "Custom executor in runtime" begin
        struct TaggingExecutor <: AbstractExecutor end
        Ciro.Interface.execute!(::TaggingExecutor, endpoint, ctx) =
            text("tagged:$(String(raw_body(ctx)))")
        router = Trie()
        post!(router, "/echo", _ -> text("raw"))
        resp = dispatch(router, TaggingExecutor(), DefaultCatcher(),
                        Request("POST", "/echo"; body=Vector{UInt8}("hello")))
        @test String(resp.body) == "tagged:hello"
    end

    @testset "Custom router contract" begin
        struct SingleRouteRouter <: AbstractRouter end
        Ciro.Interface.route(::SingleRouteRouter, method::UInt8, path::AbstractString) =
            (method == Methods.GET && path == "/only") ?
                RouteResult(Endpoint(_ -> text("only")), Pair{Symbol,String}[]) :
                RouteResult()
        @test dispatch(SingleRouteRouter(), SyncExecutor(), DefaultCatcher(),
                       Request("GET", "/only")).status == 200
        @test dispatch(SingleRouteRouter(), SyncExecutor(), DefaultCatcher(),
                       Request("GET", "/other")).status == 404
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
        get!(router, "/before", _ -> text("ok"))
        @test freeze!(router) === router
        @test router.frozen
        @test_throws ArgumentError register!(router, Methods.GET, "/after", _ -> text("late"))
        @test freeze!(router) === router  # idempotent
    end

    @testset "Server stop! flag" begin
        router = Trie()
        get!(router, "/x", _ -> text("ok"))
        server = Server(; router)
        @test stop!(server) === server
        @test !server.runtime.running[]
    end

    @testset "Runtime and Server share one pipeline" begin
        router = Trie()
        get!(router, "/ok", _ -> text("fine"))
        get!(router, "/users/:id::Int", ctx -> json("{\"id\":$(param(ctx, Int, :id))}"))
        post!(router, "/only", _ -> text("posted"))

        server = Server(; router)
        for (m, target) in [("GET", "/ok"), ("GET", "/users/7"), ("GET", "/missing"),
                            ("GET", "/users/abc"), ("PUT", "/ok"), ("POST", "/only")]
            req = Request(m, target)
            a = dispatch(router, SyncExecutor(), DefaultCatcher(), req)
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
        gate = Channel{Nothing}(1)
        entered = Channel{Nothing}(1)
        post!(router, "/hold", ctx -> (put!(entered, nothing); take!(gate);
                                       text(String(ctx.request.body))))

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

    @testset "Async snapshot owns parsed request views" begin
        entered = Channel{Nothing}(1)
        gate = Channel{Nothing}(1)
        router = Trie()
        post!(router, "/echo/:id", ctx -> begin
            put!(entered, nothing)
            take!(gate)
            text(string(param(ctx, :id), "|", header(ctx, "Host"), "|",
                        path(ctx), "|", String(raw_body(ctx))))
        end)
        raw = Vector{UInt8}(
            "POST /echo/42?x=1 HTTP/1.1\r\nHost: example.com\r\nContent-Length: 3\r\n\r\nabc")
        st = HTTPConn(nothing)
        append!(st.rbuf, raw)
        st.rlen = length(raw)
        @test parse_request_head!(st.hbuf, st.rbuf) === :done
        st.header_len = head_length(st.hbuf)
        st.body_need = 3
        req = _build_request(st)

        ex = AsyncExecutor(worker_threads=1)
        start_executor!(ex)
        replies = Channel{Any}(1)
        try
            @test dispatch_async(router, ex, DefaultCatcher(), req,
                                 r -> put!(replies, r), st.captures) === true
            @test timedwait(() -> isready(entered), 5.0) == :ok
            take!(entered)
            # Mutate/overwrite the connection buffer while the handler waits:
            # the async snapshot must be unaffected.
            fill!(st.rbuf, UInt8('X'))
            put!(gate, nothing)
            @test timedwait(() -> isready(replies), 5.0) == :ok
            resp = take!(replies)
            @test resp.status == 200
            @test String(resp.body) == "42|example.com|/echo/42|abc"
        finally
            put!(gate, nothing)
            stop_executor!(ex)
        end
    end

    @testset "Catcher failures degrade to 500 without killing workers" begin
        router = Trie()
        get!(router, "/boom", _ -> error("boom"))
        r = dispatch(router, SyncExecutor(), ThrowingCatcher(), Request("GET", "/boom"))
        @test r.status == 500

        ex = AsyncExecutor(worker_threads=1)
        start_executor!(ex)
        try
            replies = Channel{Any}(2)
            @test dispatch_async(router, ex, ThrowingCatcher(),
                                 Request("GET", "/boom"), r -> put!(replies, r)) === true
            @test timedwait(() -> isready(replies), 5.0) == :ok
            @test take!(replies).status == 500
            @test timedwait(() -> pending_count(ex) == 0, 5.0) == :ok

            # The worker survived the catcher failure.
            @test dispatch_async(router, ex, DefaultCatcher(),
                                 Request("GET", "/boom"), r -> put!(replies, r)) === true
            @test timedwait(() -> isready(replies), 5.0) == :ok
            @test take!(replies).status == 500
        finally
            stop_executor!(ex)
        end
    end

    @testset "AsyncExecutor restart while a handler is in flight" begin
        entered = Channel{Nothing}(1)
        gate = Channel{Nothing}(2)
        router = Trie()
        get!(router, "/hold", _ -> (put!(entered, nothing); take!(gate); text("held")))
        get!(router, "/x", _ -> text("x"))
        ex = AsyncExecutor(worker_threads=1, max_pending=4)
        start_executor!(ex)
        old_replies = Channel{Any}(2)
        new_replies = Channel{Any}(2)
        try
            @test dispatch_async(router, ex, DefaultCatcher(),
                                 Request("GET", "/hold"), r -> put!(old_replies, r)) === true
            @test timedwait(() -> isready(entered), 5.0) == :ok
            take!(entered)
            @test pending_count(ex) == 1

            stop_executor!(ex)
            start_executor!(ex)
            @test dispatch_async(router, ex, DefaultCatcher(),
                                 Request("GET", "/x"), r -> put!(new_replies, r)) === true
            @test timedwait(() -> isready(new_replies), 5.0) == :ok
            @test take!(new_replies).status == 200
            @test pending_count(ex) == 1   # old handler is still running

            put!(gate, nothing)
            @test timedwait(() -> isready(old_replies), 5.0) == :ok
            @test take!(old_replies).status == 200
            @test timedwait(() -> pending_count(ex) == 0, 5.0) == :ok
        finally
            put!(gate, nothing)   # unblock if an assertion failed early
            stop_executor!(ex)
        end
    end

    @testset "AsyncExecutor requires the callback path" begin
        router = Trie()
        get!(router, "/x", _ -> text("x"))
        resp = dispatch(router, AsyncExecutor(), DefaultCatcher(), Request("GET", "/x"))
        @test resp.status == 500
    end

    @testset "World age is pinned at start! (new methods require restart)" begin
        base_port = 23000 + (getpid() % 1000)
        cases = ((:_world_age_handler_sync, () -> SyncExecutor()),
                 (:_world_age_handler_async,
                  () -> AsyncExecutor(worker_threads=1, max_pending=8)))
        for (i, (handler_name, make_executor)) in enumerate(cases)
            handler = getfield(Main, handler_name)
            port1 = base_port + 2 * i
            port2 = port1 + 1
            router = Trie()
            get!(router, "/world", handler)
            server = Server(; router, port=port1, host="127.0.0.1",
                            backend=:sockets, executor=make_executor())
            task = Threads.@spawn start!(server; nworkers=1)
            try
                _world_age_wait_ready(port1)
                @test _world_age_request(port1) ==
                      (500, "Internal Server Error")

                # Add the handler method after start!: the running server stays
                # in its start world, while a fresh start sees the method.
                @eval $handler_name(ctx) = text("v1")
                @test _world_age_request(port1) ==
                      (500, "Internal Server Error")
            finally
                stop!(server)
                timedwait(() -> istaskdone(task), 10.0) == :ok ||
                    error("server did not stop")
            end

            server2 = Server(; router, port=port2, host="127.0.0.1",
                             backend=:sockets, executor=make_executor())
            task2 = Threads.@spawn start!(server2; nworkers=1)
            try
                _world_age_wait_ready(port2)
                @test _world_age_request(port2) == (200, "v1")
            finally
                stop!(server2)
                timedwait(() -> istaskdone(task2), 10.0) == :ok ||
                    error("restarted server did not stop")
            end
        end
    end
end
