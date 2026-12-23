# Shared only by the native offline protocol and UI tests. The SwiftUI
# build already includes the discovery and chassis files.
testNativeFlags=(-D PXIE_NATIVE_DESK -D PXIE_TOPAZ_CLIENT -D PXIE_TOPAZ_A -D PXIE_TOPAZ_B
       -D PXIE_SURVEY -D PXIE_TOMIC -D PXIE_FIFO -D PXIE_RESPONSE
       -D PXIE_DMA_MAP -D PXIE_DMA_LINK -D PXIE_DMA_WIDE -D PXIE_DMA_STAMP)
testNativeSources=(Host/ExtensionRequest.swift Host/Firmware.swift Host/TopazClient.swift Host/Trigger/LaunchExchange.swift Host/Trigger/TriggerPath.swift
      Host/Trigger/TriggerBarrier.swift Host/Trigger/JointBarrier.swift Host/ReadOnlyFeed.swift Host/DMA/RingReader.swift Host/DMA/RollingReader.swift Host/DMA/DuoReader.swift Host/NativePrepare.swift
      Host/DMA/FifoSnapshot.swift Host/Analog/OffsetResponse.swift Host/DirectCapture.swift Host/DepthRequest.swift ScopeDesk/Native/{SD200Native,ClockSession}.swift)
