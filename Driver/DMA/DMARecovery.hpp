#pragma once
#include "DMALink.hpp"

// A v19 replacement can retain the CHInCh state even though the FPGA has
// returned to cold. No endpoint register reads here. Never enable BME and
// never disclose, follow or replay the old mapping's address.
namespace topaz::dma {
struct Recovery {
    enum class Error : uint32_t {none, target, busy, decode, identity, channel, mode,
                                 address, clear, revert, confirm, command};
    bool attempted=false, finished=false, restored=false;
    Error error=Error::none;
    uint32_t before=0, after=0, state=0, initial=missing, final=missing;
    uint32_t reads=0,writes=0,offset=0,observed=0;
    bool ok() const {
        return attempted && finished && restored && error==Error::none &&
            before==link::all && after==link::all && final==link::originalMode;
    }
    void meta(uint64_t *v) const {
        v[0]=pair(uint32_t(error),ok());
        v[1]=pair(before,after);
        v[2]=pair(initial,final);
        v[3]=pair(reads,writes);
        v[4]=state;
        v[5]=pair(offset,observed);
        v[6]=restored;
    }
    template<class PCI>
    void run(PCI *pci,uint8_t bar,bool valid) {
        if (attempted) return;
        attempted=true;
        finished=true;
        if (!valid || !pci) { error=Error::target; return; }
        auto command=[&](uint16_t expected) {
            uint16_t value=0xffff;
            pci->ConfigurationRead16(4,&value);
            return value==expected;
        };
        if (!command(0)) { error=Error::busy; return; }
        pci->ConfigurationWrite16(4,2);
        auto get=[&](uint32_t a,uint32_t &v) {
            v=missing;
            pci->MemoryRead32(bar,a,&v);
            ++reads;
            offset=a;
            observed=(a==0x2248 || a==0x224c) ? 0 : v;
            return v!=missing;
        };
        auto check=[&](uint32_t a,uint32_t expected) {
            uint32_t v;
            return get(a,v) && v==expected;
        };
        auto stopped=[&](uint32_t &mask) {
            for (uint32_t i=0;i<16;++i) {
                uint32_t op,ctrl;
                if (!get(0x2058+256*i,op) || (op&3)!=2 ||
                    !get(0x2054+256*i,ctrl) || (ctrl&link::controlMask)!=2) return false;
                mask|=1u<<i;
            }
            return true;
        };
        auto closed=[&]() {
            uint32_t lo,n;
            return get(0x2248,lo) && !(lo&~7u) && check(0x224c,0) &&
                get(0x2250,n) && !(n&~7u);
        };
        auto clear=[&]() -> Error {
            if (!command(2)) return Error::decode;
            if (!check(0,0xc0107ad0) || !check(0x10ac,0x76d01093) ||
                !check(0xc,0x50489030) || !check(0x10,0x02090004) ||
                !check(0x1c,0x2000) || !check(0x448,1)) return Error::identity;
            if (!stopped(before) || !get(0x2260,state) ||
                (state&(link::err|4095))!=2) return Error::channel;
            if (!get(0xa4,initial)) return Error::mode;
            const bool wide=initial==link::modeLA;
            if (!wide && initial!=link::originalMode) return Error::mode;
            // HBRCR can return to its original value independently of CHLAR.
            // Inspect both halves and CHLSR before deciding whether to clear.
            uint32_t lo,n;
            if (!get(0x2248,lo) || !check(0x224c,0) || !get(0x2250,n) ||
                ((lo&~7u)&(page-1)) || ((n&~7u)!=48 && (n&~7u)!=32 && (n&~7u)!=0))
                return Error::address;
            if (wide || (lo&~7u) || (n&~7u)) {
                if (!(state&link::done)) return Error::channel;
                if (!command(2)) return Error::decode;
                pci->MemoryWrite64(bar,0x2248,0);
                pci->MemoryWrite32(bar,0x2250,0);
                writes+=2;
                if (!closed()) return Error::clear;
            }
            if (wide) {
                if (!command(2) || !check(0xa4,link::modeLA)) return Error::revert;
                pci->MemoryWrite32(bar,0xa4,link::originalMode);
                ++writes;
            }
            if (!get(0xa4,final) || final!=link::originalMode || !closed() ||
                !stopped(after) || !check(0x448,1)) return Error::confirm;
            return Error::none;
        };
        error=clear();
        pci->ConfigurationWrite16(4,0);
        restored=command(0);
        if (!restored && error==Error::none) error=Error::command;
    }
};
} // namespace topaz::dma
