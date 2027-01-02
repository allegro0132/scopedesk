#pragma once

// The current full probe uses the receive-only PXI reference. Preserve
// the internal reference for historical diagnostic configurations.
enum {
#if defined(PXIE_DMA_STAMP) || defined(PXIE_TEST_BACKPLANE)
    PXIeSharedClock = 1,
#else
    PXIeSharedClock = 0,
#endif
    PXIeClockControl = PXIeSharedClock ? 0x10df : 0xff
};

// Fixed-size scalar interface with read-only waveform cache pages. Clients cannot supply firmware, offsets,
// command bytes, device addresses or memory descriptors.
enum {
    PXIeTopazQuery = 0,
    PXIeTopazConfigure = 1,
    PXIeTopazRecheck = 2,
    PXIeTopazSurvey = 3,
    PXIeTomicStart = 4,
    PXIeTomicAlign = 5,
    // The 96 native words stay in the driver. These read-only selectors
    // return metadata and three immutable blocks of 32 words per record.
    PXIePatternMeta = 6,
    PXIePatternFirst = 7,
    PXIePreviewMeta = 10,
    PXIePreviewFirst = 11,
    PXIePreviewCapture = 14,
    PXIeResponseStart = 15,
    PXIeResponseQuery = 16,
    PXIeResponseMeta = 17,
    PXIeResponseFirst = 18,
    PXIeResponseLast = 20,
    PXIeMapStart = 21,
    PXIeMapQuery = 22,
    PXIeLinkStart = 23,
    PXIeLinkQuery = 24,
    PXIeStampStart = 25,
    PXIeStampQuery = 26,
    PXIeStampDetails = 27,
    // Selectors 28 and 29 belonged to the retired cold recovery protocol.
    PXIeStampTrace = 30,
    // 31 was a controller-only experiment. A timed capture includes DMA.
    PXIeRecordQuery = 32,
    PXIeRecordTrace = 33,
    PXIeRecordScalars = 16,
    // One fixed two-record arm. A selector can only identify a slot, never
    // a caller-supplied device address, length, direction or host buffer.
    // Fixed by the driver build. No client-controlled ADC mode switch.
#if defined(PXIE_TOMIC) && !defined(PXIE_DMA_STAMP)
    PXIeADCMode = 0, // retain legacy alignment for tools without timed capture
#else
    PXIeADCMode = 4, // two independent A/C inputs, two cores each
#endif
    PXIeAlignFrames = PXIeADCMode == 4 ? 9 : 7,
    PXIeAlignFixedWrites = PXIeADCMode == 4 ? 26 : 22,
    PXIeRecordNormalADC = 1,
    PXIeRecordWaitReference = 0,
    PXIeRecordRouteWrites = PXIeRecordWaitReference ? 3 : 0,
    PXIeRecordTimeFactor = 8,
    PXIeRecordDivisor = 1,
    // 0 for baseline, 1/2 for the corresponding fixed channel + 1.
    PXIeRecordBias = 0,
    PXIeRecordBiasProof = PXIeRecordBias ? (PXIeRecordBias | 12) : 0,
    PXIeRecordBiasWrites = PXIeRecordBias ? 14 : 0,
    PXIeRecordBiasMinReads = PXIeRecordBias ? 12 : 0,
    PXIeRecordBiasWait = PXIeRecordBias ? 60000 : 0,
    PXIeRecordSegments = 2,
    PXIeRecordStride = 262144,
    PXIeRecordPoints = 2048,
    PXIeEventHasTDC = !PXIeRecordWaitReference,
    PXIeEventTagMask = PXIeEventHasTDC ? 0xbc : 0x9c,
    PXIeEventWordCount = (4 + PXIeEventHasTDC) * PXIeRecordSegments,
    PXIeEventCapacity = 5 * PXIeRecordSegments + 1,
    PXIeEventBytes = 8 * PXIeEventCapacity,
    PXIeEventExtent = 256,
    PXIeWaveSelectorStride = 256,
    PXIeShotStride = PXIeWaveSelectorStride * PXIeRecordSegments,
    PXIeShotCount = 2,
    PXIeWaveStart = 34,
    PXIeWaveQuery = 35,
    PXIeWaveDetails = 36,
    PXIeWaveFirst = 64,
    PXIeWaveLast = 193,
    PXIeWaveBytes = 16640,
    PXIeWaveBufferBytes = 65536,
    PXIeWaveSeekBytes = PXIeRecordDivisor == 1 && !PXIeRecordWaitReference ? 1920 : 0,
    PXIeWaveScalars = 16,
    // 45 was the v29 post-stop transfer. It cannot start a new request.
    PXIeEventsQuery = 46,
    PXIeEventsDetails = 47,
    PXIeEventsTrace = 48,
    PXIeTimedStart = 49,
    PXIeRecordProgress = 50,
    PXIeLiveStart = 51,
    PXIeLiveTrace = 52,
    PXIeLiveTiming = 53,
    PXIeLiveProgress = 54,
    PXIeLiveDivisor = 250,
    PXIeLiveNormalADC = 1,
    PXIeLiveCredits = 55,
    PXIeLiveCursor = 56,
    PXIeLiveGrants = 2,
    PXIeLivePasses = 2,
    PXIeLiveSamples = 3,
    // The next selector range is a bounded, uninterrupted stream read.
    PXIeStreamRun = 1024,
    PXIeStreamMeta = 1025,
    PXIeStreamTrace = 1026,
    PXIeStreamQuery = 1027,
    PXIeStreamPageCheck = 1028,
    PXIeStreamTailCheck = 1029,
    PXIeListenStart = 1030,
    PXIeListenStatus = 1031,
    PXIeListenMeta = 1032,
    PXIeListenTrace = 1033,
    PXIeCrossReceive = 1034,
    PXIeCrossExport = 1035,
    PXIeCrossPath = 1036,
    PXIeCrossMeta = 1037,
    PXIeCrossTrace = 1038,
    PXIeCrossTimes = 1039,
    PXIeDeferredStart = 1040,
    PXIeCrossTimedReceive = 1041,
    PXIeCrossEventLink = 1042,
    PXIeCrossEventDetails = 1043,
    PXIeCrossEventTrace = 1044,
    PXIeCrossWaitReceive = 1045,
    PXIeCrossTimedExport = 1046,
    PXIeCrossWaveBank = 0x40000,
    // Two fixed full-rate board slots. Only the central 2048 groups of
    // each are returned. These parameters never come from the user client.
    PXIeCrossDivisor = 1,
    PXIeCrossStride = 268435456,
    PXIeCrossPreTicks = 160000,
    PXIeCrossPostTicks = 170001,
    PXIeCrossSeekShift = 9,
    PXIeStreamFirst = 1280,
    PXIeStreamBlocks = 264,
    PXIeStreamStride = 16777216,
    PXIeStreamBias = 0,
    PXIeStreamBiasProof = PXIeStreamBias ? (PXIeStreamBias | 12) : 0,
    PXIeStreamBiasWrites = PXIeStreamBias ? 14 : 0,
    PXIeStreamBiasMinReads = PXIeStreamBias ? 12 : 0,
    PXIeStreamBlockBytes = 30720,
    PXIeStreamOverlap = 256,
    PXIeStreamWindowBytes = PXIeStreamBlockBytes+PXIeStreamOverlap,
    // NI k730 supplies 61,696 bytes for 7,680 groups, including the
    // same 256-byte overlap. Both physical formats fit in one mapping.
    PXIeDoubleBlockBytes = 2*PXIeStreamBlockBytes,
    PXIeDoubleWindowBytes = PXIeDoubleBlockBytes+PXIeStreamOverlap,
    PXIeDoubleHeadBytes = PXIeWaveBufferBytes-2048,
    PXIeDoubleLagUS = 1500000,
    PXIeDoubleAPI = 0x51600107u,
    // NI 26.8 dual-input large read. One fixed, contiguous DMA segment.
    PXIeBulkAPI = 0x51600114u,
    PXIeBulkUnits = 16,
    PXIeBulkBlockBytes = PXIeBulkUnits*PXIeStreamBlockBytes,
    PXIeBulkWindowBytes = PXIeBulkBlockBytes+PXIeStreamOverlap,
    PXIeBulkBufferBytes = 524288,
    PXIeBulkHeadBytes = PXIeBulkBufferBytes-2048,
    PXIeBulk80Count = 163, PXIeBulk100Count = 204,
    PXIeBulk125Count = 255, PXIeBulk200Count = 407,
    PXIeBulkMaxCount = PXIeBulk200Count,
    // Four-second fast sweep. One 2 MiB mapping, one finite grant and
    // a fixed 2 KiB terminal link. No sizes are supplied by the client.
    PXIeLargeAPI = 0x51600118u,
    PXIeLargeUnits = 64,
    PXIeLargeBlockBytes = PXIeLargeUnits*PXIeStreamBlockBytes,
    PXIeLargeWindowBytes = PXIeLargeBlockBytes+PXIeStreamOverlap,
    PXIeLargeBufferBytes = 2097152,
    PXIeLargeHeadBytes = PXIeLargeBufferBytes-2048,
    // Engine 1 only. A fixed 256-block credit in an 8 MiB mapping.
    // Four CPU slots keep the DMA pages private to the driver.
    PXIeEightAPI = 0x5160011au,
    PXIeEightUnits = 256,
    PXIeEightBlockBytes = PXIeEightUnits*PXIeStreamBlockBytes,
    PXIeEightWindowBytes = PXIeEightBlockBytes+PXIeStreamOverlap,
    PXIeEightBufferBytes = 8388608,
    PXIeEightHeadBytes = PXIeEightBufferBytes-2048,
    PXIeStreamSelectorStride = 512,
    PXIeStreamLast = PXIeWaveFirst+PXIeStreamWindowBytes/128-1,
    PXIeStreamDivisor = 1250,
    PXIeStreamNormalADC = 1,
    PXIeStreamDeadlineUS = 1300000,
    PXIeStreamStartupPolls = 128,
    PXIeStreamMaxPolls = PXIeStreamStartupPolls+PXIeStreamBlocks+1,
    PXIeStreamMaxReads = 3072,
    PXIeStreamMaxWrites = 1872,
    PXIeStreamPageFirst = 320,
    PXIeStreamPageBytes = 3840,
    PXIeStreamPageCount = (PXIeStreamWindowBytes+PXIeStreamPageBytes-1)/PXIeStreamPageBytes,
    PXIeStreamPageScalars = 4,
    PXIeStreamGuard = 4096,
    // No user-supplied control values. Each immutable response is at most
    // one structure page or 16 scalars and is bound to the registry ID.
    PXIeTrimStart = 0x3d00a,
    PXIeTrimQuery,
    PXIeAnalogStart = 0x3d010,
    PXIeAnalogQuery,
    PXIeAnalogPage,
    PXIeEdgeStart,
    PXIeEdgeQuery,
    PXIeEdgeTrace,
    PXIeEdgeDMABegin,
    PXIeEdgeEventLink,
    PXIeEdgeEventDetails,
    PXIeEdgeEventTrace,
    PXIeSenseStart = 0x3d020,
    PXIeSenseQuery,
    PXIeSenseWords = 16,
    PXIeSenseSamples = 6,
    PXIeSenseSpacingUS = 2000,
    PXIeSenseLimitUS = 24000,
    PXIeEdgeWaveBank = 0x50000,
    PXIeAnalogBytes = 7 * 96 * 4,
    PXIeEdgeCheckpoints = 10,
    PXIeEdgeTraceWords = 4 * PXIeEdgeCheckpoints + 5,
    PXIeEdgeBytes = PXIeEdgeTraceWords * 8,
    PXIeCalibrationStart = 0x3d000,
    PXIeCalibrationQuery,
    PXIeCalibrationFirst,
    PXIeCalibrationPages = 8,
    PXIeCalibrationBytes = 3584,
    PXIeCalibrationScalars = 16,
    PXIeCalibrationHistory = 0x3d00c,
    PXIeCalibrationHistoryScalars = 16,
    PXIeDepthBatch = 0x3e000,
    PXIeDepthReceipt,
    PXIeDepthMemory = 0x5160f004u,
    PXIeDepthPre = 1280000,
    PXIeDepthPost = 1359936,
    PXIeDepthCount = 688,
    PXIeDepthPerBatch = 16,
    PXIeDepthBatches = PXIeDepthCount/PXIeDepthPerBatch,
    PXIeDepthFrameBytes = 320+PXIeStreamWindowBytes,
    PXIeDepthMemoryBytes = 524288,
    // One connection, one internal analog reference pair, no external inputs.
    PXIeFullBegin = 0x3e010,
    PXIeFullPage,
    PXIeFullCommit,
    PXIeFullMemory = 0x5160f005u,
    PXIeFullBytes = 500864,
    PXIeBufferTraceTag = 0x42544631, PXIeBufferTraceSlots = 16,
    PXIeFullBatches = 106,
    PXIeFullReceived = 1,
    PXIeFullCommitted = 2,
    // Pair number, last committed reference and initial completed count.
    PXIeFullPasses = 4,
    PXIeFullInitial = 16 + PXIeEdgeTraceWords + 3 * 16 + 3,
    // Fixed A0 internal rising reference on A. B listens on the backplane.
    // Only CPU tickets are writable. Data remains read-only.
    PXIeJointBegin = 0x3e020,
    PXIeJointPage,
    PXIeJointCommit,
    // A separate selector family binds four records to one comparator arm.
    PXIeJointBurstBegin,
    PXIeJointBurstPage,
    PXIeJointBurstCommit,
    PXIeJointBurstWords = 160,
    // Use a separate family. 0x5160f204 is an input expiry with a 25% pre-trigger.
    PXIeJointBurstMarker = 0x5160b404u,
    // Four fixed-bias analog references. Distinct tags fence the two
    // cards from both the two-slot input and the internal step test.
    PXIeJointFourBegin = 0x3e026,
    PXIeJointFourPage,
    PXIeJointFourCommit,
    PXIeJointFourTag = 0x516151u,
    PXIeJointFourMarker = 0x5160b410u,
    PXIeJointFourExpired = 0x5160b411u,
    PXIeJointFourWords = 160,
    // One stepped comparator arm on A, digital listener on B. No
    // caller-defined count, offset, output line or DMA address.
    PXIeJointEightBegin = 0x3e029,
    PXIeJointEightPage,
    PXIeJointEightCommit,
    PXIeJointSixteenBegin,
    PXIeJointSixteenPage,
    PXIeJointSixteenCommit,
    PXIeJointEightWords = 228,
    PXIeJointSixteenWords = 364,
    PXIeJointEightMarker = 0x5160b408u,
    PXIeJointSixteenMarker = 0x5160b420u,
    // Fixed offsets on both cards, independent of internal step commands.
    PXIeJointInputEightBegin = 0x3e060,
    PXIeJointInputEightPage, PXIeJointInputEightCommit,
    PXIeJointInputSixteenBegin, PXIeJointInputSixteenPage, PXIeJointInputSixteenCommit,
    PXIeJointInputEightTag = 0x516171u,
    PXIeJointInputSixteenTag = 0x516191u,
    PXIeJointInputEightMarker = 0x5160b470u,
    PXIeJointInputEightExpired = 0x5160b471u,
    PXIeJointInputSixteenMarker = 0x5160b480u,
    PXIeJointInputSixteenExpired = 0x5160b481u,
    PXIeJointInputEightWords = 192,
    PXIeJointInputSixteenWords = 248,
    PXIeJointControlMemory = 0x5160f006u,
    PXIeJointWords = 144,
    // Fixed-bias receiver. The existing immutable 500864-byte view is
    // shared with the full-rate reader. No new mapping or address input.
    PXIeInputBegin = 0x3e030,
    PXIeInputPage,
    PXIeInputCommit,
    PXIeInputQuery,
    PXIeInputWords = 64,
    // A separate opt-in ordinal occupies the high 16 bits of an input request.
    // Marker bits 4..6 record 1..4. Bit 7 authorizes a new independent wait.
    PXIeInputArmBase = 0xa5e0,
    PXIeInputSeriesBase = 0xa5f0,
    PXIeInputSeriesTag = 0x08000000,
    // The original series carried two records. Other depths require
    // both this protocol and a lease for the same completed depth.
    PXIeInputSeriesDepthAPI = 0x51600106u,
    // Two fixed, single-use observation windows. No raw duration or
    // polling interval is accepted from the client.
    PXIeInputWindowAPI = 0x51600108u,
    PXIeInputLongHoldAPI = 0x51600109u,
    PXIeJointWindowAPI = 0x5160010bu,
    PXIeJointWindowUnit = 0x020000,
    PXIeInputWindowBase = 0xa6a0,
    PXIeInputWindowTag = 0x02000000,
    PXIeInputDefaultUS = 40000,
    PXIeInputMediumUS = 100000,
    PXIeInputLongUS = 200000,
    PXIeInputArmLimit = 4,
    PXIeInputRenewable = 0x80,
    PXIeInputMarker = 0x5160f103u,
    PXIeInputExpired = 0x5160f104u,
    PXIeFourMarker = 0x5160f10au,
    PXIeFourExpired = 0x5160f10bu,
    PXIeEightMarker = 0x5160f10cu,
    PXIeEightExpired = 0x5160f10du,
    PXIeSingleMarker = 0x5160f10eu,
    PXIeSingleExpired = 0x5160f10fu,
    // v196. Bits 32..35 are a selector for the fixed-input arm.
    // Encoding the count 16 literally would alias holdoff code one.
    // The new marker family keeps the origin and wait fields intact.
    PXIeSixteenRequest = 12,
    PXIeSixteenMarker = 0x5160e101u,
    PXIeSixteenExpired = 0x5160e102u,
    // Internal FrequencyOut into the reference selector, no output route.
    PXIeTickStart = 0x3e040,
    PXIeTickQuery,
    PXIeTickDMA,
    PXIeTickDetails,
    PXIeTickEvents,
    // One fixed alternate input to the same one-shot receiver.
    // Opening either start permanently consumes both on this binding.
    PXIeToneStart = 0x3e045,
    PXIeToneMarker = 0x5160b430u,
    PXIeToneExpired = 0x5160b431u,
    PXIeReceiverFrequency = 36,
    PXIeReceiverTone = 51,
    PXIeTickMarker = 0x5160f105u,
    PXIeTickExpired = 0x5160f106u,
    PXIeTickQuietUS = 1000,
    PXIeTickActiveUS = 16000,
    PXIeTickPollUS = 250,
    PXIeTickNominalPeriod = 156250,
    // One PXI_Trig0 start. Engine 1 and 2 both stay idle.
    PXIeLaunchBegin = 0x3e046,
    PXIeLaunchQuery, PXIeLaunchTimes, PXIeLaunchStop,
    PXIeLaunchSource = 0x5160b440u, PXIeLaunchListener = 0x5160b441u,
    PXIeLaunchMemory = 0x5160b442u, PXIeLaunchSetupTag = 0x5160b443u,
    PXIeLaunchConfirmTag = 0x5e000000u,
    PXIeLaunchSteps = 5, PXIeLaunchListenSteps = 3,
    PXIeLaunchDeadlineUS = 20000, PXIeLaunchSetupUS = 100000,
    PXIeLaunchSpacingUS = 500, PXIeLaunchMaxPolls = 64,
    // Two internal reference commands with unchanged calibrated DC presets.
    PXIeComparatorBegin = 0x3e04a,
    PXIeComparatorQuery, PXIeComparatorTimes, PXIeComparatorStop,
    PXIeComparatorMoved = 0x5160b450u, PXIeComparatorQuiet = 0x5160b451u,
    PXIeComparatorSamples = 9, PXIeComparatorSpacingUS = 2000,
    PXIeComparatorLimitUS = 120000, PXIeComparatorTotalUS = 500000,

    PXIeManualBegin = 0x3e050,
    PXIeManualPage,
    PXIeManualCommit,
    PXIeManualQuery,
    PXIeManualMarker = 0x5160f107u,
    // Separate page format for two stopped slots. Each page covers one
    // physical transaction with its own complete link and waveform proof.
    PXIeBufferAPI = 0x51600115u,
    PXIeBufferMarker = 0x5160bc02u,
    PXIeBufferWindows = PXIeDepthCount / PXIeBulkUnits,
    PXIeBufferPerSlot = PXIeBufferWindows + 1,
    PXIeBufferPages = PXIeBufferPerSlot * 2,
    // v288. Stopped two-record Buffer. Each record begins with one short
    // witness, followed by three 8 MiB-backed reads of its measured extent.
    PXIePairBufferAPI = 0x5160011bu,
    PXIePairBufferMarker = 0x5160bc03u,
    PXIePairBufferMemory = 0x5160f009u,
    PXIePairBufferBlock = 7040000,
    PXIePairBufferWindow = PXIePairBufferBlock + PXIeStreamOverlap,
    PXIePairBufferPerSlot = 4,
    PXIePairBufferPages = 2*PXIePairBufferPerSlot,
    PXIePairProofBytes = 128+320,
    // Completed local 4/8/16-slot capture. Page zero holds the witness.
    // 42 large reads and 17 short windows use another 44 pages.
    PXIeSegmentBufferAPI = 0x51600117u,
    PXIeSegmentBufferMarker = 0x5160bc20u,
    PXIeSegmentBufferPerSlot = 45,
    PXIeSegmentBufferFrames = 60,
    // Fixed two-card START diagnostic. A alone drives PXI_Trig0.
    PXIeGateBegin = 0x3e054,
    PXIeGateQuery, PXIeGateSamples, PXIeGateStop, PXIeGateTimes,
    PXIeGateSource = 0x5160b460u, PXIeGateListener = 0x5160b461u,
    PXIeGateMemory = 0x5160b462u,
    PXIeGateSteps = 5, PXIeGateListenSteps = 4,
    PXIeGateSetupUS = 320000, PXIeGateDeadlineUS = 120000,
    // Full-rate local references. These selectors in the high word are
    // disjoint from the legacy pair ordinal. No return step or repeat.
    // Disconnected, four internal comparator crossings in one ARM.
    PXIeBurstRequest = 0x5160b204u,
    PXIeBurstMarker = 0x5160b304u,
    PXIeBurstEightRequest = 0x5160b208u,
    PXIeBurstSixteenRequest = 0x5160b210u,
    PXIeBurstEightMarker = 0x5160b308u,
    PXIeBurstSixteenMarker = 0x5160b310u,
    PXIeBurstCount = 4,
    PXIeBurstObservations = 22,
    PXIeBurstHeader = 126,
    PXIeBurstArmLimitUS = 645000,
    PXIeBurstSetupLimitUS = 850000,
    // One extra segment adds five 30 ms analog settles and a 2 ms
    // observation. This allowance applies only before bus mastering.
    PXIeBurstExtraUS = 180000,
    PXIeBurstTotalUS = 1000000,
    PXIeBurstMaxTicks = 33554432,
    PXIeLocalFourRequest = 0x5160b004u,
    PXIeLocalEightRequest = 0x5160b008u,
    PXIeLocalFourMarker = 0x5160b104u,
    PXIeLocalEightMarker = 0x5160b108u,
    PXIeLocalMultiDeadlineUS = 40000,
    // v197. Local references have no TDC. A new single-arm selector
    // keeps the longer observation separate from fixed comparator input.
    PXIeLocalSixteenRequest = 0x5160b010u,
    PXIeLocalSixteenMarker = 0x5160b110u,
    PXIeLocalSixteenLimitUS = 80000,
    // Upper 24 request bits identify fixed-input joint operation. v165+
    // adds origin 0..3. v178 adds 4 * holdoff (0..4). A alone sets
    // the interval. Both devices verify the selected timing and tags.
    PXIeJointInputTag = 0x5160d1u,
    PXIeJointInputMarker = 0x5160f108u,
    PXIeJointInputExpired = 0x5160f109u,
    PXIeManualWords = 64,
    PXIeManualQuietUS = 1000,
    PXIeManualDeadlineUS = 20000,
    // Private fixed return diagnostics. Never interpret these keys as
    // an arbitrary initial or final offset, or as a trigger source.
    PXIeReturnA = 0x10000 + 2000,
    PXIeReturnB = 0x20000 + 2000,
    PXIeReturnSettleUS = 30000,
    PXIeReturnLatchUS = 500,
    // Dedicated connection-private stream. The first profiles fit in a slot.
    // Distinct one-second request. Requires an explicit output tag, a
    // checked 10 Vpp front and the ordinary single-card stream journal.
    // The rolling reader uses the same read-only CPU slots as finite DMA.
    // No address, width, cursor or arbitrary divisor is supplied by a client.
    PXIeClockAlign = 0x3ed00, PXIeClockAlignTag = 0x414c4700u,
    PXIeRolling4 = 0x3ee00, PXIeRolling20, PXIeRolling80, PXIeRolling125,
    PXIeRolling200, PXIeRolling400, PXIeRolling500, PXIeRolling667,
    PXIeRolling556, PXIeRolling625,
    PXIeRolling250, PXIeRolling278, PXIeRolling526, PXIeRolling588,
    PXIeRolling263, PXIeRolling270, PXIeRolling370,
    // Fixed backplane pulse with strictly serialized DMA. A client
    // cannot select the source, the bus line or an arbitrary rate.
    PXIeRollingPair4=0x3ee20, PXIeRollingPair20, PXIeRollingPair80, PXIeRollingPair200,
    PXIeRollingPair250, PXIeRollingPair278, PXIeRollingPair263, PXIeRollingPair270,
    // Independent, one physical input. The 17 dual-capable rates
    // plus four faster single-input settings. No dual equivalents.
    PXIeRollingCH0=0x3ee40, PXIeRollingCH1=0x3ee60, PXIeSingleLiveProtocol=3,
    PXIeRollingCH0D12=0x3ee80, PXIeRollingCH0D10, PXIeRollingCH0D8, PXIeRollingCH0D9,
    PXIeRollingCH1D12=0x3eea0, PXIeRollingCH1D10, PXIeRollingCH1D8, PXIeRollingCH1D9,
    PXIeRollingPairAPI=0x51600125u, PXIeRollingLeaseUS=250000,
    PXIePFI1One = 0x3ef00, PXIePFI1Tag = 0x50464931u,
    PXIePFI1Passive = 0x3ef01, PXIePFI1PassiveTag = 0x50313058u,
    // A hardware REF sweep is separate from free-running Live and from
    // analog START. Only a fleet driver advertising LiveRefProtocol may arm.
    PXIeLiveRef = 0x3ef10, PXIeLiveRefSelfTest = 0x3ef11,
    // 0x3ef1b...0x3ef1d retired. Keep the file constants for offline replay.
    // Many hardware records per software ARM, streamed while armed. See
    // RecordRing.h. Uses the ticket and both mappings of a passive batch.
    PXIeMultiRecord = 0x3ef1e,
    PXIeDeepSignature = 0x44425031u, PXIeDeepVersion = 1,
    PXIeDeepMinGroups = 1u<<17, PXIeDeepGroups = 1u<<28, PXIeDeepHalfTicks = PXIeDeepGroups/16,
    PXIeDeepPages = (PXIeDeepGroups*8u-PXIeStreamOverlap+PXIeBulkBlockBytes-1)/PXIeBulkBlockBytes,
    PXIeDeepHeaderWords = 48,
    // Rate tag is shared with compact Live requests. Legacy recordings
    // also store the original poll interval.
    PXIeDeepRateTag = 0x52460000u, PXIeDeepPollUS = 8000,
    // Free pretrigger position in 1/1000 of the record. The upper half of
    // the optional fourth word is this tag, the position in bits 21-12 and
    // the divider in bits 11-0. 25, 50 and 75% keep their old spelling.
    PXIeFreePositionProtocol = 1, PXIeFreePositionTag = 0x58000000u,
    PXIeFreePosition = 4, PXIeDeepEdgeTicks = 256,
    // Topaz two-input allocator: 64 samples per input plus 448 words
    // shared between the two inputs. Leave room for alignment at START
    // and the final, potentially padded lines at STOP.
    PXIeRecordLeadGuard = 160, PXIeRecordTrailGuard = 128,
    PXIeRecordGuard = PXIeRecordLeadGuard+PXIeRecordTrailGuard,
    PXIeRecordMaxPoints = 2*PXIeDeepGroups-PXIeRecordGuard,
    // Exactly two guarded 1 GiB slots in the two-input 2 GiB memory.
    PXIeRecordPairPoints = PXIeDeepGroups-PXIeRecordGuard,
    PXIeClockInput = 0x3ef12, PXIeClockInputTag = 0x434c4b00u,
    PXIeBoardTemperature = 0x3ef13, PXIeTemperatureTag = 0x54454d50u,
    PXIePanelOutput = 0x3ef14, PXIePanelOutputTag = 0x4f555400u,
    PXIePanelVersion = 2, PXIePanelWords = 15,
    PXIeADCMap = 0x3ef16, PXIeADCMapTag = 0x4d415031u, PXIeADCMapVersion = 1,
    PXIeADCMapSteps = 16, PXIeADCMapWords = 32, PXIeADCMapFrames = 4,
    PXIeADCMapBytes = 32*8 + 4*(96+4)*4,
    PXIeADCToneBurst = 0x3ef17, PXIeADCTonePage = 0x3ef18,
    PXIeLivePhase = 0x3ef19, PXIeLivePhaseVersion = 1,
    PXIeSyncPulse = 0x3ef1a, PXIeSyncPulseVersion = 11, PXIeSyncPulseTag = 0x53430000u,
    PXIeSyncPulseTx = 0x53440000u, PXIeSyncPulseRx = 0x53450000u,
    PXIeACBurstTag = 0x41435431u, PXIeACBurstVersion = 1,
    PXIeACBurstPages = 128, PXIeACBurstWords = 20, PXIeACPageWords = 7,
    PXIeADCTone = 0x3ef15, PXIeToneTag = 0x544f4e45u, PXIeToneVersion = 1,
    PXIeToneFrames = 8, PXIeToneWords = 16, PXIeToneBytes = 8 * (96 + 4) * 4,
    PXIePanelSquare = 1, PXIePanelReference = 2, PXIePanelOutputUS = 4000000,
    // v16 settles the initial bias before ARM for a single wide diagnostic.
    // v17 reserves time for both tails and the second prefill on a
    // divided pair. The v16 receipt layout is unchanged.
    PXIeLiveRefVersion = 17, PXIeLiveRefWords = 32, PXIeLiveRefPairWords = 40,
    // Per sealed slot, two 16-bit inputs and the usual
    // alignment allowance. The fixed 512 KiB descriptor stays unchanged.
    PXIeLiveRefMediumBytes = 16384*4+PXIeStreamOverlap,
    PXIeLiveRefLongBytes = 65536*4+PXIeStreamOverlap,
    PXIeLiveRefControlMemory = 0x5160f00au,
    PXIeLiveRefDataMemory = 0x5160f00bu,
    PXIeRecordRingMemory = 0x5160f00cu,
    PXIeLiveRefHoldUS = 4000000, PXIeLiveRefPeriodUS = 6250,
    PXIeLiveRefStrideLimit = 152,
    PXIeLiveRefTile = 2048, PXIeLiveRefLimit = 16,
    PXIeLiveRefSignature = 0x52454631u,
    PXIeRingFour = 0x3f000,
    PXIeRingTen,
    PXIeRingThirty,
    PXIeRingCommit,
    PXIeRingEight,
    PXIeRingSixty,
    PXIeRingSixteen,
    PXIeRing120,
    PXIeRingForty,
    PXIeRing300,
    PXIeRingDuoEight,
    // Keep earlier selectors stable. All three new requests divide by 500.
    PXIeRingOne, PXIeRingTwo, PXIeRingTwelve,
    // Both cards must use the same slow rate and window count. Each
    // selector keeps the first-round barrier and alternating DMA grants.
    PXIeRingDuoSixteen, PXIeRingDuoForty, PXIeRingDuoSixty,
    PXIeRingDuo120, PXIeRingDuo300,
    // v166 uses the existing 1 µs stream geometry with paired turns.
    PXIeRingDuoFour, PXIeRingDuoTen, PXIeRingDuoThirty,
    // 200 kgroup/s, one or two independent recorders. Do not renumber v166.
    PXIeRingTwenty, PXIeRing150, PXIeRingDuoTwenty, PXIeRingDuo150,
    // Single recorder only. Keep all prior selectors unchanged.
    PXIeRingThree, PXIeRingEighteen,
    PXIeRingFortyFive,
    PXIeRing180, PXIeRing900,
    // Isolated two-input timing check. Do not reinterpret past 400 ns runs.
    PXIeRingClockFive,
    // One isolated sweep, four front-end points per rate. The window
    // counts are distinct from every ordinary single or paired stream.
    PXIeRingClockSix, PXIeRingClockNine, PXIeRingClockFifteen,
    // Concurrent writers. Only one reader receives a DMA ticket at a time.
    PXIeRingDuoFortyFive, PXIeRingDuo180, PXIeRingDuo900,
    // A single PXI_Trig0 start, before the alternating read grants.
    PXIeRingDuoStartTwenty,
    // Isolated single-board run. Upper request word is a fixed stimulus,
    // never a trigger DAC value, address, position or route.
    PXIeRingStepForty,
    // Wait on the comparator without programming a bias excursion.
    PXIeRingWaitForty,
    // Keep the wait and the stimulus separate at the faster time base.
    PXIeRingWaitTwenty,
    // Paired passive START. Only a calibrated 1 V, 20 MHz selector
    // is accepted. The service supplies the role from its PCI binding.
    PXIeRingDuoGateTwenty,
    // D6250 only. Long shared START requires the exact profile in
    // the request, both launch receipts and final commit.
    PXIeRingDuoStart150, PXIeRingDuoStart900,
    PXIeRingDuoGate150, PXIeRingDuoGate900,
    // Isolated 1 Vpp paired comparator stimulus. A single, dedicated
    // command ensures a passive wait can never move an input DAC.
    PXIeRingDuoStepTwenty,
    // Isolated 1 s at D500. Fixed window size and front end, no previous round.
    PXIeRingDoubleOne,
    // Wall-clock target in decimal MB/s, never a byte count from a client.
    PXIeRingBulk80, PXIeRingBulk100, PXIeRingBulk125, PXIeRingBulk200,
    // Fixed four-second bulk profiles. Counts include repeated turn witnesses.
    PXIeRingTurn80, PXIeRingTurn100, PXIeRingTurn125, PXIeRingTurn200,
    PXIeRingLarge250, PXIeRingLarge333, PXIeRingLarge400, PXIeRingLarge500,
    PXIeRingEight200, PXIeRingEight400, PXIeRingEight500,
    // D15. One second of two-input data with two rollover checks.
    PXIeRingEight667,
    PXIeRingLast=PXIeRingEight667,
    PXIeDuoStepAPI=0x516000dcu,
    PXIeDuoStepBase=0x2000u,
    PXIeDuoStepA=0x5160bc00u, PXIeDuoStepB=0x5160bd00u,
    PXIeDuoStepRequest=0x4c5a0000u,
    PXIeDuoLongAPI=0x516000d1u,
    PXIeDuoFrontAPI=0x516000d2u,
    PXIeDuoRelativeAPI=0x516000d3u,
    PXIeDuoHeldAPI=0x516000d4u,
    PXIeDuoLoadAPI=0x516000d5u,
    PXIeRingGateSource=0x5160ba00u, PXIeRingGateListener=0x5160bb00u,
    PXIeRingGateAPI=0x516000d0u,
    PXIeRingPulseSetupAPI=0x516000e7u, PXIeRingPulseSetupTag=0x51a00000u,
    PXIeRingAnalogSetupAPI=0x516000e9u, PXIeRingAnalogSetupTag=0x51b00000u,
    PXIeRingGatePolls=20, PXIeRingGateSpacingUS=2000,
    PXIeRingWaitBase=0x5160b600u,
    PXIeRingWaitQuiet=21, PXIeRingWaitMaximum=31,
    PXIeRingStepBase=0x5160b500u,
    PXIeClockSixCount=782, PXIeClockNineCount=586, PXIeClockFifteenCount=391,
    PXIeClockSweepRounds=12,
    PXIeRingClockCount=3256, PXIeRingClockRounds=4,
    PXIeRingOneCount = 652, PXIeRingTwoCount = 1303,
    PXIeDoubleCount = PXIeRingOneCount/2,
    PXIeRingRounds = 16,
    PXIeRingStride = 268435456,
    PXIeRingFourCount = 1042,
    PXIeRingTenCount = 2605,
    PXIeRingMaxCount = 7813,
    PXIeRingDeadlineUS = 32000000,
    PXIeRingMaxReads = 50000,
    PXIeRingMaxWrites = 25000,
    PXIeStreamProgress = 57,
    PXIeProgressPerSlot = 3,
    PXIeProgressCount = PXIeRecordSegments * PXIeProgressPerSlot,
    PXIeRecoveryScalars = 7,
    PXIeJointSeriesAPI = 0x5160010eu,
    PXIeJointRearmAPI = 0x5160010fu,
    PXIeJointSeekAPI = 0x51600110u,
    PXIeJointSeriesTag = 0x5160a500u,
    // Explicit clock calibration with the A card's probe-compensation source.
    // These are a wire tag and a closed-gate receipt, never a BAR offset.
    PXIePulseSeriesTag = 0x5160a600u, PXIePulseClosed = 0x50464931u,
    PXIePulseSpacingGroups = 2500000, PXIePulseSettleUS = 4000, PXIePulseMaxUS = 60000,
    PXIeJointSeriesLimit = 4, PXIeClockSeriesLimit = 7,
    PXIeRingPulseConfirmAPI = 0x51600111u,
    PXIeRingPulseConfirmBase = 0x60000000u,
    PXIeDuoRepeatAPI = 0x51600112u,
    PXIeDuoRepeatLimit = 4,
    PXIeDuoReadyAPI = 0x51600113u,
    PXIeTurnAPI = 0x51600116u,
    PXIeFastAPI = 0x5160011cu,
    PXIeSetupBudgetAPI = 0x5160011du,
    PXIePFI1API = 0x5160011eu,
    PXIePFI1PassiveAPI = 0x5160011fu,
    PXIeRollingAPI = 0x51600120u,
    PXIeApertureAPI = 0x51600121u,
    PXIeWidePilotAPI = 0x51600122u, PXIeWidePilotFront = 0x83e8u,
    PXIeFineRollingAPI = 0x51600123u,
    PXIeExtendedRollingAPI = 0x51600127u,
    PXIeRollingRearmAPI = 0x51600128u,
    PXIeIntermediateRollingAPI = 0x5160012au,
    PXIePilotReturnAPI = 0x5160012au,
    PXIePulseClockAPI = 0x5160012bu,
    PXIeHandoffAPI = 0x5160012cu,
    PXIeStampAPI = 0x51600130,
    PXIePFI1Continuous = 0x50464943,
    // Stable lifecycle selectors. Never use these for acquisition or register access.
    PXIeReserveUpgrade = 0x55470001,
    PXIeReleaseUpgrade = 0x55470002,
    PXIeReserveReset = 0x55470003,
    PXIeReleaseReset = 0x55470004,
    PXIeShortChoiceAPI = 0x516000f4,
    PXIeWideAPI = 0x5160000c,
    PXIeLinkAPI = 0x5160000b,
    PXIeMapAPI = 0x5160000a,
    PXIeResponseAPI = 0x51600009,
    PXIeFifoAPI = 0x51600008,
    PXIeTomicAPI = 0x51600006,
    PXIeTopazAPI = 0x51600002,
    PXIeSurveyAPI = 0x51600004,
    PXIeTopazStage = 0,
    PXIeTopazFailure,
    PXIeTopazWords,
    PXIeTopazDrains,
    PXIeTopazCommand,
    PXIeTopazBefore,
    PXIeTopazAfter,
    PXIeTopazStatus,
    PXIeTopazOhio,
    PXIeTopazInfo14,
    PXIeTopazInfo18,
    PXIeTopazRestored,
    PXIeTopazElapsedUS,
    PXIeTopazFinalStatus,
    PXIeTopazCount,
    PXIeCheckVerdict = 0,
    PXIeCheckStatus,
    PXIeCheckSignature,
    PXIeCheckRestored,
    PXIeCheckSequence,
    PXIeCheckCount,
    PXIeSurveyResult = 0,
    PXIeSurveyStatus,
    PXIeSurveyOhio,
    PXIeSurveyWindow,
    PXIeSurveyPage,
    PXIeSurveyRouting,
    PXIeSurveySPI,
    PXIeSurveyCommand,
    PXIeSurveyOptions,
    PXIeSurveyADC,
    PXIeSurveyClock,
    PXIeSurveyPLL,
    PXIeSurveyValid,
    PXIeSurveyVersions,
    PXIeSurveyRAM,
    PXIeSurveyTiming,
    PXIeSurveyCount,
    PXIeTomicResult = 0,
    PXIeTomicWrites,
    PXIeTomicFrames,
    PXIeTomicPolls,
    PXIeTomicOffset,
    PXIeTomicLast,
    PXIeTomicElapsedUS,
    PXIeTomicMemory,
    PXIeTomicADC,
    PXIeTomicClock,
    PXIeTomicPLL,
    PXIeTomicFirst,
    PXIeTomicSecond,
    PXIeTomicControlOrID,
    PXIeTomicRoutingOrDeskew,
    PXIeTomicSerialCycles,
    PXIeTomicCount,
    PXIeFifoResult = 0,
    PXIeFifoBefore,
    PXIeFifoConfig,
    PXIeFifoPrevious,
    PXIeFifoObserved,
    PXIeFifoArmed,
    PXIeFifoDone,
    PXIeFifoFinal,
    PXIeFifoWrites,
    PXIeFifoCount,
    PXIeFifoPolls,
    PXIeFifoElapsedUS,
    PXIeFifoOffset,
    PXIeFifoLast,
    PXIeFifoADC,
    PXIeFifoPLL,
    PXIeFifoScalars,
    PXIeFifoSamples = 96,
    PXIeFifoLimit = 64,
    PXIeResponseFrames = 7,
    PXIeResponseFailure = 0,
    PXIeResponseFrame,
    PXIeResponseValid,
    PXIeResponseWrites,
    PXIeResponseSerial,
    PXIeResponsePolls,
    PXIeResponseElapsed,
    PXIeResponseBaseline,
    PXIeResponseRestored,
    PXIeResponsePresent,
    PXIeResponseSerialStatus,
    PXIeResponseOffset,
    PXIeResponseLastValue,
    PXIeResponseFifoError,
    PXIeResponseFifoWrites,
    PXIeResponseFifoWords,
    PXIeResponseScalars,
    PXIeMapResult = 0,
    PXIeMapCode,
    PXIeMapCounts,
    PXIeMapSizes,
    PXIeMapTiming,
    PXIeMapAccess,
    PXIeMapAddressMode,
    PXIeMapEngines,
    PXIeMapWave,
    PXIeMapStamp,
    PXIeMapStreams,
    PXIeMapScarab,
    PXIeMapMemory,
    PXIeMapState,
    PXIeMapFlags,
    PXIeMapReady,
    PXIeMapScalars,
    PXIeLinkResult = 0,
    PXIeLinkFlags,
    PXIeLinkMaps,
    PXIeLinkTiming,
    PXIeLinkIO,
    PXIeLinkFault,
    PXIeLinkStopped,
    PXIeLinkControls,
    PXIeLinkBefore,
    PXIeLinkActive,
    PXIeLinkFinal,
    PXIeLinkCount,
    PXIeLinkStreams,
    PXIeLinkEvidence,
    PXIeLinkPolls,
    PXIeLinkStatus,
    PXIeLinkScalars,
    PXIeStampStatus = 0,
    PXIeStampModes,
    PXIeStampLimits,
    PXIeStampActive,
    PXIeStampReset,
    PXIeStampSource,
    PXIeStampArm,
    PXIeStampDone,
    PXIeStampFIFO,
    PXIeStampCount,
    PXIeStampPolls,
    PXIeStampLast,
    PXIeStampWord0,
    PXIeStampWord1,
    PXIeStampWord2,
    PXIeStampWord3,
    PXIeStampScalars
};

// Groups in front of the reference for a position in 1/1000 of the record.
// The FPGA counts ticks of eight groups. The reference itself always stays
// inside a short record. A deep record keeps PXIeDeepEdgeTicks on both sides,
// because its ring ends a few ticks after the programmed STOP.
#ifdef __cplusplus
static constexpr unsigned pxieLivePretrigger(unsigned groups,unsigned permille,int deep) {
#else
static inline unsigned pxieLivePretrigger(unsigned groups,unsigned permille,int deep) {
#endif
        const unsigned ticks=groups/8, first=deep ? PXIeDeepEdgeTicks:0, last=ticks-(deep ? PXIeDeepEdgeTicks:1);
        const unsigned at=(unsigned)(((unsigned long long)ticks*permille+500)/1000);
        return 8*(at<first ? first:at>last ? last:at);
}

// The last depth uses both banks, including guard samples. The other
// selectable lengths are exact powers of two *after* removing the guard.
#ifdef __cplusplus
static constexpr int pxieRecordLength(unsigned points) {
#else
static inline int pxieRecordLength(unsigned points) {
#endif
    return points==PXIeRecordMaxPoints || points==PXIeRecordPairPoints ||
        (points>=2u*PXIeDeepMinGroups && points<PXIeRecordMaxPoints && !(points&(points-1)));
}

// REF captures to onboard RAM. Its dividers do not extend the set of
// sustainable rolling DMA rates. Old extensions only accept the base set.
#ifdef __cplusplus
static constexpr int pxieExtendedTriggerDivider(unsigned divider) {
#else
static inline int pxieExtendedTriggerDivider(unsigned divider) {
#endif
    switch (divider) {
    case 2:case 4:case 5:case 8:case 10:case 100:case 250:case 1000:case 1250:return 1;
    default:return 0;
    }
}
#ifdef __cplusplus
static constexpr int pxieTriggerDivider(unsigned divider) {
#else
static inline int pxieTriggerDivider(unsigned divider) {
#endif
        switch (divider) {
        case 1:case 15:case 16:case 17:case 18:case 19:case 20:case 25:
        case 36:case 37:case 38:case 40:case 50:case 80:case 125:case 500:case 2500:return 1;
        default:return pxieExtendedTriggerDivider(divider);
        }
}
