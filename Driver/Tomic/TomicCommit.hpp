#pragma once
#include "../../Shared/Headers/TomicSetup.h"
#include "TomicAdjust.hpp"

// Pure description of the first virtual joint commit. This
// header is not linked to a live UserClient. There is no backend, no BAR
// offset and no generic write API. The virtual source is not a BNC route.
namespace topaz::tomic {

enum class Origin { expertDefault, kernelConstructor };
enum class Kind : uint32_t { route, serial, waitUS, adcRead, direction };
struct Step {
    Kind kind;
    uint32_t serial;
    uint64_t value;
};
struct Program {
    // Two 50-ohm inputs and a rising edge are the longest case.
    static constexpr unsigned limit=77;
    Step steps[limit]{};
    uint32_t count=0;
    uint32_t delayUS=0;

    static Program preview(const uint8_t *image,size_t size,
                           PXIeTomicInput first,PXIeTomicInput second,
                           uint32_t source,uint32_t rising,double level,
                           Origin origin=Origin::expertDefault) {
        const PXIeTomicSetup s=pxieTomicSetup(image,size,first,second,source,rising,level);
        Program p{};
        if (!s.ready) return p;
        bool good=true;
        auto add=[&](Kind kind,uint32_t cmd,uint64_t data) {
            if (p.count>=limit) { good=false; return; }
            p.steps[p.count++]={kind,cmd,data};
        };
        auto serial=[&](uint32_t cmd,uint64_t data) { add(Kind::serial,cmd,data); };
        auto wait=[&](uint32_t us) { p.delayUS+=us; add(Kind::waitUS,0,us); };
        constexpr uint32_t select=0x02520701, relay=0x0f422410, latch=0x025e0701;
        // Expert 10230 maps to 10. The bare kernel starts at 2.
        // Both select 0xa0 after the initial two waits.
        if (origin!=Origin::expertDefault && origin!=Origin::kernelConstructor) return {};
        const uint32_t firstSelect=origin==Origin::expertDefault ? 0xa0:0x20;
        add(Kind::route,0,16);
        for (unsigned i=0;i<2;++i) { serial(select,firstSelect); wait(10000); }
        serial(select,0xa0);
        wait(500);
        uint32_t shared=0, dacUpdates=0;
        for (unsigned i=0;i<2;++i) {
            const PXIeTomicPath &in=s.path[i];
            const PXIeTomicRelay &r=in.relay;
            const uint32_t channel=0x180000+(i<<16);
            if (in.numeric.offsetDAC!=0x8000) {
                serial(0x065a1701,channel|in.numeric.offsetDAC);
                ++dacUpdates;
            }
            if (in.compensation.code) {
                serial(0x060e1701,channel|in.compensation.code);
                ++dacUpdates;
            }
            shared|=r.latch<<(2*i);
            const uint32_t command=relay+(i<<18);
            if (r.transitions==2) {
                serial(command,r.word|(1u<<24));
                serial(latch,shared);
                wait(r.jointTimerUS-1000);
            }
            serial(command,r.word);
            serial(latch,shared);
            wait(r.transitions==2 ? 1000:r.jointTimerUS);
        }
        if (shared!=s.latch || p.delayUS!=20500+s.relayTimeUS) return {};
        // The joint preview models the first configuration, with a
        // status port returning idle on the first read and confirmation.
        struct Virtual {
            decltype(add) &emit;
            bool command(uint32_t word) {
                emit(Kind::serial,0x02021710,word);
                return true;
            }
            bool status(uint32_t &value) {
                emit(Kind::serial,0x02020f10,17);
                emit(Kind::adcRead,0x02031710,0);
                value=0;
                return true;
            }
            uint64_t nowUS() const { return 0; }
        } wire{add};
        TrimSession trim;
        if (!trim.apply(s.adc,wire) || !trim.matches(s.adc) || trim.evidence().committed!=15) return {};
        wait(500);
        serial(select,0xa1+source);
        for (unsigned slot=0;slot<3;++slot) {
            const uint64_t base=slot==2 ? 0x04111fd6dd:s.path[slot].relay.word;
            const uint64_t mux=slot==source ? 2:1;
            serial(relay+(slot<<18),base|(mux<<32));
        }
        if (rising) add(Kind::direction,0,0x20002c);
        const PXIeTomicPlan &edge=s.path[source].numeric;
        serial(0x06561701,0x180000|(edge.highDAC<<4));
        serial(0x06561701,0x190000|(edge.lowDAC<<4));
        wait(500);
        wait(500);
        // Plus three actions for each two-stage input.
        const unsigned total=66+dacUpdates+rising+3*(s.path[0].relay.transitions+s.path[1].relay.transitions-2);
        if (!good || p.count!=total || p.delayUS!=22000+s.relayTimeUS) return {};
        return p;
    }
};

} // namespace topaz::tomic
