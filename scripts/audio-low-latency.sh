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
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib.sh"

QUANTUM="${1:-64}"
LIMITER_CONF="$HOME/.config/pipewire/pipewire.conf.d/99-input-limiter.conf"
WP_CONF_DIR="$HOME/.config/wireplumber/wireplumber.conf.d"
WP_RULE="$WP_CONF_DIR/51-cs2-low-latency.conf"
PA_CONF="/etc/pulse/daemon.conf"
PA_CONF_BAK="/etc/pulse/daemon.conf.cs2-tweaks-backup"
# per-user: this script normally runs without root
STATE_FILE="$HOME/.local/state/cs2-tweaks/audio-backend"

BACKEND=$(detect_audio_backend)

save_backend() {
    mkdir -p "${STATE_FILE%/*}"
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

    # 2. wireplumber rule for the default sink
    mkdir -p "$WP_CONF_DIR"

    SINK_NODE=$(wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null \
        | sed -n 's/.*node\.name = "\(alsa_output\..*\)"/\1/p' || true)
    if [ -z "$SINK_NODE" ]; then
        echo "default sink is not an ALSA device — skipping device rule"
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
