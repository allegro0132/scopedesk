#pragma once
#include "../DMA/DMALink.hpp"

// Native 5160 local LM83 reading. k9448 -> k11001 -> k9438,
// tools/trace_temperature.py. No sensor register/address argument,
// no threshold or sensor configuration write and no PCI mastering.
namespace topaz::temperature {
constexpr uint32_t port=0x20ff0, local=0x012a0000, busy=1u<<30;
constexpr unsigned polls=256, budgetUS=50000;
constexpr bool echo(uint32_t word) {
    const auto tag=word&~255u;
    return tag==0 || tag==local || tag==(local|0x80000000u);
}
constexpr bool next(uint64_t token,uint32_t previous) {
    return previous<0xffffffffu && uint32_t(token>>32)==PXIeTemperatureTag &&
           uint32_t(token)==previous+1;
}
enum class Fault:uint32_t { none, pci, offline, timeout, notIdle, restore, publish };
enum class Result:uint32_t { none, reading, unknownPort, unknownData, unchanged, range };
struct Report {
    uint64_t token=0,elapsed=0;
    uint32_t ordinal=0,before=0,reply=0,last=0,reads=0,writes=0,pre=0,post=0;
    Fault fault=Fault::none;
    Result result=Result::none;
    bool idleBefore=false,idleAfter=false,restored=false;
    bool fail(Fault f) {if (fault==Fault::none) fault=f;return false;}
    bool clean() const {
        return fault==Fault::none && result!=Result::none && idleBefore && idleAfter && restored &&
               pre && pre<=polls && post<=polls && writes<=1 && elapsed<budgetUS &&
               reads==84+pre+post+writes && (writes ? post!=0:post==0);
    }
    bool valid() const {return clean() && result==Result::reading;}
    uint32_t celsius() const {return valid() ? last&255u:0;}
    void encode(uint64_t *v,uint64_t entry) const {
        v[0]=PXIeStampAPI;v[1]=entry;v[2]=token;
        v[3]=dma::pair(uint32_t(fault),uint32_t(result));
        v[4]=dma::pair(before,reply);v[5]=dma::pair(last,celsius());
        v[6]=dma::pair(pre,post);v[7]=dma::pair(reads,writes);
        v[8]=elapsed;v[9]=dma::pair(idleBefore,idleAfter);
        v[10]=dma::pair(restored,valid());v[11]=dma::pair(0x544d5031,ordinal);
    }
};

template<class PCI,class Timer> struct Probe {
    PCI *pci;
    uint8_t bar;
    Timer &timer;
    uint32_t *online;
    Report &r;
    uint64_t start=0;
    bool present() const {return online && __atomic_load_n(online,__ATOMIC_ACQUIRE);}
    bool pciState(uint16_t expected) {
        if (!present()) return r.fail(Fault::offline);
        uint16_t v=0xffff;
        pci->ConfigurationRead16(4,&v);
        return v==expected || r.fail(Fault::pci);
    }
    bool live() {
        if (!present()) return r.fail(Fault::offline);
        return timer.nowUS()-start<budgetUS || r.fail(Fault::timeout);
    }
    bool idle() {
        if (!live() || !pciState(2)) return false;
        dma::Report s{};
        const auto err=dma::snapshot(pci,bar,timer,timer.nowUS(),s,online);
        r.reads+=s.reads;
        // Includes Ohio, the initialized ADC, PXI_Clk10, 16 DMA engines
        // and the two closed streams on this particular module.
        return (err==dma::Error::none && dma::link::idle(s,true) && live()) || r.fail(Fault::notIdle);
    }
    bool read(uint32_t &word) {
        if (!live()) return false;
        word=0xffffffffu;
        pci->MemoryRead32(bar,port,&word);
        ++r.reads;
        if (word==0xffffffffu) return r.fail(Fault::offline);
        return live();
    }
    bool wait(uint32_t &word,uint32_t &count) {
        while (count<polls) {
            ++count;
            if (!read(word)) return false;
            if (!(word&busy)) return true;
            if (count<polls) timer.delayUS(20);
        }
        return r.fail(Fault::timeout);
    }
    bool sample() {
        if (!wait(r.before,r.pre)) return false;
        // Preserve other uses of this serial controller. If the idle
        // word is unfamiliar, leave the bus completely untouched.
        if (!echo(r.before)) {r.result=Result::unknownPort;return true;}
        if (!live() || !pciState(2) || !live()) return false;
        // NI 26.8 preserves bit 31 and the previous data byte on a local
        // read. Echo only the three validated idle forms above.
        pci->MemoryWrite32(bar,port,local|(r.before&0x800000ffu));
        ++r.writes;
        if (!wait(r.reply,r.post)) return false;
        timer.delayUS(50);
        if (!read(r.last)) return false;
        if (r.last&busy) return r.fail(Fault::notIdle);
        if (r.last!=r.reply || !echo(r.last)) r.result=Result::unknownData;
        else if (r.post==1 && r.before==r.last) r.result=Result::unchanged;
        // A power-up zero, a negative or an out-of-range raw byte
        // cannot certify a warmed-up card in the target environment.
        else if (!(r.last&255u) || (r.last&255u)>125) r.result=Result::range;
        else r.result=Result::reading;
        return true;
    }
    bool run() {
        if (!pci || r.reads || r.writes || r.restored || r.fault!=Fault::none ||
            r.result!=Result::none || !pciState(0)) return r.fail(Fault::pci);
        start=timer.nowUS();
        pci->ConfigurationWrite16(4,2);
        if (pciState(2) && (r.idleBefore=idle()) && sample()) r.idleAfter=idle();
        if (present()) {
            pci->ConfigurationWrite16(4,0);
            r.restored=pciState(0);
        }
        r.elapsed=timer.nowUS()-start;
        if (r.elapsed>=budgetUS) return r.fail(Fault::timeout);
        return r.clean() || r.fail(Fault::restore);
    }
};
} // namespace topaz::temperature
