#include "events_bus.hpp"
int main() {
    {
        constexpr unsigned div=PXIeRecordDivisor;
        constexpr uint64_t start=200000000, ref=start+128*div+31;
        uint64_t tags[8]={0,0,start,ref,div==1?298u:265u,(ref+2)<<12,0,ref};
        if constexpr (PXIeEventHasTDC) {
        for (unsigned i=0;i<=4095;i++) {
            tags[5]=((ref+2)<<12)|i;
            assert(RecordEvents::coversWindow(tags));
        }
        for (unsigned i: {2u,3u,4u,5u}) {
            const auto old=tags[i];
            for (auto bad: {uint64_t(0),uint64_t(1),uint64_t(-1)}) {
                tags[i]=bad;
                assert(!RecordEvents::coversWindow(tags));
            }
            tags[i]=old;
        }
        for (unsigned high: {0u,1u,2u,3u,4u,128*div-1}) {
            tags[5]=(ref+high)<<12;
            assert(RecordEvents::coversWindow(tags));
        }
        } else {
            assert(!RecordEvents::coversWindow(tags));
            tags[5]=0;
            assert(RecordEvents::coversWindow(tags));
            const uint64_t waits[][4]={{4776148867,4776167859,288,1408},{4776185142,4776205391,298,2048}};
            for (const auto &slot:waits) {
                uint64_t raw[8]={0,0,slot[0],slot[1],slot[2],0,0,slot[1]};
                uint32_t seek=UINT32_MAX;
                assert(RecordEvents::coversWindow(raw,&seek) && seek==slot[3]);
                raw[5]=1;
                assert(!RecordEvents::coversWindow(raw));
            }
        }
        if constexpr (PXIeRecordWaitReference) {
            uint32_t aligned=0;
            tags[2]=start-12500;
            tags[4]+=125;
            assert(RecordEvents::coversWindow(tags,&aligned) && aligned==6400);
            tags[4]=1;
            assert(!RecordEvents::coversWindow(tags,&aligned));
            tags[4]=UINT64_MAX;
            assert(!RecordEvents::coversWindow(tags,&aligned));
            tags[4]=265;
            tags[2]=1;
            assert(!RecordEvents::coversWindow(tags,&aligned));
            tags[2]=start;
        }
        tags[5]=(ref-1)<<12;
        assert(!RecordEvents::coversWindow(tags));
        tags[5]=(ref+128*div)<<12;
        assert(!RecordEvents::coversWindow(tags));
    }
    EventsBus bus;
    auto example=bus.run();
    printf("Events: %u reads, %u writes, flags %u, mask %#x, polls %u\n",
           bus.io,bus.writes,example.flags,example.tags,example.polls);
    assert(example.ok() && !example.pairPresent());
    unsigned tests=1;
    const auto event=[](unsigned tag,unsigned counter) {return (uint64_t(tag)<<61)|counter;};
    if constexpr (PXIeEventHasTDC) {
    uint64_t words[]={event(2,1),event(3,12),event(7,12),event(5,777),
        event(2,20),event(4,20),event(3,32),event(5,888),event(7,32),event(4,20)};
    assert(RecordEvents::completeRecords(words,10));
    assert(!RecordEvents::completeRecords(words,9) && !RecordEvents::completeRecords(nullptr,10));
    for (auto &word:words) {
        const auto original=word;
        for (unsigned tag=0;tag<=7;++tag) {
            word=event(tag,unsigned(original));
            assert(RecordEvents::completeRecords(words,10)==(tag==original>>61)); ++tests;
        }
        word=event(original>>61,0);
        assert(!RecordEvents::completeRecords(words,10));
        word=original;
    }
    for (unsigned n:{1,11,12,32,33}) {
        words[4]=event(2,n);
        assert(!RecordEvents::completeRecords(words,10)); ++tests;
    }
    } else {
        uint64_t words[]={event(2,1),event(3,12),event(7,12),event(4,20),
                          event(2,20),event(3,32),event(7,32),event(4,20)};
        assert(RecordEvents::completeRecords(words,8));
        assert(!RecordEvents::completeRecords(words,7) && !RecordEvents::completeRecords(nullptr,8));
        for (auto &word:words) {
            const auto original=word;
            for (unsigned tag=0;tag<=7;++tag) {
                word=event(tag,unsigned(original));
                assert(RecordEvents::completeRecords(words,8)==(tag==original>>61)); ++tests;
            }
            word=event(original>>61,0);
            assert(!RecordEvents::completeRecords(words,8));
            word=original;
        }
        for (unsigned n:{1,11,12,32,33}) {
            words[4]=event(2,n);
            assert(!RecordEvents::completeRecords(words,8)); ++tests;
        }
    }
    for (unsigned n=1;n<=11;++n) {
        EventsBus b; b.num=n; b.noEcho=true; b.reg(0x26904)=0x2000;
        assert(b.run().ok() && !b.routes); ++tests;
    }
    for (unsigned i=1;i<=17;++i) {
        EventsBus b; b.fault=i;
        auto e=b.run();
        assert(e.ok()==(i==8 || i==17)); ++tests;
    }
    for (unsigned i=1;i<=bus.io;++i) {
        EventsBus b; b.gone=i; assert(!b.run().ok()); ++tests;
        EventsBus c; c.offline=i; (void)c.run(); ++tests;
    }
    for (unsigned i=1;i<=bus.writes;++i) {
        EventsBus b; b.lost=i; (void)b.run(); ++tests;
    }
    for (unsigned i=1;i<=9;++i) {
        EventsBus b; b.fail=i; assert(!b.run().ok()); ++tests;
    }
    for (unsigned i=1;i<=3;++i) {
        EventsBus b; b.corrupt=i; assert(!b.run().ok()); ++tests;
    }
    for (unsigned a:{0x20184,0x2024c,0x26904,0x26818,0x26810,0x21030}) {
        EventsBus b; b.reg(a)=8; assert(!b.run().ok() && !b.startedOnce); ++tests;
    }
    printf("Record events: %u scenarios, 88 B grant, no retrigger\n",tests);
}
