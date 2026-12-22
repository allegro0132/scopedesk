#include "../Driver/Tomic/TomicSegments.hpp"
#include "../Driver/Tomic/TomicPairIndex.hpp"
#include <array>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>

namespace f=topaz::analog::fullRate;
namespace {
unsigned accepted=0, refused=0, windows=0, divided=0;

template<unsigned N,bool A>
using Index=f::Segmented<N,A>;

template<unsigned N,bool A>
void exercise(uint64_t delay,unsigned phase,unsigned code) {
    using Plan=Index<N,A>;
    constexpr unsigned span=Plan::span;
    constexpr PXIeTomicTDC cal=A ? PXIeTomicTDC{73,171}:PXIeTomicTDC{};
    using Cells=std::array<uint64_t,Plan::words>;
    Cells events{};
    uint64_t start=7131098;
    unsigned cursor=0;
    for (unsigned j=0;j<N;++j) {
        const uint64_t elapsed=delay+3*j;
        const uint64_t ref=start+elapsed;
        auto push=[&](uint64_t type,uint64_t value) {events.at(cursor++)=type<<61|value;};
        push(2,start);
        push(3,ref);
        push(7,ref);
        if (A) push(5,((ref+3)<<12)|(phase<<8)|code);
        push(4,elapsed+PXIeCrossPostTicks+1);
        start=ref+PXIeCrossPostTicks+50;
    }
    if (A) for (unsigned i=5;i<cursor;i+=5) std::swap(events[i-1],events[i]);
    auto reject=[&](const uint64_t *p,unsigned length,PXIeTomicTDC t) {
        Plan bad{};
        f::Request q{};
        assert(!bad.parse(p,length,t) && !bad.valid());
        assert(!bad.parse(events.data(),cursor,cal) && !bad.at(0) && !bad.at(N-1));
        assert(!bad.request(0,0,q));
        ++refused;
    };
    Plan plan;
    typename Plan::Location out{};
    assert(!plan.valid() && !plan.at(0) && !plan.locate(0,0,0,out));
    assert(plan.parse(events.data(),cursor,cal));
    assert(plan.valid() && !plan.parse(events.data(),cursor,cal));
    assert(!plan.at(N) && !plan.at(UINT32_MAX));
    assert(!plan.locate(N,0,0,out) && !plan.locate(0,Plan::reads,0,out));
    assert(!plan.locate(N-1,UINT32_MAX,0,out));
    reject(nullptr,cursor,cal);
    reject(events.data(),cursor-1,cal);
    reject(events.data(),cursor+1,cal);
    reject(events.data(),cursor,A ? PXIeTomicTDC{90,89}:PXIeTomicTDC{73,171});
    for (unsigned i=0;i<cursor;++i) {
        auto x=events;
        x[i]&=(1ull<<61)-1;
        reject(x.data(),cursor,cal);
        x=events;
        x[i]&=7ull<<61;
        reject(x.data(),cursor,cal);
        if (events[i]>>61==5 || events[i]>>61==4 || events[i]>>61==7) {
            x=events;
            x[i]+=1ull<<32;
            reject(x.data(),cursor,cal);
        }
    }
    auto bad=events;
    std::swap(bad[0],bad[1]);
    reject(bad.data(),cursor,cal);
    bad=events;
    bad[1]=bad[1]-(delay-1);
    bad[2]=bad[2]-(delay-1);
    reject(bad.data(),cursor,cal);
    bad=events;
    bad[A ? (N==1 ? 4:5):3]=(4ull<<61)|(delay+PXIeCrossPostTicks-1);
    reject(bad.data(),cursor,cal);

    for (unsigned i=0;i<N;++i) {
        const auto &row=*plan.at(i);
        const auto dt=delay+3*i;
        const int clip=int(code)<73 ? 0 : int(code)>171 ? 98 : int(code)-73;
        const uint64_t target=A ? ((dt*16+phase)*98-clip)/196 : 8*dt;
        assert(row.first+f::pre==target);
        assert((row.tdc!=0)==A);
        const uint64_t first=row.first*8;
        const uint64_t retained=row.written>span ? row.written-span:0;
        uint64_t pos=first;
        bool anchor=false;
        for (unsigned frame=0;frame<Plan::reads;++frame) {
            const auto t=frame ? f::longSize:f::shortSize;
            const auto gap=frame==0 ? (f::pre-1024)*8 : frame==f::count ?
                f::bytes+128-t:(frame-1)*f::step;
            const uint64_t logical=first/128*128+gap;
            const auto modulo=logical%span;
            const unsigned parts=modulo+t>span ? 2:1;
            f::Request q;
            assert(plan.request(i,frame,q) && q.parts==parts && q.logical==logical && q.length==t);
            unsigned assembled=0;
            for (unsigned p=0;p<parts;++p) {
                assert(plan.locate(i,frame,p,out));
                assert(out.lower==i*span && out.upper==out.lower+span && out.length==t);
                assert(out.seek>=out.lower && out.seek+t<=out.upper && !(out.seek%128));
                assert(out.keep && out.skip+out.keep<=out.length);
                assert((logical+assembled)%span==out.seek-out.lower+out.skip);
                const uint64_t begin=logical+assembled-out.skip;
                assert(begin>=retained && begin+t<=row.written);
                assembled+=out.keep;
            }
            assert(assembled==t && !plan.locate(i,frame,parts,out));
            if (frame) {
                assert(logical+row.skip(frame-1)==pos);
                pos+=row.keep(frame-1);
                const auto witness=first/128*128+(f::pre-1024)*8;
                anchor|=logical<=witness && logical+t>=witness+f::shortSize;
            }
            ++windows;
            divided+=parts-1;
        }
        assert(pos==first+f::bytes && anchor);
    }
    ++accepted;
}

template<unsigned N,bool A>
void suite() {
    using Plan=Index<N,A>;
    constexpr uint64_t turn=Plan::span/64;
    for (uint64_t dt:{160001ull,166001ull,turn-701ull,turn+1ull,
                      turn+160001ull,turn*3ull+180ull,turn*15ull+50ull}) {
        exercise<N,A>(dt,0,73);
        if (A) {
            exercise<N,A>(dt,1,10);
            exercise<N,A>(dt,8,171);
            exercise<N,A>(dt,15,254);
        }
    }
}

template<unsigned N,bool A,bool listener=false,bool steps=false,bool fixedListener=false>
void compare(PXIeTomicTDC limits,topaz::record::Origin origin,unsigned window=0) {
    using Plan=Index<N,A>;
    Plan plan;
    uint64_t events[Plan::words]{};
    for (auto &x:events) {unsigned long long value;assert(std::scanf("%llu",&value)==1);x=value;}
    // B in the shared-input session uses the receiver's digital
    // timestamp decoder, without a phase code or the analog formula.
    if constexpr (N==2 && !A) {
        if (origin.code) {
            f::Receiver b;
            if (limits.minCode || limits.maxCode || !b.parse(events,8,origin)) {std::puts("reject");return;}
            for (unsigned j=0;j<2;++j) {
                const auto &r=b.slots.record[j];
                std::printf("slot %u %llu\n",j,(unsigned long long)r.first);
                for (unsigned k=0;k<Plan::reads;++k) {
                    f::Request req;
                    if (!(k ? r.window(k-1,req):r.anchor(req))) {std::puts("reject");return;}
                    for (unsigned i=0;i<req.parts;++i) {
                        const auto &d=req.read[i];
                        std::printf("%u %u %u %u %u %u %u %u\n",k,i,j*f::slot,(j+1)*f::slot,
                            j*f::slot+d.seek,req.length,d.skip,d.keep);
                    }
                }
            }
            return;
        }
    }
    if (!plan.template parse<listener,steps && (N>4),steps,fixedListener>(events,Plan::words,limits,origin,nullptr,window)) {std::puts("reject");return;}
    for (unsigned j=0;j<N;++j) {
        std::printf("slot %u %llu\n",j,(unsigned long long)plan.at(j)->first);
        for (unsigned k=0;k<Plan::reads;++k) {
            typename Plan::Location p{};
            for (unsigned i=0;plan.locate(j,k,i,p);++i)
                std::printf("%u %u %u %u %u %u %u %u\n",k,i,p.lower,p.upper,p.seek,p.length,p.skip,p.keep);
        }
    }
}
}

int main(int argc,char **argv) {
    const unsigned window=argc<2 ? 0u:!std::strcmp(argv[1],"--wait100") ? 1u:!std::strcmp(argv[1],"--wait200") ? 2u:0u;
    const bool fixedListener=argc>=2 && !std::strcmp(argv[1],"--compare-fixed-listener");
    const bool listener=argc>=2 && !std::strcmp(argv[1],"--compare-listener");
    const bool steps=argc==2 && !std::strcmp(argv[1],"--compare-steps");
    if ((argc==2 || argc==3) && (window || fixedListener || listener || steps || !std::strcmp(argv[1],"--compare"))) {
        if (argc==3) assert(std::strlen(argv[2])==1 && argv[2][0]>='1' && argv[2][0]<='3');
        topaz::record::Origin origin{argc==3 ? unsigned(argv[2][0]-'0'):0};
        unsigned count,tdc;
        PXIeTomicTDC t{};
        assert(std::scanf("%u%u%u%u",&count,&tdc,&t.minCode,&t.maxCode)==4);
        assert((count==1 || count==2 || count==4 || count==8 || count==16) && tdc<2);
        if (window) {
            assert(tdc);
            if (count==1) compare<1,true>(t,origin,window);
            if (count==2) compare<2,true>(t,origin,window);
            if (count==4) compare<4,true>(t,origin,window);
            if (count==8) compare<8,true>(t,origin,window);
            if (count==16) compare<16,true>(t,origin,window);
            return 0;
        }
        if (steps) {
            assert(tdc && (count==4 || count==8 || count==16));
            if (count==4) compare<4,true,false,true>(t,origin);
            if (count==8) compare<8,true,false,true>(t,origin);
            if (count==16) compare<16,true,false,true>(t,origin);
            return 0;
        }
        if (fixedListener) {
            assert(!tdc && (count==4 || count==8 || count==16));
            if (count==4) compare<4,false,true,false,true>(t,origin);
            if (count==8) compare<8,false,true,false,true>(t,origin);
            if (count==16) compare<16,false,true,false,true>(t,origin);
            return 0;
        }
        if (listener) {
            assert(!tdc && (count==4 || ((count==8 || count==16) && !origin.code)));
            if (count==4) compare<4,false,true>(t,origin);
            if (count==8) compare<8,false,true>(t,origin);
            if (count==16) compare<16,false,true>(t,origin);
            return 0;
        }
        if (count==1) return tdc ? (compare<1,true>(t,origin),0):(compare<1,false>(t,origin),0);
        if (count==2) return tdc ? (compare<2,true>(t,origin),0):(compare<2,false>(t,origin),0);
        if (count==4) return tdc ? (compare<4,true>(t,origin),0):(compare<4,false>(t,origin),0);
        if (count==16) return tdc ? (compare<16,true>(t,origin),0):(compare<16,false>(t,origin),0);
        return tdc ? (compare<8,true>(t,origin),0):(compare<8,false>(t,origin),0);
    }
    assert(argc==1);
    suite<1,false>();suite<1,true>();
    suite<2,false>();suite<2,true>();
    suite<4,false>();suite<4,true>();
    suite<8,false>();suite<8,true>();
    suite<16,false>();suite<16,true>();
    assert(divided && windows>40000);
    std::printf("Segmented: %u plans, %u refusals, %u windows, %u slot splits\n",
                accepted,refused,windows,divided);
}
