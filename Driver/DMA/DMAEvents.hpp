#pragma once
#include "DMAStamp.hpp"

namespace topaz::dma {
// Start the timing channel before arming. Leave at least one spare 64-bit word.
// No FIFO arm, software pulse, timing/event selection or acquisition write.
// Keep the entire grant inside the first descriptor. The original
// pulse test remains independent, including its 40-byte limit.
template<unsigned slots>
struct EventBatch : Stamp {
    static constexpr uint32_t expectedFlags=setup|limited|live|resetOK|restored|valid|gateOn|gateOff;
    static_assert(slots==1 || slots==2 || slots==4 || slots==8 || slots==16);
    static constexpr unsigned completeWords=slots*(4+PXIeEventHasTDC);
    static constexpr unsigned capacity=5*slots+1, traceWords=capacity+5;
    static constexpr unsigned limit=capacity*8, extent=128*slots;
    static_assert(limit<extent/2 && limit%8==0 && extent<=page);
    static_assert(slots!=2 || (limit==PXIeEventBytes && extent==PXIeEventExtent &&
                  capacity==PXIeEventCapacity && traceWords==PXIeStampScalars));
    uint64_t events[limit/8]{};
    bool countOK(uint64_t count) const {
        return count && count<=limit && !(count&7) && count==observed && left==limit-count;
    }
    uint32_t tags=0, idleSamples=0, baselineChecks=0;
    // Deferred acquisition keeps credits at zero. The stopped channel may
    // still display the previous independent stamp's transfer count.
    bool deferred=false;
    bool controllerHeld=false;
    uint32_t statusAtCompletion=missing;
    uint32_t preArmCredit=missing;
    uint64_t preArmCount=UINT64_MAX;
    uint64_t previousReference=0;
    // Only the controller holding a committed acquisition may supply a prior
    // reference. Comparator pairs and local pairs have distinct tag counts.
    bool repeatedAnalog=false,repeatedLocal=false,repeatedListener=false;
    // Rolling readout leaves the waveform stream idle but supplies no
    // previous trigger timestamp or completed event batch.
    bool liveHandoff=false,livePairStamp=false,livePinPairStamp=false;
    bool afterReadout() const { return liveHandoff || previousReference!=0; }
    bool deferredBaseline(uint64_t bytes) const {
        if (liveHandoff)
            return deferred && !previousReference && !repeatedAnalog && !repeatedLocal &&
                !repeatedListener && !(bytes&7) &&
                !(livePairStamp && livePinPairStamp) &&
                (bytes<=Stamp::limit || (livePairStamp && bytes==80) || (livePinPairStamp && bytes==64));
        // B has four digital words per slot, A has five analog words.
        // Do not reuse a local two-slot counter on either endpoint.
        if (repeatedListener)
            return PXIeStampAPI>=PXIeJointRearmAPI && slots==4 && deferred && !repeatedLocal &&
                !repeatedAnalog && afterReadout() && previousReference<(uint64_t(1)<<61) &&
                (!bytes || bytes==32u*slots);
        if (slots!=2 && afterReadout() && (!repeatedAnalog || repeatedLocal ||
            PXIeStampAPI<PXIeInputSeriesDepthAPI)) return false;
        if (!deferred || (repeatedAnalog && repeatedLocal) ||
            afterReadout()!=(repeatedAnalog || repeatedLocal)) return false;
        // The idle timestamp engine can retain its last byte count.
        // Only zero or the length of this same completed set is legal.
        if (!afterReadout()) return bytes<=Stamp::limit && !(bytes&7);
        return previousReference<(uint64_t(1)<<61) &&
               (!bytes || bytes==(repeatedLocal ? 64u:40u*slots));
    }
    uint64_t eventValue(unsigned tag,bool last=false) const {
        uint64_t value=0;
        if (changed>capacity) return 0;
        for (unsigned i=0;i<changed;++i) if ((events[i]>>61)==tag) {
            value=events[i]&((uint64_t(1)<<61)-1);
            if (!last) break;
        }
        return value;
    }
    bool recordReady() const {
        if (repeatedLocal || repeatedListener) return false;
        const bool baseline=deferred ?
            (controllerHeld && !(statusAtCompletion&0x100) && zeroCreditChecks==4 &&
             !preArmCredit && deferredBaseline(preArmCount)) :
            (!zeroCreditChecks && !preArmCount && preArmCredit==limit && afterGrant==limit);
        if (!ok() || baselineChecks!=2 || !baseline ||
            tags!=PXIeEventTagMask || changed!=completeWords || left!=limit-8*completeWords) return false;
        return completeRecords(events,changed) && eventValue(2)>previousReference;
    }
    bool pinsReady() const {
        return slots<=2 && !repeatedLocal && !repeatedListener && !repeatedAnalog && !previousReference &&
            deferred && controllerHeld && !(statusAtCompletion&0x100) && zeroCreditChecks==4 &&
            !preArmCredit && deferredBaseline(preArmCount) && ok() && baselineChecks==2 &&
            tags==0x9c && changed==4*slots && left==limit-32*slots && eventValue(2);
    }
    // NI k8844 indexes the destination by the occurrence of each tag.
    // Do not assume that five consecutive words refer to one record.
    // NI k8844/k1212/k1221/k552 with four 16-bit positions per group.
    // A routed reference carries no TDC. For acquisitions with TDC the
    // coarse and phased values must agree on an aligned fetch address.
    static bool coversWindow(const uint64_t *s, uint32_t *aligned=nullptr) {
        constexpr uint32_t pre=PXIeRecordPoints/2, div=PXIeRecordDivisor;
        static_assert(PXIeRecordTimeFactor==8 && (div==1 || div==125));
        constexpr unsigned bytesPerGroup=8;
        if (s[3]<=s[2] || s[4]>PXIeRecordStride/64 || !s[4] ||
            s[3]>=(uint64_t(1)<<61)) return false;
        if constexpr (PXIeEventHasTDC) {
            if ((s[5]>>12)<s[3] || (s[5]>>12)-s[3]>=pre*div/8) return false;
        } else if (s[5]) return false;
        const uint64_t ticks=s[3]-s[2];
        if constexpr (PXIeRecordWaitReference) {
            // Do not infer a slot wrap. An appreciable wait can move
            // both the trigger and the valid data away from slot zero.
            if (ticks<pre*div/8 || ticks>PXIeRecordStride/bytesPerGroup*div/8) return false;
        } else if (ticks!=pre*div/8+31 || s[4]!=(div==1 ? 298 : 265)) return false;
        const uint64_t coarse=ticks*8/div;
        const uint64_t tdc=PXIeEventHasTDC ? (ticks*16+((s[5]>>8)&15))/(2*div) : coarse;
        if (coarse<pre || tdc<coarse) return false;
        const uint64_t a=(coarse-pre)*bytesPerGroup, b=(tdc-pre)*bytesPerGroup;
        const uint64_t seek=b&~uint64_t(127);
        if ((!PXIeRecordWaitReference && seek!=PXIeWaveSeekBytes) ||
            (a&~uint64_t(127))!=seek || seek+PXIeWaveBytes>s[4]*64 ||
            b+PXIeRecordPoints*bytesPerGroup>seek+PXIeWaveBytes) return false;
        if (aligned) *aligned=uint32_t(seek);
        return true;
    }
    bool waveformReady(uint32_t *positions) const {
        static_assert(slots==2);
        return positions && recordReady() && completeRecords(events,changed,true,positions);
    }
    static bool completeRecords(const uint64_t *words, unsigned size, bool requireWindow=false,
                                uint32_t *positions=nullptr) {
        if (!words || size!=completeWords || (slots!=2 && requireWindow)) return false;
        uint64_t rows[slots][8]{};
        unsigned seen[8]{};
        for (unsigned i=0;i<size;++i) {
            const auto tag=words[i]>>61;
            const auto value=words[i]&((uint64_t(1)<<61)-1);
            constexpr unsigned routed[4]={2,3,7,4};
            if (!PXIeEventHasTDC && tag!=routed[i%4]) return false;
            if (!(PXIeEventTagMask & (1u<<tag)) || !value || seen[tag]>=slots) return false;
            rows[seen[tag]++][tag]=value;
        }
        for (unsigned i=0;i<slots;++i) {
            const auto &s=rows[i];
            if (!s[2] || s[2]>=s[3] || s[3]!=s[7] || (PXIeEventHasTDC && !s[5]) || !s[4] ||
                (i && s[2]<=rows[i-1][3]) || (requireWindow && !coversWindow(s,positions ? positions+i : nullptr))) return false;
        }
        return true;
    }
    uint32_t oldMemory=missing, finalMemory=missing;
    bool pairPresent() const {
        // A tag alone does not prove an absolute timestamp or a timebase.
        return (tags&0x18)==0x18;
    }
    bool ok() const {
        return bus.wide && bus.closed(afterReadout()) && bus.masterUS<link::limitUS && route.verified() &&
            flags==expectedFlags && primePolls && resetPolls && polls>=2 && idleSamples>=2 &&
            beforeGrant==0 && afterGrant<=limit && lastAfter==left && left<=firstAfter &&
            initialGate==link::ioMaster && finalGate==link::ioMaster && oldMemory==0xd3 &&
            finalMemory==oldMemory && countOK(bus.count) && changed==observed/8;
    }
    void meta(uint64_t *v) const {
        bus.meta(v);
        v[PXIeLinkFlags]=pair(bus.flags,ok());
    }
    void details(uint64_t *v) const {
        v[0]=pair(flags,ok());
        v[1]=pair(timingOld,eventOld);
        v[2]=pair(sizeOld,sizeRead);
        v[3]=pair(primedStatus,primePolls);
        v[4]=pair(streamRun,status);
        v[5]=pair(streamEnd,resetPolls);
        v[6]=pair(observed,changed);
        v[7]=pair(beforeGrant,afterGrant);
        v[8]=pair(firstAfter,lastAfter);
        v[9]=pair(polls,idleSamples);
        v[10]=pair(oldMemory,finalMemory);
        v[11]=pair(initialGate,finalGate);
        v[12]=pair(route.old,route.selected);
        v[13]=pair(route.running,route.final);
        v[14]=pair(tags,pairPresent());
        v[15]=pair(limit,extent);
    }
    void trace(uint64_t *v) const {
        for (unsigned i=0;i<traceWords;++i)
            v[i]=(ok() && i<changed) ? events[i] : 0;
        v[capacity]=pair(baselineChecks|(deferred?0x10000u:0u)|(zeroCreditChecks<<17),preArmCredit);
        v[capacity+1]=preArmCount;
        v[capacity+2]=hostBeginUS;
        v[capacity+3]=hostEndUS;
        v[capacity+4]=controllerHeld ? pair(statusAtCompletion,0x434f4d50u) : previousReference;
    }
    template<class IO>
    bool queueEarly(IO &io) {
        if (!deferredBaseline(0) || baselineChecks || controllerHeld) return false;
        // v75: enabling after STOP produced no events. Enable the producer
        // before ARM, while the DMA channel is stopped and has no address.
        // Do not install a descriptor or grant credit until two independent
        // latches confirm all completed slots in state 10.
        if (zeroCreditChecks || !primed || !io.command(2) || !io.backend.online() ||
            !quiet(io,false)) return false;
        io.put(stream,0x100);
        if (!quiet(io)) return false;
        for (unsigned i=0;i<2;++i) {
            io.timer.delayUS(500);
            uint64_t prior=0;
            if (!quiet(io) || !io.readAddress(0x22a0,prior) || !deferredBaseline(prior) ||
                 (i && prior!=preArmCount)) return false;
            preArmCount=prior;
            ++baselineChecks;
        }
        return true;
    }
    template<class IO>
    bool confirmComplete(IO &io) {
        if (!deferred || baselineChecks!=2 || zeroCreditChecks!=3 || controllerHeld) return false;
        // A second independent k9946 progress latch. The state latch from
        // observeComplete stays in place until STOP, and is not polled.
        io.timer.delayUS(500);
        if (!io.command(2) || !io.backend.online()) return false;
        io.put(0x21098,1);
        uint64_t progress=0,records=0;
        if (!io.readAddress(0x2109c,progress) || !io.readAddress(0x210a4,records) ||
            progress || records!=slots || !io.get(0x201f8,statusAtCompletion) || (statusAtCompletion&0x100) ||
            !quiet(io)) return false;
        uint64_t last=0;
        if (!io.readAddress(0x22a0,last) || last!=preArmCount) return false;
        controllerHeld=true;
        return true;
    }
    template<class IO>
    bool quiet(IO &io,bool producing=true) {
        uint32_t wave=0,mode=0,op=0,control=0,gateValue=0;
        if (!(io.command(2) && io.backend.online() && io.get(0xa4,gateValue) &&
            gateValue==dma::link::originalMode && io.get(0x24800,wave) &&
            (wave==dma::link::waveOff || ((liveHandoff || repeatedAnalog || repeatedLocal || repeatedListener) && dma::link::stampIdle(wave))) &&
            io.get(stream,mode) && (producing ? (mode&transferMask)==running : standby(mode)) &&
            io.get(0x2258,op) && (op&3)==2 &&
            io.get(0x2254,control) && (control&dma::link::controlMask)==2 &&
            io.get(remaining,preArmCredit) && preArmCredit==0 && route.check(io))) return false;
        if (producing) {
            if (!zeroCreditChecks) streamRun=mode;
            ++zeroCreditChecks;
        }
        return true;
    }
    template<class IO>
    bool inspect(IO &io) {
        if (!io.get(timing,timingOld) || (timingOld&~4u) ||
            !io.get(event,eventOld) || (eventOld&~2u) ||
            !io.get(0x21030,oldMemory) || oldMemory!=0xd3 ||
            !io.get(packet,sizeOld) || (sizeOld && sizeOld!=16) ||
            !io.get(remaining,beforeGrant) || beforeGrant ||
            !io.backend.online() || !route.prepare(io)) return false;
        return true;
    }
    template<class IO>
    bool configure(IO &io) { return inspect(io) && prepareStream(io); }
    template<class IO>
    bool grant(IO &io) {
        if (!openStream(io)) return false;
        io.put(remaining,limit);
        // The first event may have been consumed before the first read.
        if (!io.get(remaining,afterGrant) || afterGrant>limit || (afterGrant&7)) return false;
        flags|=limited;
        lastAfter=afterGrant;
        return true;
    }
    template<class IO>
    bool transfer(IO &io) { return grant(io) && collect(io); }
    template<class IO>
    bool collect(IO &io) {
        // Require two stable counter samples separated by 500 us. Counters
        // may differ while the CHInCh FIFO still holds an uncommitted word.
        while (polls<1024 && active(io)) {
            ++polls;
            uint64_t n;
            if (!state(io) || !io.readAddress(0x22a0,n) || n>limit || n<observed || (n&7) ||
                !io.get(remaining,left) || left>lastAfter || (left&7) || n>limit-left) return false;
            if (polls==1) firstAfter=left;
            lastAfter=left;
            if (n && n==limit-left) {
                idleSamples=n==observed ? idleSamples+1 : 1;
                observed=uint32_t(n);
                if (idleSamples>=2) {
                    return io.get(0xa4,finalGate) && finalGate==link::ioMaster &&
                        route.check(io) && state(io) && active(io);
                }
                io.timer.delayUS(500);
            } else {
                idleSamples=0;
                observed=uint32_t(n);
                io.timer.pause();
            }
        }
        return false;
    }
    template<class IO>
    bool restore(IO &io) {
        if (!Stamp::restore(io)) return false;
        if (!streamTouched) return true;
        uint32_t t,e;
        return io.get(0x21030,finalMemory) && finalMemory==oldMemory &&
            io.get(timing,t) && t==timingOld && io.get(event,e) && e==eventOld;
    }
    bool validate(const uint8_t *data,unsigned bytes) {
        if (changed || !countOK(bytes) || !(flags&limited) || bus.fault!=link::Fault::none ||
            flags!=(expectedFlags^valid)) return false;
        for (unsigned i=0;i<bytes;i+=8) {
            bool fresh=false;
            for (unsigned j=0;j<8;++j) fresh|=data[i+j]!=link::Pages::canary(i+j);
            if (!fresh) return false;
            const uint64_t word=readLE64(data+i);
            if (word==UINT64_MAX) return false;
            tags|=1u<<(word>>61);
            events[changed++]=word;
        }
        flags|=valid;
        return true;
    }
};
} // namespace topaz::dma
