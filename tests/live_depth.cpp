#include "../Driver/Tomic/TomicSegments.hpp"
#include "../Shared/Headers/ModuleRoute.h"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <initializer_list>

using namespace topaz::analog::fullRate;
using Depth=topaz::record::LiveDepth;
using Index=Segmented<1,true>;

template<unsigned N> static void compare(const uint64_t *events,Depth d) {
    Segmented<N,true> index;
    assert(d.valid() && d.enabled() && index.parseLive(events,5*N,{73,171},2,nullptr,true,d));
    for (unsigned j=0;j<N;++j) {
        auto &r=*index.at(j);
        Request a,b;
        assert(!r.template contained<index.span>() && !index.request(j,0,a) && !index.request(j,1,b));
        assert(r.template liveWindows<index.span>(a,b));
        printf("%llu %llu %llu %llu\n",d.lead(),d.trail(),(unsigned long long)r.first,
               (unsigned long long)r.referenceGroup());
        for (auto *item:{&a,&b}) {
            for (unsigned n=0;n<item->parts;++n) {
                const auto &s=item->read[n];
                printf("%llu %u %u %u %u\n",(unsigned long long)item->logical,item->length,j*index.span+s.seek,s.skip,s.keep);
            }
        }
    }
}

// The rule written a second time, in tenths of a percent and whole ticks.
static unsigned expectedBefore(unsigned groups,unsigned permille) {
    const double ticks=groups/8;
    double at=0;
    while (at+.5<=ticks*permille/1000) ++at;
    return unsigned(at<ticks-1 ? at:ticks-1)*8;
}
static constexpr unsigned places[]={0,1,2,37,100,125,249,251,333,499,501,666,749,751,875,998,999,1000};

static unsigned boundaries(Depth d) {
    const unsigned n=d.groups(),visible=expectedBefore(n,d.quarter<4 ? d.quarter*250:d.permille);
    const uint64_t turn=74ull*Index::span/8;
    const unsigned length=n==2048 ? 3872:n+32;
    assert(d.before()==length+visible && d.after()==2*length-visible);
    unsigned splits=0,examined=0;
    // Position every individual group of the physical transfer on the
    // boundary. Exercise the smallest accepted post count and all low
    // address bits. Include exactly-ending and exactly-starting reads.
    for (unsigned i=0;i<=length+16;i++) {
        uint64_t center=turn+visible+16-i;
        const uint64_t dt=center/8,ref=100000+dt;
        const uint64_t fine=((ref+3)<<12)|((center%8)*2<<8)|73;
        uint64_t w[5]={2ull<<61|100000,3ull<<61|ref,7ull<<61|ref,
                       5ull<<61|fine,4ull<<61|(dt+d.trail())};
        Index index;
        assert(index.parseLive(w,5,{73,171},2,nullptr,true,d));
        const auto &r=*index.at(0);
        assert(r.first+length+visible==center && r.referenceGroup()==center);
        Request a,b;
        assert(r.liveWindows(a,b) && b.logical==(center-visible)/16*128);
        // Around the reference, but never outside the frame.
        const uint64_t base=(center-visible)/16*16,wanted=base+visible/16*16;
        const uint64_t lowest=base+1024,highest=base+length-PXIeWaveBytes/8+1024;
        assert(a.logical==(n==2048 ? base:(wanted<lowest ? lowest:wanted>highest ? highest:wanted)-1024)*8);
        if (n!=2048 && visible>=1024 && visible<=n-1088) assert(a.logical<=center*8 && center*8<a.logical+a.length);
        const auto floor=r.first*8,end=floor+3*length*8;
        Request shortA,shortB;
        const auto half=Index::span/2;
        assert(r.liveWindows<half>(shortA,shortB));
        for (auto *item:{&a,&b}) {
            const auto &paired=item==&a ? shortA:shortB;
            assert(paired.parts==item->parts && paired.logical==item->logical && paired.length==item->length);
            uint64_t pos=item->logical;
            if (item->parts==2) ++splits;
            for (unsigned j=0;j<item->parts;++j) {
                const auto &s=item->read[j];
                assert(s.keep && s.seek%128==0 && s.seek+item->length<=Index::span);
                assert((pos-s.skip)%Index::span==s.seek && s.skip+s.keep<=item->length);
                assert(pos-s.skip>=floor && pos-s.skip+item->length<=end && end<=r.written);
                // This crossing sits at exactly 148 half-slot turns.
                // Each DMA must stay inside its own selected half.
                const auto &p=paired.read[j];
                assert(p.seek==(pos-s.skip)%half && p.seek+item->length<=half);
                assert(p.skip==s.skip && p.keep==s.keep);
                pos+=s.keep;
            }
            assert(pos==item->logical+item->length);
        }
        ++examined;
    }
    assert(splits==length-16+PXIeWaveBytes/8-16);
    return examined;
}

static void reject(Depth d) {
    const auto dt=d.lead(),ref=100000+dt;
    uint64_t w[5]={2ull<<61|100000,5ull<<61|((uint64_t(ref)+3)<<12)|73,7ull<<61|ref,
                   3ull<<61|ref,4ull<<61|(dt+d.trail())};
    auto parse=[&](Depth layout) {
        Index index;
        return index.parseLive(w,5,{73,171},2,nullptr,true,layout);
    };
    assert(parse(d) && !parse({}) && !parse({0,1}) && !parse({1,0}) && !parse({2,2}) && (!parse({1,4}) || (d.tiles==1 && !d.visibleBefore())));
    for (unsigned tiles:{1u,4u,16u}) for (unsigned q:{1u,2u,3u}) {
        Depth alt{tiles,q};
        // At 4k, 24.9 and 25.1% are the same whole tick as 25%.
        assert(parse(alt)==(alt==d || (alt.tiles==d.tiles && alt.visibleBefore()==d.visibleBefore())));
    }
    for (unsigned place:places) {
        const Depth alt{d.tiles,4,1,false,PXIeDeepGroups,place};
        assert(!parse(alt) || alt.visibleBefore()==d.visibleBefore());
    }
    w[1]+=98; // one borrowed group at the first permitted tick
    assert(!parse(d));
    w[1]-=98;
    --w[4];
    assert(!parse(d));
    w[4]+=9;
    assert(parse(d));
    ++w[4];
    assert(!parse(d));
}

static void pairs(Depth d) {
    using Pair=Segmented<2,true>;
    uint64_t w[10]{};
    const uint64_t dt=Pair::span/64;
    uint64_t start=100000;
    for (unsigned j=0;j<2;++j) {
        auto row=w+5*j;
        const auto ref=start+dt;
        row[0]=2ull<<61|start;row[1]=5ull<<61|((ref+3)<<12)|73;
        row[2]=3ull<<61|ref;row[3]=7ull<<61|ref;row[4]=4ull<<61|(dt+d.trail());
        start=ref+d.trail()+1;
    }
    auto accept=[&](Depth depth,bool held=true) {
        Pair p;
        if (!p.parseLive(w,10,{73,171},2,nullptr,held,depth)) {
            assert(!p.at(0) && !p.at(1));
            return false;
        }
        for (unsigned j=0;j<2;++j) {
            Request a,b;
            // REF is on the wrap. Without a pretrigger nothing is split.
            const unsigned parts=depth.visibleBefore() ? 2:1;
            assert(p.at(j)->liveWindows<Pair::span>(a,b) && a.parts==parts && b.parts==parts);
            Request none;
            assert(!p.request(j,1,none));
            for (auto x:{a,b}) {
                if (parts==1) {
                    assert(!x.read[0].seek && x.read[0].keep==x.length);
                    continue;
                }
                assert(x.read[0].seek+x.length==Pair::span && !x.read[1].seek);
                assert(x.read[0].keep+x.read[1].keep==x.length);
            }
        }
        return true;
    };
    assert(!accept({}) && !accept({8,2}) && !accept({4,0}));
    assert(accept(d) && accept(d,false));
    auto t=w[4];w[4]=w[5];w[5]=t;
    assert(accept(d));
    for (unsigned i=0;i<10;++i) {
        auto old=w[i];
        w[i]=w[(i+1)%10];
        assert(!accept(d));
        w[i]=old;
    }
    w[5]+=2; // First writer would still be active in the second slot.
    assert(!accept(d));
    w[5]-=2;
    w[9]--;
    assert(!accept(d));
    ++w[9];
    // Each wait fits separately. Their sum exceeds a single held arm.
    uint64_t gap=uint64_t(PXIeLiveRefHoldUS)*157;
    for (unsigned i:{4u,6u,7u,8u}) w[i]+=gap*((w[i]>>61)==5?4096:1);
    assert(!accept(d));
}

int main(int argc,char **argv) {
    if (argc==2 && (!strcmp(argv[1],"--compare") || !strcmp(argv[1],"--pair-compare"))) {
        unsigned n,q;
        const bool pair=!strcmp(argv[1],"--pair-compare");
        while (scanf("%u %u",&n,&q)==2) {
            uint64_t w[10]{};
            for (unsigned i=0;i<(pair?10u:5u);++i) {
                unsigned long long v;
                if (scanf("%llu",&v)!=1) return 1;
                w[i]=v;
            }
            if (pair) compare<2>(w,{n,q});
            else compare<1>(w,{n,q});
        }
        return feof(stdin)?0:1;
    }
    assert(argc==1);
    unsigned examined=0;
    for (unsigned tiles:{1u,4u,16u}) for (unsigned q:{1u,2u,3u}) {
        Depth d{tiles,q};
        for (unsigned k:{15u,16u,17u,18u,19u,20u,25u,36u,37u,38u,40u,50u,80u,125u,500u,2500u}) {
            Depth divided{tiles,q,k};
            assert(divided.valid() && divided.lead()==d.lead()*k && divided.groups()==d.groups());
            const uint64_t dt=divided.lead()+37*k+3, ref=100000+dt;
            const uint64_t stop=(dt+divided.trail())/k;
            uint64_t w[]={2ull<<61|100000,3ull<<61|ref,7ull<<61|ref,5ull<<61|(ref<<12)|73,4ull<<61|stop};
            Index a,b,c;
            assert(a.parseLive(w,5,{73,171},2,nullptr,true,divided));
            assert(a.at(0)->referenceGroup()==dt*8/k);
            --w[4];
            assert(!b.parseLive(w,5,{73,171},2,nullptr,true,divided));
            w[3]=w[4]+1;
            assert(c.parseLive(w,4,{73,171},2,nullptr,true,divided,true));
            assert(c.at(0)->referenceGroup()==a.at(0)->referenceGroup());
        }
        reject(d);
        pairs(d);
        examined+=boundaries(d);
        auto token=PXIeLiveRefBatch(1,0x240,tiles,0);
        auto active=PXIeLiveRefPosition(token,q);
        assert(active && !PXIeLiveRefPosition(active,q) && !PXIeLiveRefPosition(token,q+4));
        assert(!PXIeLiveRefPosition(0,q) && PXIeLiveRefPosition(token,0)==token);
        assert(!PXIeLiveRefRate(1,q,0) && PXIeLiveRefRate(50,q,0)==(PXIeDeepRateTag|50u));
    }
    // Free positions. The aperture never changes, so its cost does not.
    unsigned placed=0;
    for (unsigned tiles:{1u,4u,16u}) {
        const Depth whole{tiles,2};
        for (unsigned place=0;place<=1000;++place) for (unsigned k:{1u,19u,2500u}) {
            const Depth d{tiles,4,k,false,PXIeDeepGroups,place};
            const bool preset=place==250 || place==500 || place==750;
            assert(d.valid()!=preset);
            assert(d.visibleBefore()==expectedBefore(d.groups(),place) && d.visibleBefore()+8<=d.groups());
            assert(d.lead()+d.trail()==(whole.lead()+whole.trail()-1)*k+1);
            assert(d.fillUS()<=53*k && d.witness()%16==0 && d.witness()+PXIeWaveBytes/8<=d.transfer());
            assert(PXIeLiveRefRate(k,4,place)==(0x58000000u|place<<12|k));
        }
        assert((!Depth{tiles,4,1,false,PXIeDeepGroups,1001}.valid() && !Depth{tiles,3,1,false,PXIeDeepGroups,1}.valid()));
        assert((!Depth{tiles,5}.valid() && !Depth{0,0,1,false,PXIeDeepGroups,7}.valid()));
        for (unsigned place:places) {
            const Depth d{tiles,4,1,false,PXIeDeepGroups,place};
            // At 4k the neighbours of a preset round to the same tick.
            const auto active=PXIeLiveRefPosition(PXIeLiveRefBatch(1,0x240,tiles,0),4);
            assert((active>>53&7)==7 && PXIeLiveRefPair(active,0) && PXIeLiveRefHoldoff(active,0,3));
            reject(d);
            pairs(d);
            examined+=boundaries(d);
            ++placed;
        }
    }
    // The stopped ring. Every setting stays whole ticks inside it.
    for (unsigned bits=17;bits<=28;++bits) for (unsigned place=0;place<=1000;++place) for (unsigned k:{1u,15u,2500u}) {
        const unsigned groups=bits==28 ? PXIeRecordMaxPoints/2:1u<<bits,ticks=groups/8;
        const bool preset=place==250 || place==500 || place==750;
        const Depth d{4,preset ? place/250:4,k,true,groups,preset ? 0:place};
        uint64_t at=(uint64_t(ticks)*place*2+1000)/2000;
        const unsigned tail=256;
        at=at<256 ? 256:at>ticks-tail ? ticks-tail:at;
        assert(d.valid() && d.residentBefore()==at*8 && d.lead()==(at+10)*k && d.lead()+d.trail()==uint64_t(ticks+18)*k);
        assert(d.fillUS()+uint64_t(d.tailUS())<=536870913u);
        assert(k>1 || (d.fillUS()<=214747 && d.tailUS()<=214747));
    }
    printf("Live REF: %u compact frame boundaries, nine presets, %u free positions and STOP bounds passed\n",examined,placed);
}
