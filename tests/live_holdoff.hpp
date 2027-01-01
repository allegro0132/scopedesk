#pragma once

// Pairs on a repeating signal. The engine reports 13 from the end of the
// first record until the holdoff expires, and 14 for 1.8 us after each record.
static uint64_t ticks(uint64_t us) {return us*625/4;}
static std::vector<uint64_t> everyMS(uint64_t phase,unsigned n=40) {
    std::vector<uint64_t> v;
    for (unsigned i=0;i<n;++i) v.push_back(phase+i*156250ull);
    return v;
}
struct PairShape {
    unsigned tiles,quarter,permille,code;
    uint64_t pre() const {
        lr::Choice c{};
        c.tiles=tiles;c.quarter=quarter;c.permille=permille;
        return ((tiles==1 ? 3872:tiles*2048+32)+before(c))/8;
    }
    uint64_t post() const {
        const unsigned length=tiles==1 ? 3872:tiles*2048+32;
        return 3*length/8+9-pre();
    }
    uint64_t hold() const {return topaz::record::Holdoff{code}.ticks();}
    unsigned holdUS() const {return topaz::record::Holdoff{code}.us();}
    // The simulated bus spends 3 us on each look and 8 us on a second one.
    uint64_t lookUS(unsigned k,unsigned repeats) const {
        return (pre()*4+624)/625+3+(k<32 ? 1003*k:1003*32+5003*(k-32))+8*repeats;
    }
    uint64_t look(unsigned k,unsigned repeats) const {return ticks(lookUS(k,repeats));}
    // An edge whose record ends just before that look.
    uint64_t ending(unsigned k,unsigned repeats=0) const {return look(k,repeats)-post()-140;}
    PairSeen run(const AnalogCal &cal,const analog::Sweep &s,lr::Journal &book,const PairTrain &train,
                 PairLease *group=nullptr,bool release=true,std::ofstream *file=nullptr) const {
        return pairRun(cal,s,book,tiles,quarter,0,PairBus::train,file,0,group,release,code,permille,train);
    }
};

static void latchRules(const analog::passive::SlotOutcome<1> &one,const analog::passive::SlotOutcome<4> &four);
static void holdoffRules() {
    for (unsigned role:{0u,1u,2u}) for (unsigned code=0;code<=4;++code) for (unsigned divider:{1u,2500u}) {
        if (role && divider>1) continue;
        analog::passive::SlotOutcome<2> out;
        out.heldReference=out.parked=out.liveReference=true;
        out.wait.window=2;
        out.wait.holdoff={code};
        out.liveDepth={16,2,divider};
        auto &e=out.frontend.edge;
        if (role) e.io.code=pxieLiveBusKey(role,0,0,20);
        if (role==2) e.io.plan.source=PXIeFrontBackplane;
        const unsigned hold=code ? 1250u<<code:0;
        const auto tail=divider>1 ? 2*out.liveDepth.tailUS()+out.liveDepth.fillUS():0u;
        assert(out.spacingUS()==hold && out.quietStates(0)==0x68 && out.quietStates(1)==(hold ? 0x2068u:0x68u));
        // The other card waits for the listener, so its end stays where it was.
        assert(out.deadline()==(role==2 ? 3700000u:4000000u-tail-hold) && out.grace()==20000u+tail+hold);
        assert(out.deadline()+out.grace()<=4020000u);
        assert(out.relatchEligible()==(role!=2));
        e.control.seen=32;
        assert(out.relatchEligible());
        for (unsigned k=0;k<5;++k) {
            auto other=out;
            if (k==0) other.parked=false;
            if (k==1) other.heldReference=false;
            if (k==2) other.liveReference=false;
            if (k==3) other.wait.window=0;
            if (k==4) other.testBefore=1;
            assert(other.relatchEligible()==(k==4 && role==2));
            if (k<4) assert(!other.spacingUS());
        }
        if (role!=2) for (bool span:{false,true}) {
            auto other=out;
            (span ? other.traverse:other.incompleteTest)=true;
            assert(!other.relatchEligible());
        }
    }
    analog::passive::SlotOutcome<1> one;
    one.heldReference=one.parked=one.liveReference=true;
    one.wait.window=2;
    one.liveDepth={16,2};
    for (uint32_t io:{0u,uint32_t(pxieLiveIOWithBand(0,175)),uint32_t(pxieLiveBusKey(1,0,0,20))}) {
        one.frontend.edge.io.code=io;
        assert(one.relatchEligible() && !one.spacingUS() && one.deadline()==4000000 && one.grace()==20000);
    }
    analog::passive::SlotOutcome<4> four;
    four.heldReference=four.parked=four.liveReference=true;
    four.wait.window=2;
    four.wait.holdoff={2};
    assert(!four.relatchEligible() && !four.spacingUS());
    latchRules(one,four);
}
static void latchRules(const analog::passive::SlotOutcome<1> &one,const analog::passive::SlotOutcome<4> &four) {
    using Latch=analog::passive::ListenerLatch;
    // No other card depends on the look of a card without a bus role.
    for (unsigned role:{0u,1u,2u}) for (unsigned code:{0u,3u}) {
        analog::passive::SlotOutcome<2> out;
        out.heldReference=out.parked=out.liveReference=true;
        out.wait.window=2;
        out.wait.holdoff={code};
        out.liveDepth={16,2};
        if (role) out.frontend.edge.io.code=pxieLiveBusKey(role,0,0,20);
        const auto r=out.latchRules();
        assert(r.records==2 && r.spaced==bool(code) && r.live && r.local==!role && r.limitUS()==(role ? 1000u:100000u));
    }
    assert(one.latchRules().records==1 && !four.latchRules().spaced);
    for (uint32_t state=0;state<40;++state) {
        const bool known=state==3 || state==5 || state==6 || state==10;
        assert(Latch::between(state,false)==(state==14));
        assert(Latch::between(state,true)==(state>1 && state<17 && !known && state!=13));
        for (bool spaced:{false,true}) assert(Latch::settled(state,spaced)==(known || (spaced && state==13)));
    }
    // No more ends of a record than finished records, two others per slot.
    for (unsigned slots:{1u,2u}) for (uint32_t count=0;count<4;++count) for (uint32_t others=0;others<6;++others)
        for (uint64_t records:{0u,1u,2u}) for (bool live:{false,true}) {
            if (!count && !others) continue;
            const uint32_t passed=(count ? 1u<<14:0u)|(others ? 1u<<9:0u);
            const Latch latch{5,8,count,others,passed},blocked{13,8,count,others,passed};
            const bool good=count<=records && others<=(live ? 2*slots:0);
            const analog::passive::LatchRules plain{slots,false,live},spaced{slots,true,live};
            assert(latch.valid(true,records,plain)==good && !latch.valid(false,records,plain));
            assert(!blocked.valid(true,records,plain) && blocked.valid(true,records,spaced)==good);
            for (uint32_t wrong:{0u,1u<<14,1u<<9,1u<<9|1u<<14}) {
                const Latch other{5,8,count,others,wrong};
                assert(wrong==passed || !other.valid(true,records,plain));
            }
        }
    const Latch unset{},leftover{0,0,0,0,1u<<9};
    const analog::passive::LatchRules pair{2,false,true};
    assert(unset.valid(false,0) && unset.valid(true,2,pair) && !leftover.valid(true,2,pair));
    // A late look costs a lone card nothing. The other card is not kept waiting.
    struct Clock {
        uint64_t us=2000;
        uint64_t nowUS() const {return us;}
        void delayUS(unsigned u) {us+=u;}
    };
    for (bool local:{false,true}) for (unsigned cost:{12u,900u,996u,50000u,99994u,99996u}) for (unsigned looks:{1u,2u}) {
        Clock t;
        Latch latch;
        uint32_t state=9;
        unsigned reads=0;
        const bool ok=latch.resolve(state,true,1000,4000000,t,[&]() {
            t.us+=cost;
            state=++reads==looks ? 5:9;
            return true;
        },{2,false,true,local});
        const unsigned spent=looks*(cost+5);
        assert(ok==(spent<(local ? 100000u:1000u)) && latch.elapsedUS==(ok ? spent:0));
        const analog::passive::LatchRules rules{2,false,true,local};
        assert(latch.valid(true,0,rules)==ok);
    }
}

static void holdoffTests(const AnalogCal &cal,const analog::Sweep &s) {
    holdoffRules();
    // A late first edge can straddle the cutoff with either its tail or
    // the next segment's fill. Sample a real second edge immediately
    // after the fill, or leave that slot empty until the controller stops.
    for (unsigned code:{0u,4u}) for (unsigned quarter:{1u,2u,3u})
        for (bool inFill:{false,true}) for (bool full:{false,true}) {
            const PairShape q{16,quarter,0,code};
            analog::passive::SlotOutcome<2> out;
            out.heldReference=out.parked=out.liveReference=true;
            out.wait.window=2;out.wait.holdoff={code};
            out.liveDepth={16,quarter,2500};
            const auto cutoff=out.deadline();
            const auto firstUS=cutoff-(inFill ? out.liveDepth.tailUS()+30000:30000);
            const auto nextUS=firstUS+out.liveDepth.tailUS()+out.liveDepth.fillUS()+100;
            PairTrain train{{ticks(firstUS)},full ? 2u:1u};
            train.divider=2500;
            if (full) train.edges.push_back(ticks(nextUS));
            lr::Journal book{};
            PairLease lease;
            const auto end=q.run(cal,s,book,train,&lease,false);
            assert(end.doneUS>=cutoff && end.doneUS<4020000 && book.stopped.records==train.records &&
                   (end.states&(1u<<3)) && (end.states&(1u<<6)) && bool(book.lastReference)==full);
            train.edges={ticks(300000),ticks(620000)};
            train.records=2;
            const auto next=q.run(cal,s,book,train,&lease);
            assert(book.ordinal==2 && next.spacing==ticks(320000) && !lease.front.active);
        }
    std::puts("Live REF: 24 divided pair cutoff cases across tail and refill with subsequent rearm passed");
    // Last record completes on the count latch, or after the count
    // latch but before STOP reaches the engine. Reuse the same front,
    // journal and DMA lease on a subsequent pair in every case.
    unsigned closed=0;
    for (bool manual:{false,true}) for (unsigned code:{0u,4u})
        for (auto gap:{PairTrain::beforeCount,PairTrain::beforeStop})
        for (unsigned finished:{1u,2u}) for (unsigned tiles:{1u,16u}) {
            const PairShape q{tiles,2,0,code};
            lr::Journal book{};
            PairLease lease;
            PairTrain train{{},finished,manual ? 30000u:0u};
            if (finished==2) train.edges.push_back(ticks(5000));
            train.closing=gap;
            const auto closedAt=q.run(cal,s,book,train,&lease,false);
            assert(closedAt.doneUS>=(manual ? 30000u:4000000u-q.holdUS()) &&
                   book.ordinal==1 && book.stopped.records==finished && !book.lastReference);
            assert((book.stopped.raw==0)==(finished==2));
            const auto next=q.run(cal,s,book,{everyMS(90000)},&lease);
            assert(book.ordinal==2 && book.lastReference && next.spacing && !lease.front.active);
            ++closed;
        }
    // A divided 64k record can spend much longer in the post-trigger
    // tail than the old fixed STOP grace. Use the same lease afterwards.
    for (auto gap:{PairTrain::beforeCount,PairTrain::beforeStop})
        for (bool manual:{false,true}) {
            lr::Journal book{};
            PairLease lease;
            const PairShape q{16,2,0,4};
            PairTrain train{{ticks(650000)},2,manual ? 2000000u:0u};
            train.closing=gap;
            train.divider=2500;
            const auto closedAt=q.run(cal,s,book,train,&lease,false);
            const auto end=4000000u-q.holdUS()-(2*((q.post()-1)*16+1)+q.pre()*16);
            assert((manual ? closedAt.doneUS<2100000:closedAt.doneUS>=end && closedAt.doneUS<end+10000) &&
                   book.stopped.records==2 && !book.lastReference);
            train.edges.push_back(ticks(1830000));
            train.cancelUS=0;train.closing=PairTrain::normal;
            const auto next=q.run(cal,s,book,train,&lease);
            assert(book.ordinal==2 && next.spacing==ticks(1180000) && !lease.front.active);
            ++closed;
        }
    printf("Live REF STOP: %u pair races, late final and partial, manual and timeout, every rearm passed\n",closed);
    unsigned arms=0,waits=0,late=0,direct=0,brief=0,natural=0;
    const unsigned places[][2]={{4,0},{2,0},{4,900},{4,1000}};
    for (unsigned tiles:{1u,4u,16u}) for (const auto &p:places) for (unsigned code=0;code<=4;++code) {
        const PairShape q{tiles,p[0],p[1],code};
        lr::Journal book{};
        PairLease lease;
        for (uint64_t phase:{uint64_t(0),q.pre()-1,q.pre()+1,uint64_t(90000)}) {
            const PairTrain train{everyMS(phase)};
            const auto first=*std::lower_bound(train.edges.begin(),train.edges.end(),q.pre());
            const auto open=first+std::max(q.post()+PairTrain::gap+q.pre(),q.hold());
            const auto second=*std::lower_bound(train.edges.begin(),train.edges.end(),open);
            const auto seen=q.run(cal,s,book,train,&lease,phase==90000);
            assert(seen.spacing==second-first && seen.spacing>=q.hold());
            assert(bool(seen.states&0x2000)==bool(code) && !(seen.states&~0x2468u));
            ++arms;
        }
        assert(book.ordinal==4 && !lease.front.active);
        // Look exactly between the records: after the first, the second, or both.
        for (unsigned which:{1u,2u,3u}) {
            lr::Journal single{};
            const unsigned k=3+(q.holdUS()+999)/1000;
            const uint64_t one=q.ending(2)-(which&1 ? 0:20000),two=q.ending(k,which&1)-(which&2 ? 0:20000);
            const auto seen=q.run(cal,s,single,{{one,two}});
            assert(seen.latch.count==(which==3 ? 2u:1u) && seen.latch.elapsedUS==8 && seen.spacing==two-one);
            if (which&2) assert(seen.latch.after==10);
            // The shortest record refills before the second look.
            else if (q.pre()+140<ticks(8)) {assert(seen.latch.after==(code ? 13u:5u));direct+=code!=0;}
            else assert(seen.latch.after==3);
            ++late;
        }
        // Caught in a brief state between the known ones: on the first look, as
        // on v411, and around the end of the first record, before or after 14.
        for (unsigned where=0;where<4;++where) for (unsigned state:{2u,9u,12u,16u}) {
            lr::Journal single{};
            const unsigned k=where ? 2:0;
            const uint64_t at=q.look(k,0),step=ticks(8);
            PairTrain train{{q.ending(2)-(where>1 ? 0:20000),q.ending(2)+156250*(4+q.holdUS()/1000)}};
            if (where<2) train.passing={{at-60,120,state}};
            if (where==2) train.passing={{at+step-60,120,state}};
            if (where==3) train.passing={{at+step-60,2*step,state}};
            const auto seen=q.run(cal,s,single,train);
            const unsigned others=where==3 ? 2:1;
            assert(seen.latch.count==unsigned(where>1) && seen.latch.others==others);
            assert(seen.latch.passed==(1u<<state|(where>1 ? 1u<<14:0u)) && !(seen.states&~0x2468u));
            assert(seen.latch.elapsedUS==8*(seen.latch.count+others));
            ++brief;
        }
        // No fixed settle delay. A completed pair wins against STOP.
        // Otherwise the next safe wait closes the arm, even on a train.
        for (uint64_t at:{1u,700u,1400u,2600u,9000u,19000u}) {
            lr::Journal single{};
            PairTrain train{everyMS(90000)};
            train.cancelUS=at;
            train.pre=q.pre();train.post=q.post();train.hold=q.hold();
            for (unsigned k=0;k<30;++k) {
                const auto want=train.at(q.look(k,0));
                if (want.state==10) break;
                if (want.state==5 && q.lookUS(k,0)>=at) {train.records=want.records;break;}
            }
            const auto seen=q.run(cal,s,single,train);
            assert(seen.doneUS<23000+q.post()*4/625);
            if (train.records==2) assert(seen.spacing>=q.hold() && (seen.states&1u<<10));
            else assert(seen.states&1u<<5);
            ++natural;
        }
        // Looks take 54 to 108 us on the card. A signal with that period can
        // end both records exactly on two looks in a row.
        if (!code) for (unsigned slow:{46u,100u}) {
            const auto cycle=q.post()+PairTrain::gap+q.pre();
            if (ticks(slow+8)<cycle) continue;
            PairTrain train{{q.ending(2),q.ending(2)+ticks(slow+8)}};
            train.slowUS=slow;
            lr::Journal single{};
            const auto seen=q.run(cal,s,single,train);
            assert(seen.latch.count==2 && !seen.latch.others && seen.latch.after==10 && seen.latch.elapsedUS==2*(slow+8));
            ++brief;
        }
        if (!code) {
            // The second record ends just before the last look of all.
            unsigned k=32;
            while (q.lookUS(k,0)<4000000) ++k;
            lr::Journal last{};
            const auto seen=q.run(cal,s,last,{{ticks(3000),q.ending(k)}});
            assert(seen.latch.count==1 && seen.latch.after==10 && seen.doneUS>=4000000 && seen.doneUS<4005020);
            continue;
        }
        // STOP during the holdoff takes effect at the next state 5.
        lr::Journal stops{};
        PairTrain stopped{{ticks(3000)},1,4000};
        auto seen=q.run(cal,s,stops,stopped);
        assert(seen.states&0x2000 && seen.doneUS>=3000+q.holdUS() && seen.doneUS<3000+q.holdUS()+1100);
        // A later edge crosses into the slower polling interval.
        const auto inside=q.lookUS(36,0)-1000;
        seen=q.run(cal,s,stops,{{ticks(inside)},1,inside+500});
        assert(seen.states&0x2000);
        assert(seen.doneUS>=inside+q.holdUS() && seen.doneUS<inside+q.holdUS()+6000);
        // The holdoff crosses the end of the window. Nothing follows, or the
        // second edge arrives between the last two looks.
        const unsigned end=4000000-q.holdUS();
        const uint64_t edge=ticks(end-100);
        seen=q.run(cal,s,stops,{{edge},1});
        assert(seen.states&0x2000 && seen.doneUS>=end-100+q.holdUS() && seen.doneUS<4010000);
        seen=q.run(cal,s,stops,{{edge,edge+std::max(q.hold(),q.post()+PairTrain::gap+q.pre())+10}});
        assert(seen.states&0x2000 && seen.spacing>=q.hold() && seen.doneUS<4010000);
        seen=q.run(cal,s,stops,{{},0});
        assert(!(seen.states&0x2000) && seen.doneUS>=end && seen.doneUS<end+6000);
        assert(stops.ordinal==5);
        waits+=5;
        // An engine that never leaves the holdoff is stopped soon after it.
        lr::Journal broken{};
        seen=q.run(cal,s,broken,{{ticks(3000)},1,0,PairTrain::stuck});
        assert(seen.doneUS>3000+q.holdUS() && seen.doneUS<3000+q.holdUS()+7000 && !broken.ordinal);
    }
    lr::Journal broken{};
    const PairShape plain{1,2,0,0};
    for (auto fault:{PairTrain::unasked,PairTrain::lingers,PairTrain::repeats}) {
        const auto seen=plain.run(cal,s,broken,{{ticks(3000)},1,0,fault});
        assert(!broken.ordinal && seen.latch.count==(fault==PairTrain::unasked ? 0u:2u) && !seen.latch.others);
        // Unasked, the first look at it is the last one.
        if (fault==PairTrain::unasked) assert(seen.doneUS<4000);
    }
    // A foreign state that does not pass is a fault within a few looks, and
    // one that says the engine is not armed is a fault at once.
    for (unsigned code:{0u,2u}) for (unsigned state:{0u,1u,2u,4u,7u,8u,9u,11u,12u,15u,16u,17u,31u}) {
        PairTrain train{{ticks(3000)},0,0,PairTrain::stays};
        train.foreign=state;
        const auto seen=PairShape{1,2,0,code}.run(cal,s,broken,train);
        const bool known=state>1 && state<17;
        assert(!broken.ordinal && !seen.polls && !seen.latch.count && seen.latch.others==(known ? 4u:0u) && seen.doneUS<100);
    }
    assert(direct);
    std::printf("Live REF pair on a 1 kHz signal: %u arms, %u late looks (%u straight into the holdoff), "
                "%u in other brief states, %u stops and expiries inside a holdoff, %u stops on a live signal, broken engines rejected\n",
                arms,late,direct,brief,waits,natural);
}

// One file entry per length for the Swift decoder: a hit, a hit after two
// late looks, STOP inside the holdoff, and a holdoff across the deadline.
static void holdoffFixture(const AnalogCal &cal,const analog::Sweep &s,std::ofstream &file) {
    for (unsigned tiles:{1u,4u,16u}) {
        const PairShape q{tiles,4,900,2};
        lr::Journal book{};
        q.run(cal,s,book,{everyMS(90000)},nullptr,true,&file);
        q.run(cal,s,book,{{q.ending(2),q.ending(8,1)}},nullptr,true,&file);
        q.run(cal,s,book,{{ticks(3000)},1,4000},nullptr,true,&file);
        q.run(cal,s,book,{{ticks(3994900)},1},nullptr,true,&file);
        assert(book.ordinal==4);
    }
    // A real v17 expiry before the former cutoff. The first REF arrives
    // at 3.69 s. The second slot either waits or catches the next edge.
    const PairShape q{16,2,0,0};
    lr::Journal book{};
    PairTrain train{{ticks(3690000)},1};
    train.divider=2500;
    const auto half=q.run(cal,s,book,train,nullptr,true,&file);
    assert(half.doneUS>3880000 && half.doneUS<3900000 && book.stopped.records==1);
    train.edges.push_back(ticks(3887000));
    train.records=2;
    const auto pair=q.run(cal,s,book,train,nullptr,true,&file);
    assert(pair.spacing==ticks(197000) && book.ordinal==2);
}
