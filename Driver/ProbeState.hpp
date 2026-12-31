#pragma once
#include <DriverKit/OSDictionary.h>
#include <PCIDriverKit/IOPCIDevice.h>
#include "PXIeProbe.h"
#include "TopazTarget.h"
#include "Topaz/TopazDevice.hpp"
#ifdef PXIE_DMA_MAP
#include "DMA/DMAMap.hpp"
#ifdef PXIE_DMA_LINK
#include "DMA/DMALink.hpp"
#ifdef PXIE_DMA_STAMP
#include "DMA/DMAStamp.hpp"
#include "DMA/DMAEvents.hpp"
#include "DMA/FiniteRecord.hpp"
#include "DMA/TimedRecord.hpp"
#include "DMA/DMAWave.hpp"
#include "DMA/LiveStream.hpp"
#include "DMA/FiniteSeries.hpp"
#include "DMA/StreamBlocks.hpp"
#include "Trigger/CrossEvents.hpp"
#include "DMA/DepthCapture.hpp"
#include "Topaz/TopazCalibration.hpp"
#include "Tomic/TomicEdgeDMA.hpp"
#include "Tomic/TomicReadback.hpp"
#include "Tomic/TomicSense.hpp"
#include "Tomic/TomicFullProtocol.hpp"
#include "Tomic/TomicInput.hpp"
#ifdef PXIE_FLEET
#include "Tomic/TomicLiveRef.hpp"
#endif
#include "Tomic/TomicTick.hpp"
#include "Trigger/PairedStart.hpp"
#include "Tomic/TomicComparatorStart.hpp"
#include "Tomic/TomicJointGate.hpp"
#include "Tomic/TomicJointSeries.hpp"
#include "Tomic/TomicOscillator.hpp"
#ifdef PXIE_FLEET
#include "Tomic/TomicLivePhase.hpp"
#include "Tomic/TomicSyncPulse.hpp"
#endif
#endif
#include "DMA/DriverKitDMA.hpp"
#endif
#endif
#ifdef PXIE_FIFO
#include "Topaz/TopazFifo.hpp"
#ifdef PXIE_RESPONSE
#include "Topaz/TopazResponse.hpp"
#endif
#endif

#ifdef PXIE_FLEET
#if !defined(PXIE_PIN_CHASSIS) || !defined(PXIE_DMA_STAMP)
#error Fleet builds require chassis pins and the complete DMA checks
#endif
#include "Topaz/TopazFleet.hpp"
#include "TopazChassis.h"
constexpr topaz::Fleet devices(pxieFleetPins);
static_assert(devices.valid());
constexpr bool moduleAllowed(topaz::Attachment item) {
    return item.entry && devices.contains(item.port);
}
#else
static_assert(PXIE_ENTRY_A != PXIE_ENTRY_B && PXIE_BDF_A != PXIE_BDF_B);
static_assert(PXIE_ALLOW_A || PXIE_ALLOW_B);
constexpr topaz::Pair devices{{PXIE_ENTRY_A, PXIE_BDF_A, PXIE_ALLOW_A},
                               {PXIE_ENTRY_B, PXIE_BDF_B, PXIE_ALLOW_B}};
constexpr bool moduleAllowed(topaz::Attachment item) {
    return devices.a.enabled && devices.b.enabled && (item.isA() || item.isB());
}
#endif

struct PXIeProbe_IVars {
    IOPCIDevice *pci = nullptr; // retained for the service lifetime
    topaz::Attachment attachment{};
    uint32_t online = 0;
    uint32_t used = 0;
    uint32_t checked = 0;
    uint32_t busy = 0;
    // Counts open clients. UINT32_MAX reserves the sole connection for upgrade.
    uint32_t clients = 0;
    bool verified = false;
#ifdef PXIE_DMA_MAP
    topaz::dma::Report mapping;
#ifdef PXIE_DMA_LINK
    topaz::dma::link::Result link;
#ifdef PXIE_DMA_STAMP
    uint32_t calibrationBase = topaz::calibration::missing;
    topaz::calibration::Result *calibration = nullptr;
    topaz::tomic::TrimProof *trim = nullptr;
    topaz::analog::Sweep *analog = nullptr;
    topaz::analog::Edge *edge = nullptr;
    topaz::analog::passive::Lease inputLease{};
    topaz::record::Handoff sealedInput{};
    topaz::analog::sense::Report *sense = nullptr;
    topaz::tick::Report *tick = nullptr;
    topaz::launch::Report *launch = nullptr;
    topaz::analog::comparator::Report *comparator = nullptr;
    topaz::analog::jointgate::Report *jointGate = nullptr;
    topaz::analog::EdgeRecords *edgeRecords = nullptr;
    bool jointSession = false;
    bool moduleJoint = false;
    topaz::analog::fullRate::ReadbackExit readbackExit{};
    bool moduleSender = false;
    unsigned jointFixed = 0;
    unsigned jointSteps = 0;
    topaz::analog::jointBurst::Series jointSeries{};
    topaz::oscillator::Session oscillator{};
    topaz::analog::fullRate::Series fullSeries{};
    topaz::analog::fullRate::Phase fullPhase = topaz::analog::fullRate::Phase::fresh;
    topaz::dma::Stamp stamp;
    topaz::record::Shot shots[PXIeShotCount];
    topaz::stream::Session *stream = nullptr;
    topaz::stream::Journal recordings{};
#ifdef PXIE_FLEET
    topaz::analog::liveRef::Journal liveRef{};
    topaz::oscillator::live::Session livePhase{};
    topaz::clockPulse::Session syncPulse{};
    uint32_t temperatureRound=0,panelRound=0,toneRound=0;
#endif
    topaz::trigger::Evidence listen;
    topaz::cross::Evidence cross;
    topaz::dma::RecordEvents crossEvents;
    topaz::dma::CrossWave crossWave[PXIeRecordSegments];
    topaz::depth::Journal depth{};
    static_assert(PXIeLivePasses==PXIeRecordSegments);
    topaz::live::Evidence active[PXIeLivePasses];
#endif
    // On a failed stop or unsafe unmap, keep both DriverKit handles alive
    // until the system tears down the DEXT and its PCI mapping context.
    topaz::dma::MapBackend *quarantine = nullptr;
    // The second engine of a multi-record run. Only ever set together with
    // the pointer above, which is the one that blocks further use.
    topaz::dma::MapBackend *quarantineStamps = nullptr;
#endif
#endif
#ifdef PXIE_SURVEY
    bool surveyed = false;
#ifdef PXIE_TOMIC
    bool loadedHere = false, compatible = false;
    bool startupConsumed = false, started = false, alignConsumed = false;
#ifdef PXIE_FIFO
    bool aligned = false;
    topaz::fifo::Record pattern;
    topaz::fifo::Session previews;
#ifdef PXIE_RESPONSE
    topaz::response::Report response;
#endif
#endif
#endif
#endif
};

bool put(OSDictionary *, const char *, uint64_t);
