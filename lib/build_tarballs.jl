# Local BinaryBuilder recipe for testing the native io_uring library:
#   julia --project=/path/to/bb-env lib/build_tarballs.jl x86_64-linux-gnu --deploy=local --verbose
# The canonical recipe for General registration lives in Yggdrasil (C/Ciro/build_tarballs.jl)
# and pins a GitSource commit instead of this local DirectorySource.

using BinaryBuilder

name = "Ciro"
version = v"0.1.0"

sources = [
    DirectorySource(@__DIR__; target="lib"),
]

script = raw"""
cd ${WORKSPACE}/srcdir/lib
make clean
make install prefix=${prefix} DLEXT=${dlext} CC=${CC} ARCH_FLAGS= \
    URING_CFLAGS="-I${prefix}/include" URING_LIBS="-L${prefix}/lib -luring"
"""

# io_uring is Linux-only; Windows/macOS use the pure-Julia Sockets backend.
platforms = supported_platforms(; exclude = p -> !Sys.islinux(p))

products = [
    LibraryProduct("libciro", :libciro),
]

dependencies = [
    Dependency("Liburing_jll"),
]

# The local DirectorySource only includes lib/ (no LICENSE); the Yggdrasil
# recipe uses GitSource of the whole repo so the license audit finds LICENSE.
build_tarballs(ARGS, name, version, sources, script, platforms, products, dependencies;
               julia_compat="1.10", preferred_gcc_version=v"8", require_license=false)
