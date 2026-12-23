#!/bin/bash
# Syntax check and tests for the helpers in scripts/lib.sh.
# Needs no root and only writes to a temporary directory.

set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export PROC_IRQ="$TMP/irq"
source "$ROOT/scripts/lib.sh"

failed=0
check() {                            # check <name> <expected> <actual>
    if [ "$2" = "$3" ]; then echo "ok   $1"
    else echo "FAIL $1: expected '$2', got '$3'"; failed=1; fi
}

for f in "$ROOT"/master.sh "$ROOT"/scripts/*.sh; do
    check "syntax ${f#"$ROOT"/}" "" "$(bash -n "$f" 2>&1)"
done

check "collapse ranges"   "0-3,8,10-11" "$(collapse_cpus 11 0 1 2 3 10 8)"
check "cpu mask"          "ff00"        "$(cpus_to_mask 8 9 10 11 12 13 14 15)"

echo "always defer [defer+madvise] madvise never" > "$TMP/thp"
check "sysfs selection"   "defer+madvise" "$(sysfs_selected "$TMP/thp")"

mkdir -p "$PROC_IRQ/1/enp8s0" "$PROC_IRQ/2/nvme0q1"
check "NIC irq"           yes "$(is_nic_irq 1 && echo yes || echo no)"
check "non-NIC irq"       no  "$(is_nic_irq 2 && echo yes || echo no)"

printf '%s\n' "bob hard nice -5" "# cs2-tweaks" "root hard rtprio 95" \
    "root hard nice -20" > "$TMP/limits"
limits_write "$TMP/limits" bob
limits_write "$TMP/limits" bob       # second run must not duplicate
check "limits written" \
    "bob hard nice -5|# cs2-tweaks|bob - rtprio 95|bob - nice -20" \
    "$(paste -sd'|' "$TMP/limits")"
limits_remove "$TMP/limits"
check "limits removed keeps user lines" "bob hard nice -5" "$(cat "$TMP/limits")"

exit "$failed"
