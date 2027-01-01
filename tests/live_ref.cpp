#define PXIE_TEST_BULK 1
#include "segment_bus.hpp"
#include "trim_bus.hpp"
#include "../Driver/Tomic/TomicLiveRef.hpp"
#include <algorithm>
#include <cstdio>
#include <type_traits>

namespace lr=topaz::analog::liveRef;
using Bus=SegmentsBus<1>;

static void mailboxTests() {
    struct Timer {
        uint64_t us=100;
        uint32_t online=1;
        PXIeLiveRefControl control{};
        PXIeLiveRefTrailer page{10,20,30,40,50,0,27,4,0,26,0,27,0};
        int mode=0;
        uint64_t nowUS() const {return us;}
        void delayUS(unsigned dt) {
            us+=dt;
            if (mode==1) return;
            assert(PXIeLiveRefPublished(&page)==27);
            if (mode==2) PXIeLiveRefCancel(&control);
            if (mode==3) online=0;
            if (mode==4) us+=PXIeLiveRefAckUS;
            if (mode>=10 && mode<=15) PXIeLiveRefRenew(&control,mode==11 ? 26:27);
            if (mode==13) PXIeLiveRefCancel(&control);
            PXIeLiveRefAcknowledge(&control,mode==5 ? 28:27);
        }
    };
    for (int mode=0;mode<=9;++mode) {
        Timer t{};
        t.mode=mode;
        PXIeLiveRefAcknowledge(&t.control,mode==6?27:26);
        if (mode==7) t.page.capturedUS=29;
        if (mode==8) t.us+=PXIeLiveRefBatchUS;
        const auto next=lr::handoff(t,t.control,t.page,27,26,10,mode==9?1:20,&t.online);
        assert(next==(!mode ? lr::Next::again:mode==2 || mode>=8 ? lr::Next::stop:lr::Next::abandoned));
        if (mode==6 || mode==7) assert(t.page.ordinal==26);
    }
    for (int mode=10;mode<=16;mode++) {
        Timer t{};
        t.mode=mode;
        PXIeLiveRefAcknowledge(&t.control,26);
        if (mode!=12) t.us+=PXIeLiveRefBatchUS;
        if (mode==15) t.page.leaseFirst=28;
        const auto next=lr::handoff(t,t.control,t.page,27,26,10,PXIeLiveRefBatchLimit,&t.online,mode!=14);
        assert(next==(mode==10 ? lr::Next::renew:mode==13 || mode==16 ? lr::Next::stop:lr::Next::abandoned));
    }
}

// Position in 1/1000 of the record, spelled the way the host does it.
static void place(lr::Choice &c,unsigned permille) {
    const bool preset=permille==250 || permille==500 || permille==750;
    c.quarter=preset ? permille/250:4;
    c.permille=preset ? 0:permille;
}
// Groups before REF, worked out apart from the driver.
static unsigned before(const lr::Choice &c) {
    const unsigned ticks=c.tiles*2048/8,last=1;
    const uint64_t n=(uint64_t(ticks)*2*(c.quarter==4 ? c.permille:c.quarter*250)+1000)/2000;
    return 8*unsigned(n>ticks-last ? ticks-last:n);
}

struct RefBus:Bus {
    bool diagnostic=false,warm=false,armedBias=false,applied=false,settled=false;
    unsigned progressChecks=0;
    // 1 expires, 2 stops from wait, 3 stops during a record, 4 overruns.
    // On the last normal poll: 5 stop only, 6 stop with posttrigger
    // samples pending, 7 stalled posttrigger, 8 complete and stop together.
    unsigned longMode=0;
    enum Closing {normal,beforeCount,beforeStop} closing=normal;
    bool crossed=false;
    uint64_t baselineRaw=0,waited=0;
    bool observedFill=false;
    unsigned transitions=0;
    PXIeLiveRefControl stop{};
    void delayUS(unsigned us) {
        if (transitions && us==5 && board.arm) {
            assert(observedFill && cmd==2 && !grants && !masterStarts);
            board.time=time+=us;
            return;
        }
        if (board.arm && (board.referenceDivider>1 ? !observedFill:(us<54 && board.expectedPre<160000))) {
            assert(!observedFill && us && us*625>=board.expectedPre*4 &&
                   (us-1)*625<board.expectedPre*4 && cmd==2 && !grants && !masterStarts);
            observedFill=true;
            time+=us;
            board.time=time;
            return;
        }
        if (!longMode || (us!=PXIeLiveRefPeriodUS && !(longMode>=9 && board.arm &&
                (us==PXIeLiveRefQuickUS || us==PXIeLiveRefSteadyUS))))
            return Bus::delayUS(us);
        assert(cmd==2 && !grants && !masterStarts && ++pauses<=(longMode>=9 ? 834u:642u));
        if (longMode>=9) assert(us==(pauses<=PXIeLiveRefQuickPolls?PXIeLiveRefQuickUS:PXIeLiveRefSteadyUS));
        waited+=us;
        time+=us;
        if (longMode==4 && pauses==3) time+=PXIeLiveRefHoldUS;
        board.time=time;
        if ((longMode==2 && pauses==2) || (longMode==3 && pauses==450)) PXIeLiveRefCancel(&stop);
        if (longMode>=5 && longMode<=8 && pauses==640) PXIeLiveRefCancel(&stop);
    }
    unsigned middle=0,returned=0,offset=0;
    RefBus(const analog::Sweep &s,lr::Choice c):Bus(s,c.key) {
        if (c.quarter) {
            const unsigned length=c.tiles==1?3872:c.tiles*2048+32,visible=before(c);
            board.referenceDivider=c.divider;
            board.clockPair=c.divider>1;
            board.expectedPre=(length+visible)/8*c.divider;
            board.expectedPost=((2*length-visible)/8+8)*c.divider+1;
        }
        diagnostic=c.test;
        armedBias=diagnostic && c.batch;
        settled=armedBias && !c.dual && pxieLiveIOBand(c.frontCode())!=20;
        window=diagnostic && !armedBias ? 0:2;
        offset=s.profile.bias[board.channel][board.rising?analog::down:analog::up];
        middle=s.profile.bias[board.channel][c.traverse?(board.rising?analog::up:analog::down):analog::center];
    }
    void MemoryWrite32(unsigned bar,unsigned a,uint32_t v) {
        // Once state 5 has been sampled, finish a record during
        // the count latch or on the subsequent STOP command.
        if (board.arm && pauses>=2 && !crossed &&
            ((closing==beforeCount && a==0x21098 && v==1) ||
             (closing==beforeStop && a==0x20184 && v==0x24))) {
            assert(!incoming && !board.records && cmd==2 && !grants && !masterStarts);
            board.time=time+=(board.expectedPost*4+624)/625+2;
            board.records=1;
            crossed=true;
        }
        if (warm && a==0x20e0c && v!=0x200020 && !board.sourceSet) {
            assert(!board.arm && cmd==2 && v==(board.rising?0x20002cu:0x20002eu));
            board.sourceSet=true;
            return;
        }
        if (settled && !board.arm && !board.armed && a==0x20e54 && v==0x065a1701 &&
            (board.low>>16)==0x18+board.channel && (board.low&65535u)==offset) {
            assert(!applied && !grants && !masterStarts && cmd==2);
            applied=true;
        }
        if (diagnostic && board.arm && (a==0x20e54 || a==0x20e5c || a==0x20e60)) {
            assert(!settled || (applied && progressChecks>=2));
            assert(cmd==2 && !grants && !masterStarts);
            if (a==0x20e54 && v==0x065a1701) {
                if (armedBias && !applied) {
                    assert(!board.records && (board.low>>16)==0x18+board.channel &&
                           (board.low&65535u)==offset);
                    applied=true;
                    return;
                }
                assert(!returned && (board.low>>16)==0x18+board.channel &&
                       (board.low&65535u)==middle);
                ++returned;
                board.records=1;
                return;
            }
            return EdgeBus::MemoryWrite32(bar,a,v);
        }
        Bus::MemoryWrite32(bar,a,v);
        if (a==0x26810 && board.referenceDivider>1 && v==Flow::limit) {
            const uint64_t dt=25000000;
            const uint64_t ref=(topaz::dma::readLE64(data[0])&((1ull<<61)-1))+dt;
            pxie::putLE64(data[0]+8,3ull<<61|ref);
            pxie::putLE64(data[0]+16,7ull<<61|ref);
            pxie::putLE64(data[0]+24,5ull<<61|((ref+3)<<12)|0xab);
            pxie::putLE64(data[0]+32,4ull<<61|((dt+board.expectedPost)/board.referenceDivider+1));
        }
        if (a==0x26810 && armedBias && v==Flow::limit) {
            assert(applied && returned==1);
            const uint64_t dt=settled ? 600000:6000000;
            const uint64_t ref=(topaz::dma::readLE64(data[0])&((1ull<<61)-1))+dt;
            pxie::putLE64(data[0]+8,3ull<<61|ref);
            pxie::putLE64(data[0]+16,7ull<<61|ref);
            pxie::putLE64(data[0]+24,5ull<<61|((ref+3)<<12)|0xab);
            pxie::putLE64(data[0]+32,4ull<<61|(dt+board.expectedPost+1));
        }
        if (a==0x26810 && diagnostic && v==Flow::limit && board.channel) {
            // v240 on card B saw 2,5,3,7,4. Keep these original wire bytes.
            std::rotate(data[0]+8,data[0]+24,data[0]+32);
        }
        if (a==0x26810 && v==Flow::limit && !diagnostic && board.channel && board.rising && !damage) {
            // Put REF directly on the physical DRAM wrap. Both the witness
            // and one of the readback windows must stitch two complete DMAs.
            const uint64_t dt=uint64_t(span)/64*(longMode>=9 ? 39:longMode>=6 ? 74:longMode ? 50:1);
            const uint64_t ref=(topaz::dma::readLE64(data[0])&((1ull<<61)-1))+dt;
            pxie::putLE64(data[0]+8,3ull<<61|ref);
            pxie::putLE64(data[0]+16,7ull<<61|ref);
            pxie::putLE64(data[0]+24,5ull<<61|((ref+3)<<12)|0xab);
            pxie::putLE64(data[0]+32,4ull<<61|(dt+board.expectedPost+1));
        }
    }
    void MemoryRead32(unsigned bar,unsigned a,uint32_t *v) {
        Bus::MemoryRead32(bar,a,v);
        if (armedBias && board.arm && !returned && a==0x2109c)
            *v=settled ? (++progressChecks==1 ? 64000u:3200000u):applied ? 352000000u:32000000u;
        if (!board.armed && previous && a==0x210a0) *v=uint32_t(baselineRaw>>32);
        if (longMode && board.arm && a==0x201a0) {
            if (longMode==12 && pauses==2) PXIeLiveRefCancel(&stop);
            const auto at=longMode>=9 ? 450u:longMode>=6 ? 640u:450u;
            board.records=incoming && longMode!=7 && (pauses>at || (longMode==8 && pauses==at));
            *v=board.records ? 10:incoming && pauses>=at ? 6:pauses ? 5:3;
            if (longMode==10 && !transitions && !pauses) {++transitions;*v=14;}
            if (longMode==11 && transitions<2) {++transitions;*v=14;}
        }
        if (!board.armed && previous && !priorPair && a==0x210a4) *v=priorRecords;
        if (crossed && (a==0x2109c || a==0x210a0)) *v=0;
        if (longMode && board.armed && !incoming && !crossed && (a==0x2109c || a==0x210a0)) {
            const uint64_t cursor=waited*10000+(board.arm?0:64);
            *v=a==0x2109c ? uint32_t(cursor):uint32_t(cursor>>32);
        }
        if (a==0x201a0 && board.arm && returned) {board.records=1;*v=10;}
    }
};

// Stable CPU storage, different addresses in every fresh descriptor.
// The virtual PCI bus independently checks both regenerated chain links.
struct Pinned {
    LinkBus *bus;
    unsigned uses=0;
    bool online() {return bus->online();}
    uint32_t allocate(unsigned i,bool list,Mapping &m) {
        if (!i) assert(++uses==1);
        return bus->allocate(i,list,m);
    }
    uint32_t refresh(unsigned i,bool list,Mapping &m) {
        if (!i) assert(++uses>1);
        return bus->allocate(i,list,m);
    }
    uint32_t prepare(unsigned i,Mapping &m) {return bus->prepare(i,m);}
    uint32_t complete(unsigned i) {return bus->complete(i);}
};

struct Sequence {
    std::unique_ptr<RefBus> control;
    std::unique_ptr<SegmentWave> shortWindow,focus;
    lr::Objects<Pinned> objects;
    Pinned *held=nullptr;
    unsigned turn=0;
    template<class T,class... Args>
    T &reset(std::unique_ptr<T> &storage,Args&&... args) {
        if (!storage) storage=std::make_unique<T>(args...);
        else {
            storage->~T();
            new (storage.get()) T(args...);
        }
        ++turn;
        // Keep the synthetic payload range disjoint from list and head
        // addresses across long batches. Each mapping is released before reuse.
        storage->input=0x31000000u+(turn%256)*0x100000u;
        storage->list=0x42000000u+turn*0x8000u;
        storage->head=0x59000000u-turn*0x4000u;
        return *storage;
    }
    struct Access {
        SegmentWave &bus;
        Pinned *&held;
        Pinned *&retained() {return held;}
        bool available() {return bus.online();}
        bool identify(Result &) {return !bus.cmd && !held;}
        Pinned *create() {return new Pinned{&bus};}
        template<class Wave,class View>
        void transfer(Wave &w,View &view) {
            Test t(&bus,7,bus,view,w.bus,&w);
            t.run(true);
        }
    };
    ~Sequence() {assert(!held);}
};

static void orders(const lr::Sweep &run) {
    const auto &r=run.result;
    const auto *wire=r.timing.events;
    unsigned order[5]={0,1,2,3,4},accepted=0,attempts=0;
    do {
        uint64_t raw[5];
        for (unsigned i=0;i<5;++i) raw[i]=wire[order[i]];
        lr::fast::Segmented<1,true> check{};
        const bool ok=check.parseLive(raw,5,r.frontend.edge.bounds,r.wait.window,nullptr,r.heldReference,r.liveDepth);
        assert(ok==(order[0]==0 && order[4]==4));
        assert(!check.parseLive(wire,5,r.frontend.edge.bounds,r.wait.window));
        accepted+=ok;
        ++attempts;
    } while (std::next_permutation(order,order+5));
    assert(attempts==120 && accepted==6);
}

static void test(const AnalogCal &cal,const analog::Sweep &s,lr::Journal &book,
                 unsigned tiles,unsigned input,bool rising,bool hit,bool self,
                 unsigned damage=0,std::ofstream *stream=nullptr,bool rolling=false,unsigned longMode=0,
                 analog::sense::HeldFront *front=nullptr,bool release=false,int level=1000,
                 Sequence *seq=nullptr,unsigned quarter=0,unsigned width=0,unsigned band=20,bool automatic=false,unsigned divider=1,unsigned permille=0,
                 RefBus::Closing closing=RefBus::normal) {
    auto run=std::make_unique<lr::Sweep>();
    const bool traverse=level!=1000;
    const auto key=pxieInputSetpoint(1000,traverse?level:rising?-16:16,input,rising,PXIeStampAPI)|(width<<10);
    lr::Choice ticket{book.ordinal+1,key,tiles,self,bool(longMode),bool(front),traverse,quarter};
    ticket.divider=divider;
    ticket.permille=permille;
    ticket.io=pxieLiveIOWithBand(0,band);
    assert(ticket.presetKey()==s.profile.key());
    auto bus=seq ? nullptr:std::make_unique<RefBus>(s,ticket);
    auto &d=seq ? seq->reset(seq->control,s,ticket):*bus;
    d.warm=front && front->active;
    if (d.warm) {
        d.board.sourceCommands=4;
        d.board.thresholdCount=2;
        for (unsigned k=0;k<2;++k) d.board.cap[k]=s.profile.cap[k];
    }
    d.longMode=longMode;
    d.closing=closing;
    d.priorRecords=unsigned(book.stopped.records);
    d.baselineRaw=book.stopped.raw;
    d.incoming=hit;
    if (rolling || book.pending) {
        d.previous=true;
        d.progress=rolling ? PXIeBulkWindowBytes:uint32_t(book.stopped.raw);
        if (book.lastReference) {
            d.resumePair(book.lastReference,2);
            d.priorRecords=unsigned(book.stopped.records);
            if (book.pairStamp) d.priorBytes=80;
        } else d.afterLive(d.progress,rolling ? 0x402:0x40402);
    }
    if (damage<32) d.damage=damage;
    lr::Choice choice{};
    const auto original=front ? PXIeLiveRefBatch(book.ordinal+1,key,tiles,self):
        traverse ? PXIeLiveRefSpan(book.ordinal+1,key,tiles):
        longMode ? PXIeLiveRefHold(book.ordinal+1,key,tiles):PXIeLiveRefRequest(book.ordinal+1,key,tiles,self);
    const auto request=PXIeLiveRefPosition(original,quarter);
    assert(!book.select(request,!self,choice,ticket.route()) && book.select(request,self,choice,ticket.route()));
    assert(choice.quarter==quarter && choice.token()==request && (request>>53&7u)==quarter+3);
    assert(run->start(book,rolling ? PXIeBulkWindowBytes:0,choice));
    assert(!run->start(book,0,choice));
    auto capture=[&](auto &backend) {
        run->acquire(&d,7,d,&d.board.available,&cal,automatic ? nullptr:&s,backend,longMode || front ? &d.stop:nullptr,front);
    };
    if (seq) {
        assert(seq->objects.arm(run->result.timing.bus,seq->held,[&](){return new Pinned{&d};},
                                capture,[&](){return run->check(book);}));
        assert(!seq->held);
    } else capture(d);
    assert(!d.cmd && d.board.armed<=1 && !d.board.pulses);
    auto page=std::make_unique<lr::Page>();
    uint64_t reply[16]{};
    assert(!run->finish(book,456,*page,reply));
    if (!seq && !run->check(book)) {
        if (longMode==7) {
            assert(d.pauses==641 && !d.masterStarts && !d.grants);
            assert(!run->finish(book,456,*page,reply));
        }
        if (longMode==11) {
            assert(d.transitions==2 && !d.grants && !d.masterStarts && !run->result.latch.elapsedUS);
            return;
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
    if (longMode>=9) {
        assert(run->result.heldReference && !run->result.cancelled);
        // A divided window ends early enough for its longest tail.
        const uint64_t tail=divider>1 ? (d.board.expectedPost*4ull+624)/625:0,limit=4000000-tail;
        if (hit) assert(d.pauses==451u);
        else if (divider>1) assert(run->result.doneUS>=limit && run->result.doneUS<limit+6250);
        else assert(d.waited>=4000000 && d.waited<4006250);
    } else if (longMode) {
        assert(run->result.heldReference && run->result.cancelled==(longMode==2));
        // A quiet wait ends on the first state-5 sample after STOP.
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
    assert(longMode!=11);
    if (longMode==10) {
        assert(d.transitions==1 && run->result.latch.after==3 && run->result.latch.elapsedUS>=5);
        assert(!(run->result.frontend.edge.control.seen&(1u<<14)));
    }
    assert(run->hit()==hit && d.masterStarts==unsigned(hit));
    if (hit && !damage) orders(*run);
    unsigned reads=0;
    auto wave=[&](auto &w) {
        using W=std::remove_reference_t<decltype(w)>;
        assert(hit && !d.cmd && !w.slot && w.resuming==bool(book.pending || rolling || reads));
        ++reads;
        if (damage==33 && reads==2) return false;
        auto storage=seq ? nullptr:std::make_unique<SegmentWave>();
        auto &data=seq ? seq->reset(W::limit==lr::fast::shortSize ? seq->shortWindow:seq->focus):*storage;
        data.extent=W::extent;
        data.verifyBulkHead=W::bulkWindow;
        assert(w.liveSeek());
        data.second=input;
        data.corrupt=damage==34?177:0;
        data.center=run->index.at(0)->referenceGroup();
        data.initial=data.payloadBytes=W::limit;
        data.stride=W::slotSpan;
        data.seek=w.seek;
        if (w.resuming) data.reg(0x24800)=0x402;
        if (seq) {
            Sequence::Access access{data,seq->held};
            assert(seq->objects.read(w,access) && !seq->held);
        } else {
            assert(w.begin());
            Test read(&data,7,data,data,w.bus,&w);
            read.run(true);
        }
        assert(w.qualified() && !data.cmd && data.completed==3 && data.grants==1);
        return true;
    };
    if (damage) {
        assert(damage>=33 && !run->read(wave) && !run->finish(book,456,*page,reply));
        return;
    }
    assert(run->read(wave) && run->finish(book,456,*page,reply));
    assert(d.crossed==(closing!=RefBus::normal) && run->result.lateStop()==d.crossed);
    if (d.crossed) {
        assert(!hit && !d.grants && !reads && !book.stopped.raw && book.stopped.records==1);
        assert(run->header[13]==0 && uint32_t(run->header[30])==1);
        assert(run->header[22]==topaz::dma::pair(run->result.sealedUS,PXIeLiveRefStopTag|unsigned(closing==RefBus::beforeCount)));
        assert((run->header[29]==0)==(closing==RefBus::beforeCount));
    }
    assert(d.observedFill==bool(quarter) && uint32_t(run->header[23])==divider);
    assert(!run->finish(book,456,*page,reply) && !book.select(request,self,choice));
    assert(!memcmp(reply,page.get(),sizeof reply));
    assert(book.pending && book.permits(PXIeLiveRef) && book.permits(PXIeADCMap) && !book.permits(PXIeInputBegin));
    assert(!book.permits(PXIePFI1Continuous) && !book.permits(PXIeJointBegin));
    assert(book.permits(PXIePFI1Continuous,true) && !book.permits(PXIeJointBegin,true));
    auto blocks=[](const lr::Journal &j) {assert(!j.permits(PXIePFI1Continuous,true));};
    auto invalid=book;
    invalid.ordinal=0; blocks(invalid);
    invalid=book; invalid.stopped.fromRef=false; blocks(invalid);
    invalid=book; invalid.stopped.records=3; blocks(invalid);
    invalid=book; invalid.stopped.raw=1; blocks(invalid);
    invalid=book; invalid.busListener=2; blocks(invalid);
    invalid=book; invalid.acceptedBus=2; blocks(invalid);
    invalid=book; invalid.diagnosticBus=true; blocks(invalid);
    invalid=book; invalid.busReadyUS=1; blocks(invalid);
    const unsigned groups=hit?tiles*lr::tile:0;
    if (hit && input && rising && !self) {
        assert(reads==4);
    }
    assert(run->header[2]==request && uint32_t(reply[3])==groups && reply[3]>>32==reads);
    assert(!memcmp(run->header,page.get(),sizeof run->header));
    for (unsigned i=0;i<groups;++i)
        assert(run->frames[0].data[run->skips[0]+i]==PassiveWave::sample(input,!input,0,int(i)-int(quarter ? before(ticket):groups/2),true));
    if (stream) {
        stream->write(reinterpret_cast<const char *>(page.get()),(lr::words+groups)*8);
        assert(*stream);
    }
    if (front) {
        const auto &e=run->result.frontend.edge;
        assert(front->active && e.returned && d.warm==run->result.reused);
        assert(d.board.thresholdCount==2 && d.board.sourceCommands==4);
        if (d.warm) assert(e.commands==(self?6:0) && e.waitUS==(self?60000:0) &&
                           e.serialWrites==(self?14:0));
        if (release) {
            assert(front->release(&d,7,d,&d.board.available) && !front->active && !d.cmd);
            assert(!front->release(&d,7,d,&d.board.available));
            assert(d.board.thresholdCount==4 && d.board.sourceCommands==5 &&
                   !d.board.cap[0] && !d.board.cap[1]);
        }
    }
}

template<class Wave> static void seekTests() {
    // No second seek, no credit on an unusable pair. Both halves of
    // the wrap use the same pre-master confirmation gate.
    struct SeekBus:SegmentWave {
        unsigned mode=0;
        void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
            SegmentWave::MemoryRead32(b,a,v);
            if (a!=0x21030 || seeks!=3 || stops || !readyReads) return;
            assert(cmd==2 && !grants && !starts && !issues);
            if ((mode==1 && readyReads==1) || (mode==2 && readyReads==2) ||
                (mode==3 && readyReads<=2) || (mode==4 && (readyReads==2 || readyReads==4))) *v=0x53;
            if (mode==5 && readyReads==2) *v=0x33;
            if (mode==6 && readyReads==2) {*v=0x53;time+=10001;}
        }
    };
    for (unsigned mode=0;mode<=6;++mode) {
        auto w=std::make_unique<Wave>();
        auto bus=std::make_unique<SeekBus>();
        auto &d=*bus;
        d.mode=mode;
        d.initial=d.payloadBytes=Wave::limit;
        d.stride=Wave::slotSpan;
        d.extent=Wave::extent;
        d.verifyBulkHead=Wave::bulkWindow;
        w->seek=d.seek=Wave::slotSpan-Wave::limit;
        w->resuming=true;
        d.reg(0x24800)=0x402;
        if constexpr (Wave::bulkWindow) assert(!w->begin());
        w->liveRefWindow=true;
        assert(w->liveSeek() && w->begin());
        Test read(&d,7,d,d,w->bus,w.get());
        read.run(true);
        assert(!d.cmd && d.seeks==3 && d.completed==3 && d.issues==d.grants && d.grants==d.starts);
        if (mode<=2) {
            assert(d.grants==1 && w->qualified() && w->deferred53==(mode!=0));
            assert(w->discardedSeek==(mode==2 ? 0xd3u:0u) && w->seekPolls==(mode?2u:1u));
        } else {
            assert(!d.grants && !d.startedOnce && !w->ok() && w->bus.errorAt==0x21030 &&
                   w->bus.fault==Fault::prerequisite);
        }
    }
}

// Numeric fixture on stdin. Exercise the exact same plan gate as the
// DriverKit selector, independently of the scripted acquisition bus.
static int comparatorPlans() {
    AnalogCal cal{};
    if (fread(cal.image,1,sizeof cal.image,stdin)!=sizeof cal.image || fgetc(stdin)!=EOF) return 1;
    for (unsigned key=0;key<65536;++key) {
        lr::Choice choice{1,key,4,false,true,true,false,2};
        if (!choice.valid()) continue;
        PXIeTomicPlan p{};
        PXIeSenseChoice s{};
        if (!choice.plan(cal.image,sizeof cal.image,p) || !pxieInputLevel(key,1000,&s)) return 2;
        printf("%u %u %u %d %u %u %u %u %.17g %.17g\n",key,s.input,s.rising,s.levelUV,
               pxieInputHysteresisPercent(key),p.offsetDAC,p.lowDAC,p.highDAC,p.actualOffset,p.actualRange);
    }
    return 0;
}

#include "live_pair.hpp"
#include "live_holdoff.hpp"
#include "live_io.hpp"

int main(int argc,char **argv) {
    if (argc==2 && !strcmp(argv[1],"--comparator-plans")) return comparatorPlans();
    seekTests<lr::Reader::Witness>();
    seekTests<lr::Reader::Deep>();
    seekTests<lr::Sweep::Wide<PXIeLiveRefMediumBytes>>();
    seekTests<lr::Sweep::Wide<PXIeLiveRefLongBytes>>();
    puts("Live REF: 28 witness and focused DMA seek cases passed");
    mailboxTests();
    auto cal=terminatedBands(withBands(fixture()));
    frontIOCalibration(cal);
    auto chip=std::make_unique<Chip>();
    auto trim=exercise(*chip,cal,true);
    cal.elapsed=7011;
    auto s=frontCheck(cal,1000);
    {
        lr::Choice q{1,pxieInputSetpoint(1000,0,0,1,PXIeStampAPI),4,false,true,true,false,2};
        lr::Journal rates{};
        lr::Choice accepted{};
        for (unsigned divisor:{15u,36u,50u,125u,2500u}) {
            q.divider=divisor;
            assert(rates.select(q.token(),false,accepted,q.route()) && accepted.passiveInput());
            assert(accepted.depth().divider==divisor);
        }
        q.divider=1;
        for (uint64_t invalid:{0x52460000ull,0x52460001ull,0x52460003ull,0x524609c5ull,0x52470032ull})
            assert(!rates.select(q.token(),false,accepted,invalid<<32));
        // A position names itself and the rate in one word, or not at all.
        for (unsigned divisor:{1u,15u,2500u}) for (unsigned at=0;at<1024;++at) {
            place(q,at);
            const bool named=q.quarter<4;
            q.divider=divisor;
            q.quarter=4;q.permille=at;
            const uint64_t word=uint64_t(0x58000000u|at<<12|divisor)<<32;
            assert(rates.select(PXIeLiveRefPosition(q.baseToken(),4),false,accepted,word)==(!named && at<=1000));
            if (named || at>1000) continue;
            assert(accepted.permille==at && accepted.divider==divisor && accepted.route()==word && accepted.passiveInput());
            assert(!rates.select(q.token(),false,accepted,0) && !rates.select(q.token(),false,accepted,uint64_t(PXIeDeepRateTag|15u)<<32));
            for (unsigned quarter:{0u,1u,2u,3u})
                assert(!rates.select(PXIeLiveRefPosition(q.baseToken(),quarter),false,accepted,word));
        }
        place(q,333);
        for (unsigned bad:{0x58000000u|333u<<12,0x58000000u|333u<<12|3u,0x58400000u|333u<<12|1u,0x59000000u|333u<<12|1u})
            assert(!rates.select(q.token(),false,accepted,uint64_t(bad)<<32));
        q.divider=1;
        q.dual=true;
        for (unsigned holdoff:{0u,2u}) {
            q.holdoff=holdoff;
            assert(rates.select(q.token(),false,accepted,q.route()) && accepted.dual && accepted.permille==333 && accepted.holdoff==holdoff);
        }
        q.dual=false;q.holdoff=0;
        q.batch=false;
        assert(q.valid());
        q.batch=true;q.hold=false;q.test=true;
        assert(!q.valid());
        q.hold=true;q.test=false;
        for (unsigned role:{1u,2u}) {
            q.io=pxieLiveBusKey(role,0,0,20);
            if (role==2) q.key=pxieInputSetpoint(1000,0,0,1,PXIeStampAPI);
            assert(q.valid() && rates.select(q.token(),false,accepted,q.route()) && accepted.permille==333 && !accepted.passiveInput());
        }
        q.io=PXIeLivePilotRoute;
        assert(!q.valid());
        // Of all arms that take a preset position, only passive waits take a free one.
        const uint32_t key=pxieInputSetpoint(1000,16,0,1,PXIeStampAPI);
        unsigned moved=0,fixed=0;
        for (unsigned flags=0;flags<64;++flags) for (unsigned tiles:{1u,4u,16u}) for (uint32_t io:{0u,uint32_t(PXIeLivePilotRoute)}) {
            lr::Choice preset{1,key,tiles,bool(flags&1),bool(flags&2),bool(flags&4),bool(flags&8),2,bool(flags&16),bool(flags&32)};
            preset.io=io;
            auto free=preset;
            free.quarter=PXIeFreePosition;free.permille=333;
            const bool passive=preset.hold && !preset.test && !preset.traverse && !preset.incomplete && !io;
            assert(free.valid()==(preset.valid() && passive));
            if (preset.valid()) ++(passive ? moved:fixed);
        }
        std::printf("Free positions: %u kinds of arm take them, %u keep the presets\n",moved,fixed);
        assert(moved && fixed);
        place(q,500);
        q.io=0;
        for (unsigned source:{0u,1u,2u,3u}) {
            q.io=pxieLiveIOKey(source,0,0,0,0);
            assert(q.passiveInput());
        }
        q.io=pxieLiveIOKey(0,0,0,1,0);
        assert(q.valid() && !q.passiveInput());
        q.divider=15;
        assert(!q.inputOnly());
        for (unsigned band:{175u,300u}) {
            q.io=pxieLiveIOWithBand(0,band);
            assert(q.inputOnly() && !q.automaticReference() && !q.passiveInput());
        }
        q.divider=1;
        q.io=0;
        q.test=true;
        q.hold=false;
        assert(!q.passiveInput());
    }
    {
        lr::Journal journal{};
        analog::sense::HeldFront front{};
        Sequence batch;
        for (unsigned factor:{15u,16u,17u,18u,19u,20u,25u,36u,37u,38u,40u,50u,80u,125u,500u,2500u}) {
            lr::Journal divided{};
            analog::sense::HeldFront receiver{};
            test(cal,s,divided,16,0,true,true,false,0,nullptr,false,9,
                 &receiver,true,1000,nullptr,3,0,20,true,factor);
            assert(divided.ordinal==1 && !receiver.active);
        }
        puts("Live REF: all 25 divided REF rates, register readback and 65536 samples passed");
        // Input 1 puts REF on the wrap of the slot, so every read splits.
        for (unsigned tiles:{1u,4u,16u}) for (unsigned factor:{0u,1u,38u,2500u}) for (unsigned at:{0u,1u,66u,333u,501u,940u,999u,1000u}) {
            lr::Journal free{};
            analog::sense::HeldFront receiver{};
            test(cal,s,free,tiles,!factor,true,at!=66,false,0,nullptr,false,9,
                 &receiver,true,1000,nullptr,4,0,20,true,factor ? factor:1,at);
            assert(free.ordinal==1 && !receiver.active);
        }
        puts("Live REF: 96 free positions, register readback and all samples passed");
        for (unsigned arm=1;arm<=400;++arm)
            test(cal,s,journal,4,0,true,true,false,0,nullptr,false,arm==380?10:9,
                 &front,arm==400,1000,&batch,2,0,20,true);
        assert(journal.ordinal==400 && !front.active);
        analog::sense::HeldFront bad{};
        lr::Journal rejected{};
        test(cal,s,rejected,4,0,true,true,false,0,nullptr,false,11,&bad,true,1000,nullptr,2,0,20,true);
        assert(!rejected.ordinal);
        puts("Local REF: first poll 14 at arm 380 recovered, repeated 14 rejected before DMA");
    }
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
    frontIOTests(cal,file);
    for (unsigned band:{175u,300u}) {
        auto wide=frontCheck(cal,1000,band);
        for (unsigned factor=2;factor<=2500;++factor) if (pxieTriggerDivider(factor)) {
            lr::Journal divided{};
            analog::sense::HeldFront receiver{};
            test(cal,wide,divided,16,0,true,true,false,0,nullptr,false,9,
                 &receiver,true,1000,nullptr,3,0,band,false,factor);
            assert(divided.ordinal==1 && !receiver.active);
        }
        for (unsigned ch:{0u,1u}) for (bool rise:{false,true}) {
            const auto key=pxieInputSetpoint(1000,rise?-16:16,ch,rise,PXIeStampAPI);
            const auto ticket=PXIeLiveRefSpan(1,key,16);
            const auto io=pxieLiveIOWithBand(0,band);
            lr::Journal steps;
            lr::Choice candidate;
            for (unsigned bit=0;bit<14;++bit) assert(!steps.select(ticket,true,candidate,io|(1u<<bit)));
            assert(!steps.select(ticket,true,candidate,io|0xc000));
            assert(!steps.select(PXIeLiveRefSpan(1,key,4),true,candidate,io));
            assert(!steps.select(PXIeLiveRefPosition(ticket,2),true,candidate,io));
            assert(!steps.select(PXIeLiveRefSpan(1,key|0x400,16),true,candidate,io));
            for (int level:{-24,-16,0,16,24})
                test(cal,wide,steps,16,ch,rise,true,true,0,argc==2?&file:nullptr,false,0,
                     nullptr,false,level,nullptr,0,0,band);
        }
        for (unsigned input:{0u,1u}) for (bool rising:{false,true}) for (unsigned n:{1u,4u,16u}) {
            for (bool step:{false,true}) {
                lr::Journal live;
                analog::sense::HeldFront front{};
                Sequence seq;
                for (unsigned i=0;i<3;++i)
                    test(cal,wide,live,n,input,rising,step || i==1,step,0,nullptr,false,step?0:9,
                         &front,i==2,1000,&seq,input+1,0,band);
                assert(!front.active);
            }
        }
    }
    puts("Live REF high impedance: 144 cold/warm arms, internal steps, idle and hits at 175 and 300 MHz passed");
    unsigned count=0,steps=0,continuous=0,bench=0,span=0;
    for (unsigned k=0;k<65536;++k) {
        if (book.select(PXIeLiveRefRequest(1,k,1,0),false,choice)) {
            ++count;
            PXIeTomicPlan selected{};
            assert(choice.plan(cal.image,sizeof cal.image,selected));
            assert(!choice.plan(cal.image,0,selected));
        }
        if (book.select(PXIeLiveRefRequest(1,k,1,1),true,choice)) ++steps;
        if (book.select(PXIeLiveRefBatch(1,k,1,0),false,choice)) ++continuous;
        if (book.select(PXIeLiveRefBatch(1,k,1,1),true,choice)) ++bench;
        if (book.select(PXIeLiveRefSpan(1,k,1),true,choice)) ++span;
        assert(!book.select(PXIeLiveRefBatch(1,k,1,1),false,choice));
        assert(!book.select(PXIeLiveRefSpan(1,k,1),false,choice));
    }
    // 201 default, 201 narrow, 191 medium and 171 wide levels per
    // comparator. Explicit diagnostic widths require offset clearance.
    assert(count==3056 && steps==4 && continuous==3056 && bench==4 && span==576);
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
    puts("Live REF: 3056 keys, 4 steps, 38 sweeps, 120 tag orders, long wrap, STOP/expiry races and 19 faults passed");
    for (unsigned i:{0u,1u}) for (bool rise:{false,true}) {
        for (int level:{-24,-16,0,16,24})
            test(cal,s,book,16,i,rise,true,true,0,argc==2?&file:nullptr,false,0,nullptr,false,level);
        for (bool diagnostic:{false,true}) {
            analog::sense::HeldFront front{};
            Sequence seq;
            for (unsigned n=0;n<4;++n) {
                test(cal,s,book,4,i,rise,diagnostic || n%2==1,diagnostic,0,argc==2?&file:nullptr,
                     false,diagnostic ? 0:9,&front,n==3,1000,&seq);
                assert(seq.objects.arms()==n+1 && seq.turn==n+1+seq.objects.reads());
            }
            assert(seq.objects.reuse()==seq.turn-3);
            seq.objects.endLease();
            assert(!seq.objects.arms() && !seq.objects.reads() && !seq.objects.reuse());
            assert(!front.active);
        }
    }
    puts("Live REF sequence: both directions, both inputs, 20 full steps, 32 arms, 8 final releases passed");
    for (unsigned n:{1u,4u,16u}) for (unsigned q:{1u,2u,3u}) {
        for (bool hit:{false,true})
            test(cal,s,book,n,1,true,hit,false,0,argc==2?&file:nullptr,false,0,nullptr,false,1000,nullptr,q);
        test(cal,s,book,n,1,false,true,true,0,argc==2?&file:nullptr,false,0,nullptr,false,20,nullptr,q);
        for (bool diagnostic:{false,true}) {
            auto batchBook=book;
            analog::sense::HeldFront front{};
            Sequence seq;
            for (unsigned i=0;i<3;++i) {
                test(cal,s,batchBook,n,1,!diagnostic,diagnostic || i==1,diagnostic,0,nullptr,
                     false,diagnostic ? 0:9,&front,i==2,1000,&seq,q);
            }
            assert(!front.active);
        }
        for (unsigned damage:{33u,34u}) {
            auto copy=book;
            test(cal,s,copy,n,1,false,true,false,damage,nullptr,false,0,nullptr,false,1000,nullptr,q);
            assert(copy.ordinal==book.ordinal);
        }
    }
    puts("Live REF: nine short hardware depths, wrap, idle, calibrated step, recurring handoff and failed readback passed");
    for (unsigned input:{0u,1u}) for (bool rising:{false,true}) for (unsigned width:{1u,2u,3u}) {
        const int level=(width==3 ? -24:0)*(rising ? -1:1);
        test(cal,s,book,4,input,rising,true,true,0,argc==2?&file:nullptr,false,0,nullptr,false,level,nullptr,2,width);
        for (bool hit:{false,true})
            test(cal,s,book,1,input,rising,hit,false,0,argc==2?&file:nullptr,false,0,nullptr,false,1000,nullptr,1,width);
        lr::Journal active=book;
        analog::sense::HeldFront front{};
        Sequence seq;
        for (unsigned arm=0;arm<3;++arm)
            test(cal,s,active,4,input,rising,arm==1,false,0,nullptr,false,9,&front,arm==2,1000,&seq,3,width);
        assert(!front.active);
        Sequence automatic;
        for (unsigned arm=0;arm<3;++arm)
            test(cal,s,active,4,input,rising,arm==1,false,0,nullptr,false,9,&front,arm==2,1000,&automatic,3,width,20,true);
        assert(!front.active);
    }
    puts("Live REF: 3056 passive setpoints, 576 traverse requests and all four comparators at three explicit widths passed");
    pairTests(cal,s,book,argc==2?&file:nullptr);
    holdoffTests(cal,s);
    for (unsigned mode:{1u,2u,9u}) for (auto gap:{RefBus::beforeCount,RefBus::beforeStop}) {
        lr::Journal same;
        analog::sense::HeldFront front{};
        Sequence seq;
        for (bool fresh:{true,false})
            test(cal,s,same,4,0,true,!fresh,false,0,nullptr,false,fresh?mode:mode==9?9:3,
                 mode==9?&front:nullptr,!fresh,1000,mode==9?&seq:nullptr,2,0,20,false,
                 mode==9?2500:1,0,fresh?gap:RefBus::normal);
        assert(same.ordinal==2 && same.lastReference && !front.active);
    }
    puts("Live REF STOP: 6 single-record races, held, divided, expiry and rearm passed");
    test(cal,s,book,1,1,false,true,false,0,argc==2?&file:nullptr);
    // The map experiment always uses a fresh, non-batched half-depth
    // trigger. Exercise the restored journal across all sixteen leases.
    for (unsigned i=0;i<16;++i)
        test(cal,s,book,16,1-i/8,true,true,true,0,argc==2?&file:nullptr,false,0,nullptr,false,1000,nullptr,2);
    if (argc!=2) return 0;
    // Free positions for the Swift decoder. Each one starts a new journal.
    for (unsigned tiles:{1u,4u,16u}) {
        for (unsigned factor:{1u,38u,2500u}) for (unsigned at:{0u,1u,333u,940u,1000u}) {
            lr::Journal free{};
            analog::sense::HeldFront receiver{};
            test(cal,s,free,tiles,factor==1,true,at!=940,false,0,&file,false,9,
                 &receiver,true,1000,nullptr,4,0,20,true,factor,at);
        }
        for (unsigned at:{0u,333u,1000u}) {
            lr::Journal free{};
            for (auto mode:{PairBus::early,PairBus::split})
                pairRun(cal,s,free,tiles,4,0,mode,&file,0,nullptr,true,0,at);
        }
    }
    holdoffFixture(cal,s,file);
}
