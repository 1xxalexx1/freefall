#!/usr/bin/env bash
# Run the Freefall benchmark suite and save the report.
#
# Usage:
#   scripts/run-benchmarks.sh                 # offline fixture mode (default)
#   scripts/run-benchmarks.sh --live          # opt-in live backends
#   scripts/run-benchmarks.sh --out <path>     # custom report directory
#
# Requires Freefall to be built first (scripts/build-app.sh). The built
# `Freefall --benchmark` prints a Markdown table; if the output also carries a
# fenced ```json block, it is extracted into a .json report alongside the .md.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

CONFIG="${CONFIG:-debug}"
OUT_DIR="$REPO_ROOT/build/benchmarks"
BENCH_ARGS=()
LIVE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --live) BENCH_ARGS+=("--live"); LIVE=1; shift ;;
        --out)
            [[ $# -ge 2 ]] || { echo "error: --out requires a path" >&2; exit 1; }
            OUT_DIR="$2"; shift 2 ;;
        *)
            echo "error: unknown argument: $1" >&2
            echo "usage: $0 [--live] [--out <directory>]" >&2
            exit 1 ;;
    esac
done

BIN="$REPO_ROOT/.build/$CONFIG/Freefall"
if [[ ! -x "$BIN" ]]; then
    echo "error: Freefall binary not found at $BIN" >&2
    echo "hint: build it first with scripts/build-app.sh" >&2
    exit 1
fi

mkdir -p "$OUT_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
MODE="offline"
for arg in "${BENCH_ARGS[@]:-}"; do
    [[ "$arg" == "--live" ]] && MODE="live"
done

RAW="$OUT_DIR/freefall-benchmark-$STAMP.raw"
MD="$OUT_DIR/freefall-benchmark-$STAMP.md"
JSON="$OUT_DIR/freefall-benchmark-$STAMP.json"
MODE="offline"
if [[ "$LIVE" -eq 1 ]]; then MODE="live"; fi

echo "==> Running: $BIN --benchmark ${BENCH_ARGS[*]:-}"
if [[ ${#BENCH_ARGS[@]} -gt 0 ]]; then
    "$BIN" --benchmark "${BENCH_ARGS[@]}" > "$RAW"
else
    "$BIN" --benchmark > "$RAW"
fi
cat "$RAW"

{
    echo "# Freefall benchmark report"
    echo ""
    echo "- date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "- mode: $MODE"
    echo ""
    cat "$RAW"
} > "$MD"

# Extract a fenced ```json block (machine-readable report), if the tool emitted one.
if awk '/^```json$/{f=1;next} /^```$/{f=0} f' "$RAW" | grep -q .; then
    awk '/^```json$/{f=1;next} /^```$/{f=0} f' "$RAW" > "$JSON"
    rm -f "$RAW"
    echo "==> Report: $MD"
    echo "==> JSON:   $JSON"
else
    rm -f "$RAW"
    echo "==> Report: $MD"
fi
