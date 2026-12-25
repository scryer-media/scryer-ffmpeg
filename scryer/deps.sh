#!/bin/sh
# Build the libraries ffmpeg links: static, library only (no command line
# tools, tests, docs or examples), into a private prefix.
#
#   scryer/deps.sh [--src-dir DIR] [--prefix DIR] [--build-root DIR]
#                  [--platform macos|linux|windows] [--jobs N] [NAME]...
#
# NAME is one of the libraries below; by default every one the platform
# needs:
#
#   macos    svtav1 aom x265 x264 opus dav1d zimg leptonica tesseract, and on
#            x86_64 nasm first: the assembler, for the build only
#   linux    the same libraries, plus zlib nvcodec vulkan_headers libdrm libva libvpl
#   windows  the same libraries, plus zlib nvcodec vulkan_headers amf libvpl
#
# less any build.conf leaves out on the machine's architecture
# (<PLATFORM>_<ARCH>_WITHOUT; libvpl on Linux aarch64). The --container set
# below is not filtered.
#
# --container builds for the worker's container image (Linux only,
# container/Dockerfile): the linux set with libdrm_shared in place of
# libdrm, plus the GPU user space the image ships, built shared with a
# RUNPATH of PREFIX/lib so no loader configuration is needed where it runs:
#
#   container  zlib nvcodec vulkan_headers libdrm_shared libva libvpl
#              svtav1 aom x265 x264 opus dav1d zimg leptonica tesseract gmmlib
#              media_driver vpl_gpu_rt directx_headers mesa vulkan_loader
#
# The static standalone builds never take these paths. The libraries built
# shared there (libdrm_shared, libva and the GPU user space) are compiled by
# the build host's cc and c++ without link-time optimisation; everything
# else uses the platform's toolchain from build.conf.
#
# Sources come from fetch.sh (default .build/deps/src) and must already be
# fetched and verified. The prefix defaults to .build/deps/prefix; build.sh
# reads it with --deps-prefix. Build trees go under --build-root, default
# .build/deps/build. Each library's wall time is printed.
#
# dav1d, libdrm and libva build with meson, run from its pinned checkout
# (sources.txt) with the host's python3; it is never installed.
#
# macOS on x86_64 has no nasm: it is built from its pinned release tarball
# into PREFIX/bin, which goes first on PATH here and in build.sh. The build
# machine's own nasm, if it has one, is never used there.
#
# Runs on macOS (arm64 and x86_64), Linux (x86_64 and aarch64) and Windows
# (x86_64), and builds for the machine's own architecture. On macOS every
# library is compiled for build.conf's MACOS_<ARCH>_DEPLOYMENT_TARGET. On
# Windows it runs in MSYS2's bash with the UCRT64 tools (cmake, ninja, nasm,
# python3, make), the MSVC x64 environment imported (vcvars64: INCLUDE and
# LIB) and clang-cl, lld-link and llvm-lib from the LLVM release build.conf's
# WINDOWS_LLVM names first on PATH.

set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
src_dir="$root/.build/deps/src"
prefix="$root/.build/deps/prefix"
build_root="$root/.build/deps/build"
platform=
jobs=
# Inherited by the per-library child (--one) through the environment.
container=${SCRYER_DEPS_CONTAINER:-0}

while [ $# -gt 0 ]; do
    case "$1" in
        --container) container=1; shift ;;
        --src-dir) src_dir=$2; shift 2 ;;
        --prefix) prefix=$2; shift 2 ;;
        --build-root) build_root=$2; shift 2 ;;
        --platform) platform=$2; shift 2 ;;
        --jobs) jobs=$2; shift 2 ;;
        --one) break ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) break ;;
    esac
done
if [ -z "$platform" ]; then
    case "$(uname -s)" in
        Darwin) platform=macos ;;
        Linux) platform=linux ;;
        MINGW*|MSYS*|CYGWIN*) platform=windows ;;
        *) echo "unknown host; pass --platform" >&2; exit 2 ;;
    esac
fi
SCRYER_DEPS_CONTAINER=$container
export SCRYER_DEPS_CONTAINER
if [ "$container" = 1 ]; then
    [ "$platform" = linux ] || { echo "--container builds for linux only" >&2; exit 2; }
    [ $# -gt 0 ] || set -- zlib nvcodec vulkan_headers libdrm_shared libva libvpl \
        svtav1 aom x265 x264 opus dav1d zimg leptonica tesseract \
        gmmlib media_driver vpl_gpu_rt directx_headers mesa \
        vulkan_loader
fi
defaults=0
if [ $# -eq 0 ]; then
    defaults=1
    case "$platform" in
        macos)
            set -- svtav1 aom x265 x264 opus dav1d zimg leptonica tesseract
            [ "$(uname -m)" != x86_64 ] || set -- nasm "$@" ;;
        linux) set -- zlib nvcodec vulkan_headers libdrm libva libvpl svtav1 aom x265 x264 opus dav1d zimg leptonica tesseract ;;
        windows) set -- zlib nvcodec vulkan_headers amf libvpl svtav1 aom x265 x264 opus dav1d zimg leptonica tesseract ;;
        *) echo "unknown platform: $platform" >&2; exit 2 ;;
    esac
fi
[ -n "$jobs" ] || jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)

mkdir -p "$prefix" "$build_root"

# The nasm built below, on the one machine that builds it.
if [ "$platform" = macos ] && [ "$(uname -m)" = x86_64 ]; then
    PATH="$prefix/bin:$PATH"
    export PATH
fi

# Every library: release, static, unused sections removable at link time.
CFLAGS_SECTIONS="-ffunction-sections -fdata-sections"
# Source paths in assertion strings are relative, so the binary carries no
# path from the build machine. On Windows the compiler sees C:/ paths, not
# MSYS2's /c/ ones.
native_path() {
    if [ "$platform" = windows ]; then cygpath -m "$1"; else echo "$1"; fi
}
CFLAGS_PATHS="-ffile-prefix-map=$(native_path "$src_dir")/= -ffile-prefix-map=$(native_path "$build_root")/="
# build.conf's setting KEY for the platform, read literally.
conf() {
    sed -n "s/^$(echo "$platform" | tr '[:lower:]' '[:upper:]')_$1=//p" "$here/build.conf" | head -n 1
}
# The default set less the libraries build.conf leaves out on this machine's
# architecture; libraries named on the command line are built as asked.
if [ "$defaults" = 1 ]; then
    skip=" $(conf "$(uname -m | tr '[:lower:]' '[:upper:]')_WITHOUT") "
    for name in "$@"; do
        shift
        case "$skip" in *" $name "*) ;; *) set -- "$@" "$name" ;; esac
    done
fi
# The oldest macOS this architecture's build runs on. The compiler, CMake,
# meson and x264's configure all take it from the environment. A call to
# something newer than it, without a check at run time, is an error, as
# ffmpeg's configure makes it for ffmpeg.
if [ "$platform" = macos ]; then
    target_key="$(uname -m | tr '[:lower:]' '[:upper:]')_DEPLOYMENT_TARGET"
    MACOSX_DEPLOYMENT_TARGET=$(conf "$target_key")
    [ -n "$MACOSX_DEPLOYMENT_TARGET" ] || { echo "build.conf has no MACOS_$target_key" >&2; exit 1; }
    export MACOSX_DEPLOYMENT_TARGET
    CFLAGS_SECTIONS="$CFLAGS_SECTIONS -Werror=partial-availability"
fi
# Link-time optimisation, when build.conf sets it for the platform: the
# libraries are compiled to bitcode and optimised with ffmpeg at its link.
lto=$(conf LTO)
CFLAGS_LTO=
[ -z "$lto" ] || CFLAGS_LTO="-flto=$lto"
# Windows: the MSVC ABI, as build.conf's WINDOWS_TOOLCHAIN for ffmpeg.
# clang-cl compiles, lld-link links, llvm-lib archives (it indexes bitcode),
# with the static C runtime. clang-cl spells the sections flags -Gy -Gw and
# takes the prefix maps through -clang:. Flags use - rather than /, which
# MSYS2 would rewrite as a path.
if [ "$platform" = windows ]; then
    if [ -z "${INCLUDE:-}" ] || [ -z "${LIB:-}" ]; then
        echo "INCLUDE and LIB are not set: import the MSVC environment (vcvars64) first" >&2
        exit 1
    fi
    # The LLVM release build.conf pins (WINDOWS_LLVM): ffmpeg's link reads
    # the libraries' bitcode with that release's linker.
    llvm=$(conf LLVM)
    for t in clang-cl lld-link; do
        case "$("$t" --version 2>/dev/null | head -n 1)" in
            *" $llvm "*) ;;
            *) echo "$t on PATH is not LLVM $llvm (build.conf WINDOWS_LLVM): put that release's bin folder first on PATH" >&2; exit 1 ;;
        esac
    done
    CFLAGS_SECTIONS="-Gy -Gw"
    CFLAGS_PATHS="-clang:-ffile-prefix-map=$(native_path "$src_dir")/= -clang:-ffile-prefix-map=$(native_path "$build_root")/="
    # CMake and meson take the compilers and archiver from the environment,
    # meson its linker too.
    CC=clang-cl CXX=clang-cl AR=llvm-lib CC_LD=lld-link CXX_LD=lld-link
    export CC CXX AR CC_LD CXX_LD
fi
# CMake takes these from the environment on a first configure.
CFLAGS="$CFLAGS_SECTIONS $CFLAGS_PATHS $CFLAGS_LTO"
CXXFLAGS="$CFLAGS_SECTIONS $CFLAGS_PATHS $CFLAGS_LTO"
export CFLAGS CXXFLAGS
# The platform's compiler, linker and archive tools, when build.conf names
# them. CMake and meson take the compilers, meson the archiver, from the
# environment; CMake gets the archive tools as cache entries (cmake_tools).
# Bitcode members need the LLVM archive tools: ar and ranlib from binutils
# would leave them out of the archive index.
for t in CC CXX AR NM RANLIB; do
    v=$(conf "$t")
    [ -z "$v" ] || { eval "$t=\$v"; export "$t"; }
done
LDFLAGS_LD=
ld=$(conf LD)
[ -z "$ld" ] || { LDFLAGS_LD="-fuse-ld=$ld"; LDFLAGS=$LDFLAGS_LD; export LDFLAGS; }
# Archives carry no member dates, so two builds give the same bytes.
ZERO_AR_DATE=1
SOURCE_DATE_EPOCH=0
export ZERO_AR_DATE SOURCE_DATE_EPOCH
# Libraries that build on others (libva on libdrm) find them in the prefix
# only, never in the system.
PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
PKG_CONFIG_PATH=
export PKG_CONFIG_LIBDIR PKG_CONFIG_PATH
# Container image: shared libraries find one another, and the drivers find
# theirs, through a RUNPATH of the prefix, which is the path they are
# installed at in the image. Meson and CMake take LDFLAGS from the
# environment on a first configure; the CMake builds also set it as their
# install RUNPATH (cmake_rpath).
LDFLAGS_CONTAINER="-Wl,-rpath,$prefix/lib -Wl,--enable-new-dtags -Wl,--as-needed -Wl,--gc-sections -Wl,-O1"
if [ "$container" = 1 ]; then
    LDFLAGS="$LDFLAGS_LD $LDFLAGS_CONTAINER"
    export LDFLAGS
fi
# The libraries the container image ships as shared objects are built with
# the build stage's own compiler, linker and archiver, without link-time
# optimisation: the C++ ones then need only the libstdc++ the image's base
# already has. The static libraries linked into ffmpeg keep the platform's
# toolchain.
system_toolchain() {
    unset CC CXX AR NM RANLIB
    CFLAGS_LTO=
    LDFLAGS_LD=
    CFLAGS="$CFLAGS_SECTIONS $CFLAGS_PATHS"
    CXXFLAGS="$CFLAGS_SECTIONS $CFLAGS_PATHS"
    LDFLAGS=$LDFLAGS_CONTAINER
    export CFLAGS CXXFLAGS LDFLAGS
}
cmake_rpath() {
    echo "-DCMAKE_INSTALL_RPATH=$prefix/lib" -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON
}
# The platform's archive tools, by path, for CMake.
cmake_tools() {
    [ -z "${AR:-}" ] || echo "-DCMAKE_AR=$(command -v "$AR")"
    [ -z "${NM:-}" ] || echo "-DCMAKE_NM=$(command -v "$NM")"
    [ -z "${RANLIB:-}" ] || echo "-DCMAKE_RANLIB=$(command -v "$RANLIB")"
}
# Words without spaces only: callers expand this unquoted.
cmake_common() {
    echo -G Ninja -DCMAKE_BUILD_TYPE=Release \
        "-DCMAKE_INSTALL_PREFIX=$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
        -DBUILD_SHARED_LIBS=OFF
    # The static C runtime (CMP0091 NEW where a project's minimum version
    # leaves it unset). CMake takes llvm-lib and lld-link from clang-cl's
    # folder; elsewhere it gets the platform's archive tools by path.
    if [ "$platform" = windows ]; then
        echo -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded -DCMAKE_POLICY_DEFAULT_CMP0091=NEW
    else
        cmake_tools
    fi
}
# meson runs from its pinned checkout (sources.txt) with the host's python3;
# it is never installed.
meson() {
    python3 "$src_dir/meson/meson.py" "$@"
}
# need_meson LIB: python3, ninja and the fetched meson checkout.
need_meson() {
    need python3 "$1" && need ninja "$1" || return 1
    [ -f "$src_dir/meson/meson.py" ] || { echo "$1: no meson at $src_dir/meson; run fetch.sh" >&2; return 1; }
}
meson_common() {
    echo --buildtype=release --default-library=static \
        "--prefix=$prefix" --libdir=lib
    # The static C runtime.
    [ "$platform" != windows ] || echo -Db_vscrt=mt
}

need() {
    command -v "$1" >/dev/null 2>&1 || { echo "$2: needs $1, which is not installed" >&2; return 1; }
}

# x86 assembly in SVT-AV1, aom, x265 and x264 needs nasm; Arm builds do not.
need_asm() {
    case "$(uname -m)" in
        x86_64|amd64|i?86) need nasm "$1" ;;
    esac
}

src_of() {
    d="$src_dir/$1"
    [ -d "$d" ] || { echo "$1: no source at $d; run fetch.sh" >&2; return 1; }
    echo "$d"
}

# A C++ library's pkg-config file names libstdc++ for a shared link. On
# Linux the binary carries libstdc++ itself, so the C++ runtime of the build
# host is never needed where it runs. On Windows the static C++ runtime
# comes with the static C runtime (-MT); no .pc file names one there. macOS
# uses the system libc++.
static_cxx_pc() {
    [ "$platform" = linux ] || return 0
    sed -e 's/-lstdc++/-Wl,-Bstatic -lstdc++ -Wl,-Bdynamic/' \
        -e 's/ -lgcc_s//g' "$1" > "$1.tmp"
    mv "$1.tmp" "$1"
}

# nasm, the assembler alone, for the machine that runs the build: none of the
# libraries' flags. It is compiled with its bundled zlib, not one it finds.
build_nasm() {
    need make nasm || return 1
    f="$src_dir/nasm.tar.xz"
    [ -f "$f" ] || { echo "nasm: no source at $f; run fetch.sh" >&2; return 1; }
    unset CFLAGS CXXFLAGS LDFLAGS
    b="$build_root/nasm"
    rm -rf "$b"
    mkdir -p "$b" "$prefix/bin"
    tar -xJf "$f" -C "$b" --strip-components 1
    (cd "$b" && ./configure --without-zlib)
    make -C "$b" -j "$jobs" nasm
    cp "$b/nasm" "$prefix/bin/nasm"
    "$prefix/bin/nasm" -v
}

build_svtav1() {
    need cmake svtav1 && need ninja svtav1 && need_asm svtav1 || return 1
    s=$(src_of svtav1) || return 1
    b="$build_root/svtav1"
    # SVT-AV1 writes its library to <source>/Bin unless told otherwise; keep
    # it in the build tree so the source stays untouched (and may be read-only).
    # clang-cl needs one file's CPU option set for it (see the included file).
    include=
    [ "$platform" != windows ] ||
        include="-DCMAKE_PROJECT_INCLUDE=$(native_path "$here/cmake/svtav1-clang-cl.cmake")"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b" $(cmake_common) ${include:+"$include"} \
        -DBUILD_APPS=OFF -DBUILD_TESTING=OFF -DSVT_AV1_LTO=OFF \
        -DEXCLUDE_HASH=ON -DREPRODUCIBLE_BUILDS=ON "-DCMAKE_OUTPUT_DIRECTORY=$b/Bin"
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
}

build_aom() {
    need cmake aom && need ninja aom && need_asm aom || return 1
    s=$(src_of aom) || return 1
    b="$build_root/aom"
    # aom records the source path relative to the build tree in the library
    # (aom_codec_build_config). A link beside the build tree keeps that
    # string, and so the binary, the same wherever the folders are.
    mkdir -p "$build_root"
    rm -f "$build_root/aom-src"
    ln -s "$s" "$build_root/aom-src"
    # The encoder only: AV1 sources decode through dav1d.
    # shellcheck disable=SC2046
    cmake -S "$build_root/aom-src" -B "$b" $(cmake_common) \
        -DENABLE_DOCS=0 -DENABLE_EXAMPLES=0 -DENABLE_TESTS=0 -DENABLE_TESTDATA=0 \
        -DENABLE_TOOLS=0 -DCONFIG_AV1_DECODER=0
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
}

# x265: 12-bit and 10-bit built without their C API, linked into the 8-bit
# library, then merged into one libx265.a that serves all three depths.
build_x265() {
    need cmake x265 && need ninja x265 && need_asm x265 || return 1
    s=$(src_of x265)/source || return 1
    b="$build_root/x265"
    lib="-DENABLE_SHARED=OFF -DENABLE_CLI=OFF -DENABLE_HDR10_PLUS=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5"
    # No libnuma: it would be one more shared library the binary needs.
    [ "$platform" != linux ] || lib="$lib -DENABLE_LIBNUMA=OFF"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b/12" $(cmake_common) $lib -DHIGH_BIT_DEPTH=ON -DMAIN12=ON -DEXPORT_C_API=OFF
    cmake --build "$b/12" -j "$jobs"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b/10" $(cmake_common) $lib -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF
    cmake --build "$b/10" -j "$jobs"
    mkdir -p "$b/8"
    # With MSVC's naming the static library is x265-static.lib, and the
    # merged one is x265.lib, which x265.pc's -lx265 names there.
    a=a in=libx265.a out=libx265.a
    [ "$platform" != windows ] || a=lib in=x265-static.lib out=x265.lib
    cp "$b/12/$in" "$b/8/libx265_main12.$a"
    cp "$b/10/$in" "$b/8/libx265_main10.$a"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b/8" $(cmake_common) $lib \
        "-DEXTRA_LIB=x265_main10.$a;x265_main12.$a" "-DEXTRA_LINK_FLAGS=-L$b/8" \
        -DLINKED_10BIT=ON -DLINKED_12BIT=ON
    cmake --build "$b/8" -j "$jobs"
    cmake --install "$b/8"
    case "$platform" in
        macos)
            libtool -static -o "$prefix/lib/libx265.a" "$b/8/libx265.a" "$b/8/libx265_main10.a" "$b/8/libx265_main12.a"
            ;;
        windows)
            # llvm-lib keeps members whose names repeat across the three
            # depths, and indexes their bitcode symbols.
            rm -f "$prefix/lib/$out"
            llvm-lib -nologo "-out:$(native_path "$prefix/lib/$out")" "$(native_path "$b/8/$in")" \
                "$(native_path "$b/8/libx265_main10.$a")" "$(native_path "$b/8/libx265_main12.$a")"
            ;;
        *)
            # An MRI script (GNU ar and llvm-ar); it keeps members whose
            # names repeat across the three depths. The script names native
            # paths: MSYS2 converts arguments, not what ar reads on standard
            # input.
            printf 'CREATE %s\nADDLIB %s\nADDLIB %s\nADDLIB %s\nSAVE\nEND\n' \
                "$(native_path "$prefix/lib/libx265.a")" "$(native_path "$b/8/libx265.a")" \
                "$(native_path "$b/8/libx265_main10.a")" "$(native_path "$b/8/libx265_main12.a")" | "${AR:-ar}" -M
            "${RANLIB:-ranlib}" "$prefix/lib/libx265.a"
            ;;
    esac
    static_cxx_pc "$prefix/lib/pkgconfig/x265.pc"
    # x265.pc leaves out -lpthread on purpose, but glibc before 2.34 keeps
    # threads and semaphores in libpthread, so a static link needs it named.
    # With MSVC it names no Windows library, but its thread pool reads the
    # registry (advapi32).
    private=
    case "$platform" in
        linux) private=-lpthread ;;
        windows) private=-ladvapi32 ;;
    esac
    if [ -n "$private" ]; then
        sed "s/^Libs.private:.*/& $private/" "$prefix/lib/pkgconfig/x265.pc" > "$prefix/lib/pkgconfig/x265.pc.tmp"
        mv "$prefix/lib/pkgconfig/x265.pc.tmp" "$prefix/lib/pkgconfig/x265.pc"
    fi
}

# x264: 8 and 10 bit in one library; no command line tool, OpenCL or input
# libraries. Its configure is its own script (bash), not autotools, and
# takes the compiler, flags and archive tools from the environment. On
# Windows it is compiled with clang's gcc-style driver for the MSVC ABI, as
# ffmpeg is (build.conf WINDOWS_TOOLCHAIN), not clang-cl, which x264's
# configure does not know; the archive is then x264.lib for ffmpeg's -lx264.
# Without link-time optimisation: compiled to bitcode, the library crashes
# in its first encode (seen with clang's thin LTO on macOS arm64).
build_x264() {
    need bash x264 && need make x264 && need_asm x264 || return 1
    s=$(src_of x264) || return 1
    b="$build_root/x264"
    rm -rf "$b"
    mkdir -p "$b"
    cc=${CC:-cc} ar=${AR:-ar} ranlib=${RANLIB:-ranlib} host= flags="$CFLAGS_SECTIONS $CFLAGS_PATHS"
    ldflags=${LDFLAGS:-}
    if [ "$platform" = windows ]; then
        # configure links its test programs. It adds GNU ld options for a
        # Windows host (-Wl,--image-base,<address> and others) that lld-link
        # does not take: it reads the address as an input file. The wrapper
        # drops them; nothing but those test programs is linked here.
        cc="$b/cc"
        cat > "$cc" <<'WRAP'
#!/bin/sh
for a do
    shift
    case "$a" in
        -Wl,--*) ;;
        *) set -- "$@" "$a" ;;
    esac
done
exec clang "$@"
WRAP
        chmod +x "$cc"
        ar=llvm-ar ranlib=llvm-ranlib host=--host=x86_64-w64-mingw32 ldflags=-fuse-ld=lld
        flags="-ffunction-sections -fdata-sections -fms-runtime-lib=static"
        flags="$flags -ffile-prefix-map=$(native_path "$src_dir")/= -ffile-prefix-map=$(native_path "$build_root")/="
    fi
    (cd "$b" && CC=$cc AR=$ar RANLIB=$ranlib CFLAGS=$flags LDFLAGS=$ldflags bash "$s/configure" \
        "--prefix=$prefix" "--libdir=$prefix/lib" $host \
        --enable-static --enable-pic --disable-cli --disable-opencl --disable-bashcompletion \
        --disable-avs --disable-lavf --disable-swscale --disable-ffms --disable-gpac --disable-lsmash \
        --bit-depth=all --chroma-format=all) || {
        [ ! -f "$b/config.log" ] || tail -n 60 "$b/config.log" >&2
        return 1
    }
    make -C "$b" -j "$jobs" lib-static
    make -C "$b" install-lib-static
    [ "$platform" != windows ] || cp "$prefix/lib/libx264.a" "$prefix/lib/x264.lib"
}

# zimg: the library behind the zscale filter. Built by scryer/cmake/zimg, a
# CMake project over zimg's sources, in place of its autotools build.
build_zimg() {
    need cmake zimg && need ninja zimg || return 1
    s=$(src_of zimg) || return 1
    b="$build_root/zimg"
    # shellcheck disable=SC2046
    cmake -S "$here/cmake/zimg" -B "$b" $(cmake_common) "-DZIMG_SOURCE=$(native_path "$s")"
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
    static_cxx_pc "$prefix/lib/pkgconfig/zimg.pc"
}

# Leptonica, the image library under Tesseract. It is handed pixels in
# memory, so none of the image file formats is built: no zlib, PNG, JPEG,
# TIFF, WebP, GIF or JPEG 2000 library is looked for.
build_leptonica() {
    need cmake leptonica && need ninja leptonica || return 1
    s=$(src_of leptonica) || return 1
    b="$build_root/leptonica"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b" $(cmake_common) -DSW_BUILD=OFF -DBUILD_PROG=OFF \
        -DENABLE_ZLIB=OFF -DENABLE_PNG=OFF -DENABLE_JPEG=OFF -DENABLE_TIFF=OFF \
        -DENABLE_WEBP=OFF -DENABLE_GIF=OFF -DENABLE_OPENJPEG=OFF
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
    # With MSVC's naming the library has its version in its name.
    [ "$platform" != windows ] || cp "$b"/src/leptonica-*.lib "$prefix/lib/leptonica.lib"
}

# Tesseract, the library alone, with its LSTM engine: the fast language data
# has nothing for the legacy one. No TIFF, libarchive, libcurl, OpenMP or
# debug window, and no tuning for the build machine; its SIMD code is picked
# at run time. The language data goes in a library beside it.
build_tesseract() {
    need cmake tesseract && need ninja tesseract || return 1
    s=$(src_of tesseract) || return 1
    b="$build_root/tesseract"
    # Tesseract's errcode.h defines __attribute__ away for a compiler that
    # does not define __GNUC__. clang-cl is one, and its own intrinsic headers
    # need the attribute, so the name is defined as itself there, which
    # errcode.h takes as already defined.
    attribute=
    [ "$platform" = windows ] && attribute=-DCMAKE_CXX_FLAGS_INIT=-D__attribute__=__attribute__
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b" $(cmake_common) ${attribute:+"$attribute"} \
        "-DLeptonica_DIR=$(native_path "$prefix")/lib/cmake/leptonica" \
        -DDISABLE_TIFF=ON -DDISABLE_ARCHIVE=ON -DDISABLE_CURL=ON -DOPENMP_BUILD=OFF \
        -DGRAPHICS_DISABLED=ON -DDISABLED_LEGACY_ENGINE=ON -DENABLE_NATIVE=OFF \
        -DBUILD_TRAINING_TOOLS=OFF -DBUILD_TESTS=OFF -DINSTALL_CONFIGS=OFF \
        -DENABLE_CCACHE=OFF -DENABLE_PRECOMPILED_HEADERS=OFF -DENABLE_NINJA_POOL=OFF \
        -DWIN32_MT_BUILD=ON
    cmake --build "$b" -j "$jobs" --target libtesseract
    mkdir -p "$prefix/include/tesseract" "$prefix/lib/pkgconfig"
    cp "$s"/include/tesseract/*.h "$b/include/tesseract/version.h" "$prefix/include/tesseract/"
    if [ "$platform" = windows ]; then
        cp "$b"/tesseract[0-9]*.lib "$prefix/lib/tesseract.lib"
    else
        cp "$b/libtesseract.a" "$prefix/lib/"
    fi
    tessdata_library
    case "$platform" in
        macos) private=-lc++ ;;
        linux) private="-lstdc++ -lpthread -lm" ;;
        windows) private="-lws2_32 -luser32 -lgdi32" ;;
    esac
    # Its own .pc names every optional library's flags; this one names what
    # was built.
    cat > "$prefix/lib/pkgconfig/tesseract.pc" <<PC
prefix=$prefix
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: tesseract
Description: Tesseract OCR with its language data
Version: $(tr -d '\r\n' < "$s/VERSION")
Libs: -L\${libdir} -lscryer_tessdata -ltesseract -lleptonica
Libs.private: $private
Cflags: -I\${includedir}
PC
    static_cxx_pc "$prefix/lib/pkgconfig/tesseract.pc"
}

# The language data tessdata/languages.txt lists, as a static library: an
# assembly file that includes each file, and the function that hands them to
# Tesseract. Compiled without link-time optimisation, as assembly has none.
# On Windows by clang's gcc-style driver, as x264 is.
tessdata_library() {
    data=$(src_of tessdata_fast) || return 1
    t="$build_root/tessdata"
    rm -rf "$t"
    mkdir -p "$t"
    cc=${CC:-cc} cxx=${CXX:-c++} ar=${AR:-ar} ranlib=${RANLIB:-ranlib} out=libscryer_tessdata.a
    flags="$CFLAGS_SECTIONS $CFLAGS_PATHS -O2"
    if [ "$platform" = windows ]; then
        cc=clang cxx=clang++ ar=llvm-ar ranlib=llvm-ranlib out=scryer_tessdata.lib
        flags="-ffunction-sections -fdata-sections -fms-runtime-lib=static -O2"
        flags="$flags -ffile-prefix-map=$(native_path "$src_dir")/= -ffile-prefix-map=$(native_path "$build_root")/="
    fi
    sum="shasum -a 256"
    ! command -v sha256sum >/dev/null 2>&1 || sum=sha256sum
    {
        echo '#if defined(__APPLE__)'
        echo '#define SYMBOL(name) _##name'
        echo '.section __TEXT,__const'
        echo '#elif defined(_WIN32)'
        echo '#define SYMBOL(name) name'
        echo '.section .rdata,"dr"'
        echo '#else'
        echo '#define SYMBOL(name) name'
        echo '.section .note.GNU-stack,"",%progbits'
        echo '.section .rodata,"a",%progbits'
        echo '#endif'
    } > "$t/data.S"
    grep -v '^[[:space:]]*\(#\|$\)' "$here/tessdata/languages.txt" > "$t/languages"
    while read -r code size sha256 _; do
        f="$data/$code.traineddata"
        [ -f "$f" ] || { echo "tessdata: no $f; run fetch.sh" >&2; return 1; }
        got=$($sum < "$f" | cut -d' ' -f1)
        [ "$got" = "$sha256" ] && [ "$(wc -c < "$f" | tr -d ' ')" = "$size" ] || {
            echo "tessdata: $code.traineddata is $got, expected $sha256" >&2
            return 1
        }
        echo ".globl SYMBOL(scryer_tessdata_$code)"
        echo ".balign 16"
        echo "SYMBOL(scryer_tessdata_$code):"
        echo ".incbin \"$code.traineddata\""
        echo "LANGUAGE($code, $size)" >> "$t/scryer_tessdata_table.h"
    done < "$t/languages" >> "$t/data.S"
    # shellcheck disable=SC2086
    "$cc" $flags "-I$(native_path "$data")" "-Wa,-I$(native_path "$data")" -c "$(native_path "$t/data.S")" -o "$(native_path "$t/data.o")"
    # shellcheck disable=SC2086
    "$cxx" $flags -std=c++17 "-I$(native_path "$prefix")/include" "-I$(native_path "$t")" \
        -c "$(native_path "$here/tessdata/scryer_tessdata.cpp")" -o "$(native_path "$t/scryer_tessdata.o")"
    rm -f "$prefix/lib/$out"
    "$ar" rc "$prefix/lib/$out" "$t/scryer_tessdata.o" "$t/data.o"
    "$ranlib" "$prefix/lib/$out"
    cp "$here/tessdata/scryer_tessdata.h" "$prefix/include/"
}

build_opus() {
    need cmake opus && need ninja opus || return 1
    s=$(src_of opus) || return 1
    b="$build_root/opus"
    # No deep PLC, DRED or OSCE: they need model data from outside the tree.
    # It picks its MSVC runtime itself: the static one.
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b" $(cmake_common) -DOPUS_STATIC_RUNTIME=ON \
        -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF -DOPUS_BUILD_SHARED_LIBRARY=OFF \
        -DOPUS_DRED=OFF -DOPUS_OSCE=OFF -DOPUS_CUSTOM_MODES=OFF \
        -DOPUS_INSTALL_PKG_CONFIG_MODULE=ON -DOPUS_INSTALL_CMAKE_CONFIG_MODULE=OFF
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
}

build_dav1d() {
    need_meson dav1d && need_asm dav1d || return 1
    s=$(src_of dav1d) || return 1
    b="$build_root/dav1d"
    # shellcheck disable=SC2046
    meson setup "$b" "$s" $(meson_common) \
        -Denable_tools=false -Denable_tests=false -Denable_examples=false -Denable_docs=false \
        "-Dc_args=$CFLAGS_SECTIONS $CFLAGS_PATHS $CFLAGS_LTO"
    ninja -C "$b" -j "$jobs"
    ninja -C "$b" install
    # meson names the static library libdav1d.a with every compiler; clang
    # reads ffmpeg's -ldav1d as dav1d.lib for the MSVC target.
    [ "$platform" != windows ] || cp "$prefix/lib/libdav1d.a" "$prefix/lib/dav1d.lib"
}

# --- Linux and Windows only ---------------------------------------------------

# zlib: macOS links the system's; elsewhere a static copy.
build_zlib() {
    need cmake zlib && need ninja zlib || return 1
    s=$(src_of zlib) || return 1
    b="$build_root/zlib"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b" $(cmake_common) \
        -DZLIB_BUILD_SHARED=OFF -DZLIB_BUILD_STATIC=ON -DZLIB_BUILD_TESTING=OFF
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
    # zlib names its static library libzs.lib with MSVC's naming; clang reads
    # ffmpeg's -lz as z.lib.
    [ "$platform" != windows ] || cp "$prefix/lib/libzs.lib" "$prefix/lib/z.lib"
}

# NVENC, NVDEC and CUDA headers; the driver libraries load at run time.
build_nvcodec() {
    need make nvcodec || return 1
    s=$(src_of nv-codec-headers) || return 1
    b="$build_root/nvcodec"
    # Its Makefile writes ffnvcodec.pc next to itself: work on a copy.
    rm -rf "$b"
    cp -R "$s" "$b"
    make -C "$b" "PREFIX=$prefix" install
}

# Vulkan headers only. ffmpeg loads the Vulkan loader at run time, and finds
# the headers through CPATH (build.sh).
build_vulkan_headers() {
    need cmake vulkan_headers || return 1
    s=$(src_of vulkan-headers) || return 1
    b="$build_root/vulkan-headers"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b" $(cmake_common) -DVULKAN_HEADERS_ENABLE_TESTS=OFF -DVULKAN_HEADERS_ENABLE_MODULE=OFF
    cmake --install "$b"
}

# AMF headers, as ffmpeg includes them (<AMF/core/...>); the runtime comes
# with the AMD driver.
build_amf() {
    s=$(src_of amf) || return 1
    mkdir -p "$prefix/include/AMF"
    cp -R "$s/amf/public/include/." "$prefix/include/AMF/"
}

# libdrm, core library only: libva-drm builds on it.
build_libdrm() {
    need_meson libdrm || return 1
    s=$(src_of libdrm) || return 1
    b="$build_root/libdrm"
    # shellcheck disable=SC2046
    meson setup "$b" "$s" $(meson_common) \
        -Dintel=disabled -Dradeon=disabled -Damdgpu=disabled -Dnouveau=disabled \
        -Dvmwgfx=disabled -Domap=disabled -Dexynos=disabled -Dfreedreno=disabled \
        -Dtegra=disabled -Dvc4=disabled -Detnaviv=disabled -Dcairo-tests=disabled \
        -Dman-pages=disabled -Dvalgrind=disabled -Dtests=false -Dudev=false \
        "-Dc_args=$CFLAGS_SECTIONS $CFLAGS_PATHS"
    ninja -C "$b" -j "$jobs"
    ninja -C "$b" install
}

# libva builds only as a shared library (its meson.build uses
# shared_library). The binary therefore needs libva.so.2 and libva-drm.so.2
# where it runs; the VA drivers come with them on any host that has a VA-API
# GPU stack.
build_libva() {
    need_meson libva || return 1
    [ "$container" != 1 ] || system_toolchain
    s=$(src_of libva) || return 1
    b="$build_root/libva"
    meson setup "$b" "$s" --buildtype=release "--prefix=$prefix" --libdir=lib \
        -Dwith_x11=no -Dwith_glx=no -Dwith_wayland=no -Dwith_win32=no \
        -Denable_docs=false \
        "-Dc_args=$CFLAGS_SECTIONS $CFLAGS_PATHS"
    ninja -C "$b" -j "$jobs"
    ninja -C "$b" install
}

# The Quick Sync dispatcher (oneVPL); the GPU runtime loads at run time.
build_libvpl() {
    need cmake libvpl && need ninja libvpl || return 1
    s=$(src_of libvpl) || return 1
    b="$build_root/libvpl"
    # In the container image the Quick Sync runtime sits in PREFIX/lib, which
    # the dispatcher then searches too (after its system folders).
    libdir_search=OFF
    [ "$container" != 1 ] || libdir_search=ON
    # It picks its MSVC runtime itself: the static one.
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b" $(cmake_common) \
        -DBUILD_TESTS=OFF -DBUILD_EXAMPLES=OFF -DINSTALL_EXAMPLES=OFF \
        "-DENABLE_LIBDIR_IN_RUNTIME_SEARCH=$libdir_search" -DUSE_MSVC_STATIC_RUNTIME=ON
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
    # libvpl is C++, but its vpl.pc names the C++ runtime only for a shared
    # build (CXX_LIB); a static link needs it too. With MSVC the static C++
    # runtime comes with the C runtime instead, but vpl.pc names none of the
    # Windows libraries libvpl calls (registry, COM, GDI).
    private=-lstdc++
    [ "$platform" != windows ] || private="-ladvapi32 -lole32 -lgdi32 -luuid"
    sed "s/^Libs.private:.*/& $private/" "$prefix/lib/pkgconfig/vpl.pc" > "$prefix/lib/pkgconfig/vpl.pc.tmp"
    mv "$prefix/lib/pkgconfig/vpl.pc.tmp" "$prefix/lib/pkgconfig/vpl.pc"
    static_cxx_pc "$prefix/lib/pkgconfig/vpl.pc"
}

# --- Container image only (--container): shared GPU user space ----------------
#
# Installed at PREFIX in the build stage and copied to the same path in the
# image, so every compiled-in path (libva's driver folder, the Vulkan ICD
# manifest's library path) and RUNPATH holds there unchanged.

need_container() {
    [ "$container" = 1 ] || { echo "$1: builds for the container image only; pass --container" >&2; return 1; }
}

# Words without spaces only: callers expand this unquoted.
cmake_shared() {
    echo -G Ninja -DCMAKE_BUILD_TYPE=Release \
        "-DCMAKE_INSTALL_PREFIX=$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
        -DBUILD_SHARED_LIBS=ON
    cmake_rpath
}

# libdrm shared, with libdrm_amdgpu for Mesa's AMD drivers. Intel's drivers
# carry their own DRM code and need the core library only.
build_libdrm_shared() {
    need_container libdrm_shared && need_meson libdrm_shared || return 1
    system_toolchain
    s=$(src_of libdrm) || return 1
    b="$build_root/libdrm-shared"
    # shellcheck disable=SC2046
    meson setup "$b" "$s" --buildtype=release --default-library=shared \
        "--prefix=$prefix" --libdir=lib \
        -Dintel=disabled -Dradeon=disabled -Damdgpu=enabled -Dnouveau=disabled \
        -Dvmwgfx=disabled -Domap=disabled -Dexynos=disabled -Dfreedreno=disabled \
        -Dtegra=disabled -Dvc4=disabled -Detnaviv=disabled -Dcairo-tests=disabled \
        -Dman-pages=disabled -Dvalgrind=disabled -Dtests=false -Dudev=false \
        "-Dc_args=$CFLAGS_SECTIONS $CFLAGS_PATHS"
    ninja -C "$b" -j "$jobs"
    ninja -C "$b" install
}

# Intel's graphics memory management library, for the iHD driver and the
# Quick Sync runtime.
build_gmmlib() {
    need_container gmmlib && need cmake gmmlib && need ninja gmmlib || return 1
    system_toolchain
    s=$(src_of gmmlib) || return 1
    b="$build_root/gmmlib"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b" $(cmake_shared) -DBUILD_TYPE=Release
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
}

# Intel's iHD VA-API driver, installed in libva's driver folder, with its
# encoders (HEVC, AV1 and H.264, VME and VDEnc); no C for Media runtime
# (cmrtlib), which ffmpeg does not use.
build_media_driver() {
    need_container media_driver && need cmake media_driver && need ninja media_driver || return 1
    system_toolchain
    s=$(src_of media-driver) || return 1
    b="$build_root/media-driver"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b" $(cmake_shared) \
        -DBUILD_CMRTLIB=OFF -DMEDIA_BUILD_FATAL_WARNINGS=OFF -DINSTALL_DRIVER_SYSCONF=OFF \
        "-DLIBVA_DRIVERS_PATH=$prefix/lib/dri"
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
}

# Intel's Quick Sync GPU runtime (libmfx-gen), which the libvpl dispatcher
# in ffmpeg loads. Its HEVC, AV1 and H.264 encoders; no MVC, MPEG-2 or VP9
# encoder (ffmpeg enables none of them as a Quick Sync encoder); no OpenCL.
# The video processing library includes the encoding tools' headers but
# reaches them only through the MPEG-2 encoder's target, so that include
# folder is passed directly.
build_vpl_gpu_rt() {
    need_container vpl_gpu_rt && need cmake vpl_gpu_rt && need ninja vpl_gpu_rt || return 1
    system_toolchain
    s=$(src_of vpl-gpu-rt) || return 1
    b="$build_root/vpl-gpu-rt"
    # shellcheck disable=SC2046
    CXXFLAGS="$CXXFLAGS -I$s/_studio/shared/enctools/include" cmake -S "$s" -B "$b" $(cmake_shared) \
        -DBUILD_TESTS=OFF -DBUILD_TOOLS=OFF -DBUILD_TUTORIALS=OFF -DENABLE_OPENCL=OFF \
        -DENABLE_ITT=OFF -DENABLE_TEXTLOG=OFF -DENABLE_STAT=OFF \
        -DMFX_ENABLE_MVC_VIDEO_ENCODE=OFF \
        -DMFX_ENABLE_MPEG2_VIDEO_ENCODE=OFF -DMFX_ENABLE_VP9_VIDEO_ENCODE=OFF
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
}

# Direct3D 12 headers for Mesa's d3d12 driver, and the small DirectX-Guids
# archive it links static. Nothing installed here is shipped.
build_directx_headers() {
    need_container directx_headers && need_meson directx_headers || return 1
    system_toolchain
    s=$(src_of directx-headers) || return 1
    b="$build_root/directx-headers"
    # shellcheck disable=SC2046
    meson setup "$b" "$s" $(meson_common) -Dbuild-test=false \
        "-Dcpp_args=$CFLAGS_SECTIONS $CFLAGS_PATHS"
    ninja -C "$b" -j "$jobs"
    ninja -C "$b" install
}

# Mesa's VA-API drivers and RADV: radeonsi for AMD GPUs, and d3d12 for WSL2,
# where VA-API reaches the GPU through Direct3D 12 (/dev/dxg). Shaders
# compile with ACO and NIR, so no LLVM.
#
# Under WSL2 libva opens the vgem DRM node, and Mesa reaches d3d12 from it
# only through its software KMS winsys, which Mesa builds only alongside its
# DRI frontend, and that only with EGL or GBM. So EGL is built, surfaceless
# only, and the VA drivers become names for the one libgallium the DRI build
# makes; nothing of EGL, GBM or OpenGL is shipped, only that object
# (container/stage.sh). d3d12 is video only. No X11, Wayland, GLX, GLES, zink
# or software rasteriser, no shader cache (nothing written at run time), no
# driconf XML, no tools. Video codecs: the decoders library sources hold,
# and the HEVC, AV1 and H.264 encoders.
#
# d3d12 opens libd3d12.so and libdxcore.so by name at run time; under WSL2
# they are the host's, in /usr/lib/wsl/lib, which the container engine
# mounts. That folder is added to the RUNPATH of Mesa's objects, so no
# loader configuration is needed; elsewhere that folder does not exist and
# is passed over.
build_mesa() {
    need_container mesa && need_meson mesa && need glslangValidator mesa || return 1
    need bison mesa && need flex mesa || return 1
    system_toolchain
    s=$(src_of mesa) || return 1
    b="$build_root/mesa"
    LDFLAGS="$LDFLAGS -Wl,-rpath,/usr/lib/wsl/lib" meson setup "$b" "$s" \
        --buildtype=release "--prefix=$prefix" --libdir=lib \
        -Dplatforms= -Dgallium-drivers=radeonsi,d3d12 -Dvulkan-drivers=amd \
        -Dgallium-va=enabled -Dva-libs-path="$prefix/lib/dri" \
        -Dvideo-codecs=h264dec,h264enc,h265dec,h265enc,av1dec,av1enc,vp9dec,mpeg12dec,vc1dec \
        -Dopengl=false -Dgles1=disabled -Dgles2=disabled -Dglx=disabled -Degl=enabled \
        -Dgbm=disabled -Dglvnd=disabled \
        -Dllvm=disabled -Damd-use-llvm=false -Dgallium-rusticl=false -Dmicrosoft-clc=disabled \
        -Dgallium-d3d12-video=enabled -Dgallium-d3d12-graphics=disabled \
        -Dgallium-mediafoundation=disabled \
        -Dshader-cache=disabled -Dxmlconfig=disabled -Dexpat=disabled \
        -Dzstd=disabled -Dzlib=disabled -Dvalgrind=disabled -Dlibunwind=disabled \
        -Dlmsensors=disabled -Ddisplay-info=disabled -Dspirv-tools=disabled \
        -Dintel-rt=disabled -Dintel-elk=false -Dperfetto=false -Dallow-fallback-for= \
        -Dbuild-tests=false -Dtools= -Dvulkan-layers= -Dhtml-docs=disabled \
        "-Dvulkan-icd-dir=$prefix/share/vulkan/icd.d" \
        "-Dc_args=$CFLAGS_SECTIONS $CFLAGS_PATHS" "-Dcpp_args=$CFLAGS_SECTIONS $CFLAGS_PATHS"
    ninja -C "$b" -j "$jobs"
    ninja -C "$b" install
}

# The Vulkan loader (libvulkan.so.1) ffmpeg opens at run time. No window
# system: ffmpeg uses Vulkan for video only.
build_vulkan_loader() {
    need_container vulkan_loader && need cmake vulkan_loader && need ninja vulkan_loader || return 1
    system_toolchain
    s=$(src_of vulkan-loader) || return 1
    b="$build_root/vulkan-loader"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b" $(cmake_shared) "-DCMAKE_PREFIX_PATH=$prefix" \
        -DBUILD_WSI_XCB_SUPPORT=OFF -DBUILD_WSI_XLIB_SUPPORT=OFF \
        -DBUILD_WSI_XLIB_XRANDR_SUPPORT=OFF -DBUILD_WSI_WAYLAND_SUPPORT=OFF \
        -DBUILD_TESTS=OFF \
        "-DFALLBACK_DATA_DIRS=$prefix/share:/usr/local/share:/usr/share"
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
}

# One library per process, so set -e stops at its first failing step.
if [ "$1" = --one ]; then
    "build_$2"
    exit 0
fi

status=0
for name in "$@"; do
    case "$name" in
        nasm|svtav1|aom|x265|x264|opus|dav1d|zimg|leptonica|tesseract|zlib|nvcodec|vulkan_headers|amf|libdrm|libva|libvpl) ;;
        libdrm_shared|gmmlib|media_driver|vpl_gpu_rt|directx_headers|mesa|vulkan_loader) ;;
        *) echo "unknown library: $name" >&2; exit 2 ;;
    esac
    start=$(date +%s)
    if sh "$0" --src-dir "$src_dir" --prefix "$prefix" --build-root "$build_root" \
            --platform "$platform" --jobs "$jobs" --one "$name"; then
        echo "TIME $name $(( $(date +%s) - start ))s ok"
    else
        echo "TIME $name $(( $(date +%s) - start ))s FAILED"
        status=1
    fi
done
exit $status
