#!/bin/bash
# Offline only. Do not access the system extension or any card.
source "$(dirname "$0")/swift.sh"
python3 -B ScopeDesk/Tests/catalog_audit.py
check() {
    local suite="$1"
    shift
    "${compiler[@]}" "${base[@]}" "$@" "ScopeDesk/Tests/${suite}Tests.swift" -o "$out/test-$suite"
    "$out/test-$suite"
}
check Localization
# Override Foundation's argument domain in each test process only.
"$out/test-Localization" -AppleLanguages '(zh-Hans-CN, en)' --expect-language zh-Hans
"$out/test-Localization" -AppleLanguages '(fr, zh-Hant-TW, en)' --expect-language zh-Hans
"$out/test-Localization" -AppleLanguages '(en-GB, zh-Hans)' --expect-language en
"$out/test-Localization" -AppleLanguages '(fr, it)' --expect-language en
check Index ScopeDesk/Core/SampleIndex.swift ScopeDesk/Core/TriggerSearch.swift
check Protocol ScopeDesk/Protocol/*.swift
check Analysis ScopeDesk/Analysis/*.swift
check Audio ScopeDesk/Analysis/{Measurements,Spectrum,Audio}.swift
check IQ ScopeDesk/Analysis/Measurements.swift ScopeDesk/RF/IQ.swift
check RFSpectrum ScopeDesk/Analysis/{Measurements,Spectrum}.swift ScopeDesk/RF/RFSpectrum.swift
check DDC ScopeDesk/Acquisition/*.swift ScopeDesk/Core/Snapshot.swift ScopeDesk/Analysis/{Measurements,Spectrum}.swift ScopeDesk/RF/DDC.swift
check VSA ScopeDesk/Analysis/{Measurements,Spectrum}.swift ScopeDesk/RF/VSA.swift
check RFDemo ScopeDesk/Acquisition/ScopeFrame.swift ScopeDesk/Analysis/{Measurements,Spectrum}.swift "${rf[@]}"
check Multimeter ScopeDesk/Analysis/*.swift
check FrequencyCounter ScopeDesk/Analysis/*.swift
check PhasePortrait ScopeDesk/Analysis/*.swift
check PWM ScopeDesk/Analysis/*.swift
check Integrity ScopeDesk/Analysis/*.swift ScopeDesk/Acquisition/{ScopeFrame,ScopeSimulation,SignalPreset}.swift
check LogicInput ScopeDesk/Acquisition/ScopeFrame.swift ScopeDesk/Analysis/PlateauHistogram.swift ScopeDesk/Logic/{LogicTypes,LogicInput}.swift
check Serial ScopeDesk/Logic/{LogicTypes,Serial}.swift
check Industrial ScopeDesk/Logic/{LogicTypes,Serial,Industrial}.swift
check Synchronous ScopeDesk/Logic/{LogicTypes,Synchronous}.swift
check CAN ScopeDesk/Logic/{LogicTypes,CAN}.swift
check CANFD ScopeDesk/Logic/{LogicTypes,CAN,CANFD}.swift
check PulseCodes ScopeDesk/Logic/{LogicTypes,PulseCodes}.swift
check Peripheral ScopeDesk/Logic/{LogicTypes,Peripheral,SerialAudio}.swift
check SerialAudio ScopeDesk/Logic/{LogicTypes,SerialAudio}.swift
check USB ScopeDesk/Logic/{LogicTypes,USB}.swift
check PowerDelivery ScopeDesk/Logic/{LogicTypes,PowerDelivery}.swift
check DebugPort ScopeDesk/Logic/{LogicTypes,DebugPort}.swift
check TracePort ScopeDesk/Logic/{LogicTypes,Serial,TracePort}.swift
check SPIFlash ScopeDesk/Logic/{LogicTypes,Synchronous,SPIFlash}.swift
check Management ScopeDesk/Logic/{LogicTypes,Synchronous,Management}.swift
check FlexRay ScopeDesk/Logic/{LogicTypes,FlexRay}.swift
check MIL1553 ScopeDesk/Logic/{LogicTypes,MIL1553}.swift
check ARINC429 ScopeDesk/Logic/{LogicTypes,ARINC429}.swift
check LogicAnalysis ScopeDesk/Acquisition/{ScopeFrame,ScopeSimulation}.swift ScopeDesk/Analysis/PlateauHistogram.swift "${logic[@]}"
check LogicPCM ScopeDesk/Acquisition/ScopeFrame.swift ScopeDesk/Analysis/{Measurements,PlateauHistogram,Spectrum,Audio}.swift "${logic[@]}"
check Acquisition ScopeDesk/Acquisition/*.swift
check WaveAudio ScopeDesk/Acquisition/{ScopeFrame,WaveAudio}.swift
check SigMF ScopeDesk/Acquisition/*.swift ScopeDesk/Core/Snapshot.swift ScopeDesk/Server/FileLibrary.swift
check ArchiveReplay ScopeDesk/Acquisition/*.swift
check CaptureMode ScopeDesk/Core/*.swift ScopeDesk/Acquisition/*.swift ScopeDesk/Analysis/*.swift ScopeDesk/Logic/LogicTypes.swift "${rf[@]}"
check Instrument ScopeDesk/Acquisition/*.swift ScopeDesk/App/Instrument.swift
bash tests/edge_capture.sh "$out/edge"
fast=$(mktemp -d "$out/edge/full-XXXXXX")
bash tests/full_capture.sh "$out/edge" "$fast"
bash tests/paired_capture.sh "$out/edge" "$fast"
# This suite validates full DMA pages. Exercise the same optimized decoder as the native desk.
check SD200 -O -whole-module-optimization "${sd200[@]}" ScopeDesk/Acquisition/*.swift
bash ScopeDesk/Tests/buffer_tones.sh
"$out/test-SD200" --short-choices "$out"/edge/test-?.pxedge "$out"/edge/short-*/test-?.pxedge
"$out/test-SD200" "$out/edge/test-A.pxedge" "$out/edge/test-B.pxedge" "$fast/test-A.pxfast" "$fast/test-B.pxfast" "$fast/test-AB.pxjoint" "$fast/input-AB.pxjoint"
"${compiler[@]}" "${core[@]}" ScopeDesk/App/EventExport.swift \
    ScopeDesk/Tests/SignalExportTests.swift -o "$out/test-SignalExport"
"$out/test-SignalExport"
bash ScopeDesk/Tests/test-server.sh
"${compiler[@]}" "${modelSources[@]}" \
    ScopeDesk/Tests/{DeskTests,DeskDeviceTests,DeskConfigurationTests}.swift -o "$out/test-Desk"
"$out/test-Desk"
"$out/test-Desk" --check-pairs "$fast/test-A.pxfast"
if [[ -n "${SD200_RAM_FIXTURE:-}" ]]; then
    "$out/test-Desk" --check-ram "$SD200_RAM_FIXTURE"
fi
# Optional, read-only input from a completed sequential A and B session
# with front-end evidence. Both tests write to private temporary folders.
if [[ -n "${SD200_RAM_ARRAYS:-}" ]]; then
    "$out/test-Desk" --check-ram-arrays "$SD200_RAM_ARRAYS"
    bash ScopeDesk/Tests/ram_arrays.sh "$SD200_RAM_ARRAYS" "$(dirname "$SD200_RAM_ARRAYS")/B.pxstream"
fi
"$out/test-Desk" --check-open "$out/edge/test-A.pxedge" "$out/edge/test-B.pxedge" "$fast/test-B.pxfast" "$fast/test-AB.pxjoint"
"${compiler[@]}" -O -whole-module-optimization "${modelSources[@]}" ScopeDesk/Assets/Pulse.swift \
    ScopeDesk/App/{Theme,TimePlot,SD200WindowPreview}.swift tests/StreamPlanFixture.swift \
    ScopeDesk/Tests/{SD200HardwarePlot,SD200StreamPlot}.swift -o "$out/test-SD200HardwarePlot"
xcrun --sdk macosx clang++ -std=c++17 -O2 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 \
    tests/stream_plans.cpp -o "$out/test-stream-plans"
"$out/test-stream-plans" "$fast/plans.bin"
"$out/test-SD200HardwarePlot" --stream "$fast/plans.bin"
"$out/test-SD200HardwarePlot" - "$out/edge/test-A.pxedge" "$out"/edge/short-2000/test-?.pxedge "$fast/test-A.pxfast" \
    "$fast/test-AB.pxjoint" "$fast/input-AB.pxjoint"
SCOPEDESK_SERVER="$out/scopedesk-mcp-test" python3 ScopeDesk/Tests/roundtrip.py
