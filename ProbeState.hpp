#pragma once
#include <DriverKit/OSDictionary.h>
#include <PCIDriverKit/IOPCIDevice.h>
#include "PXIeProbe.h"
#include "TopazTarget.h"
#include "TopazDevice.hpp"
#ifdef PXIE_DMA_MAP
#include "DMAMap.hpp"
#ifdef PXIE_DMA_LINK
#include "DMALink.hpp"
#ifdef PXIE_DMA_STAMP
#include "DMAStamp.hpp"
#include "DMAEvents.hpp"
#include "FiniteRecord.hpp"
#include "TimedRecord.hpp"
#include "DMAWave.hpp"
#include "LiveStream.hpp"
#include "FiniteSeries.hpp"
#include "StreamBlocks.hpp"
#include "CrossEvents.hpp"
#include "DepthCapture.hpp"
#include "TopazCalibration.hpp"
#include "TomicEdgeDMA.hpp"
#include "TomicReadback.hpp"
#include "TomicSense.hpp"
#include "TomicFullProtocol.hpp"
#include "TomicInput.hpp"
#include "TomicTick.hpp"
#include "PairedStart.hpp"
#include "TomicComparatorStart.hpp"
#include "TomicJointGate.hpp"
#include "TomicJointSeries.hpp"
#endif
#include "DriverKitDMA.hpp"
#endif
#endif
#ifdef PXIE_FIFO
#include "TopazFifo.hpp"
#ifdef PXIE_RESPONSE
#include "TopazResponse.hpp"
#endif
#endif

static_assert(PXIE_ENTRY_A != PXIE_ENTRY_B && PXIE_BDF_A != PXIE_BDF_B);
static_assert(PXIE_ALLOW_A || PXIE_ALLOW_B);
constexpr topaz::Pair devices{{PXIE_ENTRY_A, PXIE_BDF_A, PXIE_ALLOW_A},
                               {PXIE_ENTRY_B, PXIE_BDF_B, PXIE_ALLOW_B}};

struct PXIeProbe_IVars {
    IOPCIDevice *pci = nullptr; // retained for the service lifetime
    topaz::Attachment attachment{};
    uint32_t online = 0;
    uint32_t used = 0;
    uint32_t checked = 0;
    uint32_t busy = 0;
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
    topaz::analog::sense::Report *sense = nullptr;
    topaz::tick::Report *tick = nullptr;
    topaz::launch::Report *launch = nullptr;
    topaz::analog::comparator::Report *comparator = nullptr;
    topaz::analog::jointgate::Report *jointGate = nullptr;
    topaz::analog::EdgeRecords *edgeRecords = nullptr;
    bool jointSession = false;
    unsigned jointFixed = 0;
    unsigned jointSteps = 0;
    topaz::analog::jointBurst::Series jointSeries{};
    topaz::analog::fullRate::Series fullSeries{};
    topaz::analog::fullRate::Phase fullPhase = topaz::analog::fullRate::Phase::fresh;
    topaz::dma::Stamp stamp;
    topaz::record::Shot shots[PXIeShotCount];
    topaz::stream::Session *stream = nullptr;
    topaz::stream::Journal recordings{};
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
