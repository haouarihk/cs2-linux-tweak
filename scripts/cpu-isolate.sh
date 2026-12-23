#!/bin/bash
# cpu-isolate.sh - steer housekeeping away from the 7950X3D V-cache CCD.
#
#   apply    : THP=madvise, governor+EPP=performance, kernel threads + IRQs +
#              workqueues + docker pushed onto the non-game CCD, nice/rtprio
#              limits for the desktop user.
#   restore  : undo everything (state from first apply is remembered).
#
# Must run as root (self re-execs with sudo).

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

as_root "$@"
detect_topology || die "topology detection failed"

MODE="${1:-apply}"
LIMITS=/etc/security/limits.conf
# Empty when run by systemd at boot/resume: limits are then left alone.
USER_NAME="${SUDO_USER:-}"

save_state() {
    mkdir -p "$STATE_DIR"
    [ -e "$STATE_FILE" ] && return 0
    {
        echo "GOVERNOR=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)"
        echo "EPP=$(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference)"
        echo "THP_ENABLED=$(sysfs_selected /sys/kernel/mm/transparent_hugepage/enabled)"
        echo "THP_DEFRAG=$(sysfs_selected /sys/kernel/mm/transparent_hugepage/defrag)"
        echo "WQ_MASK=$(cat /sys/devices/virtual/workqueue/cpumask)"
        echo "IRQ_DEFAULT=$(cat /proc/irq/default_smp_affinity)"
        echo "ALL_MASK=$(cpus_to_mask $ALL_CPU_LIST)"
    } > "$STATE_FILE"
}

set_perf() {
    for c in /sys/devices/system/cpu/cpu*/cpufreq; do
        echo performance > "$c/scaling_governor"            2>/dev/null || true
        echo performance > "$c/energy_performance_preference" 2>/dev/null || true
    done
}

restore_perf() {
    # shellcheck disable=SC1090
    source "$STATE_FILE"
    for c in /sys/devices/system/cpu/cpu*/cpufreq; do
        echo "$GOVERNOR" > "$c/scaling_governor"              2>/dev/null || true
        echo "$EPP"       > "$c/energy_performance_preference" 2>/dev/null || true
    done
}

thp_apply() {
    echo madvise         > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
    echo defer+madvise   > /sys/kernel/mm/transparent_hugepage/defrag  2>/dev/null || true
    cat > /etc/tmpfiles.d/cs2-thp.conf <<'EOF'
w! /sys/kernel/mm/transparent_hugepage/enabled - - - - madvise
w! /sys/kernel/mm/transparent_hugepage/defrag - - - - defer+madvise
EOF
}

thp_restore() {
    # shellcheck disable=SC1090
    source "$STATE_FILE"
    echo "${THP_ENABLED//[\[\]]/}" > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
    echo "$THP_DEFRAG"  > /sys/kernel/mm/transparent_hugepage/defrag  2>/dev/null || true
    rm -f /etc/tmpfiles.d/cs2-thp.conf
}

sweep_kthreads() {                   # sweep_kthreads <cpu-range>
    local target="$1" moved=0 pinned=0 p ppid pid
    for p in /proc/[0-9]*; do
        ppid=$(awk '/^PPid/{print $2}' "$p/status" 2>/dev/null) || continue
        { [ "$ppid" = "2" ] || [ "${p##*/}" = "2" ]; } || continue
        pid=${p##*/}
        if taskset -pc "$target" "$pid" >/dev/null 2>&1; then
            moved=$((moved + 1))
        else
            pinned=$((pinned + 1))   # per-cpu kthreads, cannot move
        fi
    done
    log "kernel threads -> $target (moved: $moved, per-cpu pinned: $pinned)"
}

irq_apply() {                        # all movable IRQs + defaults off the game CCD
    local mask n ok=0 fail=0 nic=0 game_mask
    mask=$(cpus_to_mask $OTHER_CPU_LIST)
    game_mask=$(cpus_to_mask $GAME_CPU_LIST)
    echo "$mask" > /proc/irq/default_smp_affinity 2>/dev/null || warn "could not set default_smp_affinity"
    for f in /proc/irq/[0-9]*/smp_affinity_list; do
        n=${f%/smp_affinity_list}; n=${n#/proc/irq/}
        [ "$n" = "0" ] && continue                       # timer IRQ stays put
        if is_nic_irq "$n"; then
            echo "$GAME_CPUS" > "$f" 2>/dev/null || true
            nic=$((nic + 1))
            continue
        fi
        if echo "$OTHER_CPUS" > "$f" 2>/dev/null; then
            ok=$((ok + 1))
        else
            fail=$((fail + 1))                           # managed IRQs are expected to fail
        fi
    done
    echo "$mask" > /sys/devices/virtual/workqueue/cpumask 2>/dev/null || true
    log "IRQs -> $OTHER_CPUS (moved: $ok, managed/fixed: $fail, NIC pinned to $GAME_CPUS: $nic), workqueues masked"
}

irq_restore() {
    # shellcheck disable=SC1090
    source "$STATE_FILE"
    echo "$IRQ_DEFAULT" > /proc/irq/default_smp_affinity 2>/dev/null || true
    for f in /proc/irq/[0-9]*/smp_affinity_list; do
        echo "$ALL_CPUS" > "$f" 2>/dev/null || true
    done
    echo "$WQ_MASK" > /sys/devices/virtual/workqueue/cpumask 2>/dev/null \
        || printf '%s' "$ALL_MASK" > /sys/devices/virtual/workqueue/cpumask 2>/dev/null || true
    log "IRQ affinities and workqueues restored (including NIC IRQs)"
}

limits_apply() {
    if [ -z "$USER_NAME" ] || [ "$USER_NAME" = root ]; then return 0; fi
    limits_write "$LIMITS" "$USER_NAME"
    log "limits.conf: $USER_NAME may use nice -20 / rtprio 95 (after next login)"
}

limits_restore() {
    if limits_remove "$LIMITS"; then
        log "limits.conf entries removed"
    else
        warn "could not edit $LIMITS"
    fi
}

DOCKER_CHANGED=0

docker_dropin() {                    # docker_dropin <unit> <section>
    local file="/etc/systemd/system/$1.d/cpuset.conf" want
    want=$(printf '[%s]\nAllowedCPUs=%s' "$2" "$OTHER_CPUS")
    [ -e "$file" ] && [ "$(cat "$file")" = "$want" ] && return 0
    mkdir -p "${file%/*}"
    echo "$want" > "$file"
    DOCKER_CHANGED=1
}

docker_apply() {
    command -v docker >/dev/null || return 0
    docker_dropin docker.slice Slice
    docker_dropin containerd.service Service
    # restarting docker stops running containers, so only do it on a change
    [ "$DOCKER_CHANGED" = 1 ] || return 0
    systemctl daemon-reload
    if systemctl is-active --quiet docker; then
        systemctl try-restart docker
        log "docker restarted with AllowedCPUs=$OTHER_CPUS"
    else
        log "docker drop-ins written (AllowedCPUs=$OTHER_CPUS, applied on next start)"
    fi
}

docker_restore() {
    local unit
    for unit in docker.slice containerd.service; do
        rm -f "/etc/systemd/system/$unit.d/cpuset.conf"
        rmdir "/etc/systemd/system/$unit.d" 2>/dev/null || true
    done
    systemctl daemon-reload
    log "docker CPU pinning removed"
}

case "$MODE" in
    apply)
        check_smt_off || [ "${FORCE:-0}" = 1 ] \
            || die "SMT/Hyper-Threading is ON. Disable it in BIOS first (see README)."
        save_state
        thp_apply;      log "THP: $(sysfs_selected /sys/kernel/mm/transparent_hugepage/enabled)/$(sysfs_selected /sys/kernel/mm/transparent_hugepage/defrag)"
        set_perf;       log "governor+EPP: performance ($(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor))"
        sweep_kthreads "$OTHER_CPUS"
        irq_apply
        limits_apply
        docker_apply
        log "game CCD: CPUs $GAME_CPUS (V-cache) reserved-ish | housekeeping: CPUs $OTHER_CPUS"
        ;;
    restore)
        [ -e "$STATE_FILE" ] || die "no saved state ($STATE_FILE) - nothing to restore"
        sweep_kthreads "$ALL_CPUS"
        irq_restore
        thp_restore
        restore_perf
        limits_restore
        docker_restore
        rm -f "$STATE_FILE"          # next apply records a fresh baseline
        ;;
    *)
        die "usage: $0 [apply|restore]"
        ;;
esac
