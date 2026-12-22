#pragma once
#include "DMALink.hpp"
#include "../Topaz/TopazFifo.hpp"

// One digital calibration pulse. Waveform streaming, DRAM, analog switching,
// clock changes, PFI routing and interrupt generation are outside this test.
namespace topaz::dma {
inline uint64_t readLE64(const uint8_t *data) {
    uint64_t x = 0;
    for (unsigned i=0; i<8; ++i) x |= uint64_t(data[i])<<(8*i);
    return x;
}

struct Stamp {
    bool afterReadout() const { return false; }
    static constexpr unsigned engine = 2, limit = 40, extent = 64;
    static constexpr uint32_t timing = 0x20184, event = 0x2024c;
    static constexpr uint32_t stream = 0x26800, remaining = 0x26810, packet = 0x26818;
    static constexpr uint32_t expect = 0x60202004;
    static constexpr uint32_t transferMask = 0x470f, running = 0x101;
    enum Mark : uint32_t {
        setup=1, limited=2, live=4, armed=8, pulsed=16, forced=32, drained=64,
        resetOK=128, fifoOK=256, restored=512, valid=1024, tdc=2048, gateOn=4096, gateOff=8192, path=16384
    };
    static constexpr uint32_t success = (16383 ^ forced ^ tdc) | path;
    link::Result bus;
    StreamRoute<engine> route;
    uint32_t flags=0, timingOld=missing, eventOld=missing, sizeOld=missing, sizeRead=missing, left=missing;
    uint32_t streamRun=missing, streamEnd=missing, before=missing, arm=missing, complete=missing;
    uint32_t after=missing, samples=0, observed=0, polls=0, resetPolls=0, sourceRead=missing;
    uint32_t fifoWrites=0, status=missing, changed=0;
    uint64_t words[limit/8]{};
    uint64_t hostBeginUS=0, hostEndUS=0;
    uint32_t prefix=0, committed=0;
    uint32_t primePolls=0, beforeGrant=missing, afterGrant=missing;
    uint32_t firstAfter=missing, lastAfter=missing, primedStatus=missing;
    uint32_t initialGate=missing, finalGate=missing, pulseState=missing, pulseEvidence=0;
    bool primed=false;
    // A producer error can coexist with an earlier timeout. Preserve
    // this evidence even though link::Result keeps the first fault.
    bool drainError=false;
    // Only used by a deferred event capture. The stream may accumulate
    // device-side events but must have no transfer credit before grant().
    uint32_t zeroCreditChecks=0;
    bool standby(uint32_t value) const {
        return primed ? (value&~0x40000u)==0x401 : link::stampIdle(value);
    }
    template<class IO>
    bool beforeFetch(IO &io,uint32_t value) const {
        if (!zeroCreditChecks || !primed) return standby(value);
        uint32_t credit;
        return zeroCreditChecks==4 && (value&transferMask)==running &&
            io.get(remaining,credit) && !credit;
    }
    void gate(bool on) { flags|=on ? gateOn : gateOff; }
    bool streamTouched=false, configTouched=false, sourceTouched=false, fifoTouched=false, sizeTouched=false;

    bool begin() {
        if (!bus.begin()) return false;
        bus.wide = true;
        return true;
    }
    static bool sane(uint64_t n) { return n && n<=limit && !(n&7); }
    bool countOK(uint64_t count) const {
        return sane(count) && observed==count && left==limit-count;
    }
    bool ok() const {
        return route.verified() && bus.wide && bus.closed() && countOK(bus.count) &&
            (flags & ~(forced|tdc))==success && samples==fifo::count &&
            fifoWrites==(flags&forced ? 5u : 4u) && changed==observed/8 &&
            bus.masterUS<link::limitUS && primePolls && beforeGrant==0 &&
            afterGrant>=limit-8 && afterGrant<=limit && firstAfter<=limit-prefix &&
            lastAfter==left && initialGate==link::ioMaster && finalGate==link::ioMaster;
    }
    void meta(uint64_t *v) const {
        bus.meta(v);
        v[PXIeLinkFlags]=pair(bus.flags,ok());
    }
    void details(uint64_t *v) const {
        static_assert(PXIeStampScalars==16);
        v[PXIeStampStatus]=pair(flags,ok());
        v[PXIeStampModes]=pair(timingOld,eventOld);
        v[PXIeStampLimits]=pair(sizeOld,left);
        v[PXIeStampActive]=pair(streamRun,status);
        v[PXIeStampReset]=pair(streamEnd,resetPolls);
        v[PXIeStampSource]=pair(sourceRead,sizeRead);
        v[PXIeStampArm]=pair(before,arm);
        v[PXIeStampDone]=pair(complete,after);
        v[PXIeStampFIFO]=pair(samples,fifoWrites);
        v[PXIeStampCount]=pair(observed,changed);
        v[PXIeStampPolls]=pair(polls,prefix|(committed<<8));
        v[PXIeStampLast]=pair(bus.errorAt,bus.errorValue);
        for (unsigned i=0; i<4; ++i) v[PXIeStampWord0+i]=words[i];
    }
    void trace(uint64_t *v) const {
        v[0]=words[4];
        v[1]=pair(primePolls,primedStatus);
        v[2]=pair(beforeGrant,afterGrant);
        v[3]=pair(firstAfter,lastAfter);
        v[4]=pair(initialGate,finalGate);
        v[5]=pair(pulseState,pulseEvidence);
        v[6]=pair(route.old,route.selected);
        v[7]=pair(route.running,route.final);
        v[8]=hostBeginUS;
        v[9]=hostEndUS;
        for (unsigned i=10;i<PXIeStampScalars;++i) v[i]=0;
    }

    template<class IO>
    bool configure(IO &io) {
        uint32_t previous=missing, final=missing;
        if (!io.get(timing,timingOld) || (timingOld & ~4u) ||
            !io.get(event,eventOld) || (eventOld & ~2u) ||
            !io.get(fifo::statusReg,before) || before!=expect ||
            !io.get(fifo::configReg,previous) || previous ||
            !io.get(packet,sizeOld) || (sizeOld!=0 && sizeOld!=16) ||
            !io.backend.online()) return false;
        if (!route.prepare(io)) return false;
        // Only clear bit 2 if necessary. Never echo write-one commands.
        if (timingOld) {
            configTouched=true;
            io.put(timing,0);
            if (!io.get(timing,final) || final) return false;
        }
        fifoTouched=true;
        io.put(fifo::configReg,fifo::config);
        ++fifoWrites;
        if (!io.get(fifo::configReg,final) || final!=fifo::config) return false;
        sourceTouched=true;
        io.put(event,2);
        const auto start=io.timer.nowUS();
        io.timer.delayUS(1000);
        if (!io.get(event,sourceRead) || sourceRead!=2 || io.timer.nowUS()-start<1000 ||
            !io.backend.online()) return false;
        return prepareStream(io);
    }
    template<class IO>
    bool prepareStream(IO &io) {
        sizeTouched=true;
        io.put(packet,16);
        // NI sets this once without a read-after-write test. v18 read
        // zero before AND after. This field never grants transfer credits.
        if (!io.get(packet,sizeRead) || (sizeRead!=16 && (sizeOld || sizeRead))) return false;
        // NI k11299, role 4. Prepare an inactive stream BEFORE starting
        // the engine. Do not assume a reset empties the application FIFO.
        if (!io.command(2)) return false;
        streamTouched=true;
        io.put(stream,1);
        io.put(stream,0x200);
        const auto t=io.timer.nowUS();
        while (primePolls<512 && io.timer.nowUS()-t<10000) {
            ++primePolls;
            if (!io.get(stream,primedStatus)) return false;
            if ((primedStatus&0x700)==0x400) {
                uint32_t confirm;
                if (!io.get(stream,confirm) || (confirm&0x700)!=0x400 ||
                    (primedStatus|confirm)&0x4008 || !io.backend.online()) return false;
                io.put(stream,4);
                io.put(stream,0);
                primed=true;
                if (!io.get(stream,primedStatus) || !standby(primedStatus) ||
                    !io.get(remaining,left) || left) return false;
                flags|=setup;
                return true;
            }
            io.timer.pause();
        }
        return false;
    }
    template<class IO>
    bool active(IO &io) {
        return io.backend.online() && io.timer.nowUS()-io.masterStart<30000;
    }
    template<class IO>
    bool state(IO &io) {
        uint32_t wave,op,engineState;
        return active(io) && io.get(0x24800,wave) &&
            (wave==link::waveOff || (io.flow->afterReadout() && link::stampIdle(wave))) &&
            io.get(stream,status) && (status&transferMask)==running &&
            io.get(0x2258,op) && (op&3)==1 && io.get(0x2260,engineState) &&
            (engineState&(link::err|link::last|link::done|4095))==engine;
    }
    template<class IO>
    bool pollFIFO(IO &io,uint32_t &dst,bool done) {
        for (unsigned i=0;i<128 && active(io);++i) {
            if (!io.get(fifo::statusReg,dst) || (dst&~3u)!=expect) return false;
            if (done ? (dst&2)!=0 : (dst&3)==1) {
                uint32_t again;
                return io.get(fifo::statusReg,again) && again==dst;
            }
            if (!done && (dst&2)) return false;
            if (done && !(dst&1)) return false;
            if (done && i==15 && !(flags&forced)) {
                // The isolated comparator need not see a physical edge.
                // A forced FIFO edge does not prove a data path trigger.
                if (!active(io)) return false;
                io.put(fifo::statusReg,4);
                ++fifoWrites;
                flags|=forced;
            }
            io.timer.pause();
        }
        return false;
    }
    template<class IO>
    bool drain(IO &io) {
        if (!pollFIFO(io,complete,true)) return false;
        while (samples<fifo::count) {
            if (!active(io)) return false;
            uint32_t raw;
            ++samples; // A failed MMIO read may still consume a FIFO slot.
            if (!io.get(fifo::sampleReg,raw)) return false;
        }
        io.put(fifo::statusReg,1);
        ++fifoWrites;
        if (!io.get(fifo::statusReg,after) || after!=expect) return false;
        flags|=drained;
        return true;
    }
    template<class IO>
    bool openStream(IO &io) {
        uint64_t n=0;
        uint32_t mode;
        if (!active(io) || !primed || !route.check(io) || !io.get(0xa4,initialGate) || initialGate!=link::ioMaster ||
            !io.readAddress(0x22a0,n) || n || !io.get(stream,mode) || !beforeFetch(io,mode) ||
            !io.get(remaining,left) || left || !active(io)) return false;
        // NI k8846 starts the engine and stream with the additive counter
        // enabled at zero. Its IRQ setup is deliberately omitted here.
        if (!zeroCreditChecks) io.put(stream,0x100);
        if (!state(io) || !io.get(remaining,beforeGrant) || beforeGrant ||
            !io.readAddress(0x22a0,n) || n || !active(io)) return false;
        if (!zeroCreditChecks) streamRun=status;
        flags|=live;
        return true;
    }
    template<class IO>
    bool transfer(IO &io) {
        uint64_t n=0;
        if (!openStream(io)) return false;
        io.put(remaining,limit);
        if (!io.get(remaining,afterGrant) || (afterGrant!=limit && afterGrant!=limit-8) ||
            !state(io)) return false;
        flags|=limited;
        // Stream credits can be consumed ahead of system-memory writes.
        // Fence off at most one pre-event word. Require two matching
        // observations of BOTH counters, with no increase through ARM.
        io.timer.delayUS(500);
        if (!state(io) || !io.get(remaining,left) || left>afterGrant || (left!=limit && left!=limit-8) ||
            !io.readAddress(0x22a0,n) || n>limit-left || (n&7)) return false;
        prefix=limit-left;
        committed=uint32_t(n);
        io.timer.delayUS(500);
        if (!state(io) || !io.get(remaining,left) || left!=limit-prefix ||
            !io.readAddress(0x22a0,n) || n!=committed ||
            !io.get(fifo::statusReg,arm) || arm!=expect || !active(io)) return false;
        io.put(fifo::statusReg,2);
        ++fifoWrites;
        flags|=armed;
        if (!pollFIFO(io,arm,false) || !state(io) || !io.readAddress(0x22a0,n) || n!=committed ||
            !io.get(remaining,left) || left!=limit-prefix || !active(io)) return false;
        hostBeginUS=io.timer.nowUS();
        io.put(event,3);
        flags|=pulsed;
        if (!drain(io) || !active(io) || !io.get(remaining,firstAfter) ||
            firstAfter>limit-prefix || (firstAfter&7) ||
            !io.get(0xa4,finalGate) || finalGate!=link::ioMaster ||
            !io.get(0x2260,pulseState) || (pulseState&(link::err|link::last|link::done|4095))!=engine ||
            !io.observe(pulseEvidence)) return false;
        lastAfter=firstAfter;
        // Check the counter and remaining credits independently. An empty
        // stream, old data, or a forced FIFO edge is insufficient.
        for (; polls<1024 && active(io);) {
            ++polls;
            if (!state(io) || !io.readAddress(0x22a0,n) || n>limit || (n&7) ||
                !io.get(remaining,left) || left>lastAfter || (left&7)) return false;
            lastAfter=left;
            if (n) {
                observed=uint32_t(n);
                io.timer.pause();
                uint64_t again;
                if (!state(io) || !io.readAddress(0x22a0,again) || !io.get(remaining,left) ||
                    left>lastAfter || (left&7) || again<n || again>limit || (again&7)) return false;
                lastAfter=left;
                if (again==n && n>prefix && countOK(n)) {
                    hostEndUS=io.timer.nowUS();
                    return true;
                }
            }
            io.timer.pause();
        }
        return false;
    }
    template<class IO>
    bool reset(IO &io) {
        if (!streamTouched) return true;
        if (!io.command(2) && !io.command(6)) return false;
        io.put(stream,0);
        io.put(stream,0x200);
        const auto start=io.timer.nowUS();
        while (resetPolls<512 && io.timer.nowUS()-start<10000) {
            ++resetPolls;
            if (!io.get(stream,streamEnd)) return false;
            if ((streamEnd&0x700)==0x400) {
                uint32_t check;
                if (!io.get(stream,check) || (check&0x700)!=0x400) return false;
                if ((streamEnd|check)&0x4008) {
                    drainError=true;
                    bus.fail(link::Fault::stream);
                }
                io.put(stream,4);
                io.put(stream,0);
                io.put(stream,2);
                if (!io.get(stream,streamEnd) || !link::stampIdle(streamEnd) ||
                    !io.get(remaining,check) || check) return false;
                primed=false;
                flags|=resetOK;
                return true;
            }
            io.timer.pause();
        }
        return false;
    }
    template<class IO>
    bool restore(IO &io) {
        // Here BME is off and the channel is stopped. On a partial FIFO
        // capture finish only the already armed frame, never arm it again.
        bool clean=route.restore(io);
        uint32_t v=missing;
        if (fifoTouched) {
            if ((flags&armed) && !(flags&drained)) {
                if (!io.get(fifo::statusReg,v)) return false;
                if ((v&3)==1 && !(flags&forced)) {
                    io.put(fifo::statusReg,4);
                    ++fifoWrites;
                    flags|=forced;
                }
                for (unsigned i=0;i<64 && (v&3)==1;++i) {
                    io.timer.pause();
                    if (!io.get(fifo::statusReg,v)) return false;
                }
                if (v&2) {
                    if (!io.get(fifo::statusReg,v) || !(v&2)) return false;
                    for (;samples<fifo::count;++samples)
                        if (!io.get(fifo::sampleReg,v)) return false;
                    if (fifoWrites<((flags&forced)?4u:3u)) {
                        io.put(fifo::statusReg,1);
                        ++fifoWrites;
                    }
                }
                if (!io.get(fifo::statusReg,after) || after!=expect) clean=false;
            }
            io.put(fifo::configReg,0);
            ++fifoWrites;
            if (!io.get(fifo::configReg,v) || v) clean=false;
            if (clean) flags|=fifoOK;
        }
        if (sourceTouched) {
            io.put(event,eventOld);
            if (!io.get(event,v) || v!=eventOld) clean=false;
        }
        if (configTouched) {
            io.put(timing,timingOld);
            if (!io.get(timing,v) || v!=timingOld) clean=false;
        }
        if (sizeTouched) {
            io.put(packet,sizeOld);
            if (!io.get(packet,v) || v!=sizeOld) clean=false;
        }
        if (clean) flags|=restored;
        return clean;
    }
    bool validate(const uint8_t *data,unsigned bytes) {
        // Read only after CompleteDMA. NI k8844 takes 3 high tag bits,
        // not an endian-swapped 32-bit pair. k8831 reads slot 0,
        // separately from k8828's fine time, slot 2. Require the exact
        // observed path tag 1, never default unmapped tags 0 or 6.
        if (!sane(bytes) || !countOK(bytes) || !(flags&pulsed)) return false;
        uint64_t staged[limit/8]{};
        unsigned tdcWords=0, pathWords=0;
        uint64_t prior=0, tick=0;
        constexpr uint64_t timeMask=(uint64_t(1)<<61)-1;
        for (unsigned j=0;j<bytes;j+=8) {
            bool different=false;
            for (unsigned k=0;k<8;++k) different |= data[j+k]!=link::Pages::canary(j+k);
            if (!different) return false;
            ++changed;
            const uint64_t word=readLE64(data+j);
            if (word==UINT64_MAX) return false;
            staged[j/8]=word;
            if (j<prefix) {
                if ((word>>61)==1) prior=word&timeMask;
            } else if ((word>>61)==5) {
                ++tdcWords;
            } else if ((word>>61)==1) {
                ++pathWords;
                tick=word&timeMask;
            }
        }
        for (unsigned i=0;i<limit/8;++i) words[i]=staged[i];
        flags|=valid;
        if (tdcWords==1) flags|=tdc;
        if (bytes<=prefix || pathWords!=1 || tdcWords>1 ||
            bytes!=prefix+(pathWords+tdcWords)*8 || (prefix && !prior) || tick<=prior) return false;
        flags|=path;
        return true;
    }
};
} // namespace topaz::dma
