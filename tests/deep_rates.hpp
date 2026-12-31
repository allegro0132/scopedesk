#pragma once

// A deep record at a divided rate, simulated in time instead of a scripted
// list of polls. The FPGA clock may drift against the Mac, sleeps overrun,
// and the host can ask for STOP or stop beating at any moment.
struct SlowBus:RefBus {
    static constexpr uint64_t never=UINT64_MAX;
    const lr::Choice choice;
    uint64_t lead,trail;
    uint64_t armedAt=0,stoppedAt=0;
    // Microseconds after ARM on the Mac clock. The trigger is ignored
    // while the pretrigger half is still filling, as on the card.
    uint64_t triggerUS=never,cancelUS=never,stallUS=never,unplugUS=never;
    int ppm=0;
    unsigned overrun=0,rests=0,naps=0,longest=0,seenStates=0;
    uint64_t lastBeat=0;
    PXIeRecordRingControl host{};
    uint64_t status[48]{};
    uint64_t lastStatus=0;
    SlowBus(const analog::Sweep &s,const lr::Choice &c):RefBus(s,c),choice(c),
        lead(uint64_t(before(c)/8)*c.divider),trail(uint64_t(c.residentGroups/8)*c.divider-lead) {
        longMode=9;
        observedFill=true;
    }
    uint64_t ticks(uint64_t us) const {return us*625/4*uint64_t(1000000+ppm)/1000000;}
    uint64_t reference() const {
        if (triggerUS==never) return never;
        const auto t=ticks(triggerUS);
        return t<lead ? lead:t;
    }
    uint64_t passed() const {return ticks((stoppedAt ? stoppedAt:time)-armedAt);}
    uint32_t state() const {
        const auto t=passed(),ref=reference();
        return t<lead ? 3:t<ref ? 5:t<ref+trail ? 6:10;
    }
    void delayUS(unsigned us) {
        if (!board.arm || board.records) return RefBus::delayUS(us);
        if (!armedAt) armedAt=time;
        // Never a long blind sleep, and no credit while waiting.
        assert(us && (us<=8000 || (choice.divider==1 && us<=214747)) && cmd==2 && !grants && !masterStarts);
        ++(us==PXIeDeepPollUS || us==PXIeLiveRefQuickUS ? naps:rests);
        time+=us+(overrun ? (time*7919)%overrun:0);
        board.time=time;
        const auto at=time-armedAt;
        if (at>longest) longest=unsigned(at);
        if (at>=cancelUS) PXIeLiveRefCancel(&stop);
        if (at>=unplugUS) board.available=0;
        if (at<stallUS && time-lastBeat>=40000) {lastBeat=time;PXIeRecordRingBeat(&host);}
        if (const auto s=PXIeDeepReported(status)) {
            // The display value only moves forward in time and by phase.
            const auto phase=unsigned(s>>60);
            assert(phase==3 || phase==5 || phase==6 || phase==10);
            assert(uint32_t(s)>=uint32_t(lastStatus) && phase>=(lastStatus>>60));
            assert((s>>32&0xfffffff)*1000<=uint32_t(s) && uint32_t(s)<=at);
            seenStates|=1u<<phase;
            lastStatus=s;
        }
    }
    void MemoryWrite32(unsigned bar,unsigned a,uint32_t v) {
        const bool before=board.arm;
        // The scripted train assumes a short pretrigger. Its times are
        // replaced below by those of this simulation.
        const auto pre=board.expectedPre;
        if (a==0x26810) board.expectedPre=160000;
        RefBus::MemoryWrite32(bar,a,v);
        board.expectedPre=pre;
        if (!before && board.arm) armedAt=time;
        if (before && !board.arm) stoppedAt=time;
        if (a!=0x26810 || v!=Flow::limit) return;
        const uint64_t dt=reference();
        const uint64_t ref=(topaz::dma::readLE64(data[0])&((1ull<<61)-1))+dt;
        pxie::putLE64(data[0]+8,3ull<<61|ref);
        pxie::putLE64(data[0]+16,7ull<<61|ref);
        pxie::putLE64(data[0]+24,5ull<<61|((ref+3)<<12)|0xab);
        pxie::putLE64(data[0]+32,4ull<<61|((dt+trail)/choice.divider+1));
    }
    void MemoryRead32(unsigned bar,unsigned a,uint32_t *v) {
        RefBus::MemoryRead32(bar,a,v);
        if (*v==UINT32_MAX || !board.armed) return;
        if (a==0x201a0 && board.arm) {
            *v=state();
            board.records=*v==10;
            incoming=*v==10;
        }
        if (!board.records && (a==0x2109c || a==0x210a0)) {
            // One 64-byte block per tick before division.
            const uint64_t cursor=passed()/choice.divider*64;
            *v=uint32_t(a==0x2109c ? cursor:cursor>>32);
        }
    }
};

struct SlowRun {
    std::unique_ptr<lr::Sweep> sweep=std::make_unique<lr::Sweep>();
    std::unique_ptr<SlowBus> bus;
    std::unique_ptr<lr::Page> page=std::make_unique<lr::Page>();
    bool ok=false;
    SlowRun(const AnalogCal &cal,const analog::Sweep &s,lr::Journal &book,const lr::Choice &c,
            uint64_t trigger,uint64_t cancel=SlowBus::never,uint64_t stall=SlowBus::never,
            int ppm=0,unsigned overrun=0,uint64_t unplug=SlowBus::never) {
        assert(sweep->start(book,0,c) && sweep->choice.resident && sweep->choice.divider==c.divider);
        bus=std::make_unique<SlowBus>(s,c);
        auto &b=*bus;
        b.triggerUS=trigger;b.cancelUS=cancel;b.stallUS=stall;b.unplugUS=unplug;
        b.ppm=ppm;b.overrun=overrun;
        if (book.pending) {
            b.previous=true;
            b.baselineRaw=book.stopped.raw;
            b.progress=uint32_t(book.stopped.raw);
            b.afterLive(book.stopped.raw,0x40402);
            if (book.lastReference) {b.resumePair(book.lastReference,2);b.priorRecords=1;}
        }
        analog::sense::HeldFront front{};
        const bool paced=c.divider>1;
        sweep->acquire(&b,7,b,&b.board.available,&cal,nullptr,b,&b.stop,&front,nullptr,
                       paced ? &b.host:nullptr,paced ? b.status:nullptr);
        if (unplug!=SlowBus::never) return;
        assert(b.board.armed==1 && !b.cmd && !b.board.pulses && !b.board.arm);
        ok=sweep->check(book);
        if (!ok) return;
        uint64_t reply[16]{};
        assert(sweep->seal() && sweep->finish(book,456,*page,reply) && book.pending);
        assert(front.active && front.release(&b,7,b,&b.board.available) && !front.active && !b.cmd);
        assert(uint32_t(sweep->header[23])==c.divider && !page->contents[PXIeDeepProgressWord]);
    }
    const auto &result() const {return sweep->result;}
    unsigned polls() const {return sweep->result.frontend.edge.control.polls;}
};

static void deepRateTests(const AnalogCal &cal,const analog::Sweep &s) {
    namespace deep=topaz::analog::deep;
    lr::Choice c{1,pxieInputSetpoint(1000,16,0,1,PXIeStampAPI),4,false,true,true,false,2};
    c.resident=true;
    constexpr unsigned rates[]={15,16,17,18,19,20,25,36,37,38,40,50,80,125,500,2500};
    // The fourth request word has one spelling for each rate and length.
    {
        lr::Journal book{};
        auto decode=[&](uint64_t extra,lr::Choice &out) {
            lr::Choice q=c;
            q.resident=false;
            return book.select(q.token(),false,out,deep::rateRoute(extra)) && deep::resize(out,extra);
        };
        lr::Choice got{};
        assert(decode(0,got) && got.divider==1 && got.residentGroups==PXIeDeepGroups);
        assert(decode(1u<<18,got) && got.divider==1 && got.residentGroups==1u<<17);
        for (unsigned d:rates) for (unsigned bits=18;bits<=29;++bits) {
            const uint64_t extra=uint64_t(PXIeDeepRateTag|d)<<32|(1u<<bits);
            assert(decode(extra,got) && got.divider==d && got.residentGroups==1u<<(bits-1) && got.depth().paced());
            assert(got.depth().lead()==uint64_t(1u<<(bits-1))/16*d && got.depth().trail()==got.depth().lead());
        }
        // A free position names the rate as well, also the full one.
        const auto preset=c;
        for (unsigned d:{1u,15u,2500u}) for (unsigned at=0;at<=1000;++at) for (unsigned bits:{18u,29u}) {
            place(c,at);
            const uint64_t extra=uint64_t(0x58000000u|at<<12|d)<<32|(1u<<bits);
            const bool named=c.quarter<4;
            assert(decode(extra,got)!=named);
            if (!named) assert(got.divider==d && got.permille==at && got.residentGroups==1u<<(bits-1) && got.depth().lead()+got.depth().trail()==uint64_t(1u<<(bits-1))/8*d);
        }
        for (unsigned quarter:{1u,3u}) {
            c.quarter=quarter;c.permille=0;
            assert(decode(1u<<18,got) && got.depth().lead()==quarter*4096 && decode(0,got) && got.divider==1);
            assert(!decode(uint64_t(0x58000000u|333u<<12|1u)<<32|(1u<<18),got));
        }
        place(c,333);
        for (uint64_t bad:{uint64_t(0),uint64_t(1u<<18),uint64_t(PXIeDeepRateTag|50u)<<32|(1u<<18),
                           uint64_t(0x58000000u|333u<<12)<<32|(1u<<18),uint64_t(0x58000000u|333u<<12|51u)<<32|(1u<<18),
                           uint64_t(0x58400000u|333u<<12|50u)<<32|(1u<<18),uint64_t(0x58000000u|1001u<<12|50u)<<32|(1u<<18),
                           uint64_t(0x58000000u|333u<<12|50u)<<32,uint64_t(0x58000000u|333u<<12|50u)<<32|3})
            assert(!decode(bad,got));
        c=preset;
        for (uint64_t bad:{uint64_t(PXIeDeepRateTag|50u)<<32,                   // no point count
                           uint64_t(PXIeDeepRateTag|1u)<<32|(1u<<20),           // full rate has no tag
                           uint64_t(PXIeDeepRateTag|51u)<<32|(1u<<20),uint64_t(PXIeDeepRateTag)<<32|(1u<<20),
                           uint64_t(0x52470032u)<<32|(1u<<20),uint64_t(50)<<32|(1u<<20),
                           uint64_t(PXIeDeepRateTag|50u)<<32|((1u<<20)+2),uint64_t(PXIeDeepRateTag|50u)<<32|((1u<<20)+1),
                           uint64_t(PXIeDeepRateTag|50u)<<32|(1u<<30),uint64_t(PXIeDeepRateTag|50u)<<32|(1u<<17),
                           uint64_t(1u<<30),uint64_t(3)})
            assert(!decode(bad,got));
    }
    unsigned hits=0,maxPolls=0;
    auto arm=[&](lr::Journal &book,uint64_t trigger,uint64_t cancel=SlowBus::never,
                 uint64_t stall=SlowBus::never,int ppm=0,unsigned overrun=0) {
        c.ordinal=book.ordinal+1;
        return SlowRun(cal,s,book,c,trigger,cancel,stall,ppm,overrun);
    };
    auto recorded=[&](SlowRun &run) {
        const auto &d=run.sweep->choice.depth();
        const auto &o=run.result();
        assert(run.ok && run.sweep->hit() && !o.cancelled && o.doneUS<o.deadline()+o.grace());
        assert(o.doneUS>=uint64_t(d.fillUS())+d.tailUS()-(d.fillUS()+d.tailUS())/4096);
        deep::Reader reader;
        assert(reader.bind(*run.sweep,41) && reader.length==c.residentGroups*8u);
        // REF stays at its place in the ring at every rate.
        const auto first=(reader.written-reader.length)/8,at=reader.center-first;
        assert(at+72>before(c) && at<=before(c)+8ull);
        assert(run.polls()<=834);
        if (run.polls()>maxPolls) maxPolls=run.polls();
        ++hits;
    };
    for (unsigned d:rates) for (unsigned bits:{17u,20u,28u}) {
        c.divider=d;
        c.residentGroups=1u<<bits;
        const auto depth=c.depth();
        assert(depth.valid() && depth.paced());
        const uint64_t fill=depth.fillUS(),tail=depth.tailUS();
        unsigned k=0;
        // An edge during the fill is ignored. Later ones land just after the
        // fill, inside the window, and in its last poll.
        for (uint64_t at:{fill/2,fill+3,fill+1234567,fill+3995000}) {
            lr::Journal book{};
            auto run=arm(book,at,SlowBus::never,SlowBus::never,k%2 ? 90:-90,k ? 1700:0);
            recorded(run);
            assert(run.bus->longest>=fill+tail-(fill+tail)/4096);
            ++k;
        }
        // A quiet window ends after the fill and the full four seconds.
        lr::Journal quiet{};
        auto idle=arm(quiet,SlowBus::never,SlowBus::never,SlowBus::never,60,1700);
        assert(idle.ok && !idle.sweep->hit() && !idle.result().cancelled && !idle.bus->grants);
        assert(idle.result().doneUS>=fill+PXIeLiveRefHoldUS && idle.result().doneUS<fill+PXIeLiveRefHoldUS+20000);
        assert(idle.sweep->header[21]==0 && quiet.stopped.raw && !quiet.stopped.records);
        // STOP in every phase, then an ordinary record on the same board.
        const uint64_t guard=20000+depth.driftUS();
        for (unsigned phase:{3u,5u,6u}) {
            if ((phase==3 && fill<20000) || (phase==6 && tail<guard+40000)) continue;
            lr::Journal book{};
            const uint64_t edge=fill+500000;
            auto stop=arm(book,phase==5 ? SlowBus::never:edge,phase==3 ? fill/2:phase==5 ? fill+200000:edge+tail/2);
            assert(stop.ok && !stop.sweep->hit() && stop.result().cancelled && !stop.bus->grants && !stop.bus->masterStarts);
            assert(stop.sweep->header[21]==1 && uint32_t(stop.sweep->header[7]>>0)!=10 &&
                   stop.result().frontend.edge.control.state==phase);
            const uint64_t asked=stop.bus->cancelUS;
            assert(stop.result().doneUS>=asked && stop.result().doneUS<asked+20000);
            assert(!book.stopped.records && book.ordinal==1 && !book.lastReference);
            auto next=arm(book,fill+7000);
            recorded(next);
            assert(book.ordinal==2);
            // The tail is nearly over. Finish it instead of racing STOP.
            if (phase==6) {
                lr::Journal late{};
                auto kept=arm(late,edge,edge+tail-guard/2);
                recorded(kept);
                assert(PXIeLiveRefCancelled(&kept.bus->stop));
            }
            // The app died. Five seconds without a beat count as STOP.
            const uint64_t from=phase==3 ? 1000:phase==5 ? fill:edge+1000;
            if ((phase==3 && fill>6000000) || (phase==6 && tail>6000000)) {
                lr::Journal lost{};
                auto gone=arm(lost,phase==6 ? edge:SlowBus::never,SlowBus::never,from);
                assert(gone.ok && gone.result().cancelled && !PXIeLiveRefCancelled(&gone.bus->stop));
                assert(gone.result().doneUS>from+4900000 && gone.result().doneUS<from+5100000);
                assert(gone.result().frontend.edge.control.state==phase);
            }
        }
        if (bits==28) {
            lr::Journal book{};
            c.ordinal=1;
            SlowRun gone(cal,s,book,c,fill+1000,SlowBus::never,SlowBus::never,0,0,fill/2);
            assert(!gone.sweep->check(book) && !gone.bus->grants && gone.bus->longest<fill/2+20000);
        }
    }
    // Free positions. Nearly all of the time can be before or after REF.
    for (unsigned d:{1u,15u,2500u}) for (unsigned bits:{17u,28u}) for (unsigned at:{0u,1u,99u,250u,666u,999u,1000u}) {
        c.divider=d;
        c.residentGroups=1u<<bits;
        place(c,at);
        const auto depth=c.depth();
        const uint64_t fill=depth.fillUS(),tail=depth.tailUS(),window=d==1 ? PXIeLiveRefHoldUS-tail:fill+PXIeLiveRefHoldUS;
        for (uint64_t when:{fill/2,fill+77777,window-5000}) {
            lr::Journal book{};
            auto run=arm(book,when,SlowBus::never,SlowBus::never,-60,900);
            recorded(run);
        }
        lr::Journal quiet{};
        auto idle=arm(quiet,SlowBus::never);
        assert(idle.ok && !idle.sweep->hit() && idle.result().doneUS>=window && idle.result().doneUS<window+20000);
        if (d==1) continue;
        lr::Journal book{};
        const bool filling=fill>tail;
        const uint64_t stop=filling ? fill/2:fill+400000+tail/2;
        if ((filling ? fill:tail)<200000) continue;
        auto ended=arm(book,filling ? SlowBus::never:fill+400000,stop);
        assert(ended.ok && ended.result().cancelled && ended.result().doneUS>=stop && ended.result().doneUS<stop+20000);
        assert(ended.result().frontend.edge.control.state==(filling ? 3u:6u));
    }
    place(c,500);
    // A paced record without a heartbeat, or a heartbeat on any other
    // record, never reaches the card.
    for (bool paced:{false,true}) {
        c.divider=paced ? 50:1;
        c.residentGroups=1u<<20;
        c.ordinal=1;
        lr::Journal book{};
        lr::Sweep sweep;
        SlowBus b(s,c);
        analog::sense::HeldFront front{};
        assert(sweep.start(book,0,c));
        sweep.acquire(&b,7,b,&b.board.available,&cal,nullptr,b,&b.stop,&front,nullptr,
                      paced ? nullptr:&b.host,paced ? nullptr:b.status);
        assert(!sweep.check(book) && !b.board.armed);
    }
    printf("Deep Buffer rates: 16 dividers, %u records with drift and sleep overrun, at most %u polls, "
           "stop, lost host and removal in every phase passed\n",hits,maxPolls);
}

// The same runs for the Swift decoder. Every rate at full depth, all three
// ways to end without a record, and complete readouts at the least depth.
// Each entry: divider, points, STOP requested, readout follows, position
// in 1/1000, 34 words.
static void deepRateFixture(const AnalogCal &cal,const analog::Sweep &s,std::ofstream &file) {
    lr::Choice c{1,pxieInputSetpoint(1000,16,0,1,PXIeStampAPI),4,false,true,true,false,2};
    c.resident=true;
    uint64_t count=0;
    const auto at=file.tellp();
    file.write(reinterpret_cast<const char *>(&count),8);
    auto save=[&](unsigned divider,unsigned bits,uint64_t trigger,uint64_t cancel,bool readout,int ppm) {
        c.divider=divider;
        c.residentGroups=1u<<bits;
        lr::Journal book{};
        SlowRun run(cal,s,book,c,trigger,cancel,SlowBus::never,ppm,900);
        assert(run.ok && run.sweep->hit()==(cancel==SlowBus::never && trigger!=SlowBus::never));
        const uint64_t head[]={divider,uint64_t(c.residentGroups)*2,PXIeLiveRefCancelled(&run.bus->stop) ? 1u:0u,readout,
                               c.quarter<4 ? c.quarter*250u:c.permille};
        file.write(reinterpret_cast<const char *>(head),sizeof head);
        topaz::analog::deep::Reader reader;
        assert(reader.bind(*run.sweep,41)==run.sweep->hit());
        if (readout) deepFixture(file,reader,*run.page);
        else {
            // As the driver's client does, once the reader is bound.
            run.page->contents[32]=reader.written;
            run.page->contents[33]=reader.center;
            file.write(reinterpret_cast<const char *>(run.page->contents),34*8);
        }
        ++count;
    };
    int ppm=-70;
    for (unsigned d:{15u,16u,17u,18u,19u,20u,25u,36u,37u,38u,40u,50u,80u,125u,500u,2500u}) {
        for (unsigned bits:{17u,28u}) {
            c.divider=d;c.residentGroups=1u<<bits;
            const uint64_t fill=c.depth().fillUS();
            save(d,bits,fill+1000003+d,SlowBus::never,false,ppm);
            save(d,bits,fill+3990000,SlowBus::never,false,-ppm);
            save(d,bits,SlowBus::never,SlowBus::never,false,ppm);
        }
        // The fill, the open window, and a tail that outlasts it.
        const uint64_t fill=c.depth().fillUS();
        save(d,28,SlowBus::never,fill/3,false,ppm);
        save(d,28,SlowBus::never,fill+9000,false,ppm);
        save(d,28,fill+3900000,fill+3900000+c.depth().tailUS()/2,false,ppm);
        ppm=-ppm;
    }
    for (unsigned d:{15u,50u,2500u}) {
        c.divider=d;c.residentGroups=1u<<17;
        save(d,17,c.depth().fillUS()+77777,SlowBus::never,true,ppm);
    }
    c.divider=125;c.residentGroups=1u<<21;
    save(125,21,c.depth().fillUS()+313,SlowBus::never,true,ppm);
    // Free positions, also at full rate, with a complete readout each at
    // the least depth.
    for (unsigned d:{1u,15u,2500u}) for (unsigned at:{0u,1u,250u,333u,900u,1000u}) {
        c.divider=d;
        place(c,at);
        for (unsigned bits:{17u,28u}) {
            c.residentGroups=1u<<bits;
            const uint64_t fill=c.depth().fillUS(),tail=c.depth().tailUS();
            save(d,bits,fill+20000+at,SlowBus::never,bits==17,ppm);
            save(d,bits,SlowBus::never,SlowBus::never,false,ppm);
            if (d==2500 && bits==28) save(d,bits,fill+1000,fill>tail ? fill/2:fill+tail/2,false,ppm);
        }
        ppm=-ppm;
    }
    const auto end=file.tellp();
    file.seekp(at);
    file.write(reinterpret_cast<const char *>(&count),8);
    file.seekp(end);
}
