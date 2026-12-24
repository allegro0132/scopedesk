#include "passive_bus.hpp"
#include "band_fixture.hpp"
#include <cstdio>

static unsigned attempts=0;
static passive::Outcome trial(const AnalogCal &cal,const analog::Sweep &sweep,PassiveEvents &d,unsigned key,Status expected,uint64_t liveStop=0) {
    ++attempts;
    passive::Outcome report{};
    report.frontend.edge.control.handoff={liveStop,0,false};
    passive::Transfer op(&d,7,d,&d.board.available,report);
    op.run(&cal,&sweep,key,d);
    auto &r=report.frontend.edge.control;
    auto &p=report.timing;
    auto &b=p.bus;
    if (report.status!=expected) {
        std::fprintf(stderr,"case %u lostAt %u gone %u blocked %u scenario %u fault %u\n",
                      attempts,d.board.lostAt,d.gone,d.board.blocked,d.scenario,d.fault);
        std::fprintf(stderr,"got %u expected %u incoming %u issue %u, rec %u state %u flags %x stage %u status %x RAW %llu %llu; link %u:%u %x %u %u 0x%x count %llu. times %u %u %u safe %u\n",
            unsigned(report.status),unsigned(expected),d.incoming,d.issue,unsigned(r.error),r.state,r.flags,report.frontend.edge.stage,r.status,
            (unsigned long long)r.raw,(unsigned long long)r.afterRaw,unsigned(b.fault),unsigned(b.failedAt),b.flags,b.prepared,b.completed,b.errorAt,
            (unsigned long long)b.count,report.armUS,report.doneUS,r.elapsed,op.safeExit);
    }
    assert(report.status==expected && !d.cmd && d.board.armed<=1 && !d.board.steps && !d.board.pulses);
    if (expected==Status::expired) assert(!d.masterStarts && !d.grants && report.expired && report.noTransfer());
    if (expected==Status::recorded) assert(d.masterStarts==1 && d.grants==1 && report.received());
    const auto before=d.io+d.writes+d.board.access;
    op.run(&cal,&sweep,key,d);
    assert(d.io+d.writes+d.board.access==before);
    return report;
}
static void checkTerminations() {
    auto cal=terminatedBands(withBands(tableFixture()));
    auto sweep=frontCheck(cal,1000,20);
    unsigned bad=0;
    for (unsigned input:{0u,1u}) for (unsigned term:{1u,2u,3u}) for (unsigned count:{0u,1u,2u}) {
        const unsigned key=512+input+(term<<26)+((input+1)<<24);
        const bool full=count==2;
        const auto reads=full ? 5u:4u;
        for (unsigned index=0;index<=reads;++index) {
            for (unsigned bits:{1u,2u,3u,0x100u,0x400u,0x800u,0x10000u}) {
                PassiveEvents d(1000,key);
                d.incoming=count;
                d.board.badRead=index;
                d.board.xorBits=bits;
                auto r=trial(cal,sweep,d,key,index ? Status::failed:full ? Status::recorded:Status::expired);
                uint64_t v[passive::words]{};
                if (!index) {
                    assert(r.encode(v,456) && d.board.statusReads==reads && (v[5]>>32)==(0x0c030c03u^term));
                    const auto status=full ? uint32_t(v[63]):uint32_t(v[12]);
                    assert(status==(0xc03u^term));
                    r.releasedStatus^=1;
                    assert(!r.encode(v,456) && !r.renewable());
                    break;
                }
                ++bad;
                assert(!r.encode(v,456) && !r.renewable() && d.board.statusReads>=index);
                if (index==1) assert(!d.board.armed);
                if (!full || index<=3) assert(!d.masterStarts && !d.grants);
                if (index==reads) assert(!r.frontend.edge.returned);
            }
        }
    }
    assert(bad==546);
    std::printf("Loaded analog receiver: two inputs, 18 outcomes, %u status faults rejected\n",bad);
}
int main(int argc,char **argv) {
    checkTerminations();
    {
        auto cal=tableFixture();
        auto sweep=frontCheck(cal,1000,20);
        constexpr uint64_t stop=(1ull<<34)+PXIeBulkWindowBytes;
        for (unsigned idle:{0x40402u,0x402u}) for (unsigned count:{0u,1u,2u}) {
            PassiveEvents card(1000,9);
            card.afterLive(stop,idle);
            card.incoming=count;
            trial(cal,sweep,card,9,count==2 ? Status::recorded:Status::expired,stop);
        }
        for (bool live:{false,true}) {
            PassiveEvents card(1000,9);
            card.afterLive(live ? stop:0,live ? 0x403:0x402);
            auto result=trial(cal,sweep,card,9,Status::failed,card.liveCursor);
            assert(result.timing.bus.snapshotIssues==4 && !card.masterStarts && !card.board.armed);
        }
        PassiveEvents stale(1000,9);
        stale.afterLive(uint32_t(stop));
        trial(cal,sweep,stale,9,Status::failed,stop);
        assert(!stale.masterStarts && !stale.board.armed);
    }
    assert(argc==1 || argc==2);
    auto cal=tableFixture();
    auto sweep=frontCheck(cal,10000);
    for (unsigned i:{0,1,2}) {
        PassiveEvents b(10000,9);
        b.incoming=i;
        auto result=trial(cal,sweep,b,9,i==2?Status::recorded:Status::expired);
        assert(!result.timing.drainError && b.board.ready && b.io && !b.gone && !b.board.gone);
        if (i==1) continue;
        const auto test=[&](auto configure) {
            PassiveEvents e(10000,9);
            e.incoming=i;
            configure(e);
            trial(cal,sweep,e,9,Status::failed);
            if (!i) assert(!e.grants && !e.masterStarts);
        };
        for (unsigned j=1;j<=14;++j) {
            if ((!i && (j==6 || (j>=9 && j<=12) || j==14)) || (i && j==8)) continue;
            test([&](auto &e){ e.issue=j; });
        }
        for (unsigned j=1;j<=b.board.ready;++j) test([&](auto &e){ e.board.blocked=j; });
        for (unsigned j=1;j<=b.board.access;++j) test([&](auto &e){ e.board.lostAt=j; });
        for (unsigned j=1;j<=b.io;++j) test([&](auto &e){ e.gone=j; });
        for (unsigned j=1;j<=(i?8u:1u);++j) test([&](auto &e){ e.scenario=j; });
    }
    std::ofstream output;
    if (argc==2) output.open(argv[1],std::ios::binary);
    const auto emit=[&](const auto &t) {
        if (argc==2) output.write(reinterpret_cast<const char *>(&t),sizeof t);
    };
    uint64_t meta[16]{};
    cal.elapsed=7011;
    cal.encode(meta,456);
    emit(meta);emit(cal.image);
    for (unsigned mv:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
        auto s=frontCheck(cal,mv);
        s.encode(meta,456);
        emit(meta);
        for (auto &f:s.frame) emit(f.raw);
        for (unsigned id=0;id<PXIeSenseGridCount;++id) {
            const auto k=pxieSenseGridKey(id);
            if (((k<=32 ? 20+10*((k-1)/8):20+(k-256)/8)*mv)%200) {
                PXIeSenseChoice invalid{};
                assert(!pxieSenseChoice(k,mv,&invalid));
                continue;
            }
            PassiveEvents bus(mv,k);
            bus.wrapped=k%2;
            bus.late=bus.wrapped ? 46+k%20:0;
            auto result=trial(cal,s,bus,k,Status::recorded);
            uint64_t v[passive::words]{};
            assert(result.encode(v,456) && v[2]==pair(k,s.profile.key()));
            emit(v);
            PassiveEvents quiet(mv,k);
            quiet.incoming=k%2;
            result=trial(cal,s,quiet,k,Status::expired);
            assert(result.encode(v,456) && (v[0]>>32)==PXIeInputExpired && v[2]==pair(k,s.profile.key()));
            for (unsigned i=16;i<passive::words;++i) assert(!v[i]);
        }
    }
    if (argc==2) assert(output.good());
    std::printf("Passive analog: %u timestamp and cleanup trials verified\n",attempts);
}
