#!/bin/bash
# Recheck archived single-card data with the same preview code as the signed app.
# File arguments are local to the caller. The test never opens a device.
set -euo pipefail
if (( $# == 0 )); then
    echo 'usage: bash tests/full_preview.sh first.pxburst [more files ...]' >&2
    exit 2
fi
files=()
for p in "$@"; do
    [[ -f "$p" && ! -L "$p" ]]
    if [[ "$p" == /* ]]; then files+=("$p"); else files+=("$PWD/$p"); fi
done
cd "$(dirname "$0")/.."
source ScopeDesk/swift.sh
dir=$(mktemp -d "$out/full-preview-XXXXXX")
"${compiler[@]}" -O -whole-module-optimization "${modelSources[@]}" ScopeDesk/Assets/Pulse.swift \
    ScopeDesk/App/{Theme,TimePlot,SD200WindowPreview}.swift \
    ScopeDesk/Tests/SD200FullPreviewPlot.swift -o "$dir/preview"
echo 'file pages records adc_codes preview_us_sum preview_us_max negative_cases'
"$dir/preview" "$dir" "${files[@]}"
echo "$dir"
