#include "trim_bus.hpp"

int main(int argc,char **argv) {
    auto cal=withCaps(fixture(),0,0x72a8,0x4193);
    auto base=std::make_unique<Chip>();
    auto good=exercise(*base,cal,true);
    assert(good.readbacks==60 && base->delayed==1 && base->selected==0 && base->active==4 &&
           base->writes==254 && base->queries==60 && base->serialReads==314);
    for (unsigned i=0;i<4;++i) {
        assert(good.before[i].offset==512 && good.before[i].phase==514 && good.before[i].gain==513);
        assert(good.after[i].offset==480+i && good.after[i].gain==500+i && good.after[i].phase==520+i);
    }
    if (argc==2) {
        uint64_t words[16]{};
        good.encode(words,0x123);
        std::ofstream file(argv[1],std::ios::binary);
        file.write((const char*)words,sizeof words);
        file.write((const char*)cal.image,sizeof cal.image);
        assert(file.good());
    }
    // Verify the signed host's post-trim paired preflight. A redundant
    // stamp query here caused v106 to exit before the first joint ticket.
    for (auto n : {PXIeTopazQuery,PXIeCalibrationQuery,PXIeTrimQuery,PXIeAnalogQuery,
                   PXIeAnalogPage,PXIeJointBegin,PXIeJointPage,PXIeJointCommit,
                   PXIeJointBurstBegin,PXIeJointBurstPage,PXIeJointBurstCommit,
                   PXIeJointFourBegin,PXIeJointFourPage,PXIeJointFourCommit,
                   PXIeJointEightBegin,PXIeJointEightPage,PXIeJointEightCommit,
                   PXIeJointSixteenBegin,PXIeJointSixteenPage,PXIeJointSixteenCommit,
                   PXIeJointInputEightBegin,PXIeJointInputEightPage,PXIeJointInputEightCommit,
                   PXIeJointInputSixteenBegin,PXIeJointInputSixteenPage,PXIeJointInputSixteenCommit})
        assert(permitsTrim(&good,n));
    for (auto n : {PXIeStampQuery,PXIeStampDetails,PXIeStampTrace,PXIeStampStart})
        assert(!permitsTrim(&good,n));
    TrimProof failure{};
    for (unsigned mask=0;mask<8;++mask) {
        const bool full=mask&1,joint=mask&2,rolling=mask&4;
        assert(permitsTrimMapping(nullptr,full,joint,rolling));
        assert(permitsTrimMapping(&good,full,joint,rolling)==(mask==1 || mask==2 || mask==4));
        assert(!permitsTrimMapping(&failure,full,joint,rolling));
    }
    assert(permitsTrim(&good,PXIeRingCommit) && permitsTrim(&good,PXIeRingDuoEight));
    for (uint32_t n=0;n<0x60000;++n) {
        const bool cache=n==PXIeTopazQuery || n==PXIeTrimQuery || n==PXIeCalibrationQuery ||
            (n>=PXIeCalibrationFirst && n<PXIeCalibrationFirst+PXIeCalibrationPages);
        const bool route=
#ifdef PXIE_FLEET
            n==PXIeMultiRecord ||
            n==PXIeLiveRef || n==PXIeLiveRefSelfTest || n==PXIeClockInput || n==PXIeBoardTemperature || n==PXIePanelOutput || n==PXIeADCTone || n==PXIeADCMap ||
            n==PXIeADCToneBurst || n==PXIeADCTonePage || n==PXIeLivePhase || n==PXIeSyncPulse ||
#endif
            n==PXIeTopazRecheck || n==PXIeSenseStart || n==PXIeSenseQuery ||
            (n>=PXIeComparatorBegin && n<=PXIeComparatorStop) ||
            n==PXIeGateBegin || n==PXIeGateQuery || n==PXIeGateSamples || n==PXIeGateStop || n==PXIeGateTimes ||
            (n>=PXIeAnalogStart && n<=PXIeEdgeEventTrace) ||
            (n>=PXIeFullBegin && n<=PXIeFullCommit) ||
            (n>=PXIeInputBegin && n<=PXIeInputQuery) ||
            (n>=PXIeManualBegin && n<=PXIeManualQuery) ||
            (n>=PXIeRollingCH0D12 && n<=PXIeRollingCH0D9) ||
            (n>=PXIeRollingCH1D12 && n<=PXIeRollingCH1D9) ||
            (n>=PXIeRollingCH0 && n<PXIeRollingCH0+17) ||
            (n>=PXIeRollingCH1 && n<PXIeRollingCH1+17) ||
            n==PXIeClockAlign || n==PXIeRolling4 || n==PXIeRolling20 || n==PXIeRolling80 || n==PXIeRolling125 ||
            n==PXIeRolling200 || n==PXIeRolling400 || n==PXIeRolling500 || n==PXIeRolling667 ||
            n==PXIeRolling556 || n==PXIeRolling625 ||
            n==PXIeRolling250 || n==PXIeRolling278 || n==PXIeRolling526 || n==PXIeRolling588 ||
            n==PXIeRolling263 || n==PXIeRolling270 || n==PXIeRolling370 ||
            n==PXIeRollingPair250 || n==PXIeRollingPair278 || n==PXIeRollingPair263 || n==PXIeRollingPair270 ||
            n==PXIeRollingPair4 || n==PXIeRollingPair20 || n==PXIeRollingPair80 || n==PXIeRollingPair200 ||
            (n>=PXIeRingFour && n<=PXIeRingTwelve) ||
            n==PXIeRingDuoSixteen || n==PXIeRingDuoForty || n==PXIeRingDuoSixty ||
            n==PXIeRingDuo120 || n==PXIeRingDuo300 ||
            n==PXIeRingTwenty || n==PXIeRing150 || n==PXIeRingDuoTwenty || n==PXIeRingDuo150 ||
            n==PXIeRingThree || n==PXIeRingEighteen || n==PXIeRingFortyFive || n==PXIeRing180 || n==PXIeRing900 || (n>=PXIeRingClockFive && n<=PXIeRingClockFifteen) ||
            n==PXIeRingDuoFortyFive || n==PXIeRingDuo180 || n==PXIeRingDuo900 || n==PXIeRingDuoStartTwenty || n==PXIeRingStepForty || n==PXIeRingWaitForty || n==PXIeRingWaitTwenty ||
            n==PXIeRingDuoGateTwenty || n==PXIeRingDuoStepTwenty || n==PXIeRingDoubleOne ||
            n==PXIeRingBulk80 || n==PXIeRingBulk100 || n==PXIeRingBulk125 || n==PXIeRingBulk200 ||
            n==PXIeRingTurn80 || n==PXIeRingTurn100 || n==PXIeRingTurn125 || n==PXIeRingTurn200 ||
            n==PXIeRingLarge250 || n==PXIeRingLarge333 || n==PXIeRingLarge400 || n==PXIeRingLarge500 ||
            n==PXIeRingEight200 || n==PXIeRingEight400 || n==PXIeRingEight500 || n==PXIeRingEight667 ||
            n==PXIeRingDuoStart150 || n==PXIeRingDuoStart900 ||
            n==PXIeRingDuoGate150 || n==PXIeRingDuoGate900 ||
            n==PXIeRingDuoFour || n==PXIeRingDuoTen || n==PXIeRingDuoThirty ||
            (n>=PXIeJointBegin && n<=PXIeJointSixteenCommit) ||
            (n>=PXIeJointInputEightBegin && n<=PXIeJointInputSixteenCommit) ||
            (n>=PXIeEdgeWaveBank && n<PXIeEdgeWaveBank+PXIeShotStride);
        assert(permitsTrim(nullptr,n) && permitsTrim(&good,n)==(cache || route) && permitsTrim(&failure,n)==cache);
    }
    for (unsigned i=1;i<=4;++i) {
        auto bus=std::make_unique<Chip>();
        bus->selected=i;
        for (auto &l:bus->chip) l.trimmer=4+i;
        assert(exercise(*bus,cal,true).selected==i && bus->selected==i);
        bus=std::make_unique<Chip>();
        bus->stuck=i;
        const auto f=exercise(*bus,cal);
        assert(f.stage==3 && f.adjustment.fault==TrimSession::Fault::busy && f.adjustment.committed==(1u<<(i-1))-1);
    }
    for (unsigned i=1;i<=base->access;++i) {
        auto bus=std::make_unique<Chip>();
        bus->lostAt=i;
        exercise(*bus,cal);
        assert(bus->dropped && !bus->cmd);
    }
    for (unsigned i=1;i<=base->serialReads;++i) {
        auto bus=std::make_unique<Chip>();
        bus->stall=i;
        exercise(*bus,cal);
        assert(!bus->cmd);
    }
    for (unsigned i=1;i<=base->queries;++i) {
        auto bus=std::make_unique<Chip>();
        bus->invalid=i;
        exercise(*bus,cal);
        assert(bus->queries==i);
        // Successful read but different post-adjustment active register.
        if (i>=38 && i<=60) {
            bus=std::make_unique<Chip>();
            bus->mismatch=i;
            exercise(*bus,cal);
        }
    }
    for (unsigned i=0;i<13;++i) {
        auto bus=std::make_unique<Chip>();
        auto input=cal;
        switch(i) {
        case 0: bus->id=0x418; break;
        case 1: bus->control=0x1184; break;
        case 2: bus->selected=5; break;
        case 3: bus->corruptAfter=true; break;
        case 4: bus->chip[2].gain=1024; break;
        case 5: bus->configFault=1; break;
        case 6: bus->configFault=2; break;
        case 7: bus->offlineOnSleep=1; break;
        case 8: bus->faultSleep=1; break;
        case 9: bus->slow=24; break;
        case 10: input.image[18048]^=1; break;
        case 11: input=fixture(1023); break;
        case 12: input=tableFixture(); break;
        }
        auto p=exercise(*bus,input);
        if (i>=10) assert(!bus->cfg && !bus->access);
        if (i==9) assert(p.adjustment.fault==TrimSession::Fault::clock);
        if (i==3) assert(p.stage==4 && !p.afterMask);
    }
    printf("ADC readback: four cores, %u lost reads, %u ready stalls, %u invalid replies, busy, stale and restore failures passed\n",
           base->access,base->serialReads,base->queries);
}
