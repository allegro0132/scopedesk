#!/bin/bash
# Simulate each rate against the PCI model, then replay a driver-produced
# memory image through the same shared reader and history used by the GUI.
source "$(dirname "$0")/../swift.sh"
product=$(mktemp -d "$out/rolling.XXXXXX")
flags=(-std=c++17 -Wall -Wextra -Werror -O2 -DPXIE_TEST_BACKPLANE=1 -Itests/driverkit_dma)
long=0
capacity=0
for mode in "$@"; do
    case "$mode" in
        --long) long=1 ;;
        --capacity) capacity=1 ;;
        --sanitize) flags+=(-g -fsanitize=address,undefined -fno-sanitize-recover=all) ;;
        *) echo 'Usage: bash ScopeDesk/Tests/rolling.sh [--long] [--sanitize] [--capacity]' >&2; exit 2 ;;
    esac
done
xcrun --sdk macosx clang++ "${flags[@]}" tests/rolling.cpp -o "$product/driver"
"$product/driver"
if ((long)); then "$product/driver" --long; fi
"$product/driver" "$product/live.bin"
sd200[1]=tests/rolling_feed.h
"${compiler[@]}" -O -whole-module-optimization -D PXIE_TEST_ROLLING "${base[@]}" "${sd200[@]}" \
    ScopeDesk/Acquisition/*.swift Host/ReadOnlyFeed.swift Host/DMA/{RingReader,RollingReader}.swift \
    Host/Trigger/{JointBarrier,LaunchExchange}.swift \
    ScopeDesk/Tests/{RollingTests,RollingTransport,RollingPairTests,RollingCapacityTests,FleetPhaseTests}.swift -o "$product/memory"
if ((capacity)); then "$product/memory" --capacity; fi
"$product/memory" "$product/live.bin" "$product/offline.pxlive"
python3 -B tools/verify_rolling.py "$product/offline.pxlive"
"$product/driver" --paired "$product"
"$product/memory" --paired "$product"
python3 -B tests/verify_fleet_alignment.py "$product"
python3 -B tools/verify_rolling.py "$product/dual.pxlive"
mkdir "$product/independent"
"$product/driver" --independent "$product/independent"
"$product/memory" --independent "$product/independent"
echo "Simulated three-module Live recording: $product/analytic.pxgroup"
if ((long)); then
    for rate in 250 263 270 278; do
        dir="$product/pair$rate"
        mkdir "$dir"
        "$product/driver" "--paired$rate" "$dir"
        "$product/memory" "--paired$rate" "$dir"
        python3 -B tools/verify_rolling.py "$dir/dual.pxlive"
    done
    "$product/driver" --transport "$product"
    "$product/memory" --transport "$product"
    PYTHONPATH=. python3 -B tests/verify_rolling_transport.py "$product" --transport
else
    PYTHONPATH=. python3 -B tests/verify_rolling_transport.py "$product"
fi
