#!/bin/sh
# Run smoke.sh on macOS with a time limit, and say where it stopped.
#
#   scryer/smoke-macos.sh FFMPEG WORK_DIR [SECONDS]
#
# A run takes about a minute. After SECONDS (default 240) this prints the
# run's processes and a stack sample of each ffmpeg among them, stops them,
# prints the end of the newest error files and fails. The last PASS line is
# the last check that finished.

set -eu

[ $# -ge 2 ] || { echo "usage: smoke-macos.sh FFMPEG WORK_DIR [SECONDS]" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
ff=$1 work=$2 limit=${3:-240}

# A process group of its own, so only this run's processes are looked at or
# stopped.
set -m
sh "$here/smoke.sh" "$ff" "$work" < /dev/null &
run=$!
set +m
trap 'kill -9 -- "-$run" 2>/dev/null || true' EXIT

start=$(date +%s)
while kill -0 "$run" 2>/dev/null; do
    if [ $(($(date +%s) - start)) -ge "$limit" ]; then
        echo "FAIL the smoke test was still running after $limit s"
        ps -o pid,ppid,stat,etime,time,command -g "$run" || true
        for p in $(pgrep -g "$run" -x ffmpeg); do
            sample "$p" 2 -mayDie -file "$work/sample-$p.txt" 2>&1 || true
            head -n 300 "$work/sample-$p.txt" || true
        done
        kill -9 -- "-$run" 2>/dev/null || true
        # shellcheck disable=SC2012
        ls -t "$work"/*.err 2>/dev/null | head -n 3 | while IFS= read -r f; do
            echo "--- $f"
            tail -n 20 "$f"
        done
        exit 1
    fi
    sleep 1
done
status=0
wait "$run" || status=$?
exit $status
