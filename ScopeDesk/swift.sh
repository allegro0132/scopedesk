#!/bin/bash
# Source from the build/test entry points. Keep build products out of PXIeHost.app.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
out="$PWD/build/ScopeDesk"
mkdir -p "$out/modules"
compiler=(xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -swift-version 5
          -warnings-as-errors -module-cache-path "$out/modules")
catalog="$out/Derived/ScopeCatalog.swift"
python3 -B ScopeDesk/Localization/catalog.py "$catalog"
base=(Scope.swift Acquisition.swift Waveform.swift CaptureQueue.swift CaptureArchive.swift
      ScopeDesk/Localization/Localization.swift "$catalog")
logic=(ScopeDesk/Logic/{LogicTypes,LogicInput,LogicAnalysis,LogicDetection,Serial,Industrial,Synchronous,CAN,CANFD,Peripheral,SerialAudio,LogicPCM,PulseCodes,USB,PowerDelivery,DebugPort,TracePort,SPIFlash,Management,FlexRay,MIL1553,ARINC429}.swift)
rf=(ScopeDesk/RF/*.swift)
core=("${base[@]}" ScopeDesk/Core/*.swift ScopeDesk/Acquisition/*.swift ScopeDesk/Analysis/*.swift "${logic[@]}" "${rf[@]}")
server=("${core[@]}" ScopeDesk/Protocol/*.swift ScopeDesk/Server/*.swift)
modelSources=("${core[@]}" ScopeDesk/App/{Language,DeskModel,DeskPage,AudioAxis,DeskCapture,DeskLogicModel,DeskSignalModel,DeskMeterModel,DeskRadioModel,RadioPreview,RadioExport,EventExport,Report,Instrument,LaunchConfig}.swift)
appSources=("${modelSources[@]}" ScopeDesk/Assets/Pulse.swift ScopeDesk/App/{AnalysisControls,AnalysisPlot,Inspector,Theme,TimePlot,Workspace,LogicControls,LogicEvents,LogicPlot,SignalControls,SignalPlot,SignalReadouts,TimingPlot,MeterControls,MeterPlot,MeterTable,AudioControls,AudioPlot,AudioTable,Guide,GuideView}.swift)
appSources+=(ScopeDesk/App/{RadioControls,RFPlot,RFTimePlot,VectorPlot,RadioTable}.swift)
