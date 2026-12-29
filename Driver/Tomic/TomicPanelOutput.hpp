#pragma once
#include "../DMA/DMALink.hpp"
#include "TomicProbePulse.hpp"

// One idle module, one physical driver, no payload and no bus master.
// The writable user page is only a stop/heartbeat mailbox. It cannot
// select a pin, change the period, extend the 4-second limit or re-arm.
namespace topaz::panelOutput {
using Pin=stream::ProbePulse;
constexpr uint32_t clockPort=0x20e00,clockOn=PXIeClockControl&~4u;
constexpr unsigned tickUS=20000, leaseUS=500000, maxPolls=PXIePanelOutputUS/tickUS;
static_assert(PXIeClockControl==0x10df && clockOn==0x10db);
constexpr bool next(uint64_t key,uint32_t previous) {
    const auto type=uint32_t(key>>32);
    return previous<0xffffffffu && uint32_t(key)==previous+1 &&
        (type==(PXIePanelOutputTag|PXIePanelSquare) || type==(PXIePanelOutputTag|PXIePanelReference));
}
enum class End:uint32_t {none,finished,stop,heartbeat};
enum class Fault:uint32_t {none,pci,offline,notIdle,read,pin,clock,mailbox,timer,restore,publish};

struct Report {
    uint64_t token=0,elapsed=0;
    // Monotonic microseconds, on the same clock as Live REF receipts.
    // Only [active, began+elapsed] is the observed drive window.
    uint64_t began=0,active=0,off=0;
    uint32_t ordinal=0,reads=0,writes=0,polls=0,echo=0,clock=0;
    Fault fault=Fault::none;
    End end=End::none;
    bool before=false,after=false,armed=false,released=false,restored=false;
    bool square() const {return uint32_t(token>>32)==(PXIePanelOutputTag|PXIePanelSquare);}
    bool fail(Fault f) {if (fault==Fault::none) fault=f;return false;}
    bool clean() const {
        if (fault!=Fault::none || end==End::none || !before || !after || !released || !restored ||
            polls>maxPolls || elapsed>=PXIePanelOutputUS+500000u) return false;
        if (!armed) return end==End::stop && !writes && !polls && !elapsed && reads==99 && !began && !active && !off;
        if (!began || active<began || active-began>elapsed || off<active || off-began<elapsed ||
            off-began>=PXIePanelOutputUS+500000u) return false;
        if (end==End::finished && elapsed<PXIePanelOutputUS) return false;
        if (end==End::heartbeat && elapsed<leaseUS) return false;
        return clock==(square()?uint32_t(PXIeClockControl):clockOn) && (!echo || (square() && echo==Pin::drive)) &&
               writes==(square()?5u:2u) && reads==104u+5u*(polls+unsigned(square()));
    }
    void encode(uint64_t *v,uint64_t entry) const {
        v[0]=PXIeStampAPI;v[1]=entry;v[2]=token;
        v[3]=dma::pair(uint32_t(fault),uint32_t(end));
        v[4]=dma::pair(ordinal,polls);v[5]=dma::pair(reads,writes);
        v[6]=dma::pair(armed,released);v[7]=dma::pair(before,after);
        v[8]=elapsed;v[9]=dma::pair(clock,echo);
        v[10]=dma::pair(restored,clean());v[11]=0x4f555432u;
        v[12]=began;v[13]=active;v[14]=off;
    }
};

template<class PCI,class Timer> struct Probe {
    PCI *pci;
    uint8_t bar;
    Timer &timer;
    uint32_t *online;
    Report &r;
    PXIeRingControl *page;
    bool selected=false,started=false;
    bool present() const {return online && __atomic_load_n(online,__ATOMIC_ACQUIRE);}
    bool decoded(uint16_t value) {
        if (!present()) return r.fail(Fault::offline);
        uint16_t x=0xffff;
        pci->ConfigurationRead16(4,&x);
        return (present() && x==value) || r.fail(Fault::pci);
    }
    bool idle() {
        if (!decoded(2)) return false;
        dma::Report state{};
        auto e=dma::snapshot(pci,bar,timer,timer.nowUS(),state,online);
        r.reads+=state.reads;
        return (e==dma::Error::none && dma::link::idle(state,true) && present()) || r.fail(Fault::notIdle);
    }
    bool get(uint32_t port,uint32_t &v) {
        if (!present()) return r.fail(Fault::offline);
        v=0xffffffffu;
        pci->MemoryRead32(bar,port,&v);
        ++r.reads;
        return (present() && v!=0xffffffffu) || r.fail(Fault::read);
    }
    bool put(uint32_t port,uint32_t value) {
        if (!decoded(2)) return false;
        ++r.writes;
        pci->MemoryWrite32(bar,port,value);
        return present() || r.fail(Fault::offline);
    }
    bool check(bool live,bool first=false) {
        uint32_t s=0,tx=0,p0=0,p1=0,clk=0;
        if (!decoded(2) || !get(0x201f8,s) || !get(0x20a10,tx) || !get(0x20a30,p0) ||
            !get(Pin::pin,p1) || !get(clockPort,clk)) return false;
        if (clk!=(live && !r.square() ? clockOn:uint32_t(PXIeClockControl))) return r.fail(Fault::clock);
        if (!record::inputMatches(s,0) || tx || p0 ||
            (p1 && (!live || !r.square() || p1!=Pin::drive))) return r.fail(Fault::pin);
        if (live && first) {r.echo=p1;r.clock=clk;}
        return !live || p1==r.echo || r.fail(Fault::pin);
    }
    bool drive() {
        selected=true;
        if (r.square()) {
            if (!put(Pin::pin,Pin::drive) || !check(true,true)) return false;
            started=true;
            return put(Pin::counter,2) && check(true);
        }
        return put(clockPort,clockOn) && check(true,true);
    }
    bool shutdown() {
        bool clean=true;
        // A write may have reached the card even if its echo failed.
        // Always try the remaining releases while PCI is memory-only.
        if (selected && r.square()) {
            if (started) clean=put(Pin::counter,1);
            clean=put(Pin::pin,Pin::select) && clean;
            clean=put(Pin::pin,0) && clean;
        } else if (selected) clean=put(clockPort,PXIeClockControl);
        return check(false) && check(false) && clean;
    }
    void hold() {
        if (PXIeRingStopping(page)==1) {r.end=End::stop;return;}
        auto beat=PXIeRingCopied(page);
        const auto start=timer.nowUS();
        if (!beat || PXIeRingStopping(page)>1 || PXIeDuoCancelled(page) || PXIePFI1Active(page)) {
            r.fail(Fault::mailbox);return;
        }
        r.began=start;
        if (!drive()) return;
        r.active=timer.nowUS();
        r.armed=true;
        __atomic_store_n(&page->released,1u,__ATOMIC_RELEASE);
        auto last=start;
        for (;;) {
            const auto now=timer.nowUS();
            if (now<last || now<start) {r.fail(Fault::timer);break;}
            r.elapsed=now-start;
            if (PXIeRingStopping(page)>1 || PXIeDuoCancelled(page) || PXIePFI1Active(page)!=1) {
                r.fail(Fault::mailbox);break;
            }
            if (PXIeRingStopping(page)) {r.end=End::stop;break;}
            if (now-last>=leaseUS) {r.end=End::heartbeat;break;}
            if (r.elapsed>=PXIePanelOutputUS) {r.end=End::finished;break;}
            const auto changed=PXIeRingCopied(page);
            if (changed!=beat) {last=now;beat=changed;}
            if (r.polls>=maxPolls) {r.fail(Fault::timer);break;}
            timer.delayUS(tickUS);
            ++r.polls;
            if (!check(true)) break;
        }
    }
    bool run() {
        if (!page || !next(r.token,uint32_t(r.token)-1) || !decoded(0) ||
            r.fault!=Fault::none || r.before || r.writes || selected) return false;
        pci->ConfigurationWrite16(4,2);
        if ((r.before=idle() && check(false))) {
            hold();
            r.released=shutdown();
            if (r.armed) r.off=timer.nowUS();
            __atomic_store_n(&page->released,0u,__ATOMIC_RELEASE);
            r.after=idle();
        }
        if (present()) {
            pci->ConfigurationWrite16(4,0);
            r.restored=decoded(0);
        }
        return r.clean() || r.fail(Fault::restore);
    }
};
} // namespace topaz::panelOutput
