#!/usr/bin/env bash
# Conformance regression gate: rebuilds the report and fails when the
# conformance rate drops below the baseline recorded in
# conformance/baseline.txt (a single percentage number, e.g. 82.3).
#
# Usage: tools/regress.sh [corpus.json] [report.txt]
set -euo pipefail
cd "$(dirname "$0")/.."

corpus="${1:-conformance/tck-cl3.json}"
report="${2:-conformance/report.txt}"
baseline_file="conformance/baseline.txt"

if [ ! -f "$corpus" ]; then
    echo "corpus missing: $corpus" >&2
    echo "regenerate with: zig run tools/tck2json.zig -- <tck-dir> $corpus" >&2
    exit 2
fi

zig build tck-report -- "$corpus" "$report" > /dev/null 2>&1 || {
    ./zig-out/bin/tck-report.exe "$corpus" "$report" > /dev/null 2>&1
}

rate=$(head -1 "$report" | grep -o 'conformance: [0-9.]*%' | grep -o '[0-9.]*')
if [ ! -f "$baseline_file" ]; then
    echo "$rate" > "$baseline_file"
    echo "baseline created: $rate%"
    exit 0
fi

baseline=$(cat "$baseline_file")
echo "conformance: $rate% (baseline: $baseline%)"
if awk -v a="$rate" -v b="$baseline" 'BEGIN { exit (a + 0.05 < b) ? 1 : 0 }'; then
    echo "OK"
else
    echo "REGRESSION: conformance dropped below baseline" >&2
    exit 1
fi
