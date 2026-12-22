#!/bin/bash
# Offline only. Build the synthetic DMA source and the actual ScopeDesk importer.
source "$(dirname "$0")/../swift.sh"
xcrun --sdk macosx clang++ -std=c++17 -O2 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 \
    -Itests/driverkit_dma -DPXIE_TEST_PAGES=1 tests/manual_wire.cpp -o "$out/pages-tones"
"${compiler[@]}" "${base[@]}" -O -whole-module-optimization "${sd200[@]}" \
    ScopeDesk/Acquisition/*.swift ScopeDesk/Analysis/{Measurements,Spectrum}.swift \
    ScopeDesk/App/DeskBufferTones.swift ScopeDesk/Tests/{BufferToneTests,BufferResponseTests}.swift -o "$out/test-BufferTone"
xcrun --sdk macosx clang++ -std=c++17 -O2 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 \
    tests/buffer_replay.cpp -o "$out/buffer-replay"
python3 -B tests/verify_buffer_windows.py "$out/pages-tones" "$out/buffer-replay"
"$out/pages-tones" - --bulk-tones | "$out/test-BufferTone"
"$out/pages-tones" - --bulk-series | "$out/test-BufferTone" --series
