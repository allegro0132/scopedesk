#include "segment_bus.hpp"
#include "trim_bus.hpp"
#include "../Driver/Tomic/TomicLiveRef.hpp"
#include <algorithm>
#include <cstdio>
#include <type_traits>

namespace lr=topaz::analog::liveRef;
using Bus=SegmentsBus<1>;

struct RefBus:Bus {
    bool diagnostic=false;
    // 1 expires, 2 stops from wait, 3 stops during a record, 4 overruns.
    // On the last normal poll: 5 stop only, 6 stop with posttrigger
    // samples pending, 7 stalled posttrigger, 8 complete and stop together.
    unsigned longMode=0;
    uint64_t baselineRaw=0;
    PXIeLiveRefControl stop{};
    void delayUS(unsigned us) {
        if (!longMode || us!=PXIeLiveRefPeriodUS) return Bus::delayUS(us);
        assert(cmd==2 && !grants && !masterStarts && ++pauses<=641);
        time+=us;
        if (longMode==4 && pauses==3) time+=PXIeLiveRefHoldUS;
        board.time=time;
        if ((longMode==2 && pauses==2) || (longMode==3 && pauses==450)) PXIeLiveRefCancel(&stop);
        if (longMode>=5 && pauses==640) PXIeLiveRefCancel(&stop);
    }
    unsigned middle=0,returned=0;
    RefBus(const analog::Sweep &s,lr::Choice c):Bus(s,c.key) {
        diagnostic=c.test;
        window=diagnostic ? 0:2;
        middle=s.profile.bias[board.channel][analog::center];
    }
    void MemoryWrite32(unsigned bar,unsigned a,uint32_t v) {
        if (diagnostic && board.arm && (a==0x20e54 || a==0x20e5c || a==0x20e60)) {
            assert(cmd==2 && !grants && !masterStarts);
            if (a==0x20e54 && v==0x065a1701) {
                assert(!returned && (board.low>>16)==0x18+board.channel &&
                       (board.low&65535u)==middle);
                ++returned;
                board.records=1;
                return;
            }
            return EdgeBus::MemoryWrite32(bar,a,v);
        }
        Bus::MemoryWrite32(bar,a,v);
        if (a==0x26810 && diagnostic && v==Flow::limit && board.channel) {
            // v240 on card B saw 2,5,3,7,4. Keep these original wire bytes.
            std::rotate(data[0]+8,data[0]+24,data[0]+32);
        }
        if (a==0x26810 && v==Flow::limit && !diagnostic && board.channel && board.rising && !damage) {
            // Put REF directly on the physical DRAM wrap. Both the witness
            // and one of the readback windows must stitch two complete DMAs.
            const uint64_t dt=uint64_t(span)/64*(longMode>=6 ? 74:longMode ? 50:1);
            const uint64_t ref=(topaz::dma::readLE64(data[0])&((1ull<<61)-1))+dt;
            pxie::putLE64(data[0]+8,3ull<<61|ref);
            pxie::putLE64(data[0]+16,7ull<<61|ref);
            pxie::putLE64(data[0]+24,5ull<<61|((ref+3)<<12)|0xab);
            pxie::putLE64(data[0]+32,4ull<<61|(dt+board.expectedPost+1));
        }
    }
    void MemoryRead32(unsigned bar,unsigned a,uint32_t *v) {
        Bus::MemoryRead32(bar,a,v);
        if (!board.armed && previous && a==0x210a0) *v=uint32_t(baselineRaw>>32);
        if (longMode && board.arm && a==0x201a0) {
            const auto at=longMode>=6 ? 640u:450u;
            board.records=incoming && longMode!=7 && (pauses>at || (longMode==8 && pauses==at));
            *v=board.records ? 10:incoming && pauses>=at ? 6:pauses ? 5:3;
        }
        if (longMode && board.armed && !incoming && (a==0x2109c || a==0x210a0)) {
            const uint64_t cursor=uint64_t(pauses)*PXIeLiveRefPeriodUS*10000+(board.arm?0:64);
            *v=a==0x2109c ? uint32_t(cursor):uint32_t(cursor>>32);
        }
        if (a==0x201a0 && board.arm && returned) {board.records=1;*v=10;}
    }
};

static void orders(const lr::Sweep &run) {
    const auto &r=run.result;
    const auto *wire=r.timing.events;
    unsigned order[5]={0,1,2,3,4},accepted=0,attempts=0;
    do {
        uint64_t raw[5];
        for (unsigned i=0;i<5;++i) raw[i]=wire[order[i]];
        lr::fast::Segmented<1,true> check{};
        const bool ok=check.parseLive(raw,5,r.frontend.edge.bounds,r.wait.window,nullptr,r.heldReference);
        assert(ok==(order[0]==0 && order[4]==4));
        assert(!check.parseLive(wire,5,r.frontend.edge.bounds,r.wait.window));
        accepted+=ok;
        ++attempts;
    } while (std::next_permutation(order,order+5));
    assert(attempts==120 && accepted==6);
}

static void test(const AnalogCal &cal,const analog::Sweep &s,lr::Journal &book,
                 unsigned tiles,unsigned input,bool rising,bool hit,bool self,
                 unsigned damage=0,std::ofstream *stream=nullptr,bool rolling=false,unsigned longMode=0) {
    auto run=std::make_unique<lr::Sweep>();
    const auto key=pxieInputSetpoint(1000,rising?-16:16,input,rising,PXIeStampAPI);
    auto bus=std::make_unique<RefBus>(s,lr::Choice{book.ordinal+1,key,tiles,self});
    auto &d=*bus;
    d.longMode=longMode;
    d.baselineRaw=book.stopped.raw;
    d.incoming=hit;
    if (rolling || book.pending) {
        d.previous=true;
        d.progress=rolling ? PXIeBulkWindowBytes:uint32_t(book.stopped.raw);
        if (book.lastReference) {
            d.resumePair(book.lastReference,2);
            d.priorRecords=unsigned(book.stopped.records);
        } else d.afterLive(d.progress,rolling ? 0x402:0x40402);
    }
    if (damage<32) d.damage=damage;
    lr::Choice choice{};
    const auto request=longMode ? PXIeLiveRefHold(book.ordinal+1,key,tiles):PXIeLiveRefRequest(book.ordinal+1,key,tiles,self);
    assert(!book.select(request,!self,choice) && book.select(request,self,choice));
    assert(run->start(book,rolling ? PXIeBulkWindowBytes:0,choice));
    assert(!run->start(book,0,choice));
    run->acquire(&d,7,d,&d.board.available,&cal,&s,d,longMode ? &d.stop:nullptr);
    assert(!d.cmd && d.board.armed<=1 && !d.board.pulses);
    auto page=std::make_unique<lr::Page>();
    uint64_t reply[16]{};
    assert(!run->finish(book,456,*page,reply));
    if (!run->check(book)) {
        if (longMode==7) {
            assert(d.pauses==641 && !d.masterStarts && !d.grants);
            assert(!run->finish(book,456,*page,reply));
        }
        if (damage) return;
        const auto &e=run->result.frontend.edge;
        const auto &r=e.control;
        fprintf(stderr,"step=%d hit=%d round=%u stage=%u/%u error=%u at=%x flags=%x state=%u raw=%llu,%llu seen=%x "
            "rx=%x/%x/%x link=%u wait=%u commands=%u writes=%u arm=%u serial=%d restore=%d time=%u\n",
            self,hit,choice.ordinal,run->stage,e.stage,unsigned(r.error),r.errorAt,r.flags,r.state,
            (unsigned long long)r.raw,(unsigned long long)r.afterRaw,r.seen,e.before.input,e.active.input,e.after.input,
            unsigned(run->result.timing.bus.fault),e.waitUS,e.commands,e.serialWrites,run->result.serialAtArm,
            run->result.serialProof(),run->result.restored(),run->result.doneUS);
        assert(false);
    }
    assert(!d.board.steps && d.returned==unsigned(self));
    if (longMode) {
        assert(run->result.heldReference && run->result.cancelled==(longMode==2));
        assert(d.pauses==(longMode==2?2u:longMode==3?451u:longMode==6?641u:640u));
        if (longMode>=5) {
            assert(PXIeLiveRefCancelled(&d.stop) && !run->result.cancelled);
            assert(run->result.doneUS>=PXIeLiveRefHoldUS && run->result.doneUS<PXIeLiveRefHoldUS+20000u);
        }
        if (longMode==3 || longMode==6 || longMode==8) {
            lr::fast::Segmented<1,true> shortPath{};
            assert(!shortPath.parseLive(run->result.timing.events,5,run->result.frontend.edge.bounds,2));
        }
    }
    assert(run->hit()==hit && d.masterStarts==unsigned(hit));
    if (hit && !damage) orders(*run);
    unsigned reads=0;
    auto wave=[&](auto &w) {
        using W=std::remove_reference_t<decltype(w)>;
        assert(hit && !d.cmd && !w.slot && w.resuming==bool(book.pending || rolling || reads));
        ++reads;
        if (damage==33 && reads==2) return false;
        SegmentWave data;
        data.second=input;
        data.corrupt=damage==34?177:0;
        data.center=run->index.at(0)->first+PXIeDepthPre;
        data.initial=data.payloadBytes=W::limit;
        data.stride=W::slotSpan;
        data.seek=w.seek;
        if (w.resuming) data.reg(0x24800)=0x402;
        assert(w.begin());
        Test read(&data,7,data,data,w.bus,&w);
        read.run(true);
        assert(w.qualified() && !data.cmd && data.completed==3 && data.grants==1);
        return true;
    };
    if (damage) {
        assert(damage>=33 && !run->read(wave) && !run->finish(book,456,*page,reply));
        return;
    }
    assert(run->read(wave) && run->finish(book,456,*page,reply));
    assert(!run->finish(book,456,*page,reply) && !book.select(request,self,choice));
    assert(!memcmp(reply,page.get(),sizeof reply));
    assert(book.pending && book.permits(PXIeLiveRef) && !book.permits(PXIeInputBegin));
    assert(!book.permits(PXIePFI1Continuous) && !book.permits(PXIeJointBegin));
    const unsigned groups=hit?tiles*lr::tile:0;
    if (hit && input && rising && !self) {
        const unsigned chunk=PXIeStreamBlockBytes/8;
        assert(reads>=3+(groups+chunk-1)/chunk);
    }
    assert(run->header[2]==request && uint32_t(reply[3])==groups && reply[3]>>32==reads);
    assert(!memcmp(run->header,page.get(),sizeof run->header));
    for (unsigned i=0;i<groups;++i)
        assert(run->samples[i]==PassiveWave::sample(input,!input,0,int(i)-int(groups/2),true));
    if (stream) {
        stream->write(reinterpret_cast<const char *>(page.get()),(lr::words+groups)*8);
        assert(*stream);
    }
}

int main(int argc,char **argv) {
    auto cal=terminatedBands(withBands(fixture()));
    auto chip=std::make_unique<Chip>();
    auto trim=exercise(*chip,cal,true);
    cal.elapsed=7011;
    auto s=frontCheck(cal,1000);
    lr::Choice choice{};
    lr::Journal book{};
    std::ofstream file;
    assert(argc==1 || argc==2);
    if (argc==2) {
        file.open(argv[1],std::ios::binary);
        assert(file);
        uint64_t v[16]{};
        auto write=[&](const auto &data){file.write(reinterpret_cast<const char *>(&data),sizeof data);};
        cal.encode(v,456);write(v);write(cal.image);
        trim.encode(v,456);write(v);
        s.encode(v,456);write(v);
        for (auto &frame:s.frame) write(frame.raw);
    }
    unsigned count=0,steps=0;
    for (unsigned k=0;k<65536;++k) {
        if (book.select(PXIeLiveRefRequest(1,k,1,0),false,choice)) ++count;
        if (book.select(PXIeLiveRefRequest(1,k,1,1),true,choice)) ++steps;
    }
    assert(count==804 && steps==4);
    for (auto n:{1u,4u,16u}) for (unsigned i=0;i<2;++i) {
        for (bool rising:{false,true}) for (bool hit:{false,true}) {
            test(cal,s,book,n,i,rising,hit,false,0,argc==2?&file:nullptr);
        }
        test(cal,s,book,n,i,!i,true,true,0,argc==2?&file:nullptr);
    }
    for (bool hit:{false,true}) {
        lr::Journal initial{};
        test(cal,s,initial,4,0,true,hit,false,0,nullptr,true);
    }
    for (unsigned damage:{1u,2u,26u,4u,8u,9u,10u,11u,12u,18u,20u,21u,22u,23u,24u,33u,34u}) {
        auto copy=book;
        test(cal,s,copy,4,1,false,true,false,damage);
        assert(copy.ordinal==book.ordinal && copy.lastReference==book.lastReference);
    }
    for (unsigned mode:{1u,2u,3u}) {
        test(cal,s,book,4,1,true,mode==3,false,0,argc==2?&file:nullptr,false,mode);
        if (mode==1) assert(book.stopped.raw>UINT32_MAX);
    }
    for (unsigned mode:{5u,6u,8u})
        test(cal,s,book,4,1,true,mode!=5,false,0,argc==2?&file:nullptr,false,mode);
    for (unsigned mode:{4u,7u}) {
        auto copy=book;
        test(cal,s,copy,4,1,true,mode==7,false,32,nullptr,false,mode);
        assert(copy.ordinal==book.ordinal && copy.lastReference==book.lastReference);
    }
    puts("Live REF: 804 keys, 4 steps, 38 sweeps, 120 tag orders, long wrap, STOP/expiry races and 19 faults passed");
}
