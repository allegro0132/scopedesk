#!/bin/bash
# No hardware access. Compile the same rate, memory and attachment checks as ScopeDesk.
source "$(dirname "$0")/../swift.sh"
mkdir -p "$out/fleet"
"${compiler[@]}" -whole-module-optimization "${base[@]}" "${sd200[@]}" ScopeDesk/Acquisition/*.swift \
    ScopeDesk/Tests/{FleetTests,FleetPhaseTests}.swift -o "$out/fleet/model"
"$out/fleet/model"
