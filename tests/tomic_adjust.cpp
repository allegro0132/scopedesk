// All operations use synthetic settings and a virtual serial interface.
#include "../Driver/Tomic/TomicAdjust.hpp"
#include <array>
#include <cassert>
#include <cstdio>
#include <cstring>
#include <vector>

namespace {
using topaz::tomic::TrimDelta;
using Session=topaz::tomic::TrimSession;
using Results=Session::Values;
using Fault=Session::Fault;
constexpr unsigned query=0xffffffff;

struct Wire {
    unsigned selected=0,busy[4]{},calls=0,reads=0,failAt=0,unplug=0;
    uint64_t time=0,tick=1;
    std::vector<uint32_t> trace;
    Session *nested=nullptr;
    bool bounce=false;
    bool command(uint32_t word) {
        if (++calls==failAt) return false;
        if ((word>>16)==0x8f) {
            assert(word>=0x8f0001 && word<=0x8f0004);
            selected=word-0x8f0001;
        }
        trace.push_back(word);
        return true;
    }
    bool status(uint32_t &word) {
        if (++calls==failAt) return false;
        if (nested) {
            Results ignored{};
            Session *p=nested;
            nested=nullptr;
            assert(!p->apply(ignored,*this));
        }
        trace.push_back(query);
        time+=tick;
        ++reads;
        if (reads==unplug) word=0xffffffff;
        else if (busy[selected]) {
            --busy[selected];
            word=0x4281;
        } else word=bounce && reads==2 ? 1:0x4280;
        return true;
    }
    uint64_t nowUS() const { return time; }
};

void initial(Results &values) {
    for (unsigned lane=0;lane<4;++lane) values[lane]={530+lane,520+lane,512+lane};
}
void change(Results &values,unsigned changes) {
    for (unsigned lane=0;lane<4;++lane,changes>>=3) {
        if (changes&1) values[lane].phase=600;
        if (changes&2) values[lane].gain=601;
        if (changes&4) values[lane].offset=602;
    }
}
void sweep() {
    for (unsigned v=0;v<4096;++v) {
        Results a{};
        initial(a);
        Session t;
        Wire cold;
        assert(!t.valid() && !t.matches(a));
        assert(t.apply(a,cold) && t.matches(a));
        assert(t.evidence().committed==15 && cold.trace.size()==36);
        assert(t.evidence().reads==8 && t.evidence().writes==28);
        Wire b;
        change(a,v);
        unsigned mask=0;
        std::vector<uint32_t> expected;
        for (unsigned lane=0;lane<4;++lane) {
            const auto f=(v>>(lane*3))&7;
            if (f==0) continue;
            mask|=1u<<lane;
            expected.push_back(0x8f0001+lane);
            if (f&2) expected.push_back(0xa20259);
            if (f&4) expected.push_back(0xa0025a);
            if (f&1) expected.push_back(0xa40258);
            expected.push_back(0x900000|((f&1)<<7)|((f&2)<<4)|((f&4)<<1));
            b.busy[lane]=lane;
            for (unsigned i=0;i<2+lane;++i) expected.push_back(query);
            expected.push_back(0x900000);
        }
        assert(t.apply(a,b) && b.trace==expected && t.matches(a));
        assert(t.evidence().committed==mask);
        Wire identical;
        assert(t.apply(a,identical) && t.matches(a) && !identical.calls);
    }
}

void faults() {
    Results data{};
    initial(data);
    auto ended=[&](Session &t,Wire &b) {
        assert(!t.valid() && !t.matches(data));
        const auto e=t.evidence();
        const auto count=b.calls;
        assert(e.fault!=Fault::none && !t.apply(data,b));
        assert(count==b.calls && e.fault==t.evidence().fault && e.lane==t.evidence().lane);
    };
    for (unsigned pos=1;pos<=36;++pos) {
        Session t;
        Wire b;
        b.failAt=pos;
        assert(!t.apply(data,b) && b.calls==pos);
        assert(t.evidence().committed==(1u<<((pos-1)/9))-1);
        assert(t.evidence().lane==(pos-1)/9);
        ended(t,b);
    }
    for (unsigned read=1;read<=8;++read) {
        Session t;
        Wire b;
        b.unplug=read;
        assert(!t.apply(data,b) && t.evidence().fault==Fault::disconnected);
        assert(b.reads==read);
        ended(t,b);
    }
    for (unsigned i=0;i<4;++i) {
        for (unsigned k=0;k<3;++k) {
            Session t;
            Wire b;
            initial(data);
            auto &c=data[i];
            (k==0 ? c.offset:k==1 ? c.phase:c.gain)=1024;
            assert(!t.apply(data,b) && t.evidence().fault==Fault::invalid && !b.calls);
            ended(t,b);
        }
    }
    initial(data);
    for (unsigned n=0;n<5;++n) {
        Wire b;
        Session t;
        Fault reason=Fault::busy;
        switch (n) {
        case 0: b.busy[0]=Session::maxPolls; break;
        case 1: b.bounce=true; break;
        case 2: b.tick=5001; reason=Fault::clock; break;
        case 3: b.time=UINT64_MAX; reason=Fault::clock; break;
        case 4: b.nested=&t; reason=Fault::reentry; break;
        }
        assert(!t.apply(data,b) && t.evidence().fault==reason && b.reads<=129);
        assert(b.trace.back()==query && !t.evidence().committed);
        ended(t,b);
    }
    Wire near;
    Session done;
    near.busy[1]=Session::maxPolls-1;
    assert(done.apply(data,near) && done.matches(data));
    Wire boundary;
    Session edge;
    boundary.tick=5000;
    assert(edge.apply(data,boundary));
    for (unsigned i=0;i<4;++i) data[i]={0,1023,0};
    assert(edge.apply(data,boundary) && edge.matches(data));
    unsigned sent=0;
    auto put=[&](uint32_t) { ++sent; return true; };
    assert(!TrimDelta::stage(4,data[0],0,true,put));
    assert(!TrimDelta::stage(0,data[0],1,false,put));
    assert(!TrimDelta::stage(0,data[0],8,true,put));
    assert(!sent);
}

// Compact, deterministic trace for comparison with the NI kernel.
int emit() {
    unsigned first,v,n;
    while (std::scanf("%u %u %u",&first,&v,&n)==3) {
        if (first>1 || v>=4096 || n>=128) return 1;
        Session t;
        Wire discard,b;
        Results a{};
        initial(a);
        if (!first && !t.apply(a,discard)) return 2;
        change(a,v);
        for (unsigned i=0;i<4;++i) b.busy[i]=n;
        if (!t.apply(a,b) || !t.matches(a)) return 3;
        std::printf("%zu",b.trace.size());
        for (auto word:b.trace) std::printf(" %x",word);
        std::puts("");
    }
    return std::feof(stdin) ? 0:1;
}
} // namespace

int main(int argc,char **argv) {
    if (argc==2 && !std::strcmp(argv[1],"--compare")) return emit();
    if (argc!=1) return 1;
    sweep();
    faults();
    std::puts("Tomic ADC: 4096 incremental combinations, all cold interruptions, stale, busy and lost reads passed");
}

