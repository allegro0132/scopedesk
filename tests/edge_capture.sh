#!/bin/bash
# Only virtual PCI devices. Generate both fixture packets for the desktop
# validators without using a signed host or site-specific NI files.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
out=$1
mkdir -p "$out" "$out/modules"
flags=(-std=c++17 -O1 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1)
if [[ "${2:-}" == --sanitize ]]; then
    flags+=(-g -fsanitize=address,undefined -fno-sanitize-recover=all)
fi
for name in analog edge_dma edge_fast tomic_readback; do
    xcrun --sdk macosx clang++ "${flags[@]}" "tests/$name.cpp" -o "$out/$name"
done
"$out/tomic_readback" "$out/actualtrim.fixture"
"$out/analog" "$out/analog.fixture" "$out/compensated.fixture"
"$out/edge_dma" "$out/edge.bin"
"$out/edge_fast"
xcrun --sdk macosx swiftc -warnings-as-errors -module-cache-path "$out/modules" \
    -import-objc-header Shared/Headers/PXIeSupport.h Shared/Scope.swift Shared/Acquisition.swift Host/Analog/Calibration.swift Host/Analog/TomicSettings.swift Host/ProbeHistory.swift Host/Analog/TomicTrimReport.swift \
    Host/Analog/AnalogReport.swift Host/Analog/AnalogTiming.swift Host/Analog/AnalogCapture.swift Host/DMA/DMALink.swift Host/DMA/DMAWave.swift Host/DMA/DMAStamp.swift Host/DMA/DMAEvents.swift \
    Host/DMA/FiniteRecord.swift Host/DMA/StreamBlocks.swift tests/AnalogCaptureTest.swift -o "$out/check-packet"
"$out/check-packet" "$out"
python3 -B tests/verify_edge_record.py "$out"
# Deliberately choose an input and polarity independent of the card.
# The 2 V profile also checks its extended hysteresis in the short path.
for spec in "2000 66 3" "5000 4 65" "10000 35 34"; do
    read -r span a b <<< "$spec"
    folder="$out/short-$span"
    mkdir -p "$folder"
    cp "$out/actualtrim.fixture" "$folder/"
    "$out/analog" "$folder/analog.fixture" "$folder/compensated.fixture" "$span"
    "$out/edge_dma" "$folder/edge.bin" "$span" "$a" "$b"
    "$out/check-packet" "$folder" "$span" "$a" "$b"
    python3 -B tests/verify_edge_record.py "$folder" "$span" "$a" "$b"
done
