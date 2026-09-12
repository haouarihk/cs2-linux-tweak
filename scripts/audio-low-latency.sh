#!/bin/bash
# Apply low-latency audio config for CS2.
# Supports both PipeWire (default on most modern distros) and native PulseAudio.
#
#   PipeWire  : writes WirePlumber rule, forces clock quantum, disables limiter
#   PulseAudio: edits /etc/pulse/daemon.conf fragments, restarts PulseAudio
#
# Usage: ./audio-low-latency.sh [quantum]     (PipeWire: 32|64|128|256|512|1024, default 64)
#        ./audio-low-latency.sh               (auto-detects backend)

set -euo pipefail

QUANTUM="${1:-64}"
LIMITER_CONF="$HOME/.config/pipewire/pipewire.conf.d/99-input-limiter.conf"
WP_CONF_DIR="$HOME/.config/wireplumber/wireplumber.conf.d"
WP_RULE="$WP_CONF_DIR/51-cs2-low-latency.conf"
PA_CONF="/etc/pulse/daemon.conf"
PA_CONF_BAK="/etc/pulse/daemon.conf.cs2-tweaks-backup"
STATE_DIR="/var/lib/cs2-tweaks"
STATE_FILE="$STATE_DIR/audio-backend"

# --- detect backend ---
detect_backend() {
    if pgrep -x pipewire >/dev/null 2>&1; then
        echo "pipewire"
    elif pgrep -x pulseaudio >/dev/null 2>&1; then
        echo "pulseaudio"
    else
        echo "unknown"
    fi
}

BACKEND=$(detect_backend)

save_backend() {
    if mkdir -p "$STATE_DIR" 2>/dev/null && echo "$BACKEND" > "$STATE_FILE" 2>/dev/null; then
        return 0
    fi
    # fallback: write to user state dir if /var/lib is not writable
    STATE_DIR="$HOME/.local/state/cs2-tweaks"
    STATE_FILE="$STATE_DIR/audio-backend"
    mkdir -p "$STATE_DIR"
    echo "$BACKEND" > "$STATE_FILE"
}

# ============================================================================
#  PipeWire path
# ============================================================================
apply_pipewire() {
    [ "$QUANTUM" -ge 32 ] 2>/dev/null || { echo "unsupported quantum: $QUANTUM" >&2; exit 1; }

    # 1. disable the limiter filter-chain
    if [[ -f "$LIMITER_CONF" ]]; then
        mv "$LIMITER_CONF" "$LIMITER_CONF.disabled"
        echo "limiter disabled ($LIMITER_CONF -> .disabled)"
    else
        echo "limiter already disabled"
    fi

    # 2. wireplumber rule — auto-detects whichever sink is active
    mkdir -p "$WP_CONF_DIR"

    SINK_NODE=$(wpctl status 2>/dev/null | grep -oP 'alsa_output\.\S+' | head -n1 || true)
    if [ -z "$SINK_NODE" ]; then
        echo "no PipeWire sink found — skipping device rule"
    else
        cat > "$WP_RULE" <<EOF
monitor.alsa.rules = [
  {
    matches = [
      { node.name = "~^${SINK_NODE}\$" }
    ]
    actions = {
      update-props = {
        node.latency           = ${QUANTUM}/48000
        api.alsa.disable-batch = true
        api.alsa.headroom      = 0
        api.alsa.period-size   = ${QUANTUM}
      }
    }
  }
]
EOF
        echo "wireplumber rule written: $WP_RULE (target: $SINK_NODE)"
    fi

    # 3. restart audio services
    systemctl --user restart pipewire.service pipewire-pulse.service wireplumber.service 2>/dev/null || true
    sleep 3

    # 4. force graph quantum
    pw-metadata -n settings 0 clock.quantum "$QUANTUM" >/dev/null
    pw-metadata -n settings 0 clock.force-quantum "$QUANTUM" >/dev/null
    echo "clock.quantum forced to $QUANTUM"

    # 5. verify
    echo "--- effective state ---"
    pw-dump 2>/dev/null | python3 -c "
import json,sys
for o in json.load(sys.stdin):
    p = o.get('info',{}).get('props',{}) or {}
    n = p.get('node.name','')
    if 'safe_limiter' in n or 'alsa_output' in str(p.get('node.description','')):
        print(o['id'], n, '| latency:', p.get('node.latency'), '| batch:', p.get('api.alsa.disable-batch'))
" 2>/dev/null || true
    pw-metadata -n settings 2>/dev/null | grep -E "clock.(quantum|force-quantum)" || true
}

# ============================================================================
#  PulseAudio path
# ============================================================================
apply_pulseaudio() {
    # check for root (needed to edit /etc/pulse/daemon.conf)
    if [ "$(id -u)" -ne 0 ]; then
        echo "editing $PA_CONF requires root — re-running with sudo..."
        exec sudo -E bash "$0" "$QUANTUM"
    fi

    # backup original if not already backed up
    if [ ! -f "$PA_CONF_BAK" ]; then
        cp "$PA_CONF" "$PA_CONF_BAK"
        echo "original daemon.conf backed up: $PA_CONF_BAK"
    fi

    # set low-latency fragments
    # fragments=2 + fragment-size-msec=2 → 4 ms total PA buffering
    sed -i \
        -e 's/^;*\s*default-fragments\s*=.*/default-fragments = 2/' \
        -e 's/^;*\s*default-fragment-size-msec\s*=.*/default-fragment-size-msec = 2/' \
        "$PA_CONF"

    # also set high-priority if not already set
    grep -q '^;*\s*high-priority\s*=' "$PA_CONF" || echo "high-priority = yes" >> "$PA_CONF"
    grep -q '^;*\s*nice-level\s*=' "$PA_CONF"       || echo "nice-level = -11"  >> "$PA_CONF"

    # restart PulseAudio
    if [ -n "${SUDO_USER:-}" ]; then
        sudo -u "$SUDO_USER" pulseaudio -k 2>/dev/null || true
        sudo -u "$SUDO_USER" pulseaudio --start 2>/dev/null || true
    else
        pulseaudio -k 2>/dev/null || true
        pulseaudio --start 2>/dev/null || true
    fi

    echo "PulseAudio configured for low latency (fragments=2, size=2ms)"
    echo "daemon.conf: $PA_CONF"
}

# ============================================================================
#  main
# ============================================================================
echo "detected audio backend: $BACKEND"
save_backend

case "$BACKEND" in
    pipewire)
        echo "applying PipeWire low-latency config (quantum $QUANTUM)..."
        apply_pipewire
        ;;
    pulseaudio)
        echo "applying PulseAudio low-latency config..."
        apply_pulseaudio
        ;;
    *)
        echo "WARNING: could not detect audio backend."
        echo "  detected: $BACKEND"
        echo "  supported: pipewire, pulseaudio"
        echo "  skipping audio configuration."
        echo ""
        echo "manually apply:"
        echo "  PipeWire:  $0 64"
        echo "  PulseAudio: sudo $0 2"
        exit 1
        ;;
esac
