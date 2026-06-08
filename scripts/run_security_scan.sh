#!/usr/bin/env bash
# run_security_scan.sh — scalar-only variant for CPU hosts.
# Counts matches with mojo-multimatch --backend=scalar and times a few
# reps in-shell. GPU comparison fields are null on this host (no GPU).
# Args: <patterns-file> <target-file>
set -euo pipefail

PATTERNS="$1"
TARGET="$2"
ROOT="${MULTIMATCH_ROOT:-/home/ubuntu/mojo-multimatch}"
MM="$ROOT/build/mojo-multimatch"

if [[ ! -x "$MM" ]]; then
  echo "{\"ok\":false,\"error\":\"mojo-multimatch binary missing at $ROOT/build\"}"
  exit 1
fi
if [[ ! -r "$PATTERNS" ]] || [[ ! -r "$TARGET" ]]; then
  echo "{\"ok\":false,\"error\":\"pattern or target file unreadable\"}"
  exit 1
fi

COUNT_OUT="$("$MM" "$PATTERNS" "$TARGET" --backend=scalar --count 2>&1)" || {
  echo "{\"ok\":false,\"error\":\"mojo-multimatch failed: $COUNT_OUT\"}"
  exit 1
}
PATTERNS_N=$(echo "$COUNT_OUT" | grep -oE 'patterns: [0-9]+'     | grep -oE '[0-9]+')
TARGET_B=$(  echo "$COUNT_OUT" | grep -oE 'target_bytes: [0-9]+' | grep -oE '[0-9]+')
MATCHES_N=$( echo "$COUNT_OUT" | grep -oE 'matches: [0-9]+'      | grep -oE '[0-9]+')

# scalar timing: 3 reps, average wall-clock ms
REPS=3
START=$(date +%s%N)
for _ in $(seq "$REPS"); do "$MM" "$PATTERNS" "$TARGET" --backend=scalar --count >/dev/null 2>&1; done
END=$(date +%s%N)
SCALAR_PER_MS=$(awk "BEGIN{printf \"%.4f\", ($END-$START)/1000000.0/$REPS}")
MBPS=$(awk "BEGIN{ if ($SCALAR_PER_MS>0) printf \"%.2f\", (${TARGET_B:-0}/1048576.0)/($SCALAR_PER_MS/1000.0); else print 0 }")

cat <<JSON
{"ok":true,"backend":"scalar","note":"CPU-only host — GPU comparison unavailable","patterns":${PATTERNS_N:-0},"target_bytes":${TARGET_B:-0},"matches":${MATCHES_N:-0},"scalar_per_scan_ms":${SCALAR_PER_MS:-0},"scalar_mbps":${MBPS:-0},"gpu_oneshot_per_scan_ms":null,"gpu_persistent_per_scan_ms":null,"speedup_oneshot":null,"speedup_persistent":null}
JSON
