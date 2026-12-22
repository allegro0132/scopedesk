#pragma once
#include "../DMA/LiveStream.hpp"

// PXI_Trig0 input-only qualification. There is no DMA backend and no
// memory-write path to the transmitter at 0x20a10.
namespace topaz::trigger {
using record::Error;
using record::Stage;
using dma::missing;
constexpr uint32_t tx=0x20a10, rx=0x20a58, mux=0x20b1c;
constexpr uint32_t selected=0x10108, activeMux=0x6000f;
constexpr unsigned samples=4, limit=128;
static_assert(PXIeStreamBias==0 && PXIeStreamNormalADC==1 && PXIeStreamDivisor==1250);

struct Selection {
    uint32_t output=missing, input=missing, route=missing;
    template<class Capture>
    bool read(Capture &c) {
        return c.get(tx,output) && c.get(rx,input) && c.get(mux,route);
    }
    // The read port reports a status, not a command. A second four-step
    // acquisition must still see the preceding verified idle input, with
    // both the transmitter and the mux disconnected.
    bool jointIdle() const {return !output && input==0x3c076 && !route;}
    bool listenerReady(bool resumed) const {
        return resumed ? jointIdle():(safe() && !route);
    }
    bool listenerActive(const Selection &before,bool resumed) const {
        return resumed ? before.jointIdle() && !output && !route &&
            (input==0x3c077 || input==0x3c076) : matches(before);
    }
    bool listenerRestored(const Selection &before,bool resumed) const {
        return resumed ? before.jointIdle() && jointIdle():restored(before);
    }
    bool safe() const {
        return output==0 && (input==0 || input==2 || input==0x4000) && (route==0 || route==15);
    }
    // The manufacturer's getter reads a software shadow. A PCI read
    // may keep reporting the cold 0 or 2. Never issue either as a command.
    bool observedStatus(const Selection &previous) const {
        // v72 observations on the input status port. Do not decode
        // individual bits, or apply the status values as commands.
        return !output && !previous.output && previous.input==2 && !previous.route &&
               !route && (input==0x3c077 || input==0x3c076);
    }
    bool matches(const Selection &previous) const {
        return observedStatus(previous) || (output==0 && (input==selected || (input==previous.input && (input==0 || input==2))) &&
               (route==activeMux || (!route && !previous.route)));
    }
    bool restored(const Selection &previous) const {
        return observedStatus(previous) || (safe() && route==previous.route && (input==0x4000 || input==previous.input));
    }
};
struct Evidence {
    record::Result control;
    Selection before,active,after;
    uint32_t us[samples]{},position[samples]{},taken=0,stage=0;
    uint32_t statusBefore=missing,statusAfter=missing;
    bool attempted=false, ready=false;
    bool valid() const {
        const auto &r=control;
        if (!r.attempted || !r.finished || r.code || r.error!=Error::none ||
            r.flags!=live::required || r.initialRaw || r.initialRecords || r.raw<position[samples-1] ||
            r.raw!=r.afterRaw || r.raw>=PXIeStreamStride || r.records || r.afterRecords ||
            r.before!=1 || r.state!=5 || r.finalState!=1 || (r.seen!=32 && r.seen!=40) ||
            r.ratio!=PXIeStreamDivisor || r.routeTrace!=15 || r.emitted || r.sources!=4 ||
            r.stoppedMask!=dma::link::all || r.afterMask!=r.stoppedMask ||
            r.polls<samples || r.polls>limit+samples-1 || r.elapsed>=150000 ||
            r.reads>1100 || r.writes>1000 || r.finalControl!=r.oldControl || r.finalEvent!=r.oldEvent ||
            !before.safe() || !active.matches(before) || !after.restored(before) ||
            (statusBefore&0x100) || (statusAfter&0x100) || taken!=samples || stage!=7) return false;
        for (unsigned i=0;i<samples;++i) {
            if (position[i]<64 || position[i]>=PXIeStreamStride-PXIeStreamGuard || us[i]>=30000 ||
                (i && (us[i]<us[i-1]+1900 || position[i]<=position[i-1]))) return false;
        }
        return true;
    }
    void report(uint64_t *v) const {
        using dma::pair;
        v[0]=pair(stage,ready);
        v[1]=pair(before.output,before.input);
        v[2]=pair(before.route,active.output);
        v[3]=pair(active.input,active.route);
        v[4]=pair(after.output,after.input);
        v[5]=pair(after.route,taken);
        v[6]=pair(statusBefore,statusAfter);
        v[7]=pair(selected,activeMux);
        for (unsigned i=0;i<samples;++i) v[8+i]=pair(us[i],position[i]);
        for (unsigned i=12;i<16;++i) v[i]=0;
    }
};

template<class PCI,class Timer>
struct Listen {
    record::Capture<PCI,Timer,true,true> c;
    Evidence &e;
    record::Result &r;
    bool changed=false;
    uint64_t epoch=0;
    Listen(PCI *pci,uint8_t bar,Timer &timer,Evidence &state,uint32_t *online):
        c{pci,bar,timer,state.control,online},e(state),r(state.control) {}
    bool command(uint16_t expected) {
        uint16_t current=0xffff;
        c.pci->ConfigurationRead16(4,&current);
        return current==expected || r.fail(Error::command);
    }
    bool set(uint16_t value) {
        c.pci->ConfigurationWrite16(4,value);
        return command(value);
    }
    bool point(unsigned index) {
        for (unsigned n=0;n<(index?1:limit);++n) {
            if (!command(2) || c.timer.nowUS()-epoch>=30000) return r.fail(Error::timeout);
            ++r.polls;
            if (!c.put(0x20184,0x28) || !c.get(0x201a0,r.state) || !c.put(0x20184,8)) return false;
            if (r.polls==1) r.first=r.state;
            if (r.state!=5 && (index || r.state!=3)) return r.fail(Error::state);
            r.observe();
            r.seen|=1u<<r.state;
            if (r.state==3) { c.timer.pause(); continue; }
            uint64_t raw,done;
            if (!c.counts(raw,done) || done || raw<64 || raw>=PXIeStreamStride-PXIeStreamGuard ||
                (index && raw<=e.position[index-1])) return r.fail(Error::count);
            if (!c.get(0x201f8,r.status) || (r.status&0x100)) return r.fail(Error::status);
            if (!index) e.statusBefore=r.status;
            e.statusAfter=r.status;
            e.us[index]=uint32_t(c.timer.nowUS()-epoch);
            e.position[index]=uint32_t(raw);
            ++e.taken;
            return true;
        }
        return r.fail(Error::timeout);
    }
    bool once() {
        e.stage=1;
        if (!c.preflight() || !e.before.read(c) || !e.before.safe()) return r.fail(Error::unsafe);
        e.stage=2;
        if (!c.setup(true) || !command(2)) return false;
        r.stage=Stage::arm;
        uint32_t stopped;
        if (!c.stop(stopped,true) || !c.put(mux,15)) return false;
        changed=true;
        e.stage=3;
        if (!c.put(rx,selected) || !c.put(mux,activeMux) || !e.active.read(c) ||
            !e.active.matches(e.before)) return r.fail(Error::mode);
        e.stage=4;
        epoch=c.timer.nowUS();
        if (!c.arm()) return false;
        e.stage=5;
        for (unsigned i=0;i<samples;++i) {
            if (i) c.timer.delayUS(2000);
            if (!point(i)) return false;
        }
        e.stage=6;
        return true;
    }
    void run(bool valid) {
        if (e.attempted || !r.begin()) return;
        e.attempted=true;
        c.start=c.timer.nowUS();
        if (!valid || !c.available() || !command(0)) r.fail(Error::context);
        else {
            const bool decoded=set(2);
            const bool ok=decoded && once();
            if (!ok) r.fail(Error::context);
            if (decoded && !c.lost && command(2)) {
                c.cleanup();
                if (changed && (!c.put(mux,e.before.route) || !e.after.read(c) ||
                                !e.after.restored(e.before))) r.fail(Error::restore);
                if (ok && (r.flags&record::healthy)) {
                    if (c.counts(r.raw,r.records) && c.counts(r.afterRaw,r.afterRecords) &&
                        !r.records && !r.afterRecords && r.raw==r.afterRaw &&
                        r.raw>=e.position[samples-1] && r.raw<PXIeStreamStride) e.stage=7;
                    else r.fail(Error::count);
                }
            }
            if (set(0)) r.flags|=record::restored;
            else r.fail(Error::restore);
        }
        r.finished=true;
        r.stage=Stage::final;
        const auto elapsed=c.timer.nowUS()-c.start;
        r.elapsed=elapsed>UINT32_MAX ? UINT32_MAX : uint32_t(elapsed);
        e.ready=e.valid();
        if (!e.ready) r.fail(Error::context);
    }
};
} // namespace topaz::trigger
