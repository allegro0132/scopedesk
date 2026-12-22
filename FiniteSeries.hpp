#pragma once
#include "TimedRecord.hpp"
#include "DMAWave.hpp"

namespace topaz::record {
// Only the second finite record set has a second selector bank. Neither
// firmware nor any other start operation may be called through this bank.
inline bool selectShot(uint64_t &selector,unsigned &index) {
    static_assert(PXIeShotCount==2);
    if (selector>=PXIeShotStride*PXIeShotCount) return false;
    index=unsigned(selector/PXIeShotStride);
    if (!index) return true;
    const uint64_t local=selector%PXIeShotStride;
    uint32_t slot=0,method=0;
    if (local!=PXIeRecordQuery && local!=PXIeRecordTrace &&
        !(local>=PXIeEventsQuery && local<=PXIeRecordProgress) &&
        !dma::Wave::select(local,slot,method)) return false;
    selector=local;
    return true;
}

struct Shot {
    dma::RecordEvents events;
    Result record;
    dma::Wave wave[PXIeRecordSegments];

    // The previous record set remains immutable. Never take its offset,
    // event words or DMA mappings as evidence of a new transfer.
    uint64_t completion() const {
        uint32_t offsets[PXIeRecordSegments]{};
        if (!record.ok() || record.afterRaw || record.afterRecords!=segments ||
            !events.waveformReady(offsets) ||
            record.rearmed!=events.afterReadout() ||
            (PXIeRecordWaitReference && (!record.pairedReference() || !record.progressing())))
            return 0;
        for (unsigned i=0;i<PXIeRecordSegments;++i) {
            const auto &w=wave[i];
            if (w.activeWindow || w.slot!=i || w.seek!=offsets[i] ||
                w.resuming!=record.rearmed || !w.ok() || !w.qualified()) return 0;
        }
        return events.eventValue(3,true);
    }
};
// A prior round must be complete, consecutive and fully read out. Neither a
// partial second round nor a stale timing reference can act as a fresh start.
inline bool beforeStream(const Shot (&shots)[PXIeShotCount],uint32_t &rounds) {
    rounds=0;
    uint64_t last=0;
    for (unsigned i=0;i<PXIeShotCount;++i) {
        const auto &s=shots[i];
        if (!s.record.attempted) {
            if (s.events.bus.attempted || s.wave[0].bus.attempted || s.wave[1].bus.attempted) return false;
            continue;
        }
        if (rounds!=i || s.record.rearmed!=bool(i) || s.events.previousReference!=last) return false;
        const auto reference=s.completion();
        if (!reference || reference<=last) return false;
        last=reference;
        ++rounds;
    }
    return true;
}
} // namespace topaz::record
