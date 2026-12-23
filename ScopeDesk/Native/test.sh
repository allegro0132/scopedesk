#!/bin/bash
# Offline: compile the same client into the desktop tests. Never open a
# user client, start a process in /Applications, or read from a device.
source "$(dirname "$0")/../swift.sh"
source ScopeDesk/Native/test-sources.sh
link=(ScopeDesk/App/{DeskDiscovery,DeskStreamSession,DeskDuoSession,DeskAperture,DeskClockEvidence}.swift
      ScopeDesk/Analysis/{Measurements,Spectrum,InterleaveDSP,ClockDeskew,PulsePilot}.swift Host/Chassis.swift Host/Transport.swift "${testNativeSources[@]}")
dir="$out/native-test"
mkdir -p "$dir"
if [[ "${1:-}" != --reuse ]]; then
    bash tests/edge_capture.sh "$dir/edge"
fi
"${compiler[@]}" -O -whole-module-optimization "${testNativeFlags[@]}" "${base[@]}" "${sd200[@]}" "${link[@]}" \
    ScopeDesk/Acquisition/*.swift ScopeDesk/Tests/SD200Tests.swift -o "$dir/native"
# A caller can pass a specific directory of already generated .pxfast
# fixtures. Otherwise create a fresh pair in the isolated test output.
fast=${2:-}
if [[ -z "$fast" ]]; then
    fast=$(mktemp -d "$dir/full-XXXXXX")
    bash tests/full_capture.sh "$dir/edge" "$fast"
    bash tests/paired_capture.sh "$dir/edge" "$fast"
fi
edge=${6:-"$dir/edge"}
files=("$edge/test-A.pxedge" "$edge/test-B.pxedge" "$fast/test-A.pxfast" "$fast/test-B.pxfast")
if [[ -f "$fast/test-AB.pxjoint" ]]; then files+=("$fast/test-AB.pxjoint"); fi
if [[ -f "$fast/test-AB-four.pxjoint" ]]; then files+=("$fast/test-AB-four.pxjoint"); fi
if [[ -f "$fast/input-AB.pxjoint" ]]; then files+=("$fast/input-AB.pxjoint"); fi
if [[ -f "$fast/split/input-AB.pxjoint" ]]; then files+=("$fast/split/input-AB.pxjoint"); fi
for origin in pre25 pre50 pre75 hold; do
    if [[ -f "$fast/$origin/input-AB.pxjoint" ]]; then files+=("$fast/$origin/input-AB.pxjoint"); fi
done
if [[ -n "${3:-}" ]]; then
    files+=("$3/complete/AB.pxduo" "$3/stop/AB.pxduo")
    if [[ -f "$3/time16/AB.pxduo" ]]; then
        for n in 16 40 60 120 300; do files+=("$3/time$n/AB.pxduo"); done
        if [[ -f "$3/time20/AB.pxduo" ]]; then
            for n in 20 150; do files+=("$3/time$n/AB.pxduo"); done
        fi
        if [[ -f "$3/time4/AB.pxduo" ]]; then
            for n in 4 10 30; do files+=("$3/time$n/AB.pxduo"); done
        fi
    fi
    if [[ -f "$3/front/AB.pxduo" ]]; then
        files+=("$3/front/AB.pxduo" "$3/short/AB.pxduo")
    fi
    if [[ -f "$3/loads/AB.pxduo" ]]; then
        files+=("$3/loads/AB.pxduo" "$3/brief/AB.pxduo")
    fi
fi
if [[ -n "${4:-}" ]]; then
    files+=("$4/A.pxpassive" "$4/B.pxpassive")
fi
if [[ -n "${5:-}" ]]; then
    files+=("$5/model-9.fixture" "$5/model-12.fixture" "$5/model-360.fixture" "$5/model-363.fixture" "$5/model-512.fixture" "$5/model-515.fixture" "$5/model-520.fixture" "$5/model-671.fixture" "$5/model-16777728.fixture" "$5/model-33554444.fixture" "$5/model-50332319.fixture" "$5/model-83886592.fixture" "$5/model-184549923.fixture" "$5/model-201327263.fixture" "$5/model-67109379.fixture" "$5/model-93913600.fixture" "$5/model-243794403.fixture" "$5/model-77856798.fixture" "$5/model-13107225.fixture" "$5/model-1536.fixture" "$5/model-2563.fixture" "$5/model-93916672.fixture" "$5/local-1000.fixture" "$5/local-10000.fixture" "$5/return-A.fixture" "$5/return-B.fixture")
fi
if [[ -n "${5:-}" && -d "$5/split-input" ]]; then
    files+=("$5/split-input/mixed-0.fixture" "$5/split-input/mixed-1.fixture")
fi
if [[ -n "${5:-}" && -f "$5/shifted/local-1000.fixture" ]]; then
    files+=("$5/shifted/local-1000.fixture" "$5/shifted/local-10000.fixture")
fi
if [[ -n "${5:-}" && -f "$5/small/local-100.fixture" ]]; then
    files+=("$5/small/local-100.fixture" "$5/small/local-500.fixture")
fi
if [[ -n "${5:-}" && -f "$5/minimum/local-50.fixture" ]]; then
    files+=("$5/minimum/local-50.fixture" "$5/minimum/local-200.fixture")
fi
if [[ -n "${5:-}" && -f "$5/wide/local-20000.fixture" ]]; then
    files+=("$5/wide/local-20000.fixture" "$5/wide/local-50000.fixture")
fi
if [[ -n "${5:-}" && -f "$5/coupled/local-1000.fixture" ]]; then
    files+=("$5/coupled/local-1000.fixture" "$5/coupled/local-10000.fixture")
fi
if [[ -n "${5:-}" && -f "$5/mixed/local-50.fixture" ]]; then
    files+=("$5/mixed/local-50.fixture" "$5/mixed/local-5000.fixture")
fi
if [[ -n "${5:-}" && -f "$5/load/local-50.fixture" ]]; then
    files+=("$5/load/local-50.fixture" "$5/load/local-5000.fixture")
fi
if [[ -n "${5:-}" && -f "$5/again/round-1.fixture" ]]; then
    for n in 1 2 3 4; do files+=("$5/again/round-$n.fixture"); done
fi
if [[ -n "${7:-}" ]]; then
    files+=("$7/conditioned-4/A.pxstream" "$7/conditioned-16/A.pxstream"
            "$7/held-4/A.pxstream" "$7/held-16/A.pxstream" "$7/quick/A.pxstream"
            "$7/rate750-3/A.pxstream" "$7/rate750-18/A.pxstream"
            "$7/ac1-4/A.pxstream" "$7/ac2-16/A.pxstream" "$7/ac3-4/A.pxstream"
            "$7/load1-16/A.pxstream" "$7/load2-4/A.pxstream" "$7/load3-16/A.pxstream")
    if [[ -f "$7/flow/A.pxstream" ]]; then
        files+=("$7/flow/A.pxstream")
    fi
    if [[ -f "$7/split-4/A.pxstream" ]]; then
        files+=("$7/split-4/A.pxstream" "$7/split-16/A.pxstream")
    fi
fi
if [[ -n "${8:-}" ]]; then
    files+=("$8/segments-1.fixture" "$8/segments-4.fixture" "$8/segments-8.fixture" "$8/segments-16.fixture")
    files+=("$8/segments-1-1.fixture" "$8/segments-2-2.fixture" "$8/segments-4-3.fixture")
fi
if [[ -n "${7:-}" && -f "$7/changes-12/A.pxstream" ]]; then
    "$dir/native" --clock-views "$7"/changes-{1..12}/A.pxstream "$7"/sweep-{1..12}/A.pxstream "$7/quick/A.pxstream"
fi
# NPY and the UI use separate readers. Cross-check their first, reference
# and final pages on a single board and on the shared hardware input.
arrays=("$fast/test-A.pxfast")
if [[ -f "$fast/input-AB.pxjoint" ]]; then arrays+=("$fast/input-AB.pxjoint"); fi
"$dir/native" --record-arrays "${arrays[@]}"
"$dir/native" "${files[@]}"

