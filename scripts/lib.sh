#!/bin/bash
# Shared helpers for cs2-tweaks. Source this, don't execute it.
# Auto-detects the Ryzen 9 7950X3D V-cache CCD by L3 size.

set -euo pipefail

STATE_DIR="/var/lib/cs2-tweaks"
STATE_FILE="$STATE_DIR/state.env"

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m !! \033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m xx \033[0m %s\n' "$*" >&2; exit 1; }

as_root() {
    if [ "$(id -u)" -ne 0 ]; then
        exec sudo -E bash "$0" "$@"
    fi
}

run_as_user() {                      # run_as_user <command...>
    local uid bus
    uid=$(id -u "${SUDO_USER:-$USER}")
    bus="unix:path=/run/user/$uid/bus"
    sudo -u "${SUDO_USER:-$USER}" \
        env XDG_RUNTIME_DIR="/run/user/$uid" \
            DBUS_SESSION_BUS_ADDRESS="$bus" \
            DISPLAY="${DISPLAY:-:0}" \
        "$@"
}

# Collapse "0 1 2 3 4 5 6 7" -> "0-7"  (input MUST be sorted)
collapse_cpus() {
    local out="" start="" prev="" c item
    for c in $*; do
        if [ -z "$start" ]; then start=$c; prev=$c; continue; fi
        if [ $((c)) -eq $((prev + 1)) ]; then prev=$c; continue; fi
        if [ "$start" != "$prev" ]; then item="$start-$prev"; else item="$start"; fi
        out="${out:+$out,}$item"
        start=$c; prev=$c
    done
    if [ -n "$start" ]; then
        if [ "$start" != "$prev" ]; then item="$start-$prev"; else item="$start"; fi
        out="${out:+$out,}$item"
    fi
    echo "$out"
}

# Hex bitmask for a list of cpu ids (for smp_affinity / workqueue)
cpus_to_mask() {
    local m=0 c
    for c in "$@"; do m=$((m | (1 << c))); done
    printf '%x' "$m"
}

check_smt_off() {                    # returns 0 when SMT is disabled
    [ -e /sys/devices/system/cpu/smt/active ] \
        && [ "$(cat /sys/devices/system/cpu/smt/active)" = "0" ]
}

# Detect which CCD carries the 3D V-Cache (largest shared L3).
# Sets GAME_CPUS / OTHER_CPUS (range strings) and GAME_CCPU_LIST (space list).
detect_topology() {
    local c id size best_id="" best_size=0
    local -A group_cpu group_size
    for c in /sys/devices/system/cpu/cpu[0-9]*; do
        [ -r "$c/cache/index3/id" ] || continue
        id=$(cat "$c/cache/index3/id")
        size=$(cat "$c/cache/index3/size"); size=${size%K}
        group_cpu[$id]="${group_cpu[$id]:-} ${c##*cpu}"
        group_size[$id]=$((size > ${group_size[$id]:-0} ? size : ${group_size[$id]:-0}))
    done
    [ "${#group_size[@]}" -ge 2 ] || die "could not identify two CCDs - is this a dual-CCD X3D CPU?"
    for id in "${!group_size[@]}"; do
        if (( group_size[$id] > best_size )); then best_size=${group_size[$id]}; best_id=$id; fi
    done
    GAME_CPU_LIST=""
    OTHER_CPU_LIST=""
    for id in "${!group_cpu[@]}"; do
        if [ "$id" = "$best_id" ]; then
            GAME_CPU_LIST="${GAME_CPU_LIST}${group_cpu[$id]}"
        else
            OTHER_CPU_LIST="${OTHER_CPU_LIST}${group_cpu[$id]}"
        fi
    done
    GAME_CPUS=$(collapse_cpus $(echo "$GAME_CPU_LIST"  | tr ' ' '\n' | sort -n))
    OTHER_CPUS=$(collapse_cpus $(echo "$OTHER_CPU_LIST" | tr ' ' '\n' | sort -n))
    ALL_CPUS=$(collapse_cpus "$GAME_CPU_LIST $OTHER_CPU_LIST")
    export GAME_CPUS OTHER_CPUS ALL_CPUS GAME_CPU_LIST OTHER_CPU_LIST
}

require_7950x3d() {
    grep -qi "7950X3D" /proc/cpuinfo || return 1
}
