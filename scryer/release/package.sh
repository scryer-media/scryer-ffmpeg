#!/bin/sh
# Package a release: one archive per target and the manifest that names them.
#
#   scryer/release/package.sh --tag TAG --commit COMMIT --staged DIR --out DIR
#                             [--target TARGET]... [--image NAME@DIGEST]
#
# DIR/TARGET is what stage.sh wrote for each target, by default all four:
# linux-x86_64, linux-aarch64, macos-aarch64 and windows-x86_64. TAG is the
# release tag, n<base>-scryer.<n>; the version is the tag without its n.
# Every staged binary must report the tag as its version, so a release is
# never packaged from a build of another commit. --image records the
# container image published for the release, by its registry name and digest.
#
# Writes to --out, which must be new or empty:
#
#   scryer-ffmpeg-<version>-<target>.tar.zst   the staged files, at the
#                          archive's root
#   scryer-ffmpeg.json     the manifest: version, tag, commit and, for each
#                          archive, its name, size, BLAKE3 and SHA-256, and
#                          the binary's name, size and BLAKE3
#
# The manifest is the one file a release signs; an archive is trusted by its
# BLAKE3 in a manifest whose signature verified. Archives are reproducible:
# sorted names, no dates, no owner. Needs tar (GNU or bsdtar), zstd, b3sum,
# sha256sum and jq.

set -eu

here=$(cd "$(dirname "$0")" && pwd)
tag=
commit=
staged=
out=
targets=
image=

while [ $# -gt 0 ]; do
    case "$1" in
        --tag) tag=$2; shift 2 ;;
        --commit) commit=$2; shift 2 ;;
        --staged) staged=$2; shift 2 ;;
        --out) out=$2; shift 2 ;;
        --target) targets="$targets $2"; shift 2 ;;
        --image) image=$2; shift 2 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[ -n "$tag" ] && [ -n "$commit" ] && [ -n "$staged" ] && [ -n "$out" ] || {
    echo "usage: package.sh --tag TAG --commit COMMIT --staged DIR --out DIR" >&2
    exit 2
}
[ -n "$targets" ] || targets="linux-x86_64 linux-aarch64 macos-aarch64 windows-x86_64"

if ! printf '%s\n' "$tag" | grep -Eq '^n[0-9]+(\.[0-9]+)*-scryer\.[0-9]+$'; then
    echo "tag $tag is not n<base>-scryer.<n>" >&2
    exit 1
fi
if ! printf '%s\n' "$commit" | grep -Eq '^[0-9a-f]{40}$'; then
    echo "commit $commit is not a full commit id" >&2
    exit 1
fi
case "$image" in
    ""|*@sha256:*) ;;
    *) echo "image $image is not NAME@sha256:DIGEST" >&2; exit 1 ;;
esac
version=${tag#n}
extra=$(sed -n 's/^EXTRA_VERSION=//p' "$here/../build.conf" | head -n 1)
version_line="$tag-$extra"

if [ -d "$out" ] && [ -n "$(ls -A "$out")" ]; then
    echo "$out is not empty" >&2
    exit 1
fi
mkdir -p "$out"
out=$(cd "$out" && pwd)

if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    owner="--owner=0 --group=0 --numeric-owner"
else
    owner="--uid 0 --gid 0 --numeric-owner"
fi

entries="$out/.entries"
: > "$entries"
for target in $targets; do
    dir="$staged/$target"
    case "$target" in
        linux-x86_64) os=linux arch=x86_64 name=ffmpeg libc=glibc libc_min=2.28 ;;
        linux-aarch64) os=linux arch=aarch64 name=ffmpeg libc=glibc libc_min=2.28 ;;
        macos-aarch64) os=macos arch=aarch64 name=ffmpeg libc='' libc_min='' ;;
        windows-x86_64) os=windows arch=x86_64 name=ffmpeg.exe libc='' libc_min='' ;;
        *) echo "unknown target: $target" >&2; exit 2 ;;
    esac
    for f in "$name" version.txt scryer-configure.txt COPYING.GPLv3 SOURCE.txt; do
        [ -f "$dir/$f" ] || { echo "$target: $dir/$f is missing" >&2; exit 1; }
    done
    got=$(head -n 1 "$dir/version.txt")
    case "$got" in
        "ffmpeg version $version_line "*) ;;
        *) echo "$target: built as '$got', not version $version_line" >&2; exit 1 ;;
    esac

    # Modes and dates do not survive a workflow artifact, so both are set
    # here: the binary runs, nothing else does, and no file has a date.
    find "$dir" -type d -exec chmod 755 {} +
    find "$dir" -type f -exec chmod 644 {} +
    chmod 755 "$dir/$name"
    find "$dir" -exec touch -t 197001010000 {} +
    archive="scryer-ffmpeg-$version-$target.tar.zst"
    (cd "$dir" && find . -mindepth 1 | LC_ALL=C sort > "$out/.files")
    # shellcheck disable=SC2086
    (cd "$dir" && TZ=UTC tar $owner --no-recursion -cf - -T "$out/.files") \
        | zstd -q -19 -o "$out/$archive"
    rm -f "$out/.files"

    jq -n \
        --arg target "$target" --arg os "$os" --arg arch "$arch" \
        --arg libc "$libc" --arg libc_min "$libc_min" \
        --arg archive "$archive" \
        --argjson size "$(wc -c < "$out/$archive")" \
        --arg blake3 "$(b3sum --no-names "$out/$archive")" \
        --arg sha256 "$(sha256sum "$out/$archive" | cut -d' ' -f1)" \
        --arg binary "$name" \
        --argjson binary_size "$(wc -c < "$dir/$name")" \
        --arg binary_blake3 "$(b3sum --no-names "$dir/$name")" \
        '{target: $target, os: $os, arch: $arch}
         + (if $libc == "" then {} else {libc: $libc, libc_min: $libc_min} end)
         + {archive: $archive, size: $size, blake3: $blake3, sha256: $sha256,
            binary: $binary, binary_size: $binary_size, binary_blake3: $binary_blake3}' \
        >> "$entries"
    echo "packaged $archive"
done

jq -s \
    --arg version "$version" --arg tag "$tag" --arg commit "$commit" \
    --arg version_line "$version_line" --arg image "$image" \
    '{schema: "scryer.ffmpeg.release.v1", version: $version, tag: $tag,
      commit: $commit, version_line: $version_line, artifacts: .}
     + (if $image == "" then {} else
        {image: {name: ($image | split("@")[0]), digest: ($image | split("@")[1])}} end)' \
    "$entries" > "$out/scryer-ffmpeg.json"
rm -f "$entries"
echo "wrote $out/scryer-ffmpeg.json"
