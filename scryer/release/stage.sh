#!/bin/sh
# Stage one platform's release files: the files its release archive holds.
#
#   scryer/release/stage.sh --target TARGET --binary FILE --configure FILE
#                           --out DIR [--src-dir DIR]
#
# TARGET is linux-x86_64, linux-aarch64, macos-aarch64 or windows-x86_64.
# Run on the machine that built FILE, since it runs it once. DIR must be new
# or empty and gets:
#
#   ffmpeg (ffmpeg.exe)    the binary
#   version.txt            the first line of its -version output
#   scryer-configure.txt   the configure command line build.sh recorded
#   COPYING.GPLv3          the licence of the binary as a whole
#   SOURCE.txt             where the source of everything linked in is
#   licenses/NAME/         the licence files of each pinned external source
#                          the platform builds with (sources.txt)
#
# --src-dir is where fetch.sh put the sources, default .build/deps/src.

set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
src_dir="$root/.build/deps/src"
target=
binary=
configure=
out=

while [ $# -gt 0 ]; do
    case "$1" in
        --target) target=$2; shift 2 ;;
        --binary) binary=$2; shift 2 ;;
        --configure) configure=$2; shift 2 ;;
        --src-dir) src_dir=$2; shift 2 ;;
        --out) out=$2; shift 2 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[ -n "$target" ] && [ -n "$binary" ] && [ -n "$configure" ] && [ -n "$out" ] || {
    echo "usage: stage.sh --target TARGET --binary FILE --configure FILE --out DIR" >&2
    exit 2
}
case "$target" in
    linux-x86_64|linux-aarch64) platform=linux; name=ffmpeg ;;
    macos-aarch64) platform=macos; name=ffmpeg ;;
    windows-x86_64) platform=windows; name=ffmpeg.exe ;;
    *) echo "unknown target: $target" >&2; exit 2 ;;
esac
if [ -d "$out" ] && [ -n "$(ls -A "$out")" ]; then
    echo "$out is not empty" >&2
    exit 1
fi
mkdir -p "$out/licenses"

cp "$binary" "$out/$name"
chmod 755 "$out/$name"
cp "$configure" "$out/scryer-configure.txt"
cp "$root/COPYING.GPLv3" "$out/COPYING.GPLv3"

line=$("$out/$name" -version | head -n 1 | tr -d '\r')
case "$line" in
    "ffmpeg version "*) ;;
    *) echo "unexpected version line: $line" >&2; exit 1 ;;
esac
printf '%s\n' "$line" > "$out/version.txt"

commit=unknown
if [ -e "$root/.git" ] && command -v git >/dev/null 2>&1; then
    commit=$(git -C "$root" rev-parse HEAD)
fi
{
    echo "Scryer ffmpeg, $target"
    echo "$line"
    echo
    echo "This program is free software under the GNU General Public License,"
    echo "version 3 or later (COPYING.GPLv3). Its source, with the build recipe in"
    echo "scryer/, is commit $commit of"
    echo "https://github.com/scryer-media/scryer-ffmpeg"
    echo
    echo "It is built with these sources, each at the commit named (name, URL,"
    echo "tag, commit); their licence files are under licenses/:"
    echo
} > "$out/SOURCE.txt"

# The sources the platform's build uses: not the build tools, the Linux
# toolchain or the container image's GPU user space.
grep -v '^[[:space:]]*\(#\|$\)' "$here/../sources.txt" | while read -r lib url tag lib_commit plats _; do
    [ "$lib" != meson ] || continue
    case ",$plats," in
        ,all,|*",$platform,"*) ;;
        *) continue ;;
    esac
    dir="$src_dir/$lib"
    [ -d "$dir" ] || { echo "$lib: no source at $dir; run fetch.sh" >&2; exit 1; }
    echo "$lib $url $tag $lib_commit" >> "$out/SOURCE.txt"
    found=0
    for f in "$dir"/*; do
        [ -f "$f" ] || continue
        case "$(basename "$f" | tr '[:lower:]' '[:upper:]')" in
            LICENSE*|LICENCE*|COPYING*|PATENTS*|NOTICE*|*-LICENSE.TXT)
                mkdir -p "$out/licenses/$lib"
                cp "$f" "$out/licenses/$lib/"
                found=1 ;;
        esac
    done
    # libdrm and nv-codec-headers carry their licence in each file's header.
    if [ "$found" = 0 ]; then
        case "$lib" in
            libdrm|nv-codec-headers) ;;
            *) echo "$lib: no licence file at $dir" >&2; exit 1 ;;
        esac
    fi
done
echo "staged $target at $out: $line"
