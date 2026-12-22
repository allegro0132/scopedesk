#pragma once
#include "../DMA/FiniteRecord.hpp"
#include "../../Shared/Headers/StreamRing.h"

// NI-SCOPE 26.8 Topaz probe compensation. A single fixed burst is wholly
// between DMA transfers. There is no user-facing BAR or timing parameter.
namespace topaz::stream {
struct ProbePulse {
    static constexpr uint32_t pin=0x20a34, counter=0x20e20;
    static constexpr uint32_t select=0x30, drive=0x100|select;
    static constexpr uint32_t window=64, durationUS=64000, limitUS=100000;
    static constexpr uint32_t firstUS=98000, latestUS=240000;
    uint32_t stage=0,echo=0,startedUS=0,stoppedUS=0,checks=0,reads=0,writes=0;
    bool passive=false;
    bool routed=false,started=false,stopped=false,released=false,restored=false;

    // The tenfold setting requires its own method and upper word. Reject
    // load, coupling, position and channel-specific preset tags on both.
    static bool setting(unsigned key,bool probe) {
        if (!probe) return key==pxieTomicLivePreset(10000,20);
        return key==pxieTomicLivePreset(1000,20) || key==pxieTomicLivePreset(1000,300);
    }
    static bool request(uint64_t word,unsigned round,unsigned source,unsigned key,bool probe=false) {
        const uint64_t token=probe ? PXIePFI1PassiveTag:PXIePFI1Tag;
        return round && round<=PXIeRingRounds && source==PXIeRingAfterFront && setting(key,probe) &&
            word==((token<<32)|(uint64_t(source)<<PXIeRingSourceShift)|round);
    }
    bool ok() const {
        return stage==6 && routed && started && stopped && released && restored &&
            (echo==drive || !echo) && startedUS>=firstUS && startedUS<latestUS &&
            stoppedUS>=startedUS+durationUS && stoppedUS<startedUS+limitUS &&
            checks>=5 && checks<=36 && reads==4*checks+4 && writes==5;
    }
    template<class IO> static bool decoded(IO &io) {
        if (!io.available()) return false;
        uint16_t v=0xffff;
        io.pci->ConfigurationRead16(4,&v);
        return v==2 && io.available();
    }
    template<class IO> bool pins(IO &io,bool live) {
        uint32_t a=0,b=0,t=0,s=0;
        if (!decoded(io) || !io.get(0x201f8,s) || !record::inputMatches(s,0) ||
            !io.get(0x20a10,t) || t || !io.get(0x20a30,a) || a || !io.get(pin,b)) return false;
        // A crosspoint can read as zero even during a transfer.
        // Require one consistent response while active and zero at both ends.
        if (live) {
            if (checks==1) echo=b;
            if ((b && b!=drive) || b!=echo) return false;
        } else if (b) return false;
        ++checks;
        return true;
    }
    template<class IO> bool fire(IO &io,uint64_t epoch) {
        uint32_t word=0;
        if (!decoded(io) || !io.get(0,word) || word!=0xc0107ad0 ||
            !io.get(0x448,word) || word!=32 || !io.get(0x20000,word) || word!=0x4f68696f ||
            !io.get(0x20010,word) || word!=0x728 || !pins(io,false)) return false;
        stage=2;
        if (!decoded(io) || !io.put(pin,drive)) return false;
        routed=true;
        if (!pins(io,true) || !decoded(io) || io.timer.nowUS()-epoch>=latestUS ||
            !io.put(counter,2)) return false;
        started=true;
        stage=3;
        const auto t=io.timer.nowUS();
        if (t<epoch || t-epoch>=latestUS) return false;
        startedUS=uint32_t(t-epoch);
        for (unsigned i=0;i<32;++i) {
            io.timer.delayUS(2000);
            if (!pins(io,true)) return false;
            const auto elapsed=io.timer.nowUS()-t;
            if (elapsed>=limitUS) return false;
            if (elapsed>=durationUS) return i>0;
        }
        return false;
    }
    template<class IO> bool release(IO &io,uint64_t epoch) {
        io.cleaning=true;
        io.cleanupStart=io.timer.nowUS();
        if (!routed) return false;
        if (started && decoded(io)) {
            const auto t=io.timer.nowUS()-epoch;
            stoppedUS=t>UINT32_MAX ? UINT32_MAX:uint32_t(t);
            stopped=io.put(counter,1);
        }
        // Even if the source refused to stop, attempt to remove the driver
        // while PCI identity and the memory-only command are still available.
        if (decoded(io)) released=io.put(pin,select);
        if (decoded(io) && io.put(pin,0)) restored=pins(io,false) && pins(io,false);
        return stopped && released && restored;
    }
    template<class IO> bool run(IO &io,uint64_t epoch) {
        if (stage || io.r.attempted || io.cleaning || io.r.reads || io.r.writes) return false;
        stage=1;
        io.start=io.timer.nowUS();
        if (!io.r.begin() || io.start<epoch || io.start-epoch<firstUS || io.start-epoch>=latestUS)
            return false;
        const bool good=fire(io,epoch);
        const bool clean=release(io,epoch);
        reads=io.r.reads;
        writes=io.r.writes;
        io.r.finished=true;
        if (good) stage=clean ? 6u:5u;
        return good && clean && ok();
    }
    template<class Put> bool publish(unsigned round,Put put) const {
        return put("PXIePFI1Round",round) && put("PXIePFI1Stage",stage) &&
            put("PXIePFI1ProbeX",passive ? 10:1) &&
            put("PXIePFI1Ready",ok()) && put("PXIePFI1Routed",routed) &&
            put("PXIePFI1Echo",echo) && put("PXIePFI1Started",started) &&
            put("PXIePFI1Stopped",stopped) && put("PXIePFI1Released",released) &&
            put("PXIePFI1Restored",restored) && put("PXIePFI1StartUS",startedUS) &&
            put("PXIePFI1StopUS",stoppedUS) && put("PXIePFI1Checks",checks) &&
            put("PXIePFI1Reads",reads) && put("PXIePFI1Writes",writes);
    }
};
} // namespace topaz::stream
