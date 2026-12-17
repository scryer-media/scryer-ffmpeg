#!/bin/sh
# Hardware checks of the worker image on a host with an Intel GPU.
#
#   scryer/container/hwtest.sh IMAGE RENDER_NODE WORK_DIR [ENGINE]
#
# IMAGE        the built image (container/Dockerfile, target image)
# RENDER_NODE  the host's render node, e.g. /dev/dri/renderD128
# WORK_DIR     an empty host folder for the outputs; made writable to the
#              container's arbitrary user
# ENGINE       docker (default) or podman
#
# Every run is locked down the way an engine-neutral deployment would run
# it: an arbitrary non-root uid and gid, the render node's group added as a
# supplementary group, read-only root, all capabilities dropped, no new
# privileges, no network, a tmpfs for /tmp. The render node keeps its host
# name inside, and ffmpeg is told it explicitly.
#
# Prints one PASS/FAIL line per check and the driver lines from -v verbose.

set -u

image=${1:?usage: hwtest.sh IMAGE RENDER_NODE WORK_DIR [ENGINE]}
node=${2:?render node}
work=${3:?work dir}
engine=${4:-docker}
gid=$(stat -c %g "$node")
mkdir -p "$work" && chmod 1777 "$work"

failed=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; failed=1; }

run() {
    nice -n 19 "$engine" run --rm --network none --cpus 12 --memory 8g \
        --user 41234:41234 --group-add "$gid" --device "$node" \
        --read-only --tmpfs /tmp:size=256m --cap-drop ALL --security-opt no-new-privileges \
        -v "$work:/work" "$@"
}
ff() { run "$image" -nostdin -hide_banner -y "$@"; }

frames() {
    # frames FILTER_PREFIX INPUT_ARGS...: decoded frame count, from -progress.
    pre=$1; shift
    ff "$@" -map 0:v:0 -vf "${pre}format=yuv420p" -c:v rawvideo -f matroska -progress pipe:1 /dev/null 2>/dev/null |
        sed -n 's/^frame=//p' | tail -n 1
}

ff -hwaccels > "$work/hwaccels.txt" 2>&1
ff -encoders > "$work/encoders.txt" 2>&1
for h in vaapi qsv cuda vulkan; do
    grep -qx "$h" "$work/hwaccels.txt" && pass "hwaccel $h listed" || fail "hwaccel $h missing"
done
for e in hevc_vaapi hevc_qsv av1_vaapi av1_qsv hevc_nvenc av1_nvenc hevc_vulkan av1_vulkan \
         h264_vaapi h264_qsv h264_nvenc h264_vulkan libx264; do
    grep -q " $e " "$work/encoders.txt" && pass "encoder $e listed" || fail "encoder $e missing"
done

va="-init_hw_device vaapi=va:$node"
encode() {
    name=$1 enc=$2 dev=$3 graph=$4
    # shellcheck disable=SC2086
    if ff -v verbose $dev -filter_complex "$graph" -c:v "$enc" -f matroska "/work/$name.mkv" > "$work/$name.log" 2>&1; then
        sw=$(frames "" -i "/work/$name.mkv")
        # shellcheck disable=SC2086
        hw=$(frames "hwdownload,format=nv12," $va -hwaccel vaapi -hwaccel_device va -hwaccel_output_format vaapi -i "/work/$name.mkv")
        [ "$sw" = 96 ] && pass "$name: software decode $sw frames" || fail "$name: software decode $sw frames, expected 96"
        [ "$hw" = 96 ] && pass "$name: VAAPI decode $hw frames" || fail "$name: VAAPI decode $hw frames, expected 96"
    else
        fail "$name: $(tail -n 1 "$work/$name.log")"
    fi
    grep -E "libva info|Trying to load|Loaded|libmfx|runtime|driver" "$work/$name.log" | sed "s/^/  $name| /"
}
encode hevc_vaapi hevc_vaapi "$va -filter_hw_device va" "testsrc2=s=1280x720:r=24:d=4,format=nv12,hwupload"
encode hevc_qsv hevc_qsv "$va -init_hw_device qsv=qs@va -filter_hw_device qs" "testsrc2=s=1280x720:r=24:d=4,format=nv12,hwupload=extra_hw_frames=64"
encode h264_vaapi h264_vaapi "$va -filter_hw_device va" "testsrc2=s=1280x720:r=24:d=4,format=nv12,hwupload"
encode h264_qsv h264_qsv "$va -init_hw_device qsv=qs@va -filter_hw_device qs" "testsrc2=s=1280x720:r=24:d=4,format=nv12,hwupload=extra_hw_frames=64"
for enc in av1_vaapi av1_qsv; do
    dev="$va -filter_hw_device va"; graph="testsrc2=s=1280x720:r=24:d=4,format=nv12,hwupload"
    [ "$enc" = av1_qsv ] && dev="$va -init_hw_device qsv=qs@va -filter_hw_device qs" && graph="$graph=extra_hw_frames=64"
    # shellcheck disable=SC2086
    if ff -v verbose $dev -filter_complex "$graph" -c:v "$enc" -f matroska "/work/$enc.mkv" > "$work/$enc.log" 2>&1; then
        echo "NOTE $enc encoded on this GPU"
    else
        echo "NOTE $enc refused, as expected without an AV1 encode entry point: $(grep -iE 'entrypoint|not supported|unsupported|error' "$work/$enc.log" | tail -n 1)"
    fi
done

exit $failed
