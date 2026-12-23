#!/bin/bash
# ============================================================================
#  master.sh - one-shot CS2 tweak installer for AMD Ryzen 9 7950X3D
#
#    ./master.sh            apply everything (prompts for sudo)
#    ./master.sh --revert   undo everything this suite changed
#    ./master.sh --status   non-destructive health check of live state
#
#  !! DISCLAIMER !!  Hyper-Threading / SMT must be DISABLED in BIOS.
#  With SMT enabled, Linux exposes 32 CPUs where thread siblings share a
#  physical core, so "taskset -c 0-7" pins to 4 cores + 4 siblings instead
#  of the 8 physical V-cache cores - half your pinning effort is wasted.
#
#  Expected topology with SMT off (verified by auto-detection):
#    CCD0 (V-Cache 96MB L3) : CPUs 0-7   -> games live here
#    CCD1 (32MB L3, faster) : CPUs 8-15  -> housekeeping lives here
# ============================================================================

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/scripts/lib.sh"

MODE="${1:---apply}"

# The boot/resume services run as root, so they use a root-owned copy of the
# scripts rather than this folder, which your user can edit.
INSTALL_DIR=/usr/local/lib/cs2-tweaks
SERVICE_FILES=(cpu-isolate.sh lib.sh)

banner() {
cat <<'EOF'
  ____ ____ ____    _______ __
 / ___/ ___/ ___|  / ____\ \/ /   CS2 tweaks for Ryzen 9 7950X3D
| |   \___ \___ \ | |     \  /    audio + CCD isolation + display tuning
| |____ ___) |__) || |____ /  \   NVIDIA GPU + boot persistence
 \____|____/____/  \_____/_/\_\
EOF
}

requirements_check() {
    local missing=()
    local cmd

    # core tools
    for cmd in taskset systemctl awk; do
        command -v "$cmd" >/dev/null || missing+=("$cmd")
    done

    # audio: need either pipewire or pulseaudio
    if command -v pw-metadata >/dev/null 2>&1; then
        :  # PipeWire path — pw-metadata available
    elif command -v pactl >/dev/null 2>&1; then
        :  # PulseAudio path — pactl available
    else
        missing+=("pactl or pw-metadata (need PipeWire or PulseAudio)")
    fi

    command -v nvidia-smi  >/dev/null || warn "nvidia-smi missing - GPU tuning will be skipped"
    command -v game-performance >/dev/null || command -v gamemoderun >/dev/null \
        || warn "game-performance/gamemoderun missing - launch options need a governor wrapper"

    [ -e "$SCRIPT_DIR/scripts/audio-low-latency.sh" ] || missing+=("scripts/audio-low-latency.sh")

    if [ ${#missing[@]} -gt 0 ]; then
        die "missing requirements: ${missing[*]}"
    fi
    log "requirements OK"
}

disclaimer_gate() {
    echo
    echo "  ------------------------------------------------------------------"
    echo "   DISCLAIMER: disable Hyper-Threading (SMT) in the BIOS before use."
    echo "   Detected SMT state: $( check_smt_off && echo 'DISABLED (good)' || echo 'ENABLED (BAD)' )"
    echo "  ------------------------------------------------------------------"
    echo
    if ! check_smt_off; then
        if [ "${FORCE:-0}" = "1" ]; then
            warn "--force given: continuing with SMT on (pinning will be imprecise)"
        else
            die "enable 'SMT Mode: Disabled' in BIOS, reboot, then re-run. (override: FORCE=1)"
        fi
    fi
    require_7950x3d || warn "CPU is not a 7950X3D - topology auto-detection will still try"
    detect_topology || die "topology detection failed"
    log "topology: game CCD = CPUs $GAME_CPUS (V-cache) | other CCD = CPUs $OTHER_CPUS"
}

do_apply() {
    disclaimer_gate
    requirements_check

    log "1/4 CPU isolation + governor + THP + IRQ steering"
    bash "$SCRIPT_DIR/scripts/cpu-isolate.sh" apply

    log "2/4 GPU tuning"
    bash "$SCRIPT_DIR/scripts/gpu-tune.sh"

    log "3/4 audio low-latency (auto-detects PipeWire or PulseAudio)"
    run_as_user bash "$SCRIPT_DIR/scripts/audio-low-latency.sh" 64

    log "4/4 installing boot + resume services"
    install -d -o root -g root -m 755 "$INSTALL_DIR"
    local f
    for f in "${SERVICE_FILES[@]}"; do
        install -o root -g root -m 755 "$SCRIPT_DIR/scripts/$f" "$INSTALL_DIR/$f"
    done
    cat > /etc/systemd/system/cs2-reserve.service <<EOF
[Unit]
Description=CS2 tweaks: steer kthreads/IRQs away from V-cache CCD (boot)
After=multi-user.target

[Service]
Type=oneshot
Environment=FORCE=${FORCE:-0}
ExecStart=$INSTALL_DIR/cpu-isolate.sh apply

[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/cs2-resume.service <<EOF
[Unit]
Description=CS2 tweaks: re-apply affinity after suspend
After=suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target

[Service]
Type=oneshot
Environment=FORCE=${FORCE:-0}
ExecStart=$INSTALL_DIR/cpu-isolate.sh apply

[Install]
WantedBy=suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target
EOF
    systemctl daemon-reload
    systemctl enable cs2-reserve.service cs2-resume.service >/dev/null 2>&1 || true
    log "services installed and enabled"

    log "all done"
    summary
}

do_revert() {
    systemctl disable cs2-reserve.service cs2-resume.service 2>/dev/null || true
    rm -f /etc/systemd/system/cs2-reserve.service /etc/systemd/system/cs2-resume.service
    systemctl daemon-reload
    rm -rf "$INSTALL_DIR"
    log "boot/resume services removed"
    run_as_user bash "$SCRIPT_DIR/scripts/audio-revert.sh" || warn "audio revert failed"
    bash "$SCRIPT_DIR/scripts/gpu-tune.sh" restore || true
    bash "$SCRIPT_DIR/scripts/cpu-isolate.sh" restore
    log "revert complete - reboot recommended"
}

# Are the scripts the services run the same as the ones in this folder?
installed_state() {
    local f
    [ -d "$INSTALL_DIR" ] || { echo "not installed"; return; }
    for f in "${SERVICE_FILES[@]}"; do
        cmp -s "$SCRIPT_DIR/scripts/$f" "$INSTALL_DIR/$f" \
            || { echo "OUTDATED (run ./master.sh)"; return; }
    done
    echo "up to date"
}

do_status() {
    detect_topology 2>/dev/null || { GAME_CPUS="0-7"; OTHER_CPUS="8-15"; }
    echo "SMT                : $( [ -e /sys/devices/system/cpu/smt/active ] && { [ "$(cat /sys/devices/system/cpu/smt/active)" = 0 ] && echo disabled || echo ENABLED; } || echo unknown)"
    echo "governor/EPP       : $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor) / $(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference)"
    echo "THP                : $(sysfs_selected /sys/kernel/mm/transparent_hugepage/enabled)"
    echo "IRQ default mask   : $(cat /proc/irq/default_smp_affinity)"
    echo "workqueue mask     : $(cat /sys/devices/virtual/workqueue/cpumask)"
    echo "audio backend      : $(detect_audio_backend)"
    if command -v pw-metadata >/dev/null 2>&1; then
        echo "audio quantum      : $(pw-metadata -n settings 2>/dev/null | sed -n "s/.*clock\.force-quantum.*value:'\([0-9]*\)'.*/\1/p") forced / $(pw-metadata -n settings 2>/dev/null | sed -n "s/.*clock\.quantum.*value:'\([0-9]*\)'.*/\1/p") default"
        echo "limiter chain      : $( [ -e ~/.config/pipewire/pipewire.conf.d/99-input-limiter.conf ] && echo present || echo DISABLED )"
    fi
    if [ -f /etc/pulse/daemon.conf.cs2-tweaks-backup ]; then
        echo "PulseAudio config  : modified (backup at /etc/pulse/daemon.conf.cs2-tweaks-backup)"
    fi
    echo "cs2 services       : $(systemctl is-enabled cs2-reserve.service 2>/dev/null || echo not-installed) / $(systemctl is-enabled cs2-resume.service 2>/dev/null || echo not-installed)"
    echo "service scripts    : $(installed_state)"
    echo "limits.conf        : $(grep -q cs2-tweaks /etc/security/limits.conf 2>/dev/null && echo configured || echo untouched)"
    echo "docker pinning     : $( [ -e /etc/systemd/system/docker.slice.d/cpuset.conf ] && grep AllowedCPUs /etc/systemd/system/docker.slice.d/cpuset.conf || echo none )"
}

summary() {
    echo
    echo "==================================================================="
    echo " Applied. Next steps:"
    echo
    echo " 1. Steam -> CS2 -> Properties -> Launch Options:"
    echo
    echo "    Full (7950X3D + mangohud + low latency layer):"
    echo "      SDL_VIDEO_WAYLAND_SCALE_TO_DISPLAY=1 LOW_LATENCY_LAYER=1 LOW_LATENCY_LAYER_REFLEX=1 SDL_VIDEO_DRIVER=wayland SDL_VIDEO_WAYLAND_ALLOW_LIBDECOR=0 mangohud taskset -c $GAME_CPUS nice -n -20 game-performance %command% -novid -asyncrefresh"
    echo
    echo "    Without taskset/nice (any CPU, mangohud optional):"
    echo "      SDL_VIDEO_WAYLAND_SCALE_TO_DISPLAY=1 LOW_LATENCY_LAYER=1 LOW_LATENCY_LAYER_REFLEX=1 SDL_VIDEO_DRIVER=wayland SDL_VIDEO_WAYLAND_ALLOW_LIBDECOR=0 game-performance %command% -novid -asyncrefresh"
    echo
    echo " 2. Verify in-game:"
    echo "      grep Cpus_allowed_list /proc/\$(pidof cs2)/status   # want $GAME_CPUS"
    echo
    echo " Undo everything:  ./master.sh --revert"
    echo " Health check:     ./master.sh --status"
    echo "==================================================================="
}

case "$MODE" in
    --apply|-a|"") as_root --apply; banner; do_apply ;;
    --revert|-r)   as_root --revert; banner; do_revert ;;
    --status|-s)   do_status ;;
    *)             die "usage: $0 [--apply|--revert|--status]" ;;
esac
