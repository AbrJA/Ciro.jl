using Test
using Ciro
using Ciro.Backend

# The Backend module requires the native library to be present and pass the
# ABI handshake. Gate ccall tests on the same check the server uses.
const LIB_AVAILABLE = Sys.islinux() && Ciro.Backend._LIB_AVAILABLE[]

@testset "Backend" begin

    @testset "Types" begin
        @test ACCEPT == EventType(0)
        @test READ == EventType(1)
        @test WRITE == EventType(2)
        @test WAKE == EventType(3)

        # CompletionEvent is a value type (stack-allocated)
        evt = CompletionEvent(Ptr{Cvoid}(1), Cint(42), READ)
        @test evt.conn == Ptr{Cvoid}(1)
        @test evt.result == 42
        @test evt.op_type == READ

        c1 = Connection(Ptr{Cvoid}(100))
        c2 = Connection(Ptr{Cvoid}(100))
        c3 = Connection(Ptr{Cvoid}(200))
        @test c1 == c2
        @test c1 != c3
    end

    @testset "BufferPool" begin
        pool = BufferPool(; max_size=2, buffer_capacity=1024)

        buf1 = acquire!(pool)
        @test length(buf1) == 1024

        buf2 = acquire!(pool)
        @test length(buf2) == 1024

        release!(pool, buf1)
        release!(pool, buf2)

        # Pool reuses (LIFO)
        buf3 = acquire!(pool)
        @test buf3 === buf2
        release!(pool, buf3)
    end

    @testset "BufferPool - overflow" begin
        pool = BufferPool(; max_size=1, buffer_capacity=512)

        buf1 = acquire!(pool)
        buf2 = acquire!(pool)
        release!(pool, buf1)
        release!(pool, buf2)  # pool full, buf2 is not stored

        buf3 = acquire!(pool)
        @test buf3 === buf1
        buf4 = acquire!(pool)
        @test buf4 !== buf1  # fresh allocation
    end

    @testset "BufferPool - capacity enforcement" begin
        pool = BufferPool(; max_size=2, buffer_capacity=2048)

        buf = acquire!(pool)
        @test length(buf) == 2048

        resize!(buf, 100)
        release!(pool, buf)

        buf2 = acquire!(pool)
        @test buf2 === buf
        @test length(buf2) == 2048  # restored to capacity
    end

    @testset "BufferPool - oversized buffers are not retained" begin
        pool = BufferPool(; max_size=2, buffer_capacity=64)
        huge = acquire!(pool)
        resize!(huge, 10_000)
        release!(pool, huge)
        @test isempty(pool.pool)
    end

    @testset "Native library source precedence" begin
        @test Ciro.Backend._native_candidate("/opt/libciro.so", true,
                                             "/jll/libciro.so") ==
              ("/opt/libciro.so", :env)
        @test Ciro.Backend._native_candidate("", true, "/jll/libciro.so") ==
              ("/jll/libciro.so", :jll)
        @test Ciro.Backend._native_candidate("", false, "/jll/libciro.so") ==
              ("", :none)
        @test Ciro.Backend._native_candidate("", true, "") == ("", :none)
    end

    @testset "Native ABI handshake" begin
        @test Ciro.Backend._EXPECTED_ABI_VERSION == 1
        @test Ciro.Backend._LIB_SOURCE[] in (:env, :jll, :none)
        if LIB_AVAILABLE
            @test Ciro.Backend.abi_version() == 1
            @test Ciro.Backend._API.abi_version != C_NULL
            @test Int(ccall(Ciro.Backend._API.abi_version, Cint, ())) == 1
            @test isempty(Ciro.Backend.native_library_error())
        else
            @test Ciro.Backend.abi_version() == 0
            @test !isempty(Ciro.Backend.native_library_error())
        end
    end

    if LIB_AVAILABLE
        @testset "Engine lifecycle" begin
            @test buffer_size() > 0
            engine = init_engine(29001)
            @test engine !== nothing
            @test engine isa Engine
            @test engine.ptr != C_NULL

            close_engine!(engine)
            @test engine.ptr == C_NULL

            # Double close is safe
            close_engine!(engine)
        end

        @testset "Eventfd wake and rearm" begin
            engine = init_engine(0)
            @test engine !== nothing
            try
                # Initial wake read is armed and pending.
                @test wait_completion(engine; timeout_ms=20) === nothing
                @test wake_engine!(engine) == 0
                ev = wait_completion(engine; timeout_ms=200)
                @test ev !== nothing
                @test ev.op_type == WAKE
                @test ev.result == 8

                # One-shot wake read must be rearmed explicitly.
                @test queue_wakeup_read!(engine) == 0
                @test submit!(engine) >= 0
                @test wait_completion(engine; timeout_ms=20) === nothing
                @test wake_engine!(engine) == 0
                ev2 = wait_completion(engine; timeout_ms=200)
                @test ev2 !== nothing && ev2.op_type == WAKE && ev2.result == 8

                # Closing with an armed wake read still tears down cleanly.
                @test queue_wakeup_read!(engine) == 0
                @test submit!(engine) >= 0
            finally
                close_engine!(engine)
            end
        end

        @testset "Connection management" begin
            conn = create_connection()
            @test conn.ptr != C_NULL

            @test conn_buffer(conn) != C_NULL

            free_connection!(conn)
        end

        @testset "ConnectionPool" begin
            pool = ConnectionPool(; max_size=4)

            c1 = acquire!(pool)
            c2 = acquire!(pool)
            @test c1.ptr != c2.ptr

            release!(pool, c1)
            release!(pool, c2)

            # LIFO reuse
            c3 = acquire!(pool)
            @test c3.ptr == c2.ptr

            c4 = acquire!(pool)
            @test c4.ptr == c1.ptr

            free_connection!(c3)
            free_connection!(c4)
        end

        @testset "ConnectionPool - overflow" begin
            pool = ConnectionPool(; max_size=1)

            c1 = acquire!(pool)
            c2 = acquire!(pool)

            release!(pool, c1)  # stored (pool has room)
            release!(pool, c2)  # freed (pool full)

            c3 = acquire!(pool)
            @test c3.ptr == c1.ptr
            free_connection!(c3)
        end

        @testset "Engine cleanup hook runs on fatal error" begin
            called = Ref(false)
            closed_during_hook = Ref(false)
            running = Threads.Atomic{Bool}(true)
            factory = function (engine, tid)
                wake_engine!(engine)
                handler = _ -> error("fatal engine error")
                on_close = eng -> begin
                    called[] = true
                    closed_during_hook[] = (eng.ptr == C_NULL)
                end
                return handler, nothing, () -> true, on_close
            end
            @test_throws ErrorException run_eventloop_threaded!(factory, 0;
                nthreads=1, host="127.0.0.1", backlog=16, queue_depth=16, running)
            @test called[]
            @test !closed_during_hook[]   # fallback close_engine! runs after hook
        end

        @testset "Engine loops stay pinned to one thread" begin
            if Threads.nthreads() < 2
                @test_skip true
            else
                running = Threads.Atomic{Bool}(true)
                seen = [Int[] for _ in 1:2]
                factory = function (engine, tid)
                    handler = _ -> nothing
                    on_tick = () -> begin
                        push!(seen[tid], Threads.threadid())
                        length(seen[tid]) >= 20 && (running[] = false)
                    end
                    drain = () -> true
                    return handler, on_tick, drain
                end
                run_eventloop_threaded!(factory, 0; nthreads=2, running)
                @test all(t -> !isempty(t) && length(unique(t)) == 1, seen)
                @test seen[1][1] != seen[2][1]
            end
        end
    else
        @info "Skipping ccall-based Backend tests (lib/ciro.so not found)"
    end
end
