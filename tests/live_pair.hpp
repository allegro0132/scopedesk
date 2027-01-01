#pragma once

// The engine of a pair on its own 6.4 ns clock. States: 3 fill, 13 holdoff,
// 5 wait, 6 tail, and 14 for the 280 ticks between STOP and the next START.
struct PairTrain {
    std::vector<uint64_t> edges;      // ticks after ARM, in order
    unsigned records=2;               // finished when the driver stops looking
    uint64_t cancelUS=0;              // after ARM
    enum Fault {none,stuck,unasked,lingers,repeats,stays} fault=none;
    struct Span {uint64_t from,ticks;unsigned state;};
    std::vector<Span> passing{};      // brief states between these, in ticks after ARM
    unsigned slowUS=0;                // extra time of each repeated look
    unsigned foreign=9;               // the state of an engine that stays there
    uint64_t pre=0,post=0,hold=0;
    enum Closing { normal, beforeCount, beforeStop } closing=normal;
    unsigned divider=1;
    static constexpr uint64_t gap=280;
    struct View {unsigned state=3,records=0;uint64_t start[2]{},reference[2]{};};
    View at(uint64_t t) const {
        auto v=steady(t);
        for (const auto &p:passing) if (t>=p.from && t<p.from+p.ticks) v.state=p.state;
        return v;
    }
    View steady(uint64_t t) const {
        View v;
        for (unsigned i=0;i<2;++i) {
            const auto ready=v.start[i]+pre,open=i ? std::max(ready,v.reference[0]+hold):ready;
            if (t<ready) {v.state=3;return v;}
            if (t<open || (i && fault==stuck)) {v.state=13;return v;}
            const auto edge=std::lower_bound(edges.begin(),edges.end(),open);
            if (edge==edges.end() || t<*edge) {v.state=5;return v;}
            v.reference[i]=*edge;
            if (t<*edge+post) {v.state=6;return v;}
            v.records=i+1;
            if (t<*edge+post+gap) {v.state=14;return v;}
            if (!i) v.start[1]=*edge+post+gap;
        }
        v.state=10;
        return v;
    }
};
struct PairSeen {uint32_t states=0,doneUS=0,polls=0;uint64_t spacing=0;analog::passive::ListenerLatch latch{};};

// Two physical 256 MiB slots, one event grant and no waveform grant before
// the second stop. The fixture owns every status, counter and tick value.
struct PairBus : SegmentsBus<2> {
    using Base=SegmentsBus<2>;
    enum Mode { early, split, empty, partial, cancel, train, bench, incomplete };
    Mode mode;
    PairTrain engine{};
    uint64_t armedAt=0,looked=0;   // ARM, and the last look after it
    unsigned odd=0;
    bool crossed=false;
    PairTrain::View now() const {return engine.at((time-armedAt)*625/4);}
    unsigned moves=0, middle=0,offset=0;
    uint64_t baselineRaw=0, waited=0;
    PXIeLiveRefControl stop{};
    bool warm=false;
    PairBus(const analog::Sweep &s,lr::Choice c,Mode m,PairTrain run={}):Base(s,c.key),mode(m),engine(std::move(run)) {
        window=2;
        board.expectedHoldoffTicks=topaz::record::Holdoff{c.holdoff}.ticks();
        const unsigned length=c.tiles==1 ? 3872:c.tiles*2048+32;
        board.clockPair=c.divider>1;
        board.referenceDivider=c.divider;
        board.expectedPre=(length+before(c))/8*c.divider;
        board.expectedPost=((2*length-before(c))/8+8)*c.divider+1;
        middle=s.profile.bias[board.channel][analog::center];
        offset=s.profile.bias[board.channel][board.rising?analog::down:analog::up];
        incoming=m==train ? engine.records:m==empty ? 0:m==early || m==split || m==bench ? 2:1;
        engine.pre=board.expectedPre;
        engine.post=board.expectedPost;
        engine.hold=engine.fault==PairTrain::unasked ? 390625:board.expectedHoldoffTicks;
    }
    void delayUS(unsigned us) {
        if (mode==train && board.arm && odd && us==5) {
            assert(cmd==2 && !grants && !masterStarts);
            board.time=time+=us+engine.slowUS;
            return;
        }
        const bool fill=board.arm && !looked && us==(board.expectedPre*4+624)/625;
        if (board.arm && (fill || us<54 || us==PXIeLiveRefQuickUS || us==PXIeLiveRefSteadyUS)) {
            assert(cmd==2 && !grants && !masterStarts);
            if (fill || us<54) assert(us && us*625>=board.expectedPre*4 && (us-1)*625<board.expectedPre*4);
            else {
                ++pauses;
                assert(us==(pauses<=PXIeLiveRefQuickPolls?PXIeLiveRefQuickUS:PXIeLiveRefSteadyUS));
                waited+=us;
                if (mode==cancel && pauses==4) PXIeLiveRefCancel(&stop);
            }
            time+=us;
            board.time=time;
            if (engine.cancelUS && time-armedAt>=engine.cancelUS) PXIeLiveRefCancel(&stop);
            return;
        }
        Base::delayUS(us);
    }
    void MemoryRead32(unsigned bar,unsigned a,uint32_t *v) {
        Base::MemoryRead32(bar,a,v);
        if (!board.armed && previous && a==0x210a0) *v=uint32_t(baselineRaw>>32);
        // A first-ever partial pair still has a real STOP count, even
        // though there has never been a published REF timestamp.
        if (!board.armed && previous && !priorPair && a==0x210a4) *v=priorRecords;
        if (mode==train && board.arm && a==0x201a0) {
            const auto v0=now();
            looked=time-armedAt;
            board.records=v0.records;
            *v=v0.state;
            // Broken engines: 14 outlasts the second look, or returns too often.
            const bool again=engine.fault==PairTrain::lingers ? true:engine.fault==PairTrain::repeats && !odd;
            if (again && v0.state==5) *v=14;
            if (engine.fault==PairTrain::stays) *v=engine.foreign;
            odd=analog::passive::ListenerLatch::between(*v,true);
        } else if (board.arm && a==0x201a0) {
            if (mode==early && !pauses && damage!=16) {
                // Both writers finish before the latch is read.
                time+=(board.expectedPre>2000 ? 200:50)+(damage==23 ? 0:board.expectedHoldoffTicks*4/625);
                board.time=time;
            }
            board.records=mode>=bench ? moves/2:mode==early ? 2:mode==split ?
                (pauses>=40 ? 2u:unsigned(pauses>=27)):unsigned(pauses>=3 && incoming);
            *v=board.records==2 ? 10:mode<bench && mode!=empty && pauses==2 ? 6:5;
        }
        if (board.armed && board.records<2 && (a==0x2109c || a==0x210a0)) {
            const uint64_t raw=mode==train ? ((time-armedAt)*625/4/board.referenceDivider+1)*64:mode>=bench ? (moves==3 ? (damage==17 ? 900000000:640000000):
                moves==2 && mode==bench ? 310000000:moves%2 ? 320000000:24000000):
                (waited+1)*10000;
            *v=a==0x2109c ? uint32_t(raw+(board.arm?0:64)):uint32_t(raw>>32);
        }
    }
    void MemoryWrite32(unsigned bar,unsigned a,uint32_t v) {
        if (warm && a==0x20e0c && v!=0x200020 && !board.sourceSet) {
            assert(!board.arm && cmd==2 && v==(board.rising?0x20002cu:0x20002eu));
            board.sourceSet=true;
            return;
        }
        if (board.arm && (a==0x20e54 || a==0x20e5c || a==0x20e60)) {
            assert(mode>=bench && cmd==2 && !grants && !masterStarts);
            if (a==0x20e54 && v==0x065a1701) {
                assert(moves<2*incoming && board.records==moves/2 && (board.low>>16)==0x18+board.channel);
                assert((board.low&65535u)==(moves%2 ? middle:offset));
                board.records=++moves/2;
                return;
            }
            return EdgeBus::MemoryWrite32(bar,a,v);
        }
        // Two distinct register windows. Let the real simulated writer
        // see the last edge and finish its tail while the CPU is between
        // the latches, without replacing the state read by observe().
        if (mode==train && board.arm && looked && !crossed &&
            ((engine.closing==PairTrain::beforeCount && a==0x21098 && v==1) ||
             (engine.closing==PairTrain::beforeStop && a==0x20184 && v==0x24))) {
            assert(now().state==5 && now().records+1==engine.records);
            engine.edges.push_back((time-armedAt)*625/4+1);
            board.time=time+=(engine.post*4+624)/625+4;
            board.records=now().records;
            assert(board.records==engine.records && !grants && !masterStarts && cmd==2);
            crossed=true;
        }
        const bool idle=!board.arm;
        Base::MemoryWrite32(bar,a,v);
        if (idle && board.arm) armedAt=time;
        if (a!=0x26810 || v!=Flow::limit || (damage && damage!=24)) return;
        assert(incoming==2 && board.records==2 && (mode!=bench || moves==4));
        auto start=topaz::dma::readLE64(data[0])&((1ull<<61)-1);
        // A complete pair on the first latch, two independent wrap
        // witnesses, or two delayed steps while the master stays off.
        uint64_t words[10]{};
        const auto base=start;
        const auto seen=now();
        for (unsigned i=0;i<2;++i) {
            if (mode==train) start=base+seen.start[i];
            const auto dt=mode==train ? seen.reference[i]-seen.start[i]:mode==early ? (i && board.expectedHoldoffTicks ?
                board.expectedHoldoffTicks-board.expectedPost-20-unsigned(damage==24):board.expectedPre+3):
                mode==split ? span/64:i ? 10400000u:5500000u;
            const auto ref=start+dt;
            auto row=words+5*i;
            row[0]=2ull<<61|start;
            row[1]=3ull<<61|ref;
            row[2]=7ull<<61|ref;
            row[3]=5ull<<61|((ref+3)<<12)|0xab;
            row[4]=4ull<<61|((dt+board.expectedPost)/board.referenceDivider);
            start=ref+board.expectedPost+20;
        }
        if (board.channel) {
            std::swap(words[4],words[5]);
            std::swap(words[6],words[8]);
        }
        for (unsigned i=0;i<10;++i) pxie::putLE64(data[0]+8*i,words[i]);
    }
};

struct PairLease {
    analog::sense::HeldFront front{};
    std::unique_ptr<PairBus> control;
    Sequence seq;
};
static PairSeen pairRun(const AnalogCal &cal,const analog::Sweep &s,lr::Journal &book,unsigned tiles,
                    unsigned quarter,unsigned channel,PairBus::Mode mode,std::ofstream *file=nullptr,
                    unsigned damage=0,PairLease *group=nullptr,bool release=true,unsigned holdoff=0,
                    unsigned permille=0,const PairTrain &train={}) {
    const bool test=mode>=PairBus::bench,half=mode==PairBus::incomplete;
    const auto key=pxieInputSetpoint(1000,channel?16:-16,channel,!channel,PXIeStampAPI);
    const auto pos=PXIeLiveRefPosition(PXIeLiveRefBatch(book.ordinal+1,key,tiles,test),quarter);
    auto request=PXIeLiveRefHoldoff(pos,half,holdoff);
    assert(!PXIeLiveRefHoldoff(pos,half,5) && !PXIeLiveRefHoldoff(pos,half,UINT32_MAX));
    if (!holdoff) assert(request==PXIeLiveRefPair(pos,half));
    lr::Choice choice{};
    const uint64_t route=uint64_t(PXIeLiveRefRate(train.divider,quarter,permille))<<32;
    assert(!book.select(request,!test,choice,route) && book.select(request,test,choice,route));
    assert(choice.permille==permille && choice.incomplete==half && choice.dual && choice.quarter==quarter && choice.batch && choice.holdoff==holdoff);
    auto run=std::make_unique<lr::Series<2>>();
    assert(!std::make_unique<lr::Sweep>()->start(book,0,choice) && run->start(book,0,choice));
    PairLease local;
    auto &session=group?*group:local;
    auto &seq=session.seq;
    auto &front=session.front;
    auto &d=seq.reset(session.control,s,choice,mode,train);
    if (front.active) {
        d.warm=true;
        d.board.sourceCommands=4;
        d.board.thresholdCount=2;
        for (unsigned k=0;k<2;++k) d.board.cap[k]=s.profile.cap[k];
    }
    const bool cleared=book.pending && book.stopped.partialPair() && quarter!=3;
    if (book.pending) {
        d.previous=true;
        d.baselineRaw=book.stopped.raw;
        d.progress=uint32_t(d.baselineRaw);
        d.resumePair(book.lastReference,2);
        d.priorRecords=cleared ? 0:unsigned(book.stopped.records);
        d.priorBytes=book.pairStamp?80:40;
    }
    if (damage<30) d.damage=damage;
    const auto previous=seq.objects.reads();
    const bool good=seq.objects.arm(run->result.timing.bus,seq.held,[&](){return new Pinned{&d};},
        [&](auto &backend){run->acquire(&d,7,d,&d.board.available,&cal,&s,backend,&d.stop,&front);},
        [&](){return run->check(book);});
    assert(!seq.held && !d.cmd && !d.board.pulses && d.board.armed<=1);
    PairSeen summary{run->result.frontend.edge.control.seen,run->result.doneUS,
                     run->result.frontend.edge.control.polls,0,run->result.latch};
    if (train.fault) {
        const auto &r=run->result.frontend.edge.control;
        assert(!good && !d.grants && !d.masterStarts && !seq.objects.reads() && !front.active);
        assert(r.error==topaz::record::Error::state && r.state==(train.fault<PairTrain::lingers ? 13u:train.fault==PairTrain::stays ? train.foreign:14u));
        summary.doneUS=uint32_t(d.looked);
        return summary;
    }
    if (damage && damage<30) {
        if (damage==23) assert(!d.grants && !d.masterStarts);
        if (damage==24) assert(d.grants==1 && d.masterStarts==1);
        assert(!good && !seq.objects.reads());
        return summary;
    }
    const auto &q=run->result;
    const auto &e=q.frontend.edge;
    const auto &r=e.control;
    if (!good) {
        fprintf(stderr,"pair mode %u arm %u error %u reg %x state %u flags %x count %llu moves %u "
            "ready %u time %u front %u proof %d restore %d event %u writes %u stage %u/%u\n",
            mode,choice.ordinal,unsigned(r.error),r.errorAt,r.state,r.flags,(unsigned long long)r.records,
            d.moves,q.readyDelay,q.doneUS,e.waitUS,q.serialProof(),q.restored(),unsigned(q.timing.bus.fault),
            e.serialWrites,run->stage,e.stage);
        assert(good);
    }
    assert(d.crossed==(train.closing!=PairTrain::normal));
    assert(d.moves==(test?2*d.incoming:0) &&
           q.cancelled==(mode==PairBus::cancel || (train.cancelUS && (train.records<2 || d.crossed))));
    const bool hit=d.incoming==2 && !d.crossed;
    const bool late=d.crossed && (train.closing==PairTrain::beforeStop || d.incoming==2);
    assert(q.lateStop()==late);
    if (d.crossed) {
        assert(q.expired && r.state==5 && r.finalState==1 && !r.emitted && !q.timing.observed);
        assert(r.records==d.incoming-unsigned(train.closing==PairTrain::beforeStop));
        assert(q.sealedUS>=q.doneUS && q.sealedUS<=r.elapsed);
        // Preserve strict failure for impossible transitions and a changed input.
        for (unsigned defect=0;defect<6;++defect) {
            auto bad=q;
            auto &c=bad.frontend.edge.control;
            if (defect==0) c.afterRecords=3;
            if (defect==1) c.afterRecords=0,c.records=1;
            if (defect==2) c.afterRaw|=1;
            if (defect==3) c.status|=0x100;
            if (defect==4) c.state=6;
            if (defect==5) c.raw|=1;
            assert(!bad.noTransfer());
        }
    }
    assert(run->hit()==hit && d.masterStarts==unsigned(hit) && d.grants==unsigned(hit));
    if (mode==PairBus::early) assert(r.polls==1 && !q.wait.fitsElapsed(2,q.doneUS));
    if (!hit) assert(!q.timing.observed && !r.emitted && q.noTransfer() && r.afterRecords==d.incoming);
    auto page=std::make_unique<lr::Page>();
    memset(page->contents,0x5a,sizeof page->contents);
    // DMA timing, bus witnesses and the trailer have their own publishers.
    // Guard all three independently of the array object holding the samples.
    memset(&page->trace,0xa3,sizeof page->trace);
    memset(&page->bus,0xa4,sizeof page->bus);
    memset(&page->trailer,0xa5,sizeof page->trailer);
    uint64_t reply[16]{};
    const bool read=run->read([&](auto &w) {
        using W=std::remove_reference_t<decltype(w)>;
        assert(hit && w.liveSeek() && w.slot<2);
        if (damage==30 && w.slot==1 && W::limit!=lr::fast::shortSize) return false;
        auto &data=seq.reset(W::limit==lr::fast::shortSize?seq.shortWindow:seq.focus);
        data.slot=w.slot;data.extent=W::extent;data.verifyBulkHead=W::bulkWindow;
        data.center=run->index.at(w.slot)->referenceGroup();
        data.second=channel;data.initial=data.payloadBytes=W::limit;
        data.stride=W::slotSpan;data.seek=w.seek;
        data.corrupt=(damage==31 && w.slot==1)?177:0;
        if (w.resuming) data.reg(0x24800)=0x402;
        Sequence::Access access{data,seq.held};
        return seq.objects.read(w,access) && !seq.held;
    });
    if (damage) {
        assert(!read && !run->finish(book,456,*page,reply) && !reply[0]);
        return summary;
    }
    assert(read && run->finish(book,456,*page,reply) && book.stopped.fromPair);
    assert((run->header[25]>>32==6)==cleared);
    assert(book.stopped.raw==r.afterRaw && book.stopped.records==r.afterRecords &&
           run->header[13]==r.afterRaw && uint32_t(run->header[30])==r.afterRecords);
    if (d.crossed) {
        assert(!hit && run->header[29]==r.raw);
        assert(run->header[22]==(late ? topaz::dma::pair(q.sealedUS,PXIeLiveRefStopTag|r.records):0));
    }
    if (cleared) assert(run->header[24]==d.baselineRaw && !(run->header[25]&0xffffffffu));
    const unsigned groups=hit?tiles*lr::tile:0;
    constexpr auto capacity=sizeof page->contents / sizeof page->contents[0];
    assert(PXIeLiveRefPairWords+2*groups<=capacity);
    for (unsigned i=PXIeLiveRefPairWords+2*groups;i<capacity;++i)
        assert(!page->contents[i]);
    auto guard=[](const auto &field,unsigned char expected) {
        for (unsigned i=0;i<sizeof field;++i)
            assert(reinterpret_cast<const unsigned char *>(&field)[i]==expected);
    };
    guard(page->trace,0xa3);
    guard(page->bus,0xa4);
    guard(page->trailer,0xa5);
    const unsigned per=mode==PairBus::split?4:hit?2:0;
    if (hit) summary.spacing=run->index.at(1)->reference-run->index.at(0)->reference;
    assert(seq.objects.reads()==previous+2*per && reply[3]==topaz::dma::pair(groups,2*per));
    assert(run->header[37]==topaz::dma::pair(per,per) && !memcmp(page.get(),run->header,sizeof run->header));
    auto *data=page->contents+PXIeLiveRefPairWords;
    for (unsigned j=0;j<2;++j) for (unsigned i=0;i<groups;++i)
        assert(data[j*groups+i]==PassiveWave::sample(channel,!channel,j,int(i)-int(before(choice)),true));
    if (file) {
        file->write(reinterpret_cast<const char *>(page.get()),(PXIeLiveRefPairWords+2*groups)*8);
        assert(*file);
    }
    assert(front.active && q.reused==d.warm);
    if (d.warm) {
        assert(e.commands==3*d.moves && e.serialWrites==7*d.moves && e.waitUS==30000*d.moves);
        assert(seq.objects.reuse()==seq.turn-3);
    }
    if (release) {
        seq.objects.endLease();
        assert(front.release(&d,7,d,&d.board.available));
    }
    return summary;
}

static void pairTests(const AnalogCal &cal,const analog::Sweep &s,lr::Journal &book,std::ofstream *file) {
    for (uint64_t raw:{64ull,1654128896ull,40009229376ull}) {
        topaz::record::Handoff half{raw,1,false,true,true},roll{raw,1,true,false,false,true};
        for (auto stop:{half,roll}) {
            assert(stop.partialPair() && stop.matches(raw,0) && stop.matches(raw,1) && stop.matches(0,0));
            assert(!stop.matches(0,1) && !stop.matches(raw,2) && !stop.matches(raw+8,0) &&
                   !stop.matches(raw^(1ull<<32),0) && !stop.matches(raw+64,1));
        }
        topaz::record::Handoff other{raw,1,true};
        assert(!other.matches(raw,0));
        half.fromPair=false;assert(!half.matches(raw,0));
        roll.records=2;assert(!roll.matches(raw,0) && !roll.matches(0,0));
    }
    lr::Choice c{1,pxieInputSetpoint(1000,16,1,0,PXIeStampAPI),4,false,true,true,false,2,true};
    assert(c.valid() && !PXIeLiveRefPair(c.token(),0) && !PXIeLiveRefPair(c.baseToken(),0));
    c.incomplete=true;assert(!c.valid());c.incomplete=false;
    c.quarter=0;assert(!c.valid());c.quarter=2;
    c.tiles=16;assert(c.valid());c.tiles=8;assert(!c.valid());c.tiles=1;
    c.batch=false;assert(!c.valid());
    for (unsigned tiles:{1u,4u,16u}) for (unsigned quarter:{1u,2u,3u}) {
        for (auto mode:{PairBus::early,PairBus::split,PairBus::empty,PairBus::partial,
                        PairBus::cancel,PairBus::incomplete,PairBus::bench})
            pairRun(cal,s,book,tiles,quarter,quarter%2,mode,file,0,nullptr,true,
                    mode==PairBus::bench || mode==PairBus::incomplete ? quarter:tiles>=4 && quarter==3 ? 4:0);
    }
    for (unsigned code=1;code<=4;++code) for (unsigned tiles:{1u,4u,16u}) for (unsigned quarter:{1u,2u,3u}) {
        lr::Journal test;
        auto plain=PXIeLiveRefPosition(PXIeLiveRefBatch(1,c.key,tiles,0),quarter);
        lr::Choice x{};
        assert(!test.select(PXIeLiveRefHoldoff(plain,0,code)|(3ull<<56),false,x));
        for (unsigned bad:{23u,24u,0u}) {
            pairRun(cal,s,test,tiles,quarter,quarter%2,PairBus::early,nullptr,bad,nullptr,true,code);
            assert(test.ordinal==unsigned(!bad));
        }
        pairRun(cal,s,test,tiles,quarter,quarter%2,PairBus::partial,nullptr,0,nullptr,true,code);
        pairRun(cal,s,test,tiles,quarter,quarter%2,PairBus::bench,nullptr,0,nullptr,true,code);
    }
    for (unsigned tiles:{1u,4u,16u}) for (unsigned at:{0u,1u,333u,999u,1000u}) {
        lr::Journal test;
        for (auto mode:{PairBus::early,PairBus::split,PairBus::partial,PairBus::empty})
            pairRun(cal,s,test,tiles,4,at&1,mode,nullptr,0,nullptr,true,at==999 ? 2:0,at);
        assert(test.ordinal==4);
    }
    puts("Live REF pair: 60 arms at five free positions passed");
    puts("Live REF holdoff: 36 minimum gaps, 72 early completion and one-tick violations, 36 partial and 36 full re-arms passed");
    for (unsigned bad:{8u,9u,10u,11u,12u,13u,14u,15u,17u,30u,31u}) {
        auto copy=book;
        pairRun(cal,s,copy,4,2,1,PairBus::bench,nullptr,bad);
        assert(copy.ordinal==book.ordinal);
    }
    auto copy=book;
    pairRun(cal,s,copy,4,2,1,PairBus::early,nullptr,16);
    assert(copy.ordinal==book.ordinal);
    for (unsigned tiles:{1u,4u,16u}) {
        PairLease passive,bench;
        for (auto mode:{PairBus::split,PairBus::partial,PairBus::empty,PairBus::early,PairBus::cancel})
            pairRun(cal,s,copy,tiles,2,1,mode,nullptr,0,&passive,mode==PairBus::cancel);
        for (unsigned j=0;j<4;++j)
            pairRun(cal,s,copy,tiles,2,1,PairBus::bench,nullptr,0,&bench,j==3);
        assert(!passive.front.active && !bench.front.active);
    }
    topaz::dma::EventBatch<1> after{};
    after.deferred=after.liveHandoff=true;
    assert(!after.deferredBaseline(80));
    after.livePairStamp=true;
    for (unsigned i=41;i<=96;++i) assert(after.deferredBaseline(i)==(i==80));
    puts("Live REF pair: 90 arms, 9 layouts, two independent wraps, partial STOP, reuse and 12 faults passed");
}
