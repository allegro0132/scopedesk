#include "manual_bus.hpp"
#include "band_fixture.hpp"
#include <memory>
#include <cstdio>

static unsigned runs,ops,engine;
static void trial(unsigned key,unsigned issue=0,unsigned lost=0,unsigned linkLost=0,
                  unsigned late=0,unsigned shortened=0,unsigned span=2000,unsigned mhz=20) {
    ++runs;
    const auto table=withBands(tableFixture());
    const auto sweep=frontCheck(table,span,mhz);
    auto ptr=std::make_unique<ManualBus>(span,mhz);
    auto &chip=*ptr;
    chip.issue=issue; chip.board.gone=lost; chip.gone=linkLost;
    chip.returnKey=key; chip.delayBefore=late; chip.shortReturn=shortened;
    manual::Report report{};
    manual::Transfer tx(&chip,7,chip,&chip.board.available,report);
    tx.run(&table,&sweep,key,chip);
    auto &e=report.edge;
    auto &c=e.control;
    uint64_t v[manual::words]{};
    const auto total=chip.io+chip.board.io+chip.serial.sent+chip.writes+chip.board.writes;
    tx.run(&table,&sweep,key,chip);
    assert(total==chip.io+chip.board.io+chip.serial.sent+chip.writes+chip.board.writes);
    assert(!chip.cmd && !chip.board.txWrites && chip.board.armed<=1 && chip.board.pulses<=2 && chip.masters<=1);
    if (issue || lost || linkLost || late || shortened || span!=2000 || mhz!=20 || !manual::returnKey(key)) {
        assert(!report.ok() && !report.encode(v,456));
        if (late || shortened || span!=2000 || mhz!=20) assert(!chip.masters);
        return;
    }
    if (!report.ok()) std::fprintf(stderr,"stage %u error %u polls %u seen %x commands %u serial %u atArm %u wait %u latency %u completed %u master %u link %u changed %u observed %u raw %llu\n",
        e.stage,unsigned(c.error),c.polls,c.seen,e.commands,e.serialWrites,report.serialAtArm,e.waitUS,report.change.latency,
        report.doneUS,chip.masters,unsigned(report.timing.bus.fault),chip.changed,unsigned(report.timing.observed),(unsigned long long)c.raw);
    assert(report.ok() && report.encode(v,456));
    assert(!report.encode(nullptr,456) && !report.encode(v,0));
    assert(report.request()==key && uint32_t(v[2])==key && ((v[9]>>32)&255)==0x24 && report.routeChecks==2);
    const auto &x=report.change;
    assert(x.key==key && x.latency && (v[9]>>40)==x.latency);
    assert(chip.serial.selectors==4 && chip.serial.source==0x80 && chip.board.armed==1 && chip.changed==2 &&
           chip.masters==1 && chip.grants==1 && chip.idle==4 && chip.board.pulses==2);
    assert(c.elapsed>=e.waitUS+report.doneUS-PXIeReturnSettleUS);
    for (unsigned i=0;i<2;++i) assert(!chip.serial.cap[i] && chip.serial.codes[i]==32768);
    ops=chip.board.io;
    engine=chip.io;
    for (unsigned invalid:{0u,unsigned(PXIeReturnLatchUS+1)}) {
        auto broken=report; broken.change.latency=invalid;
        assert(!broken.ok());
    }
}
int main() {
    assert(!manual::matches(PXIeReturnA,2000,false,true));
    assert(!manual::matches(PXIeReturnA,2000,true,true));
    assert(!manual::matches(PXIeReturnB,2000,true,false));
    assert(!manual::matches(PXIeReturnB,1000,false,true));
    assert(!manual::matches(uint64_t(PXIeReturnA)+(1ull<<32),2000,true,false));
    for (unsigned k:{PXIeReturnA,PXIeReturnB}) {
        assert(manual::matches(k,2000,k==PXIeReturnA,k==PXIeReturnB));
        trial(k);
        for (auto span:{1000u,5000u,10000u}) trial(k,0,0,0,0,0,span);
        for (auto band:{175u,300u}) trial(k,0,0,0,0,0,2000,band);
        for (unsigned fault=1;fault<=14;++fault) trial(k,fault);
        trial(k,0,0,0,501);
        trial(k,0,0,0,0,1);
        trial(k,0,0,0,0,2);
        for (unsigned i=1;i<=ops;++i) trial(k,0,i);
        for (unsigned i=1;i<=engine;++i) trial(k,0,0,i);
    }
    std::printf("Return step: %u tests, pulse before one bias change, time, routing and cleanup passed\n",runs);
}
