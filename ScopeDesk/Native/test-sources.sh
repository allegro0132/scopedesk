# Shared only by the native offline protocol and UI tests. The SwiftUI
# build already includes the discovery and chassis files.
testNativeFlags=(-D PXIE_NATIVE_DESK -D PXIE_TOPAZ_CLIENT -D PXIE_TOPAZ_A -D PXIE_TOPAZ_B
       -D PXIE_SURVEY -D PXIE_TOMIC -D PXIE_FIFO -D PXIE_RESPONSE
       -D PXIE_DMA_MAP -D PXIE_DMA_LINK -D PXIE_DMA_WIDE -D PXIE_DMA_STAMP)
testNativeSources=(Firmware.swift TopazClient.swift LaunchExchange.swift TriggerPath.swift
      TriggerBarrier.swift JointBarrier.swift ReadOnlyFeed.swift RingReader.swift DuoReader.swift NativePrepare.swift
      FifoSnapshot.swift OffsetResponse.swift DirectCapture.swift DepthRequest.swift ScopeDesk/Native/SD200Native.swift)
