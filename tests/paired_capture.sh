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
xcrun --sdk macosx swiftc -O -warnings-as-errors -module-cache-path "$out/modules" \
    -import-objc-header tests/JointFixture.h Scope.swift Acquisition.swift JointBarrier.swift tests/JointExchangeTest.swift \
    -o "$out/check-joint-barrier"
"$out/check-joint-barrier"
xcrun --sdk macosx clang++ "${flags[@]}" tests/tomic_packets.cpp -o "$out/joint-wire"
"$out/joint-wire" "$fixture/joint.bin" 52
xcrun --sdk macosx swiftc -O -warnings-as-errors -module-cache-path "$out/modules" \
    -import-objc-header PXIeSupport.h Scope.swift Acquisition.swift Calibration.swift TomicSettings.swift TomicTrimReport.swift \
    AnalogReport.swift AnalogTiming.swift AnalogCapture.swift DMALink.swift DMAWave.swift DMAStamp.swift DMAEvents.swift \
    FiniteRecord.swift StreamBlocks.swift FullAnalog.swift FullEdgeReadout.swift FullAnalogFile.swift SenseReport.swift PassiveFile.swift InputReport.swift ManualReport.swift BurstReport.swift CenteredLevels.swift \
    CrossTrigger.swift CrossTiming.swift PairedAnalog.swift tests/PairedTest.swift \
    -o "$out/check-joint"
"$out/check-joint" "$fixture" "$fixture/joint.bin" "$fixture/test-AB.pxjoint"
python3 -B tests/verify_paired.py "$fixture/test-AB.pxjoint"

# The fixed comparator path uses no injected step. The two no-credit
# expiries and a full four-record file exercise the same five handoffs.
xcrun --sdk macosx clang++ "${flags[@]}" tests/joint_input.cpp -o "$out/check-shared"
"$out/check-shared"
xcrun --sdk macosx clang++ "${flags[@]}" tests/joint_input_wire.cpp -o "$out/shared-wire"
"$out/shared-wire" "$fixture/shared.bin"
xcrun --sdk macosx swiftc -O -warnings-as-errors -module-cache-path "$out/modules" \
    -import-objc-header PXIeSupport.h Scope.swift Acquisition.swift Calibration.swift TomicSettings.swift TomicTrimReport.swift \
    AnalogReport.swift AnalogTiming.swift AnalogCapture.swift DMALink.swift DMAWave.swift DMAStamp.swift DMAEvents.swift \
    FiniteRecord.swift StreamBlocks.swift FullAnalog.swift FullEdgeReadout.swift FullAnalogFile.swift SenseReport.swift PassiveFile.swift InputReport.swift ManualReport.swift BurstReport.swift CenteredLevels.swift \
    CrossTrigger.swift CrossTiming.swift PairedAnalog.swift tests/JointInputTest.swift \
    -o "$out/check-shared-file"
"$out/check-shared-file" "$fixture/shared.bin" "$fixture"
python3 -B tests/verify_joint_input.py "$fixture"
mkdir "$fixture/split"
"$out/shared-wire" "$fixture/split/shared.bin" --mixed
"$out/check-shared-file" "$fixture/split/shared.bin" "$fixture/split" --mixed
python3 -B tests/verify_joint_input.py "$fixture/split" --mixed

# Both digitizers must retain the same origin on an analog master edge.
for n in pre25 pre50 pre75 hold; do
    folder="$fixture/$n"
    mkdir "$folder"
    "$out/shared-wire" "$folder/shared.bin" "--$n"
    "$out/check-shared-file" "$folder/shared.bin" "$folder" "--$n"
    python3 -B tests/verify_joint_input.py "$folder" "--$n"
    unlink "$folder/shared.bin"
done
