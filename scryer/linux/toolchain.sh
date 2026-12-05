#!/bin/sh
# Build the Linux toolchain from the pinned sources in sources.txt into one
# prefix: GCC, mold and LLVM.
#
#   scryer/linux/toolchain.sh [--src-dir DIR] [--prefix DIR] [--build-root DIR]
#                             [--jobs N] [NAME]...
#
# NAME is gcc, mold or llvm; by default all three, in that order (mold and
# LLVM are built by the new GCC, and LLVM is linked with mold).
#
#   gcc   C and C++ only. clang links its libstdc++, libgcc and C runtime
#         start files; the plugin-api.h it installs builds LLVM's linker
#         plugin.
#   mold  the linker. libstdc++ linked static.
#   llvm  clang, the LLVMgold.so linker plugin mold loads for link-time
#         optimisation, and llvm-ar, llvm-nm and llvm-ranlib, which index
#         bitcode archive members. X86 only; release; no tests or docs. The
#         programs link libstdc++ static; LLVMgold.so loads the new GCC's
#         libstdc++.so.6 from PREFIX/lib64.
#
# clang finds the new GCC through PREFIX/bin/x86_64-unknown-linux-gnu.cfg,
# and builds non-PIE executables by default, as GCC does.
#
# Sources come from fetch.sh --platform toolchain (default .build/deps/src).
# The prefix defaults to /opt/scryer-toolchain, where linux/Dockerfile's
# image looks for it. Build trees go under --build-root, default
# .build/toolchain-build, and each is removed once its output is installed.
# Memory bounds --jobs for llvm: compiling clang took more than 8 GB at 12
# jobs and fitted at 6.
# Runs in linux/Dockerfile's image, with no network.

set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
src_dir="$root/.build/deps/src"
prefix=/opt/scryer-toolchain
build_root="$root/.build/toolchain-build"
jobs=

while [ $# -gt 0 ]; do
    case "$1" in
        --src-dir) src_dir=$2; shift 2 ;;
        --prefix) prefix=$2; shift 2 ;;
        --build-root) build_root=$2; shift 2 ;;
        --jobs) jobs=$2; shift 2 ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) break ;;
    esac
done
[ $# -gt 0 ] || set -- gcc mold llvm
[ -n "$jobs" ] || jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
mkdir -p "$prefix" "$build_root"

src_of() {
    d="$src_dir/$1"
    [ -d "$d" ] || { echo "$1: no source at $d; run fetch.sh --platform toolchain" >&2; exit 1; }
    echo "$d"
}

# GCC's target triple and major version, as its install folders name them.
gcc_triple=x86_64-pc-linux-gnu

build_gcc() {
    s=$(src_of gcc)
    b="$build_root/gcc"
    rm -rf "$b"
    mkdir -p "$b"
    # Built once by gcc-toolset-14; the runtime libraries are then compiled
    # by the new compiler itself.
    (cd "$b" && CC=gcc CXX=g++ CFLAGS=-O2 CXXFLAGS=-O2 "$s/configure" \
        --prefix="$prefix" --build=$gcc_triple --host=$gcc_triple --target=$gcc_triple \
        --enable-languages=c,c++ --disable-bootstrap --disable-multilib \
        --disable-nls --disable-werror --without-isl --with-gcc-major-version-only \
        --disable-libsanitizer --disable-libgomp --disable-libitm --disable-libvtv \
        --disable-libssp --disable-libquadmath)
    make -C "$b" -j "$jobs"
    make -C "$b" install-strip
    rm -rf "$b"
}

build_mold() {
    s=$(src_of mold)
    b="$build_root/mold"
    rm -rf "$b"
    cmake -S "$s" -B "$b" -G Ninja -DCMAKE_BUILD_TYPE=Release \
        "-DCMAKE_INSTALL_PREFIX=$prefix" \
        "-DCMAKE_C_COMPILER=$prefix/bin/gcc" "-DCMAKE_CXX_COMPILER=$prefix/bin/g++" \
        -DCMAKE_EXE_LINKER_FLAGS=-static-libgcc \
        -DMOLD_MOSTLY_STATIC=ON -DBUILD_TESTING=OFF
    cmake --build "$b" -j "$jobs"
    cmake --install "$b" --strip
    rm -rf "$b"
}

build_llvm() {
    s=$(src_of llvm-project)
    b="$build_root/llvm"
    major=$("$prefix/bin/gcc" -dumpversion)
    gcc_dir="$prefix/lib/gcc/$gcc_triple/$major"
    rm -rf "$b"
    # mold from PATH (PREFIX/bin) links LLVM. Make, not Ninja: LLVM's
    # build rules need a newer Ninja than AlmaLinux 8's 1.8.
    PATH="$prefix/bin:$PATH" cmake -S "$s/llvm" -B "$b" -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release \
        "-DCMAKE_INSTALL_PREFIX=$prefix" \
        "-DCMAKE_C_COMPILER=$prefix/bin/gcc" "-DCMAKE_CXX_COMPILER=$prefix/bin/g++" \
        -DLLVM_USE_LINKER=mold \
        "-DCMAKE_EXE_LINKER_FLAGS=-static-libstdc++ -static-libgcc" \
        '-DCMAKE_INSTALL_RPATH=$ORIGIN/../lib64' \
        -DLLVM_ENABLE_PROJECTS=clang -DLLVM_TARGETS_TO_BUILD=X86 \
        -DLLVM_DEFAULT_TARGET_TRIPLE=x86_64-unknown-linux-gnu \
        "-DLLVM_BINUTILS_INCDIR=$gcc_dir/plugin/include" \
        -DLLVM_ENABLE_ASSERTIONS=OFF -DLLVM_ENABLE_BINDINGS=OFF \
        -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF \
        -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_LIBPFM=OFF -DLLVM_ENABLE_CURL=OFF \
        -DLLVM_ENABLE_HTTPLIB=OFF \
        -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF \
        -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_DOCS=OFF \
        -DCLANG_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_DOCS=OFF \
        -DCLANG_ENABLE_STATIC_ANALYZER=OFF -DCLANG_PLUGIN_SUPPORT=OFF \
        -DCLANG_DEFAULT_PIE_ON_LINUX=OFF \
        "-DLLVM_DISTRIBUTION_COMPONENTS=clang;clang-resource-headers;LLVMgold;llvm-ar;llvm-ranlib;llvm-nm"
    PATH="$prefix/bin:$PATH" make -C "$b" -j "$jobs" distribution
    PATH="$prefix/bin:$PATH" make -C "$b" install-distribution-stripped
    rm -rf "$b"
    # clang and clang++ take the new GCC's runtime and C++ library.
    echo "--gcc-install-dir=<CFGDIR>/../lib/gcc/$gcc_triple/$major" \
        > "$prefix/bin/x86_64-unknown-linux-gnu.cfg"
}

for name in "$@"; do
    case "$name" in
        gcc|mold|llvm) ;;
        *) echo "unknown tool: $name" >&2; exit 2 ;;
    esac
    start=$(date +%s)
    "build_$name"
    echo "TIME $name $(( $(date +%s) - start ))s ok"
done
