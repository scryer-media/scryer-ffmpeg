#!/bin/sh
# Build the Linux toolchain from the pinned sources in sources.txt into one
# prefix: GCC, mold and LLVM.
#
#   scryer/linux/toolchain.sh [--src-dir DIR] [--prefix DIR] [--build-root DIR]
#                             [--jobs N] [NAME]...
#
# NAME is gcc, mold or llvm; by default all three, in that order (mold's C
# parts and LLVM are built by the new GCC, and LLVM is linked with mold).
# mold-vendor goes before them and is never run by default.
#
#   mold-vendor  the one step with network access. Downloads the Rust
#         release sources.txt pins and checks its SHA-256, runs cargo vendor
#         --locked on mold's own Cargo.lock into SRC/mold-vendor, and checks
#         that the git trees Cargo fetched are the commits sources.txt
#         records. The source folder must be writable.
#   gcc   C and C++ only. clang links its libstdc++, libgcc and C runtime
#         start files; the plugin-api.h it installs builds LLVM's linker
#         plugin.
#   mold  the linker, for the machine's architecture only, built by Cargo
#         offline from SRC/mold-vendor. Rust is unpacked from the checked
#         tarball into the build tree and removed with it; nothing of it is
#         installed. The new GCC compiles mold's C parts and links the
#         executable.
#   llvm  clang, the LLVMgold.so linker plugin mold loads for link-time
#         optimisation, and llvm-ar, llvm-nm and llvm-ranlib, which index
#         bitcode archive members. The machine's architecture, and NVPTX,
#         which compiles ffmpeg's CUDA filters; release; no tests or docs.
#         The programs link libstdc++ static; LLVMgold.so loads the new
#         GCC's libstdc++.so.6 from PREFIX/lib64.
#
# The toolchain builds for the machine it runs on: x86_64 or aarch64
# (uname -m). clang finds the new GCC through PREFIX/bin/<triple>.cfg
# (x86_64-unknown-linux-gnu.cfg or aarch64-unknown-linux-gnu.cfg), and builds
# non-PIE executables by default, as GCC does.
#
# Sources come from fetch.sh --platform toolchain, and mold's crates and the
# Rust release from mold-vendor (default .build/deps/src).
# The prefix defaults to /opt/scryer-toolchain, where linux/Dockerfile's
# image looks for it. Build trees go under --build-root, default
# .build/toolchain-build, and each is removed once its output is installed.
# Memory bounds --jobs for llvm: compiling clang took more than 8 GB at 12
# jobs and fitted at 6.
# Runs in linux/Dockerfile's image, with no network except mold-vendor.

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

# The machine's architecture: GCC's target triple, as its install folders
# name it; clang's and Rust's triple; LLVM's target; the Rust release's line
# in sources.txt; and mold's target feature.
case "$(uname -m)" in
    x86_64)
        gcc_triple=x86_64-pc-linux-gnu
        triple=x86_64-unknown-linux-gnu
        llvm_target=X86
        rust_pin=rust
        mold_target=x86_64
        ;;
    aarch64)
        gcc_triple=aarch64-unknown-linux-gnu
        triple=aarch64-unknown-linux-gnu
        llvm_target=AArch64
        rust_pin=rust-aarch64
        mold_target=arm64
        ;;
    *) echo "unsupported architecture: $(uname -m)" >&2; exit 2 ;;
esac
# Cargo's linker setting for that triple.
cargo_linker=CARGO_TARGET_$(echo "$triple" | tr 'a-z-' 'A-Z_')_LINKER
mkdir -p "$build_root"

src_of() {
    d="$src_dir/$1"
    [ -d "$d" ] || { echo "$1: no source at $d; run fetch.sh --platform toolchain" >&2; exit 1; }
    echo "$d"
}

# The url, tag and commit of NAME's line in sources.txt.
pin() {
    p=$(grep -v '^[[:space:]]*\(#\|$\)' "$here/../sources.txt" | awk -v n="$1" '$1 == n { print $2, $3, $4; exit }')
    [ -n "$p" ] || { echo "$1: not in sources.txt" >&2; exit 1; }
    echo "$p"
}

# The Rust release tarball, kept with the sources, and its check against the
# SHA-256 sources.txt records in its commit column.
rust_tarball() {
    set -- $(pin "$rust_pin")
    echo "$src_dir/${1##*/}"
}
check_rust() {
    set -- $(pin "$rust_pin")
    want=${3#sha256:}
    got=$(sha256sum "$(rust_tarball)" | cut -d' ' -f1)
    if [ "$got" != "$want" ]; then
        echo "$rust_pin: $(rust_tarball) has sha256 $got, expected $want" >&2
        exit 1
    fi
}

# rustc, Cargo and the machine's standard library from the checked tarball,
# installed in DIR.
install_rust() {
    check_rust
    set -- "$1" $(pin "$rust_pin")
    base=$(basename "$2" .tar.xz)
    rm -rf "$1" "$1.unpack"
    mkdir -p "$1.unpack"
    tar -xJf "$(rust_tarball)" -C "$1.unpack" "$base/install.sh" "$base/components" \
        "$base/rust-installer-version" "$base/rustc" "$base/cargo" \
        "$base/rust-std-$triple"
    "$1.unpack/$base/install.sh" --prefix="$1" --disable-ldconfig \
        --components=rustc,cargo,rust-std-$triple > /dev/null
    rm -rf "$1.unpack"
    "$1/bin/rustc" --version
    "$1/bin/cargo" --version
}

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

# The commit Cargo checked out at DIR, which must be NAME's in sources.txt.
check_checkout() {
    set -- "$1" "$2" $(pin "$2")
    got=$(git -C "$1" rev-parse HEAD)
    if [ "$got" != "$5" ]; then
        echo "$2: Cargo checked out $got at $1, expected $5" >&2
        exit 1
    fi
    echo "$2 $4 $got"
}

build_mold_vendor() {
    s=$(src_of mold)
    t=$(rust_tarball)
    if [ ! -f "$t" ]; then
        set -- $(pin "$rust_pin")
        curl -fsSL --proto '=https' --tlsv1.2 -o "$t.part" "$1"
        mv "$t.part" "$t"
    fi
    r="$build_root/rust"
    home="$build_root/cargo-home"
    v="$src_dir/mold-vendor"
    install_rust "$r"
    rm -rf "$home" "$v"
    CARGO_HOME=$home "$r/bin/cargo" vendor --locked --manifest-path "$s/Cargo.toml" "$v" > /dev/null
    # Cargo checks mimalloc_rust out once, at the commit Cargo.lock names,
    # with the two submodules that commit records.
    set -- "$home"/git/checkouts/mimalloc_rust-*/*
    if [ $# -ne 1 ] || [ ! -d "$1" ]; then
        echo "mimalloc_rust: expected one Cargo checkout, found: $*" >&2
        exit 1
    fi
    check_checkout "$1" mimalloc_rust
    check_checkout "$1/libmimalloc-sys/c_src/mimalloc/v2" mimalloc-v2
    check_checkout "$1/libmimalloc-sys/c_src/mimalloc/v3" mimalloc-v3
    rm -rf "$home" "$r"
}

build_mold() {
    s=$(src_of mold)
    v="$src_dir/mold-vendor"
    [ -d "$v" ] || { echo "mold: no crates at $v; run toolchain.sh mold-vendor" >&2; exit 1; }
    b="$build_root/mold"
    r="$b/rust"
    rm -rf "$b"
    mkdir -p "$b"
    install_rust "$r"
    # Crates come only from the vendored tree, and mimalloc_rust only at the
    # commit in sources.txt: a lock file that names another fails here.
    set -- $(pin mimalloc_rust)
    printf '%s\n' '[source.crates-io]' 'replace-with = "vendored"' '' \
        "[source.\"git+$1?rev=$3\"]" "git = \"$1\"" "rev = \"$3\"" 'replace-with = "vendored"' '' \
        '[source.vendored]' "directory = \"$v\"" > "$b/config.toml"
    env CARGO_HOME="$b/cargo-home" RUSTC="$r/bin/rustc" CC="$prefix/bin/gcc" \
        "$cargo_linker=$prefix/bin/gcc" \
        CARGO_PROFILE_RELEASE_STRIP=symbols \
        "$r/bin/cargo" build --release --locked --offline --config "$b/config.toml" \
        --manifest-path "$s/Cargo.toml" --target-dir "$b/target" -j "$jobs" \
        -p mold-cli --no-default-features --features $mold_target
    # The layout mold's install-mold.sh makes, without the manual.
    mkdir -p "$prefix/bin" "$prefix/lib/mold" "$prefix/libexec/mold"
    install -m 755 "$b/target/release/mold" "$prefix/bin/mold"
    install -m 755 "$b/target/release/mold-wrapper.so" "$prefix/lib/mold/mold-wrapper.so"
    strip --strip-unneeded "$prefix/lib/mold/mold-wrapper.so"
    ln -sf mold "$prefix/bin/ld.mold"
    ln -sf ../../bin/mold "$prefix/libexec/mold/ld"
    "$prefix/bin/mold" --version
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
        -DLLVM_ENABLE_PROJECTS=clang "-DLLVM_TARGETS_TO_BUILD=$llvm_target;NVPTX" \
        -DLLVM_DEFAULT_TARGET_TRIPLE=$triple \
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
        > "$prefix/bin/$triple.cfg"
}

for name in "$@"; do
    case "$name" in
        gcc|mold|llvm|mold-vendor) ;;
        *) echo "unknown tool: $name" >&2; exit 2 ;;
    esac
    # mold-vendor installs nothing and runs without the prefix mounted.
    [ "$name" = mold-vendor ] || mkdir -p "$prefix"
    start=$(date +%s)
    "build_$(echo "$name" | tr - _)"
    echo "TIME $name $(( $(date +%s) - start ))s ok"
done
