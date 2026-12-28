source ScopeDesk/Native/client-sources.sh
testNativeFlags=("${clientFlags[@]}")
testNativeSources=(Host/FleetNative.swift Host/FleetInspection.swift Host/Trigger/JointGroup.swift Host/ExtensionRequest.swift "${clientSources[@]}")
