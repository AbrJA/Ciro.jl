"""
    Backend

Low-level async I/O engine built on Linux io_uring.
Provides completion-based primitives (accept, read, write) that higher-level
packages (HTTP servers, WebSockets, databases) can build upon.

Design principles:
- Zero-allocation hot paths (pooled connections & buffers)
- No eval/reflection; concrete types
- Thread-per-core: one Engine per thread, no cross-thread sharing
- Composable: event loop is a simple function users can wrap/extend
"""
module Backend

import Ciro_jll

# A checkout build (development/source-build CI) takes precedence; registry
# installs have no lib/ciro.so in the source tree and use the Linux Ciro_jll
# artifact. Non-Linux platforms have no Ciro_jll wrapper and use only Sockets.
const _LOCAL_LIB = normpath(joinpath(@__DIR__, "..", "..", "lib", "ciro.so"))
const _LIB = if !isfile(_LOCAL_LIB) && Sys.islinux() &&
                Ciro_jll.is_available() && isdefined(Ciro_jll, :libciro) &&
                !isempty(Ciro_jll.libciro)
    Ciro_jll.libciro
else
    _LOCAL_LIB
end
const _LIB_SOURCE = _LIB === _LOCAL_LIB ? :local : :jll
const _NATIVE_HINT = "Install/update Ciro_jll or build the checkout with: cd lib && make"

"""
    _LIB_AVAILABLE

Whether the native io_uring library was found and passed the ABI check at load
time. Never call a native symbol without checking this first: `using Ciro` and
the transport-independent pipeline must work without the backend present.
"""
const _LIB_AVAILABLE = Ref(false)
const _EXPECTED_ABI_VERSION = 1
const _NATIVE_ABI = Ref(0)
const _NATIVE_ERROR = Ref("")

"""Load and ABI-check the native library; on any failure leave `:auto` on the
portable sockets backend with a clear message instead of calling mismatched
symbols."""
function _load_native!()
    _LIB_AVAILABLE[] = false
    _NATIVE_ABI[] = 0
    _NATIVE_ERROR[] = ""
    if !isfile(_LIB)
        _NATIVE_ERROR[] = "Ciro: native library not found at $_LIB. $_NATIVE_HINT"
        return nothing
    end
    version = try
        Int(ccall((:ciro_abi_version, _LIB), Cint, ()))
    catch err
        _NATIVE_ERROR[] = "Ciro: native library at $_LIB failed the ABI check " *
                          "($(sprint(showerror, err))). $_NATIVE_HINT"
        return nothing
    end
    if version != _EXPECTED_ABI_VERSION
        _NATIVE_ERROR[] = "Ciro: native library ABI version $version at $_LIB does " *
                          "not match expected $_EXPECTED_ABI_VERSION. $_NATIVE_HINT"
        return nothing
    end
    _NATIVE_ABI[] = version
    _LIB_AVAILABLE[] = true
    return nothing
end

function __init__()
    _load_native!()
    if !_LIB_AVAILABLE[] && Sys.islinux() && !isempty(_NATIVE_ERROR[])
        @warn _NATIVE_ERROR[] *
              "\nbackend=:auto will use the portable :sockets backend."
    end
    return
end

"""Whether the native io_uring backend can be used on this platform."""
@inline io_uring_available()::Bool = Sys.islinux() && _LIB_AVAILABLE[]

"""ABI version reported by the loaded native library (0 when unavailable)."""
abi_version()::Int = _NATIVE_ABI[]

"""Human-readable reason why the native io_uring library is unavailable."""
function native_library_error()::String
    _LIB_AVAILABLE[] && return ""
    isempty(_NATIVE_ERROR[]) || return _NATIVE_ERROR[]
    return "Ciro: native library not found at $_LIB. $_NATIVE_HINT"
end

include("types.jl")
include("connection.jl")
include("engine.jl")
include("pool.jl")
include("eventloop.jl")

"""
    IOUringBackend

Linux io_uring backend (kernel ≥ 5.19). Thread-per-core with SO_REUSEPORT.
This is the default backend used by `Server`.
"""
struct IOUringBackend
    queue_depth :: Int
    nworkers    :: Int
    host        :: String
    backlog     :: Int
end

IOUringBackend(; queue_depth::Int=4096, nworkers::Int=Threads.nthreads(),
               host::AbstractString="0.0.0.0", backlog::Int=8192) =
    IOUringBackend(queue_depth, nworkers, String(host), backlog)

function start_backend!(backend::IOUringBackend, handler_factory::F, port::Integer;
                                   running::Threads.Atomic{Bool}=Threads.Atomic{Bool}(true)) where {F}
    _LIB_AVAILABLE[] || error(native_library_error())
    run_eventloop_threaded!(handler_factory, port;
                            nthreads=backend.nworkers,
                            queue_depth=backend.queue_depth,
                            host=backend.host,
                            backlog=backend.backlog,
                            running)
end


# Public API
export IOUringBackend, io_uring_available, abi_version, start_backend!,
       Engine, Connection, ConnectionPool, BufferPool,
       EventType, ACCEPT, READ, WRITE, WAKE,
       CompletionEvent,
       # Engine lifecycle
       init_engine, close_engine!,
       # Operations
       queue_multishot_accept!, queue_write!,
       queue_wakeup_read!, wake_engine!,
       submit!, wait_completion, poll_completion,
       # Fast-path combined operations
       accept_and_queue_read!, queue_read_reuse!,
       # Connection management
       create_connection, free_connection!,
       close_fd!, shutdown_fd!, conn_buffer, buffer_size,
       # Pools
       acquire!, release!,
       # Event loop
       run_eventloop!, run_eventloop_threaded!

end # module Backend
