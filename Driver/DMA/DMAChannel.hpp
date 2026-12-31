#pragma once
#include "DMALink.hpp"
#include "FiniteRecord.hpp"

// One of the two CHInCh engines, for a session that keeps bus mastering on
// while the other engine runs. link::Test owns the bus for one transfer and
// requires the other stream to be idle. Here engine 2 delivers timestamps
// throughout an acquisition and engine 1 is started once per record read,
// like k717 / k11301 in NI's driver. Every register step below is one of
// the steps already used by link::Test, Stamp and WaveTransfer.
namespace topaz::dma {
template<class Capture,unsigned N>
struct Channel {
    static_assert(N==1 || N==2);
    static constexpr uint32_t base=0x2000+N*256, stream=0x22800+N*0x2000, credit=stream+0x10,
        packet=stream+0x18, route=stream+0x104, packetBytes=N==1 ? 512:16, target=N<<12;
    static_assert(N==1 ? (stream==0x24800 && route==0x24904):(stream==0x26800 && route==0x26904));
    static constexpr uint32_t limitUS=20000, polls=512;

    Capture &c;
    link::Pages pages{};
    link::Result maps{};
    uint32_t packetOld=missing, routeOld=missing, active=missing, engineState=missing;
    bool packetSet=false, routeSet=false, streamTouched=false, linked=false, running=false;
    // A stream error seen while draining. The reset still completes.
    bool drainError=false;
    explicit Channel(Capture &capture):c(capture) {}

    uint8_t *data() const {return pages.data[0].bytes;}
    // Payload never reaches the descriptor of the unused tail.
    unsigned capacity() const {return pages.headBytes();}
    template<class Backend>
    bool map(Backend &backend,unsigned extent) {
        if (extent!=PXIeWaveBufferBytes && extent!=PXIeBulkBufferBytes) return false;
        maps.attempted=maps.wide=true;
        pages.extent=extent;
        pages.bulkWindow=extent==PXIeBulkBufferBytes;
        return pages.prepare(backend,maps);
    }
    // Only after bus mastering is off and the engine reported a stop.
    template<class Backend>
    bool unmap(Backend &backend,uint32_t used) {
        pages.release(backend,maps,used);
        return maps.fault==link::Fault::none && !maps.code && maps.completed==maps.prepared &&
            (maps.flags&link::intact) && !(maps.flags&link::retained);
    }
    bool get64(uint32_t address,uint64_t &v) {
        uint32_t lo=0,hi=0;
        if (!c.get(address,lo) || !c.get(address+4,hi)) return false;
        v=pair(lo,hi);
        return true;
    }
    bool transferred(uint64_t &n) {return get64(base+0xa0,n);}
    bool engineStopped() {
        uint32_t op=0;
        return c.get(base+0x58,op) && (op&3)==2;
    }

    // Fixed local endpoint and packet size. Bus mastering is still off.
    bool select() {
        uint32_t v=0;
        if (!c.get(route,routeOld) || (routeOld && routeOld!=target) || !c.get(packet,packetOld) ||
            (packetOld && packetOld!=packetBytes) || !c.get(credit,v) || v) return false;
        routeSet=true;
        if (!c.put(route,target) || !c.get(route,v) || v!=target) return false;
        packetSet=true;
        // The timestamp packet size can read back as zero (v18).
        return c.put(packet,packetBytes) && c.get(packet,v) && (v==packetBytes || (!packetOld && !v));
    }
    bool release() {
        uint32_t v=0;
        bool clean=true;
        if (packetSet) clean=c.put(packet,packetOld) && c.get(packet,v) && v==packetOld;
        if (routeSet) clean=c.put(route,routeOld) && c.get(route,v) && v==routeOld && clean;
        return clean;
    }

    bool flush(bool tolerate=false) {
        const auto begin=c.timer.nowUS();
        if (!c.put(stream,0x200)) return false;
        for (unsigned i=0;i<polls && c.timer.nowUS()-begin<10000;++i) {
            uint32_t v=0,again=0;
            if (!c.get(stream,v)) return false;
            if (v&0x4008) {
                drainError=true;
                if (!tolerate) return false;
            }
            if ((v&0x700)==0x400) {
                if (!c.get(stream,again) || (again&0x700)!=0x400) return false;
                if (!(again&0x4008)) return true;
                drainError=true;
                return tolerate;
            }
            c.timer.pause();
        }
        return false;
    }
    // Empty the stream FIFO and leave the additive credit counter at zero.
    bool prime() {
        uint32_t v=0;
        streamTouched=true;
        return c.put(stream,1) && flush() && c.put(stream,4) && c.put(stream,0) &&
            c.get(stream,v) && (v&~link::empty)==0x401 && c.get(credit,v) && !v;
    }
    bool drain() {
        uint32_t v=0;
        if (!streamTouched) return true;
        if (!c.put(stream,0) || !flush(true) || !c.put(stream,4) || !c.put(stream,0) || !c.put(stream,2) ||
            !c.get(stream,v) || !link::stampIdle(v) || !c.get(credit,v) || v) return false;
        streamTouched=false;
        return true;
    }
    // NI 0x353cd0 for this engine only. It clears the done and last bits
    // of the previous list, and does not reach the other engine.
    bool reset() {
        uint32_t op=0,control=0,state=0;
        return !running && c.put(base+0x54,1) && c.put(base+0x58,2) && c.put(base+0x54,2) &&
            c.get(base+0x58,op) && (op&3)==2 && c.get(base+0x54,control) && (control&link::controlMask)==2 &&
            c.get(base+0x60,state) && (state&(link::err|link::last|link::done|4095))==N;
    }

    bool address(uint32_t value,uint32_t size) {
        uint32_t v=0;
        if (!c.available()) return false;
        c.pci->MemoryWrite64(c.bar,base+0x48,value);
        ++c.r.writes;
        return c.put(base+0x50,size) && c.get(base+0x48,v) && (v&~7u)==value && c.get(base+0x4c,v) && !v &&
            c.get(base+0x50,v) && (v&~7u)==size;
    }
    bool erase() {
        if (!linked) return true;
        if (!address(0,0)) return false;
        linked=false;
        return true;
    }
    // Clear TTC and fetch the head link. No stream credit exists yet, so
    // no payload can move. Same evidence rules as the wide link test.
    bool start() {
        uint32_t before=0,op=0;
        uint64_t old=0;
        if (running || !engineStopped() || !reset() || !c.get(base+0x60,before) || !get64(base+0x38,old)) return false;
        linked=true;
        if (!address(pages.iova(pages.first()),32)) return false;
        running=true;
        if (!c.put(base+0x58,5)) return false;
        const auto begin=c.timer.nowUS();
        uint32_t seen=0;
        for (unsigned i=0;i<polls && c.timer.nowUS()-begin<limitUS;++i) {
            uint64_t ma=0,la=0;
            uint32_t size=0;
            if (!c.get(base+0x58,op) || (op&3)!=1 || !healthy() || !get64(base+0x38,ma) ||
                !get64(base+0x48,la) || !c.get(base+0x50,size)) return false;
            la&=~uint64_t(7);
            size&=~7u;
            uint32_t bits=0;
            if (engineState&link::ready) bits|=link::linkReady|((before&link::ready) ? 0u:unsigned(link::rise));
            if (ma!=old && ma==pages.iova(0)) bits|=link::target;
            if (!la) bits|=link::nullLink;
            if (!size) bits|=link::nullLength;
            if (la==pages.iova(1)) bits|=link::successor;
            if (size==48) bits|=link::length48;
            // Two separate observations of the same evidence.
            if (link::proof(bits&seen)) return true;
            if (!link::proof(bits)) c.timer.pause();
            seen=bits;
        }
        return false;
    }
    bool healthy() {
        return c.get(base+0x60,engineState) &&
            (engineState&(link::err|link::last|link::done|4095))==N;
    }
    bool flowing() {
        uint32_t op=0;
        return c.get(stream,active) && (active&0x470f)==0x101 && c.get(base+0x58,op) && (op&3)==1 && healthy();
    }
    // Open the stream before its only grant (k8846) for timestamps, or
    // grant first with the stream off (k683 -> k11301) for a waveform.
    bool open(uint32_t bytes,bool grantFirst) {
        uint64_t n=0;
        uint32_t v=0;
        if (!running || !bytes || bytes>capacity() || bytes%8 || !transferred(n) || n ||
            !c.get(credit,v) || v) return false;
        if (grantFirst) {
            if (!c.put(stream,4) || !c.put(stream,0) || !c.get(credit,v) || v || !c.put(credit,bytes) ||
                !c.get(credit,v) || v!=bytes || !c.put(stream,0x100) || !flowing()) return false;
            return c.get(credit,v) && v==bytes && transferred(n) && !n;
        }
        if (!c.put(stream,0x100) || !flowing() || !c.get(credit,v) || v || !transferred(n) || n) return false;
        return c.put(credit,bytes) && c.get(credit,v) && v<=bytes && bytes-v<=8;
    }
    // The count is read only after the engine confirms the stop.
    bool halt(uint64_t &n) {
        if (!running) return engineStopped();
        if (!c.put(base+0x58,2)) return false;
        const auto begin=c.timer.nowUS();
        for (unsigned i=0;i<link::maxLoops && c.timer.nowUS()-begin<link::limitUS;++i) {
            uint32_t op=0;
            if (!c.get(base+0x58,op) || !c.get(base+0x60,engineState) || (engineState&4095)!=N) return false;
            if ((op&3)==2 && (engineState&link::done)) {
                uint64_t again=0;
                running=false;
                return !(engineState&link::err) && transferred(n) && transferred(again) && n==again;
            }
            c.timer.pause();
        }
        return false;
    }
};
} // namespace topaz::dma
