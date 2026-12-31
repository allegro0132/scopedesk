#!/bin/bash
# Offline. Verify a full 2 GiB file and remove only the test's own scratch directory.
source "$(dirname "$0")/../swift.sh"
product=$(mktemp -d "$out/deep.XXXXXX")
xcrun --sdk macosx clang++ -std=c++17 -Wall -Wextra -Werror -O1 -DPXIE_TEST_BACKPLANE=1 \
    tests/live_ref.cpp -o "$product/source"
"$product/source" --deep "$product/receipts.bin"
"${compiler[@]}" -O -whole-module-optimization "${base[@]}" "${sd200[@]}" ScopeDesk/Acquisition/*.swift \
    ScopeDesk/Tests/{DeepBufferTests,DeepRateTests}.swift -o "$product/check"
# Pass --render to exercise the complete UI replay and navigation, too.
"$product/check" "$product/receipts.bin" "$product" "$@"
