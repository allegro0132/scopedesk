#pragma once
#include "DMAEvents.hpp"
#include "FiniteRecord.hpp"

namespace topaz::record {
// k7650/k1228: leave the timing engine idle until the event stream is
// running. Analog preparation and restoration must never overlap BME.
// Lifetime is one locked PCI open. Only value reports survive the call.
template<class PCI,class Timer>
struct TimedRecord final : dma::RecordEvents {
    Capture<PCI,Timer> capture;
    bool entered=false, cleaned=false;
    TimedRecord(PCI *pci,uint8_t bar,Timer &clock,Result &record,uint32_t *online):
        capture{pci,bar,clock,record,online} {}
    template<class IO>
    bool configure(IO &io) {
        auto &r=capture.r;
        if (!r.attempted || r.finished || entered || !io.command(2) || !inspect(io)) return false;
        entered=true;
        r.rearmed=afterReadout();
        capture.start=io.timer.nowUS();
        if (!capture.prepare()) return false;
        // Ensure the selection has not changed since the timing snapshot.
        if (r.oldEvent!=eventOld || r.oldControl!=timingOld || !io.command(2)) return r.fail(Error::mode);
        if (!prepareStream(io)) return false;
        if (!deferred) return true;
        if (afterReadout() || PXIeRecordWaitReference || !PXIeRecordNormalADC ||
            PXIeRecordDivisor!=1 || PXIeRecordBias) return r.fail(Error::context);
        if (!queueEarly(io)) return r.fail(Error::unsafe);
        capture.transferStart=hostBeginUS=io.timer.nowUS();
        capture.timed=true;
        const bool observed=capture.observeComplete();
        capture.timed=false;
        if (!observed || !(r.flags&complete) || r.state!=10 || r.raw || r.records!=2 ||
            !io.command(2) || !io.backend.online()) return r.fail(Error::count);
        return confirmComplete(io) || r.fail(Error::count);
    }
    template<class IO>
    bool transfer(IO &io) {
        if (!entered || (deferred ? !controllerHeld || zeroCreditChecks!=4 : zeroCreditChecks!=0) ||
            !grant(io)) return false;
        if (deferred) {
            if (baselineChecks!=2 || preArmCredit || !capture.pending || !(capture.r.flags&complete) ||
                (capture.r.flags&stopped) || !io.command(6) || !collect(io)) return false;
            hostEndUS=io.timer.nowUS();
            return true;
        }
        if (afterGrant!=limit) return false;
        // A word queued before ARM cannot be assigned to this record. Check
        // credits and TTC twice, after the actual channel has settled.
        for (unsigned i=0;i<2;++i) {
            io.timer.delayUS(500);
            if (!state(io) || !io.get(remaining,preArmCredit) || preArmCredit!=limit ||
                !io.readAddress(0x22a0,preArmCount) || preArmCount || !io.command(6) || !active(io))
                return false;
            ++baselineChecks;
        }
        capture.transferStart=io.masterStart;
        capture.timed=true;
        hostBeginUS=io.timer.nowUS();
        bool complete=capture.acquire();
        capture.timed=false;
        if (!complete || !active(io) || !io.command(6)) return false;
        const bool stable=collect(io);
        if (stable) hostEndUS=io.timer.nowUS();
        if (!(capture.r.flags&counted)) capture.r.fail(Error::count);
        return stable;
    }
    template<class IO>
    bool restore(IO &io) {
        if (!io.command(2)) return false;
        if (entered && !cleaned) {
            // This is also the cleanup path when no events arrived.
            // The link controller has already reset the stream, stopped
            // the DMA engine and switched bus mastering off.
            if (controllerHeld && !capture.finishCapture()) capture.r.fail(Error::cleanup);
            capture.cleanup();
            cleaned=true;
        }
        if (capture.lost || !io.backend.online()) return false;
        return dma::RecordEvents::restore(io);
    }
    void finishRecord() {
        auto &r=capture.r;
        if (r.finished) return;
        if (!entered || !cleaned || !(r.flags&counted)) r.fail(Error::context);
        if (bus.flags&dma::link::restored) r.flags|=topaz::record::restored;
        else r.fail(Error::restore);
        r.finished=true;
        r.stage=Stage::final;
        const auto elapsed=entered ? capture.timer.nowUS()-capture.start : 0;
        r.elapsed=elapsed>UINT32_MAX ? UINT32_MAX : uint32_t(elapsed);
        if (r.error==Error::none && !r.ok()) r.fail(Error::context);
    }
};
} // namespace topaz::record
