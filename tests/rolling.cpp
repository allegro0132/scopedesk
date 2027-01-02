#include <cassert>
#include <cstring>
#include <functional>
#include <type_traits>
#define PXIE_TEST_BULK 1
#define PXIE_TEST_LARGE 1
#define PXIE_TEST_EIGHT 1
#include "stream_preset_bus.hpp"
#include "../Driver/DMA/RollingCapture.hpp"
#include "../Driver/DMA/DMAWindowObjects.hpp"
#define PXIE_FAKE_DMA_OBJECTS 1
#include "../Driver/DMA/DriverKitDMA.hpp"

enum class LiveFault { none, transient, delayed, stuck, repeated, lateFour, stall, falseAck, drop, shortRead, seam, tail, head, behind,
                   control, stale, retained, staleHigh, clock, wrongWidth, late, noAck, badGate, badPin, noPulse, badSelect,
                   stalledPair, earlyStop, forgedGrant, cancelled, rewriteGate, changedTag, noRelease,
                   wrongIdle, busyIdle, changedIdle, wrongWarmSelection };

static void geometry() {
    // Independent group counter. The modulo addresses are derived only
    // after expanding the complete logical path, across many 32-bit wraps.
    for (unsigned m=PXIeRolling4;m<=PXIeRolling370;++m) {
        const unsigned expected[]={2500,500,125,80,50,25,20,15,18,16,40,36,19,17,38,37,27};
        assert(PXIeRollingDivisor(m)==expected[m-PXIeRolling4]);
        const uint64_t stride=1ull<<28;
        const unsigned block=m>=PXIeRolling200 ? 7680*1024:480*1024;
        const unsigned n=stride/block+3;
        uint64_t cursor=0, last=0;
        for (unsigned i=0;i<257*n+1;++i) {
            const auto j=i%n;
            PXIeRollingPath p{};
            assert(PXIeRollingAt(m,i,&p) && p.ordinal==j && p.lap==i/n);
            const auto start=stride*(i/n);
            assert(p.width==block+256 && p.seek%128==0 && p.seek+p.width<=stride);
            const bool main=j<n-3;
            const uint64_t pos=main ? start+j*block:j<n-1 ? start+stride-p.width:start+stride;
            assert(p.start==pos && p.seek==pos%stride && p.overlap==(i ? last+p.width-pos:0));
            assert(p.ready==(main ? pos:start+stride)+p.width+64+4096);
            assert(PXIeRollingWithin(&p,p.ready) && !PXIeRollingWithin(&p,p.ready-64) &&
                   !PXIeRollingWithin(&p,p.ready+1) && !PXIeRollingWithin(&p,pos+stride-4096));
            if (p.keep) {
                assert(p.start+p.skip==cursor && p.keep==(main?block:stride%block));
                cursor+=p.keep;
                assert(cursor==p.end);
            } else assert(j==n-3 || j==n-1);
            assert(PXIeRollingBoundary(m,i+1)==main);
            last=pos;
        }
        assert(cursor>16ull*UINT32_MAX);
    }
    PXIeRollingPath p{};
    assert(!PXIeRollingAt(PXIeRingEight667,0,&p) && !PXIeRollingAt(PXIeRolling4,UINT32_MAX,&p));
    assert(!PXIeRollingAt(PXIeRolling200,PXIeRollingMaxFrames,&p));
    assert(!PXIeRollingAt((1ull<<32)|PXIeRolling4,0,&p));
    for (unsigned bad:{PXIeRolling370+1u,PXIeRollingPair270+1u,0x3ee1fu})
        assert(!PXIeRollingDivisor(bad) && !PXIeRollingPaired(bad) && !PXIeRollingAt(bad,0,&p));
    assert(!PXIeRollingRequest(0) && !PXIeRollingRequest(65536));
}

struct RollingBus:PresetBus {
    std::function<void()> consume;
    uint64_t running=0, previous=0;
    Producer *duo=nullptr;
    uint64_t registry=0,base=0,pulsed=0,due=0;
    bool sender=false;
    bool calibration=false,squareOn=false;
    unsigned pinWrites=0,pinValue=0;
    unsigned method=0,stop=0,routeWrites=0,lineWrites=0,selectorReads=0,signalReads=0;
    void driveHost() {
        using namespace topaz::launch;
        auto &q=*duo;
        auto h=q.header;
        auto c=q.control;
        auto gates=PXIeDuoStartGates(c);
        for (unsigned i=0;i<steps;++i) {
            const auto t=PXIeWaiting(gates+i);
            if (!t || PXIeReleased(gates+i)) continue;
            assert(!q.launched && !q.granted && !reads && cmd==2);
            if (!base) base=t;
            constexpr unsigned times[][steps]={{2150,4450,8100,0,0},{400,4000,4600,7450,8450}};
            assert(times[sender][i]);
            if (time<base+times[sender][i]) return;
            if (fault==LiveFault::badGate && i==1) {PXIeCancel(gates+i);return;}
            if (!sender && i==1) pulsed=base+4000;
            assert(PXIeAnswer(gates+i,t));
            return;
        }
        const auto offer=PXIeDuoOffer(h);
        if (!offer || offer==PXIeDuoReleased(c) || PXIeRingStopping(c)) return;
        assert(offer==q.next+1 && q.granted==q.next && q.next==PXIeRingCopied(c));
        assert(q.launched && !q.launchClosed && cmd==2 && arm && !reg(line));
        const auto proof=PXIeDuoStartWords(h,0);
        assert(proof[0]==pair(PXIeStampAPI,sender ? PXIeLaunchSource:PXIeLaunchListener));
        assert(proof[1]==registry && proof[31]==0);
        assert(!PXIeRollingPermit(h,c,PXIeRolling4,registry,q.next));
        assert(!PXIeRollingPermit(h,c,method,registry+1,q.next));
        assert(!PXIeRollingPermit(h,c,method,registry,offer));
        assert(!PXIeDuoRelease(h,c,registry,offer,h->divisor,h->limit));
        if (fault==LiveFault::earlyStop) {PXIeRingStop(c);return;}
        if (fault==LiveFault::forgedGrant) {c->released=offer+1;return;}
        if (fault==LiveFault::cancelled) {PXIeDuoCancel(c);return;}
        if (fault==LiveFault::stalledPair) return;
        if (offer==2 && fault==LiveFault::rewriteGate) gates[0].waiting++;
        if (offer==2 && fault==LiveFault::changedTag) h->duo++;
        if (offer>stop && PXIeRollingBoundary(method,q.next)) {
            // A remains idle while B completes the last transfer.
            if (time>=due+3650) PXIeRingStop(c);
            return;
        }
        if (h->duo!=method) {assert(!PXIeRollingPermit(h,c,method,registry,q.next));return;}
        // Independent endpoint clocks share the same start reference.
        // Schedule each simulated B transfer after the corresponding A.
        PXIeRollingPath p{};
        assert(PXIeRollingAt(method,q.next,&p));
        const auto deadline=base+4000+(p.ready+5120)*sampleDivisor()/10000+400;
        auto target=deadline>due+3800 ? deadline:due+3800;
        if (time<target+(sender?0:registry==0xcb00?2500:1250)) return;
        due=target;
        assert(PXIeRollingPermit(h,c,method,registry,q.next));
        assert(!PXIeRollingPermit(h,c,method,registry,q.next));
    }
    unsigned observationsAfterArm=0;
    LiveFault fault=LiveFault::none;
    void delayUS(unsigned us) {
        if (consume) consume();
        if (!cmd && !arm) {time+=us;return;}
        PresetBus::delayUS(us);
        // Launch polls at 100 us. Once running, the fast paired
        // profiles check for a grant every 20 us instead.
        if (duo && (us==100 || (us==20 && duo->launched && sampleDivisor()<40))) driveHost();
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        namespace path=topaz::launch;
        if (calibration && a==path::pfi1) {*v=pinValue;return;}
        if (calibration && observations>=2 && a==path::pfi0) {*v=0;return;}
        if (duo && observations>=2 && a==path::pfi0) Controller::MemoryRead32(b,a,v);
        else PresetBus::MemoryRead32(b,a,v);
        if (!duo && arm && a==0x201a0 && *v!=UINT32_MAX) {
            const auto k=++observationsAfterArm;
            if (fault==LiveFault::transient) *v=k==1 ? 4:5;
            if (fault==LiveFault::delayed) *v=k==1 ? 3:k==2 ? 4:5;
            if (fault==LiveFault::stuck) *v=4;
            if (fault==LiveFault::repeated) *v=k==2 ? 3:4;
            if (fault==LiveFault::lateFour) *v=k==1 ? 5:4;
        }
        if (!duo || *v==UINT32_MAX) return;
        if (a==path::input) {
            if (!routeWrites) {
                if (!selectorReads++) {
                    *v=(bool(previous)!=(fault==LiveFault::wrongIdle)) ? 0x3c076u:2u;
                    if (fault==LiveFault::busyIdle) *v=0x3c077;
                } else *v=fault==LiveFault::changedIdle?0x4000:0x3c076;
            }
            else if (routeWrites==(sender ? 3u:2u)) {
                ++signalReads;
                *v=sender?0x2003u:0x3c077u;
                if (fault==LiveFault::wrongWarmSelection) *v=0x3c076;
                if (signalReads==2 && fault==LiveFault::badSelect) *v^=1;
            } else *v=fault==LiveFault::noRelease ? 0xeeu:0x3c076;
        }
        if (arm && a==path::pfi1 && fault==LiveFault::badPin) *v=1;
        if (arm && a==0x201a0)
            *v=(!pulsed || fault==LiveFault::noPulse) ? 2:time-pulsed<streamPeriodNS ? 3:5;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        namespace path=topaz::launch;
        if (calibration && (a==path::pfi1 || a==ProbePulse::counter)) {
            assert(cmd==2);
            if (a==path::pfi1) pinValue=v;
            else {assert(pinValue==ProbePulse::drive);squareOn=v==2;}
            ++pinWrites;
            return;
        }
        if (duo) {
            assert(cmd==2 && a!=path::pfi0 && a!=path::pfi1);
            if (a==path::line) {
                const unsigned values[]={0x120,0x20,0};
                assert(sender && lineWrites<3 && v==values[lineWrites]);
                ++lineWrites;
                reg(a)=v;
                ++writes;
                return;
            }
            if (a==path::input && select==4) {
                if (v==0x454100) {
                    assert(sender && lineWrites==1 && arm && armed==1 && !pulsed && !latched);
                    pulsed=time;
                }
                if (!sender) assert(v!=0x454100 && v!=0x458100);
                ++routeWrites;
                reg(a)=v;
                ++writes;
                return;
            }
        }
        PresetBus::MemoryWrite32(b,a,v);
        if (a==0x21098 && v==1) {
            if (arm) {
                const auto start=duo ? pulsed:epoch;
                running=start ? 64+(((time-start)*(rollingInput ? 5000:10000)/sampleDivisor())&~63ull):0;
                if (reads==1 && fault==LiveFault::behind) running+=PXIeRingStride;
            }
            const auto cursor=armed ? running:previous;
            reg(0x2109c)=uint32_t(cursor);
            reg(0x210a0)=uint32_t(cursor>>32);
        }
    }
};
using ObjectPool=WindowObjects<MapBackend>;


template<unsigned divider>
static void trial(unsigned method,Journal &book,unsigned stop,LiveFault fault=LiveFault::none,FILE *file=nullptr,bool compact=false,uint32_t tag=0,topaz::record::Handoff handoff={},bool calibration=false,unsigned follower=1,uint64_t localID=0xcafe,bool passive=false,unsigned load=0) {
    const uint64_t rid=tag==PXIeLaunchListener ? 0xcafe + follower:localID;
    using Pair=RollingPair<divider>;
    using Wave=typename Pair::Wave;
    constexpr bool large=divider<=50;
    constexpr unsigned size=large?PXIeEightBytes:PXIeRingBytes;
    const unsigned n=PXIeRollingLapSize(method);
    auto board=std::make_unique<RollingBus>();
    auto &c=*board;
    c.ringMode=c.clockPair=true;
    c.rollingInput=PXIeRollingInput(method);
    c.streamPeriodNS=(4*divider+4)/5;  // Upper bound used by the generic bus model.
    if (divider%5) c.fractionalDivider=divider;
    assert(PXIeRollingDivisor(method)==divider);
    c.simulatedStep=Wave::blockBytes;
    c.previous=handoff.fromBuffer ? handoff.raw:book.rollingStop;
    c.initialRecords=handoff.rollingAfterPartial ? 0:unsigned(handoff.records);
    c.fault=fault;
    if (fault==LiveFault::stale) c.previous+=64;
    if (fault==LiveFault::staleHigh) c.previous^=1ull<<32;
    c.serial.spanMV=1000;
    c.serial.bandMHz=20;
    if (fault==LiveFault::stall) c.failure=1;
    if (fault==LiveFault::clock) c.issue=10;
    auto cal=withBands(tableFixture());
    if (load) cal=terminatedBands(cal);
    auto mem=std::make_unique<uint64_t[]>(size/8+1);
    mem[size/8]=UINT64_MAX;
    auto h=reinterpret_cast<PXIeRingHeader*>(mem.get());
    auto ctrl=std::make_unique<uint64_t[]>(PXIeRingPage/8);
    auto &control=*reinterpret_cast<PXIeRingControl*>(ctrl.get());
    Producer out{h,&control};
    c.calibration=calibration;
    if (calibration) PXIeCalibrationRequest(&control,1);
    if (tag) {
        c.duo=&out;
        c.registry=rid;
        c.sender=tag==PXIeLaunchSource;
        c.method=method;
        c.stop=stop;
        c.time=10000000;
    }
    auto pair=std::make_unique<Pair>();
    Front<RollingBus,RollingBus> front(&c,7,c,&c.available);
    if (passive) {
        assert(!front.resolvePassive(nullptr) && front.resolvePassive(&cal));
        assert(front.passive && !front.resolvePassive(&cal) && front.key()==1000);
    } else {
        auto sweep=frontCheck(cal,1000,20);
        assert(front.resolve(&cal,&sweep,0));
    }
    RollingState s(out,rid,method,book,tag);
    if (load) {
        assert(front.terminateLive(&cal,load));
        s.loadMask=c.serial.loadMask=load;
    }
    s.result.handoff=handoff;
    assert(book.canMap() && s.previous==book.rollingStop && !s.begin(book,0));
    out.largeMapping=large ? 0:2;
    assert(!s.begin(book,PXIeRollingRequest(s.round)));
    out.largeMapping=large ? 2:0;
    assert(!s.begin(book,PXIeRollingRequest(s.round+1)));
    if (tag) {
        assert(!s.begin(book,PXIeRollingRequest(s.round)));
        auto gates=PXIeDuoStartGates(&control);
        gates[0].released=1;
        assert(!s.begin(book,PXIeRollingPairRequest(s.round)));
        gates[0].released=0;
        RollingState wrong(out,rid,method,book,0);
        assert(!wrong.begin(book,PXIeRollingPairRequest(s.round)));
        RollingState other(out,rid,method,book,42);
        assert(!other.begin(book,PXIeRollingPairRequest(s.round)));
        assert(s.begin(book,PXIeRollingPairRequest(s.round)) && !book.canMap());
    } else {
        assert(!s.begin(book,PXIeRollingPairRequest(s.round)));
        assert(s.begin(book,PXIeRollingRequest(s.round)) && !book.canMap());
    }
    RollingRun<RollingBus,RollingBus,divider> run(&c,7,c,&c.available,s,front);
    if (passive) {
        PXIeCalibrationRequest(&control,1);
        assert(!run.squareUpdate() && !c.pinWrites);
        PXIeCalibrationRequest(&control,calibration);
    }
    unsigned copied=0;
    c.consume=[&]{
        if (fault==LiveFault::noAck) return;
        while (copied<out.next) {
            // Force all four host credits into use before returning the
            // oldest one. Drain every remaining credit at STOP.
            if (!tag && compact && out.next-copied<PXIeBulkSlots && !PXIeRingStopping(&control)) break;
            const auto i=copied;
            assert(!PXIeRollingRead(h,&control,method,rid+1,i) && !PXIeRollingRead(h,&control,method,rid,i+1));
            auto v=reinterpret_cast<const uint64_t*>(PXIeRollingRead(h,&control,method,rid,i));
            assert(v && uint32_t(v[0])==i && PXIeRollingClock(h)->round==s.round);
            PXIeRollingPath p{};
            assert(PXIeRollingAt(method,i,&p) && p.start==v[7] && p.seek==v[0]>>32 &&
                   PXIeRollingWithin(&p,v[3]) && v[1]<=v[2] && v[2]<=v[4] && v[4]<v[5]);
            PXIeRollingDMA t{};
            assert(!PXIeRollingProgress(h,i+1,&t));
            if (tag) {
                assert(PXIeRollingProgress(h,i,&t));
                const auto valid=[&] {return PXIeRollingDMAValid(&t,i,p.width,s.started+v[4],
                    s.started+v[5],v[8+PXIeLinkTiming]>>32);};
                assert(valid());
                const auto original=t;
                t.index++; assert(!valid()); t=original;
                t.bytes--; assert(!valid()); t=original;
                t.firstUS=t.doneUS+1; assert(!valid()); t=original;
                t.lastBytes=t.bytes; assert(!valid()); t=original;
                t.issuedUS=t.doneUS; assert(!valid()); t=original;
                t.doneUS=s.started+v[5]+1; assert(!valid());
            } else assert(!PXIeRollingProgress(h,i,&t));
            if (file) {
                if (!i) assert(fwrite(PXIeRollingClock(h),sizeof(PXIeRollingInfo),1,file)==1);
                if (compact) {
                    // Keep every real publication header from the PCI
                    // model. Its deterministic test payload can be rebuilt
                    // in memory. Retain one word from each end as a check.
                    assert(fwrite(v,8,PXIeRingWords+1,file)==PXIeRingWords+1);
                    assert(fwrite(v+PXIeRingWords+p.width/8-1,8,1,file)==1);
                } else {
                    assert(fwrite(v,1,PXIeRingWords*8+p.width,file)==PXIeRingWords*8+p.width);
                }
            }
            assert(!PXIeRollingAck(&control,i+1) && PXIeRollingAck(&control,i));
            ++copied;
        }
    };
    auto bus=std::make_unique<Window>();
    mock={};
    mock.bus=bus.get();
    MapBackend *held=nullptr;
    std::unique_ptr<ObjectPool> pool;
    const bool testSeekWaits=!file && !tag && stop==6 && fault==LiveFault::none;
    auto fetch=[&](Wave &w) {
        const unsigned i=c.reads++;
        if (calibration) {
            assert(c.squareOn==(i!=1) && PXIeCalibrationActive(&control)==(i!=1));
            if (stop>=3 && i<2) PXIeCalibrationRequest(&control,i==1);
        }
        if (i) {
            c.consume();
            bus->~Window();
            new(bus.get()) Window{};
        }
        assert(!c.cmd && c.arm && c.activity==front.atArm);
        assert(w.streamBlock==i%n && w.activeWindow && w.circular && w.rollingWindow && w.validSeek());
        assert(!w.deferred53 && !w.discardedSeek);
        if (!w.streamBlock) {
            assert(!i || pool->closed()==n);
            pool.reset();
            assert(!mock.active && mock.prepares==mock.completes && mock.freed==(i/n)*6);
            mock.commands=mock.buffers=0;
            pool=std::make_unique<ObjectPool>(w.resuming,Pair::limit);
        }
        auto &d=*bus;
        if (tag) {
            assert(out.launched && !out.launchClosed && out.granted==i+1 && out.acknowledged==i &&
                   PXIeDuoReleased(&control)==i+1 && !c.reg(topaz::launch::line));
            d.secondBoard=!c.sender;
            d.time=c.time;
        }
        d.verifyBulkHead=true;
        d.initial=d.payloadBytes=Wave::limit;
        d.extent=Wave::extent;
        d.stride=PXIeRingStride;
        d.seek=w.seek;
        d.lapBase=uint32_t((i+1)/n)*PXIeRingStride;
        d.input=0x10000000+(i%64)*Wave::extent;
        d.list=0x42000000+(i%512)*0x8000;
        d.head=0x59000000-(i%512)*0x4000;
        mock.turn=i%n;
        if (testSeekWaits && i==1) d.fault=23;
        if (testSeekWaits && i==2) d.confirmStatus=0x53;
        if (i==1 && fault==LiveFault::shortRead) d.fault=8;
        if (i==1 && fault==LiveFault::retained) mock.fail=25;
        pool->read(w,held,[](){return new MapBackend(nullptr,&mock.online);},[&](auto &window){
            Test test(&d,7,d,window,w.bus,&w);
            test.run(!held && window.online());
        });
        if (i==1 && fault==LiveFault::seam) w.payload[0]^=64;
        if (i==n-2 && fault==LiveFault::tail) w.payload[w.words-1]^=64;
        if (i==n && fault==LiveFault::head) w.payload[w.words-1]^=64;
        if (i==1 && fault==LiveFault::falseAck) control.copied=i+2;
        if (i==1 && fault==LiveFault::control) control.stop=2;
        if (i==1 && fault==LiveFault::wrongWidth) w.seek+=128;
        if (i==1 && fault==LiveFault::drop) c.available=0;
        c.time+=i==1 && fault==LiveFault::late ? PXIeRollingLeaseUS:850;
        if (!tag && i+1==stop) PXIeRingStop(&control);
        if (fault==LiveFault::falseAck && i==1) c.consume=[] {};
    };
    run.run(true,*pair,fetch);
    if (fault==LiveFault::none) assert(!c.reg(0x20424) && s.result.ratio==PXIeRollingRatio(method));
    if (calibration) assert(!c.squareOn && !c.pinValue && c.pinWrites==(stop>=3 ? 10u:5u) && !PXIeCalibrationActive(&control));
    uint64_t report[16]{};
    s.finish(book,report,!held);
    const bool pass=fault==LiveFault::none || fault==LiveFault::transient || fault==LiveFault::delayed;
    if (fault==LiveFault::transient || fault==LiveFault::delayed)
        assert(s.startupRelatch==(fault==LiveFault::transient ? 1u:2u) && s.startup==s.startupRelatch);
    if (fault==LiveFault::stuck || fault==LiveFault::repeated || fault==LiveFault::lateFour) {
        assert(!out.next && !c.reads && s.result.error==topaz::record::Error::state);
        assert(s.startupRelatch==(fault==LiveFault::lateFour ? 0u:1u));
        assert(c.observationsAfterArm==(fault==LiveFault::repeated ? 3u:2u));
    }
    if (pass!=s.accepted) {
        fprintf(stderr,"divider %u fault %u step %u issue %u err %u reads %llu writes %llu polls %u stop %llu frames %u status %x raw %llu\n",
                divider,unsigned(fault),unsigned(s.step),unsigned(s.issue),unsigned(s.result.error),
                report[11],report[12],s.result.polls,s.stop,out.next,s.result.status,s.raw);
        abort();
    }
    if (tag) {
        assert(!c.reg(topaz::launch::line));
        if (pass) {
            const auto status=s.launch.setupWord();
            assert((status>>24)==(s.previous ? 0x67u:0x66u));
            assert(s.launch.before==(s.previous ? 0x3c076u:2u));
            assert(out.granted==out.next && out.launched && out.launchClosed && out.highWater==1);
            assert(c.lineWrites==(c.sender?3u:0u) && c.signalReads==2 && c.selectorReads==2);
            assert(PXIeDuoOffer(h)==out.next+1 && PXIeDuoReleased(&control)==out.next);
        }
    }
    assert(!c.driving && !c.probeWrites && !c.route && mem[size/8]==UINT64_MAX);
    if (fault!=LiveFault::drop) assert(!c.cmd && !c.arm && (!front.r.attempted || front.returned));
    if (held) {assert(fault==LiveFault::retained);mock.detached=true;delete held;}
    if (!pass) {
        assert(!book.canMap() && PXIeRingState(h)==PXIeRingRejected);
        if (fault==LiveFault::wrongIdle || fault==LiveFault::busyIdle || fault==LiveFault::changedIdle ||
            fault==LiveFault::wrongWarmSelection) {
            assert(!out.next && !out.launched && !c.lineWrites && !c.pulsed && !c.reads);
            if (fault!=LiveFault::wrongWarmSelection) assert(!c.routeWrites);
        }
        if (fault==LiveFault::noAck) {
            assert(out.next==4 && c.reads==4);
            assert(s.step==topaz::stream::Step::pace && s.result.error==topaz::record::Error::timeout);
            assert(s.pacePending==PXIeBulkSlots && s.paceGapUS>=PXIeRollingWindowUS(method));
            // The failure path must not grant the missing credits.
            assert(!out.acknowledged && !s.accepted && !s.stop);
        }
        if (fault==LiveFault::behind) assert(!out.next);
        return;
    }
    assert(!s.paceGapUS && !s.pacePending);
    assert(out.next>=stop && out.next-stop<=3 && out.next==copied && out.next==c.reads);
    if (testSeekWaits) {
        assert(s.seekWaits==2 && s.confirmWaits==1 && s.lastConfirmFrame==3);
        assert(s.lastDiscarded==0xd3 && s.lastFirst==0xd3 && s.lastSecond==0xd3);
    } else {
        assert(!s.seekWaits && !s.confirmWaits && !s.lastConfirmFrame);
    }
    assert(!held && !mock.active && mock.completes==mock.prepares && mock.completes==3*copied);
    assert(book.canMap() && book.rollingReady() && !book.ready() && book.closed==s.round && s.stop==book.rollingStop);
    assert(PXIeRingState(h)==PXIeRingDone && (report[0]>>32)==1 && !memcmp(h->summary,report,sizeof report));
    if (file) {
        assert(fwrite(report,sizeof report,1,file)==1);
        if (tag) assert(fwrite(PXIeDuoStartWords(h,0),8,64,file)==64);
    }
}
template<unsigned divider>
static void exportTransport(const char *dir,unsigned rate,unsigned selector,unsigned laps=1,uint64_t localID=0xcafe) {
    char path[4096]{};
    const auto n=snprintf(path,sizeof path,"%s/%u.transport",dir,rate);
    assert(n>0 && unsigned(n)<sizeof path);
    auto file=fopen(path,"wx");
    assert(file);
    Journal book;
    trial<divider>(selector,book,laps*PXIeRollingLapSize(selector)+3,LiveFault::none,file,true,0,{},false,1,localID);
    assert(!fclose(file));
    assert((book.rollingStop>UINT32_MAX)==(laps>=16));
}

int main(int argc,char **argv) {
    geometry();
    if (argc==1) {
        Journal switching;
        for (unsigned load:{1u,2u,3u})
            trial<80>(PXIeRolling125,switching,2,LiveFault::none,nullptr,false,0,{},false,1,0xcafe,true,load);
        trial<40>(PXIeRolling250,switching,2);
        trial<36>(PXIeRolling278,switching,2);
        trial<80>(PXIeRolling125,switching,2,LiveFault::transient);
        trial<50>(PXIeRolling200,switching,2,LiveFault::delayed);
        trial<80>(PXIeRolling125,switching,2);
        for (auto f:{LiveFault::stuck,LiveFault::repeated,LiveFault::lateFour}) {
            auto rejected=switching;
            trial<80>(PXIeRolling125,rejected,2,f);
        }
        for (unsigned role:{0u,unsigned(PXIeLaunchSource),unsigned(PXIeLaunchListener)}) {
            Journal passive;
            for (int i=0;i<2;++i)
                trial<50>(role?PXIeRollingPair200:PXIeRolling200,passive,3,LiveFault::none,nullptr,false,role,{},false,1,0xcafe,true);
            trial<50>(role?PXIeRollingPair200:PXIeRolling200,passive,3,LiveFault::none,nullptr,false,role,{},true,1,0xcafe,true);
            assert(passive.closed==3);
            Journal probe;
            // Shortest fixed Buffer and both clock extremes, then a
            // running capture with an off/on request across DMA blocks.
            trial<2500>(role?PXIeRollingPair4:PXIeRolling4,probe,1,LiveFault::none,nullptr,false,role,{},true);
            if (role) trial<36>(PXIeRollingPair278,probe,3,LiveFault::none,nullptr,false,role,{},true);
            else trial<15>(PXIeRolling667,probe,3,LiveFault::none,nullptr,false,role,{},true);
            trial<50>(role?PXIeRollingPair200:PXIeRolling200,probe,3,LiveFault::none,nullptr,false,role,{},true);
        }
        puts("PFI 1: single and paired Buffer, both output roles, Live toggles and cleanup passed");
        Journal alternating;
        trial<50>(PXIeRolling200,alternating,3);
        trial<50>(PXIeRolling200,alternating,3,LiveFault::none,nullptr,false,0,{0,16,true});
        trial<50>(PXIeRolling200,alternating,3,LiveFault::none,nullptr,false,0,{8192,1,true});
        trial<50>(PXIeRolling200,alternating,3,LiveFault::none,nullptr,false,0,{40009229376ull,1,true,false,false,true});
        assert(alternating.closed==4);
        trial<50>(PXIeRolling200,alternating,3,LiveFault::stale,nullptr,false,0,{8192,0,true});
        assert(!alternating.canMap());
    }
    Journal book;
    if (argc==3 && (!strcmp(argv[1],"--paired") || !strcmp(argv[1],"--paired250") ||
                    !strcmp(argv[1],"--paired263") || !strcmp(argv[1],"--paired270") || !strcmp(argv[1],"--paired278"))) {
        for (unsigned i=0;i<(!strcmp(argv[1],"--paired")?3u:2u);++i) {
            Journal paired;
            char path[4096]{};
            assert(snprintf(path,sizeof path,"%s/live-%c.pair",argv[2],'A'+i)>0);
            auto f=fopen(path,"wx");
            assert(f);
            const auto role=i==0?PXIeLaunchSource:PXIeLaunchListener;
            // Exercise both fresh, either solo endpoint resumed, and
            // two resumed endpoints after a paired run.
            if (!strcmp(argv[1],"--paired250") && !i) trial<2500>(PXIeRolling4,paired,3);
            if (!strcmp(argv[1],"--paired263") && i) trial<2500>(PXIeRolling4,paired,3);
            if (!strcmp(argv[1],"--paired278") || !strcmp(argv[1],"--paired270"))
                trial<2500>(PXIeRollingPair4,paired,3,LiveFault::none,nullptr,false,role);
            const auto stop=PXIeRollingLapSize(PXIeRollingPair200)-2;
            if (!strcmp(argv[1],"--paired250")) trial<40>(PXIeRollingPair250,paired,stop,LiveFault::none,f,true,role);
            else if (!strcmp(argv[1],"--paired263")) trial<38>(PXIeRollingPair263,paired,stop,LiveFault::none,f,true,role);
            else if (!strcmp(argv[1],"--paired270")) trial<37>(PXIeRollingPair270,paired,stop,LiveFault::none,f,true,role);
            else if (!strcmp(argv[1],"--paired278")) trial<36>(PXIeRollingPair278,paired,stop,LiveFault::none,f,true,role);
            else trial<50>(PXIeRollingPair200,paired,stop,LiveFault::none,f,true,role,{},false,i);
            assert(!fclose(f));
        }
        return 0;
    }
    if (argc==3 && !strcmp(argv[1],"--independent")) {
        // One real transport journal per simulated endpoint. None has a launch role.
        exportTransport<50>(argv[2],200,PXIeRolling200,1,0xc100);
        exportTransport<2500>(argv[2],4,PXIeRolling4,1,0xc101);
        exportTransport<500>(argv[2],20,PXIeRolling20,1,0xc102);
        exportTransport<125>(argv[2],80,PXIeRolling80,1,0xc103);
        return 0;
    }
    if (argc==3 && !strcmp(argv[1],"--transport")) {
        exportTransport<2500>(argv[2],4,PXIeRolling4);
        exportTransport<500>(argv[2],20,PXIeRolling20);
        exportTransport<125>(argv[2],80,PXIeRolling80);
        exportTransport<80>(argv[2],125,PXIeRolling125);
        exportTransport<50>(argv[2],200,PXIeRolling200);
        exportTransport<40>(argv[2],250,PXIeRolling250);
        exportTransport<38>(argv[2],263,PXIeRolling263);
        exportTransport<37>(argv[2],270,PXIeRolling270);
        exportTransport<27>(argv[2],370,PXIeRolling370);
        exportTransport<36>(argv[2],278,PXIeRolling278);
        exportTransport<19>(argv[2],526,PXIeRolling526);
        exportTransport<17>(argv[2],588,PXIeRolling588);
        exportTransport<25>(argv[2],400,PXIeRolling400);
        exportTransport<20>(argv[2],500,PXIeRolling500);
        exportTransport<18>(argv[2],556,PXIeRolling556);
        exportTransport<16>(argv[2],625,PXIeRolling625);
        exportTransport<15>(argv[2],667,PXIeRolling667,17);
        puts("All-rate transport schedules produced with four outstanding publications");
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--long")) {
        trial<20>(PXIeRolling500,book,17*PXIeRollingLapSize(PXIeRolling500)+3);
        assert(book.rollingStop>UINT32_MAX);
        auto stale=book;
        trial<50>(PXIeRolling200,stale,4,LiveFault::staleHigh);
        trial<2500>(PXIeRolling4,book,4);
        puts("64-bit cursor across 17 device laps and next ARM passed");
        return 0;
    }
    if (argc==2) {
        auto f=fopen(argv[1],"wx");
        assert(f);
        trial<2500>(PXIeRolling4,book,11,LiveFault::none,f);
        assert(!fclose(f));
        return 0;
    }
    for (auto role:{PXIeLaunchSource,PXIeLaunchListener}) {
        Journal dual;
        for (auto f:{LiveFault::wrongIdle,LiveFault::busyIdle}) {
            auto first=dual;
            trial<2500>(PXIeRollingPair4,first,3,f,nullptr,false,role);
        }
        trial<2500>(PXIeRollingPair4,dual,3,LiveFault::none,nullptr,false,role);
        trial<500>(PXIeRollingPair20,dual,3,LiveFault::none,nullptr,false,role);
        trial<125>(PXIeRollingPair80,dual,3,LiveFault::none,nullptr,false,role);
        trial<50>(PXIeRollingPair200,dual,3,LiveFault::none,nullptr,false,role);
        trial<40>(PXIeRollingPair250,dual,3,LiveFault::none,nullptr,false,role);
        trial<38>(PXIeRollingPair263,dual,3,LiveFault::none,nullptr,false,role);
        trial<37>(PXIeRollingPair270,dual,3,LiveFault::none,nullptr,false,role);
        trial<36>(PXIeRollingPair278,dual,3,LiveFault::none,nullptr,false,role);
        for (auto fault:{LiveFault::badGate,LiveFault::badPin,LiveFault::noPulse,LiveFault::badSelect,
                         LiveFault::stalledPair,LiveFault::earlyStop,LiveFault::forgedGrant,LiveFault::cancelled,
                         LiveFault::rewriteGate,LiveFault::changedTag,LiveFault::noRelease,
                         LiveFault::wrongIdle,LiveFault::busyIdle,LiveFault::changedIdle,LiveFault::wrongWarmSelection}) {
            auto copy=dual;
            trial<500>(PXIeRollingPair20,copy,3,fault,nullptr,false,role);
        }
    }
    puts("Paired live A/B: backplane pulse, eight rates, rearm, tickets and 34 fault injections passed");
    trial<2500>(PXIeRolling4,book,6);
    trial<500>(PXIeRolling20,book,6);
    trial<125>(PXIeRolling80,book,6);
    trial<80>(PXIeRolling125,book,6);
    trial<50>(PXIeRolling200,book,6);
    trial<40>(PXIeRolling250,book,6);
    trial<38>(PXIeRolling263,book,6);
    trial<37>(PXIeRolling270,book,6);
    trial<36>(PXIeRolling278,book,6);
    trial<19>(PXIeRolling526,book,6);
    trial<17>(PXIeRolling588,book,6);
    trial<27>(PXIeRolling370,book,6);
    trial<25>(PXIeRolling400,book,6);
    trial<20>(PXIeRolling500,book,6);
    trial<18>(PXIeRolling556,book,6);
    trial<16>(PXIeRolling625,book,6);
    trial<15>(PXIeRolling667,book,6);
    assert(!PXIeRollingSingleMethod(PXIeRollingPair4,0) && !PXIeRollingSingleMethod(PXIeRolling4,2));
    assert(!PXIeRollingDivisor(PXIeRollingCH0-1) && !PXIeRollingDivisor(PXIeRollingCH0+17) &&
           !PXIeRollingDivisor(PXIeRollingCH1+17) && !PXIeRollingDivisor((1ull<<32)|PXIeRollingCH0));
    assert(!PXIeRollingDivisor(PXIeRollingCH0D9+1) && !PXIeRollingDivisor(PXIeRollingCH1D12-1) &&
           !PXIeRollingDivisor(PXIeRollingCH1D9+1) && !PXIeRollingDivisor((1ull<<32)|PXIeRollingCH0D12));
    for (auto input:{0u,1u}) {
        auto single=[input](unsigned base) {
            auto method=PXIeRollingSingleMethod(base,input);
            assert(PXIeRollingBase(method)==base && !PXIeRollingPaired(method) && PXIeRollingInput(method)==input+1);
            return method;
        };
        trial<2500>(single(PXIeRolling4),book,3);
        trial<500>(single(PXIeRolling20),book,3);
        trial<125>(single(PXIeRolling80),book,6);
        trial<80>(single(PXIeRolling125),book,6);
        trial<50>(single(PXIeRolling200),book,6);
        trial<40>(single(PXIeRolling250),book,6);
        trial<38>(single(PXIeRolling263),book,6);
        trial<37>(single(PXIeRolling270),book,6);
        trial<36>(single(PXIeRolling278),book,6);
        trial<27>(single(PXIeRolling370),book,6);
        trial<25>(single(PXIeRolling400),book,6);
        trial<20>(single(PXIeRolling500),book,6);
        trial<19>(single(PXIeRolling526),book,6);
        trial<18>(single(PXIeRolling556),book,6);
        trial<17>(single(PXIeRolling588),book,6);
        trial<16>(single(PXIeRolling625),book,6);
        trial<15>(single(PXIeRolling667),book,PXIeRollingLapSize(PXIeRolling667)-2);
        trial<12>(single(PXIeRollingCH0D12),book,6);
        trial<10>(single(PXIeRollingCH0D10),book,6);
        trial<9>(single(PXIeRollingCH0D9),book,PXIeRollingLapSize(PXIeRollingCH0D9)*2+2);
        trial<8>(single(PXIeRollingCH0D8),book,PXIeRollingLapSize(PXIeRollingCH0D8)*2+2);
        auto broken=book;
        trial<125>(single(PXIeRolling80),broken,6,LiveFault::clock);
        auto stalled=book;
        trial<9>(single(PXIeRollingCH0D9),stalled,6,LiveFault::noAck);
    }
    trial<125>(PXIeRolling80,book,3);
    puts("Independent Live: 2 inputs x 21 logical rates, cold/dual handoff, lap and clock faults passed");
    for (auto f:{LiveFault::stall,LiveFault::falseAck,LiveFault::drop,LiveFault::shortRead,LiveFault::seam,LiveFault::behind,
                LiveFault::control,LiveFault::stale,LiveFault::retained,LiveFault::staleHigh,LiveFault::clock,LiveFault::wrongWidth,
                LiveFault::late,LiveFault::noAck}) {
        auto negative=book;
        trial<125>(PXIeRolling80,negative,9,f);
    }
    const auto n=PXIeRollingLapSize(PXIeRolling500);
    for (auto fault:{LiveFault::tail,LiveFault::head,LiveFault::none}) {
        auto edge=book;
        trial<20>(PXIeRolling500,edge,n-2,fault);
        auto fastestNew=book;
        trial<17>(PXIeRolling588,fastestNew,n-2,fault);
    }
    puts("rolling schedule, 17 rates, complete turns, receipts, rearm, host loss, stale cursors and DMA failures passed");
}
