#include "../Driver/Tomic/TomicFullReader.hpp"
#include "stream_bus.hpp"
#include <array>
#include <iostream>
#include <string>
#include <type_traits>

namespace f=topaz::analog::fullRate;
using Words=std::array<uint64_t,10>;

static Words events(uint64_t a,uint64_t b,unsigned phase=0,unsigned code=81) {
    const uint64_t start=10000, ref=start+a, next=ref+200000, other=next+b;
    const uint64_t fine=(phase<<8)+code;
    return {2ULL<<61|start,3ULL<<61|ref,7ULL<<61|ref,5ULL<<61|(ref+3)<<12|fine,2ULL<<61|next,
            4ULL<<61|(a+170002),3ULL<<61|other,7ULL<<61|other,5ULL<<61|(other+3)<<12|fine,4ULL<<61|(b+170002)};
}

static void limits() {
    f::Request r;
    unsigned split=0;
    for (auto size:{f::shortSize,f::longSize}) {
        const uint64_t edge=uint64_t(f::slot)*17;
        for (uint64_t pos=edge-2*size;pos<=edge+2*size;pos+=128) {
            assert(r.build(pos,size,pos+2*size));
            unsigned n=0;
            assert(r.parts==(pos<edge && pos+size>edge ? 2:1));
            for (unsigned j=0;j<r.parts;++j) {
                auto x=r.read[j];
                assert(x.seek+size<=f::slot && x.skip+x.keep<=size && x.skip%128==0 && x.keep%128==0);
                assert(x.seek+x.skip==(pos+n)%f::slot);
                n+=x.keep;
            }
            assert(n==size && !r.build(pos,size,pos+size-64));
            assert(!r.build(pos,size,pos+f::slot+64));
            if (r.parts==2) {
                ++split;
                assert(!r.build(pos,size,edge+size-64) && !r.build(pos,size,pos+f::slot));
                assert(r.build(pos,size,edge+size));
                assert(r.build(pos,size,edge-size+f::slot));
            }
        }
    }
    assert(split==370 && !r.build(1,f::shortSize,1ull<<25) && !r.build(0,128,1024));
    assert(!r.build(UINT64_MAX-127,f::shortSize,UINT64_MAX-63));
    assert(!r.build(0,f::shortSize,UINT64_MAX));
    const auto good=events(310000,640000);
    f::Pair pair;
    assert(pair.parse(good.data(),10,{80,180}));
    const auto before=pair.record[0].first;
    for (unsigned n=1;n<=128;++n) {
        auto c=good;
        for (auto j:{3,8}) c[j]-=(uint64_t(n+3)<<12);
        assert(pair.parse(c.data(),10,{80,180})==(n==19));
        assert(pair.record[0].first==before);
    }
    for (unsigned n=0;n<15;++n) if (n!=10) assert(!pair.parse(good.data(),n,{80,180}));
    assert(!pair.parse(nullptr,10,{80,180}));
    for (unsigned n=0;n<10;++n) {
        auto bad=good;
        bad[n]=0;
        assert(!pair.parse(bad.data(),10,{80,180}));
        for (uint64_t tag=0;tag<8;++tag) if (tag!=good[n]>>61) {
            bad[n]=(tag<<61)|(good[n]&((1ull<<61)-1));
            assert(!pair.parse(bad.data(),10,{80,180}));
        }
    }
    for (auto t: {PXIeTomicTDC{59,200},PXIeTomicTDC{60,201},PXIeTomicTDC{80,80},PXIeTomicTDC{180,80}})
        assert(!pair.parse(good.data(),10,t));
    for (uint64_t dt:{0ULL,159999ULL,160000ULL,16ULL*f::slot/64+1,(1ULL<<45)}) {
        const auto bad=events(dt,640000);
        assert(!pair.parse(bad.data(),10,{80,180}));
    }
    for (unsigned n:{1,2,3,4,5,6,7,8,9}) {
        auto bad=good;
        bad[n]+=n==3 || n==8 ? (128u<<12) : n==4 ? uint64_t(-200000) : 512;
        assert(!pair.parse(bad.data(),10,{80,180}));
    }
    assert(pair.record[0].first==before);
    const auto missing=events(uint64_t(f::slot)/64-169992,640000,15);
    assert(!pair.parse(missing.data(),10,{80,180}));
    // Independent borrow rule, including exact endpoints and clipped codes.
    for (unsigned phase=0;phase<16;++phase) for (unsigned code=0;code<256;++code) {
        const auto e=events(310000,640000,phase,code);
        assert(pair.parse(e.data(),10,{80,180}));
        for (const auto &v:pair.record) {
            const int64_t reference=(v.reference-v.start)*8+phase/2;
            const bool borrow=!(phase&1) && code>80;
            assert(v.first+f::pre==uint64_t(reference-borrow));
            assert(v.anchor(r) && r.logical==((v.first+f::pre-1024)*8/128)*128);
            assert(!v.window(f::count,r) && !v.window(UINT32_MAX,r));
        }
    }
}

enum class Inject { none, stopped, moved, wrong, stale, transport, roll, compare, seam };
static void trial(uint64_t a,uint64_t b,Inject type=Inject::none,unsigned when=0,unsigned phase=0) {
    auto state=std::make_unique<f::Reader>();
    const auto tags=events(a,b,phase);
    assert(state->begin(tags.data(),10,{80,180}) && !state->complete());
    assert(!state->begin(tags.data(),10,{80,180}));
    auto out=std::make_unique<f::Frame>();
    AnalogAnchorWave small;
    DepthWave large;
    unsigned calls=0;
    auto get=[&](auto tag,unsigned slot,unsigned seek,bool resume) {
        using W=std::remove_const_t<std::remove_pointer_t<decltype(tag)>>;
        W *w;
        if constexpr (std::is_same_v<W,AnalogAnchorWave>) w=&small;
        else w=&large;
        *w={};
        assert(slot<2 && seek%128==0 && seek<=f::slot-W::limit && resume==(calls!=0));
        w->slot=slot;
        w->seek=seek;
        w->resuming=resume;
        const bool fire=++calls==when;
        if (fire && type==Inject::stopped) return static_cast<W *>(nullptr);
        assert(!state->next(state->accepted,*out,[](auto t,unsigned,unsigned,bool){return t;}));
        Window bus;
        bus.initial=bus.payloadBytes=W::limit;
        bus.stride=W::slotSpan;
        bus.slot=slot;
        bus.seek=seek;
        if (fire && type==Inject::transport) bus.fault=22;
        if (resume) bus.reg(0x24800)=0x402;
        assert(w->begin());
        Test t(&bus,7,bus,bus,w->bus,w);
        t.run(true);
        assert(!bus.cmd && bus.issues<=1 && bus.grants<=1);
        if (!bus.fault) assert(w->qualified() && bus.completed==3 && bus.stoppedOnce && bus.seeks==3);
        if (fire) {
            if (type==Inject::moved) w->seek+=128;
            if (type==Inject::wrong) w->slot^=1;
            if (type==Inject::stale) w->resuming=!resume;
            if (type==Inject::roll) w->payload[0]|=1;
            if (type==Inject::compare || type==Inject::seam) w->payload[0]^=64;
        }
        return w;
    };
    unsigned segments=0, held=0;
    for (unsigned n=0;n<f::Reader::total;++n) {
        const unsigned was=calls;
        assert(!state->next(n+1,*out,get) && calls==was);
        if (!state->next(n,*out,get)) {
            assert(type!=Inject::none && state->fault!=f::Fault::none && !state->complete());
            assert(!state->next(n,*out,get) && !state->begin(tags.data(),10,{80,180}));
            if (type==Inject::compare) assert(state->fault==f::Fault::anchor);
            else if (type==Inject::seam) assert(state->fault==f::Fault::overlap);
            else assert(state->fault==f::Fault::transfer && calls==when);
            return;
        }
        assert(out->number==n && out->segment==n/f::Reader::frames && calls-was==out->parts);
        assert(out->skip%8==0 && out->keep%8==0);
        if (n%f::Reader::frames==0) {
            assert(!held || held==f::bytes);
            held=0;
            ++segments;
        } else held+=out->keep;
        const unsigned length=n%f::Reader::frames ? f::longSize:f::shortSize;
        for (unsigned k=0;k<length/2;++k) {
            const auto v=uint16_t(out->data[k/4]>>(16*(k%4)));
            const uint16_t mutation=type==Inject::compare && n==0 && k==0 ? 64:0;
            assert((v^mutation)==uint16_t((((out->logical/2+k)%(f::slot/2))%73)<<6));
        }
    }
    assert(type==Inject::none && held==f::bytes && segments==2);
    assert(state->complete() && state->retained==42238976 && state->seams==1374);
    assert(!state->next(f::Reader::total,*out,get) && state->transfers==calls);
}

// The Python oracle sends event words via stdin. No device interface.
static int compare() {
    uint64_t s[8]{};
    PXIeTomicTDC t{};
    while (std::cin>>t.minCode>>t.maxCode>>s[2]>>s[3]>>s[4]>>s[5]) {
        s[7]=s[3];
        f::Record r;
        if (!r.plan(s,0,t)) {std::cout<<"reject\n"; continue;}
        std::cout<<r.first;
        for (unsigned i=0;i<=f::count;++i) {
            f::Request p;
            assert(i ? r.window(i-1,p) : r.anchor(p));
            std::cout<<' '<<p.logical<<' '<<p.parts;
            for (unsigned j=0;j<p.parts;++j)
                std::cout<<' '<<p.read[j].seek<<' '<<p.read[j].skip<<' '<<p.read[j].keep;
        }
        std::cout<<'\n';
    }
    return std::cin.eof()?0:1;
}

int main(int argc,char **argv) {
    if (argc==2 && std::string(argv[1])=="--compare") return compare();
    assert(argc==1);
    limits();
    constexpr uint64_t wrap=f::slot/64;
    for (auto x:{Inject::stopped,Inject::moved,Inject::wrong,Inject::stale,Inject::transport,Inject::roll})
        for (unsigned i:{1,2,3,4}) trial(wrap,wrap*2,x,i);
    trial(310000,640000,Inject::compare,1);
    trial(310000,640000,Inject::seam,3);
    trial(310000,640000);
    trial(wrap,2*wrap);
    trial(wrap+128,4*wrap+80000,Inject::none,0,15);
    trial(16*wrap,7*wrap-86812,Inject::none,0,7);
    puts("Full analog geometry: 4096 phase/code inputs, 370 split positions, 8 virtual records and 26 faults");
}

