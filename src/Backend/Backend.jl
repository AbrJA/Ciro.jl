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
import Libdl

# Native entry points are resolved once in __init__ and cached as function
# pointers so no artifact path is baked into precompile caches and the io_uring
# hot path has no dlopen/dlsym lookup per call.
mutable struct _NativeAPI
    handle                 :: Ptr{Cvoid}
    abi_version            :: Ptr{Cvoid}
    init_engine            :: Ptr{Cvoid}
    cleanup_engine         :: Ptr{Cvoid}
    queue_multishot_accept :: Ptr{Cvoid}
    queue_write            :: Ptr{Cvoid}
    queue_wakeup_read      :: Ptr{Cvoid}
    wake_engine            :: Ptr{Cvoid}
    submit_pending         :: Ptr{Cvoid}
    wait_completion        :: Ptr{Cvoid}
    poll_completion        :: Ptr{Cvoid}
    get_conn_op_type       :: Ptr{Cvoid}
    accept_and_queue_read  :: Ptr{Cvoid}
    queue_read_reuse       :: Ptr{Cvoid}
    get_conn_buffer_size   :: Ptr{Cvoid}
    create_connection      :: Ptr{Cvoid}
    free_connection        :: Ptr{Cvoid}
    get_conn_buffer        :: Ptr{Cvoid}
end

function _NativeAPI()
    p = Ptr{Cvoid}(0)
    return _NativeAPI(p, p, p, p, p, p, p, p, p, p, p, p, p, p, p, p, p, p)
end

const _API = _NativeAPI()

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
const _LIB_PATH = Ref{String}("")
const _LIB_SOURCE = Ref{Symbol}(:none)
const _NATIVE_HINT = "Set CIRO_LIB_PATH to a local libciro, install/update Ciro_jll, or build the checkout with: cd lib && make"

"""Pure source-selection rule: explicit override > Linux Ciro_jll > none."""
function _native_candidate(override::AbstractString, islinux::Bool,
                           jll_path::AbstractString)
    if !isempty(override)
        return String(override), :env
    elseif islinux && !isempty(jll_path)
        return String(jll_path), :jll
    else
        return "", :none
    end
end

function _jll_native_path()::String
    Sys.islinux() || return ""
    (isdefined(Ciro_jll, :is_available) && Ciro_jll.is_available()) || return ""
    (isdefined(Ciro_jll, :libciro) && !isempty(Ciro_jll.libciro)) || return ""
    return String(Ciro_jll.libciro)
end

function _dlsym(handle::Ptr{Cvoid}, sym::Symbol)::Ptr{Cvoid}
    ptr = try
        Libdl.dlsym(handle, sym)
    catch
        C_NULL
    end
    ptr == C_NULL && error("missing symbol :$sym")
    return ptr
end

function _missing_native_message()::String
    source = _LIB_SOURCE[]
    if source === :none
        return "Ciro: native library unavailable. $_NATIVE_HINT"
    elseif source === :env
        return "Ciro: CIRO_LIB_PATH is unavailable at $(_LIB_PATH[]). $_NATIVE_HINT"
    else
        return "Ciro: native library not found at $(_LIB_PATH[]). $_NATIVE_HINT"
    end
end

"""Resolve, dlopen and ABI-check the native library once in `__init__`, then
cache every symbol as a function pointer in `_API`."""
function _load_native!()
    _LIB_AVAILABLE[] = false
    _NATIVE_ABI[] = 0
    _NATIVE_ERROR[] = ""
    path = _LIB_PATH[]
    if isempty(path) || !isfile(path)
        _NATIVE_ERROR[] = _missing_native_message()
        return nothing
    end
    handle = try
        Libdl.dlopen(path, Libdl.RTLD_LAZY)
    catch err
        _NATIVE_ERROR[] = "Ciro: failed to open native library at $path " *
                          "($(sprint(showerror, err))). $_NATIVE_HINT"
        return nothing
    end

    function fail!(message::String)
        try
            Libdl.dlclose(handle)
        catch
        end
        _API.handle = C_NULL
        _NATIVE_ERROR[] = message * " " * _NATIVE_HINT
        return nothing
    end

    abi_ptr = try
        Libdl.dlsym(handle, :ciro_abi_version)
    catch
        C_NULL
    end
    abi_ptr == C_NULL &&
        return fail!("Ciro: native library at $path is missing ciro_abi_version.")
    version = try
        Int(ccall(abi_ptr, Cint, ()))
    catch err
        return fail!("Ciro: ciro_abi_version() failed at $path " *
                     "($(sprint(showerror, err))).")
    end
    version == _EXPECTED_ABI_VERSION ||
        return fail!("Ciro: native library ABI version $version at $path does " *
                     "not match expected $_EXPECTED_ABI_VERSION.")

    syms = try
        (init_engine = _dlsym(handle, :init_engine),
         cleanup_engine = _dlsym(handle, :cleanup_engine),
         queue_multishot_accept = _dlsym(handle, :queue_multishot_accept),
         queue_write = _dlsym(handle, :queue_write),
         queue_wakeup_read = _dlsym(handle, :queue_wakeup_read),
         wake_engine = _dlsym(handle, :wake_engine),
         submit_pending = _dlsym(handle, :submit_pending),
         wait_completion = _dlsym(handle, :wait_completion),
         poll_completion = _dlsym(handle, :poll_completion),
         get_conn_op_type = _dlsym(handle, :get_conn_op_type),
         accept_and_queue_read = _dlsym(handle, :accept_and_queue_read),
         queue_read_reuse = _dlsym(handle, :queue_read_reuse),
         get_conn_buffer_size = _dlsym(handle, :get_conn_buffer_size),
         create_connection = _dlsym(handle, :create_connection),
         free_connection = _dlsym(handle, :free_connection),
         get_conn_buffer = _dlsym(handle, :get_conn_buffer))
    catch err
        return fail!("Ciro: native library at $path is missing symbols " *
                     "($(sprint(showerror, err))).")
    end

    _API.handle = handle
    _API.abi_version = abi_ptr
    _API.init_engine = syms.init_engine
    _API.cleanup_engine = syms.cleanup_engine
    _API.queue_multishot_accept = syms.queue_multishot_accept
    _API.queue_write = syms.queue_write
    _API.queue_wakeup_read = syms.queue_wakeup_read
    _API.wake_engine = syms.wake_engine
    _API.submit_pending = syms.submit_pending
    _API.wait_completion = syms.wait_completion
    _API.poll_completion = syms.poll_completion
    _API.get_conn_op_type = syms.get_conn_op_type
    _API.accept_and_queue_read = syms.accept_and_queue_read
    _API.queue_read_reuse = syms.queue_read_reuse
    _API.get_conn_buffer_size = syms.get_conn_buffer_size
    _API.create_connection = syms.create_connection
    _API.free_connection = syms.free_connection
    _API.get_conn_buffer = syms.get_conn_buffer
    _NATIVE_ABI[] = version
    _LIB_AVAILABLE[] = true
    return nothing
end

function __init__()
    if Sys.islinux()
        override = get(ENV, "CIRO_LIB_PATH", "")
        jll_path = isempty(override) ? _jll_native_path() : ""
        path, source = _native_candidate(override, true, jll_path)
        _LIB_PATH[] = path
        _LIB_SOURCE[] = source
    else
        _LIB_PATH[] = ""
        _LIB_SOURCE[] = :none
    end
    _load_native!()
    if !_LIB_AVAILABLE[] && Sys.islinux() && !isempty(_NATIVE_ERROR[])
        @warn _NATIVE_ERROR[] *
              "\nbackend=:auto will use the portable :sockets backend."
    end
    return nothing
end

"""Whether the native io_uring backend can be used on this platform."""
@inline io_uring_available()::Bool = Sys.islinux() && _LIB_AVAILABLE[]

"""ABI version reported by the loaded native library (0 when unavailable)."""
abi_version()::Int = _NATIVE_ABI[]

"""Human-readable reason why the native io_uring library is unavailable."""
function native_library_error()::String
    _LIB_AVAILABLE[] && return ""
    isempty(_NATIVE_ERROR[]) || return _NATIVE_ERROR[]
    return _missing_native_message()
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
