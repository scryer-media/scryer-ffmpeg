#!/bin/sh
# Build the codec libraries ffmpeg links: static, library only (no command
# line tools, tests, docs or examples), into a private prefix.
#
#   scryer/deps.sh [--src-dir DIR] [--prefix DIR] [--build-root DIR]
#                  [--jobs N] [NAME]...
#
# NAME is one of svtav1, aom, x265, opus, dav1d; all of them by default.
# Sources come from fetch.sh (default .build/deps/src) and must already be
# fetched and verified. The prefix defaults to .build/deps/prefix; build.sh
# reads it with --deps-prefix. Build trees go under --build-root, default
# .build/deps/build. Each library's wall time is printed.

set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
src_dir="$root/.build/deps/src"
prefix="$root/.build/deps/prefix"
build_root="$root/.build/deps/build"
jobs=

while [ $# -gt 0 ]; do
    case "$1" in
        --src-dir) src_dir=$2; shift 2 ;;
        --prefix) prefix=$2; shift 2 ;;
        --build-root) build_root=$2; shift 2 ;;
        --jobs) jobs=$2; shift 2 ;;
        --one) break ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) break ;;
    esac
done
[ $# -gt 0 ] || set -- svtav1 aom x265 opus dav1d
[ -n "$jobs" ] || jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)

mkdir -p "$prefix" "$build_root"

# Every library: release, static, unused sections removable at link time.
CFLAGS_SECTIONS="-ffunction-sections -fdata-sections"
# Source paths in assertion strings are relative, so the binary carries no
# path from the build machine.
CFLAGS_PATHS="-ffile-prefix-map=$src_dir/= -ffile-prefix-map=$build_root/="
# CMake takes these from the environment on a first configure.
CFLAGS="$CFLAGS_SECTIONS $CFLAGS_PATHS"
CXXFLAGS="$CFLAGS_SECTIONS $CFLAGS_PATHS"
export CFLAGS CXXFLAGS
# Archives carry no member dates, so two builds give the same bytes.
ZERO_AR_DATE=1
SOURCE_DATE_EPOCH=0
export ZERO_AR_DATE SOURCE_DATE_EPOCH
# Words without spaces only: callers expand this unquoted.
cmake_common() {
    echo -G Ninja -DCMAKE_BUILD_TYPE=Release \
        "-DCMAKE_INSTALL_PREFIX=$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
        -DBUILD_SHARED_LIBS=OFF
}

need() {
    command -v "$1" >/dev/null 2>&1 || { echo "$2: needs $1, which is not installed" >&2; return 1; }
}

src_of() {
    d="$src_dir/$1"
    [ -d "$d" ] || { echo "$1: no source at $d; run fetch.sh" >&2; return 1; }
    echo "$d"
}

build_svtav1() {
    need cmake svtav1 && need ninja svtav1 || return 1
    s=$(src_of svtav1) || return 1
    b="$build_root/svtav1"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b" $(cmake_common) \
        -DBUILD_APPS=OFF -DBUILD_TESTING=OFF -DSVT_AV1_LTO=OFF \
        -DEXCLUDE_HASH=ON -DREPRODUCIBLE_BUILDS=ON
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
}

build_aom() {
    need cmake aom && need ninja aom || return 1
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
    need cmake x265 && need ninja x265 || return 1
    s=$(src_of x265)/source || return 1
    b="$build_root/x265"
    lib="-DENABLE_SHARED=OFF -DENABLE_CLI=OFF -DENABLE_HDR10_PLUS=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b/12" $(cmake_common) $lib -DHIGH_BIT_DEPTH=ON -DMAIN12=ON -DEXPORT_C_API=OFF
    cmake --build "$b/12" -j "$jobs"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b/10" $(cmake_common) $lib -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF
    cmake --build "$b/10" -j "$jobs"
    mkdir -p "$b/8"
    cp "$b/12/libx265.a" "$b/8/libx265_main12.a"
    cp "$b/10/libx265.a" "$b/8/libx265_main10.a"
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b/8" $(cmake_common) $lib \
        "-DEXTRA_LIB=x265_main10.a;x265_main12.a" "-DEXTRA_LINK_FLAGS=-L$b/8" \
        -DLINKED_10BIT=ON -DLINKED_12BIT=ON
    cmake --build "$b/8" -j "$jobs"
    cmake --install "$b/8"
    case "$(uname -s)" in
        Darwin)
            libtool -static -o "$prefix/lib/libx265.a" "$b/8/libx265.a" "$b/8/libx265_main10.a" "$b/8/libx265_main12.a"
            ;;
        *)
            printf 'CREATE %s\nADDLIB %s\nADDLIB %s\nADDLIB %s\nSAVE\nEND\n' \
                "$prefix/lib/libx265.a" "$b/8/libx265.a" "$b/8/libx265_main10.a" "$b/8/libx265_main12.a" | ar -M
            ;;
    esac
}

build_opus() {
    need cmake opus && need ninja opus || return 1
    s=$(src_of opus) || return 1
    b="$build_root/opus"
    # No deep PLC, DRED or OSCE: they need model data from outside the tree.
    # shellcheck disable=SC2046
    cmake -S "$s" -B "$b" $(cmake_common) \
        -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF -DOPUS_BUILD_SHARED_LIBRARY=OFF \
        -DOPUS_DRED=OFF -DOPUS_OSCE=OFF -DOPUS_CUSTOM_MODES=OFF \
        -DOPUS_INSTALL_PKG_CONFIG_MODULE=ON -DOPUS_INSTALL_CMAKE_CONFIG_MODULE=OFF
    cmake --build "$b" -j "$jobs"
    cmake --install "$b"
}

build_dav1d() {
    need meson dav1d && need ninja dav1d || return 1
    s=$(src_of dav1d) || return 1
    b="$build_root/dav1d"
    meson setup "$b" "$s" --buildtype=release --default-library=static \
        "--prefix=$prefix" --libdir=lib \
        -Denable_tools=false -Denable_tests=false -Denable_examples=false -Denable_docs=false \
        "-Dc_args=$CFLAGS_SECTIONS $CFLAGS_PATHS"
    ninja -C "$b" -j "$jobs"
    ninja -C "$b" install
}

# One library per process, so set -e stops at its first failing step.
if [ "$1" = --one ]; then
    "build_$2"
    exit 0
fi

status=0
for name in "$@"; do
    case "$name" in
        svtav1|aom|x265|opus|dav1d) ;;
        *) echo "unknown library: $name" >&2; exit 2 ;;
    esac
    start=$(date +%s)
    if sh "$0" --src-dir "$src_dir" --prefix "$prefix" --build-root "$build_root" --jobs "$jobs" --one "$name"; then
        echo "TIME $name $(( $(date +%s) - start ))s ok"
    else
        echo "TIME $name $(( $(date +%s) - start ))s FAILED"
        status=1
    fi
done
exit $status
