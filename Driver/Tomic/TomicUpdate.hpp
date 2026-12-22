#pragma once
#include "../../Shared/Headers/TomicUpdate.h"
#include "TomicCommit.hpp"

// Serial transcript for offline comparison only. It cannot accept an
// address or send a command. The previous state is the last virtual
// configuration, which may include a deferred filter in the shadow.
namespace topaz::tomic {
struct UpdateProgram {
    Program program{};
    PXIeTomicUpdate change{};
    static UpdateProgram preview(const PXIeTomicSetup &before,const PXIeTomicSetup &after) {
        const auto d=pxieTomicUpdate(&before,&after);
        if (!d.valid) return {};
        Program p{};
        unsigned sent=0;
        bool ok=true;
        auto emit=[&](Kind kind,uint32_t command,uint64_t word) {
            if (p.count>=Program::limit) { ok=false; return; }
            p.steps[p.count++]={kind,command,word};
        };
        auto write=[&](uint32_t command,uint64_t value) {
            emit(Kind::serial,command,value);
            ++sent;
        };
        auto wait=[&](uint32_t us) {
            emit(Kind::waitUS,0,us);
            p.delayUS+=us;
        };
        auto mux=[](unsigned slot,unsigned source) { return uint64_t(slot==source ? 2:1)<<32; };
        uint32_t shared=before.latch;
        constexpr uint32_t relay=0x0f422410, latch=0x025e0701;
        constexpr uint64_t open=1ull<<24;
        for (unsigned i=0;i<2;++i) {
            const auto &step=d.path[i];
            const auto &target=after.path[i];
            const uint32_t command=relay+(i<<18), channel=0x180000+(i<<16);
            const uint64_t previous=mux(i,before.source);
            auto send=[&](uint64_t word,uint32_t us) {
                write(command,word|previous);
                write(latch,shared);
                wait(us);
            };
            if (step.leave50) send(before.path[i].relay.word|open,1000);
            if (step.offset) write(0x065a1701,channel|target.numeric.offsetDAC);
            if (step.compensation) write(0x060e1701,channel|target.compensation.code);
            shared=(shared&~(3u<<(2*i)))|(target.relay.latch<<(2*i));
            if (step.settleUS) {
                send(target.relay.word|(step.enter50 ? open:0),step.settleUS);
                if (step.enter50) send(target.relay.word,1000);
            }
        }
        if (d.source || d.direction || d.levels) {
            write(0x02520701,0xa1+after.source);
            for (unsigned i=0;i<3;++i) {
                const uint64_t base=i==2 ? 0x04111fd6dd:after.path[i].relay.word;
                write(relay+(i<<18),base|mux(i,after.source));
            }
            if (d.direction) emit(Kind::direction,0,after.rising ? 0x20002c:0x20002e);
            const auto &edge=after.path[after.source].numeric;
            write(0x06561701,0x180000|(edge.highDAC<<4));
            write(0x06561701,0x190000|(edge.lowDAC<<4));
            if (d.levels) wait(500);
            if (d.source) wait(500);
        }
        if (!ok || sent!=d.serialCount || p.delayUS!=d.delayUS || shared!=after.latch) return {};
        return {p,d};
    }
};
} // namespace topaz::tomic
