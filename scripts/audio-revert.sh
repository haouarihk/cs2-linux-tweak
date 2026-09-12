#!/bin/bash
# Revert audio low-latency config for CS2.
# Detects whether PipeWire or PulseAudio was configured and undoes it.

set -euo pipefail

LIMITER_CONF="$HOME/.config/pipewire/pipewire.conf.d/99-input-limiter.conf"
WP_RULE="$HOME/.config/wireplumber/wireplumber.conf.d/51-cs2-low-latency.conf"
PA_CONF="/etc/pulse/daemon.conf"
PA_CONF_BAK="/etc/pulse/daemon.conf.cs2-tweaks-backup"
STATE_FILE="/var/lib/cs2-tweaks/audio-backend"

# detect what was applied (prefer saved state, fall back to live detection)
if [ -f "$STATE_FILE" ]; then
    BACKEND=$(cat "$STATE_FILE")
else
    if pgrep -x pipewire >/dev/null 2>&1; then
        BACKEND="pipewire"
    elif pgrep -x pulseaudio >/dev/null 2>&1; then
        BACKEND="pulseaudio"
    else
        BACKEND="unknown"
    fi
fi

echo "reverting audio backend: $BACKEND"

# ============================================================================
#  PipeWire revert
# ============================================================================
revert_pipewire() {
    # 1. remove wireplumber rule
    if [[ -f "$WP_RULE" ]]; then
        rm "$WP_RULE"
        echo "wireplumber rule removed"
    else
        echo "no wireplumber rule found"
    fi

    # 2. re-enable limiter filter-chain
    if [[ -f "$LIMITER_CONF.disabled" ]]; then
        mv "$LIMITER_CONF.disabled" "$LIMITER_CONF"
        echo "limiter restored"
    else
        echo "limiter was not disabled"
    fi

    # 3. restart services
    systemctl --user restart pipewire.service pipewire-pulse.service wireplumber.service 2>/dev/null || true
    sleep 3

    # 4. restore defaults
    pw-metadata -n settings 0 clock.quantum 1024 >/dev/null 2>&1 || true
    pw-metadata -n settings 0 clock.force-quantum 0 >/dev/null 2>&1 || true
    echo "clock.quantum restored to 1024 (auto)"
}

# ============================================================================
#  PulseAudio revert
# ============================================================================
revert_pulseaudio() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "restoring $PA_CONF requires root — re-running with sudo..."
        exec sudo -E bash "$0" "$@"
    fi

    if [ -f "$PA_CONF_BAK" ]; then
        cp "$PA_CONF_BAK" "$PA_CONF"
        echo "daemon.conf restored from backup"
    else
        # no backup — reset to sensible defaults
        sed -i \
            -e 's/^default-fragments\s*=.*/; default-fragments = 5/' \
            -e 's/^default-fragment-size-msec\s*=.*/; default-fragment-size-msec = 125/' \
            "$PA_CONF"
        echo "daemon.conf reset to defaults (no backup found)"
    fi

    # restart PulseAudio
    if [ -n "${SUDO_USER:-}" ]; then
        sudo -u "$SUDO_USER" pulseaudio -k 2>/dev/null || true
        sudo -u "$SUDO_USER" pulseaudio --start 2>/dev/null || true
    else
        pulseaudio -k 2>/dev/null || true
        pulseaudio --start 2>/dev/null || true
    fi
    echo "PulseAudio reverted"
}

# ============================================================================
#  main
# ============================================================================
case "$BACKEND" in
    pipewire)   revert_pipewire ;;
    pulseaudio) revert_pulseaudio ;;
    *)
        echo "WARNING: unknown backend — attempting both reverts"
        revert_pipewire 2>/dev/null || true
        revert_pulseaudio 2>/dev/null || true
        ;;
esac

echo "done. verify with:"
echo "  wpctl status          (PipeWire)"
echo "  pactl info            (PulseAudio)"
