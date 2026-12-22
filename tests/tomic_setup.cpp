#include "../Driver/Tomic/TomicUpdate.hpp"
#include <array>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>

namespace {
using topaz::tomic::Program;
using topaz::tomic::Kind;
using topaz::tomic::Origin;
uint8_t image[0x7000];
void put(unsigned pos,uint32_t n) { std::memcpy(image+pos,&n,4); }
void real(unsigned pos,float x) { std::memcpy(image+pos,&x,4); }
using Input=PXIeTomicInput;
using Setup=PXIeTomicSetup;

std::array<Input,102> catalog() {
    std::array<Input,102> entries{};
    unsigned count=0;
    for (unsigned z:{1000000,50}) for (unsigned mv:{50,100,200,500,1000,2000,5000,10000,20000,50000}) {
        if (z==50 && mv>5000) continue;
        for (unsigned ac:{0,1}) for (unsigned band:{0,20,175}) {
            auto &row=entries.at(count++);
            row={z,ac,band,mv,0};
            for (unsigned ch:{0,1}) for (unsigned edge:{0,1}) {
                PXIeTomicKeys k;
                assert(pxieTomicKeys(ch,z,z==50 ? ac:0,band,mv,edge,&k)==PXIeTomicOK);
                put(k.mid,30000+1000*ch+band+(z==50 ? 600+200*ac:0));
                real(k.range,float(mv)*.001125f);
                real(k.zero,0);
                real(k.slope,32000);
                put(k.lowMid,1900+ch+edge*7);
                put(k.highMid,2100+ch+edge*7);
                real(k.lowSlope,2020+edge*20);
                real(k.highSlope,2110+edge*20);
            }
        }
    }
    assert(count==entries.size());
    for (unsigned i=0;i<6;++i) put(692+i*4,0x7200+i);
    for (unsigned i=0;i<4;++i) {
        put(18048+i*4,500+i);
        put(18144+i*4,510+i);
        put(18240+i*4,520+i);
    }
    put(8044,78);
    put(8040,179);
    return entries;
}

Setup preview(Input a,Input b,uint32_t source=0,uint32_t rising=1,double level=0) {
    return pxieTomicSetup(image,sizeof image,a,b,source,rising,level);
}

void checkPaths(const std::array<Input,102> &entries) {
    unsigned total=0;
    for (auto a:entries) for (auto b:entries) for (unsigned i:{0,1}) for (unsigned edge:{0,1}) {
        a.offsetV=pxieTomicOffsetBound(a.ohm,a.rangeMV)>0 ? 0.015625:0;
        b.offsetV=pxieTomicOffsetBound(b.ohm,b.rangeMV)>0 ? -0.015625:0;
        const auto plan=preview(a,b,i,edge);
        assert(plan.ready==1 && plan.source==i && plan.rising==edge);
        assert(plan.tdc.minCode==78 && plan.tdc.maxCode==179);
        unsigned latch=0,spent=0;
        for (unsigned j:{0,1}) {
            const auto &p=plan.path[j];
            const auto &v=p.numeric;
            const auto &r=p.relay;
            const Input c=j ? b:a;
            assert(!p.issues && v.status==PXIeTomicOK && v.adc==j*2 && v.actualOffset==c.offsetV);
            const bool low=c.ohm==50;
            const unsigned cap=low || c.rangeMV>=20000 ? 2:c.rangeMV>=2000 ? 1:0;
            assert(p.compensation.code==0x7200+3*j+cap);
            assert(v.offsetDAC==30000+1000*j+c.filterMHz+(low ? 600+200*c.ac:0)-32000*c.offsetV);
            assert(v.bandMHz==(c.filterMHz ? c.filterMHz:low ? 500:300));
            if (i==j) assert(v.lowV<v.highV && v.lowDAC && v.highDAC);
            else assert(v.lowV==0 && v.highV==0 && !v.lowDAC && !v.highDAC);
            assert(r.transitions==(low ? 2u:1u));
            assert(!(r.word>>37) && !((r.word>>32)&3) && !(low && r.word&(1<<24)));
            latch|=(2*(1-c.ac)+(low && c.rangeMV>=2000))<<(2*j);
            spent+=low ? 43650:c.rangeMV==50000 ? 40600:40650;
        }
        assert(plan.latch==latch && plan.relayTimeUS==spent);
        for (unsigned j=0;j<4;++j) {
            const auto &t=plan.adc[j];
            assert(t.offset==500+j && t.gain==510+j && t.phase==520+j);
        }
        const auto p=Program::preview(image,sizeof image,a,b,i,edge,0);
        const uint32_t n=70+edge+3*((a.ohm==50)+(b.ohm==50));
        assert(p.count==n && p.delayUS==22000+spent);
        assert(p.steps[0].kind==Kind::route && p.steps[n-1].kind==Kind::waitUS);
        const auto initial=Program::preview(image,sizeof image,a,b,i,edge,0,Origin::kernelConstructor);
        assert(initial.count==p.count && initial.delayUS==p.delayUS);
        for (unsigned j=0;j<n;++j) {
            const auto &x=p.steps[j], &y=initial.steps[j];
            assert(x.kind==y.kind && x.serial==y.serial);
            if (j==1 || j==3) {
                assert(x.kind==Kind::serial && x.serial==0x02520701 && x.value==0xa0 && y.value==0x20);
            } else assert(x.value==y.value);
        }
        const auto &trigger=plan.path[i].numeric;
        assert(p.steps[n-3].value==0x190000+16*trigger.lowDAC);
        assert(p.steps[n-4].value==0x180000+16*trigger.highDAC);
        assert(p.steps[n-5].kind==(edge ? Kind::direction:Kind::serial));
        unsigned adc=0,waits=0;
        for (unsigned j=0;j<p.count;++j) {
            const auto &step=p.steps[j];
            adc+=(step.kind==Kind::adcRead);
            if (step.kind==Kind::waitUS) waits+=(unsigned)step.value;
        }
        assert(adc==8 && waits==p.delayUS);
        ++total;
    }
    assert(total==41616);
}

void changes(const std::array<Input,102> &entries) {
    using topaz::tomic::UpdateProgram;
    unsigned total=0, most=0;
    for (const auto &a:entries) for (const auto &b:entries) {
        auto last=preview(a,b);
        for (unsigned source:{0,1}) for (unsigned rising:{0,1}) {
            auto next=preview(b,a,source,rising);
            auto update=UpdateProgram::preview(last,next);
            const auto &d=update.change;
            const auto &p=update.program;
            assert(d.valid && d.source==source && d.direction==!rising);
            assert(d.relayMask<=3 && !(d.relayMask&d.deferredMask));
            assert(d.levels==bool(source || !rising));
            assert(p.count<=25 && d.delayUS<=88300 && d.serialCount<=18);
            most=most>p.count ? most:p.count;
            unsigned serial=0,directions=0,time=0;
            for (unsigned i=0;i<p.count;++i) {
                const auto &x=p.steps[i];
                switch (x.kind) {
                case Kind::serial:
                    assert(x.serial!=0x02021710 && x.serial!=0x02020f10);
                    ++serial;
                    break;
                case Kind::direction:
                    assert(x.value==0x20002e);
                    ++directions;
                    break;
                case Kind::waitUS: time+=unsigned(x.value); break;
                default: assert(false);
                }
            }
            assert(serial==d.serialCount && directions==d.direction && time==d.delayUS);
            if (d.direction || d.source) assert(d.relayMask==3);
            const auto noop=UpdateProgram::preview(next,next);
            assert(noop.change.valid && !noop.program.count && !noop.change.deferredMask);
            ++total;
        }
    }
    assert(total==41616 && most==25);

    const Input hi{1000000,0,0,1000,0}, low{50,0,0,1000,0};
    auto s=preview(hi,hi);
    auto changed=s;
    changed.path[0].relay.word|=1ull<<30;
    changed.path[0].relay.bandwidthID=6;
    auto held=UpdateProgram::preview(s,changed);
    assert(held.change.valid && held.change.deferredMask==1 && !held.program.count);
    changed.rising=0;
    auto flush=UpdateProgram::preview(s,changed);
    assert(flush.change.valid && !flush.change.deferredMask && flush.change.relayMask==3);
    assert(flush.program.count==7 && flush.program.delayUS==0 && flush.change.serialCount==6);
    assert(flush.program.steps[1].value & (1ull<<30));

    auto both=preview(low,low);
    assert(UpdateProgram::preview(s,both).change.path[0].enter50);
    assert(UpdateProgram::preview(both,s).change.path[1].leave50);
    assert(!pxieTomicUpdate(nullptr,&s).valid && !pxieTomicUpdate(&s,nullptr).valid);
    for (unsigned i=0;i<8;++i) {
        auto corrupt=s;
        switch (i) {
        case 0: corrupt.source=2; break;
        case 1: corrupt.ready=0; break;
        case 2: corrupt.rising=2; break;
        case 3: ++corrupt.adc[0].offset; break;
        case 4: ++corrupt.tdc.minCode; break;
        case 5: corrupt.path[1].issues=1; break;
        case 6: corrupt.path[0].relay.transitions=0; break;
        default: corrupt.path[1].compensation.code=65536;
        }
        for (auto order:{true,false}) {
            auto u=order ? UpdateProgram::preview(s,corrupt):UpdateProgram::preview(corrupt,s);
            assert(!u.change.valid && !u.program.count);
        }
    }
    std::puts("Tomic updates: 41616 transitions, held filters, impedance phases and stale paths passed");
}

void constructorChecks() {
    for (unsigned i=0;i<2;++i) for (unsigned cap:{0,1}) for (const unsigned z:{50,1000000})
        for (unsigned span:{1000,2000,50000}) {
            if (z==50 && span>5000) continue;
            const Input a{z,0,0,span,0};
            for (unsigned j=0;j<2;++j) {
                PXIeTomicKeys keys{};
                assert(pxieTomicKeys(j,z,0,0,span,1,&keys)==PXIeTomicOK);
                put(keys.mid,0x8000+i);
                for (unsigned k=0;k<3;++k) put(692+12*j+4*k,cap);
            }
            const auto joint=preview(a,a);
            const auto p=Program::preview(image,sizeof image,a,a,0,1,0);
            unsigned expected=600+50*(span!=50000)+3000*(z==50)+30000*i+10000*cap;
            if (!i && !cap && z!=50 && span<20000) expected+=6000;
            assert(joint.ready && joint.relayTimeUS==2*expected);
            assert(p.count==67+2*(i+cap)+6*(z==50) && p.delayUS==22000+2*expected);
        }
}

void failClosed() {
    const Input a{1000000,0,0,1000,0}, b{50,1,175,500,0};
    assert(preview(a,b).ready);
    assert(!pxieTomicSetup(nullptr,sizeof image,a,b,0,0,0).ready);
    assert(!pxieTomicSetup(image,sizeof image-1,a,b,0,0,0).ready);
    assert(!pxieTomicRelay(a,nullptr));
    for (Input bad:std::array<Input,8>{{
        {75,0,0,1000,0},{50,2,0,1000,0},{50,0,500,1000,0},{50,0,0,631,0},
        {50,0,0,10000,0},{50,0,0,5000,.01},{1000000,0,0,1000,NAN},{50,0,0,50,INFINITY}
    }}) assert(!preview(bad,b).ready && !preview(a,bad).ready);
    for (double x:{NAN,INFINITY,-INFINITY,.5001f,-.5001f}) assert(!preview(a,b,0,1,x).ready);
    assert(!preview(a,b,2).ready && !preview(a,b,1,2).ready);
    // The peer's unused comparator and opposite edge do not participate.
    auto s=preview(a,b);
    const auto k=s.path[1].numeric.keys;
    put(k.lowMid,0);
    assert(preview(a,b).ready && !preview(a,b,1).ready && preview(a,b,1,0).ready);
    put(k.lowMid,1908);
    auto mutation=[&](unsigned key,uint32_t value,uint32_t issue) {
        const uint32_t old=pxieTomicU32(image,key);
        put(key,value);
        auto test=preview(a,b);
        assert(!test.ready && (test.path[1].issues&issue) && !test.path[0].issues);
        assert(!test.latch && !test.relayTimeUS);
        assert(!Program::preview(image,sizeof image,a,b,0,1,0).count);
        put(key,old);
        assert(preview(a,b).ready);
    };
    mutation(k.range,0,PXIeHealthRange);
    mutation(k.mid,8191,PXIeHealthFrontGuard);
    mutation(k.zero,0x7fc00000,PXIeHealthResidual);
    mutation(s.path[1].compensation.offset,65536,PXIeHealthCaps);
    for (unsigned i:{18048,18144,18240}) for (unsigned j:{2,3}) mutation(i+4*j,1024,PXIeHealthTrim);
    for (unsigned pos:{8040,8044,8052}) {
        unsigned old=pxieTomicU32(image,pos);
        put(pos,0x7f800000);
        assert(!preview(a,b).ready);
        put(pos,old);
    }
    assert(preview(a,b).ready);
}
} // namespace

// A test-only process for comparison with NI-SCOPE in a virtual CPU.
// No device handle, file or process access. The first 28 KiB are a
// synthetic table, followed by human-readable pairs of typed choices.
int compare(Origin origin,bool update=false) {
    Setup prior{};
    if (std::fread(image,1,sizeof image,stdin)!=sizeof image) return 1;
    Input a{},b{};
    unsigned source,rising;
    double level;
    while (true) {
        int n=std::scanf("%u %u %u %u %lf %u %u %u %u %lf %u %u %lf",
            &a.ohm,&a.ac,&a.filterMHz,&a.rangeMV,&a.offsetV,
            &b.ohm,&b.ac,&b.filterMHz,&b.rangeMV,&b.offsetV,&source,&rising,&level);
        if (n==EOF && std::feof(stdin)) return 0;
        if (n!=13) return 2;
        Program p{};
        if (update) {
            const auto current=preview(a,b,source,rising,level);
            if (!current.ready) return 3;
            if (!prior.ready) { prior=current; continue; }
            const auto u=topaz::tomic::UpdateProgram::preview(prior,current);
            if (!u.change.valid) return 4;
            p=u.program;
            std::printf("%u %u ",u.change.relayMask,u.change.deferredMask);
            prior=current;
        } else p=Program::preview(image,sizeof image,a,b,source,rising,level,origin);
        std::printf("%u %u",p.count,p.delayUS);
        for (unsigned i=0;i<p.count;++i) {
            const auto &e=p.steps[i];
            std::printf(" %u %u %llu",unsigned(e.kind),e.serial,(unsigned long long)e.value);
        }
        std::puts("");
    }
}

int main(int argc,char **argv) {
    if (argc==2 && std::strcmp(argv[1],"--updates")==0) return compare(Origin::expertDefault,true);
    if (argc==2 && std::strcmp(argv[1],"--compare")==0) return compare(Origin::expertDefault);
    if (argc==2 && std::strcmp(argv[1],"--constructor")==0) return compare(Origin::kernelConstructor);
    if (argc!=1) return 1;
    auto entries=catalog();
    checkPaths(entries);
    changes(entries);
    failClosed();
    constructorChecks();
    std::puts("Tomic dual-input preview: 41,616 paired sequences and edges, ADC, compensation, unused fields and faults");
}
