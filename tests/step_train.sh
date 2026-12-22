#!/bin/bash
# Supplemental, offline only. Run after bash test.sh. One synthetic train at a time.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
out=build/tests
host=$out/cli
desk=build/ScopeDesk/native-test/native
for exe in "$out/burst_wire" "$out/burst-audit" "$host" "$desk"; do
    if [[ ! -x "$exe" ]]; then
        echo "Missing $exe. Run bash test.sh first." >&2
        exit 1
    fi
done
for depth in 8 16; do
    dir=$(mktemp -d "$out/train-$depth-XXXXXX")
    card=A
    if [[ "$depth" == 16 ]]; then card=B; fi
    file=$dir/$card.pxburst
    "$out/burst_wire" --steps "$depth" "$dir/pages.bin"
    "$out/burst-audit" "$dir/pages.bin" "$dir" "--$depth"
    rm "$dir/pages.bin"
    "$desk" --burst "$file"
    python3 -B tests/verify_burst.py "$dir" "--$depth" --csv
    "$host" trigger-list "$file" | cmp - "$file.csv"
    python3 -B tools/verify_trigger_list.py "$file" "$file.csv"
    python3 -B tools/verify_lane_order.py "$file" --summary
    python3 -B tests/verify_reference.py "$host" --capture "$file"
    "$host" step-audit "$file" > "$dir/levels.json"
    python3 -B tools/verify_burst_response.py "$file" --report "$dir/levels.json"
    python3 -B tests/verify_step_ranges.py "$host" "$file"
    if [[ "${PXIE_TRAIN_CSV:-0}" == 1 ]]; then
        python3 -B tests/verify_analog_lanes.py "$host" "$file"
    fi
    rm "$file" "$file.csv" "$dir/levels.json"
    rmdir "$dir"
done
