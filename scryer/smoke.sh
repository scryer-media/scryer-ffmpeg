#!/bin/sh
# Smoke test a built ffmpeg in the transcode worker's argument shapes.
#
#   scryer/smoke.sh FFMPEG [WORK_DIR]
#
# Uses FFMPEG alone: it makes its own synthetic sources, runs each software
# encoder and the Opus side stream the way the worker composes a pass, then
# decodes every output with the same binary and checks frame counts, segment
# cut points, pixel formats and the audio layout. One line per check; exits
# non-zero if any check fails. WORK_DIR defaults to a new temporary folder.
#
# The build has no PCM encoder, so the multichannel PCM source is written by
# mkv_pcm below: a few fixed EBML elements around a square
# wave, in plain sh and printf.

set -u

ff=${1:?usage: smoke.sh FFMPEG [WORK_DIR]}
case "$ff" in /*) ;; *) ff="$(pwd)/$ff" ;; esac
work=${2:-$(mktemp -d "${TMPDIR:-/tmp}/scryer-smoke.XXXXXX")}
mkdir -p "$work" && cd "$work" || exit 2

failed=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; failed=1; }
skip() { echo "SKIP $*"; }

ffq() { "$ff" -nostdin -hide_banner -v error -y "$@"; }

# Frames a decode of the input options "$@" produces, from ffmpeg's own
# progress report. Frames go to Matroska as rawvideo, the way the worker's
# decode probe writes them. Matroska takes
# raw 8-bit 4:2:0 only, so deeper sources are converted first.
decoded_frames() {
    ffq "$@" -map 0:v:0 -vf format=yuv420p -c:v rawvideo -f matroska -progress pipe:1 /dev/null 2> decode.err |
        sed -n 's/^frame=//p' | tail -n 1
}

# The first video stream line ffmpeg prints for a file.
video_line() {
    "$ff" -nostdin -hide_banner -i "$1" 2>&1 | grep 'Video:' | head -n 1
}

has_decoder() { "$ff" -hide_banner -decoders 2>/dev/null | grep -q " $1 "; }
has_encoder() { "$ff" -hide_banner -encoders 2>/dev/null | grep -q " $1 "; }

# --- PCM source: Matroska, 16-bit PCM ----------------------------------------

# One byte per hex argument.
bytes() {
    for h in "$@"; do
        # shellcheck disable=SC2059
        printf "\\$(printf %03o $((0x$h)))"
    done
}

# An EBML size as eight bytes: 0x01 then the size in seven bytes.
size8() {
    bytes 01
    i=6
    while [ $i -ge 0 ]; do
        # shellcheck disable=SC2059
        printf "\\$(printf %03o $((($1 >> (8 * i)) & 255)))"
        i=$((i - 1))
    done
}

# mkv_pcm OUT SECONDS [FROM UNTIL]: 5.1 at 44.1 kHz, a 490 Hz square wave on
# every channel, one 100 ms block per cluster. Blocks from FROM ms up to
# UNTIL ms are left out, which makes a gap.
mkv_pcm() {
    out=$1 secs=$2 gap_from=${3:-0} gap_until=${4:-0}
    rate=44100 ch=6 block=4410 half=45
    # One period: 45 frames at +8000, 45 at -8000 (little endian).
    : > hi.bin; : > lo.bin
    n=0; while [ $n -lt $ch ]; do bytes 40 1f >> hi.bin; bytes c0 e0 >> lo.bin; n=$((n + 1)); done
    : > period.bin
    n=0; while [ $n -lt $half ]; do cat hi.bin >> period.bin; n=$((n + 1)); done
    n=0; while [ $n -lt $half ]; do cat lo.bin >> period.bin; n=$((n + 1)); done
    : > pcm.bin
    n=0; while [ $n -lt $((block / (2 * half))) ]; do cat period.bin >> pcm.bin; n=$((n + 1)); done
    payload=$((block * ch * 2))
    {
        # EBML header: DocType matroska, DocTypeVersion 4, DocTypeReadVersion 2.
        bytes 1a 45 df a3 93  42 82 88; printf matroska; bytes 42 87 81 04  42 85 81 02
        # Segment of unknown size.
        bytes 18 53 80 67 01 ff ff ff ff ff ff ff
        # Info: TimecodeScale 1 ms.
        bytes 15 49 a9 66 87  2a d7 b1 83 0f 42 40
        # Tracks: one audio track, A_PCM/INT/LIT, 44100 Hz, 6 channels, 16 bit.
        bytes 16 54 ae 6b ae  ae ac  d7 81 01  73 c5 81 01  83 81 02  86 8d; printf A_PCM/INT/LIT
        bytes e1 91  b5 88 40 e5 88 80 00 00 00 00  9f 81 06  62 64 81 10
        t=0 ms=0
        while [ $t -lt $((secs * rate)) ]; do
            ms=$((t * 1000 / rate))
            if [ $ms -ge "$gap_from" ] && [ $ms -lt "$gap_until" ]; then
                t=$((t + block)); continue
            fi
            # Cluster: Timecode (2 bytes) then one SimpleBlock.
            bytes 1f 43 b6 75; size8 $((4 + 1 + 8 + 4 + payload))
            bytes e7 82 $(printf '%02x %02x' $((ms >> 8)) $((ms & 255)))
            bytes a3; size8 $((4 + payload)); bytes 81 00 00 80
            cat pcm.bin
            t=$((t + block))
        done
    } > "$out"
    rm -f hi.bin lo.bin period.bin pcm.bin
}

# --- Sources ------------------------------------------------------------------

# 4 s at 24 fps (96 frames) of HEVC from libx265.
src=src.mkv
if ffq -filter_complex "testsrc2=s=640x360:r=24:d=4,format=yuv420p" -c:v libx265 -preset ultrafast \
        -x265-params log-level=error -f matroska "$src" 2> source.err; then
    n=$(decoded_frames -i "$src")
    [ "$n" = 96 ] && pass "source video: 96 frames" || fail "source video: $n frames, expected 96"
else
    fail "source video: $(tail -n 1 source.err)"; exit 1
fi

if mkv_pcm pcm51.mkv 6 && "$ff" -nostdin -hide_banner -i pcm51.mkv 2>&1 | grep -q 'pcm_s16le, 44100 Hz, 5.1'; then
    pass "source audio: pcm_s16le 44100 Hz 5.1"
else
    fail "source audio: ffmpeg did not read the PCM source"
fi

# --- Video passes: the reference composer's shape -----------------------------
#
# A restart at 1.5 s inside a 4 s source, key frames forced at 1.5 and 2.5,
# and one cut. -force_key_frames takes timestamps (absolute under -copyts);
# -segment_times counts from the first packet, so the cut at 2.5 is 1.0.
# Expected: two segments, 1.5-2.5 and 2.5-4.0, 24 + 36 = 60 frames.

av1_decode=
if has_decoder libdav1d; then
    av1_decode="-c:v libdav1d"
elif [ "$(uname -s)" = Darwin ]; then
    av1_decode="-hwaccel videotoolbox"
fi

video_pass() {
    name=$1 enc=$2 codec=$3 pixfmt=$4; shift 4
    if ! has_encoder "$enc"; then fail "$name: encoder $enc is not in this build"; return; fi
    rm -f "$name"_*.mkv "$name.csv"
    if ! ffq -copyts -ss 1.5 -f matroska -i "$src" -map 0:v:0 -vf trim=start=1.5 \
            -c:v "$enc" "$@" -force_key_frames 1.5,2.5 -avoid_negative_ts disabled \
            -f segment -segment_times 1.0 -segment_format matroska \
            -segment_list "$name.csv" -segment_list_type csv "${name}_%04d.mkv" 2> "$name.err"; then
        fail "$name: $(tail -n 1 "$name.err")"; return
    fi
    cuts=$(cut -d, -f2,3 "$name.csv" | tr '\n' ' ')
    [ "$cuts" = "0.000000,2.500000 2.500000,4.000000 " ] &&
        pass "$name: segments $cuts" || fail "$name: segments $cuts, expected cuts at 2.5"
    line=$(video_line "${name}_0000.mkv")
    case "$line" in
        *"Video: $codec"*"$pixfmt("*) pass "$name: $codec $pixfmt" ;;
        *) fail "$name: stream is '$line', expected $codec $pixfmt" ;;
    esac
    if [ "$codec" = av1 ] && [ -z "$av1_decode" ]; then
        skip "$name: no AV1 decoder in this build (libdav1d not linked, no hardware decode)"
        return
    fi
    total=0 counts=
    for f in "${name}"_*.mkv; do
        dec=
        [ "$codec" = av1 ] && dec=$av1_decode
        # shellcheck disable=SC2086
        n=$(decoded_frames $dec -i "$f")
        counts="$counts$n "
        total=$((total + ${n:-0}))
    done
    [ "$counts" = "24 36 " ] && pass "$name: decoded $counts= $total frames" ||
        fail "$name: decoded ${counts}frames, expected 24 36"
}

video_pass svtav1   libsvtav1  av1  yuv420p      -preset 8 -crf 35 -g 48 -svtav1-params tune=0:film-grain=8
video_pass aom      libaom-av1 av1  yuv420p      -cpu-used 6 -crf 40 -g 48
video_pass x265_8   libx265    hevc yuv420p      -forced-idr 1 -preset fast -crf 28 -x265-params log-level=error
video_pass x265_10  libx265    hevc yuv420p10le  -pix_fmt yuv420p10le -forced-idr 1 -preset fast -crf 28 -x265-params log-level=error
video_pass x265_12  libx265    hevc yuv420p12le  -pix_fmt yuv420p12le -forced-idr 1 -preset fast -crf 28 -x265-params log-level=error
video_pass x264_8   libx264    h264 yuv420p      -forced-idr 1 -preset fast -crf 28
video_pass x264_10  libx264    h264 yuv420p10le  -pix_fmt yuv420p10le -forced-idr 1 -preset fast -crf 28

# --- Tone mapping: a PQ BT.2020 source to SDR BT.709 H.264 in MP4 -------------
#
# The HDR source is the test pattern converted to PQ and BT.2020 by zscale,
# tagged so, with HDR10 mastering display and content light metadata. The
# SDR pass goes through linear light, tonemap and back to BT.709, deletes
# that side data from the frames, then goes to libx264 and the mp4 muxer,
# and is read back through the mov demuxer, which must find none of it.

if ffq -filter_complex "testsrc2=s=640x360:r=24:d=4,zscale=tin=bt709:min=bt709:pin=bt709:rin=full:t=smpte2084:m=bt2020nc:p=bt2020:r=tv:npl=100,format=yuv420p10le" \
        -c:v libx265 -preset ultrafast \
        -x265-params "log-level=error:hdr10=1:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400" \
        -color_trc smpte2084 -colorspace bt2020nc -color_primaries bt2020 -color_range tv \
        -f matroska hdr.mkv 2> hdr.err; then
    case "$(video_line hdr.mkv)" in
        *"yuv420p10le(tv, bt2020nc/bt2020/smpte2084"*) pass "hdr source: PQ BT.2020" ;;
        *) fail "hdr source: stream is '$(video_line hdr.mkv)'" ;;
    esac
    if ffq -i hdr.mkv -map 0:v:0 \
            -vf "zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p,sidedata=mode=delete:type=MASTERING_DISPLAY_METADATA,sidedata=mode=delete:type=CONTENT_LIGHT_LEVEL" \
            -c:v libx264 -preset fast -crf 23 \
            -color_trc bt709 -colorspace bt709 -color_primaries bt709 -color_range tv \
            -f mp4 sdr.mp4 2> sdr.err; then
        case "$(video_line sdr.mp4)" in
            *"Video: h264"*"yuv420p(tv, bt709"*) pass "tonemap: h264 yuv420p BT.709 in MP4" ;;
            *) fail "tonemap: stream is '$(video_line sdr.mp4)'" ;;
        esac
        if "$ff" -nostdin -hide_banner -i sdr.mp4 2>&1 | grep -Eiq 'mastering display|content light'; then
            fail "tonemap: the SDR stream still states HDR mastering display or content light"
        else
            pass "tonemap: no mastering display or content light side data"
        fi
        n=$(decoded_frames -i sdr.mp4)
        [ "$n" = 96 ] && pass "tonemap: decoded 96 frames from MP4" || fail "tonemap: decoded $n frames, expected 96"
    else
        fail "tonemap: $(tail -n 1 sdr.err)"
    fi
else
    fail "hdr source: $(tail -n 1 hdr.err)"
fi

# --- Opus side stream: 5.1 at 44.1 kHz to stereo 48 kHz, Matroska on stdout ---

if ffq -copyts -f matroska -i pcm51.mkv -map 0:a:0 \
        -filter:a "asetpts=expr=PTS,atrim=start_pts=0,aresample=sample_rate=48000" \
        -c:a libopus -ac 2 -b:a 160k -avoid_negative_ts disabled -f matroska pipe:1 > side.mka 2> opus.err; then
    line=$("$ff" -nostdin -hide_banner -i side.mka 2>&1 | grep 'Audio:')
    case "$line" in
        *"Audio: opus, 48000 Hz, stereo"*) pass "opus: opus 48000 Hz stereo" ;;
        *) fail "opus: stream is '$line'" ;;
    esac
    # Decode it back; ffmpeg's progress gives the decoded duration.
    us=$(ffq -i side.mka -map 0:a:0 -c:a libopus -b:a 64k -f matroska -progress pipe:1 /dev/null 2> opus.err |
        sed -n 's/^out_time_us=//p' | tail -n 1)
    ms=$(( ${us:-0} / 1000 ))
    [ "$ms" -ge 5900 ] && [ "$ms" -le 6100 ] && pass "opus: decoded ${ms} ms of 6000" ||
        fail "opus: decoded ${ms} ms, expected about 6000"
else
    fail "opus: $(tail -n 1 opus.err)"
fi

# --- One audio track copied and converted, with a gap --------------------------
#
# The converter runs ahead of a video encoder that holds its first packets
# back, so the scheduler pauses it. It must wake it again while the same
# track's copy is being read, or the whole run stops. Reading the source at a
# steady rate makes the pause certain.

if mkv_pcm gap.mkv 8 300 800 &&
        ffq -filter_complex "testsrc2=s=320x180:r=24:d=8,format=yuv420p" -i gap.mkv -map 0:a:0 \
            -c:v libx265 -preset ultrafast -x265-params log-level=error \
            -c:a flac -f matroska gapped.mkv 2> gap.err; then
    ffq -copyts -readrate 8 -f matroska -i gapped.mkv \
        -map 0:v:0 -fps_mode passthrough -c:v libx265 -preset ultrafast \
        -x265-params log-level=error:rc-lookahead=100 \
        -avoid_negative_ts disabled -f matroska gap_video.mkv \
        -map 0:a:0 -map 0:a:0 -c:a:0 copy \
        -filter:a:1 aresample=sample_rate=48000:async=1:min_hard_comp=0.02 \
        -c:a:1 libopus -ac:a:1 2 -b:a:1 160k \
        -avoid_negative_ts disabled -f matroska gap_side.mka 2> gap.err &
    pid=$! left=120
    while [ $left -gt 0 ] && kill -0 $pid 2>/dev/null; do sleep 1; left=$((left - 1)); done
    if kill -0 $pid 2>/dev/null; then
        kill -9 $pid; wait $pid 2>/dev/null
        fail "audio gap: the run stopped moving"
    elif wait $pid; then
        pass "audio gap: copied and converted"
    else
        fail "audio gap: $(tail -n 1 gap.err)"
    fi
else
    fail "audio gap source: $(tail -n 1 gap.err)"
fi

# --- Filters and the AAC encoder ----------------------------------------------

n=$(ffq -filter_complex "testsrc2=s=320x180:r=24:d=2,format=yuv420p,bwdif=mode=send_frame:deint=all" \
        -c:v rawvideo -f matroska -progress pipe:1 /dev/null 2> bwdif.err | sed -n 's/^frame=//p' | tail -n 1)
[ "$n" = 48 ] && pass "bwdif: $n frames" || fail "bwdif: ${n:-0} frames, expected 48: $(tail -n 1 bwdif.err)"

# A field sample: idet's verdicts printed per frame, the frames to the null muxer.
n=$(ffq -filter_complex "testsrc2=s=320x180:r=30000/1001:d=2,format=yuv420p,idet,metadata=mode=print:file=pipe\\\\:1" \
        -c:v rawvideo -f null - 2> idet.err | grep -c '^lavfi.idet.single.current_frame=')
[ "$n" = 60 ] && pass "idet: $n verdicts" || fail "idet: ${n:-0} verdicts, expected 60: $(tail -n 1 idet.err)"

# An inverse telecine: 60 frames at 30000/1001 to 48, at 1001/24000 s apart.
n=$(ffq -filter_complex "testsrc2=s=320x180:r=30000/1001:d=2,format=yuv420p,fieldmatch=order=auto:combmatch=full,yadif=mode=send_frame:parity=auto:deint=interlaced,decimate,settb=expr=1/240000,setpts=expr=N*10010" \
        -c:v rawvideo -f matroska -progress pipe:1 /dev/null 2> ivtc.err | sed -n 's/^frame=//p' | tail -n 1)
[ "$n" = 48 ] && pass "inverse telecine: $n frames" || fail "inverse telecine: ${n:-0} frames, expected 48: $(tail -n 1 ivtc.err)"

if ffq -f matroska -i pcm51.mkv -map 0:a:0 \
        -af "pan=stereo|FL=0.5*FL+0.5*FC|FR=0.5*FR+0.5*FC,loudnorm=I=-23:TP=-2:LRA=7,aresample=48000" \
        -c:a aac -b:a 160k -f matroska aac.mka 2> aac.err; then
    line=$("$ff" -nostdin -hide_banner -i aac.mka 2>&1 | grep 'Audio:')
    case "$line" in
        *"Audio: aac (LC), 48000 Hz, stereo"*) pass "aac: downmixed, normalised, 48000 Hz stereo" ;;
        *) fail "aac: stream is '$line'" ;;
    esac
else
    fail "aac: $(tail -n 1 aac.err)"
fi

# --- Expert filters and audio encoders ------------------------------------------

n=$(ffq -filter_complex "testsrc2=s=320x180:r=24:d=2,format=yuv420p,yadif,hqdn3d,unsharp,eq=contrast=1.1,deband,pad=336:192:8:6,setsar=1,setdar=7/4,setpts=PTS-STARTPTS,fps=12" \
        -c:v rawvideo -f matroska -progress pipe:1 /dev/null 2> expertv.err | sed -n 's/^frame=//p' | tail -n 1)
[ "$n" = 24 ] && pass "expert video filters: $n frames" || fail "expert video filters: ${n:-0} frames, expected 24: $(tail -n 1 expertv.err)"

for enc in ac3 eac3; do
    if ffq -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=2" \
            -af "volume=0.8,dynaudnorm,acompressor,alimiter,channelmap=map=0:channel_layout=mono" \
            -c:a "$enc" -b:a 96k -f matroska "expert-$enc.mka" 2> experta.err; then
        line=$("$ff" -nostdin -hide_banner -i "expert-$enc.mka" 2>&1 | grep 'Audio:')
        case "$line" in
            *"Audio: $enc"*) pass "expert audio: sine through the filters to $enc" ;;
            *) fail "expert audio $enc: stream is '$line'" ;;
        esac
    else
        fail "expert audio $enc: $(tail -n 1 experta.err)"
    fi
done

# --- Comparison copies: to MP4 through the Annex B filters -----------------------

for pair in "libx265 hevc_mp4toannexb hvc1" "libx264 h264_mp4toannexb avc1"; do
    set -- $pair
    if ffq -filter_complex "testsrc2=s=320x180:r=24:d=2,format=yuv420p" -c:v "$1" -f matroska "cmp-$1.mkv" 2> cmp.err &&
            ffq -f matroska -i "cmp-$1.mkv" -map 0:v:0 -c:v copy -bsf:v "$2" -tag:v "$3" -movflags +faststart -f mp4 "cmp-$1.mp4" 2> cmp.err; then
        n=$(decoded_frames -f mov -i "cmp-$1.mp4")
        [ "$n" = 48 ] && pass "comparison copy: $2 to MP4, $n frames" || fail "comparison copy $2: ${n:-0} frames, expected 48: $(tail -n 1 decode.err)"
    else
        fail "comparison copy $2: $(tail -n 1 cmp.err)"
    fi
done

# --- Previews: still sheets as AVIF files, and an MP4 clip ----------------------
# The worker's stills shape: the first frame at or after each time, square
# pixels in full range, tiled 2 by 2, one AVIF file a sheet, encoded by
# libaom-av1 as a still picture. Five frames make two sheets, the second
# partly filled. Each sheet is read back through the mov demuxer and decoded.
# The clip is the worker's shape too, read back the same way.

if ffq -filter_complex "testsrc2=s=640x360:r=24:d=12,format=yuv420p" -c:v libx264 -g 24 -f matroska pv.mkv 2> pv.err; then
    pick=""
    for t in 0.000000 1.000000 2.500000 4.000000 9.000000; do
        pick="$pick${pick:++}gte(t\\,$t)*not(gte(prev_t\\,$t))"
    done
    rm -f s*.avif
    if ffq -ss 1.000000 -t 10.000000 -f matroska -i pv.mkv -map 0:V:0 -an -sn -dn \
            -vf "select=expr=$pick,scale=w=320:h=trunc(320/dar/2)*2:out_range=full,format=pix_fmts=yuv420p,tile=layout=2x2" \
            -fps_mode passthrough -frames:v 2 -c:v libaom-av1 -still-picture 1 -cpu-used 6 -crf 20 \
            -f image2 -start_number 0 s%d.avif 2> pv.err; then
        sheets=0
        for f in s0.avif s1.avif; do
            [ -e "$f" ] && [ "$(decoded_frames -f mov -i "$f")" = 1 ] && video_line "$f" | grep -q '640x360' && sheets=$((sheets + 1))
        done
        [ "$sheets" = 2 ] && [ ! -e s2.avif ] && pass "previews: two AVIF sheets" || fail "previews: $sheets AVIF sheets of 640x360, expected 2: $(tail -n 1 decode.err)"
    else
        fail "previews stills: $(tail -n 1 pv.err)"
    fi
    # Stills far apart, as runs: each keeps its frames as rawvideo in
    # Matroska, and a last run joins and lays them out.
    rm -f p0.mkv p1.mkv s*.avif
    if ffq -t 2.000000 -f matroska -i pv.mkv -map 0:V:0 -an -sn -dn \
            -vf "select=expr=gte(t\\,0.000000)*not(gte(prev_t\\,0.000000))+gte(t\\,1.000000)*not(gte(prev_t\\,1.000000)),scale=w=320:h=trunc(320/dar/2)*2:out_range=full,format=pix_fmts=yuv420p" \
            -fps_mode passthrough -frames:v 2 -c:v rawvideo -f matroska p0.mkv 2> pv.err &&
        ffq -ss 8.000000 -t 3.000000 -f matroska -i pv.mkv -map 0:V:0 -an -sn -dn \
            -vf "select=expr=gte(t\\,1.000000)*not(gte(prev_t\\,1.000000)),scale=w=320:h=trunc(320/dar/2)*2:out_range=full,format=pix_fmts=yuv420p" \
            -fps_mode passthrough -frames:v 1 -c:v rawvideo -f matroska p1.mkv 2>> pv.err &&
        ffq -f matroska -protocol_whitelist file -i p0.mkv -f matroska -protocol_whitelist file -i p1.mkv \
            -filter_complex "[0:v][1:v]concat=n=2:v=1:a=0,tile=layout=2x2[s]" -map "[s]" -fps_mode passthrough \
            -frames:v 1 -c:v libaom-av1 -still-picture 1 -cpu-used 6 -crf 20 -f image2 -start_number 0 s%d.avif 2>> pv.err; then
        [ "$(decoded_frames -f mov -i s0.avif)" = 1 ] && video_line s0.avif | grep -q '640x360' && [ ! -e s1.avif ] &&
            pass "previews: a sheet from stills read in runs" || fail "previews runs: no 640x360 sheet: $(tail -n 1 decode.err)"
    else
        fail "previews runs: $(tail -n 1 pv.err)"
    fi
    if ffq -ss 2.000000 -t 4.000000 -f matroska -i pv.mkv -map 0:V:0 -map 0:a:0? -sn -dn \
            -vf "scale=w=trunc(480*dar/2)*2:h=480,format=pix_fmts=yuv420p" -c:v libx264 -preset veryfast -crf 23 \
            -c:a aac -ac 2 -b:a 128k -movflags +faststart -f mp4 clip.mp4 2> pv.err; then
        n=$(decoded_frames -f mov -i clip.mp4)
        [ "$n" = 96 ] && pass "previews: clip of $n frames in MP4" || fail "previews clip: ${n:-0} frames, expected 96: $(tail -n 1 decode.err)"
    else
        fail "previews clip: $(tail -n 1 pv.err)"
    fi
else
    fail "previews source: $(tail -n 1 pv.err)"
fi

# --- Menu text: the language data compiled in, by the ocr filter -----------------
# Two grey 48x16 rawvideo frames in Matroska: a word in a 5x7 dot font, then
# nothing. The same words come back with a second language loaded beside
# English, and a language that is not built in is left out.

{
    printf '%s' ................................................
    printf '%s' ................................................
    printf '%s' ................................................
    printf '%s' ................................................
    printf '%s' ......#...#.#####.#...#.#...#...................
    printf '%s' ......##.##.#.....##..#.#...#...................
    printf '%s' ......#.#.#.#.....#.#.#.#...#...................
    printf '%s' ......#.#.#.####..#.#.#.#...#...................
    printf '%s' ......#...#.#.....#.#.#.#...#...................
    printf '%s' ......#...#.#.....#..##.#...#...................
    printf '%s' ......#...#.#####.#...#..###....................
    printf '%s' ................................................
    printf '%s' ................................................
    printf '%s' ................................................
    printf '%s' ................................................
    printf '%s' ................................................
} > word.txt
LC_ALL=C tr '.#' '\000\377' < word.txt > word.gray
LC_ALL=C tr '.#' '\000\000' < word.txt > blank.gray
{
    bytes 1a 45 df a3 93  42 82 88; printf matroska; bytes 42 87 81 04  42 85 81 02
    bytes 18 53 80 67 01 ff ff ff ff ff ff ff
    bytes 15 49 a9 66 87  2a d7 b1 83 0f 42 40
    # One video track, V_UNCOMPRESSED, 48x16, ColourSpace Y800.
    bytes 16 54 ae 6b ac  ae aa  d7 81 01  73 c5 81 01  83 81 01  86 8e; printf V_UNCOMPRESSED
    bytes e0 8e  b0 81 30  ba 81 10  2e b5 24 84; printf Y800
    for f in word:00 blank:01; do
        bytes 1f 43 b6 75; size8 $((3 + 1 + 8 + 4 + 768))
        bytes e7 81 "${f#*:}"
        bytes a3; size8 772; bytes 81 00 00 80
        cat "${f%:*}.gray"
    done
} > ocr.mkv
for lang in eng jpn+eng none+eng; do
    ffq -f matroska -i ocr.mkv -map 0:v:0 \
        -vf "scale=w=iw*6:h=ih*6:flags=lanczos,ocr=language=$lang:whitelist=:psm=6,metadata=mode=print:key=lavfi.ocr.text:file=-" \
        -fps_mode passthrough -c:v rawvideo -f null - > ocr.txt 2> ocr.err
    text=$(grep -v '^frame:' ocr.txt | grep . | tr '\n' ' ')
    [ "$text" = "lavfi.ocr.text=MENU lavfi.ocr.text= " ] && pass "menu text: read with $lang" ||
        fail "menu text with $lang: '$text' $(tail -n 1 ocr.err)"
done

echo "work dir: $work"
exit $failed
