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
    -import-objc-header Shared/Headers/PXIeSupport.h Shared/Scope.swift Shared/Acquisition.swift Host/Analog/Calibration.swift Host/Analog/TomicSettings.swift Host/ProbeHistory.swift Host/Analog/TomicTrimReport.swift \
    Host/Analog/AnalogReport.swift Host/Analog/AnalogTiming.swift Host/Analog/AnalogCapture.swift Host/DMA/DMALink.swift Host/DMA/DMAWave.swift Host/DMA/DMAStamp.swift Host/DMA/DMAEvents.swift \
    Host/DMA/FiniteRecord.swift Host/DMA/StreamBlocks.swift Host/Analog/FullAnalog.swift Host/Analog/FullEdgeReadout.swift Host/Recording/FullAnalogFile.swift Host/Analog/SenseReport.swift Host/Recording/PassiveFile.swift Host/Analog/InputReport.swift Host/Analog/ManualReport.swift Host/Analog/BurstReport.swift Host/Analog/CenteredLevels.swift \
    Host/Trigger/CrossTrigger.swift Host/Trigger/CrossTiming.swift Host/Analog/PairedAnalog.swift tests/FullAnalogTest.swift \
    -o "$out/check-full"
"$out/check-full" "$fixture"
python3 -B tests/verify_full_analog.py "$fixture"

