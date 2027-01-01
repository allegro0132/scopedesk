source ScopeDesk/Native/client-sources.sh
testNativeFlags=("${clientFlags[@]}")
testNativeSources=(Host/FleetNative.swift Host/FleetInspection.swift Host/LiveReferenceHost.swift Host/LiveBusHost.swift Host/RecordGroupHost.swift Host/LivePhase.swift Host/ClockExchange.swift Host/ClockDetector.swift Host/LivePilot.swift Host/NativeBoardCalibration.swift Host/Trigger/JointGroup.swift Host/ExtensionRequest.swift "${clientSources[@]}")
