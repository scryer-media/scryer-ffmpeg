#!/bin/sh
# Check the macOS programs in a staged folder (stage.sh).
#
#   scryer/release/check-macos.sh --target TARGET DIR
#
# TARGET is macos-aarch64, macos-x86_64 or macos-universal. Every Mach-O file
# in DIR must hold exactly TARGET's architectures; each architecture must be
# built for exactly the oldest macOS build.conf names for it
# (MACOS_<ARCH>_DEPLOYMENT_TARGET) and link only libraries and frameworks
# that are part of macOS. arm64 code must also have a valid signature, which
# macOS requires before it runs any; the linker signs it ad hoc, and leaves
# x86_64 unsigned. DIR must hold at least one. Needs Xcode's lipo, vtool and
# otool, and codesign.

set -eu

here=$(cd "$(dirname "$0")" && pwd)
target=
dir=
while [ $# -gt 0 ]; do
    case "$1" in
        --target) target=$2; shift 2 ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) dir=$1; shift ;;
    esac
done
[ -n "$target" ] && [ -d "$dir" ] || { echo "usage: check-macos.sh --target TARGET DIR" >&2; exit 2; }
case "$target" in
    macos-aarch64) want=arm64 ;;
    macos-x86_64) want=x86_64 ;;
    macos-universal) want="arm64 x86_64" ;;
    *) echo "unknown target: $target" >&2; exit 2 ;;
esac

list=$(mktemp)
trap 'rm -f "$list"' EXIT
find "$dir" -type f > "$list"

found=0 failed=0
fail() { echo "FAIL $*" >&2; failed=1; }
while IFS= read -r f; do
    # lipo reads Mach-O files only.
    archs=$(lipo -archs "$f" 2>/dev/null) || continue
    found=$((found + 1))
    # shellcheck disable=SC2086
    archs=$(printf '%s\n' $archs | LC_ALL=C sort | tr '\n' ' ')
    [ "$archs" = "$want " ] || { fail "$f: architectures are ${archs}not $want"; continue; }
    for a in $want; do
        key="MACOS_$(echo "$a" | tr '[:lower:]' '[:upper:]')_DEPLOYMENT_TARGET"
        minos=$(sed -n "s/^$key=//p" "$here/../build.conf" | head -n 1)
        [ -n "$minos" ] || { echo "build.conf has no $key" >&2; exit 1; }
        build=$(vtool -arch "$a" -show-build "$f")
        got=$(printf '%s\n' "$build" | awk '$1 == "platform" { p = $2 } $1 == "minos" { print p, $2 }')
        [ "$got" = "MACOS $minos" ] || fail "$f ($a): built for '$got', not MACOS $minos"
        [ "$a" != arm64 ] || codesign --verify --strict --arch "$a" "$f" ||
            fail "$f ($a): no valid code signature"
        # otool names the file on its first line, then one library a line.
        libs=$(otool -arch "$a" -L "$f" | tail -n +2)
        [ -n "$libs" ] || fail "$f ($a): otool lists no library"
        other=$(printf '%s\n' "$libs" | awk '$1 !~ /^\/(usr\/lib|System\/Library)\// { print $1 }')
        [ -z "$other" ] || fail "$f ($a): needs a library that is not part of macOS: $other"
        printf '%s (%s): %s\n%s\n' "$f" "$a" "$got" "$libs"
    done
done < "$list"
[ "$found" -gt 0 ] || fail "$dir holds no Mach-O file"
exit $failed
