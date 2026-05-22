#!/usr/bin/env bash
# run_security_scan.sh — invoke mojo-multimatch + bench against a target file,
# emit a single JSON blob to stdout describing the scan.
#
# Args: <patterns-file> <target-file>
# Output: JSON on stdout, errors on stderr, exit non-zero on failure.

# pipefail: if any grep|sed|head step in the post-process pipelines drops
# (e.g. mojo-multimatch's output format drifts), the whole pipeline exits
# non-zero instead of silently emitting zeros that the handler treats as
# a "successful but all-zero" scan.
set -euo pipefail

PATTERNS="$1"
TARGET="$2"
# MULTIMATCH_ROOT inherited from the parent process. Falls back to the
# canonical Spark 2 install path for standalone invocations.
ROOT="${MULTIMATCH_ROOT:-/home/adam/Projects/mojo-multimatch}"
MM="$ROOT/build/mojo-multimatch"
BENCH="$ROOT/build/bench"

if [[ ! -x "$MM" ]] || [[ ! -x "$BENCH" ]]; then
  echo "{\"ok\":false,\"error\":\"mojo-multimatch binaries missing at $ROOT/build\"}"
  exit 1
fi
if [[ ! -r "$PATTERNS" ]] || [[ ! -r "$TARGET" ]]; then
  echo "{\"ok\":false,\"error\":\"pattern or target file unreadable\"}"
  exit 1
fi

# (1) count matches via mojo-multimatch --count (one-shot, fast).
#     We use the GPU backend because it's faster on this target size; both
#     are bit-equal so the number is the same.
COUNT_OUT="$($MM "$PATTERNS" "$TARGET" --backend=gpu --count 2>&1)" || {
  echo "{\"ok\":false,\"error\":\"mojo-multimatch failed: $COUNT_OUT\"}"
  exit 1
}
# Format: "patterns: N target_bytes: B matches: M"
PATTERNS_N=$(echo "$COUNT_OUT" | grep -oE 'patterns: [0-9]+'      | grep -oE '[0-9]+')
TARGET_B=$(  echo "$COUNT_OUT" | grep -oE 'target_bytes: [0-9]+'  | grep -oE '[0-9]+')
MATCHES_N=$( echo "$COUNT_OUT" | grep -oE 'matches: [0-9]+'       | grep -oE '[0-9]+')

# (2) timing via mojo-multimatch-bench (multi-rep, warm CUDA context).
BENCH_OUT="$($BENCH "$PATTERNS" "$TARGET" --reps=3 2>&1)" || {
  echo "{\"ok\":false,\"error\":\"bench failed: $BENCH_OUT\"}"
  exit 1
}

# Parse fields. The bench output is colon-key-value lines; for the timing
# rows we explicitly pick the number that appears AFTER "per-scan" because
# the line carries both a "total" value and a "per-scan" value.
after_label() {
  # $1 = grep pattern to find the line, $2 = label that immediately precedes
  # the wanted number on that line (e.g. "per-scan").
  echo "$BENCH_OUT" | grep -E "$1" \
    | sed -nE "s/.*$2[[:space:]]+([0-9]+\.?[0-9]*).*/\1/p" | head -1
}
first_number() {
  echo "$BENCH_OUT" | grep -E "$1" | grep -oE '[0-9]+\.?[0-9]*' | head -1
}

SCALAR_PER_MS=$(after_label 'scalar: total'           'per-scan')
GPU_OS_PER_MS=$(after_label 'gpu \(one-shot\):'       'per-scan')
GPU_PR_PER_MS=$(after_label 'gpu \(persistent\):'     'per-scan')
SPEEDUP_OS=$(   first_number 'speedup vs scalar \(one-shot\):')
SPEEDUP_PR=$(   first_number 'speedup vs scalar \(persistent\):')
SCALAR_MBPS=$(  first_number 'scalar throughput')
GPU_OS_MBPS=$(  first_number 'gpu one-shot throughput')
GPU_PR_MBPS=$(  first_number 'gpu persistent throughput')

# Emit single-line JSON.
cat <<JSON
{"ok":true,"patterns":${PATTERNS_N:-0},"target_bytes":${TARGET_B:-0},"matches":${MATCHES_N:-0},"scalar_per_scan_ms":${SCALAR_PER_MS:-0},"gpu_oneshot_per_scan_ms":${GPU_OS_PER_MS:-0},"gpu_persistent_per_scan_ms":${GPU_PR_PER_MS:-0},"speedup_oneshot":${SPEEDUP_OS:-0},"speedup_persistent":${SPEEDUP_PR:-0},"scalar_mbps":${SCALAR_MBPS:-0},"gpu_oneshot_mbps":${GPU_OS_MBPS:-0},"gpu_persistent_mbps":${GPU_PR_MBPS:-0}}
JSON
