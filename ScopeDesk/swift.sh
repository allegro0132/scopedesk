#!/bin/bash
# Source from the build/test entry points. Keep build products out of PXIeHost.app.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
out="$PWD/build/ScopeDesk"
# Avoid replacing an input of an in-progress Mac compile when regenerating
# the iPad project's localization table (and vice versa).
if [[ "${SCOPEDESK_IPAD:-}" == 1 ]]; then out="$PWD/build/ScopeDesk-iPad"; fi
mkdir -p "$out/modules"
compiler=(xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -swift-version 5
          -warnings-as-errors -module-cache-path "$out/modules")
catalog="$out/Derived/ScopeCatalog.swift"
python3 -B ScopeDesk/Localization/catalog.py "$catalog"
base=(Shared/Scope.swift Shared/Acquisition.swift Shared/Waveform.swift Shared/CaptureQueue.swift Shared/CaptureArchive.swift
      ScopeDesk/Localization/Localization.swift "$catalog")
logic=(ScopeDesk/Logic/{LogicTypes,LogicInput,LogicAnalysis,LogicDetection,Serial,Industrial,Synchronous,CAN,CANFD,Peripheral,SerialAudio,LogicPCM,PulseCodes,USB,PowerDelivery,DebugPort,TracePort,SPIFlash,Management,FlexRay,MIL1553,ARINC429}.swift)
rf=(ScopeDesk/RF/*.swift)
core=("${base[@]}" ScopeDesk/Core/*.swift ScopeDesk/Acquisition/*.swift ScopeDesk/Analysis/*.swift "${logic[@]}" "${rf[@]}")
server=("${core[@]}" ScopeDesk/Protocol/*.swift ScopeDesk/Server/*.swift)
# The desktop links only the strict native record decoders. The signed
# PXIeHost owns DriverKit access. The MCP service does not link this layer.
sd200=(-import-objc-header Shared/Headers/PXIeSupport.h ScopeDesk/App/Fleet.swift ScopeDesk/App/{FleetRecording,FleetPhase,FleetDeskew,DeskFleetTone,FleetBuffer,FleetJoint,FleetClock,FleetProfile}.swift Host/Analog/Calibration.swift ScopeDesk/App/ModuleCapture.swift Host/Analog/TomicSettings.swift Host/ProbeHistory.swift Host/Analog/TomicTrimReport.swift Host/Analog/AnalogReport.swift Host/Analog/AnalogTiming.swift Host/Analog/AnalogCapture.swift Host/Analog/FullAnalog.swift Host/Analog/FullEdgeReadout.swift Host/Recording/FullAnalogFile.swift Host/Analog/PairedAnalog.swift Host/Analog/Oscillator.swift Host/Analog/SenseReport.swift Host/Recording/PassiveFile.swift Host/Analog/InputReport.swift Host/Analog/ManualReport.swift Host/Analog/BurstReport.swift Host/Analog/CenteredLevels.swift Host/DMA/StreamLevels.swift Host/DMA/StreamProbe.swift Host/Trigger/DuoClock.swift Host/DMA/StreamResponse.swift Host/Analog/TickReport.swift Host/Trigger/LaunchReport.swift Host/Trigger/ComparatorStart.swift Host/Trigger/JointGate.swift Host/DMA/DMAMapping.swift Host/DMA/DMALink.swift Host/DMA/DMAStamp.swift Host/DMA/DMAEvents.swift Host/DMA/FiniteRecord.swift Host/DMA/DMAWave.swift Host/Trigger/CrossTrigger.swift Host/Trigger/CrossTiming.swift Host/DMA/StreamBlocks.swift Host/Trigger/StartProof.swift Host/Recording/RingArchive.swift Host/Recording/StreamMemory.swift Host/Recording/RollingMemory.swift Host/Recording/DuoRecording.swift Host/Recording/Playback.swift Host/Recording/DepthArchive.swift ScopeDesk/App/SD200Recording.swift ScopeDesk/App/SD200StreamArrays.swift ScopeDesk/App/SD200LiveArchive.swift ScopeDesk/App/SD200RecordArrays.swift ScopeDesk/App/SD200Direct.swift ScopeDesk/App/SD200PreviewPipe.swift ScopeDesk/App/SD200FastHistory.swift ScopeDesk/App/SD200AnalogSetup.swift ScopeDesk/App/SD200EdgeTimeline.swift ScopeDesk/App/SD200StopReport.swift)
sd200+=(ScopeDesk/App/{BufferTiming,BoardTemperature,ADCTone,ADCBurst,ADCMap,ADCBalance,PanelOutput,ClockInput,OneChannel,QuadCalibration,LiveReference,RecordRing,RecordGroup,RecordAssembly,RecordStorage,DeepBuffer,LiveBus,LiveReferenceCalibration,LiveReferenceDC,LiveReferenceDisplay,RollingSine}.swift)
modelSources=("${core[@]}" "${sd200[@]}" Host/Chassis.swift Host/Transport.swift ScopeDesk/App/{Language,DeskDiscovery,DeskDriverRegistration,DeskBusMap,DeskEdgeDraft,DeskSegmentDraft,DeskStreamPlan,DeskHeldPlan,DeskAnalogPath,DeskFrontSetup,DeskRangePlan,DeskTriggerJack,DeskFrontJacks,DeskSignalMap,DeskCalibrationMap,DeskBufferTones,DeskAperture,DeskClockEvidence,DeskPhaseArchive,DeskCycleMean,DeskRecordDisplay,DeskStreamSession,DeskDuoSession,DeskJointSession,DeskLocalPairs,DeskGroupDraft,DeskDeviceSession,DeskFleetConsole,DeskFeed,DeepBufferView,RecordWindow,RecordFile,DeskContinuous,DeskModel,DeskPage,AudioAxis,DeskCapture,DeskLogicModel,DeskSignalModel,DeskMeterModel,DeskRadioModel,RadioPreview,RadioExport,EventExport,Report,Instrument,LaunchConfig}.swift)
appSources=("${modelSources[@]}" ScopeDesk/Assets/Pulse.swift ScopeDesk/App/{DeskDevicesView,DeskFleetPanel,DeskFleetBuffer,DeskFleetPhase,DeskRecordLibrary,DeskDuoShelf,DeskJointShelf,DeskGroupProgress,DeskGroupPanel,DeskBackplane,DeskJackPanel,DeskSignalPanel,DeskCalibrationPanel,DeskFrontGrid,DeskRangePanel,DeskRecordPanel,DeskBufferTonePanel,DeskAperturePanel,DeskCyclePanel,DeskAnalogPanel,DeskSegmentPlanner,DeskStreamPlanner,DeskLivePanel,DeskDevicePresentation,DeskFeedReader,DeskFeedWorkspace,DeskClockPanel,DeskHeldPlanView,DeskTriggerPanel,DeskTriggerJackPanel,DeskTransferWorkspace,AnalysisControls,AnalysisPlot,Inspector,SD200Controls,SD200AnalogControls,SD200BNCPanel,SD200WindowPreview,SD200StreamMap,SD200SavedWindowsView,SD200CalibrationCard,Theme,TimePlot,Workspace,LogicControls,LogicEvents,LogicPlot,SignalControls,SignalPlot,SignalReadouts,TimingPlot,MeterControls,MeterPlot,MeterTable,AudioControls,AudioPlot,AudioTable,Guide,GuideView}.swift)
appSources+=(ScopeDesk/App/{PlotTrackpad,RadioControls,RFPlot,RFTimePlot,VectorPlot,RadioTable}.swift)
appSources+=(ScopeDesk/App/{DeskLiveReference,DeskRecordHistory,DeskRecordProgress,DeskScopeGroup,DeskScopeStrip,DeskScopeTimeline,DeskScopePlot,DeskScopeStream}.swift)
# The full model already includes Analysis/*.swift via core. Small offline
# SD200 binaries also need the shared ADC pair fitter and the FFT it uses.
sd200+=(ScopeDesk/Analysis/{Measurements,Spectrum,InterleaveDSP,QuadInterleave,LiveInterleave,BufferInterleave,RollingInterleave}.swift)
