#!/bin/bash
# cs2-launch.sh - pin CS2 to the V-cache CCD once its process appears.
#
#   ./cs2-launch.sh [cpu-range] [timeout-seconds]
#
# Steam launch options (preferred, covers the whole Proton tree):
#   taskset -c 0-7 gamemoderun %command%
#
# This watcher is a belt-and-suspenders fallback: run it in a terminal,
# then launch CS2 normally. It re-affirms affinity + priority on the
# live process and prints proof.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib.sh"

detect_topology 2>/dev/null || GAME_CPUS="0-7"
GPUS="${1:-$GAME_CPUS}"
TIMEOUT="${2:-600}"

[ -e /sys/devices/system/cpu/smt/active ] && [ "$(cat /sys/devices/system/cpu/smt/active)" = "1" ] \
    && warn "SMT is ON - ranges include hyper-thread siblings. Disable HT in BIOS for clean pinning."

echo "waiting up to ${TIMEOUT}s for cs2 process (will pin to CPUs $GPUS)..."
deadline=$((SECONDS + TIMEOUT))
while (( SECONDS < deadline )); do
    pid=$(pgrep -x cs2 | head -n1 || true)
    if [ -n "${pid:-}" ]; then
        sleep 1                                   # let early engine init settle
        taskset -apc "$GPUS" "$pid" >/dev/null
        renice -n -20 -p "$pid" >/dev/null 2>&1 \
            && pr="nice -20" || pr="nice unchanged (run cpu-isolate.sh apply for nice limits)"
        allowed=$(grep Cpus_allowed_list "/proc/$pid/status")
        echo "cs2 (pid $pid): $allowed, $pr"
        echo "done - happy fragging."
        exit 0
    fi
    sleep 1
done
die "timed out waiting for cs2 process"
