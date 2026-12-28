#include "passive_bus.hpp"
#include "trim_bus.hpp"
#include "band_fixture.hpp"
#include "../Driver/Tomic/TomicInput.hpp"
#include <fstream>

namespace rx=passive;
using RPhase=rx::Phase;
using RPage=rx::Page;
using RController=rx::Controller;
static constexpr uint64_t entry=456;
static unsigned runs=0;
static void checkGate(RPhase phase,bool local) {
    rx::Lease lease;
    lease.phase=phase;
    lease.internal=local;
    for (unsigned i=0;i<=PXIeRingFour+32;++i) {
        const bool closing=i==PXIeTopazQuery || i==PXIeTopazRecheck ||
            i==(local?PXIeManualQuery:PXIeInputQuery) || i==PXIeAnalogQuery || i==PXIeAnalogPage ||
            i==PXIeTrimQuery || i==PXIeCalibrationQuery ||
            (i>=PXIeCalibrationFirst && i<PXIeCalibrationFirst+PXIeCalibrationPages);
        const bool permitted=i==PXIeTopazQuery ||
            (phase==RPhase::fresh && !(i>=PXIeInputPage && i<=PXIeInputQuery) && !(i>=PXIeManualPage && i<=PXIeManualQuery)) ||
            (phase==RPhase::reading && i==(local?PXIeManualPage:PXIeInputPage)) ||
            (phase==RPhase::received && i==(local?PXIeManualCommit:PXIeInputCommit)) ||
            ((phase==RPhase::committed || (!local && phase==RPhase::expired)) && closing);
        assert(lease.permits(i)==permitted);
    }
}

struct Trial {
    rx::Lease l{};
    RController c{};
    RPage page{};
    uint64_t answer[16]{};
    bool read(uint64_t id,uint64_t seq) {
        return c.advance(l,page,id,seq,answer,[](auto &){ assert(false);return false; });
    }
    void fresh(unsigned key) {
        assert(l.fresh() && !l.query(entry,answer));
        assert(!c.begin(l,0,key) && !c.begin(l,entry,0) && !c.begin(l,entry,33) &&
               !c.begin(l,entry,UINT64_MAX) && !c.bootstrap(l,page,answer));
        assert(!read(entry,1) && !c.commit(l,page,entry,107,answer));
        assert(c.begin(l,entry,key) && !c.begin(l,entry,key) && l.phase==RPhase::arming);
    }
    void cleared() {
        const auto *b=reinterpret_cast<const uint8_t *>(&page);
        for (unsigned i=0;i<sizeof page;++i) assert(!b[i]);
    }
    void sealed(unsigned key) {
        assert(!c.begin(l,entry,key) && !read(entry,1) && !c.bootstrap(l,page,answer));
        assert(!c.commit(l,page,entry,107,answer) && !l.query(entry+1,answer));
        assert(!l.query(entry,nullptr));
        auto other=std::make_unique<RController>();
        assert(!other->begin(l,entry,key) && !other->commit(l,page,entry,107,answer));
    }
};

static void run(const AnalogCal &cal,const analog::Sweep &s,unsigned key,unsigned count,
                unsigned failure,std::ofstream &file) {
    const unsigned span=s.profile.rangeMV;
    auto t=std::make_unique<Trial>();
    auto &l=t->l;auto &c=t->c;auto &page=t->page;
    t->fresh(key);
    PassiveEvents controller(span,key,s.profile.key());
    controller.board.bandMHz=s.profile.bandMHz;
    controller.incoming=count;
    controller.wrapped=count==2 && key==9;
    controller.late=controller.wrapped?55:0;
    if (failure==1) controller.issue=13;
    ++runs;
    bool released=false;
    auto armed=c.session.acquire(&controller,7,controller,&controller.board.available,
                                &cal,&s,key,controller,[&](auto *pool,const auto &){
        assert(!controller.cmd && !released && pool==&controller && !l.query(entry,t->answer));
        released=true;
    });
    assert(released);
    bool ok=c.bootstrap(l,page,t->answer);
    assert(!c.bootstrap(l,page,t->answer));
    if (failure==1) {
        assert(!ok && !armed && l.phase==RPhase::fault && !l.query(entry,t->answer));
        t->cleared();t->sealed(key);
        return;
    }
    assert(ok && !std::memcmp(page.receipt,t->answer,sizeof t->answer));
    const unsigned mask=(key>>24)&3,term=key>>26;
    assert(term<4 && uint32_t(t->answer[2])==key);
    if (term) {
        assert(t->answer[5]>>32==(0xc030c03u^term));
        assert(controller.board.statusReads==(count==2 ? 5u:4u));
        assert(count==2 ? c.session.outcome().timing.statusAtCompletion==(0xc03u^term):uint32_t(t->answer[12])==(0xc03u^term));
    }
    assert((uint32_t(t->answer[8])>>16)==pxieTomicSweepProof(s.profile.key(),PXIeStampAPI,mask,term));
    assert(!s.profile.acMask && c.session.report().profile.acMask==mask);
    assert(!s.profile.loadMask && c.session.report().profile.loadMask==term);
    assert((uint32_t(t->answer[8])&65535)==uint32_t(t->answer[7])+10+pxieTomicLoadCount(term));
    if (term) {
        assert(controller.board.routed==3);
        const unsigned a=(mask&1?0:2)+(span>=2000 && (term&1)?1:0);
        const unsigned b=(mask&2?0:8)+(controller.board.span1MV>=2000 && (term&2)?4:0);
        std::vector<unsigned> expected{a};
        if (term&1) expected.push_back(a);
        expected.push_back(a|b);
        if (term&2) expected.push_back(a|b);
        if (term&1) expected.push_back(a|b);
        expected.push_back(b);
        if (term&2) expected.push_back(b);
        expected.push_back(0);
        assert(controller.board.latchSteps==expected);
    }
    uint64_t copy[16]{};
    if (count<2) {
        assert(!armed && l.phase==RPhase::expired && l.query(entry,copy));
        assert(!controller.masterStarts && !controller.grants && !std::memcmp(copy,t->answer,sizeof copy));
        assert((copy[0]>>32)==PXIeInputExpired && copy[10]==pair(count,count));
        std::memset(page.receipt,0,sizeof copy);
        t->cleared();t->sealed(key);
        if (file.is_open()) file.write(reinterpret_cast<const char *>(copy),sizeof copy);
        return;
    }
    assert(armed && l.phase==RPhase::reading && !l.query(entry,copy));
    auto &out=c.session.outcome();
    uint64_t header[rx::words]{};
    assert(out.encode(header,entry) && !std::memcmp(&page,header,sizeof header));
    fast::Pair slots;
    auto &edge=c.session.report();
    assert(slots.parse(out.timing.events,out.timing.changed,edge.bounds));
    const bool save=file.is_open() && !failure;
    if (save) file.write(reinterpret_cast<const char *>(header),sizeof header);
    unsigned reads=0;
    auto get=[&](auto &w) {
        assert(!controller.cmd && w.resuming==(reads!=0));
        if (++reads==failure) return false;
        PassiveWave bus;
        bus.second=edge.channel;
        bus.rising=edge.rising;
        // Center every AC model. The +1.5 V falling case never
        // reaches +2.025 V to rearm, even though it crosses +1.5 V.
        bus.bipolar=(key&0xffffffu)>=512 || (key>>24)!=0;
        bus.initial=bus.payloadBytes=w.limit;
        bus.stride=w.slotSpan;
        bus.center=slots.record[w.slot].first+fast::pre;
        bus.slot=w.slot;
        bus.seek=w.seek;
        if (w.resuming) bus.reg(0x24800)=0x402;
        assert(w.begin());
        Test probe(&bus,7,bus,bus,w.bus,&w);
        probe.run(true);
        assert(!bus.cmd && bus.completed==3 && w.qualified());
        return true;
    };
    for (unsigned i=1;i<=106;++i) {
        assert(!t->read(entry+1,i) && !t->read(entry,i+1) && !t->read(entry,i-1));
        assert(!c.commit(l,page,entry,107,t->answer) && !l.query(entry,t->answer));
        if (!c.advance(l,page,entry,i,t->answer,get)) {
            assert(failure==reads && l.phase==RPhase::fault && c.error==fast::Failure::transfer);
            assert(!l.query(entry,copy) && c.last.number==reads && !c.batch.accepted());
            t->cleared();t->sealed(key);
            return;
        }
        assert(page.receipt[2]==i && page.receipt[12]==key);
        assert(page.receipt[9]==(i==106) && !std::memcmp(t->answer,page.receipt,sizeof t->answer));
        if (save) file.write(reinterpret_cast<const char *>(&page),sizeof page);
    }
    assert(!failure && l.phase==RPhase::received && !l.query(entry,copy));
    assert(!c.commit(l,page,entry+1,107,copy) && !c.commit(l,page,entry,106,copy));
    assert(c.commit(l,page,entry,107,copy));
    t->answer[9]=2;
    assert(!std::memcmp(t->answer,copy,sizeof copy) && l.phase==RPhase::committed);
    assert(l.query(entry,copy) && !std::memcmp(copy,header,sizeof copy));
    t->cleared();t->sealed(key);
}

int main(int argc,char **argv) {
    const bool mixed=argc==3 && !std::strcmp(argv[2],"--mixed");
    const bool module=argc==3 && !std::strcmp(argv[2],"--module");
    assert(argc==1 || argc==2 || mixed || module);
    std::ofstream output;
    if (argc>=2) output.open(argv[1],std::ios::binary);
    for (unsigned p=0;p<=unsigned(RPhase::fault);++p) for (bool local:{true,false}) checkGate(RPhase(p),local);
    auto cal=terminatedBands(withBands(fixture()));
    auto chip=std::make_unique<Chip>();
    auto trim=exercise(*chip,cal,true);
    cal.elapsed=7011;
    uint64_t meta[16]{};
    const auto save=[&](const auto &t) {
        if (output.is_open()) output.write(reinterpret_cast<const char *>(&t),sizeof t);
    };
    cal.encode(meta,entry);
    save(meta);save(cal.image);
    trim.encode(meta,entry);
    save(meta);
    if (module) {
        auto s=frontCheck(cal,1000,20);
        s.encode(meta,entry);
        save(meta);
        for (const auto &f:s.frame) save(f.raw);
        const auto key=pxieInputSetpoint(1000,0,1,0,PXIeStampAPI);
        assert(key);
        run(cal,s,key,2,0,output);
        return 0;
    }
    if (mixed) {
        // Both source orders, different ranges and bandwidths, with the
        // loaded path on one input only. Leave the other at 1 MΩ.
        std::ofstream discard;
        PXIeTomicPreset cfg{};
        PXIeTomicPosition pos{};
        PXIeSenseChoice choice{};
        unsigned total=0;
        constexpr unsigned spans[]={50,100,200,500,1000,2000,5000,10000,20000,50000};
        for (unsigned a:spans) for (unsigned b:spans) {
            for (unsigned f:{20u,175u,300u}) for (unsigned g:{20u,175u,300u}) {
                if (a==b && f==g) continue;
                auto s=frontCheck(cal,a,f,b,g);
                auto preset=s.profile.key();
                assert(s.profile.split());
                for (unsigned j=0;j<PXIeInputGridCount;++j) {
                    const auto k=pxieInputGridKey(j);
                    unsigned i=(k<=32 ? k-1:k)&1;
                    const auto mv=i ? b:a;
                    PXIeSenseChoice scalar{};
                    assert(!pxieInputFromSweep(k,preset,PXIeSplitInputAPI-1,&choice,&pos,&cfg));
                    assert(bool(pxieInputFromSweep(k,preset,PXIeStampAPI,&choice,&pos,&cfg))==
                           bool(pxieInputChoice(k,mv,&scalar)));
                    if (scalar.levelUV) assert(choice.levelUV==scalar.levelUV);
                    assert(cfg.rangeMV==mv && cfg.bandMHz==(i ? g:f));
                    ++total;
                }
                for (unsigned i:{0u,1u}) for (unsigned load=0;load<4;++load) {
                    const auto k=512+i+(load<<26);
                    bool legal=(!(load&1) || a<=5000) && (!(load&2) || b<=5000);
                    assert(bool(pxieInputFromSweep(k,preset,PXIeStampAPI,&choice,&pos,&cfg))==legal);
                    if (!legal) continue;
                    auto active=k|((i+1)<<24)|((1+(a+b)%3)<<10);
                    analog::sense::Report command{};
                    assert(!command.configure(&cal,&s,1));
                    assert(command.configure(&cal,&s,active,true));
                    run(cal,s,active,i,0,discard);
                }
            }
        }
        for (unsigned i:{0u,1u}) {
            auto s=i ? frontCheck(cal,50000,300,2000,175):frontCheck(cal,50,300,20000,20);
            const unsigned preset=s.profile.key();
            const unsigned high=pxieTomicRingKey(preset,-2,1,1u<<i,1u<<i);
            const unsigned key=(high&0xfff0000u)|(i ? (539u|(2u<<10)):(544u|(1u<<10)));
            assert(high && pxieInputFromSweep(key,preset,PXIeStampAPI,&choice,&pos,&cfg));
            assert(choice.input==i && choice.levelUV==(i ? 30000:1000) && choice.rising==!i);
            s.encode(meta,entry);
            save(meta);
            for (const auto &f:s.frame) save(f.raw);
            for (unsigned n:{0u,1u}) run(cal,s,key,n,0,output);
            for (unsigned fail:{1u,14u,1378u}) run(cal,s,key,2,fail,discard);
            run(cal,s,key,2,0,output);
        }
        assert(output.good() && total==870*404);
        std::printf("Separate inputs: %u selectors and %u captures including two committed pairs\n",total,runs);
        return 0;
    }
    // The centered window is reserved exclusively for the two-edge
    // receiver. No duplicate negative zero, upper bits or old API.
    unsigned count=0;
    std::ofstream discard;
    for (uint64_t k=0;k<65536;++k) {
        const bool near=k>=512 && k<672 && (k<516 || k>=520);
        const bool old=pxieSenseKeyValid(k,PXIeStampAPI);
        const bool legacy=k<4096 && pxieInputKeyValid(k&PXIeInputLevelMask,PXIeInputHysteresisAPI-1);
        const bool fine=k>>12==14 && ((k>>3)&127)>0 && ((k>>3)&127)<=100 && ((k>>3)&7);
        const unsigned magnitude=(k>>12)%4*128+((k>>3)&127);
        const bool record=k>=32768 && k<49152 && magnitude<500 && magnitude%5;
        assert(pxieInputKeyValid(k,PXIeRecordLevelAPI-1)==(legacy || fine));
        const bool allowed=legacy || fine || record;
        assert(pxieInputKeyValid(k,PXIeFineInputAPI-1)==legacy);
        assert(pxieInputKeyValid(k,PXIeStampAPI)==allowed);
        assert(pxieInputKeyValid(k,PXIeInputHysteresisAPI-1)==(old || near));
        assert(pxieInputKeyValid(k,PXIeInputCenterAPI-1)==old);
        assert(!pxieInputKeyValid(k,PXIeStampAPI+1));
        assert(!pxieInputKeyValid(k|(1ull<<32),PXIeStampAPI));
        for (uint64_t mask=1;mask<=16;++mask) {
            auto arg=k|(mask<<24);
            assert(pxieInputKeyValid(arg,PXIeStampAPI)==(mask<16 && allowed));
            assert(pxieInputKeyValid(arg,PXIeInputLoadAPI-1)==(mask<4 && (old || near)));
            assert(!pxieInputKeyValid(arg,PXIeInputCouplingAPI-1));
            assert(!pxieInputKeyValid(arg|0x10000,PXIeStampAPI));
            assert(!pxieInputKeyValid(arg|0x80000000,PXIeStampAPI));
            assert(!pxieSenseKeyValid(arg,PXIeStampAPI));
        }
        count+=near || old;
    }
    assert(count==404 && !pxieInputGridKey(404));
    for (unsigned band:{20u,175u,300u}) for (unsigned mv:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
        auto s=frontCheck(cal,mv,band);
        assert(s.profile.bandMHz==band && s.profile.rangeMV==mv);
        s.encode(meta,entry);
        save(meta);
        for (const auto &f:s.frame) save(f.raw);
        for (unsigned id=0;id<PXIeInputGridCount;++id) {
            const auto key=pxieInputGridKey(id);
            if (key>=512) {
                PXIeSenseChoice choice{};
                PXIeTomicPlan p{};
                assert(!pxieSenseKeyValid(key,PXIeStampAPI));
                assert(!pxieSenseChoice(key,mv,&choice));
                assert(!pxieSensePlanForPreset(cal.image,sizeof cal.image,key,s.profile.key(),&p));
                analog::sense::Report quiet{};
                assert(!quiet.configure(&cal,&s,key));
                int expected=int((key-512)/8*mv);
                if (expected%200) {
                    assert(!pxieInputChoice(key,mv,&choice) &&
                           !pxieInputPlanForPreset(cal.image,sizeof cal.image,key,s.profile.key(),&p));
                    continue;
                }
                assert(pxieInputChoice(key,mv,&choice) && choice.levelUV==(key&4?-1:1)*(expected*5));
                assert(pxieInputPlanForPreset(cal.image,sizeof cal.image,key,s.profile.key(),&p));
            }
            if (key<512 && ((key<=32 ? 20+10*((key-1)/8):20+(key-256)/8)*mv)%200) {
                PXIeSenseChoice invalid{};
                assert(!pxieSenseChoice(key,mv,&invalid));
                continue;
            }
            run(cal,s,key,0,0,output);
            run(cal,s,key,1,0,output);
            for(unsigned tag=4;tag<16;++tag) {
                unsigned loaded=key|(tag<<24);
                PXIeTomicPlan p{};
                PXIeSenseChoice q{};
                assert(!pxieSensePlanForPreset(cal.image,sizeof cal.image,loaded,s.profile.key(),&p));
                assert(bool(pxieInputChoice(loaded,mv,&q))==(mv<=5000));
                assert(bool(pxieInputPlanForPreset(cal.image,sizeof cal.image,loaded,s.profile.key(),&p))==(mv<=5000));
                analog::sense::Report quiet{};
                assert(!quiet.configure(&cal,&s,loaded));
                if (mv>5000) continue;
                unsigned ac=tag&3,term=tag>>2;
                bool lowZ=term&(1<<q.input);
                auto ref=pxieTomicResolve(cal.image,sizeof cal.image,q.input,lowZ?50:1000000,
                              lowZ?((ac>>q.input)&1):0,s.profile.filterMHz(),mv,0,q.rising,q.levelUV/1000000.);
                assert(ref.status==PXIeTomicOK && p.lowDAC==ref.lowDAC && p.highDAC==ref.highDAC &&
                       p.offsetDAC==ref.offsetDAC && p.bandMHz==(band==300 && lowZ?500:band));
                bool save=key==1 || key==32 || key==512 || key==671;
                for (unsigned i=0;i<2;++i) run(cal,s,loaded,i,0,save ? output:discard);
            }
            for(unsigned mask=1;mask<=3;++mask) {
                unsigned ac=key|(mask<<24);
                PXIeTomicPlan p{},baseline{};
                assert(!pxieSensePlanForPreset(cal.image,sizeof cal.image,ac,s.profile.key(),&p));
                assert(pxieInputPlanForPreset(cal.image,sizeof cal.image,ac,s.profile.key(),&p));
                assert(pxieInputPlanForPreset(cal.image,sizeof cal.image,key,s.profile.key(),&baseline));
                assert(p.lowDAC==baseline.lowDAC && p.highDAC==baseline.highDAC &&
                       p.offsetDAC==baseline.offsetDAC && p.actualRange==baseline.actualRange);
                analog::sense::Report quiet{};
                assert(!quiet.configure(&cal,&s,ac));
                bool save=key==1 || key==32 || key==352 || key==495 ||
                          key==512 || key==515 || key==520 || key==671;
                for (unsigned i=0;i<2;++i) run(cal,s,ac,i,0,save ? output:discard);
            }
        }
        for (int pos:{-4,-1,1,4}) for (unsigned load:{0u,3u}) {
            if (load && mv>=5000) continue;
            const auto high=pxieTomicManualKey(s.profile.key(),pos,-pos,pos<0?1:2,load)&0xfff0000u;
            for (unsigned selector=512;selector<516;++selector) {
                const auto key=high|selector;
                assert(high && !pxieInputKeyValid(key,PXIeInputPositionAPI-1));
                analog::sense::Report quiet{},verify{};
                assert(!quiet.configure(&cal,&s,key));
                assert(verify.configure(&cal,&s,key,true) && verify.settingsMatch());
                verify.edge.selection^=1u<<10;
                assert(!verify.settingsMatch());
                verify.edge.selection=key;
                verify.edge.profile.low[verify.edge.channel]^=1;
                assert(!verify.settingsMatch());
                verify.edge.profile.low[verify.edge.channel]^=1;
                verify.edge.profile.high[verify.edge.channel]^=1;
                assert(!verify.settingsMatch());
                verify.edge.profile.high[verify.edge.channel]^=1;
                verify.edge.selection^=1u<<16;
                assert(!verify.settingsMatch());
                verify.edge.selection=key;
                verify.edge.profile.bias[1][analog::center]^=1;
                assert(!verify.settingsMatch());
                for (unsigned count:{0u,1u}) run(cal,s,key,count,0,output);
                for (unsigned mode=1;mode<=3;++mode) {
                    for (unsigned count:{0u,1u}) run(cal,s,key|(mode<<10),count,0,discard);
                }
            }
        }
    }
    for (unsigned key:{9u,12u,360u,363u,512u,515u,520u,671u,0x1000200u,0x200000cu,0x300029fu}) {
        auto s=frontCheck(cal,10000,key==9?175:key==12?300:20);
        for (unsigned i:{1u,3u,14u,696u,1378u}) run(cal,s,key,2,i,output);
        run(cal,s,key,2,0,output);
    }
    for (unsigned key:{83886592u,184549923u,201327263u,67109379u}) {
        const unsigned mv=key==83886592?1000:key==184549923?50:key==201327263?5000:2000;
        auto s=frontCheck(cal,mv,mv==50?20:mv==2000?175:300);
        for (unsigned i:{1u,3u,14u,696u,1378u}) run(cal,s,key,2,i,output);
        run(cal,s,key,2,0,output);
    }
    for (unsigned i=0;i<4;++i) {
        const unsigned cases[][3]={{93913600,1000,300},{243794403,50,20},{77856798,5000,175},{13107225,50000,300}};
        const auto &row=cases[i];
        auto s=frontCheck(cal,row[1],row[2]);
        for (unsigned fault:{1u,3u,14u,696u,1378u}) run(cal,s,row[0],2,fault,output);
        run(cal,s,row[0],2,0,output);
    }
    for (unsigned key:{1536u,2563u,93916672u}) {
        auto s=frontCheck(cal,key==93916672u ? 1000:10000,key==93916672u ? 300:20);
        for (unsigned fault:{1u,3u,14u,696u,1378u}) run(cal,s,key,2,fault,output);
        run(cal,s,key,2,0,output);
    }
    if (argc==2) assert(output.good());
    assert(runs==80064+152928+1536*4+22*6);
    std::printf("Input receiver: %u operations, 239136 clean expiries, 22 committed pairs, all selectors checked\n",runs);
}
