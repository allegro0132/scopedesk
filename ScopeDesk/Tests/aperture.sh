#!/bin/bash
# All operations are offline. Optional arguments are checked recording files.
source "$(dirname "$0")/../swift.sh"
"${compiler[@]}" -O -whole-module-optimization "${base[@]}" "${sd200[@]}" \
    ScopeDesk/Acquisition/*.swift ScopeDesk/Analysis/{Measurements,Spectrum,InterleaveDSP,ClockDeskew,PulsePilot}.swift \
    ScopeDesk/App/{DeskAperture,DeskClockEvidence,DeskPhaseArchive,DeskCycleMean}.swift ScopeDesk/Tests/{ApertureTests,PhaseArchiveTests,PulseTests}.swift -o "$out/test-Aperture"
"$out/test-Aperture"
if [[ $# -gt 0 ]]; then "$out/test-Aperture" "$@"; fi
