#!/bin/bash
source "$(dirname "$0")/../swift.sh"
product=$(mktemp -d "$out/fleet-buffer.XXXXXX")
echo "$product"
cc=(xcrun --sdk macosx clang++ -std=c++17 -O2 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 -Itests/driverkit_dma)
"${cc[@]}" -DPXIE_TEST_MODULE_TRACE=1 tests/manual_wire.cpp -o "$product/local"
"${cc[@]}" tests/input_receiver.cpp -o "$product/edge"
"${cc[@]}" -DPXIE_TEST_MODULE_TRACE=1 tests/joint_input_wire.cpp -o "$product/shared"
"${cc[@]}" -DPXIE_TEST_BUFFER_TRACE=1 tests/tomic_packets.cpp -o "$product/dual"
"$product/dual" "$product/dual.bin"
"$product/shared" --modules "$product/shared.bin" "$product/receiver.bin"
mkdir "$product/blocks"
optimized=(-DPXIE_TEST_BULK=1 -DPXIE_TEST_JOINT_BLOCKS=1)
"${cc[@]}" "${optimized[@]}" -DPXIE_TEST_BUFFER_TRACE=1 tests/tomic_packets.cpp -o "$product/blocks/dual"
"${cc[@]}" "${optimized[@]}" -DPXIE_TEST_MODULE_TRACE=1 tests/joint_input_wire.cpp -o "$product/blocks/shared"
"$product/blocks/dual" "$product/blocks/dual.bin"
"$product/blocks/shared" --blocks-check
"$product/blocks/shared" --modules "$product/blocks/shared.bin" "$product/blocks/receiver.bin"
"$product/local" "$product/local.bin"
"$product/edge" "$product/edge.bin" --module
"${compiler[@]}" -O -whole-module-optimization "${base[@]}" "${sd200[@]}" ScopeDesk/Acquisition/*.swift \
    ScopeDesk/Tests/{FleetBufferTests,FleetJointTests,FleetToneTests}.swift -o "$product/model"
"$product/model" "$product"
python3 -B tests/verify_fleet_tone.py "$product"
PYTHONPATH=. python3 -B tests/verify_buffer_timing.py "$product"
echo "Simulated three-module Buffer recording: $product/three/shared.pxgroup"
if [[ $# -eq 2 && $1 == --check-reference ]]; then
    PYTHONPATH=. "${FLEET_FFT_PYTHON:-python3}" -B tests/verify_fleet_reference.py "$product/model" "$2"
elif [[ $# -eq 1 ]]; then
    "$product/model" --paired-tone "$1"
elif [[ $# -gt 0 ]]; then
    echo "Usage: bash ScopeDesk/Tests/fleet_buffer.sh [[--check-reference] AB.pxjoint]" >&2
    exit 2
fi
