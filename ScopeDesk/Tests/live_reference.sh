#!/bin/bash
# Runs without DriverKit installation, a physical card or IOKit access.
source "$(dirname "$0")/../swift.sh"
mkdir -p "$out/live-ref"
xcrun --sdk macosx clang++ -std=c++17 -Wall -Wextra -Werror -O1 -DPXIE_TEST_BACKPLANE=1 \
    tests/live_ref.cpp -o "$out/live-ref/source"
"$out/live-ref/source" "$out/live-ref/frames.bin"
xcrun --sdk macosx clang++ -std=c++17 -Wall -Wextra -Werror -O1 -DPXIE_TEST_BACKPLANE=1 \
    tests/sync_pulse.cpp -o "$out/live-ref/pulse"
"$out/live-ref/pulse"
xcrun --sdk macosx clang++ -std=c++17 -Wall -Wextra -Werror -O1 -DPXIE_TEST_BACKPLANE=1 \
    tests/adc_tone.cpp -o "$out/live-ref/tone"
"$out/live-ref/tone"
"$out/live-ref/tone" --fixture > "$out/live-ref/tone.bin"
"$out/live-ref/tone" --burst > "$out/live-ref/burst.bin"
xcrun --sdk macosx clang++ -std=c++17 -Wall -Wextra -Werror -O1 -DPXIE_TEST_BACKPLANE=1 \
    tests/adc_map.cpp -o "$out/live-ref/map"
"$out/live-ref/map"
"$out/live-ref/map" --fixture > "$out/live-ref/map.bin"
"${compiler[@]}" -whole-module-optimization "${base[@]}" "${sd200[@]}" ScopeDesk/Acquisition/*.swift \
    ScopeDesk/Tests/{LiveReferenceTests,LiveBusTests,PriorDisplayTests,ADCMapTests,ADCBurstTests,ADCBalanceTests}.swift -o "$out/live-ref/decoder"
"$out/live-ref/decoder" "$out/live-ref/frames.bin" "$out/live-ref/tone.bin" "$out/live-ref/map.bin" "$out/live-ref/burst.bin"
xcrun --sdk macosx clang++ -std=c++17 -Wall -Wextra -Werror -O1 -DPXIE_TEST_BACKPLANE=1 \
    tests/multi_record.cpp -o "$out/live-ref/records"
"$out/live-ref/records" --fixture "$out/live-ref/records.bin"
"${compiler[@]}" -whole-module-optimization "${base[@]}" "${sd200[@]}" ScopeDesk/Acquisition/*.swift \
    ScopeDesk/App/{RecordWindow,RecordFile}.swift ScopeDesk/Tests/RecordRingTests.swift -o "$out/live-ref/ring"
"$out/live-ref/ring" "$out/live-ref/records.bin"
"$out/live-ref/records" --quad-full
for band in 20 175 300; do
    "$out/live-ref/records" --quad-fixture "$out/live-ref/quad.bin" "$band"
    "$out/live-ref/ring" "$out/live-ref/quad.bin" --quad
done
rm -f "$out/live-ref/records.bin" "$out/live-ref/quad.bin"
python3 -B tests/check_live_bus.py
python3 -B tests/check_bus_epoch.py
python3 -B tests/check_clock_pulse.py
"${compiler[@]}" ScopeDesk/Analysis/DetectorPhase.swift tests/DetectorPhaseTests.swift -o "$out/live-ref/detector"
"$out/live-ref/detector"
python3 -B tests/verify_adc_balance.py "$out/live-ref"
python3 -B tests/verify_adc_burst.py "$out/live-ref"
"${compiler[@]}" -O -whole-module-optimization "${base[@]}" \
    ScopeDesk/Analysis/{Measurements,Spectrum,InterleaveDSP,LiveInterleave,BufferInterleave,RollingInterleave}.swift \
    ScopeDesk/Tests/{LiveInterleaveTests,BufferInterleaveTests,RollingInterleaveTests}.swift -o "$out/live-ref/interleave"
"$out/live-ref/interleave"
"${compiler[@]}" -O -whole-module-optimization "${base[@]}" \
    ScopeDesk/Analysis/{Measurements,Spectrum,InterleaveDSP,QuadInterleave}.swift \
    ScopeDesk/Tests/QuadInterleaveTests.swift -o "$out/live-ref/quad"
"$out/live-ref/quad"
