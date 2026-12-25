#!/bin/sh
# Build Scryer's ffmpeg for the transcode worker.
#
#   scryer/build.sh [--platform macos|linux|windows] [--build-dir DIR]
#                   [--deps-prefix DIR] [--external LIB]... [--without LIB]...
#                   [--jobs N] [--configure-only]
#
# Configures out of tree from build.conf and components.txt, then builds the
# ffmpeg program alone. The stripped binary is DIR/ffmpeg (ffmpeg.exe on
# Windows); the configure command line is kept in DIR/scryer-configure.txt.
#
# --build-dir defaults to .build/ffmpeg-build, and a default build also
#             installs its binary at .build/ffmpeg. The folder must be new or
#             empty: an incremental build can link objects left by an earlier
#             one, so every build starts from nothing.
# --platform  defaults to the host's.
# --deps-prefix  where deps.sh installed the codec libraries, default
#             .build/deps/prefix. pkg-config looks there and nowhere else, so
#             no system or package-manager copy is ever linked.
# --external  enables one more external library by its configure name and
#             every component in components.txt that needs it.
# --without   drops an external library from build.conf's lists, with every
#             component that needs it.
# --rpath     Linux: records DIR as the binary's RUNPATH, for the container
#             image, where the shared libraries from deps.sh --container live
#             at DIR. The standalone builds pass none.
# This script fetches and builds no dependency; fetch.sh and deps.sh do.
#
# Runs on macOS (arm64 and x86_64), Linux (x86_64 and aarch64) and Windows (x86_64).
# build.conf's <PLATFORM>_<ARCH>_WITHOUT drops externals on the machine's
# architecture (uname -m) as --without does, and MACOS_<ARCH>_DEPLOYMENT_TARGET
# is the oldest macOS the binary runs on. A macOS build is for the machine's
# own architecture; x86_64 takes the nasm deps.sh built. On Windows it runs in MSYS2's
# bash with the UCRT64 tools (make, nasm, pkgconf), the MSVC x64 environment
# imported (vcvars64: INCLUDE, LIB, and rc.exe on PATH) and clang, lld-link,
# llvm-ar, llvm-nm and llvm-strip from the LLVM release build.conf's
# WINDOWS_LLVM names first on PATH.

set -eu

here=$(cd "$(dirname "$0")" && pwd)
src=$(cd "$here/.." && pwd)

platform=
build_dir=
deps_prefix="$src/.build/deps/prefix"
externals=
without=
jobs=
configure_only=0
rpath=

while [ $# -gt 0 ]; do
    case "$1" in
        --rpath) rpath=$2; shift 2 ;;
        --platform) platform=$2; shift 2 ;;
        --build-dir) build_dir=$2; shift 2 ;;
        --deps-prefix) deps_prefix=$2; shift 2 ;;
        --external) externals="$externals $2"; shift 2 ;;
        --without) without="$without $2"; shift 2 ;;
        --jobs) jobs=$2; shift 2 ;;
        --configure-only) configure_only=1; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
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
case "$platform" in
    macos|linux|windows) ;;
    *) echo "unknown platform: $platform" >&2; exit 2 ;;
esac

# build.conf: KEY=value, read literally.
conf() {
    sed -n "s/^$1=//p" "$here/build.conf" | head -n 1
}
upper=$(echo "$platform" | tr '[:lower:]' '[:upper:]')
# The externals build.conf leaves out on this machine's architecture.
arch=$(uname -m | tr '[:lower:]' '[:upper:]')
without="$without $(conf "${upper}_${arch}_WITHOUT")"
# The oldest macOS this architecture's build runs on, as deps.sh set it for
# the libraries. The compiler and linker read it from the environment.
if [ "$platform" = macos ]; then
    MACOSX_DEPLOYMENT_TARGET=$(conf "MACOS_${arch}_DEPLOYMENT_TARGET")
    [ -n "$MACOSX_DEPLOYMENT_TARGET" ] || { echo "build.conf has no MACOS_${arch}_DEPLOYMENT_TARGET" >&2; exit 1; }
    export MACOSX_DEPLOYMENT_TARGET
    # The nasm deps.sh built, never the machine's own.
    if [ "$arch" = X86_64 ]; then
        [ -x "$deps_prefix/bin/nasm" ] || { echo "no nasm at $deps_prefix/bin; run deps.sh" >&2; exit 1; }
        PATH="$deps_prefix/bin:$PATH"
        export PATH
    fi
fi

base_tag=$(conf BASE_TAG)
base_commit=$(conf BASE_COMMIT)
if [ -e "$src/.git" ] && command -v git >/dev/null 2>&1; then
    if ! git -C "$src" merge-base --is-ancestor "$base_commit" HEAD 2>/dev/null; then
        echo "this tree does not descend from $base_tag ($base_commit)" >&2
        exit 1
    fi
fi

externals="$(conf COMMON_EXTERNALS) $(conf CODEC_EXTERNALS) $(conf "${upper}_EXTERNALS") $externals"
kept=
for e in $externals; do
    case " $without " in *" $e "*) ;; *) kept="$kept $e" ;; esac
done
externals=$kept

# The components for this platform whose library, if any, is enabled.
components=$(awk -v platform="$platform" -v externals="$externals" '
    BEGIN { n = split(externals, e, " "); for (i = 1; i <= n; i++) have[e[i]] = 1 }
    /^[ \t]*(#|$)/ { next }
    {
        kind = $1; name = $2; plats = $3; needs = $4
        if (NF < 5) { printf "components.txt:%d: too few fields\n", NR > "/dev/stderr"; exit 1 }
        if (plats != "all") {
            m = split(plats, p, ","); ok = 0
            for (i = 1; i <= m; i++) if (p[i] == platform) ok = 1
            if (!ok) next
        }
        if (needs != "-" && !(needs in have)) next
        print "--enable-" kind "=" name
    }' "$here/components.txt")

ext_flags=
for e in $externals; do
    ext_flags="$ext_flags --enable-$e"
done

set -- \
    $(conf LICENSE_FLAGS) \
    $(conf BASE_FLAGS) \
    $(conf LIBRARY_FLAGS) \
    $ext_flags \
    $components \
    --pkg-config-flags=--static \
    "--extra-version=$(conf EXTRA_VERSION)"
# The platform's toolchain (Windows: clang and lld-link, MSVC ABI).
# shellcheck disable=SC2046
set -- "$@" $(conf "${upper}_TOOLCHAIN")
# Link-time optimisation, in the mode deps.sh compiled the libraries with.
lto=$(conf "${upper}_LTO")
[ -z "$lto" ] || set -- "$@" "--enable-lto=$lto"
# The compiler and archive tools deps.sh used, when build.conf names them.
# configure links with the compiler, and nm is run with -g as configure's
# own default is.
tool=$(conf "${upper}_CC"); [ -z "$tool" ] || set -- "$@" "--cc=$tool"
tool=$(conf "${upper}_CXX"); [ -z "$tool" ] || set -- "$@" "--cxx=$tool"
tool=$(conf "${upper}_AR"); [ -z "$tool" ] || set -- "$@" "--ar=$tool"
tool=$(conf "${upper}_NM"); [ -z "$tool" ] || set -- "$@" "--nm=$tool -g"
tool=$(conf "${upper}_RANLIB"); [ -z "$tool" ] || set -- "$@" "--ranlib=$tool"
# Include and library paths come from the libraries' .pc files, so no local
# path lands in the configuration line the binary prints.
cflags=$(conf "${upper}_CFLAGS")
ldflags=$(conf "${upper}_LDFLAGS")
# A linker build.conf names for the platform. configure links its library
# checks before it adds the LTO flags, and the libraries are bitcode: clang
# hands a linker other than ld64 or lld the LTO plugin only when the link
# line asks for LTO.
tool=$(conf "${upper}_LD")
if [ -n "$tool" ]; then
    ldflags="-fuse-ld=$tool $ldflags"
    [ -z "$lto" ] || ldflags="$ldflags -flto=$lto"
fi
[ -z "$rpath" ] || ldflags="$ldflags -Wl,-rpath,$rpath -Wl,--enable-new-dtags"

# Only the private prefix: never a system or package-manager .pc file.
PKG_CONFIG_LIBDIR="$deps_prefix/lib/pkgconfig"
PKG_CONFIG_PATH=
export PKG_CONFIG_LIBDIR PKG_CONFIG_PATH
# Headers and libraries without a .pc file (zlib on Linux and Windows, the
# Vulkan and AMF headers) are found through the compiler's search paths, so
# no local path lands in the configuration line either.
# Nothing inherited: only the private prefix.
CPATH="$deps_prefix/include"
LIBRARY_PATH="$deps_prefix/lib"
export CPATH LIBRARY_PATH
# pkg-config leaves out a -L that is on LIBRARY_PATH, and the compiler
# searches LIBRARY_PATH after its own folders. Where the build machine has a
# shared library of the same name there (zlib in the Linux build image), the
# link would take that one. On Linux pkg-config keeps the -L, so the link
# line names the private prefix first; the configuration line still has no
# path.
if [ "$platform" = linux ]; then
    PKG_CONFIG_ALLOW_SYSTEM_LIBS=1
    export PKG_CONFIG_ALLOW_SYSTEM_LIBS
fi
# clang (MSVC target) and lld-link search INCLUDE and LIB, which the MSVC
# environment (vcvars64) sets for its own headers and libraries; the private
# prefix goes first, as a native path.
if [ "$platform" = windows ]; then
    if [ -z "${INCLUDE:-}" ] || [ -z "${LIB:-}" ]; then
        echo "INCLUDE and LIB are not set: import the MSVC environment (vcvars64) first" >&2
        exit 1
    fi
    INCLUDE="$(cygpath -m "$deps_prefix/include");$INCLUDE"
    LIB="$(cygpath -m "$deps_prefix/lib");$LIB"
    export INCLUDE LIB
    # The LLVM release build.conf pins, the one deps.sh compiled with: its
    # bitcode is read by this release's linker.
    llvm=$(conf WINDOWS_LLVM)
    for t in clang lld-link; do
        case "$("$t" --version 2>/dev/null | head -n 1)" in
            *" $llvm "*) ;;
            *) echo "$t on PATH is not LLVM $llvm (build.conf WINDOWS_LLVM): put that release's bin folder first on PATH" >&2; exit 1 ;;
        esac
    done
fi

# Archives carry no member dates, so two builds give the same bytes.
ZERO_AR_DATE=1
SOURCE_DATE_EPOCH=0
export ZERO_AR_DATE SOURCE_DATE_EPOCH

install=
if [ -z "$build_dir" ]; then
    build_dir="$src/.build/ffmpeg-build"
    install="$src/.build/ffmpeg"
fi

record=$(
    echo "# base $base_tag $base_commit, platform $platform"
    [ "$platform" != macos ] || echo "MACOSX_DEPLOYMENT_TARGET=$MACOSX_DEPLOYMENT_TARGET \\"
    echo "PKG_CONFIG_LIBDIR=$PKG_CONFIG_LIBDIR CPATH=$CPATH LIBRARY_PATH=$LIBRARY_PATH \\"
    echo "$src/configure \\"
    for a in "$@"; do echo "    $a \\"; done
    echo "    --extra-cflags=\"$cflags\" \\"
    echo "    --extra-ldflags=\"$ldflags\""
)

if [ -d "$build_dir" ] && [ -n "$(ls -A "$build_dir")" ]; then
    echo "$build_dir is not empty; remove it or pass a new --build-dir" >&2
    exit 1
fi
mkdir -p "$build_dir"
printf '%s\n' "$record" > "$build_dir/scryer-configure.txt"

cd "$build_dir"
"$src/configure" "$@" --extra-cflags="$cflags" --extra-ldflags="$ldflags"

# Never nonfree.
grep -q '^#define CONFIG_NONFREE 0' config.h || { echo "nonfree is enabled" >&2; exit 1; }

# configure leaves out a component whose dependency it did not find, with a
# warning at most: every component asked for has to be there.
missing=
for c in $components; do
    kind=${c#--enable-}; name=${kind#*=}; kind=${kind%%=*}
    macro=$(echo "CONFIG_${name}_${kind}" | tr '[:lower:]' '[:upper:]')
    grep -q "^#define $macro 1\$" config_components.h || missing="$missing $kind=$name"
done
[ -z "$missing" ] || { echo "configure left out:$missing" >&2; exit 1; }

[ "$configure_only" = 1 ] && exit 0

if [ -z "$jobs" ]; then
    jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
fi
# The make target is the file name, which has .exe on Windows.
exe=
[ "$platform" != windows ] || exe=.exe
make -j "$jobs" "ffmpeg$exe"
echo "built $build_dir/ffmpeg$exe"
if [ -n "$install" ]; then
    cp "$build_dir/ffmpeg$exe" "$install$exe.tmp"
    mv -f "$install$exe.tmp" "$install$exe"
    echo "installed $install$exe"
fi
