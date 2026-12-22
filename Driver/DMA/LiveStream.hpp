#pragma once
#include "FiniteRecord.hpp"
#include "DMAWave.hpp"

namespace topaz::live {
// One observation before positioning, one after link fetch but before
// credit, one after TTC reaches the limit. All belong to the same open slot.
constexpr unsigned samples=PXIeLiveSamples;
constexpr uint32_t margin=4096, prefix=64+PXIeWaveBytes+margin, deadlineUS=5000;
constexpr uint32_t required=record::identified|record::safe|record::inputReady|
    record::timing|record::memory|record::reset|record::armed|record::idle|
    record::normal|record::modes|record::healthy|record::restored;
static_assert(samples==3 && samples<=PXIeProgressCount && prefix<record::span);
struct Ledger {
    static constexpr uint32_t amounts[]={8192,8448};
    static_assert(PXIeLiveGrants==2 && amounts[0]+amounts[1]==PXIeWaveBytes);
    struct Boundary {
        uint32_t amount=0, begin=0, end=0, cumulative=0, remaining=0, polls=0;
    } blocks[PXIeLiveGrants]{};
    uint32_t issued=0, completed=0;
    bool ok(uint32_t start,uint32_t end) const {
        if (issued!=PXIeLiveGrants || completed!=issued) return false;
        uint32_t total=0, last=start, polls=0;
        for (unsigned i=0;i<completed;++i) {
            const auto &b=blocks[i];
            total+=amounts[i];
            if (b.amount!=amounts[i] || b.begin<last || b.begin>b.end || b.end>end ||
                b.end>=deadlineUS || b.cumulative!=total || b.remaining || b.polls<=polls || b.polls>1024)
                return false;
            last=b.end;
            polls=b.polls;
        }
        return total==PXIeWaveBytes;
    }
    void report(uint64_t *v) const {
        static_assert(PXIeRecordScalars==16);
        v[0]=dma::pair(issued,completed);
        for (unsigned i=0;i<PXIeLiveGrants;++i) {
            const auto &b=blocks[i];
            v[1+3*i]=dma::pair(b.amount,b.cumulative);
            v[2+3*i]=dma::pair(b.begin,b.end);
            v[3+3*i]=dma::pair(b.remaining,b.polls);
        }
        for (unsigned i=1+3*PXIeLiveGrants;i<16;++i) v[i]=0;
    }
};
// An idle timing engine may retain the last byte position. Do not infer
// a fresh slot from the reset strobe alone. Bind a retained value to
// the preceding pair of stopped reads and require a new small prefix.
struct Cursor {
    uint32_t previous=0, stopped=0, stable=0;
    record::Result::Snapshot fresh{};
    bool resetSeen(const record::Result &r, unsigned pass) const {
        if ((pass==1 && previous) || (pass==2 && (previous<prefix || previous>=record::span)) ||
            r.initialRecords || (r.initialRaw && r.initialRaw!=previous)) return false;
        return fresh.before<=fresh.after && fresh.after<deadlineUS && !fresh.done &&
            fresh.raw>=64 && fresh.raw<prefix && (!previous || fresh.raw<previous);
    }
    bool ok(const record::Result &r,unsigned pass) const {
        return resetSeen(r,pass) && r.observations==samples &&
            fresh.after<=r.progress[0].before && r.progress[0].raw>fresh.raw &&
            stable==stopped && stable>=r.progress[samples-1].raw && stable<record::span;
    }
    void report(uint64_t *out) const {
        out[0]=dma::pair(previous,stopped);
        out[1]=stable;
        out[2]=dma::pair(fresh.before,fresh.after);
        out[3]=dma::pair(fresh.raw,fresh.done);
        for (unsigned i=4;i<PXIeRecordScalars;++i) out[i]=0;
    }
};
struct Evidence {
    Ledger grants;
    Cursor cursor;
    uint32_t pass=0;
    record::Result control{};
    uint32_t states[samples]{}, issuedUS=0, receivedUS=0;
    bool payloadOK=false;
    static bool inSlot(const record::Result::Snapshot &s) {
        return !s.done && s.raw>=prefix && s.raw<record::span-margin &&
               s.before<=s.after && s.after<deadlineUS;
    }
    bool progressing() const {
        const auto &r=control;
        if (r.observations!=samples) return false;
        for (unsigned i=0;i<samples;++i) {
            const auto &p=r.progress[i];
            if (states[i]!=5 || !inSlot(p) || (i && (p.raw<=r.progress[i-1].raw ||
                p.before<r.progress[i-1].after))) return false;
        }
        return issuedUS>=r.progress[1].after && receivedUS>=issuedUS &&
            receivedUS<=r.progress[2].before && receivedUS<deadlineUS;
    }
    bool ok() const {
        using namespace record;
        const auto &r=control;
        return pass>=1 && pass<=PXIeLivePasses && r.attempted && r.finished && r.error==Error::none && r.stage==Stage::final &&
            r.flags==required && !r.code && payloadOK && progressing() && grants.ok(issuedUS,receivedUS) &&
            r.ratio==PXIeLiveDivisor && cursor.ok(r,pass) && !r.emitted &&
            r.sources==4 && r.routeTrace==15 && r.before==1 && r.state==5 && r.finalState==1 &&
            (r.seen==32 || r.seen==40) && r.polls>=samples && r.polls<=maxPolls &&
            !(r.status&0x100) && r.status!=missing && r.readyPolls>=4 &&
            r.stoppedMask==dma::link::all && r.afterMask==r.stoppedMask &&
            r.event==16 && r.oldEvent==r.finalEvent && r.oldControl==r.finalControl &&
            r.writes==48+samples+2*(r.polls+r.idlePolls) &&
            r.reads==92+4*samples+r.polls+r.idlePolls+r.readyPolls+r.configPolls;
    }
    void meta(uint64_t *v) const {
        control.meta(v);
        v[1]=dma::pair(control.flags,ok());
    }
    void trace(uint64_t *v) const {
        control.trace(v);
        v[7]=dma::pair(PXIeLiveDivisor,record::targetBytes);
    }
    void progress(uint64_t *v) const {
        static_assert(PXIeRecordScalars==16 && samples==3);
        v[0]=dma::pair(control.observations,progressing());
        v[1]=dma::pair(issuedUS,receivedUS);
        for (unsigned i=0;i<samples;++i) {
            auto &s=control.progress[i];
            v[2+3*i]=dma::pair(s.before,s.after);
            v[3+3*i]=dma::pair(s.raw,s.done);
            v[4+3*i]=states[i];
        }
        v[11]=dma::pair(prefix,deadlineUS);
        v[12]=dma::pair(payloadOK,PXIeLiveNormalADC);
        v[13]=pass;
        v[14]=v[15]=0;
    }
};

// Reuse is possible only from a fully released transaction. The two
// reports and payloads are independent, immutable and have distinct IDs.
inline bool canStart(unsigned index,const Evidence *e,const dma::Wave *w) {
    if (index>=PXIeLivePasses || !e || !w) return false;
    for (unsigned i=0;i<PXIeLivePasses;++i) {
        if (i<index) {
            if (e[i].pass!=i+1 || !e[i].ok() || !w[i].ok() || !w[i].activeWindow || w[i].slot || w[i].seek ||
                w[i].resuming!=(i!=0) || !(PXIeLiveNormalADC ? w[i].normalValid() : w[i].patternValid()))
                return false;
        } else if (e[i].pass || e[i].control.attempted || w[i].bus.attempted) return false;
    }
    return true;
}

template<class PCI,class Timer>
struct Flow final : dma::Wave {
    Evidence &proof;
    record::Capture<PCI,Timer,true> capture;
    bool entered=false, cleaned=false;
    uint64_t armStart=0;
    Flow(PCI *pci,Timer &clock,Evidence &e,uint32_t *online,uint32_t previous=0):
        proof(e),capture{pci,0,clock,e.control,online} {
        activeWindow=true;
        seek=0;
        resuming=previous!=0;
        proof.cursor.previous=previous;
    }
    bool begin() {
        if (proof.pass || slot || seek || bus.attempted || !proof.control.begin()) return false;
        proof.pass=resuming ? 2 : 1;
        return dma::Wave::begin();
    }
    bool withinSlot() {
        return capture.available() && (capture.timer.nowUS()-armStart<deadlineUS ||
            capture.r.fail(record::Error::timeout));
    }
    // Release the timestamp latch on every poll. Neither an extra ARM
    // nor a reference command is sent while the memory write port runs.
    bool waiting(bool initial) {
        using namespace record;
        auto &r=capture.r;
        while (r.polls<maxPolls && withinSlot()) {
            ++r.polls;
            if (!capture.put(0x20184,0x28) || !capture.get(0x201a0,r.state)) return false;
            if (r.polls==1) r.first=r.state;
            if (r.state!=5 && (!initial || r.state!=3)) return r.fail(Error::state);
            r.observe();
            r.seen|=1u<<r.state;
            if (!capture.put(0x20184,8)) return false;
            if (r.state==5) return true;
            capture.timer.pause();
        }
        return r.fail(Error::timeout);
    }
    bool sample() {
        using namespace record;
        auto &r=capture.r;
        const unsigned i=r.observations;
        if (i>=samples || !withinSlot()) return r.fail(Error::context);
        const auto a=capture.timer.nowUS()-armStart;
        uint64_t raw,done;
        if (!capture.counts(raw,done)) return false;
        const auto b=capture.timer.nowUS()-armStart;
        auto &p=r.progress[r.observations++];
        p={uint32_t(a),uint32_t(b),raw>UINT32_MAX?UINT32_MAX:uint32_t(raw),
            done>UINT32_MAX?UINT32_MAX:uint32_t(done)};
        proof.states[i]=r.state;
        if (i==1) { r.raw=raw; r.records=done; }
        if (i==2) { r.afterRaw=raw; r.afterRecords=done; }
        if (a>b || b>=deadlineUS) return r.fail(Error::timeout);
        if (!Evidence::inSlot(p) || (i && p.raw<=r.progress[i-1].raw)) return r.fail(Error::count);
        return true;
    }
    template<class IO> bool configure(IO &io) {
        if (!capture.r.attempted || capture.r.finished || entered || !io.command(2) ||
            !io.backend.online() || slot || seek) return false;
        entered=true;
        capture.bar=io.bar;
        capture.start=io.timer.nowUS();
        if (!capture.prepare()) return false;
        armStart=io.timer.nowUS();
        if (!capture.arm(proof.cursor.previous) || !waiting(true)) return false;
        const auto a=io.timer.nowUS()-armStart;
        uint64_t raw,done;
        if (!capture.counts(raw,done)) return false;
        const auto b=io.timer.nowUS()-armStart;
        if (a>b || b>=deadlineUS) return capture.r.fail(record::Error::timeout);
        proof.cursor.fresh={uint32_t(a),uint32_t(b),raw>UINT32_MAX?UINT32_MAX:uint32_t(raw),
            done>UINT32_MAX?UINT32_MAX:uint32_t(done)};
        if (!proof.cursor.resetSeen(capture.r,proof.pass)) return capture.r.fail(record::Error::count);
        const auto t=io.timer.nowUS();
        io.timer.delayUS(800);
        if (io.timer.nowUS()-t<800) return capture.r.fail(record::Error::timeout);
        return waiting(false) && sample() && dma::Wave::configure(io) && withinSlot();
    }
    template<class IO> bool readChunks(IO &io) {
        auto &log=proof.grants;
        if (log.issued || log.completed) return false;
        for (unsigned i=0;i<PXIeLiveGrants;++i) {
            if (!withinSlot() || !io.command(6) || !active(io)) return false;
            auto &b=log.blocks[i];
            const auto bytes=Ledger::amounts[i];
            b.begin=uint32_t(io.timer.nowUS()-armStart);
            b.amount=bytes;
            if (!i) {
                if (!startReadout(io,bytes)) return false;
            } else {
                uint64_t ttc=0;
                uint32_t remaining=dma::missing;
                if (log.completed!=i || log.issued!=i || left || observed!=grantedBytes ||
                    grantedBytes>limit-bytes || !state(io) || !io.readAddress(0x21a0,ttc) ||
                    ttc!=observed || !io.get(credit,remaining) || remaining ||
                    !io.command(6) || !withinSlot() || !active(io)) return false;
                // k11304, channel vtable +0xf0. No stream reset, seek or
                // second readout strobe. Consumption may start immediately.
                io.put(credit,bytes);
                left=bytes;
                grantedBytes+=bytes;
            }
            ++log.issued;
            const bool full=waitForTTC(io,armStart+deadlineUS);
            b.end=uint32_t(io.timer.nowUS()-armStart);
            b.cumulative=observed;
            b.remaining=left;
            b.polls=polls;
            if (!full || !withinSlot() || left || observed!=grantedBytes) return false;
            ++log.completed;
        }
        return countOK(observed) && log.completed==PXIeLiveGrants;
    }
    template<class IO> bool transfer(IO &io) {
        if (!entered || !io.command(6) || !io.backend.online() || !withinSlot()) return false;
        capture.timed=true;
        capture.transferStart=io.masterStart;
        if (!waiting(false) || !sample() || !withinSlot()) return false;
        proof.issuedUS=uint32_t(io.timer.nowUS()-armStart);
        if (!readChunks(io)) return false;
        proof.receivedUS=uint32_t(io.timer.nowUS()-armStart);
        if (!io.command(6) || !io.backend.online() || !waiting(false) || !sample()) return false;
        if (!capture.get(0x201f8,capture.r.status) || (capture.r.status&0x100))
            return capture.r.fail(record::Error::status);
        return withinSlot() && proof.progressing() && proof.grants.ok(proof.issuedUS,proof.receivedUS);
    }
    template<class IO> bool restore(IO &io) {
        if (!io.command(2) || !io.backend.online() || capture.lost) return false;
        const bool restoredWave=dma::Wave::restore(io);
        if (entered && !cleaned && io.backend.online() && io.command(2)) {
            capture.timed=false;
            capture.cleanup();
            cleaned=true;
            if (restoredWave && capture.r.error==record::Error::none && proof.progressing() &&
                (capture.r.flags&record::healthy) && io.command(2)) {
                auto readStopped=[&](uint32_t &saved) {
                    uint64_t pos=0,done=0;
                    if (!capture.counts(pos,done) || done || pos>=record::span) return false;
                    saved=uint32_t(pos);
                    return true;
                };
                if (!readStopped(proof.cursor.stopped) || !readStopped(proof.cursor.stable) ||
                    !proof.cursor.ok(capture.r,proof.pass)) capture.r.fail(record::Error::count);
            }
        }
        return restoredWave && (!entered || (cleaned && (capture.r.flags&record::healthy)));
    }
    void finish() {
        using namespace record;
        auto &r=capture.r;
        if (r.finished) return;
        if (bus.flags&dma::link::restored) r.flags|=record::restored;
        else r.fail(Error::restore);
        if (!entered || !cleaned || !proof.progressing()) r.fail(Error::context);
        proof.payloadOK=PXIeLiveNormalADC ? normalValid() : patternValid();
        r.finished=true;
        const auto elapsed=entered ? capture.timer.nowUS()-capture.start : 0;
        r.elapsed=elapsed>UINT32_MAX ? UINT32_MAX : uint32_t(elapsed);
        r.stage=Stage::final;
        if (r.error==Error::none && !proof.ok()) r.fail(Error::context);
    }
};
} // namespace topaz::live
