#!/bin/sh
# Fetch the pinned external sources in sources.txt.
#
#   scryer/fetch.sh [--src-dir DIR] [--platform macos|linux|windows|container|all] [NAME]...
#
# Clones each source at its tag (shallow, no submodules), or fetches its
# commit alone when the tag is -, into DIR/<name>, default .build/deps/src,
# and fails unless the tree's commit is the recorded one. An existing clone
# is checked, not fetched again. A source pinned by SHA-256 is a release
# tarball, downloaded to DIR/<name>.tar.xz and checked the same way. With names,
# only those; otherwise every source for the platform. container is the GPU
# user space the container image adds to the linux set. Sources for platform
# mold-vendor are never fetched here: linux/toolchain.sh mold-vendor fetches
# them with Cargo.

set -eu

here=$(cd "$(dirname "$0")" && pwd)
# Not .build/src: ffmpeg's configure makes that a link to its source tree.
src_dir="$here/../.build/deps/src"
platform=

while [ $# -gt 0 ]; do
    case "$1" in
        --src-dir) src_dir=$2; shift 2 ;;
        --platform) platform=$2; shift 2 ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) break ;;
    esac
done
if [ -z "$platform" ]; then
    case "$(uname -s)" in
        Darwin) platform=macos ;;
        Linux) platform=linux ;;
        *) platform=windows ;;
    esac
fi
only=" $* "
machine=$(uname -m)

# tessdata_fast is over 1 GB with every language: only the files
# tessdata/languages.txt lists are taken, from the tag's tree. deps.sh checks
# each one's SHA-256.
fetch_tessdata() {
    git -c advice.detachedHead=false clone --quiet --depth 1 --filter=blob:none --no-checkout \
        --no-recurse-submodules --branch "$1" "$2" "$3"
    # shellcheck disable=SC2046
    git -C "$3" sparse-checkout set --no-cone LICENSE \
        $(grep -v '^[[:space:]]*\(#\|$\)' "$here/tessdata/languages.txt" | sed 's/ .*/.traineddata/')
    git -C "$3" -c advice.detachedHead=false checkout --quiet
}

# fetch_tarball NAME URL VERSION SHA256: the download is kept only once its
# hash is right.
fetch_tarball() {
    sum="shasum -a 256"
    ! command -v sha256sum >/dev/null 2>&1 || sum=sha256sum
    file="$src_dir/$1.tar.xz"
    new=$file
    if [ ! -f "$file" ]; then
        new="$file.part"
        curl -fsSL --proto '=https' --tlsv1.2 -o "$new" "$2"
    fi
    got=$($sum < "$new" | cut -d' ' -f1)
    if [ "$got" != "$4" ]; then
        echo "$1: $3 has sha256 $got, expected $4" >&2
        exit 1
    fi
    [ "$new" = "$file" ] || mv "$new" "$file"
    echo "$1 $3 sha256:$got"
}

mkdir -p "$src_dir"
grep -v '^[[:space:]]*\(#\|$\)' "$here/sources.txt" | while read -r name url tag commit plats _; do
    [ "$plats" != mold-vendor ] || continue
    if [ "$only" != "  " ]; then
        case "$only" in *" $name "*) ;; *) continue ;; esac
    elif [ "$platform" != all ] && [ "$plats" != all ]; then
        case ",$plats," in *",$platform,"*|*",$platform-$machine,"*) ;; *) continue ;; esac
    fi
    case "$commit" in
        sha256:*) fetch_tarball "$name" "$url" "$tag" "${commit#sha256:}"; continue ;;
    esac
    dir="$src_dir/$name"
    if [ ! -d "$dir/.git" ] && [ "$tag" = - ]; then
        # No tag: the one commit, fetched by its hash.
        git init --quiet "$dir"
        git -C "$dir" fetch --quiet --depth 1 --no-recurse-submodules "$url" "$commit"
        git -C "$dir" -c advice.detachedHead=false checkout --quiet FETCH_HEAD
    elif [ ! -d "$dir/.git" ] && [ "$name" = tessdata_fast ]; then
        fetch_tessdata "$tag" "$url" "$dir"
    elif [ ! -d "$dir/.git" ]; then
        git -c advice.detachedHead=false clone --quiet --depth 1 --no-recurse-submodules --branch "$tag" "$url" "$dir"
    fi
    got=$(git -C "$dir" rev-parse HEAD)
    if [ "$got" != "$commit" ]; then
        echo "$name: $tag is $got, expected $commit" >&2
        exit 1
    fi
    echo "$name $tag $got"
done
