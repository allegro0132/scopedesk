#!/bin/bash
# Only the memory-backed transport. Run after building the two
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
    for i in 1 2 3 4; do
        rm -f "$dir/group-$i.bin" "$dir/group-$i.pxjoint"
    done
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
