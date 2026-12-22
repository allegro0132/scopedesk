#include "stream_preset_bus.hpp"
#include <string>

using WideState=Series<true,400,false,false,true>;
constexpr unsigned method=PXIeRingDoubleOne;
constexpr unsigned n=PXIeDoubleCount;
constexpr unsigned width=PXIeDoubleBlockBytes;
constexpr uint64_t identity=456;
constexpr unsigned from=PXIeRingAfterFront;
constexpr unsigned request=Journal::sequence(from,1);
static_assert(n==326 && width==61440 && WideState::capacity==n &&
              WideState::timeout==12800000 && WideState::divisor==500 &&
              WideState::boundary(n-1)==seq::target(PXIeRingOneCount-1));
enum class Bad {
    none, earlyCursor, unsteady, wrongScale, stale, missing, narrow, unqualified,
    noAck, forgedAck, seam, length, late, padding, seek, lostClock, stalled, lag, guard
};
struct Device : PresetBus {
    Bad bad=Bad::none;
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        PresetBus::MemoryWrite32(b,a,v);
        if (bad==Bad::earlyCursor && a==0x21098 && v==1 && arm && reads==2)
            reg(0x2109c)=WideState::boundary(2)-64;
    }
};

static void exercise(Bad bad=Bad::none,unsigned stop=0,FILE *file=nullptr) {
    const auto mv=bad==Bad::wrongScale ? 10000u:1000u;
    auto cal=withBands(tableFixture());
    auto sweep=frontCheck(cal,mv,20);
    auto hw=std::make_unique<Device>();
    auto &c=*hw;
    c.ringMode=true;
    c.streamPeriodNS=400;
    c.clockPair=true;
    c.simulatedStep=width;
    c.serial.spanMV=mv;
    c.serial.bandMHz=20;
    c.bad=bad;
    if (bad==Bad::unsteady) c.failure=8;
    if (bad==Bad::stalled) c.failure=1;
    if (bad==Bad::lostClock) c.issue=10;
    auto state=std::make_unique<WideState>();
    auto &s=*state;
    auto mem=std::make_unique<uint64_t[]>(PXIeRingBytes/8+1);
    auto *h=reinterpret_cast<PXIeRingHeader*>(mem.get());
    mem[PXIeRingBytes/8]=UINT64_MAX;
    PXIeRingControl ack{};
    Producer out{h,&ack};
    Journal book{};
    assert(!book.begin(out,identity,method,1) && !book.begin(out,identity,method,request,from,false));
    assert(!book.begin(out,identity,method,request|(141u<<16),from,true,141));
    assert(!book.begin(out,identity,method,request+1,from,true));
    assert(!book.begin(out,identity,method,request|(1ull<<32),from,true));
    assert(book.begin(out,identity,method,request,from,true));
    assert(!book.ready() && h->limit==n && !h->duo && h->divisor==500);
    s.producer=&out;
    s.requested=bad==Bad::narrow ? PXIeRingOneCount:n;
    if (bad==Bad::stale) {
        s.priorRecordings=1;
        s.previousStop=width*2;
    }
    s.finiteSource=bad==Bad::unqualified ? 0:from;
    Front<Device,Device> front(&c,7,c,&c.available);
    assert(front.resolve(&cal,&sweep,0) && front.key()==mv);
    Run run(&c,7,c,s,&c.available);
    if (bad!=Bad::missing) run.front=&front;
    PXIeRingLiveClock live{};
    assert(!PXIeReadLiveClock(h,identity,method,&live));
    unsigned copied=0;
    auto take=[&](unsigned i) {
        assert(i==copied && !PXIeRingRead(h,&ack,identity,n,i) &&
               !PXIeRingRead(h,&ack,identity,PXIeRingOneCount,i) &&
               !PXIeDoubleRead(h,&ack,identity+1,i) && !PXIeDoubleRead(h,&ack,identity,i+1));
        assert(PXIeReadLiveClock(h,identity,method,&live) && !PXIeReadLiveClock(h,identity,PXIeRingOne,&live));
        assert(live.frontKey==1000 && live.limit==n && live.round==1 && live.divisor==500 &&
               live.centers==(front.profile.bias[0][analog::center] |
                   (uint32_t(front.profile.bias[1][analog::center])<<16)));
        auto *f=PXIeDoubleRead(h,&ack,identity,i);
        assert(f && f->progress[0]==pair(i,i*width));
        assert((uint32_t)f->progress[3]>=WideState::boundary(i));
        if (!i) {
            auto *v=reinterpret_cast<PXIeRingLiveClock*>(reinterpret_cast<uint8_t*>(h)+PXIeRingLiveClockOffset);
            auto change=[&](auto &field,auto altered) {
                auto saved=field;
                field=altered;
                assert(!PXIeReadLiveClock(h,identity,method,&live));
                field=saved;
            };
            change(v->round,2); change(v->frontKey,10000); change(v->limit,PXIeRingOneCount);
            auto frameChange=[&](auto &field,auto altered) {
                auto saved=field;
                field=altered;
                assert(!PXIeDoubleRead(h,&ack,identity,i));
                field=saved;
            };
            frameChange(h->duo,1); frameChange(h->api,PXIeDoubleAPI-1);
            frameChange(h->divisor,750); frameChange(h->limit,PXIeRingOneCount);
            frameChange(h->published,33); frameChange(h->state,PXIeRingRejected);
        }
        for (unsigned j=0;j<PXIeDoubleWindowBytes/2;++j) {
            auto word=uint16_t(f->data[j/4]>>((j%4)*16));
            assert(word==uint16_t((((i*width)/2+j)%73)<<6));
        }
        if (file) assert(std::fwrite(f,sizeof *f,1,file)==1);
        assert(PXIeRingAcknowledge(&ack,i) && !PXIeDoubleRead(h,&ack,identity,i) &&
               !PXIeRingAcknowledge(&ack,i));
        ++copied;
    };
    auto read=[&](DoubleWave &w) {
        const auto i=c.reads++;
        assert(!c.cmd && c.arm && c.seenAtArm==c.activity && c.activity==front.atArm);
        assert(i==w.streamBlock && w.seek==i*width && w.limit==61696 && w.validSeek());
        if (i && bad!=Bad::noAck) take(i-1);
        Window d;
        d.verifyDoubleHead=true;
        d.initial=d.payloadBytes=PXIeDoubleWindowBytes;
        d.stride=PXIeRingStride;
        d.seek=i*width;
        d.shift=i==1 && bad==Bad::seam;
        if (i==1 && bad==Bad::length) d.fault=8;
        if (i==1 && bad==Bad::guard) d.fault=21;
        Test tx(&d,7,d,d,w.bus,&w);
        tx.run(true);
        assert(!d.cmd && d.grants<=1);
        if (bad==Bad::padding && i==1) w.payload[7600]|=1;
        if (bad==Bad::seek && i==1) w.seek=step;
        if (bad==Bad::forgedAck && i==1) ack.copied=3;
        if (i+1==stop) PXIeRingStop(&ack);
        c.time+=(i==1 && bad==Bad::late) ? 12800001:(i==1 && bad==Bad::lag) ? 1500000:850;
    };
    run.run(true,read);
    uint64_t summary[16]{};
    s.seal(summary);
    if (s.accepted!=(bad==Bad::none)) {
        std::fprintf(stderr,"bad %u stop %u completed %u entered %u step %u err %u flags %x status %x first %u end %u stop %u\n",
            unsigned(bad),stop,s.completed,s.entered,unsigned(s.stepAtStop),unsigned(s.control.error),
            s.control.flags,s.control.status,s.fresh.raw,s.points[s.completed].raw,s.stop1);
        std::abort();
    }
    assert(!c.cmd && !c.afterLost && !c.pulses && c.armed<=1 && mem[PXIeRingBytes/8]==UINT64_MAX);
    if (s.accepted) {
        assert(!c.arm && s.valid() && front.ok() && c.observations==3 && c.clockWrites==2);
        assert(s.completed==(stop ? stop:n) && s.matched==s.completed-1 && out.next==s.completed);
        assert(h->summary[4]==pair(width,256) && h->trace[7]==pair(500,width) && out.highWater==1);
        assert(!book.receipt(out,identity,request));
        take(s.completed-1);
        assert(copied==s.completed && book.receipt(out,identity,request));
        for (auto *word:{h->summary+4,h->summary+11,h->trace+7,h->trace+11}) {
            for (unsigned j=0;j<64;++j) {
                *word^=1ull<<j;
                assert(!book.receipt(out,identity,request));
                *word^=1ull<<j;
            }
        }
        for (unsigned i=0;i<s.completed;++i) {
            const unsigned save=s.points[i].raw;
            s.points[i].raw=WideState::boundary(i)-1;
            assert(!s.valid());
            s.points[i].raw=save;
        }
        assert(book.receipt(out,identity,request) && s.valid());
        book.finish(out);
        assert(!book.ready());
        if (file) {
            const uint64_t values[]={front.key(),front.profile.bias[0][analog::center],front.profile.bias[1][analog::center],
                front.profile.cap[0],front.profile.cap[1],front.serial.commands,front.serial.writes,front.armEvidence(),
                front.r.readyPolls,front.serial.spent,front.setupUS,front.releaseUS,front.checks,front.termination()};
            assert(std::fwrite(h,sizeof(*h),1,file)==1 && std::fwrite(values,sizeof values,1,file)==1 &&
                   std::fwrite(&live,sizeof live,1,file)==1);
        }
    } else {
        assert(PXIeRingState(h)==PXIeRingRejected && !book.ready() && !book.receipt(out,identity,request));
        if (bad==Bad::noAck) assert(c.reads==32 && out.highWater==32);
        if (bad==Bad::earlyCursor) assert(c.reads==2);
        if (bad==Bad::unqualified || bad==Bad::wrongScale || bad==Bad::stale ||
            bad==Bad::missing || bad==Bad::narrow) assert(!c.io && !c.armed && !c.writes);
        if (bad==Bad::lag || bad==Bad::late) assert(c.reads==2 && s.control.error==rec::Error::timeout);
    }
    auto before=c.total+c.writes+c.activity;
    run.run(true,read);
    assert(before==c.total+c.writes+c.activity);
}
int main(int argc,char **argv) {
    assert(argc==1 || argc==2);
    FILE *file=argc==2 ? std::fopen(argv[1],"wbx"):nullptr;
    assert(argc==1 || file);
    exercise(Bad::none,0,file);
    for (unsigned stop:{1u,2u,31u,32u,33u,325u}) exercise(Bad::none,stop,file && (stop==1 || stop==33) ? file:nullptr);
    if (file) assert(!std::fclose(file));
    for (unsigned i=1;i<=unsigned(Bad::guard);++i) exercise(Bad(i));
    std::printf("D500: 326 windows, 325 seams, six stop positions, %u injected faults, strict first round\n",unsigned(Bad::guard));
}
