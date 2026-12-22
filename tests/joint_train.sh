#!/bin/bash
# Isolated virtual acquisitions for the in-process host and ScopeDesk readers.
# Run from test.sh with the C++, Swift, CLI and panel binaries already built.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:-build/tests}
panel=${2:-build/ScopeDesk/native-test/native}
for bin in "$out/joint_burst_wire" "$out/joint-burst-audit" "$out/cli" "$panel"; do
    [[ -x "$bin" ]] || { echo "Missing test executable $bin" >&2; exit 1; }
done
base=$(mktemp -d "$out/joint-train-XXXXXX")
for slots in 8 16; do
    dir="$base/$slots"
    mkdir "$dir"
    path="$dir/train.pxjoint"
    option=--eight
    if (( slots == 16 )); then option=--sixteen; fi
    "$out/joint_burst_wire" "$dir/pages.bin" "$option"
    "$out/joint-burst-audit" "$dir/pages.bin" "$path" "$option"
    rm "$dir/pages.bin"
    "$out/cli" step-audit "$path" > "$dir/audit.json"
    python3 -B tests/verify_joint_train.py "$path" "$slots" "$dir/audit.json"
    "$panel" --joint-trains "$path"
    "$panel" --shared-trigger-list "$path"
    python3 -B tools/verify_trigger_list.py "$path" "$path.csv" --fixture
    python3 -B tests/verify_step_ranges.py "$out/cli" "$path"
    python3 -B tests/verify_reference.py "$out/cli" --fixture "$path"
    "$out/cli" listener-levels "$path" > "$dir/levels.json"
    python3 -B tools/verify_levels.py "$path" --fixture --levels "$dir/levels.json" > "$dir/recomputed.json"
    python3 -B tools/verify_lane_order.py --summary --fixture "$path" > "$dir/lanes.json"
    # Keep the small reports, releasing only this freshly generated fixture.
    rm "$path"
done
echo "Shared 8 and 16 record replay, thresholds, listener calibration, references and lanes passed"
