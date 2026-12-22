#!/bin/bash
# Compare memory-only and disk-backed NPY exports of previously recorded
# SD200 streams. No device is opened. Test outputs are temporary.
set -euo pipefail
if (( $# == 0 )); then
    echo 'usage: bash ScopeDesk/Tests/ram_arrays.sh file.pxstream [AB.pxduo ...]' >&2
    exit 2
fi
files=()
for p in "$@"; do
    [[ -f "$p" && ! -L "$p" ]]
    if [[ "$p" == /* ]]; then files+=("$p"); else files+=("$PWD/$p"); fi
done
source "$(dirname "$0")/../swift.sh"
"${compiler[@]}" "${base[@]}" -O -whole-module-optimization "${sd200[@]}" \
    ScopeDesk/Acquisition/*.swift ScopeDesk/Tests/{RAMStreamInput,RAMArrayTests}.swift -o "$out/test-RAMArrays"
"$out/test-RAMArrays" "${files[@]}"
