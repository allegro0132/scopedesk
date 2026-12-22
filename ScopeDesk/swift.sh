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
# The desktop links only the strict native record decoders. The signed
# PXIeHost owns DriverKit access. The MCP service does not link this layer.
sd200=(-import-objc-header PXIeSupport.h Calibration.swift TomicSettings.swift TomicTrimReport.swift AnalogReport.swift AnalogTiming.swift AnalogCapture.swift FullAnalog.swift FullEdgeReadout.swift FullAnalogFile.swift PairedAnalog.swift SenseReport.swift PassiveFile.swift InputReport.swift ManualReport.swift BurstReport.swift CenteredLevels.swift StreamLevels.swift StreamProbe.swift DuoClock.swift StreamResponse.swift TickReport.swift LaunchReport.swift ComparatorStart.swift JointGate.swift DMAMapping.swift DMALink.swift DMAStamp.swift DMAEvents.swift FiniteRecord.swift DMAWave.swift CrossTrigger.swift CrossTiming.swift StreamBlocks.swift StartProof.swift RingArchive.swift DuoRecording.swift Playback.swift DepthArchive.swift ScopeDesk/App/SD200Recording.swift ScopeDesk/App/SD200StreamArrays.swift ScopeDesk/App/SD200RecordArrays.swift ScopeDesk/App/SD200Direct.swift ScopeDesk/App/SD200FastHistory.swift ScopeDesk/App/SD200AnalogSetup.swift ScopeDesk/App/SD200EdgeTimeline.swift ScopeDesk/App/SD200StopReport.swift)
modelSources=("${core[@]}" "${sd200[@]}" Chassis.swift Transport.swift ScopeDesk/App/{Language,DeskDiscovery,DeskDriverRegistration,DeskBusMap,DeskEdgeDraft,DeskSegmentDraft,DeskStreamPlan,DeskHeldPlan,DeskAnalogPath,DeskFrontSetup,DeskRangePlan,DeskTriggerJack,DeskFrontJacks,DeskSignalMap,DeskCalibrationMap,DeskRecordDisplay,DeskStreamSession,DeskDuoSession,DeskJointSession,DeskLocalPairs,DeskGroupDraft,DeskDeviceSession,DeskModel,DeskPage,AudioAxis,DeskCapture,DeskLogicModel,DeskSignalModel,DeskMeterModel,DeskRadioModel,RadioPreview,RadioExport,EventExport,Report,Instrument,LaunchConfig}.swift)
appSources=("${modelSources[@]}" ScopeDesk/Assets/Pulse.swift ScopeDesk/App/{DeskDevicesView,DeskRecordLibrary,DeskDuoShelf,DeskJointShelf,DeskGroupProgress,DeskGroupPanel,DeskBackplane,DeskJackPanel,DeskSignalPanel,DeskCalibrationPanel,DeskFrontGrid,DeskRangePanel,DeskRecordPanel,DeskAnalogPanel,DeskSegmentPlanner,DeskStreamPlanner,DeskHeldPlanView,DeskTriggerPanel,DeskTriggerJackPanel,DeskTransferWorkspace,AnalysisControls,AnalysisPlot,Inspector,SD200Controls,SD200AnalogControls,SD200BNCPanel,SD200WindowPreview,SD200StreamMap,SD200SavedWindowsView,SD200CalibrationCard,Theme,TimePlot,Workspace,LogicControls,LogicEvents,LogicPlot,SignalControls,SignalPlot,SignalReadouts,TimingPlot,MeterControls,MeterPlot,MeterTable,AudioControls,AudioPlot,AudioTable,Guide,GuideView}.swift)
appSources+=(ScopeDesk/App/{RadioControls,RFPlot,RFTimePlot,VectorPlot,RadioTable}.swift)
