#!/bin/bash
# Exercise the same bounded reader, writer, cache and independent parser.
# Process one depth at a time. A 16-record round uses 848 pages.
set -euo pipefail
wire=$1
audit=$2
root=$3
shift 3
if [[ $# == 0 ]]; then set -- 1 4 8 16; fi
"$wire" repeat
for depth in "$@"; do
    case "$depth" in 1|2|4|8|16) ;; *) exit 2 ;; esac
    work=$(mktemp -d "$root/rearm-$depth-XXXXXX")
    if [[ "$depth" == 2 ]]; then
        "$wire" series "$work/series4.bin"
    else
        "$wire" repeat "$depth" "$work/series4.bin"
    fi
    "$audit" "$work" series "$depth"
    python3 -B tests/verify_series.py "$work" "$depth"
    rm "$work/series4.bin" "$work"/pair-{1,2,3,4}.{json,fixture}
    rmdir "$work"
done
