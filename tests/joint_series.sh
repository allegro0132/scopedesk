#!/bin/bash
# Only the memory-backed transport, including the opt-in PFI 1 gates.
# Run after building the two
# executables in test.sh or supply the same prebuilt executables here.
set -euo pipefail
cd "$(dirname "$0")/.."
wire=${1:-build/tests/joint_burst_wire}
audit=${2:-build/tests/joint-burst-audit}
[[ -x "$wire" && -x "$audit" && $# -le 3 ]]
if [[ $# -eq 3 ]]; then [[ -x "$3" ]]; fi
mkdir -p build/tests
dir=$(mktemp -d build/tests/joint-series-XXXXXX)
cleanup() {
    for i in 1 2 3 4 5 6 7; do
        rm -f "$dir/group-$i.bin" "$dir/group-$i.pxjoint"
    done
    rm -f "$dir/transitions.log"
    rmdir "$dir"
}
trap cleanup EXIT
"$wire" "$dir/group" --series
files=()
for i in 1 2 3 4; do
    file="$dir/group-$i.pxjoint"
    "$audit" "$dir/group-$i.bin" "$file" "--group$i"
    # Discard each temporary wire image as soon as it is accounted for.
    rm "$dir/group-$i.bin"
    files+=("$file")
done
if [[ $# -eq 3 ]]; then "$3" --joint-series "${files[@]}"; fi
python3 -B tests/verify_joint_series.py "${files[@]}"
rm "${files[@]}"
for mode in wide pulse; do
    "$wire" "$dir/group" "--$mode-pilot"
    files=()
    for i in 1 2 3 4 5 6 7; do
        file="$dir/group-$i.pxjoint"
        "$audit" "$dir/group-$i.bin" "$file" "--$mode$i"
        rm "$dir/group-$i.bin"
        files+=("$file")
    done
    python3 -B tests/verify_joint_series.py "${files[@]}"
    if [[ "$mode" == pulse ]]; then
        bash ScopeDesk/Tests/aperture.sh
        SCOPE_TEST_PULSE_DETAILS=1 build/ScopeDesk/test-Aperture --pulse-fixture "${files[@]}" > "$dir/transitions.log"
        tail -1 "$dir/transitions.log"
        if python3 -B -c 'import numpy' 2>/dev/null; then
            python3 -B tests/verify_pulse_replay.py "$dir/transitions.log" "${files[@]}"
        fi
    fi
    rm "${files[@]}"
done
