#include "link_bus.hpp"
#include "../Driver/Tomic/TomicOscillator.hpp"
#include "../Driver/Tomic/TomicLivePhase.hpp"
#include "../Driver/Tomic/TomicLiveRef.hpp"
#include "../Driver/Tomic/TomicFullProtocol.hpp"
#include <cmath>
#include <utility>

namespace osc=topaz::oscillator;
namespace quad=topaz::analog::jointBurst;
namespace fast=topaz::analog::fullRate;
using Cal=topaz::calibration::Result;
using W=std::pair<uint32_t,uint32_t>;

static Cal makeTable(bool source) {
    Cal t{};
    t.offset=0x500;t.count=0x7000;t.changes=8;t.matched=63;
    t.restoredPage=t.restoredPCI=true;t.error=topaz::calibration::Error::none;
    uint32_t p[]={source ? 0x5651ff09u:0x56534c0cu,source ? 21223u:21152u};
    memcpy(t.image+8120,p,8);
    for (unsigned i=8040;i<t.count;++i) t.actual[5]+=t.image[i];
    t.expected[5]=t.actual[5];
    assert(t.ok());
    return t;
}
static osc::Request request(unsigned step,int fs=0) {
    return {uint64_t(PXIeClockAlignTag|step)<<32 | uint32_t(fs+200000)};
}
static void numeric() {
    for (bool a:{true,false}) {
        const auto t=makeTable(a);
        osc::Scale scale;
        assert(scale.load(t) && scale.zero==(a?21223:21152) && scale.stepAS==(a?17324:17217));
        assert(!scale.code(0,1) && scale.code(0,0)==scale.zero && !scale.code(scale.zero,-200001));
        assert(!scale.code(scale.zero-1,2) && !scale.code(0xffff,2));
        uint32_t current=scale.zero;
        for (int fs=-200000;fs<=200000;++fs) {
            const auto next=scale.code(current,fs);
            double p=(current-scale.zero)*(double(scale.stepAS)/1e3)+fs;
            double q=fmod(p+400000.,400000.);
            const auto golden=scale.zero+unsigned(std::round(q*1000/scale.stepAS));
            assert(next==golden && scale.valid(next));
            current=next;
        }
        for (uint32_t value:{0u,1u,0x76543210u,0x7f800000u,0x7fc00000u,0xd651ff09u,0x55800000u}) {
            auto bad=t;
            memcpy(bad.image+8120,&value,4);
            bad.expected[5]=0;
            for (unsigned i=8040;i<bad.count;++i) bad.expected[5]+=bad.image[i];
            bad.actual[5]=bad.expected[5];
            assert(!scale.load(bad));
        }
    }
    for (int v:{-200001,-200000,-100000,0,99999,100000,150001,200000,200001}) {
        assert(request(1,v).valid(false)==(v==0));
        assert(request(2,v).valid(false)==(v==100000));
        assert(request(3,v).valid(false)==(abs(v)<=200000));
        assert(request(3,v).valid(true)==(v==0));
        assert(request(4,v).valid(false)==(v==0));
        assert(!request(5,v).valid(false));
    }
}

struct Board:LinkBus {
    uint32_t onlineFlag=1;
    unsigned failAt=0,delays=0,reads=0,issue=0;
    std::vector<W> writesSeen;
    Board() {
        for (unsigned i=0;i<16;++i) reg(0x2058+i*256)=2;
        reg(0x2160)=1;reg(0x2260)=2;reg(0x24800)=reg(0x26800)=stampOff;
        reg(0x20e58)=1;
    }
    void MemoryRead32(uint8_t b,uint32_t at,uint32_t *value) {
        assert(cmd==2 && b==0);
        ++time;
        *value=++reads==failAt ? ~0u:reg(at);
        if (at==0x20e58 && (issue==1 || (issue==2 && writesSeen.size()==3))) *value=0;
    }
    void MemoryWrite32(uint8_t b,uint32_t at,uint32_t value) {
        assert(cmd==2 && b==0 && writesSeen.size()<5);
        ++time;
        assert((at==0x20e14 && value==4) || (at==0x20e54 && value==0x06061701) ||
               (at==0x20e5c && value>0 && value<65535));
        writesSeen.emplace_back(at,value);
    }
    void delayUS(unsigned us) {
        assert(!delays++ && us==572000 && cmd==2);
        time+=issue==3 ? us-1:issue==4 ? us*3:us;
        if (issue==5) onlineFlag=0;
        if (issue==6) reg(0x20e14)=4;
        if (issue==7) reg(0x2058)=1;
        if (issue==8) reg(0x20e00)=0xff;
    }
    void check(osc::Trial &r,bool source,const Cal &t,bool ok) {
        osc::Set<Board,Board> op{this,0,*this,&onlineFlag,r};
        assert(op.run(true,source,t)==ok && r.good()==ok);
        assert(std::find(config.begin(),config.end(),6)==config.end());
        if (badCfg!=2) assert(!cmd);
        if (ok) {
            const std::vector<W> expected={{0x20e14,4},{0x20e5c,r.code},{0x20e54,0x06061701},{0x20e14,4},{0x20e14,4}};
            if (!r.writes) assert(writesSeen.empty() && !delays && reads==84);
            else assert(expected==writesSeen && delays==1 && reads==89);
            assert(r.restored && r.reads==reads && r.checks==2);
            uint64_t out[16]{};
            r.encode(out,123,456);
            assert(out[0]==PXIeStampAPI && out[1]==123 && out[2]==r.request.wire && out[3]==456 &&
                out[5]==pair(r.prior,r.code) && out[9]==pair(1,1) && !out[10] && out[11]==0);
            auto replay=r;
            osc::Set<Board,Board> again{this,0,*this,&onlineFlag,replay};
            assert(!again.run(true,source,t) && reads==r.reads);
        }
    }
};
static void sequence(bool a,int delta,uint32_t expected=0) {
    quad::Series series{};
    osc::Session session{};
    session.eligible=osc::wiring(a,a?0x2202:3);
    const auto cal=makeTable(a);
    for (unsigned step=1;step<=7;++step) {
        const uint64_t base=a?0x2202u:3u;
        assert(session.mayAcquire(series,true,base,a));
        const auto last=series.last;
        assert(series.open(step));
        assert(series.observed(series.ticket(),last+1,last+2,last+5));
        assert(!session.allows(series));
        assert(series.acknowledge(series.ticket()));
        if (step>4) {assert(series.phaseQualified && !session.allows(series));continue;}
        assert(session.allows(series));
        const auto q=request(step,a?0:step==2?100000:step==3?delta:0);
        osc::Trial r{};
        assert(!session.begin(a,series,request(step+1),r));
        assert(session.begin(a,series,q,r) && !session.begin(a,series,q,r));
        assert(!session.mayAcquire(series,true,base,a));
        Board bus;
        bus.check(r,a,cal,true);
        if (expected) {
            const unsigned code=a ? 21223:step==1 ? 21152:step==2 ? 26960:expected;
            assert(r.code==code && r.writes==(code==r.prior ? 0u:5u));
        }
        session.close(series,r);
        assert(!session.allows(series) && session.done==step && session.current==r.code);
        assert(!session.mayAcquire(series,false,base,a));
        assert(!session.mayAcquire(series,true,2,a));
        // On the B fixture an integer move below 8.6085 fs rounds
        // back to the same code and must not write or start a timer.
        const bool moved=step==1 || (!a && (step==2 || (step==3 && abs(delta)>=9)));
        assert(r.writes==(moved ? 5u:0u));
        assert(series.phaseQualified==(step==4));
    }
    assert(!series.next() && !series.open(8));
}
static void damaged() {
    auto t=makeTable(false);
    for (unsigned i=1;i<=89;++i) {
        Board b;b.failAt=i;
        osc::Trial q{request(1)};
        b.check(q,false,t,false);
        assert(q.restored && !b.cmd);
    }
    for (unsigned i=1;i<=8;++i) {
        Board b;b.issue=i;
        osc::Trial q{request(1)};
        b.check(q,false,t,false);
        assert(q.restored);
    }
    for (unsigned i=1;i<=2;++i) {
        Board b;b.badCfg=i;
        osc::Trial q{request(1)};
        b.check(q,false,t,false);
        assert(q.restored==(i==1));
    }
    for (auto at:{0,0x2058,0x20e00,0x20e14,0x24800,0x26800}) {
        Board b;b.reg(at)^=1;
        osc::Trial q{request(1)};
        b.check(q,false,t,false);
        assert(b.writesSeen.empty());
    }
    t.image[10925]^=1;
    Board b;
    osc::Trial q{request(1)};
    b.check(q,false,t,false);
    assert(b.config.empty() && !b.reads);
}
static void sharedLive(bool lead,unsigned abortAt,int delta) {
    using osc::live::Ticket;
    osc::live::Session phase;
    topaz::analog::liveRef::Journal book{};
    const uint32_t role=lead?1:2;
    const auto t=makeTable(lead);
    osc::Scale scale;
    assert(scale.load(t));
    unsigned count=0;
    for (unsigned round=0;round<2;++round) {
        for (unsigned step=1;step<=5;++step) {
            if (step>abortAt && step<5) continue;
            const int fs=lead ? 0:step==2 ? 100000:step==3 ? delta:0;
            const auto wire=[&](uint32_t n) {return Ticket{pxieLivePhaseToken(n,role,step,fs)};};
            if (step<5) {
                assert(!phase.accepts(book,wire(book.ordinal)));
                ++book.ordinal;
                book.lastReference+=17777;
                book.stopped={0,1,false,true,false};
                book.pending=true;
                book.acceptedBus=pxieLiveBusKey(role,0,0,20);
                book.busListener=book.ordinal;book.busReadyUS=123456;
            } else if (!round) {
                ++book.ordinal;
                book.acceptedBus=0;
                book.stopped={128,0,false,true,false};
            }
            Ticket q=wire(book.ordinal);
            assert(q.valid() && phase.accepts(book,q));
            assert(!phase.accepts(book,wire(book.ordinal+1)));
            assert(!phase.accepts(book,Ticket{q.wire^0x80000000u}));
            auto bad=book;
            bad.pending=false;
            assert(!phase.accepts(bad,q));
            if (step!=5) {
                bad=book;bad.acceptedBus=pxieLiveBusKey(3-role,0,0,20);
                assert(!phase.accepts(bad,q));
                bad=book;bad.busReadyUS=0;
                assert(!phase.accepts(bad,q));
                bad=book;bad.stopped.records=0;
                assert(!phase.accepts(bad,q));
                bad=book;bad.lastReference=phase.reference;
                assert(!phase.accepts(bad,q));
            }
            osc::Trial r{},spare{};
            assert(phase.begin(book,q,r) && !phase.begin(book,q,spare));
            Board board;board.check(r,lead,t,true);
            assert(!phase.finish(book,Ticket{q.wire^1},r));
            assert(phase.finish(book,q,r) && !phase.accepts(book,q));
            ++count;
            assert(phase.sequence==count && phase.current==r.code && phase.ordinal==book.ordinal);
            if (step==1 || step==5 || lead) assert(r.code==scale.zero);
            if (step==2 && !lead) assert(r.code==scale.code(scale.zero,100000));
            if (step==3 && !lead) assert(r.code==scale.code(scale.code(scale.zero,100000),delta));
            if (step==4) assert(r.writes==0);
        }
        assert(!phase.active() && phase.current==scale.zero);
    }
}
static void feedback(bool source) {
    using osc::live::Ticket;
    const unsigned role=source?1:2;
    const auto cal=makeTable(source);
    osc::Scale scale;
    assert(scale.load(cal));
    for (int fs:{-16001,-16000,-3786,0,9211,16000,16001}) {
        const auto key=pxieLivePhaseToken(77,role,6,fs);
        assert((key!=0)==(source ? fs==0:fs && fs>=-16000 && fs<=16000));
        if (!key) continue;
        topaz::analog::liveRef::Journal j{};
        j.pending=true;j.ordinal=77;j.stopped={0,1,false,true,false};
        j.acceptedBus=pxieLiveBusKey(role,0,0,20);
        j.diagnosticBus=source;j.busListener=77;j.busReadyUS=888;j.lastReference=12000;
        osc::live::Session o{};
        o.sessionUS=13;o.ordinal=73;o.reference=9000;o.step=3;o.role=role;o.sequence=41;
        o.correctionFS=source?0:154713;
        o.current=source?scale.zero:scale.code(scale.code(scale.zero,100000),o.correctionFS);
        Ticket q{key};
        assert(q.valid() && q.refine() && q.request().step()==3 && o.accepts(j,q));
        auto bad=o;bad.ordinal--;assert(!bad.accepts(j,q));
        bad=o;bad.step=6;assert(!bad.accepts(j,q));
        bad=o;bad.step=2;assert(!bad.accepts(j,q));
        auto wrong=j;wrong.diagnosticBus=!source;assert(!o.accepts(wrong,q));
        wrong=j;wrong.stopped.fromPair=true;assert(!o.accepts(wrong,q));
        osc::Trial r{};
        assert(o.begin(j,q,r) && r.refine && r.correctionFS==o.correctionFS);
        if (!source) {
            for (int fault:{0,1,2,3}) {
                auto b=r;
                if (!fault) b.prior++;
                if (fault==1) b.correctionFS=0;
                if (fault==2) b.refine=false;
                if (fault==3) {
                    b.correctionFS=fs>0 ? -100005:-99993;
                    b.prior=scale.code(scale.code(scale.zero,100000),b.correctionFS);
                }
                Board board;board.check(b,source,cal,false);
                assert(board.config.empty() && !board.reads);
            }
        }
        Board board;board.check(r,source,cal,true);
        auto altered=r;altered.refine=false;
        assert(!o.finish(j,q,altered));
        assert(o.finish(j,q,r) && o.step==6 && o.active() && o.current==r.code);
        assert(r.writes==(source?0:5) && o.current==scale.code(r.prior,fs));
        assert(o.accepts(j,Ticket{pxieLivePhaseToken(77,role,5,0)}));
        j.lastReference+=9000;
        for (unsigned n:{4u,64u,127u,128u,129u}) {
            j.ordinal=j.busListener=77+n;
            assert(!o.accepts(j,Ticket{pxieLivePhaseToken(j.ordinal,role,6,fs)}));
            assert(o.accepts(j,Ticket{pxieLivePhaseToken(j.ordinal,role,4,0)})==(n==128));
        }
    }
}
int main() {
    numeric();
    feedback(false);feedback(true);
    puts("Single clock feedback step: command bounds, DAC branch, role and 128 fresh events passed");
    for (int fs:{-200000,-100000,0,147000,200000})
        for (unsigned stop=1;stop<=4;++stop) for (bool src:{false,true}) sharedLive(src,stop,fs);
    puts("Live phase: 80 sessions, stale arms, wrong roles, timeouts, signed pilot and absolute zero return passed");
    for (bool a:{false,true}) for (int v:{-200000,-155500,-9,-8,0,8,9,37123,200000}) sequence(a,v);
    // Four stages from docs/phase-clock-ni.json with zero status.
    // +100 ps yields 99.996336 ps after quantization on this B fixture.
    // Subtracting 100 ps therefore wraps to the far end of the DAC range.
    sequence(true,0,21223);
    const struct { int fs; uint32_t code; } steps[]={
        {-200000,38576}, {-150000,41481}, {-100000,44385}, {-1,26960}, {0,26960},
        {1,26960}, {53000,30038}, {147000,35498}, {200000,38576}
    };
    for (auto t:steps) sequence(false,t.fs,t.code);
    damaged();
    assert(!fast::permits(fast::Phase::fresh,PXIeClockAlign));
    assert(fast::permits(fast::Phase::committed,PXIeClockAlign,true,4,0,true));
    assert(!fast::permits(fast::Phase::committed,PXIeClockAlign,true,4));
    puts("Oscillator coefficients, signed wrap, interlocks, 7 rounds, lock/serial/PCI faults passed");
}
