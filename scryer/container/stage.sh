#!/bin/sh
# Gather the worker image's files from the build stage.
#
#   scryer/container/stage.sh PREFIX FFMPEG BASE_LIBDIR STAGE
#
# PREFIX       where deps.sh --container installed the GPU user space
#              (the same path in the image)
# FFMPEG       the built ffmpeg program
# BASE_LIBDIR  the final base image's /usr/lib/x86_64-linux-gnu, copied into
#              the build stage: what the base already has is not copied again
# STAGE        an empty folder; it is copied to / in the image
#
# Copies ffmpeg, the VA drivers (Mesa's as links to its libgallium), the
# Quick Sync runtime, RADV and the Vulkan loader, then every shared library
# they need, found from their DT_NEEDED
# entries: from PREFIX/lib when built here, otherwise from the build stage's
# Debian system folder unless the base image has it. Each library is copied
# under its SONAME as a plain file and stripped. No headers, static archives,
# pkg-config files, CMake files or tools.

set -eu

prefix=$1 ffmpeg=$2 base=$3 stage=$4
multiarch=/usr/lib/x86_64-linux-gnu

[ -d "$stage" ] && [ -z "$(ls -A "$stage")" ] || { echo "$stage must be an empty folder" >&2; exit 1; }
mkdir -p "$stage$prefix/bin" "$stage$prefix/lib/dri" "$stage$prefix/lib/libmfx-gen" "$stage$multiarch"

copy_elf() {
    # copy_elf SOURCE DEST: dereferenced, stripped, read-only for all.
    cp -L "$1" "$2"
    strip --strip-unneeded "$2"
    chmod 0644 "$2"
}

# The programs and the libraries loaded by name at run time (dlopen), which
# no DT_NEEDED entry names.
copy_elf "$ffmpeg" "$stage$prefix/bin/ffmpeg"
chmod 0755 "$stage$prefix/bin/ffmpeg"
roots="$stage$prefix/bin/ffmpeg"
for f in lib/dri/iHD_drv_video.so \
        lib/libmfx-gen.so.1.2 lib/libmfx-gen/enctools.so \
        lib/libvulkan.so.1 lib/libvulkan_radeon.so; do
    [ -e "$prefix/$f" ] || { echo "missing $prefix/$f" >&2; exit 1; }
    copy_elf "$prefix/$f" "$stage$prefix/$f"
    roots="$roots $stage$prefix/$f"
done
# Mesa's VA drivers (radeonsi, and d3d12 for WSL2) are names for one object,
# its libgallium in PREFIX/lib: that object is copied once and each name
# links to it, as Mesa installs them. Nothing else of Mesa's DRI and EGL
# build is shipped.
gallium=
for name in radeonsi d3d12; do
    f="$prefix/lib/dri/${name}_drv_video.so"
    [ -L "$f" ] || { echo "$f is not a link to Mesa's libgallium" >&2; exit 1; }
    real=$(readlink -f "$f")
    [ "$(dirname "$real")" = "$prefix/lib" ] || { echo "$f resolves outside $prefix/lib: $real" >&2; exit 1; }
    if [ -z "$gallium" ]; then
        gallium=$(basename "$real")
        copy_elf "$real" "$stage$prefix/lib/$gallium"
        roots="$roots $stage$prefix/lib/$gallium"
    fi
    [ "$(basename "$real")" = "$gallium" ] || { echo "$f is not $gallium" >&2; exit 1; }
    ln -s "../$gallium" "$stage$prefix/lib/dri/${name}_drv_video.so"
done

# Data files the libraries read: RADV's ICD manifest (the loader searches
# PREFIX/share first) and libdrm's AMD GPU name table.
mkdir -p "$stage$prefix/share/vulkan/icd.d" "$stage$prefix/share/libdrm"
cp "$prefix"/share/vulkan/icd.d/radeon_icd.*.json "$stage$prefix/share/vulkan/icd.d/"
cp "$prefix/share/libdrm/amdgpu.ids" "$stage$prefix/share/libdrm/"
chmod 0644 "$stage$prefix"/share/vulkan/icd.d/* "$stage$prefix/share/libdrm/amdgpu.ids"

# DT_NEEDED closure.
queue=$roots
seen=" "
while [ -n "$queue" ]; do
    next=
    for obj in $queue; do
        for lib in $(objdump -p "$obj" | awk '$1 == "NEEDED" { print $2 }'); do
            case "$seen" in *" $lib "*) continue ;; esac
            seen="$seen$lib "
            if [ -e "$prefix/lib/$lib" ]; then
                dest="$stage$prefix/lib/$lib"
                [ -e "$dest" ] || copy_elf "$prefix/lib/$lib" "$dest"
            elif [ -e "$base/$lib" ]; then
                continue
            elif [ -e "$multiarch/$lib" ]; then
                dest="$stage$multiarch/$lib"
                copy_elf "$multiarch/$lib" "$dest"
            else
                echo "$obj needs $lib, which is nowhere" >&2
                exit 1
            fi
            next="$next $dest"
        done
    done
    queue=$next
done

# Nothing setuid or setgid, nothing writable by others.
chmod -R u-s,g-s,go-w "$stage"
find "$stage" -type f -exec ls -l {} + | awk '{ print $5, $9 }' | sed "s|$stage||" | sort -k2
find "$stage" -type l -exec ls -l {} + | awk '{ print $9, $10, $11 }' | sed "s|$stage||" | sort
