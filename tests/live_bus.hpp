#pragma once
// The backplane is never part of the ordinary PFI mock. Trap a drive
// with DMA enabled, an unguarded source, or a late route change.
struct JointRefBus:IOBus {
    unsigned role=0,transitions=0,tx=0,err=0,rxMoves=0;
    unsigned waiting=0,snapshots=0,shortReads=0;
    bool notifyDuringPause=false;
    unsigned slices=0;
    uint64_t notifiedAt=0,latchAt=0;
    void delayUS(unsigned us) {
        if (notifyDuringPause && board.arm && !notifiedAt) {
            if (us==5000) {time+=40;board.time=time;} // allow for polling overhead
            if (us==1000 && time>=PXIeLiveBusPeerTime(&stop)+3660000) {
                assert(!masterStarts && !grants && tx && cmd==2);
                time+=us;
                board.time=time;
                if (++slices%5==1 && time>=PXIeLiveBusPeerTime(&stop)+3705000) {
                    PXIeLiveBusClose(&stop,1);
                    notifiedAt=time;
                }
                return;
            }
        }
        if (err>=21 && board.arm && snapshots && us==5) {
            assert(cmd==2 && !grants && !masterStarts && ++shortReads==1);
            time+=err==24 ? 1000:us;
            board.time=time;
            return;
        }
        if (err>=14 && PXIeLiveBusPermit(&stop)==1 && us==50) {
            assert(!masterStarts && !grants && !tx && cmd==2 && !board.arm && !rxMoves);
            time+=us;
            board.time=time;
            if (++waiting==7) {
                if (err==14) PXIeLiveBusGrant(&stop,2,23,time);
                if (err==15) PXIeLiveBusPrepare(&stop,3);
                if (err==16) PXIeLiveRefCancel(&stop);
                if (err==17) PXIeLiveRefAcknowledge(&stop,2);
                if (err==18) PXIeLiveBusClose(&stop,2);
                if (err==19) PXIeLiveBusGrant(&stop,3,23,time);
                if (err==20) {time+=200000;board.time=time;}
            }
            return;
        }
        IOBus::delayUS(us);
    }
    JointRefBus(const analog::Sweep &s,lr::Choice c,const AnalogCal &cal):IOBus(s,c,cal) {
        role=pxieLiveBusRole(c.io);
        time+=900000;
        board.time=time;
        if (c.test) longMode=0;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (a==trig::tx) {
            assert(role==1 && cmd==2 && !masterStarts && !grants && rxMoves==1);
            assert(transitions<3 && v==(transitions==0?0x2322u:transitions==1?0x2022u:0u));
            if (!transitions) assert(!board.arm && !tx);
            ++transitions;
            tx=v;
            return;
        }
        if (role==1 && a==trig::rx && (v==0x640148 || (rxMoves==1 && v==0x200148))) {
            assert(!tx && !masterStarts && cmd==2 && !grants && rxMoves<2);
            if (rxMoves==0) assert(v==0x640148 && !board.arm);
            else assert(v==0x200148 && transitions==3);
            ++rxMoves;
            return;
        }
        if (diagnostic && board.arm && (a==0x20e54 || a==0x20e5c || a==0x20e60))
            RefBus::MemoryWrite32(b,a,v);
        else IOBus::MemoryWrite32(b,a,v);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        if (a==trig::tx) {
            if (err==1 && tx==0x2322) {*v=1234;return;}
            if (err==2 && transitions==3) {*v=1;return;}
            *v=err==3 ? tx:0;
            return;
        }
        IOBus::MemoryRead32(b,a,v);
        if (err>=21 && a==0x201a0 && board.arm && *v==5) {
            ++snapshots;
            if (snapshots==(err==23 || err==28 ? 1u:2u) || (err==22 && snapshots==3) ||
                (err==25 && snapshots==5)) *v=err>=27 ? 9:14;
        }
        if (notifyDuringPause && !latchAt && notifiedAt && a==0x201a0 && tx && board.arm) latchAt=time;
        if (err==11 && !notifyDuringPause && a==0x201a0 && time>=PXIeLiveBusPeerTime(&stop)+3705000)
            PXIeLiveBusClose(&stop,1);
        if (role==2 && board.arm && !board.records && incoming && (a==0x2109c || a==0x210a0)) {
            *v=err==6 ? 0:a==0x2109c ? 123456:0;
        }
    }
};

static void listenerLatchTests() {
    struct Clock {
        uint64_t us=2000;
        unsigned skew=0;
        uint64_t nowUS() const {return us;}
        void delayUS(unsigned u) {us+=skew==1 ? 0:skew==2 ? 1000:u;}
    };
    analog::passive::SlotOutcome<2> out;
    auto &e=out.frontend.edge;
    out.heldReference=out.parked=out.liveReference=true;
    out.wait.window=2;
    out.liveDepth={16,2};
    e.io.plan.source=PXIeFrontBackplane;
    e.io.code=pxieLiveBusKey(2,0,0,20);
    assert(!out.readyListener());
    e.control.seen=32;
    assert(out.readyListener());
    e.io.code=pxieLiveBusKey(1,0,0,20);
    assert(!out.readyListener());
    e.io.code=pxieLiveBusKey(2,0,0,20);
    out.parked=false;
    assert(!out.readyListener());
    out.parked=true;
    for (unsigned mode=0;mode<8;++mode) for (uint32_t next=0;next<32;++next) {
        Clock t;
        t.skew=mode;
        analog::passive::ListenerLatch x;
        uint32_t state=14;
        unsigned reads=0;
        auto read=[&]() {
            ++reads;
            t.us+=mode==3 ? 995:12;
            state=next;
            return mode!=4;
        };
        assert(x.valid(false,0));
        bool ok=x.resolve(state,mode!=5 && out.readyListener(),1000,mode==6?1005:mode==7?1017:9000,t,read);
        assert(reads==unsigned(mode!=1 && mode!=2 && mode!=5 && mode!=6));
        assert(ok==(!mode && (next==3 || next==5 || next==6 || next==10)));
        if (!ok) continue;
        assert(x.after==next && x.elapsedUS==17 && x.valid(true,2) && x.valid(true,1));
        assert(!x.valid(false,2) && !x.valid(true,0));
        state=14;
        assert(!x.resolve(state,true,1000,9000,t,read) && reads==1);
    }
    puts("Live two-slot listener: 256 delayed snapshots, count guards and ticket checks passed");
}

static void stoppedReadTests() {
    struct Clock {
        PXIeLiveRefControl control{};
        uint32_t online=1;
        unsigned mode=0;
        uint64_t now=1000;
        uint64_t nowUS() const {return now;}
        void delayUS(unsigned u) {
            now+=u;
            if (now>=31000 && !PXIeLiveReadPermit(&control)) {
                if (!mode) PXIeLivePermitRead(&control,7);
                if (mode==1) PXIeLivePermitRead(&control,8);
                if (mode==2) PXIeLiveRefCancel(&control);
                if (mode==3) online=0;
                if (mode==4) control.pairReads=0;
                if (mode==10) {
                    PXIeLiveRefCancel(&control);
                    PXIeLivePermitRead(&control,7);
                }
                if (mode==11) PXIeLivePairReads(&control);
            }
        }
    };
    for (unsigned mode=0;mode<10;++mode) {
        Clock clock;
        clock.mode=mode;
        auto &c=clock.control;
        PXIeLiveDMATrace trace{};
        if (mode!=6) PXIeLivePairReads(&c);
        if (mode==7) PXIeLivePermitRead(&c,7);
        if (mode==8) PXIeLivePark(&trace,7);
        if (mode==9) PXIeLivePermitRead(&c,6);
        const bool ok=lr::awaitRead(clock,trace,c,7,1000,&clock.online);
        assert(ok==(!mode) && (ok ? trace.releasedUS>=31000:!trace.releasedUS));
        assert(clock.now<=1000+PXIeLiveGateUS+80);
    }
    for (auto tiles:{1u,4u,16u}) for (auto role:{0u,1u,2u}) for (auto test:{false,true}) {
        lr::Choice request{};
        request.io=role==1 ? 0x53ac0000u:role==2 ? 0x53ca0000u:0u;
        request.batch=true;request.quarter=2;request.tiles=tiles;
        request.test=test;request.hold=!test;
        assert(request.permitsPairedReads(PXIeLiveReadDiagnostic)==((role==1 && test) || (role==2 && !test)));
        assert(request.permitsPairedReads(PXIeLiveReadPassive)==(role && !test && tiles>1));
        assert(!request.permitsPairedReads(0) && !request.permitsPairedReads(3));
        request.incomplete=true;
        assert(!request.permitsPairedReads(PXIeLiveReadPassive));
        request.incomplete=false;request.io=PXIeLivePilotRoute;
        assert(!request.permitsPairedReads(PXIeLiveReadPassive));
    }
    for (unsigned mode=0;mode<12;++mode) {
        Clock clock;
        clock.mode=mode;
        auto &c=clock.control;
        PXIeLiveDMATrace trace{};
        PXIeLivePairPassiveReads(&c);
        if (mode==6) PXIeLivePairReads(&c);
        if (mode==7) PXIeLivePermitRead(&c,7);
        if (mode==8) PXIeLivePark(&trace,7);
        if (mode==9) PXIeLivePark(&trace,5);
        const bool ok=lr::awaitRead(clock,trace,c,7,1000,&clock.online,PXIeLiveReadPassive);
        assert(ok==(mode==0 || mode==10));
        assert(clock.now<=1000+PXIeLiveGateUS+80);
        if (ok) assert(trace.releasedUS>=31000 && PXIeLiveReadPermit(&c)==7 && PXIeLiveParked(&trace)==7);
        else assert(!trace.releasedUS);
    }
    struct Window {
        bool traceLive=true,liveRefWindow=true;
        unsigned limit=16640;
        struct {unsigned masterUS=300;} bus;
        PXIeRollingDMA progress{100,155,211,333,128,1024,0,0};
    } w;
    PXIeLiveDMATrace trace{};
    for (unsigned i=0;i<8;++i) {
        const auto t=i*500u;
        assert(lr::traceRead(trace,w,t+80,t+400));
        PXIeRollingDMA slot{};
        assert(PXIeLiveWindow(&trace,i,&slot)==300 && slot.firstUS==t+155 && slot.index==i);
        assert(!lr::traceRead(trace,w,t+80,t+400));
        w.progress.issuedUS+=500;w.progress.doneUS+=500;
        w.progress.firstUS+=500;w.progress.lastUS+=500;
    }
    assert(!lr::traceRead(trace,w,4080,4400));
    trace.count=0;
    for (unsigned i=0;i<9;++i) {
        auto bad=w;
        if (i==0) bad.traceLive=false;
        if (i==1) bad.liveRefWindow=false;
        if (i==2) bad.bus.masterUS=1;
        if (i==3) bad.bus.masterUS=30000;
        if (i==4) bad.progress.firstBytes=1025;
        if (i==5) bad.progress.lastBytes=16640;
        if (i==6) bad.progress.lastUS=4154;
        if (i==7) bad.progress.doneUS=4401;
        if (i==8) bad.progress.issuedUS=4079;
        assert(!lr::traceRead(trace,bad,4080,4400) && !trace.count);
    }
    puts("Live stopped readout: 10 diagnostic and 12 passive barriers, 8 ordered windows and 9 invalid byte clocks passed");
}

static void listenerStopWatchTests() {
    using Watch=topaz::analog::passive::ListenerStopWatch;
    struct Timer {
        PXIeLiveRefControl stop{};
        unsigned calls=0,when=0;
        uint64_t time=3800000;
        bool shortSleep=false;
        uint64_t nowUS() const {return time;}
        void delayUS(unsigned us) {
            assert(us==5000 || us==1000);
            time+=us-unsigned(shortSleep);
            if (++calls==when) PXIeLiveBusClose(&stop,4);
        }
    };
    // No hardware polling in the subintervals. Shortening the last pause
    // must not compromise the cumulative bound even on a fast controller.
    for (unsigned i=0;i<=6;++i) {
        Timer clock;
        auto &c=clock.stop;
        PXIeLiveBusGrant(&c,4,8,100000);
        if (!i) PXIeLiveBusClose(&c,4);
        clock.when=i;
        const Watch w{&c,4,8,100000};
        assert(w.pause(clock,5000,101000,3500000));
        assert(clock.calls==std::min(i,5u) && clock.time==3800000+1000*clock.calls);
    }
    for (int mode=0;mode<10;++mode) {
        Timer clock;
        auto &c=clock.stop;
        const Watch watch{&c,4,8,100000};
        PXIeLiveBusGrant(&c,mode==1 ? 5:4,mode==2 ? 7:8,mode==3 ? 100001:100000);
        if (mode!=4) PXIeLiveBusClose(&c,mode==0 ? 3:mode==5 ? 5:4);
        if (mode==6) clock.time=3700000; // not near the listener deadline
        const auto start=clock.time;
        clock.shortSleep=mode==8;
        if (mode==8) PXIeLiveBusClose(&c,3);
        const auto w=mode==9 ? Watch{}:watch;
        assert(w.pause(clock,5000,101000,mode==7 ? 3700000:3500000)==(mode!=8));
        if (mode!=8) {
            assert(clock.time==start+5000);
            assert(clock.calls==unsigned(mode==6 || mode==7 || mode==9 ? 1:5));
        }
    }
    puts("Idle handoff: expiry, wrong peer, stale and future stops, slack and short sleeps passed");
}

template<class Reader> void busTests(const analog::Sweep &s,const AnalogCal &cal,Reader read,std::ofstream &file) {
    listenerStopWatchTests();
    listenerLatchTests();
    stoppedReadTests();
    for (bool automatic:{false,true}) for (unsigned trial=0;trial<=36;++trial) {
        // Listener expiry, source handoff and explicit STOP on either
        // side. Advance through the last edge in each register gap.
        const bool race=trial>28,manual=trial>32;
        const unsigned mode=race ? ((trial-29)%4<2 ? 8:11):trial==26 ? 11:trial;
        const bool listener=mode==0 || mode==6 || mode==8 || mode==9 || mode>=21;
        const bool step=mode==13;
        const bool test=mode==7 || step;
        const bool pilot=mode==12;
        const auto code=step ? pxieLiveStepPilotKey(20):pilot ? uint32_t(PXIeLivePilotRoute):pxieLiveBusKey(listener?2:1,0,0,20);
        const auto key=pxieInputSetpoint(1000,pilot?60:listener?0:16,listener||pilot?0:1,listener||pilot,PXIeStampAPI);
        const bool overlaps=mode>=14 && mode<=20;
        const auto current=overlaps ? 2u:1u;
        const auto token=PXIeLiveRefPosition(PXIeLiveRefBatch(current,key,pilot||step?16:1,test),2);
        lr::Choice choice{};
        lr::Journal book{};
        book.ordinal=current-1;
        assert(book.select(token,test,choice,code));
        assert(!book.select(token,test,choice,code^0x100));
        if (step) {
            for (auto mhz:{20u,175u,300u}) {
                auto route=pxieLiveStepPilotKey(mhz);
                assert(pxieLiveStepPilot(route) && pxieLiveIOBand(route)==mhz && book.select(token,true,choice,route));
                assert(!book.select(token,false,choice,route));
                for (unsigned b=0;b<32;++b) {
                    const auto changed=route^(1u<<b);
                    if (pxieLiveStepPilot(changed)) {assert(b==14 || b==15);continue;}
                    assert(!book.select(token,true,choice,changed));
                }
                assert(!book.select(PXIeLiveRefPosition(PXIeLiveRefBatch(1,key,16,0),2),false,choice,route));
                assert(!book.select(PXIeLiveRefPair(token,0),true,choice,route));
                for (unsigned channel=0;channel<2;++channel) for (unsigned up=0;up<2;++up)
                    for (unsigned pre=1;pre<=3;++pre) for (unsigned n:{1u,4u,16u}) {
                        auto bias=pxieInputSetpoint(1000,up?-16:16,channel,up,PXIeStampAPI);
                        auto query=PXIeLiveRefPosition(PXIeLiveRefBatch(1,bias,n,1),pre);
                        assert(book.select(query,true,choice,route)==(channel && !up && n==16 && pre==2));
                    }
            }
            assert(!pxieLiveStepPilot(UINT32_MAX) && !pxieLiveStepPilot(0x53b5c000u));
        }
        if (pilot) {
            for (unsigned channel:{0u,1u}) for (unsigned rising:{0u,1u}) for (int level:{59,60,61}) {
                uint32_t candidate=pxieInputSetpoint(1000,level,channel,rising,PXIeStampAPI);
                const auto query=PXIeLiveRefPosition(PXIeLiveRefBatch(1,candidate,16,0),2);
                assert(book.select(query,false,choice,code)==(!channel && rising && level==60));
            }
            assert(!book.select(PXIeLiveRefPair(token,0),false,choice,code));
            assert(!book.select(PXIeLiveRefPosition(PXIeLiveRefBatch(1,key,1,0),2),false,choice,code));
            assert(!book.select(PXIeLiveRefPosition(PXIeLiveRefBatch(1,key,16,0),3),false,choice,code));
            assert(!book.select(token,false,choice,code|0x4000));
            assert(!book.select(token,false,choice,code|1));
        }
        assert(!book.select(token,test,choice,code|0x20));
        assert(!book.select(token,test,choice,code|0x200));
        assert(book.select(token,test,choice,code));
        assert(!choice.passiveInput() && choice.automaticReference()==(!test && !pilot));
        if (automatic && (test || pilot)) continue;
        if (automatic) {
            for (auto invalid:{pxieLiveBusKey(listener?2:1,0,0,175),code|0x20u,code|0x100u}) {
                auto bad=choice;
                bad.io=invalid;
                assert(!bad.automaticReference());
            }
            auto bad=choice;
            bad.divider=15;
            assert(!bad.automaticReference());
        }
        auto bus=std::make_unique<JointRefBus>(s,choice,cal);
        auto &d=*bus;
        d.err=mode;
        d.notifyDuringPause=trial==26;
        if (race) {
            d.closing=trial%2 ? RefBus::beforeCount:RefBus::beforeStop;
            if (manual) d.longMode=12;
        }
        if (!listener && mode!=4) PXIeLiveBusGrant(&d.stop,mode==5 ? 2:1,23,mode==10 ? d.time-500000:d.time);
        if (overlaps) {
            PXIeLiveBusPrepare(&d.stop,2);
            PXIeLiveRefAcknowledge(&d.stop,1);
        }
        if (mode==8 || mode==11) d.incoming=false;
        if (mode==9) {d.badRead=1;d.badWord=3;}
        lr::Page page{};
        auto run=std::make_unique<lr::Sweep>();
        analog::sense::HeldFront front{};
        assert(run->start(book,0,choice));
        run->acquire(&d,7,d,&d.board.available,&cal,automatic ? nullptr:&s,d,&d.stop,&front,&page.bus);
        assert(!d.tx && !d.outputs && !d.pinValue && !d.cmd);
        if (overlaps) assert(d.waiting==7);
        if (mode>=21) assert(d.shortReads==unsigned(mode!=23 && mode!=28));
        // One 14, or one other state in between, but only after the ticket.
        if (mode==21 || mode==27) {
            const auto &latch=run->result.latch;
            assert(latch.after==5 && latch.elapsedUS>=5 && latch.passed==(mode==27 ? 1u<<9:1u<<14));
            assert(latch.count==unsigned(mode==21) && latch.others==unsigned(mode==27));
        }
        const bool rejected=(mode>=15 && mode!=21 && mode!=27) || mode==1 || mode==2 || mode==4 || mode==5 || mode==6 || mode==9 || mode==10;
        if (rejected) {
            assert(!run->check(book) && !d.masterStarts && !d.grants && !front.active);
            if (mode>=22) assert(run->result.inlineRelease);
            assert(d.transitions==(mode==1 || mode==2 ? 3u:0u));
            continue;
        }
        if (!run->check(book)) {
            const auto &e=run->result.frontend.edge;
            fprintf(stderr,"bus %u step=%u/%u err=%u at=%x state=%u reads=%u clock=%x serial=%d\n",
                mode,run->stage,e.stage,unsigned(e.control.error),e.control.errorAt,e.control.state,
                run->result.timing.observed,e.clockActive,run->result.serialProof());
            assert(false);
        }
        if (mode==11 && !manual) assert(run->result.busClosed && !run->result.cancelled && run->result.expired);
        if (race) assert(run->result.cancelled==manual && run->result.lateStop() && !run->hit() &&
                         d.crossed && !d.grants && !d.masterStarts && run->result.noTransfer());
        if (trial==26) {
            assert(d.slices%5==1 && d.notifiedAt && d.latchAt>=d.notifiedAt && d.latchAt-d.notifiedAt<1000);
            assert(!d.masterStarts && !d.grants);
        }
        assert(d.transitions==(listener?0u:3u) && d.rxMoves==(listener?0u:2u));
        assert(d.masterStarts==unsigned(d.incoming) && front.active && d.incoming==run->hit());
        auto p=read(run,book,&page.bus);
        if (race) {
            assert(book.stopped.records==1 && !book.stopped.raw && !book.lastReference);
            assert(uint32_t(p->contents[30])==1 && (p->contents[22]>>32)==
                   (PXIeLiveRefStopTag|unsigned(d.closing==RefBus::beforeCount)));
        }
        if (pilot) {
            assert(d.board.reg(0x20e00)==PXIeClockControl && run->result.frontend.edge.clockActive==0x11db);
            assert(p->contents[3]%0x100000000ull==32768);
        }
        if (step) {
            assert(run->result.frontend.edge.clockActive==0x11df && run->result.testCursor);
            assert((p->contents[3]&UINT32_MAX)==32768 && p->contents[21]==run->result.testCursor);
        }
        if (!automatic && file.is_open() && !pilot && !step && trial<14) {
            const uint64_t info[]={mode,run->result.armedAt,run->result.readyDelay,run->result.biasUS};
            file.write(reinterpret_cast<const char *>(info),sizeof info);
            file.write(reinterpret_cast<const char *>(&p->bus),sizeof p->bus);
            file.write(reinterpret_cast<const char *>(p.get()),lr::words*8+(d.incoming?4096*4:0));
            assert(file);
        }
        assert(PXIeLiveBusReady(&p->bus)==current && p->bus.code==code && p->contents[28]>>32==code);
        if (automatic) {
            const auto stopped=book.stopped;
            const auto ref=book.lastReference;
            if (book.acceptedBus) assert(!book.permits(PXIePFI1Continuous,true));
            book.forgetBus();
            assert(!book.permits(PXIePFI1Continuous) && book.permits(PXIePFI1Continuous,true));
            assert(!book.acceptedBus && !book.diagnosticBus && !book.busReadyUS && !book.busListener &&
                   book.lastReference==ref && book.ordinal==current &&
                   book.stopped.matches(stopped.raw,stopped.records));
        }
        if (listener) assert(p->bus.counter && !p->bus.enabledUS && p->bus.readyUS>=run->result.armedAt);
        else assert(p->bus.peerOrdinal==23 && p->bus.idleChecks==2 && p->bus.releasedUS>p->bus.enabledUS);
    }
    puts("Live shared REF: passive and qualified listener, gated source, idle and step, invalid grants and route cleanup passed");
}
