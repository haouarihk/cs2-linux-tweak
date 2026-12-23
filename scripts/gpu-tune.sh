#!/bin/bash
# gpu-tune.sh - NVIDIA latency/performance settings for the game GPU.
#   ./gpu-tune.sh          apply : persistence mode on + PowerMizer max performance
#   ./gpu-tune.sh restore  best-effort back to adaptive

set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib.sh"

MODE="${1:-apply}"

command -v nvidia-smi >/dev/null 2>&1 || { warn "nvidia-smi not found - skipping GPU tuning"; exit 0; }

if [ "$MODE" != "restore" ] && nvidia-smi -pm 1 >/dev/null 2>&1; then
    log "nvidia persistence mode: on"
fi

if [ "$MODE" = "restore" ]; then
    run_as_user nvidia-settings -a "[gpu:0]/GpuPowerMizerMode=0" >/dev/null 2>&1 \
        && log "powermizer: adaptive" || warn "powermizer: could not set from this session (set once manually)"
else
    run_as_user nvidia-settings -a "[gpu:0]/GpuPowerMizerMode=1" >/dev/null 2>&1 \
        && log "powermizer: prefer max performance" \
        || { warn "powermizer: could not set from this session - run once from the desktop:";
             warn "  nvidia-settings -a '[gpu:0]/GpuPowerMizerMode=1'"; }
fi
