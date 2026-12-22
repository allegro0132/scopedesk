#include "joint_input_bus.hpp"
#include <cstdio>

static void source(const AnalogCal &cal,const analog::Sweep &s,unsigned key,unsigned count,unsigned mode,unsigned delay=0) {
    NaturalA d(s,key,count);
    d.mode=mode;
    passive::Outcome out;
    out.wait.holdoff={delay};
    if (delay) {
        d.board.expectedHoldoffTicks=out.wait.holdoff.ticks();
        assert(ji::notice(d.page+5,ji::expected({},out.wait.holdoff)));
    }
    ji::Source<NaturalA,NaturalA> op(&d,7,d,&d.board.available,out);
    auto &h=op.reference;
    h.armed.page=d.page;
    h.returned.page=d.page+1;
    h.count=d.page+4;
    op.run(&cal,&s,key,d);
    const auto expectedRx=mode>=21 ? 0u:mode==8 ? 1u:2u; // TX readback failed: no speculative RX change
    if (d.cmd || d.board.steps || d.board.pulses || d.board.reg(trig::tx) || d.rx!=expectedRx) {
        const auto &r=op.b.r;
        std::fprintf(stderr,"A cleanup %u/%u mode %u at %x err %u flags %x stage %u state %u bus %d tx %u rx %u cmd %u steps %u pulses %u\n",
            key,count,mode,r.errorAt,unsigned(r.error),r.flags,op.b.e.stage,r.state,int(op.bus.fault),
            d.tx,d.rx,d.cmd,d.board.steps,d.board.pulses);
    }
    assert(!d.cmd && !d.board.steps && !d.board.pulses && !d.board.reg(trig::tx) && d.rx==expectedRx);
    if (mode>=21) assert(!d.tx && !d.armedAt && !d.enabledAt && !d.rx);
    if (mode) {
        assert(!d.masterStarts && !d.grants && out.status==Status::failed);
        return;
    }
    const auto &r=op.b.r;
    if (out.status==Status::failed) {
        std::fprintf(stderr,"source fail %u/%u at %x err %u flags %x stage %u state %u bus %d raw %llu last %u first %llu drive %u\n",
            key,count,r.errorAt,unsigned(r.error),r.flags,op.b.e.stage,r.state,int(op.bus.fault),
            (unsigned long long)r.raw,r.last,(unsigned long long)h.firstRaw,d.tx);
    }
    assert(out.status==(count==2 ? Status::recorded:Status::expired));
    assert((count==2)==bool(d.masterStarts) && d.masterStarts==d.grants && d.tx==3 && h.valid());
    assert(d.readyAt && d.readyAt<=d.armedAt && d.armedAt<=d.enabledAt && d.enabledAt<d.offAt);
    assert(h.startTicket<=d.readyAt && h.finishTicket>=d.offAt);
    assert(PXIeReleased(d.page+4)==(count==2 ? 0:count+1));
    if (count<2) assert(h.observed<=h.stopAck && h.stopAck<=h.released && h.stopPolls>1 && h.stopPolls<=80);
    else assert(!h.stopAck && !h.stopPolls);
    assert(count==2 ? (h.masterOn>=h.end && h.masterOff>=h.masterOn) : !h.masterOn && !h.masterOff);
    uint64_t receipt[64]{};
    assert(out.encode(receipt,456) && (receipt[0]>>32)==out.wait.holdoff.tag(count==2 ? PXIeInputMarker:PXIeInputExpired));
    if (delay) {
        assert(count==2 && out.received());
        // Shift the second reference plus the repeated, fine and duration
        // fields together. The corrected aperture is still complete.
        auto &t=out.timing.events;
        for (int side=1;side>=-1;--side) {
            uint64_t drop=t[6]-t[1]-(d.board.expectedHoldoffTicks+side);
            assert(drop<(1ull<<32));
            t[6]-=drop;
            t[7]-=drop;
            t[8]-=drop<<12;
            t[9]-=drop;
            fast::Segmented<2,true> layout;
            assert(layout.parse(t,out.timing.changed,out.frontend.edge.bounds));
            assert(out.received()==(side>=0));
        }
    }
}

static void receiver(unsigned count,unsigned mode) {
    NaturalB d(count);
    d.problem=mode;
    cross::Evidence e;
    ji::Observation obs{};
    ji::Listen op(&d,7,d,&d.board.available,e,obs,d.gates);
    op.run(d);
    auto &r=e.control;
    assert(!d.cmd && !d.board.txWrites && !d.board.halfPulse && !d.installed);
    if (mode) {
        assert(!e.ready && !d.grantsIssued && !d.grants && !e.masterStart);
        if (mode>=18) {
            assert(obs.timeout && obs.stopIssued && !obs.stopChecked && !PXIeWaiting(d.gates+4));
            assert(r.records==count && r.finalState==1 && (r.flags&topaz::record::idle));
            assert(r.error==(mode==18 ? topaz::record::Error::count:topaz::record::Error::status));
            if (mode==18) assert(r.afterRecords==count+1);
            else assert(r.status&0x100);
        }
        return;
    }
    if (!e.ready) std::fprintf(stderr,
        "B count %u err %u at %x flags %x final %u stage %u state %u bus %u phase %u DMA %u mask %x reads %u raw %llu/%llu done %llu/%llu obs %llu/%llu/%llu\n",
        count,unsigned(r.error),r.errorAt,r.flags,r.finalState,e.stage,r.state,unsigned(op.bus.fault),
        unsigned(op.bus.failedAt),op.observed,op.flags,r.reads,(unsigned long long)r.raw,
        (unsigned long long)r.afterRaw,(unsigned long long)r.records,(unsigned long long)r.afterRecords,
        (unsigned long long)obs.waiting,(unsigned long long)obs.noticed,(unsigned long long)obs.latched);
    assert(e.ready && obs.valid(e,op));
    assert(r.records==count && d.grantsIssued==(count==2) && obs.timeout==(count<2));
    assert(e.barrierConfirmed>=d.stopAt && e.masterRequested==(count==2));
    assert(count==2 ? (e.masterStart>=e.barrierConfirmed && e.masterReleased>=e.masterStart) :
           !e.masterStart && !e.masterReleased);
    assert(PXIeWaiting(d.gates+4)==1+count);
    for (unsigned j=0;j<6;++j) {
        auto bad=obs;
        if (!j) bad.waiting=obs.noticed+1;
        if (j==1) bad.atWait=0;
        if (j==2) bad.latched=0;
        if (j==3) bad.timeout=!bad.timeout;
        if (j==4) bad.stopIssued=1;
        if (j==5) bad.stopChecked=e.barrierOpen+1;
        assert(!bad.valid(e,op));
    }
}

int main() {
    for (unsigned count=0;count<=2;++count)
        for (unsigned problem=0;problem<=15;++problem) receiver(count,problem);
    for (unsigned count=0;count<2;++count) {
        receiver(count,18);
        receiver(count,19);
    }
    std::puts("Shared input B: 52 completion, expiry, state, ticket, counter and cleanup cases passed");
    auto cal=terminatedBands(withBands(fixture()));
    auto chip=std::make_unique<Chip>();
    (void)exercise(*chip,cal,true);
    for (unsigned mv:{50u,1000u,5000u,10000u}) {
        auto s=frontCheck(cal,mv,300);
        for (unsigned delay=1;delay<=4;++delay) source(cal,s,512,2,0,delay);
        for (unsigned key:{1u,12u,512u,515u,547u,671u}) {
            PXIeSenseChoice c{};
            if (!pxieInputChoice(key,mv,&c)) continue;
            for (unsigned tag=0;tag<(mv<=5000?16:4);++tag)
                for (unsigned n=0;n<=2;++n) source(cal,s,key|(tag<<24),n,0);
        }
        for (unsigned fault:{21u,22u}) source(cal,s,512,0,fault);
        for (unsigned fault=13;fault<=20;++fault)
            for (unsigned n=0;n<2;++n) source(cal,s,512,n,fault);
        for (unsigned fault=1;fault<=12;++fault)
            for (unsigned n=0;n<=2;++n) source(cal,s,512,n,fault);
    }
    std::puts("Shared input A: two events, partial and zero event stops, cancelled tickets, early edge and route faults passed");
}
