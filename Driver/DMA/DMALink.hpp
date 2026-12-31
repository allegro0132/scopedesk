#pragma once
#include "DMAStreamRoute.hpp"
#include "DMAPayload.hpp"
#include "../../Shared/Headers/BulkFlow.h"

namespace topaz::dma { struct Stamp; template<unsigned> struct EventBatch; using RecordEvents=EventBatch<2>; }

// The default test only fetches a finite list. A compile-time transfer
// policy may use the same isolated engine, stop and unmap sequence.
// The same state machine runs against PCIDriverKit and the fault-injection bus.
namespace topaz::dma {
template<bool blocks,bool routed=false,bool ring=false,bool wrappedAnchor=false,unsigned slots=PXIeRecordSegments,bool doubled=false,bool bulk=false,int large=0,unsigned focused=0,bool resident=false> struct WaveTransfer;
using Wave = WaveTransfer<false>;
using CrossWave = WaveTransfer<false,true>;
using AnalogAnchorWave = WaveTransfer<false,true,false,true>;
using DepthWave = WaveTransfer<true,true>;
using StreamWave = WaveTransfer<true>;
using RingWave = WaveTransfer<true,false,true>;
using DoubleWave = WaveTransfer<true,false,true,false,2,true>;
using BulkWave = WaveTransfer<true,false,true,false,2,false,true>;
using LargeWave = WaveTransfer<true,false,true,false,2,false,true,true>;
}
namespace topaz::dma::link {
constexpr uint32_t err = 1u<<27, last = 1u<<26, done = 1u<<15, ready = 1u<<14;
constexpr uint32_t controlMask = 0x0e008003, all = 0xffff;
constexpr uint32_t waveOff = 0x40402, stampOff = 0x402;
constexpr uint32_t empty = 1u<<18;
constexpr bool stampIdle(uint32_t v) { return (v&~empty)==stampOff; }
constexpr uint32_t maxLoops = 2048, limitUS = 50000;
enum class Fault : uint32_t {
    none, context, command, allocation, prepare, layout, list, decode, snapshot, stream,
    channel, control, address, master, active, fetch, timeout, disconnect, stop, count,
    disable, erase, restore, complete, corrupt, offline, width, revert,
    prerequisite, transfer, drain, source, payload
};
enum class Phase : uint32_t {
    entry, buffers, identity, isolate, install, enable, fetch, halt, disable, clear, restore, unmap, finish,
    configure, transfer, reset, source, validate
};
enum Flags : uint32_t {
    enabled = 1, started = 2, fetched = 4, halted = 8, disabled = 16, cleared = 32,
    restored = 64, intact = 128, retained = 256, requested = 512, wideMode = 1024, reverted = 2048
};
constexpr uint32_t success = enabled|started|fetched|halted|disabled|cleared|restored|intact|requested;

constexpr uint32_t originalMode=0x19990010, modeMA=originalMode|0x4000, modeLA=modeMA|0x8000;
constexpr uint32_t ioMaster=modeLA|0x80000000u;
// Only the head is programmed by the CPU. CMAR and the successor's address
// are independent challenges whose expected answers are in the head itself.
enum Evidence : uint32_t {
    rise=1, target=2, nullLink=4, nullLength=8, successor=16, length48=32, linkReady=64,
    unchanged=128, headLength=256, changeMA=512
};
inline bool proof(uint32_t bits) {
    return (bits & target) || (bits & (successor|length48))==(successor|length48) ||
        (bits & (rise|nullLink|nullLength|linkReady))==(rise|nullLink|nullLength|linkReady);
}

struct Result {
    bool attempted = false, finished = false, wide = false;
    Fault fault = Fault::none;
    Phase phase = Phase::entry, failedAt = Phase::entry;
    uint32_t flags = 0, code = 0, elapsed = 0, masterUS = 0;
    uint32_t prepared = 0, completed = 0, reads = 0, writes = 0;
    uint32_t offset = 0, value = 0, isolated = 0, finalMask = 0;
    uint32_t op[3]{}, state[3]{}, waves = 0, stamps = 0;
    uint32_t evidence = 0, fetchPolls = 0, stopPolls = 0;
    uint32_t control = 0, errorAt = 0, errorValue = 0;
    uint32_t snapshotIssues=0, idleWave=missing, idleStamp=missing, idleStopped=0;
    uint64_t count = UINT64_MAX;

    bool begin() {
        if (attempted) return false;
        attempted = true;
        return true;
    }
    bool fail(Fault f) {
        if (fault == Fault::none) {
            fault = f;
            failedAt = phase;
            errorAt = offset;
            errorValue = value;
        }
        return false;
    }
    bool closed(bool waveReadout=false) const {
        return attempted && finished && phase == Phase::finish && fault == Fault::none && code == 0 &&
            flags == (wide ? (success|wideMode|reverted) : success) &&
            prepared == (wide ? 3u : 2u) && completed == prepared && isolated == all && finalMask == all &&
            (!wide || proof(evidence)) &&
            (waves == waveOff || (waveReadout && waves==stampOff)) && stampIdle(stamps) && evidence;
    }
    bool ok() const { return closed() && !count; }
    void meta(uint64_t *v) const {
        static_assert(PXIeLinkScalars == 16);
        v[PXIeLinkResult] = pair(uint32_t(fault),uint32_t(fault == Fault::none ? phase : failedAt));
        v[PXIeLinkFlags] = pair(flags,ok());
        v[PXIeLinkMaps] = pair(prepared,completed);
        v[PXIeLinkTiming] = pair(elapsed,masterUS);
        v[PXIeLinkIO] = pair(reads,writes);
        v[PXIeLinkFault] = pair(errorAt,errorValue);
        v[PXIeLinkStopped] = pair(isolated,finalMask);
        v[PXIeLinkControls] = control;
        v[PXIeLinkBefore] = pair(op[0],state[0]);
        v[PXIeLinkActive] = pair(op[1],state[1]);
        v[PXIeLinkFinal] = pair(op[2],state[2]);
        v[PXIeLinkCount] = count;
        v[PXIeLinkStreams] = pair(waves,stamps);
        v[PXIeLinkEvidence] = evidence;
        v[PXIeLinkPolls] = pair(fetchPolls,stopPolls);
        v[PXIeLinkStatus] = code;
    }
};

// Diagnose the normal 42-read admission gate from its existing snapshot.
// lastOffset alone is the end of a survey, not the rejected observation.
inline uint32_t idleIssues(const Report &s, bool afterReadout=false) {
    uint32_t issues=0;
    if (s.reads!=42) issues|=1u;
    if (s.addressMode!=originalMode) issues|=2u;
    if (afterReadout ? !stampIdle(s.stream[0]):s.stream[0]!=waveOff) issues|=4u;
    if (!stampIdle(s.stream[1])) issues|=8u;
    for (unsigned i=0;i<4;++i) if (s.scarab[i]) issues|=16u<<i;
    if ((s.status[0]&4095)!=1) issues|=256u;
    if ((s.status[1]&4095)!=2) issues|=512u;
    if ((s.active^s.stopped)!=all) issues|=1024u;
    if (afterReadout && (s.active || s.stopped!=all)) issues|=2048u;
    if (afterReadout && ((s.status[0]|s.status[1])&(err|last))) issues|=4096u;
    return issues;
}
inline bool idle(const Report &s, bool afterReadout=false) {
    return idleIssues(s,afterReadout)==0;
}
inline bool acceptable(const Report &s) {
    return s.ok() && idle(s) && s.flags == 0x99 && !s.mask64 && s.segments[0] == 1 &&
        s.segments[1] == 1 && s.linkBytes[0] == 32 && s.linkBytes[1] == 32;
}

// Do not read a prepared mapping. All data descriptors, including both
// segments in the terminal link, are confined to a single checked input mapping.
struct Pages {
    Mapping data[3]{};
    uint8_t headers[2][linkLimit]{};
    unsigned count=2;
    unsigned extent=page;
    bool doubleWindow=false,bulkWindow=false;
    int largeWindow=PXIeSweep512K;
    // No grant reaches the terminal link. Separately verify all bytes
    // outside the grant, including the two unmodified 1 KiB tail entries.
    unsigned headBytes() const {return largeWindow==PXIeSweep8M ? unsigned(PXIeEightHeadBytes):largeWindow ? unsigned(PXIeLargeHeadBytes):bulkWindow ? unsigned(PXIeBulkHeadBytes):
        doubleWindow ? unsigned(PXIeDoubleHeadBytes):extent/2;}
    static_assert(PXIePairBufferWindow==7040256 && PXIeEightHeadBytes-PXIePairBufferWindow==1346304);
    static_assert(PXIeEightWindowBytes==7864576 && PXIeEightHeadBytes-PXIeEightWindowBytes==521984 &&
                  PXIeEightBufferBytes-PXIeEightHeadBytes==2048);
    static_assert(PXIeLargeWindowBytes==1966336 && PXIeLargeHeadBytes-PXIeLargeWindowBytes==128768 &&
                  PXIeLargeBufferBytes-PXIeLargeHeadBytes==2048);
    static_assert(PXIeBulkWindowBytes==491776 && PXIeBulkHeadBytes-PXIeBulkWindowBytes==30464 &&
                  PXIeBulkBufferBytes-PXIeBulkHeadBytes==2048);
    static_assert(PXIeDoubleHeadBytes==63488 && PXIeDoubleHeadBytes-PXIeDoubleWindowBytes==
                  PXIeWaveBufferBytes/2-PXIeStreamWindowBytes && PXIeDoubleWindowBytes%128==0);
    unsigned first() const { return count-1; }
    bool build(unsigned i) {
        auto *bytes = headers[i-1];
        if (count==2) return pxie::encodeFiniteLinks(bytes,linkLimit,0,linkLimit,false,false,
                                                     data[0].parts,1,page);
        if (i==1) {
            const auto offset=headBytes(),part=(extent-offset)/2;
            const pxie::Segment tail[]={{iova(0)+offset,part},{iova(0)+offset+part,part}};
            return pxie::encodeFiniteLinks(bytes,linkLimit,0,linkLimit,true,true,tail,2,2*part);
        }
        // Same format as NI's 0x354b30. Prepare the terminal link first,
        // so its device address is known before preparing the head.
        pxie::putLE64(bytes,48);
        pxie::putLE64(bytes+8,iova(1));
        pxie::putLE64(bytes+16,headBytes());
        pxie::putLE64(bytes+24,iova(0));
        return true;
    }
    static uint8_t canary(unsigned j) { return payload::canary(j); }
    uint32_t iova(unsigned i) const { return uint32_t(data[i].parts[0].address); }

    template<class Backend>
    bool prepare(Backend &backend, Result &r) {
        count=r.wide?3u:2u;
        if (largeWindow) {
            if (!bulkWindow || doubleWindow || !r.wide ||
                (largeWindow!=PXIeSweep2M && largeWindow!=PXIeSweep8M) ||
                extent!=(largeWindow==PXIeSweep8M ? PXIeEightBufferBytes:PXIeLargeBufferBytes)) return r.fail(Fault::layout);
        } else if (bulkWindow) {
            if (doubleWindow || !r.wide || extent!=PXIeBulkBufferBytes) return r.fail(Fault::layout);
        } else if ((doubleWindow || extent>page) && (!r.wide || extent!=PXIeWaveBufferBytes)) {
            return r.fail(Fault::layout);
        }
        for (unsigned i=0; i<count; ++i) {
            auto &m = data[i];
            const unsigned length=(!i && extent>page) ? extent : page;
            m.capacity=length;
            r.code = backend.allocate(i,i!=0,m);
            if (r.code || !m.bytes || m.capacity!=length) return r.fail(Fault::allocation);
            for (unsigned k=0; k<i; ++k) {
                const auto a = uintptr_t(m.bytes), b = uintptr_t(data[k].bytes);
                if (a>=b ? a-b<data[k].capacity : b-a<m.capacity) return r.fail(Fault::layout);
            }
            if (i && !build(i)) return r.fail(Fault::list);
            if (!i) payload::fill(m.bytes,length);
            else {
                __builtin_memcpy(m.bytes,headers[i-1],linkLimit);
                __builtin_memset(m.bytes+linkLimit,0,length-linkLimit);
            }
            r.code = backend.prepare(i,m);
            if (m.prepared) ++r.prepared;
            if (r.code || !m.prepared) return r.fail(Fault::prepare);
            if (m.capacity!=length || m.count!=1 || m.flags!=(i?2u:1u) || !m.valid(i!=0) || (m.parts[0].address & (page-1)) ||
                !pxie::fitsAddress(m.parts[0].address,length,false))
                return r.fail(Fault::layout);
            for (unsigned k=0; k<i; ++k)
                if (!m.disjoint(data[k])) return r.fail(Fault::layout);
        }
        return true;
    }

    template<class Backend>
    void release(Backend &backend, Result &r, uint32_t payloadBytes=0) {
        bool clean = true;
        for (unsigned remaining=count; remaining; --remaining) {
            const unsigned i=remaining-1;
            auto &m = data[i];
            if (!m.prepared) continue;
            const auto rc = backend.complete(unsigned(i));
            if (rc) {
                if (!r.code) r.code = rc;
                r.fail(Fault::complete);
                clean = false;
                continue;
            }
            m.prepared = false;
            ++r.completed;
            if (i) clean&=payload::linkIntact<page>(m.bytes,headers[i-1]);
            else clean&=payload::guardIntact(m.bytes,payloadBytes,extent>page ? extent:page);
        }
        if (!clean) r.fail(Fault::corrupt);
        else if (r.completed==count) r.flags |= intact;
        if (r.completed != r.prepared) r.flags |= retained;
    }
};

struct Quiet {
    static constexpr unsigned engine = 1, limit = 0;
};

// Preparation is timed separately from bus mastering. A specialization
// may cover the fixed settling delays of a longer pre-DMA acquisition.
template<class Flow> inline constexpr uint32_t prepareLimitUS=500000;
// A flow whose wait depends on the requested record may add to it. This
// covers only the time before bus mastering, like the constant above.
template<class Flow,class=void> struct PrepareExtra {
    static uint64_t us(const Flow *) {return 0;}
};
template<class Flow> struct PrepareExtra<Flow,decltype(void(static_cast<const Flow *>(nullptr)->prepareExtraUS()))> {
    static uint64_t us(const Flow *flow) {return flow ? flow->prepareExtraUS():0;}
};
template<class PCI, class Timer, class Backend, class Flow = Quiet>
class Test {
    friend Flow;
    template<bool,bool,bool,bool,unsigned,bool,bool,int,unsigned,bool> friend struct topaz::dma::WaveTransfer; // shared engine-1 transfer
    template<unsigned> friend struct topaz::dma::EventBatch;
    friend struct topaz::dma::Stamp; // shared time-stamp priming and reset
    friend struct topaz::dma::StreamRoute<Flow::engine>;
    Flow *flow;
    static_assert(Flow::engine == 1 || Flow::engine == 2);
    static constexpr bool bulkPage=Flow::limit==PXIeBulkWindowBytes ||
        Flow::limit==PXIeLiveRefMediumBytes || Flow::limit==PXIeLiveRefLongBytes;
    static_assert(Flow::limit<=PXIeWaveBufferBytes || (Flow::engine==1 && (bulkPage || Flow::limit==PXIeLargeWindowBytes || Flow::limit==PXIeEightWindowBytes || Flow::limit==PXIePairBufferWindow)));
    static constexpr uint32_t base = 0x2000 + Flow::engine*256;
    PCI *pci;
    uint8_t bar;
    Timer &timer;
    Backend &backend;
    Result &r;
    Pages pages{};
    bool installed = false, modeChanged = false, ioSelected = false;
    uint64_t oldMA = 0;
    uint64_t start = 0, masterStart = 0;

    static uint32_t us(uint64_t t) { return t>UINT32_MAX ? UINT32_MAX : uint32_t(t); }
    bool command(uint16_t target) {
        uint16_t cmd = 0xffff;
        pci->ConfigurationRead16(4,&cmd);
        r.offset = 4; r.value = cmd;
        return cmd==target;
    }
    bool set(uint16_t target) {
        pci->ConfigurationWrite16(4,target);
        return command(target);
    }
    bool get(uint32_t a, uint32_t &v) {
        v = missing;
        pci->MemoryRead32(bar,a,&v);
        ++r.reads;
        r.offset = a;
        // Neither normal nor failure reports may disclose an IOVA.
        r.value = a==base+0x38 || a==base+0x3c || a==base+0x48 || a==base+0x4c ? 0 : v;
        return v!=missing || r.fail(Fault::disconnect);
    }
    void put(uint32_t a, uint32_t v) {
        pci->MemoryWrite32(bar,a,v);
        ++r.writes;
    }
    bool streams() {
        if (!get(0x24800,r.waves)) return false;
        if constexpr (Flow::engine==1 && Flow::limit) {
            if (!flow->standby(r.waves) || !get(0x26800,r.stamps) || !stampIdle(r.stamps))
                return r.fail(Fault::stream);
            return true;
        }
        if (r.waves!=waveOff) {
            if constexpr (Flow::limit) {
                if (!flow->afterReadout() || !stampIdle(r.waves)) return r.fail(Fault::stream);
            } else return r.fail(Fault::stream);
        }
        if (!get(0x26800,r.stamps)) return false;
        if constexpr (Flow::limit && Flow::engine==2)
            return flow->beforeFetch(*this,r.stamps) || r.fail(Fault::stream);
        return stampIdle(r.stamps) || r.fail(Fault::stream);
    }
    bool checkAll(uint32_t &mask) {
        for (unsigned i=0; i<16; ++i) {
            uint32_t op;
            if (!get(0x2058+i*256,op) || (op&3)!=2) return r.fail(Fault::channel);
            if (!get(0x2054+i*256,r.control) || (r.control&controlMask)!=2)
                return r.fail(Fault::control);
            mask |= 1u<<i;
        }
        return true;
    }
    bool address(uint32_t addr, uint32_t size) {
        pci->MemoryWrite64(bar,base+0x48,addr);
        ++r.writes;
        put(base+0x50,size);
        uint32_t v;
        return get(base+0x48,v) && (v & ~7u)==addr && get(base+0x4c,v) && !v &&
            get(base+0x50,v) && (v & ~7u)==size;
    }
    bool mode(uint32_t value) {
        uint32_t v;
        put(0xa4,value);
        return get(0xa4,v) && v==value;
    }
    bool readAddress(uint32_t address,uint64_t &v) {
        uint32_t lo,hi;
        if (!get(address,lo) || !get(address+4,hi)) return false;
        v=pair(lo,hi);
        return true;
    }
    bool observe(uint32_t &bits) {
        uint64_t ma,la;
        uint32_t size;
        if (!readAddress(base+0x38,ma) || !readAddress(base+0x48,la) || !get(base+0x50,size)) return false;
        la &= ~uint64_t(7);
        size &= ~7u;
        bits = 0;
        if (r.state[1]&ready) {
            bits|=linkReady;
            if (!(r.state[0]&ready)) bits|=rise;
        }
        if (ma!=oldMA) {
            bits|=changeMA;
            if (ma==pages.iova(0)) bits|=target;
        }
        if (!la) bits|=nullLink;
        if (!size) bits|=nullLength;
        if (la==pages.iova(1)) bits|=successor;
        if (size==48) bits|=length48;
        if (la==pages.iova(2)) bits|=unchanged;
        if (size==32) bits|=headLength;
        return true;
    }
    bool engine(unsigned n) {
        if (!get(base+0x58,r.op[n]) || !get(base+0x60,r.state[n])) return false;
        return (r.state[n]&4095)==Flow::engine || r.fail(Fault::channel);
    }
    bool prepare() {
        r.phase = Phase::identity;
        if (!set(2)) return r.fail(Fault::decode);
        Report s;
        auto error = snapshot(pci,bar,timer,start,s);
        r.reads += s.reads;
        r.offset = s.lastOffset; r.value = s.last;
        bool afterReadout=false;
        if constexpr (Flow::limit) afterReadout=flow->afterReadout();
        if (error!=Error::none) return r.fail(Fault::snapshot);
        r.snapshotIssues=idleIssues(s,afterReadout);
        r.idleWave=s.stream[0]; r.idleStamp=s.stream[1]; r.idleStopped=s.stopped;
        if (r.snapshotIssues) return r.fail(Fault::snapshot);
        r.phase = Phase::isolate;
        // NI 0x353cd0 initializes CHCR/CHOR/CHCR to 1/2/2. Before the
        // first bus-master grant, force this for *every* engine on this card.
        for (unsigned i=0; i<16; ++i) {
            put(0x2054+i*256,1);
            put(0x2058+i*256,2);
            put(0x2054+i*256,2);
        }
        if (!checkAll(r.isolated) || !streams() || !engine(0)) return false;
        if ((r.op[0]&3)!=2 || (r.state[0]&(err|last|done))) return r.fail(Fault::channel);
        if (!command(2)) return r.fail(Fault::command);
        if constexpr (Flow::limit) {
            r.phase = Phase::configure;
            if (!flow->configure(*this)) return r.fail(Fault::prerequisite);
        }
        r.phase = Phase::install;
        if (r.wide) {
            uint32_t initial;
            if (!get(0xa4,initial) || initial!=originalMode) return r.fail(Fault::width);
            modeChanged = true;
            if (!mode(modeMA) || !mode(modeLA)) return r.fail(Fault::width);
            r.flags|=wideMode;
            if (!readAddress(base+0x38,oldMA)) return false;
        }
        installed = true;
        if (!address(pages.iova(pages.first()),32)) return r.fail(Fault::address);
        uint32_t activeMode;
        if (!get(0xa4,activeMode) || activeMode!=(r.wide ? modeLA : originalMode) || !streams() || !command(2))
            return r.fail(Fault::stream);
        if constexpr (Flow::limit) {
            // Separate the stream-request gate from PCI bus mastering.
            // The inactive-fetch test never sets this bit.
            ioSelected=true;
            if (!mode(ioMaster)) return r.fail(Fault::width);
            flow->gate(true);
        }
        if (!backend.online() || timer.nowUS()-start>=prepareLimitUS<Flow>+PrepareExtra<Flow>::us(flow)) return r.fail(Fault::offline);
        return true;
    }

    bool fetch() {
        r.phase = Phase::enable;
        r.flags |= requested;
        masterStart = timer.nowUS();
        if (!set(6)) return r.fail(Fault::master);
        r.flags |= enabled;
        if (!backend.online() || !streams()) return r.fail(Fault::offline);
        r.phase = Phase::fetch;
        r.flags |= started;
        put(base+0x58,5); // Clear TTC and start. Neither stream has credit.
        for (unsigned i=0; i<maxLoops; ++i) {
            ++r.fetchPolls;
            if (!engine(1)) return false;
            if ((r.op[1]&3)!=1 || r.state[1]&(err|last|done)) return r.fail(Fault::active);
            if (!backend.online()) return r.fail(Fault::offline);
            if (timer.nowUS()-masterStart>=limitUS) break;
            if (r.wide) {
                if (!observe(r.evidence)) return false;
                // Require repeated observations. A transient ready bit or
                // arbitrary change of the pointers is insufficient.
                if (proof(r.evidence)) {
                    timer.pause();
                    uint32_t next = 0;
                    if (!streams() || !engine(1) || (r.op[1]&3)!=1 || r.state[1]&(err|last|done) ||
                        !observe(next) || !backend.online()) return r.fail(Fault::fetch);
                    if (timer.nowUS()-masterStart>=limitUS) break;
                    if (proof(next & r.evidence)) {
                        r.evidence = next & r.evidence;
                        r.flags |= fetched;
                        return true;
                    }
                }
            } else if (r.state[1]&ready) {
                uint32_t v;
                // Some implementations keep Link_Ready high from reset.
                // Require either a transition or evidence from the processor.
                if (!(r.state[0]&ready)) r.evidence |= 1;
                if (!get(base+0x38,v)) return false;
                if (v==pages.iova(0)) r.evidence |= 2;
                if (!get(base+0x48,v)) return false;
                if (!(v&~7u)) r.evidence |= 4;
                if (!get(base+0x50,v)) return false;
                if (!(v&~7u)) r.evidence |= 8;
                if (r.evidence) {
                    if (!streams() || !engine(1) || (r.op[1]&3)!=1 ||
                        (r.state[1]&(ready|err|last|done))!=ready) return r.fail(Fault::fetch);
                    r.flags |= fetched;
                    return true;
                }
            }
            timer.pause();
        }
        return r.fail(Fault::timeout);
    }
    void stop() {
        r.phase = Phase::halt;
        put(base+0x58,2);
        const uint64_t begin = timer.nowUS();
        for (unsigned i=0; i<maxLoops; ++i) {
            ++r.stopPolls;
            if (!engine(2)) break;
            if ((r.op[2]&3)==2 && (r.state[2]&done) && !(r.state[2]&err)) {
                r.flags |= halted;
                uint32_t lo,hi;
                if (get(base+0xa0,lo) && get(base+0xa4,hi)) {
                    r.count = pair(lo,hi);
                    if constexpr (Flow::limit) {
                        uint64_t again;
                        if (!readAddress(base+0xa0,again) || again!=r.count ||
                            r.count>Flow::limit || !flow->countOK(r.count)) r.fail(Fault::count);
                    } else if (r.count) r.fail(Fault::count);
                }
                return;
            }
            if (timer.nowUS()-begin>=limitUS || (r.state[2]&err)) break;
            timer.pause();
        }
        r.fail(Fault::stop);
    }
    void cleanup() {
        bool resetOK = true;
        if constexpr (Flow::limit) {
            r.phase = Phase::reset;
            resetOK = flow->reset(*this);
            if (!resetOK) r.fail(Fault::drain);
        }
        if (r.flags&started) stop();
        if (r.flags&requested) {
            r.phase = Phase::disable;
            if (set(2)) r.flags |= disabled;
            else r.fail(Fault::disable);
            r.masterUS = us(timer.nowUS()-masterStart);
        }
        const bool quiet = resetOK && (!(r.flags&started) || (r.flags&halted));
        const bool off = !(r.flags&requested) || (r.flags&disabled);
        bool gateOff = true;
        if constexpr (Flow::limit) {
            if (ioSelected) {
                gateOff = off && command(2) && mode(modeLA);
                if (gateOff) flow->gate(false);
                else r.fail(Fault::revert);
            }
        }
        if (installed && quiet && off && command(2)) {
            r.phase = Phase::clear;
            if (address(0,0)) r.flags |= cleared;
            else r.fail(Fault::erase);
            if (checkAll(r.finalMask)) streams();
        }
        if (modeChanged) {
            // Never alter address width until all engines are stopped and
            // bus mastering is off. Failed restoration blocks further tests.
            if (quiet && off && gateOff && command(2) && (installed ? r.finalMask==all : checkAll(r.finalMask)) &&
                mode(originalMode)) r.flags|=reverted;
            else r.fail(Fault::revert);
        }
        if constexpr (Flow::limit) {
            r.phase = Phase::source;
            if (!quiet || !off || !command(2) || !flow->restore(*this)) r.fail(Fault::source);
        }
        r.phase = Phase::restore;
        if (set(0)) r.flags |= restored;
        else r.fail(Fault::restore);
        if (installed && !(r.flags&cleared)) r.fail(Fault::erase);
        if (!quiet || !gateOff || !(r.flags&restored) || (installed && !(r.flags&cleared))) {
            r.flags |= retained;
            return;
        }
        r.phase = Phase::unmap;
        const auto bytes = r.count<=Flow::limit ? uint32_t(r.count) : 0u;
        pages.release(backend,r,bytes);
        if constexpr (Flow::limit) {
            r.phase = Phase::validate;
            if ((r.flags&intact) && bytes && !flow->validate(pages.data[0].bytes,bytes))
                r.fail(Fault::payload);
        }
    }
public:
    Test(PCI *p,uint8_t b,Timer &t,Backend &m,Result &res,Flow *action=nullptr) :
        flow(action),pci(p),bar(b),timer(t),backend(m),r(res) {}
    void run(bool valid) {
        if (!r.attempted || r.finished) return;
        r.finished = true;
        if (!valid || (Flow::limit && (!flow || !r.wide)) || !backend.online()) { r.fail(Fault::context); return; }
        start = timer.nowUS();
        if (!command(0)) { r.fail(Fault::command); return; }
        r.phase = Phase::buffers;
        if constexpr (Flow::limit) {
            static_assert((Flow::extent<=page || (Flow::engine==1 && (Flow::extent==PXIeWaveBufferBytes ||
                          (bulkPage && Flow::extent==PXIeBulkBufferBytes) ||
                          ((Flow::limit==PXIeEightWindowBytes || Flow::limit==PXIePairBufferWindow) && Flow::extent==PXIeEightBufferBytes) ||
                          (Flow::limit==PXIeLargeWindowBytes && Flow::extent==PXIeLargeBufferBytes)))) &&
                          Flow::extent>=Flow::limit && Flow::extent%32==0);
            if constexpr (Flow::limit==PXIeDoubleWindowBytes) {
                static_assert(Flow::engine==1 && Flow::extent==PXIeWaveBufferBytes);
                pages.doubleWindow=true;
            }
            if constexpr (Flow::limit==PXIeEightWindowBytes || Flow::limit==PXIePairBufferWindow) {
                static_assert(Flow::engine==1 && Flow::extent==PXIeEightBufferBytes);
                pages.bulkWindow=true;
                pages.largeWindow=PXIeSweep8M;
            } else if constexpr (Flow::limit==PXIeLargeWindowBytes) {
                static_assert(Flow::engine==1 && Flow::extent==PXIeLargeBufferBytes);
                pages.bulkWindow=true;
                pages.largeWindow=PXIeSweep2M;
            } else if constexpr (bulkPage) {
                static_assert(Flow::engine==1 && Flow::extent==PXIeBulkBufferBytes);
                pages.bulkWindow=true;
            }
            pages.extent=Flow::extent;
        }
        if (!pages.prepare(backend,r)) {
            if (command(0)) {
                r.flags |= restored;
                pages.release(backend,r);
            } else r.flags |= retained;
        } else if (!command(0)) {
            r.flags |= retained;
            r.fail(Fault::command);
        } else {
            if (prepare() && fetch()) {
                if constexpr (Flow::limit) {
                    r.phase = Phase::transfer;
                    if (!flow->transfer(*this)) r.fail(Fault::transfer);
                }
            }
            cleanup();
        }
        r.elapsed = us(timer.nowUS()-start);
        r.phase = Phase::finish;
    }
};
} // namespace topaz::dma::link
