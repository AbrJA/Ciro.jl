# Local BinaryBuilder recipe for testing the native io_uring library:
#   julia --project=/path/to/bb-env lib/build_tarballs.jl x86_64-linux-gnu --deploy=local --verbose
# The canonical recipe is merged in Yggdrasil (C/Ciro/build_tarballs.jl); it
# pins the libciro-vX.Y.Z tag commit with `tag = "libciro-v$(version)"`.
# This local copy uses DirectorySource for testing the working tree.

using BinaryBuilder

# Native library versions are independent from Ciro.jl package releases; the
# major tracks ABI compatibility (first public ABI = 1). Yggdrasil pins a
# libciro-vX.Y.Z tag commit, not a Ciro.jl release tag.
name = "Ciro"
version = v"1.0.0"

sources = [
    DirectorySource(@__DIR__; target="lib"),
]

script = raw"""
cd ${WORKSPACE}/srcdir/lib
make clean
make install prefix=${prefix} DLEXT=${dlext} CC=${CC} \
    URING_CFLAGS="-I${includedir}" URING_LIBS="-L${libdir} -luring-ffi"
"""

platforms = supported_platforms()
# io_uring is Linux-only; Windows/macOS use the pure-Julia Sockets backend in Ciro.jl.
filter!(p -> Sys.islinux(p), platforms)

products = [
    LibraryProduct("libciro", :libciro),
]

dependencies = [
    # 2.8 is the oldest Liburing_jll release with artifacts for all Linux platforms.
    Dependency("Liburing_jll"; compat="2.8"),
]

# liburing headers require C11 <stdatomic.h>, missing in the default GCC 4.8.5.
# The local DirectorySource only includes lib/ (no LICENSE); the Yggdrasil
# recipe uses GitSource of the whole repo so the license audit finds LICENSE.
build_tarballs(ARGS, name, version, sources, script, platforms, products, dependencies;
               julia_compat="1.10", preferred_gcc_version=v"5", require_license=false)
