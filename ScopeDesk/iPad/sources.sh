# Shared by the iPad app build and its offline integration tests.
SCOPEDESK_IPAD=1 source "$(dirname "${BASH_SOURCE[0]}")/../swift.sh"
source ScopeDesk/Native/client-sources.sh
ipadOut="$out"
# Share the verified AB client and archive types. The Mac-only multi-module
# console, group acquisition and deskew editors are outside this target.
ipadModels=()
for sourceFile in "${modelSources[@]}"; do
    case "$sourceFile" in
        ScopeDesk/App/DeskFleet*.swift|ScopeDesk/App/FleetBuffer.swift|ScopeDesk/App/FleetJoint.swift|\
        ScopeDesk/App/FleetPhase.swift|ScopeDesk/App/FleetDeskew.swift|ScopeDesk/App/ModuleCapture.swift) continue ;;
    esac
    ipadModels+=("$sourceFile")
done
miniModels=("${ipadModels[@]}")
ipadModels+=("${clientSources[@]}")
ipadViews=(ScopeDesk/Assets/Pulse.swift ScopeDesk/App/{DeskDevicePresentation,DeskFeedReader,Theme,TimePlot,AnalysisPlot,AudioPlot,LogicPlot,SignalPlot,TimingPlot,MeterPlot,RFPlot,RFTimePlot,VectorPlot}.swift)
ipadViews+=(ScopeDesk/App/{AnalysisControls,AudioControls,LogicControls,SignalControls,MeterControls,RadioControls,LogicEvents,SignalReadouts,MeterTable,AudioTable,RadioTable}.swift)
ipadFlags=("${clientFlags[@]}" -I ScopeDesk/iPad/IOKit -swift-version 5)
