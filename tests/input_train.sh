#!/bin/bash
# One virtual arm with 0..N-1 quiet/partial completions and one full result.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:-build/tests}
panel=${2:-build/ScopeDesk/native-test/native}
for bin in "$out/edge/shared-wire" "$out/edge/check-shared-file" "$out/cli" "$panel"; do
    [[ -x "$bin" ]] || { echo "Missing test executable $bin" >&2; exit 1; }
done
base=$(mktemp -d "$out/input-train-XXXXXX")
"$out/edge/shared-wire" --plans "$base/wait.bin"
"$out/edge/check-shared-file" "$base/wait.bin" "$base/wait.jsonl" --plans
python3 -B tests/verify_joint_windows.py "$base/wait.jsonl"
rm "$base/wait.bin"
for mode in 8 16 extended; do
    dir="$base/$mode"
    slots="$mode"
    if [[ "$mode" == extended ]]; then slots=16; fi
    mkdir "$dir"
    path="$dir/AB.pxjoint"
    option=--eight
    if (( slots == 16 )); then option=--sixteen; fi
    if [[ "$mode" == extended ]]; then option=--extended; fi
    "$out/edge/shared-wire" "$option" "$dir/pages.bin"
    "$out/edge/check-shared-file" "$dir/pages.bin" "$dir" "$option"
    rm "$dir/pages.bin"
    "$out/cli" step-audit "$path" > "$dir/cli-export.json"
    proof=("$dir" "$slots" "$dir/cli-export.json")
    if [[ "$mode" == extended ]]; then proof+=(--extended); fi
    python3 -B tests/verify_joint_four.py "${proof[@]}"
    "$panel" --input-trains "$path"
    "$panel" --four-input-list "$path"
    python3 -B tools/verify_trigger_list.py "$path" "$path.csv" --fixture
    python3 -B tests/verify_reference.py "$out/cli" --fixture "$path"
    "$out/cli" joint-levels "$path" > "$dir/cli-levels.json"
    python3 -B tools/verify_joint_input.py "$path" --fixture --levels "$dir/cli-levels.json" > "$dir/cli-proof.json"
    python3 -B tools/verify_lane_order.py --summary --fixture "$path" > "$dir/lanes.json"
    # Only drop our generated data after the independent readers finish.
    rm "$path"
done
echo "Shared input 8 and 16 record replay, extended hardware wait, partial stops, comparator, both front ends, timing and lane checks passed"
