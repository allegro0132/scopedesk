#!/bin/bash
# Test only. Replay local SD200 stream recordings between two processes.
# The selected library is opened read-only. There is no driver connection.
set -euo pipefail
if [[ $# != 1 || "$1" != /* || ! -d "$1" ]]; then
    echo "Usage: bash ScopeDesk/Tests/relay_replay.sh /absolute/path/to/SD200" >&2
    exit 2
fi
source "$(dirname "$0")/../swift.sh"
"${compiler[@]}" "${base[@]}" -O -whole-module-optimization "${sd200[@]}" \
    ScopeDesk/Acquisition/*.swift ScopeDesk/Tests/RelayReplay.swift -o "$out/test-RelayReplay"
"$out/test-RelayReplay" "$1"
