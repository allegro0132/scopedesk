#include "cross_event_bus.hpp"

unsigned trials=0,boardOps=0,engineOps=0;
template<bool Tx>
bool exercise(unsigned path=0,unsigned channel=0,unsigned special=0,unsigned lost=0,unsigned gone=0) {
    ++trials;
    CrossBus<Tx> d;
    auto &p=d.board;
    if (Tx) d.time=p.time=1022654;
    p.fault=path; d.fault=channel; d.scenario=special;
    p.gone=lost;d.gone=gone;
    auto notify=[&] {
        assert(!Tx && p.arm && !p.notices && d.cmd==2 && d.enabled && !d.grants);
        ++p.notices;
        return path!=13;
    };
    cross::Evidence e;
    cross::Burst<Tx,CrossBus<Tx>,CrossBus<Tx>> b(&d,7,d,e,&p.available);
    cross::EventTransfer<Tx,CrossBus<Tx>,CrossBus<Tx>,decltype(notify)> f(b,notify);
    cross::Barrier barrier{&d.page};
    if (special>=6) f.barrier=&barrier;
    f.run(true,d,Tx ? 1003106u : 0u);
    const auto n=p.io+p.writes+d.io+d.writes;
    f.run(true,d);
    assert(n==p.io+p.writes+d.io+d.writes && d.grants<=1 && p.armed<=1 && !d.cmd);
    assert(!d.startedOnce || d.stoppedOnce || f.bus.flags&retained);
    if (!Tx) assert(!p.txWrites && !p.pulses);
    if ((special>=1 && special<=3) || special>=7) assert(!d.startedOnce);
    if (special>=6) {
        assert(!Tx && d.parked>=10 && p.armed==1 && !d.installed && !p.arm && d.completed==3);
        if (special==6) assert(e.barrierOpen && e.barrierConfirmed>=e.barrierOpen+2000 &&
                               e.masterStart>=e.barrierConfirmed && e.barrierPolls==11);
        else assert(!e.masterRequested && !e.barrierConfirmed);
    }
    cross::Index index{};
    const bool good=e.ready && cross::routed(f,&index);
    if (!path && !channel && (!special || special==6) && !lost && !gone) {
        if (!good) fprintf(stderr,"Stage %u, control %u, error %u, %u/%x, link %u/%u flags %x events %u stage %x io %x ctrl %x\n",e.stage,e.control.flags,unsigned(e.control.error),p.io,p.reg(0x201a0),unsigned(f.bus.fault),unsigned(f.bus.failedAt),f.bus.flags,f.changed,f.flags,f.bus.errorAt,e.control.errorAt);
        assert(good && e.valid() && d.grants==1 && d.starts==1 && d.completed==3 && d.confirmations==2 &&
               f.bus.writes==75 && f.statusAtCompletion==0xc03 && f.left==24 && !f.recordReady() &&
               index.slots[0].seek==95991808 && index.slots[1].seek==89591808);
        uint32_t positions[2]{};
        assert(!cross::waveformPositions(e,f,!Tx,positions));
        assert(cross::waveformPositions(e,f,Tx,positions)==(Tx || special==6));
        if (Tx || special==6) {
            assert(positions[0]==95991808 && positions[1]==89591808);
            auto changed=e;
            changed.slots[1].raw=1570002*64;
            assert(!cross::waveformPositions(changed,f,Tx,positions));
            changed=e; changed.masterReleased=e.masterStart-1;
            assert(!cross::waveformPositions(changed,f,Tx,positions));
            changed=e; changed.barrierPolls=Tx ? 12 : 0;
            assert(!cross::waveformPositions(changed,f,Tx,positions));
        }
        boardOps=p.io;engineOps=d.io;
        uint64_t data[7][16]{};
        e.path(data[0]); e.control.meta(data[1]); e.control.trace(data[2]); e.timestamps(data[3]);
        data[1][1]=topaz::dma::pair(e.control.flags,e.ready);
        data[2][6]=topaz::dma::pair(PXIeRecordPoints,PXIeCrossStride);
        data[2][7]=PXIeCrossDivisor;
        f.meta(data[4]); f.details(data[5]); f.trace(data[6]);
        for (auto &row:data)
            for (unsigned i=0;i<16;++i) printf("%llu%s",(unsigned long long)row[i],i==15?"\n":" ");
    }
    return good;
}
template<bool Tx>
void suite() {
    assert(exercise<Tx>());
    for (unsigned i=1;i<=5;++i) assert(!exercise<Tx>(0,0,i));
    for (unsigned i=1;i<=13;++i) if ((!Tx && (i<=2 || i>=5)) || (Tx && i!=13))
        assert(!exercise<Tx>(i));
    for (unsigned i=1;i<=17;++i) if (i!=8 && i!=14 && i!=15 && i!=17)
        assert(!exercise<Tx>(0,i));
    for (unsigned i=1;i<=boardOps;++i) assert(!exercise<Tx>(0,0,0,i));
    for (unsigned i=1;i<=engineOps;++i) assert(!exercise<Tx>(0,0,0,0,i));
}
int main() {
    suite<false>();
    suite<true>();
    assert(exercise<false>(0,0,6));
    for(unsigned i=7;i<=10;++i) assert(!exercise<false>(0,0,i));
    printf("Cross DMA: %u cases, no master before both records or during output\n",trials);
}

