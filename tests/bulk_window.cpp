// Fixed fast single-card paths, using the production mapping, descriptor,
// transit, front-end, cursor, acknowledgement and cleanup state machines.
#include <cstring>
#include <functional>
#define PXIE_TEST_BULK 1
#define PXIE_TEST_LARGE 1
#define PXIE_TEST_EIGHT 1
#include <type_traits>
#include "stream_preset_bus.hpp"
#include "../Driver/DMA/DMAWindowObjects.hpp"
#define PXIE_FAKE_DMA_OBJECTS 1
#include "../Driver/DMA/DriverKitDMA.hpp"

enum class FaultCase {
    none,clock,early,constant,stall,seek,shortCount,badTail,missingAck,
    forgedAck,shift,late,padding,wrongFront,otherCount,missingFront,slot,shortMap,
    noRelease,highAddress,overlap,badDirection,tailRepeat,headRepeat,lateCursor,badResume,staleTurn,wrappedTurn,staleRecords,deadline
};
enum class Late { none, drain, stop, badAck, badStop, wrongHeader, disconnect };
using Objects=WindowObjects<MapBackend>;
static constexpr uint64_t id=456;
static constexpr unsigned from=PXIeRingAfterFront;

template<unsigned period,bool turns,bool eight>
struct Device:PresetBus {
    FaultCase fault=FaultCase::none;
    std::function<void()> duringWait,finishFront;
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        PresetBus::MemoryRead32(b,a,v);
        if (finishFront && a==0x20a10 && (observations==2 || observations==3)) finishFront();
    }
    uint32_t lastRunning=0;
    void delayUS(unsigned us) {
        PresetBus::delayUS(us);
        if (duringWait && reads==4 && arm) duringWait();
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        PresetBus::MemoryWrite32(b,a,v);
        // A stop during pacing can move the live cursor beyond the mock's
        // usual (reads+1)*stride stop point. Freeze the final actual latch.
        if ((turns || duringWait) && a==0x21098 && v==1 && armed) {
            if (arm) lastRunning=reg(0x2109c);
            else if (lastRunning) reg(0x2109c)=lastRunning;
        }
        if (arm && a==0x21098 && v==1 && reads==1 && fault==FaultCase::lateCursor)
            reg(0x2109c)=PXIeRingStride-PXIeStreamGuard;
        if (arm && a==0x21098 && v==1 && reads==2 && fault==FaultCase::early)
            reg(0x2109c)=Series<true,period,turns,false,false,eight>::boundary(2)-64;
    }
};

template<unsigned period,bool turns=false,bool eight=false>
static void acquire(Journal &journal,FaultCase bad=FaultCase::none,unsigned stop=0,FILE *file=nullptr,bool queued=false,Late lag=Late::none,bool preamble=false,bool cleared=false) {
    assert(!queued || (bad==FaultCase::none && !stop));
    const bool delayed=lag!=Late::none;
    assert(!delayed || (!queued && (!file || lag==Late::stop) && !stop && bad==FaultCase::none));
    using State=Series<true,period,turns,false,false,eight>;
    using Card=Device<period,turns,eight>;
    constexpr int large=eight ? 2:period<=32 ? 1:0;
    using Frame=std::conditional_t<eight,PXIeEightFrame,std::conditional_t<large!=0,PXIeLargeFrame,PXIeBulkFrame>>;
    using TransferWave=WaveTransfer<true,false,true,false,2,false,true,large>;
    constexpr unsigned storage=eight ? PXIeEightBytes:large ? PXIeLargeBytes:PXIeRingBytes;
    constexpr unsigned n=State::capacity,width=eight ? 7864320:large ? 1966080:491520,bytes=width+256;
    constexpr unsigned first=PXIeRingStride/width;
    static_assert(State::large==large && (!large || turns));
    static_assert(State::bulk && !State::doubleWindow && State::blockStep==width &&
                  (turns || (State::boundary(n-1)<PXIeRingStride && (n-1)*uint64_t(width)*period<8000000000ull &&
                  n*uint64_t(width)*period>=8000000000ull)));
    const auto method=PXIeBulkForLimit(n);
    const unsigned pass=journal.closed+1,request=Journal::sequence(from,pass);
    assert(PXIeBulkMethod(method) && PXIeRingLimit(method)==n && PXIeRingPeriodNS(method)==period &&
           PXIeRingDivisor(method)==State::divisor && PXIeFrontClockMethod(method));
    auto board=std::make_unique<Card>();
    auto &c=*board;
    c.ringMode=true;
    c.streamPeriodNS=period;
    c.clockPair=true;
    c.simulatedStep=width;
    c.initialBytes=cleared ? 0:journal.previous;
    if (bad==FaultCase::staleTurn) c.initialBytes+=64;
    if (bad==FaultCase::wrappedTurn) c.initialBytes%=PXIeRingStride;
    if (bad==FaultCase::staleRecords) {c.initialBytes=0;c.initialRecords=2;}
    c.serial.spanMV=bad==FaultCase::wrongFront ? 10000:1000;
    c.serial.bandMHz=20;
    c.fault=bad;
    if (bad==FaultCase::stall) c.failure=1;
    if (bad==FaultCase::clock) c.issue=10;
    auto cal=withBands(tableFixture());
    auto sweep=frontCheck(cal,c.serial.spanMV,20);
    auto state=std::make_unique<State>();
    auto &s=*state;
    auto mem=std::make_unique<uint64_t[]>(storage/8+1);
    auto *h=reinterpret_cast<PXIeRingHeader*>(mem.get());
    mem[storage/8]=UINT64_MAX;
    PXIeRingControl control{};
    Producer out{h,&control};
    out.largeMapping=eight ? 1:!large;
    auto wrong=journal;
    assert(!wrong.begin(out,id,method,request,from,true,0,0,1000));
    out.largeMapping=large;
    assert(journal.ready() && !journal.begin(out,id,method,request,from,true,0,0,10000));
    assert(!journal.begin(out,id,method,request+1,from,true,0,0,1000));
    if (pass>1) assert(!journal.begin(out,id,PXIeRingOne,request,from,true,0,0,1000));
    if (journal.fullTurn) {
        assert(turns && PXIeTurnTerminal(journal.fullTurn,journal.previous));
        for (unsigned shortMethod=PXIeRingBulk80;shortMethod<=PXIeRingBulk200;++shortMethod)
            assert(!journal.begin(out,id,shortMethod,request,from,true,0,0,1000));
        auto changed=journal;
        changed.previous%=PXIeRingStride;
        assert(!changed.ready());
        changed=journal;
        changed.fullTurn=0;
        assert(!changed.ready());
    }
    assert(journal.begin(out,id,method,request,from,true,0,0,1000));
    assert(!journal.ready() && h->limit==n && h->divisor==State::divisor && !h->duo);
    s.requested=bad==FaultCase::otherCount ? PXIeDoubleCount:n;
    s.producer=&out;
    s.priorRecordings=journal.closed;
    s.previousStop=journal.previous;
    s.finiteSource=from;
    Front<Card,Card> front(&c,7,c,&c.available);
    assert(front.resolve(&cal,&sweep,0) && front.key()==c.serial.spanMV);
    Run run(&c,7,c,s,&c.available);
    if (bad!=FaultCase::missingFront) run.front=&front;
    if constexpr (eight && period==12) {
        if ((!stop && bad==FaultCase::none) || bad==FaultCase::deadline) {
            // Use both measured intervals rather than the simulator's
            // abbreviated serial commands and zero-cost status reads.
            c.finishFront=[&] {
                const auto target=c.observations==2 ? front.c.start+106776:front.c.cleanupStart+95257;
                assert(c.time<=target);
                c.time=target;
            };
        }
    }
    PXIeRingLiveClock live{};
    unsigned copied=0;
    auto slot=[&](const auto *p,const auto *q,uint64_t registry,unsigned selector,unsigned index) {
        return reinterpret_cast<const Frame *>(PXIeBulkSlot(p,q,registry,selector,index,storage));
    };
    auto take=[&](unsigned i){
        for (unsigned wrongSize:{unsigned(PXIeRingBytes),unsigned(PXIeLargeBytes),unsigned(PXIeEightBytes)})
            if (wrongSize!=storage) assert(!PXIeBulkSlot(h,&control,id,method,i,wrongSize));
        assert((PXIeBulkRead(h,&control,id,method,i)!=nullptr)==!large);
        assert(i==copied && !PXIeRingRead(h,&control,id,n,i) && !PXIeDoubleRead(h,&control,id,i));
        assert(!slot(h,&control,id,method,i+1) && !slot(h,&control,id+1,method,i));
        auto *frame=slot(h,&control,id,method,i);
        assert(frame && frame->progress[0]==pair(i,turns ? PXIeSweepAt(i,large).seek:i*width) &&
               uint32_t(frame->progress[3])>=State::ready(i));
        for (unsigned other=PXIeRingBulk80;other<=PXIeRingLast;++other) if (other!=method) {
            assert(!slot(h,&control,id,other,i) && !PXIeReadLiveClock(h,id,other,&live));
        }
        assert(PXIeReadLiveClock(h,id,method,&live) && live.round==pass && live.frontKey==1000 &&
               live.limit==n && live.divisor==State::divisor);
        if (!i) {
            auto alter=[&](auto &field,auto change) {
                auto old=field;
                field=change;
                assert(!slot(h,&control,id,method,i));
                field=old;
            };
            alter(h->published,5);alter(h->state,PXIeRingRejected);alter(h->api,PXIeBulkAPI-1);
            alter(h->duo,1);alter(h->divisor,500);alter(h->limit,PXIeDoubleCount);
        }
        // The physical start is constant across a DMA window. Keep the
        // per-word check, but do not recompute the turn geometry a million
        // times while the paced reader waits for its next synthetic frame.
        const unsigned baseWord=(turns ? PXIeSweepAt(i,large).start:i*width)/2;
        for (unsigned j=0;j<bytes/2;++j) {
            const uint16_t word=uint16_t(frame->data[j/4]>>((j%4)*16));
            assert(word==uint16_t((baseWord+j)%73<<6));
        }
        if (file && preamble && i==0) assert(std::fwrite(&live,sizeof live,1,file)==1);
        if (file) assert(std::fwrite(frame,sizeof(*frame),1,file)==1);
        assert(PXIeRingAcknowledge(&control,i) && !slot(h,&control,id,method,i));
        ++copied;
    };
    auto bus=std::make_unique<Window>();
    mock={};
    mock.bus=bus.get();
    MapBackend *held=nullptr;
    Objects pool(pass>1,turns ? n:0);
    bool waited=false;
    if (delayed) c.duringWait=[&] {
        if (waited || out.next!=4) return;
        assert(!copied && c.cmd==2 && !mock.active && mock.prepares==12 && mock.prepares==mock.completes);
        assert(out.credit(4)==Producer::Credit::pending && !out.available(4));
        waited=true;
        switch (lag) {
            case Late::drain: while (copied<4) take(copied); break;
            case Late::stop: PXIeRingStop(&control); break;
            case Late::badAck: control.copied=5; break;
            case Late::badStop: control.stop=2; break;
            case Late::wrongHeader: h->divisor^=1; break;
            case Late::disconnect: c.available=false; break;
            default: assert(false);
        }
    };
    auto read=[&](TransferWave &w) {
        const unsigned i=c.reads++;
        assert(w.streamBlock==i && w.seek==(turns ? PXIeSweepAt(i,large).seek:i*width) && w.limit==bytes && w.validSeek() &&
               !c.cmd && c.arm && c.activity==front.atArm);
        // Delay the consumer to exercise real producer receipts, including
        // the last four outstanding reads at the exact end of acquisition.
        if (queued) {
            if (i==n-4 || (i<n-4 && i%3==0)) while (copied<i) take(copied);
        } else if (i && (!delayed || i>4) && bad!=FaultCase::missingAck) take(i-1);
        if (i) {bus->~Window();new (bus.get()) Window{};}
        Window &d=*bus;
        d.verifyBulkHead=true;
        d.initial=d.payloadBytes=bytes;
        d.extent=eight ? 8388608:large ? 2097152:524288;
        d.stride=PXIeRingStride;
        d.seek=w.seek;
        // v285 stopped here after two laps. Supply the original pair,
        // then two new 0x13 samples. Keep the normal per-word, overlap,
        // publication, descriptor and release checks on the complete run.
        if constexpr (large==1 && period==20) {
            if (i==358) {
                assert(d.seek==155189248);
                d.seekStatus=0x13;
                d.confirmStatus=0x53;
            }
        }
        if (turns) d.lapBase=PXIeSweepAt(i,large).start-w.seek;
        d.input=eight ? 0x10000000+(i%64)*0x800000:large ? 0x10000000+(i%256)*0x200000:0x10000000+i*0x80000;
        d.list=0x42000000+i*0x8000;
        d.head=0x59000000-i*0x4000;
        mock.turn=i;
        if (i==1) {
            if (bad==FaultCase::shift) d.shift=true;
            if (bad==FaultCase::shortCount) d.fault=8;
            if (bad==FaultCase::badTail) d.fault=21;
            if (bad==FaultCase::shortMap) mock.shortSegment=1;
            if (bad==FaultCase::noRelease) mock.fail=25;
            if (bad==FaultCase::highAddress) d.invalid=5;
            if (bad==FaultCase::overlap) d.list=d.input+0x40000;
            if (bad==FaultCase::badDirection) d.direction=1;
        }
        pool.read(w,held,[](){return new MapBackend(nullptr,&mock.online);},[&](auto &window){
            Test test(&d,7,d,window,w.bus,&w);
            test.run(!held && window.online());
        });
        assert(!d.cmd && d.grants<=1);
        if constexpr (large==1 && period==20) {
            if (i==358) {
                assert(w.qualified() && w.deferred53 && w.seekPolls==2 && w.firstSeek==0x13 &&
                       w.controller==0x13 && d.grants==1 && d.starts==1 && d.issues==1 && d.seeks==3);
            }
        }
        if (i==1) {
            if (bad==FaultCase::constant) for (auto &word:w.payload) word=0;
            if (bad==FaultCase::seek) w.seek+=step;
            if (bad==FaultCase::slot) w.slot=1;
            if (bad==FaultCase::padding) w.payload[width/8-1]|=1;
            if (bad==FaultCase::forgedAck) control.copied=3;
        }
        if ((i==first+1 && bad==FaultCase::tailRepeat) || (i==first+3 && bad==FaultCase::headRepeat))
            w.payload[bytes/8-1]^=64;
        if (bad==FaultCase::badResume && i==first+4) w.payload[0]^=64;
        if (stop==i+1) PXIeRingStop(&control);
        if constexpr (eight && period==12) {
            if ((!stop && bad==FaultCase::none) || bad==FaultCase::deadline) {
                // Match v289 A's measured end of read 90, then supply a
                // normal last read or one exactly at the armed deadline.
                const unsigned end=bad==FaultCase::deadline && i+1==n ? State::timeout:
                    1152504-89*12660+i*12660;
                assert(run.epoch+end>c.time && run.capture.frontSetupUS==front.setupUS);
                c.time=run.epoch+end;
                if (i==89) assert(c.time-run.capture.start>=run.capture.maxCaptureUS);
                return;
            }
        }
        c.time+=(bad==FaultCase::late && i==1 ? State::timeout:850);
    };
    run.run(true,read);
    if (c.finishFront) {
        assert(front.setupUS==106776 && front.releaseUS==95257 && s.control.elapsed>State::timeout+150000 &&
               s.control.elapsed<State::timeout+150000+front.setupUS);
    }
    if (bad==FaultCase::deadline) {
        assert(s.control.error==topaz::record::Error::timeout && s.stepAtStop==topaz::stream::Step::duration &&
               s.entered==n && s.completed==n-1 && s.block(n-1).end==State::timeout &&
               !held && !mock.active && mock.completes==mock.prepares && !c.cmd && !c.arm && front.returned);
    }
    uint64_t summary[16]{};
    s.seal(summary);
    if (delayed) {
        assert(waited && s.completed==(lag==Late::drain ? n:4u));
        assert(c.reads==s.completed && pool.closed()==s.completed);
        assert(mock.prepares==s.completed*3 && mock.completes==mock.prepares && !mock.active);
    }
    if (s.accepted!=(bad==FaultCase::none && lag<=Late::stop)) {
        std::fprintf(stderr,"lag %u divider %u fault %u completed %u step %u error %u first %u end %u stop %u\n",
            unsigned(lag),State::divisor,unsigned(bad),s.completed,unsigned(s.stepAtStop),unsigned(s.control.error),
            s.fresh.raw,s.points[s.completed].raw,s.stop1);
        std::abort();
    }
    assert(!c.cmd && !c.afterLost && !c.pulses && c.armed<=1 && mem[storage/8]==UINT64_MAX);
    if (s.accepted) {
        assert(!c.arm && s.valid() && front.ok() && c.observations==3 && c.clockWrites==2 &&
               h->summary[4]==pair(width,256) && h->trace[7]==pair(State::divisor,width) && out.highWater==((queued || delayed) ? 4:1));
        unsigned expected=lag==Late::stop ? 4u:stop ? stop:n;
        if (turns) while (!PXIeSweepComplete(expected,large)) ++expected;
        assert(s.completed==expected && s.matched==(turns ? PXIeSweepMatches(expected,large):expected-1) && pool.closed()==s.completed);
        assert(mock.prepares==s.completed*3 && mock.completes==mock.prepares && !held && !mock.active);
        assert(!journal.receipt(out,id,request));
        assert(s.completed-copied==((queued || lag==Late::stop) ? 4u:1u));
        while (copied<s.completed) take(copied);
        assert(journal.receipt(out,id,request));
        for (auto *word:{h->summary+4,h->summary+11,h->trace+7,h->trace+11}) {
            for (unsigned j=0;j<64;++j) {
                *word^=1ull<<j;
                assert(!journal.receipt(out,id,request));
                *word^=1ull<<j;
            }
        }
        journal.finish(out);
        assert(journal.closed==pass && journal.previous==s.stop1);
        if (turns) {
            const bool next=s.completed==n && pass<PXIeRingRounds;
            assert(journal.ready()==next && journal.canMap()==next);
            assert(h->trace[14]==c.initialBytes && !h->trace[15]);
            if (s.completed==n) assert(PXIeTurnTerminal(method,s.stop1));
        }
        if (file) {
            const uint64_t values[]={front.key(),front.profile.bias[0][analog::center],front.profile.bias[1][analog::center],
                front.profile.cap[0],front.profile.cap[1],front.serial.commands,front.serial.writes,front.armEvidence(),
                front.r.readyPolls,front.serial.spent,front.setupUS,front.releaseUS,front.checks,front.termination()};
            assert(std::fwrite(h,sizeof(*h),1,file)==1 && std::fwrite(values,sizeof values,1,file)==1 &&
                   std::fwrite(&live,sizeof live,1,file)==1);
        }
    } else {
        assert(PXIeRingState(h)==PXIeRingRejected && !journal.ready() && !journal.receipt(out,id,request));
        assert((held!=nullptr)==(bad==FaultCase::noRelease));
        if (held) {mock.detached=true;delete held;}
        if (bad==FaultCase::missingAck) assert(c.reads==4 && out.highWater==4);
    }
}

template<unsigned period,bool eight>
static void checkWindowFaults(const Journal &full) {
    for (FaultCase bad:{FaultCase::tailRepeat,FaultCase::headRepeat,FaultCase::badResume,FaultCase::lateCursor,
        FaultCase::missingAck,FaultCase::forgedAck,FaultCase::shortCount,FaultCase::badTail,FaultCase::padding,
        FaultCase::wrongFront,FaultCase::otherCount,FaultCase::staleTurn,FaultCase::wrappedTurn,FaultCase::staleRecords,
        FaultCase::shortMap,FaultCase::overlap,FaultCase::highAddress,FaultCase::noRelease,FaultCase::badDirection}) {
        auto x=full;
        acquire<period,true,eight>(x,bad);
    }
}

static void resetWindow() {
    using Wave=WaveTransfer<true,false,true,false,2,false,true,PXIeSweep8M>;
    auto w=std::make_unique<Wave>();
    w->payload[0]=7;
    w->payload[w->words-1]=11;
    w->changed=w->words;
    w->flags=Wave::success;
    w->bus.wide=true;
    w->finalCredit=0;
    w->controller=0xd3;
    w->activeWindow=w->deferred53=true;
    w->resetStreamWindow();
    assert(w->payload[0]==7 && w->payload[w->words-1]==11);
    assert(!w->flags && !w->changed && !w->bus.wide && !w->activeWindow && !w->deferred53);
    assert(w->finalCredit==UINT32_MAX && w->controller==UINT32_MAX && !w->ok());
    uint64_t out[PXIeWaveScalars]{};
    assert(!w->block(PXIeWaveFirst,out) && !out[0]);
}

int main(int argc,char **argv) {
    resetWindow();
    if (argc==2 && (!std::strcmp(argv[1],"--fast") || !std::strcmp(argv[1],"--fast-pipe"))) {
        FILE *f=!std::strcmp(argv[1],"--fast-pipe") ? stdout:nullptr;
        Journal full{};
        acquire<12,true,true>(full,FaultCase::none,0,f,true);
        auto stop=full;
        acquire<12,true,true>(stop,FaultCase::none,35,f);
        if (f) assert(!std::fclose(f));
        else {
            auto transition=full;
            acquire<16,true,true>(transition);
            acquire<12,true,true>(transition,FaultCase::none,0,nullptr,true,Late::none,false,true);
            acquire<40,true,true>(transition,FaultCase::none,1);
            checkWindowFaults<12,true>(full);
            auto expired=full;
            acquire<12,true,true>(expired,FaultCase::deadline);
            std::fprintf(stderr,"D15 v289 stop reproduced at 1152504 us, 91 reads allowed, exact 1200000 us rejected\n");
        }
        std::fprintf(stderr,"D15 8 MiB, 91 reads, 2 turns, clean stop at 38 and D20 transition\n");
        return 0;
    }
    if (argc==2 && !std::strcmp(argv[1],"--fast-feed")) {
        Journal a{};
        acquire<12,true,true>(a,FaultCase::none,0,stdout,false,Late::none,true);
        assert(!std::fclose(stdout));
        return 0;
    }
    if (argc==2 && (!std::strcmp(argv[1],"--eight") || !std::strcmp(argv[1],"--eight-pipe"))) {
        FILE *f=!std::strcmp(argv[1],"--eight-pipe") ? stdout:nullptr;
        Journal full{};
        acquire<40,true,true>(full,FaultCase::none,0,f,true);
        acquire<20,true,true>(full,FaultCase::none,0,f,true,Late::none,false,true);
        acquire<16,true,true>(full,FaultCase::none,0,f,true);
        auto stop=full;
        acquire<16,true,true>(stop,FaultCase::none,35,f);
        if (f) assert(!std::fclose(f));
        else {
            auto transition=full;
            acquire<20,true>(transition);
            acquire<40,true,true>(transition,FaultCase::none,1);
            checkWindowFaults<16,true>(full);
        }
        std::fprintf(stderr,"8 MiB, 603 reads, 14 turns, clean stop at 38, 3 consecutive rates\n");
        return 0;
    }
    if (argc==2 && !std::strcmp(argv[1],"--eight-feed")) {
        Journal a{};
        acquire<16,true,true>(a,FaultCase::none,0,stdout,false,Late::none,true);
        assert(!std::fclose(stdout));
        return 0;
    }
    if (argc==2 && !std::strcmp(argv[1],"--large-feed")) {
        Journal a{};
        acquire<16,true>(a,FaultCase::none,0,stdout,false,Late::none,true);
        assert(!std::fclose(stdout));
        return 0;
    }
    if (argc==2 && (!std::strcmp(argv[1],"--large") || !std::strcmp(argv[1],"--large-pipe"))) {
        FILE *f=!std::strcmp(argv[1],"--large-pipe") ? stdout:nullptr;
        Journal full{};
        acquire<32,true>(full,FaultCase::none,0,f,true);
        acquire<24,true>(full,FaultCase::none,0,f,true);
        acquire<20,true>(full,FaultCase::none,0,f,true,Late::none,false,true);
        acquire<16,true>(full,FaultCase::none,0,f,true);
        auto stop=full;
        acquire<16,true>(stop,FaultCase::none,137,f);
        if (f) assert(!std::fclose(f));
        else {
            auto transition=full;
            acquire<40,true>(transition);
            acquire<32,true>(transition,FaultCase::none,1);
            checkWindowFaults<16,false>(full);
        }
        std::fprintf(stderr,"2 MiB, 3077 reads, 19 turns, clean stop at 140, 4 consecutive rates\n");
        return 0;
    }
    if (argc==2 && !std::strcmp(argv[1],"--turn-feed")) {
        Journal a{};
        acquire<40,true>(a,FaultCase::none,0,stdout,false,Late::none,true);
        assert(!std::fclose(stdout));
        return 0;
    }
    if (argc==2 && (!std::strcmp(argv[1],"--turns") || !std::strcmp(argv[1],"--turn-pipe"))) {
        FILE *f=!std::strcmp(argv[1],"--turn-pipe") ? stdout:nullptr;
        Journal series{},prior{};
        acquire<100,true>(series,FaultCase::none,0,f,true);
        acquire<80,true>(series,FaultCase::none,0,f,true);
        acquire<64,true>(series,FaultCase::none,0,f,true,Late::none,false,true);
        acquire<40,true>(series,FaultCase::none,0,f,true);
        auto stop=series;
        acquire<40,true>(stop,FaultCase::none,1096,f);
        acquire<100>(prior,FaultCase::none,1,f);
        acquire<100,true>(prior,FaultCase::none,548,f);
        if (f) assert(!std::fclose(f));
        else {
            for (FaultCase bad:{FaultCase::staleTurn,FaultCase::wrappedTurn,FaultCase::staleRecords}) {
                auto x=series;
                acquire<100,true>(x,bad);
            }
            auto last=series;
            last.closed=last.attempted=PXIeRingRounds-1;
            acquire<100,true>(last);
            acquire<100,true>(series,FaultCase::none,1);
            for (FaultCase bad:{FaultCase::tailRepeat,FaultCase::headRepeat,FaultCase::badResume,FaultCase::lateCursor}) {
                Journal x{};
                acquire<40,true>(x,bad);
            }
        }
        std::fprintf(stderr,"Bulk turns: 4 consecutive rates, 4127 full reads, clean stops at 550 and 1099, 1 s to 4 s transition\n");
        return 0;
    }
    if (argc==2 && !std::strcmp(argv[1],"--queued")) {
        Journal queued{};
        acquire<100>(queued,FaultCase::none,0,stdout,true);
        acquire<80>(queued,FaultCase::none,0,stdout,true);
        acquire<64>(queued,FaultCase::none,0,stdout,true);
        acquire<40>(queued,FaultCase::none,0,stdout,true);
        acquire<40>(queued,FaultCase::none,0,stdout,false,Late::stop);
        assert(!std::fclose(stdout));
        std::fprintf(stderr,"Bulk DMA queue, 4 rates, 1029 reads and a clean 4-frame stop, four outstanding at each close\n");
        return 0;
    }
    assert(argc==1 || argc==2);
    FILE *f=argc==2 ? (std::strcmp(argv[1],"-")==0 ? stdout:std::fopen(argv[1],"wbx")):nullptr;
    assert(argc==1 || f);
    Journal series{};
    acquire<100>(series,FaultCase::none,0,f);
    acquire<80>(series,FaultCase::none,0,f);
    acquire<64>(series,FaultCase::none,0,f);
    acquire<40>(series,FaultCase::none,0,f);
    acquire<100>(series,FaultCase::none,1,f);
    acquire<40>(series,FaultCase::none,5,f);
    if (f) assert(!std::fclose(f));
    for (unsigned i=1;i<=unsigned(FaultCase::badDirection);++i) {
        Journal single{};
        acquire<80>(single,FaultCase(i));
    }
    for (Late lag:{Late::drain,Late::stop,Late::badAck,Late::badStop,Late::wrongHeader,Late::disconnect}) {
        Journal a{},b{},c{},d{};
        acquire<100>(a,FaultCase::none,0,nullptr,false,lag);
        acquire<80>(b,FaultCase::none,0,nullptr,false,lag);
        acquire<64>(c,FaultCase::none,0,nullptr,false,lag);
        acquire<40>(d,FaultCase::none,0,nullptr,false,lag);
    }
    std::fprintf(stderr,"Full queue during pacing: 4 recoveries, 4 stops, 16 invalid or disconnected cases\n");
    std::fprintf(stderr,"Bulk DMA: 4 fixed rates, 1029 complete windows, 2 early stops, 21 injected faults\n");
}
