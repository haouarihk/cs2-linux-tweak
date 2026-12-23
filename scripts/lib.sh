#!/bin/bash
# Shared helpers for cs2-tweaks. Source this, don't execute it.
# Auto-detects the Ryzen 9 7950X3D V-cache CCD by L3 size.

set -euo pipefail

STATE_DIR="/var/lib/cs2-tweaks"
STATE_FILE="$STATE_DIR/state.env"
PROC_IRQ="${PROC_IRQ:-/proc/irq}"     # overridable for tests
LIMITS_MARKER="# cs2-tweaks"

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
    if [ "$(id -u)" = "$uid" ]; then "$@"; return; fi
    bus="unix:path=/run/user/$uid/bus"
    sudo -u "${SUDO_USER:-$USER}" \
        env XDG_RUNTIME_DIR="/run/user/$uid" \
            DBUS_SESSION_BUS_ADDRESS="$bus" \
            DISPLAY="${DISPLAY:-:0}" \
            HOME="$(getent passwd "$uid" | cut -d: -f6)" \
        "$@"
}

# Collapse "0 1 2 3 4 5 6 7" -> "0-7"  (any order)
collapse_cpus() {
    local out="" start="" prev="" c item
    for c in $(printf '%s\n' $* | sort -n); do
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
    if [ "${#group_size[@]}" -lt 2 ]; then
        warn "could not identify two CCDs - is this a dual-CCD X3D CPU?"
        return 1
    fi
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
    GAME_CPUS=$(collapse_cpus "$GAME_CPU_LIST")
    OTHER_CPUS=$(collapse_cpus "$OTHER_CPU_LIST")
    ALL_CPU_LIST="$GAME_CPU_LIST $OTHER_CPU_LIST"
    ALL_CPUS=$(collapse_cpus "$ALL_CPU_LIST")
    export GAME_CPUS OTHER_CPUS ALL_CPUS GAME_CPU_LIST OTHER_CPU_LIST ALL_CPU_LIST
}

require_7950x3d() {
    grep -qi "7950X3D" /proc/cpuinfo || return 1
}

# Selected value of a sysfs choice file: "always [madvise] never" -> "madvise"
sysfs_selected() {
    sed -n 's/.*\[\(.*\)\].*/\1/p' "$1"
}

# True if the IRQ belongs to a network interface. The handler names are the
# subdirectories of /proc/irq/<n>/.
is_nic_irq() {                       # is_nic_irq <irq-number>
    local d
    for d in "$PROC_IRQ/$1"/*/; do
        d=${d%/}
        case "${d##*/}" in
            enp*|eth*|wlp*|r81*|eno*|wlx*|bond*|team*) return 0 ;;
        esac
    done
    return 1
}

# Remove our block (marker + the two lines after it).
limits_remove() {                    # limits_remove <file>
    sed -i "/^$LIMITS_MARKER\$/,+2d" "$1"
}

# "-" sets soft AND hard: with only a hard limit, `nice -n -20` is still refused.
limits_write() {                     # limits_write <file> <user>
    if grep -qxF "$2 - nice -20" "$1" && grep -qxF "$2 - rtprio 95" "$1"; then
        return 0
    fi
    limits_remove "$1"
    printf '%s\n' "$LIMITS_MARKER" "$2 - rtprio 95" "$2 - nice -20" >> "$1"
}

detect_audio_backend() {             # pipewire | pulseaudio | unknown
    if pgrep -x pipewire >/dev/null 2>&1; then
        echo "pipewire"
    elif pgrep -x pulseaudio >/dev/null 2>&1; then
        echo "pulseaudio"
    else
        echo "unknown"
    fi
}
