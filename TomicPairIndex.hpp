#pragma once
#include "TomicFullWindow.hpp"
#include "TomicSegments.hpp"

// Offline validation of an analog source and a digital receiver.
// All addresses below are offsets into the relevant completed slot.
// Nothing in this file arms a device or accepts a physical address.
namespace topaz::analog::fullRate {
struct Receiver {
    Pair slots{};
    bool parse(const uint64_t *words, unsigned size,record::Origin origin={}) {
        if (!words || size!=8 || !origin.joint()) return false;
        constexpr unsigned order[]={2,3,7,4};
        constexpr uint64_t mask=(uint64_t(1)<<61)-1;
        Pair next{};
        for (unsigned i=0;i<2;++i) {
            const uint64_t *p=words+4*i;
            for (unsigned k=0;k<4;++k)
                if (p[k]>>61!=order[k] || !(p[k]&mask)) return false;
            const uint64_t start=p[0]&mask,ref=p[1]&mask,end=p[3]&mask;
            if (ref<=start || ref!=(p[2]&mask) ||
                (i && start<next.record[0].reference+origin.trail())) return false;
            const uint64_t dt=ref-start;
            if (dt<origin.lead() || dt>16ULL*slot/64 ||
                end<dt+origin.trail() || end>dt+origin.trail()+8) return false;
            // The receiver has no tag 5. Its trigger group uses the
            // whole coarse count. Do not borrow the source's fine phase.
            auto &r=next.record[i];
            r={start,ref,0,end*64,dt*PXIeRecordTimeFactor-origin.before(),origin};
            if (!r.contained()) return false;
        }
        slots=next;
        return true;
    }
};

// A common reference implies close agreement between spacings. A
// single tick difference is retained as a diagnostic, never converted
// into sample alignment. Absolute clocks have no shared origin here.
struct CoupledIndex {
    Pair source{};
    Receiver receiver{};
    uint64_t sourceInterval=0,receiverInterval=0;
    bool sameSpacing() const { return sourceInterval && sourceInterval==receiverInterval; }
    bool parse(const uint64_t *analog, unsigned a, PXIeTomicTDC bounds,
               const uint64_t *digital, unsigned b,record::Origin origin={}) {
        CoupledIndex next{};
        if (!origin.joint() || !next.source.parse(analog,a,bounds,origin) || !next.receiver.parse(digital,b,origin)) return false;
        const auto *s=next.source.record;
        const auto *r=next.receiver.slots.record;
        if (s[1].start<s[0].reference+origin.trail()) return false;
        const uint64_t x=s[1].reference-s[0].reference,y=r[1].reference-r[0].reference;
        if (!x || !y || (x>y ? x-y:y-x)>1) return false;
        next.sourceInterval=x;
        next.receiverInterval=y;
        *this=next;
        return true;
    }
};
// A and B can have unrelated epochs. A constant integer offset between
// their references may vary by one coarse tick due to quantization. Test
// every spacing, including nonadjacent events, without subtracting a
// B timestamp from an A timestamp or assigning a fine time to B.
template<unsigned N>
struct CoupledTrain {
    static constexpr unsigned count=N;
    static_assert(N==4 || N==8 || N==16);
    using Source=Segmented<count,true>;
    using Sink=Segmented<count,false>;
    static_assert(Source::span==Sink::span && Source::span*count==536870912);
    const Source *sender() const {return valid ? &source:nullptr;}
    const Sink *receiver() const {return valid ? &sink:nullptr;}
    struct Gap {
        uint64_t a=0,b=0;
        bool valid() const {return a && b && (a>b ? a-b:b-a)<=1;}
    };
    Gap gap(unsigned i,unsigned j) const {
        if (!valid || i>=j || j>=count) return {};
        return separation(i,j);
    }
    template<bool internalSteps=(N>4)>
    bool parse(const uint64_t *a,unsigned m,PXIeTomicTDC bounds,const uint64_t *b,unsigned n,record::Origin origin={}) {
        if (attempted) return false;
        attempted=true;
        if (!origin.joint() || (internalSteps && origin.code) ||
            !source.template parse<false,(internalSteps && N>4),internalSteps>(a,m,bounds,origin) || !sink.template parse<true,false,false,!internalSteps>(b,n,{},origin)) return false;
        for (unsigned i=0;i<count;++i)
            for (unsigned j=i+1;j<count;++j)
                if (!separation(i,j).valid()) return false;
        valid=true;
        return true;
    }
private:
    bool attempted=false,valid=false;
    Source source{};
    Sink sink{};
    Gap separation(unsigned i,unsigned j) const {
        const auto fromA=source.at(i),toA=source.at(j);
        const auto fromB=sink.at(i),toB=sink.at(j);
        if (!fromA || !toA || !fromB || !toB || toA->reference<=fromA->reference ||
            toB->reference<=fromB->reference || !fromA->tdc || !toA->tdc || fromB->tdc || toB->tdc) return {};
        return {toA->reference-fromA->reference,toB->reference-fromB->reference};
    }
};
using CoupledBurst=CoupledTrain<PXIeBurstCount>;
static_assert(PXIeRecordTimeFactor==8 && slot==268435456);
} // namespace topaz::analog::fullRate
