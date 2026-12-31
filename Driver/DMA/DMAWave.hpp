#pragma once
#include "DMALink.hpp"
#include "../../Shared/Headers/StreamFlow.h"
#include "../../Shared/Headers/BulkFlow.h"
#include "../../Shared/Headers/RollingRing.h"

namespace topaz::dma {
// Metadata has a shorter lifetime than the two private streaming buffers.
// Reset the whole state together without zeroing an 8 MiB array on each read.
struct WaveState {
    static constexpr unsigned engine=1;
    uint32_t slot=0, seek=PXIeWaveSeekBytes;
    bool resuming=false, activeWindow=false, circular=false, multiTurn=false;
    uint32_t streamBlock=0;
    link::Result bus;
    StreamRoute<engine> route;
    uint32_t flags=0;
    uint32_t sizeOld=missing, sizeRead=missing, sizeFinal=missing;
    uint32_t primePolls=0, resetPolls=0, seekPolls=0, polls=0;
    uint32_t firstSeek=0, controller=missing, finalController=missing, streamStart=missing, streamEnd=missing;
    uint32_t status=missing, before=missing, grantedBytes=missing, left=missing, firstLeft=missing;
    uint32_t observed=0, changed=0, finalCredit=missing, firstCount=missing;
    uint32_t initialGate=missing, finalGate=missing, primedStatus=missing, doneState=missing;
    bool sizeTouched=false, streamTouched=false, primed=false;
    // The controller opts in only for complete, four-slot joint steps.
    // Bit 15 in their long-window and active ring receipts records a wait.
    // Bits 9...14 remain reserved. The two ready states remain unmodified.
    bool deferred53=false, jointWindow=false, rollingWindow=false, liveRefWindow=false;
    // Fleet readback of an already stopped record. Does not select a
    // rolling route, change a seek address or alter the credit limit.
    bool traceBuffer=false, traceLive=false, pairedProgress=false;
    PXIeRollingDMA progress{};
    // Nonzero only when a 0x53 confirmation invalidated a ready first read.
    // Keep this separate from the two accepted samples in the wire receipt.
    uint32_t discardedSeek=0;
};

// One bounded read per completed slot. NI k730 includes a
// 256-byte allowance for positioning and alignment in this configuration.
template<bool blocks,bool routed,bool ring,bool wrappedAnchor,unsigned slots,bool doubled,bool bulk,int large,unsigned focused,bool resident>
struct WaveTransfer : WaveState {
    static_assert(slots==2 || ((slots==1 || slots==4 || slots==8 || slots==16) && routed && !ring && (blocks || wrappedAnchor)));
    static_assert(!ring || (blocks && !routed));
    static_assert(!wrappedAnchor || (!blocks && routed && !ring));
    static_assert(!(doubled && bulk));
    static_assert(!doubled || (blocks && ring && !routed && !wrappedAnchor && slots==2));
    // A 480 KiB DMA window can also read a stopped local record.
    // It has no active producer, stream index, or circular addressing.
    static_assert(!resident || (blocks && routed && bulk && !wrappedAnchor && !ring &&
                  !large && !doubled && slots==1 && focused==PXIeBulkWindowBytes));
    static_assert(!focused || resident || (bulk && !large && routed && !ring &&
                    slots<=2 && (focused==PXIeLiveRefMediumBytes || focused==PXIeLiveRefLongBytes)));
    static_assert(!bulk || (blocks && (ring!=routed) && !wrappedAnchor &&
                           (slots==2 || (routed && (focused || slots==4 || slots==8 || slots==16)))));
    // Only the stopped pair may route a large grant by slot. Active
    // stream selectors cannot substitute this shorter transaction.
    static constexpr bool stoppedPair=routed && large==PXIeSweep8M;
    static_assert(!large || (bulk && slots==2 && ((ring && !routed) || (stoppedPair && !ring))));
    static_assert(large==PXIeSweep512K || large==PXIeSweep2M || large==PXIeSweep8M);
    static constexpr bool bulkWindow=bulk,eight=large==PXIeSweep8M;
    static constexpr int largeWindow=large;
    static constexpr unsigned maxTurns=eight ? PXIeEightMaxCount:large ? PXIeLargeMaxCount:PXIeTurnMaxCount;
    static constexpr bool doubleWindow=doubled;
    static constexpr unsigned blockBytes=focused ? focused-PXIeStreamOverlap:
        stoppedPair ? PXIePairBufferBlock:eight ? PXIeEightBlockBytes:large ? PXIeLargeBlockBytes:bulk ? PXIeBulkBlockBytes:doubled ? PXIeDoubleBlockBytes:PXIeStreamBlockBytes;
    static constexpr unsigned limit=blocks ? blockBytes+PXIeStreamOverlap : unsigned(PXIeWaveBytes), extent=eight ? PXIeEightBufferBytes:large ? PXIeLargeBufferBytes:bulk ? PXIeBulkBufferBytes:PXIeWaveBufferBytes;
    static constexpr unsigned slotSpan=resident ? PXIeDeepGroups*8u:ring ? unsigned(PXIeRingStride) : routed ? 2u*PXIeCrossStride/slots :
                                       blocks ? unsigned(PXIeStreamStride) : unsigned(PXIeRecordStride);
    // Regular REF uses 22 bits in 128-byte units, including slot.
    // A single stopped 2 GiB record uses all 24 bits without a slot.
    static constexpr unsigned seekShift=(routed || ring) ?
        (slots==1 ? 8:PXIeCrossSeekShift+(slots==2 ? 0:slots==4 ? 1:slots==8 ? 2:3)) : 16;
    static_assert(!routed || (slotSpan*slots==(resident ? PXIeDeepGroups*8u:2u*PXIeCrossStride) &&
                  ((slots-1)<<8)<(1u<<seekShift) && (slotSpan-1)/128<=(UINT32_MAX>>seekShift)));
    static_assert(PXIeRecordSegments==2 && PXIeCrossSeekShift==9 &&
                  (PXIeCrossStride-1)/128 <= (UINT32_MAX>>PXIeCrossSeekShift));
    static constexpr unsigned lastSelector=PXIeWaveFirst+limit/128-1;
    static_assert(limit<(eight ? unsigned(PXIeEightHeadBytes):large ? unsigned(PXIeLargeHeadBytes):bulk ? unsigned(PXIeBulkHeadBytes):doubled ? unsigned(PXIeDoubleHeadBytes):extent/2) && PXIeWaveSeekBytes%128==0 && PXIeWaveSeekBytes+limit<=slotSpan);
    static constexpr uint32_t stream=0x24800, credit=0x24810, packet=0x24818;
    static constexpr unsigned words=limit/8;
    static_assert(words==PXIeWaveScalars*(lastSelector-PXIeWaveFirst+1));
    enum Flags:uint32_t {
        prepared=1, positioned=2, gateOn=4, granted=8, streaming=16,
        issued=32, received=64, drained=128, gateOff=256, stopped=512,
        restored=1024, copied=2048
    };
    static constexpr uint32_t success=(copied<<1)-1;
    bool afterReadout() const { return slot>0 || resuming; }
    uint32_t residentSpan=slotSpan;
    bool validSeek() const {
        if constexpr (resident) {
            if (residentSpan<PXIeDeepMinGroups*8u || residentSpan>slotSpan ||
                (residentSpan&(residentSpan-1)) || seek>residentSpan-limit) return false;
        }
        if (slot>=slots || (multiTurn && !circular) ||
            (rollingWindow && !(bulk && ring && activeWindow && circular && !multiTurn))) return false;
        if constexpr (bulk && ring) {
            if (!activeWindow || slot || multiTurn || (streamBlock && !resuming) ||
                seek>slotSpan-limit || seek%128) return false;
            return circular ? streamBlock<maxTurns && seek==PXIeSweepAt(streamBlock,large).seek :
                !large && streamBlock<PXIeBulkMaxCount && seek==streamBlock*blockBytes;
        }
        if constexpr (doubled)
            return activeWindow && !slot && !circular && !multiTurn && streamBlock<PXIeDoubleCount &&
                resuming==(streamBlock!=0) && seek==streamBlock*blockBytes && seek<=slotSpan-limit;
        if (circular) {
            if constexpr (!ring) return false;
            return activeWindow && !slot && streamBlock<(multiTurn ? PXIeLongFlowLimit:PXIeFlowLimit) && resuming==(streamBlock!=0) &&
                seek==PXIeFlowSeek(streamBlock) && seek<=slotSpan-limit && !(seek%128);
        }
        // Completed routed slots use the large payload with no active writer.
        // The exact coordinate is computed from the sealed event in DepthCapture.
        if constexpr (blocks && routed) return !activeWindow && (resident ? liveSeek():resuming) && !streamBlock &&
            !(seek%128) && seek<=slotSpan-limit;
        if constexpr (blocks) return activeWindow && !slot && streamBlock<(ring ? PXIeRingMaxCount : PXIeStreamBlocks) &&
            (!streamBlock || resuming) && seek==streamBlock*PXIeStreamBlockBytes && seek<=slotSpan-limit;
        if (streamBlock) return false;
        // A split analog anchor can require two successive short reads
        // of slot zero. Keep the original CrossWave gate for shared triggers.
        if constexpr (routed) return !activeWindow && (wrappedAnchor || !resuming) && !(seek%128) &&
            seek<=slotSpan-limit;
        if (activeWindow) return !slot && !seek;
        return !(seek%128) && seek<=slotSpan-limit && (PXIeRecordWaitReference || seek==PXIeWaveSeekBytes);
    }
    static_assert(PXIeWaveLast<PXIeWaveSelectorStride && limit<=slotSpan);
    static bool select(uint64_t selector, uint32_t &index, uint32_t &method) {
        static_assert(!blocks && slots==2);
        if (selector>=PXIeRecordSegments*PXIeWaveSelectorStride) return false;
        const auto m=uint32_t(selector%PXIeWaveSelectorStride);
        if (!((m>=PXIeWaveStart && m<=PXIeWaveDetails) ||
              (m>=PXIeWaveFirst && m<=PXIeWaveLast))) return false;
        index=uint32_t(selector/PXIeWaveSelectorStride);
        method=m;
        return true;
    }
    uint64_t payload[words]{};
    // Only a full, verified copy can set 'copied'. Never expose the private
    // bytes left by the previous use of the slot if any check fails.
    void resetStreamWindow() {
        static_assert(bulk && ring);
        static_cast<WaveState &>(*this)=WaveState{};
    }
    bool jointSeek() const {
        return jointWindow && blocks && routed && !ring && slots==4 && !activeWindow &&
               resuming && !circular && !multiTurn && limit==PXIeStreamWindowBytes;
    }
    bool liveSeek() const {
        return liveRefWindow && slots<=2 && slot<slots && (!bulk || focused) &&
            routed && !ring && !activeWindow &&
            !jointWindow && !rollingWindow && !circular && !multiTurn && !streamBlock &&
            ((blocks && (resident || resuming)) || (!blocks && wrappedAnchor));
    }
    bool bufferSeek() const {
        return traceBuffer && blocks && routed && !ring && !focused && !large && !doubled && !wrappedAnchor &&
            (slots==2 || slots==4 || slots==8 || slots==16) && slot<slots && resuming &&
            !activeWindow && !jointWindow && !rollingWindow && !liveRefWindow &&
            !circular && !multiTurn && (limit==PXIeStreamWindowBytes || limit==PXIeBulkWindowBytes);
    }
    bool canDeferFirst() const {
        return (ring && activeWindow) || jointSeek() || liveSeek() || bufferSeek();
    }
    bool canDeferConfirmation() const {
        return liveSeek() || jointSeek() || bufferSeek() || ((large || (bulk && rollingWindow)) &&
                               ring && activeWindow && circular && !multiTurn);
    }
    bool seekProof() const {
        return seekPolls && seekPolls<=256 && (!jointWindow || jointSeek()) &&
            (!(liveRefWindow || focused) || liveSeek()) &&
            (!discardedSeek || (deferred53 && canDeferConfirmation() && seekReady(discardedSeek))) &&
            (!deferred53 || (canDeferFirst() && seekPolls>=2));
    }
    template<class IO>
    bool deferSeek(IO &io) {
        if (deferred53 || !io.backend.online() || !io.command(2)) return false;
        deferred53=true;
        io.timer.pause();
        return true;
    }
    bool begin() {
        if (slot>=slots || deferred53 || discardedSeek || seekPolls || (jointWindow && !jointSeek()) ||
            (pairedProgress && (!traceLive || traceBuffer || !liveSeek())) ||
            ((liveRefWindow || focused) && !liveSeek()) ||
            !validSeek() || !bus.begin()) return false;
        bus.wide=true;
        return true;
    }
    void gate(bool on) { flags|=on?gateOn:gateOff; }
    bool standby(uint32_t v) const {
        if (primed) return (v&~link::empty)==0x401;
        return (afterReadout() || (flags&drained)) ? link::stampIdle(v) : v==link::waveOff;
    }
    // NI k1186 waits for bit 2 (one-based field 3) to clear. Accept only the previously
    // observed idle (0xd3) and v27 post-seek (0x13) states.
    static constexpr bool ready(uint32_t v) { return v==0x13 || v==0xd3; }
    // NI k1186 tests bit 2 on both reads. 0x93 also occurs while the
    // writer is active (v68 B). This applies only to seek confirmation.
    // Keep legacy split-credit readout and final idle checks unchanged.
    bool seekReady(uint32_t v) const { return ready(v) || ((blocks || !activeWindow) && v==0x93); }
    bool countOK(uint64_t n) const { return n==limit && observed==limit && !left; }
    bool ok() const {
        return bus.wide && bus.closed(true) && bus.masterUS<link::limitUS &&
            flags==success && route.verified() && countOK(bus.count) &&
            sizeOld==sizeFinal && changed==words && !before && grantedBytes==limit &&
            initialGate==link::ioMaster && finalGate==initialGate && !finalCredit &&
            seekReady(firstSeek) && seekReady(controller) && ready(finalController) && seekProof() && polls && resetPolls && primePolls;
    }
    // Input source is fixed for each signed build. Never accept a
    // transport failure, a constant fill or the test pattern as noise.
    bool normalValid() const {
        if (!ok()) return false;
        return dma::payload::classify(payload)==dma::payload::Codes::varied && !patternValid();
    }
    bool qualified() const {
        return (routed || PXIeRecordNormalADC) ? normalValid() : patternValid();
    }
    // Both cards supplied this signed left-aligned ADC diagnostic pattern.
    bool patternValid() const {
        if (!ok()) return false;
        unsigned phase[4]={11,11,11,11};
        for (unsigned i=0;i<limit/2;++i) {
            const uint16_t value=uint16_t(payload[i/4]>>(16*(i%4)));
            auto &p=phase[i%4];
            if (value==0xd540 && i<44) {
                if (p<11) return false;
                p=i/4;
            }
            if (value!=((i/4)%11==p ? 0xd540 : 0x7fc0)) return false;
        }
        for (auto p:phase) if (p>=11) return false;
        return true;
    }
    void meta(uint64_t *v) const {
        bus.meta(v);
        v[PXIeLinkFlags]=pair(bus.flags,ok());
    }
    void details(uint64_t *v) const {
        static_assert(PXIeWaveScalars==16);
        v[0]=pair(flags,uint32_t(ok()) | (slot<<8) | ((seek/128)<<seekShift));
        v[1]=pair(route.old,route.selected);
        v[2]=pair(route.running,route.final);
        v[3]=pair(sizeOld,sizeRead);
        v[4]=pair(sizeFinal,finalCredit);
        v[5]=pair(primePolls,primedStatus);
        v[6]=pair(seekPolls|(deferred53 ? 0x8000u:0u)|(firstSeek<<16),controller);
        v[7]=pair(before,grantedBytes);
        v[8]=pair(streamStart,status);
        v[9]=pair(firstLeft,firstCount);
        v[10]=pair(left,observed);
        v[11]=pair(polls,changed);
        v[12]=pair(streamEnd,resetPolls);
        v[13]=pair(initialGate,finalGate);
        v[14]=pair(finalController,doneState);
        v[15]=pair(limit,extent);
    }
    bool block(uint64_t selector,uint64_t *out) const {
        if (!ok() || selector<PXIeWaveFirst || selector>lastSelector) return false;
        const auto offset=(selector-PXIeWaveFirst)*PXIeWaveScalars;
        for (unsigned i=0;i<PXIeWaveScalars;++i) out[i]=payload[offset+i];
        return true;
    }
    template<class IO>
    bool flush(IO &io,uint32_t &attempts,uint32_t &raw) {
        const auto start=io.timer.nowUS();
        io.put(stream,0x200);
        while (attempts<512 && io.timer.nowUS()-start<10000) {
            ++attempts;
            if (!io.get(stream,raw) || (raw&0x4008)) return false;
            if ((raw&0x700)==0x400) {
                uint32_t check;
                return io.get(stream,check) && (check&0x4708)==0x400 &&
                    io.timer.nowUS()-start<10000;
            }
            io.timer.pause();
        }
        return false;
    }
    template<class IO>
    bool configure(IO &io) {
        if (slot>=slots || !validSeek() || !io.command(2) || !io.backend.online() || !io.get(packet,sizeOld) ||
            (sizeOld && sizeOld!=512) || !io.get(credit,before) || before || !route.prepare(io))
            return false;
        sizeTouched=true;
        io.put(packet,512);
        if (!io.get(packet,sizeRead) || (sizeRead!=512 && (sizeOld || sizeRead))) return false;
        streamTouched=true;
        io.put(stream,1);
        if (!flush(io,primePolls,primedStatus)) return false;
        // Leave the additive credit counter at zero through link fetch.
        io.put(stream,4);
        io.put(stream,0);
        primed=true;
        if (!io.get(stream,primedStatus) || !standby(primedStatus) ||
            !io.get(credit,left) || left || !io.backend.online() || !io.command(2)) return false;
        flags|=prepared;
        // k734 -> k1177 -> k1186. Fixed slot and 128-byte aligned seek.
        const uint32_t base=slot*slotSpan;
        io.put(0x2101c,base);
        io.put(0x21020,base+(resident ? residentSpan:slotSpan));
        io.put(0x21018,base+seek);
        const auto start=io.timer.nowUS();
        while (seekPolls<256 && io.timer.nowUS()-start<10000) {
            ++seekPolls;
            if (!io.get(0x21030,controller) || (controller&3)!=3) return false;
            // One active ring seek reported 0x53 before the first ready
            // sample. Leave the address and credit untouched. Require two
            // fresh, independently valid samples within the original budget.
            if (controller==0x53 && canDeferFirst()) {
                if (!deferSeek(io)) return false;
                continue;
            }
            // k1186 asks k4241 for field 3, which is bit 2. On v35
            // the next slot first returned 0xc7. Wait without issuing
            // another seek. Capture both status reads independently.
            if (!(controller&4)) {
                if (!seekReady(controller)) return false;
                firstSeek=controller;
                if (!io.get(0x21030,controller) || !io.backend.online() || io.timer.nowUS()-start>=10000) return false;
                // v285 A, large read 358: 0x13 followed by 0x53 before
                // credit or master. Discard both samples. Share the single
                // deferral with the first read and keep the original seek,
                // poll count, deadline and final idle checks.
                // Explicit RollingCapture windows use the same check for
                // both buffer sizes. Other small bulk readers remain strict.
                if (controller==0x53 && canDeferConfirmation()) {
                    if (!deferSeek(io)) return false;
                    discardedSeek=firstSeek;
                    firstSeek=0;
                    continue;
                }
                if (!seekReady(controller)) return false;
                flags|=positioned;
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
        uint32_t stamp,op;
        return active(io) && io.get(0x26800,stamp) && link::stampIdle(stamp) &&
            io.get(stream,status) && (status&0x470f)==0x101 &&
            io.get(0x2158,op) && (op&3)==1 && io.get(0x2160,doneState) &&
            (doneState&(link::err|link::last|link::done|4095))==engine;
    }
    template<class IO>
    bool startReadout(IO &io,uint32_t initial) {
        if (!initial || initial>limit || (initial&127)) return false;
        uint64_t n;
        if (!primed || !active(io) || !route.check(io) || !io.get(0xa4,initialGate) ||
            initialGate!=link::ioMaster || !io.readAddress(0x21a0,n) || n ||
            !io.get(credit,before) || before || !active(io)) return false;
        // k683 -> k11301. Initial additive grant, made with the stream off.
        io.put(stream,4);
        io.put(stream,0);
        if (!io.get(credit,before) || before || !active(io)) return false;
        io.put(credit,initial);
        if (!io.get(credit,grantedBytes) || grantedBytes!=initial || !active(io)) return false;
        flags|=granted;
        io.put(stream,0x100);
        if (!state(io) || !io.get(credit,left) || left!=initial ||
            !io.readAddress(0x21a0,n) || n || !active(io)) return false;
        flags|=streaming;
        streamStart=status;
        if (rollingWindow || traceBuffer || traceLive) progress.issuedUS=io.timer.nowUS();
        io.put(0x21088,0x10); // k1172, only after DMA start
        flags|=issued;
        return true;
    }
    void countProgress(uint32_t count,uint64_t beforeUS,uint64_t afterUS) {
        if (!progress.firstBytes) {
            progress.firstBytes=count;
            progress.firstUS=progress.lastUS=afterUS;
        } else if (count>progress.lastBytes && beforeUS>progress.firstUS) {
            progress.lastUS=beforeUS;
        }
        progress.lastBytes=count;
    }
    // A stopped 16/31 KiB window can complete in the time it takes to
    // run two full status sweeps. Its initial 64-bit TTC was zero.
    // Observe only the low half between the two full checks, without
    // sleeping, issuing more credits or accepting completion here.
    template<class IO>
    bool sampleBuffer(IO &io,uint32_t target,uint64_t deadline,uint32_t &floor) {
        for (unsigned i=0;i<12;++i) {
            uint32_t n=0;
            if (!active(io)) return false;
            const auto start=io.timer.nowUS();
            if (start>=deadline || !io.get(0x21a0,n) || n<floor || n>target) return false;
            floor=n;
            if (n==target) break;
            if (n) countProgress(n,start,io.timer.nowUS());
        }
        return true;
    }
    // TTC and the credit counter advance independently. Read TTC first,
    // confirm both at the boundary, then allow the next grant.
    template<class IO>
    bool waitForTTC(IO &io, uint64_t deadline=UINT64_MAX) {
        const auto target=grantedBytes;
        if (!(flags&issued) || !target || target>limit || observed>=target) return false;
        uint64_t n;
        uint32_t floor=observed;
        // The first complete status poll can miss the early part even
        // of a 256 KiB transfer. Sample TTC without adding any credits.
        // This remains bounded to stopped Buffer or paired Live records.
        if ((traceBuffer || pairedProgress) &&
            !sampleBuffer(io,target,deadline,floor)) return false;
        while (polls<1024 && active(io) && io.timer.nowUS()<deadline) {
            ++polls;
            uint32_t remaining;
            const auto sampled=(rollingWindow || traceBuffer || traceLive) ? io.timer.nowUS():0;
            if (!state(io) || !io.readAddress(0x21a0,n) || n>target || n<observed || n<floor ||
                !io.get(credit,remaining) || remaining>left || n+remaining>target) return false;
            observed=uint32_t(n);
            if ((rollingWindow || traceBuffer || traceLive) && n && n<target)
                countProgress(observed,sampled,io.timer.nowUS());
            left=remaining;
            if (polls==1) { firstCount=observed; firstLeft=left; }
            if (n==target && !left) {
                io.timer.pause();
                if (!state(io) || !io.readAddress(0x21a0,n) || n!=target ||
                    !io.get(credit,left) || left || !io.get(0xa4,finalGate) ||
                    finalGate!=link::ioMaster || !active(io)) return false;
                if (io.timer.nowUS()>=deadline) return false;
                if (target==limit) {
                    flags|=received;
                    if (rollingWindow || traceBuffer || traceLive) progress.doneUS=io.timer.nowUS();
                }
                return true;
            }
            io.timer.pause();
        }
        return false;
    }
    template<class IO>
    bool transfer(IO &io) {
        return startReadout(io,limit) && waitForTTC(io);
    }
    template<class IO>
    bool reset(IO &io) {
        if (!streamTouched) return true;
        if (!io.command(2) && !io.command(6)) return false;
        io.put(stream,0);
        if (!flush(io,resetPolls,streamEnd)) return false;
        io.put(stream,4);
        io.put(stream,0);
        io.put(stream,2);
        if (!io.get(stream,streamEnd) || !link::stampIdle(streamEnd) ||
            !io.get(credit,finalCredit) || finalCredit) return false;
        primed=false;
        flags|=drained;
        return true;
    }
    template<class IO>
    bool restore(IO &io) {
        bool clean=true;
        if (flags&issued) {
            // k717 -> k681 (stop DMA) -> k1192 (stop readout).
            io.put(0x21088,0x20);
            if (!io.get(0x21030,finalController) || !ready(finalController)) clean=false;
            else flags|=stopped;
        }
        if (sizeTouched) {
            io.put(packet,sizeOld);
            if (!io.get(packet,sizeFinal) || sizeFinal!=sizeOld) clean=false;
        }
        if (!route.restore(io)) clean=false;
        if (clean) flags|=restored;
        return clean;
    }
    bool validate(const uint8_t *data,unsigned bytes) {
        // Never hand out host page contents, incomplete or unchanged blocks.
        // Publish a copy only after CompleteDMA and all three guard checks.
        if (!countOK(bytes) || flags!=(success^copied) || bus.fault!=link::Fault::none ||
            bus.completed!=3 || !(bus.flags&link::intact)) return false;
        if (changed) return false;
        changed=dma::payload::checkedCopy(data,payload);
        if (changed!=words) return false;
        flags|=copied;
        return true;
    }
};
} // namespace topaz::dma
