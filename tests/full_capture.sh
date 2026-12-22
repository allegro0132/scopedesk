#!/bin/bash
# Synthetic x86-free board, DMA and replay tests. No device operations.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
out=$1
fixture=$2
flags=(-std=c++17 -O1 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1)
if [[ "${3:-}" == --sanitize ]]; then
    flags+=(-g -fsanitize=address,undefined -fno-sanitize-recover=all)
fi
cp "$out/test-A.pxedge" "$out/test-B.pxedge" "$fixture/"
xcrun --sdk macosx clang++ "${flags[@]}" tests/edge_wire.cpp -o "$out/edge-wire"
"$out/edge-wire" "$fixture/wire.bin"
xcrun --sdk macosx swiftc -O -warnings-as-errors -module-cache-path "$out/modules" \
    -import-objc-header PXIeSupport.h Scope.swift Acquisition.swift Calibration.swift TomicSettings.swift TomicTrimReport.swift \
    AnalogReport.swift AnalogTiming.swift AnalogCapture.swift DMALink.swift DMAWave.swift DMAStamp.swift DMAEvents.swift \
    FiniteRecord.swift StreamBlocks.swift FullAnalog.swift FullEdgeReadout.swift FullAnalogFile.swift SenseReport.swift PassiveFile.swift InputReport.swift ManualReport.swift BurstReport.swift CenteredLevels.swift \
    CrossTrigger.swift CrossTiming.swift PairedAnalog.swift tests/FullAnalogTest.swift \
    -o "$out/check-full"
"$out/check-full" "$fixture"
python3 -B tests/verify_full_analog.py "$fixture"

