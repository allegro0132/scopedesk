#pragma once
// Extra wire assertions are local to this fixture. In particular the old
// passive bus still traps any unexpected PFI or third-slot write.
struct IOBus:RefBus {
    uint32_t reference=PXIeClockControl;
    uint32_t clockControl() const {return reference;}
    PXIeLiveIOPlan io{};
    unsigned outputs=0,pinValue=0,clock=0,rx=0,serial=0,peerCenter=0,peerChanges=0;
    unsigned exports=0,preFault=0;
    // Observe the actual serial command stream and the clock pin separately.
    // No analog load changes while a loopback source might still be on.
    uint64_t trigLatchUS=0;
    unsigned clockFault=0,clockWrites=0,clockAcks=0;
    bool trigHighZ=false,clockLive=false,clockReadOff=false;
    void verifyLoopback() const {
        assert(!trigHighZ && !clockLive && clockReadOff && clockWrites==2 && clockAcks>=1);
    }
    bool fine() const {return io.source==4;}
    bool coarse() const {return io.source==2 || io.source==3 || io.source==5;}
    bool inject=false;
    unsigned observed=0,badRead=0,badWord=0;
    IOBus(const analog::Sweep &s,lr::Choice choice,const AnalogCal &cal):RefBus(s,choice) {
        assert(pxieLiveIOPlan(cal.image,sizeof cal.image,choice.frontCode(),choice.key,&io));
        reference=choice.baseClock();
        reg(0x20e00)=board.reg(0x20e00)=reference;
        clock=(fine()?0x109fu:reference|(io.digital?0u:0x100u))&~(io.clockOut?4u:0u);
        rx=io.source==5 ? 0x10108:coarse() ? (board.rising?0x10000u:0x20000u)|(0x110+io.source-2):0x200148;
        incoming=true;
        longMode=io.dcSlot ? 0:9;
        peerCenter=s.profile.bias[1-board.channel][analog::center];
    }
    void ConfigurationWrite16(unsigned where,uint16_t v) {
        if (v==6) {
            assert(!grants && confirm==2 && board.latched && board.arm && board.records==1 &&
                   board.reg(0x20e00)==clock);
            ++masterStarts;
        }
        EventsBus::ConfigurationWrite16(where,v);
        board.cmd=cmd;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        if (a==0x20a30 || a==0x20a34) {
            assert(cmd==2 && b==7);
            *v=a==0x20a30+4*io.pin ? pinValue:0;
            if (outputs==1 && inject) *v=0xff;
            return;
        }
        RefBus::MemoryRead32(b,a,v);
        if (preFault && settled && board.arm && !returned) {
            // Reproduce the rejected P2 transition 5 -> 10 before the
            // requested edge. Separately model an ADC with no progress.
            if (preFault==1 && progressChecks==1 && a==0x201a0) {
                board.records=1;
                *v=10;
            }
            if (preFault==2 && progressChecks>=2 && a==0x2109c) *v=64000;
        }
        if (io.bnc && io.clockOut && a==0x20e00 && clockWrites) {
            if (clockWrites==1) {
                assert(trigHighZ && clockLive && *v==clock);
                if (++clockAcks==1 && clockFault==1) *v=reference;
            } else {
                if (clockFault==2) *v=clock;
                if (*v==reference) clockReadOff=true;
            }
        }
        if (a==trig::rx && board.selected) {
            *v=board.reg(trig::mux) ? (io.source==5 ? 0x3c077:coarse()?3:0x46):0x3c076;
            if (io.digital && board.reg(trig::mux) && ++observed==badRead) *v=badWord;
        }
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (a==0x20a30 || a==0x20a34) {
            assert(cmd==2 && b==7 && io.event && a==0x20a30+4*io.pin);
            assert(exports==unsigned(io.event==10));
            constexpr uint32_t functions[]={0,0x50,0x51,0x52,0x53,0x55,0x56,0x57,0x58,0x5a,0x22};
            const uint32_t event=functions[io.event];
            assert(outputs<3 && v==(!outputs ? 0x100|event:outputs==1 ? event:0));
            ++outputs;
            pinValue=v;
            return;
        }
        if (a==0x20e00) {
            assert(cmd==2 && !board.arm && (v==clock || v==reference));
            if (io.bnc && io.clockOut) {
                assert(trigHighZ && time>=trigLatchUS+40650 && ++clockWrites<=2);
                assert(v==(clockWrites==1 ? clock:reference));
                assert(!pinValue && !(reference==clock));
                if (clockWrites==2 && clockFault==3) return;
                clockLive=clockWrites==1;
            }
            board.reg(a)=v;
            return;
        }
        if (a==trig::rx && io.event==10 && (v==0x640148 || exports==1)) {
            assert(!coarse() && b==7 && cmd==2 && !board.arm && !pinValue);
            assert(!grants || (exports==1 && grants==1 && stoppedOnce));
            assert(exports==0 ? v==0x640148 && !outputs && board.reg(a)==0x200148:
                   v==0x200148 && outputs==3 && board.reg(a)==0x640148);
            ++exports;
            board.reg(a)=v;
            return;
        }
        if (a==trig::rx && coarse() && (v==rx || v==0x20000 || (v==0x10000 && board.select==4))) {
            assert(!board.arm && cmd==2);
            if (v==rx) ++board.selected;
            board.reg(a)=v;
            return;
        }
        if (a==0x20e0c && !board.sourceSet && board.sourceCommands==(io.digital?3u:4u) &&
            (io.digital || v!=0x200020)) {
            assert(!board.arm && cmd==2 && v==(fine() ? (board.rising?0x20002eu:0x20002cu):coarse()?0x200020u:io.routeRising?0x20002cu:0x20002eu));
            board.sourceSet=true;
            return;
        }
        if (a==0x20e54 && v!=0x02021710) {
            if (io.dcSlot && board.arm) return RefBus::MemoryWrite32(b,a,v);
            assert(cmd==2 && !board.arm);
            const auto low=board.low;
            if (io.dcSlot && v==0x065a1701 && (low>>16)==0x18+1-board.channel) {
                if ((low&65535)==io.dcDAC && io.dcSlot!=3) {
                    assert(!peerChanges && !masterStarts);
                    ++peerChanges;
                    return;
                }
                if (peerChanges==1 && (low&65535)==peerCenter) {
                    assert(masterStarts==1);
                    ++peerChanges;
                    return;
                }
            }
            if (io.bnc) {
                if (io.clockOut) {
                    assert(!clockLive);
                    if (clockWrites) assert(clockReadOff && clockWrites==2);
                    if (v==0x25e0701) {
                        if (low==0x2a) {
                            assert(!trigHighZ && serial==3);
                            trigHighZ=true;
                            trigLatchUS=time;
                        } else if (trigHighZ) {
                            assert(clockReadOff && low==10);
                            trigHighZ=false;
                        }
                    }
                }
                if ((low>>16)==0x1a && (v==0x65a1701 || v==0x60e1701)) {
                    const bool bias=v==0x65a1701;
                    assert((low&65535)==(board.selected ? (bias?32768:0):(bias?io.bias:io.cap)));
                    ++serial;
                    return;
                }
                if (v==0xf4a2410 && low==0x031f56de) {
                    assert(board.high==4 || board.high==(4|io.mux));
                    ++serial;
                    return;
                }
                if (v==0x25e0701 && low==0x2a) {++serial;return;}
                if (v==0x2520701 && low==0xa4) {
                    assert(board.sourceCommands==3);
                    ++board.sourceCommands;
                    ++serial;
                    return;
                }
            }
            if (v==0x06561701 && board.thresholdCount<2) {
                assert(!io.digital && (low&65535)==((board.thresholdCount?io.low:io.high)<<4));
            }
            if (v==(0xf422410+(board.channel<<18)) && (board.high&3)) {
                assert((board.high&3)==(io.bnc ? 1:io.mux));
                if ((board.high&3)==3) return;
            }
        }
        RefBus::MemoryWrite32(b,a,v);
        if (a==0x26810 && v==Flow::limit && coarse()) {
            std::memcpy(data[0]+24,data[0]+32,8);
            for (unsigned i=32;i<40;++i) data[0][i]=topaz::dma::link::Pages::canary(i);
            reg(a)=v-32;
            reg(0x22a0)=32;
        }
    }
};

#include "live_bus.hpp"

static void frontIOCalibration(AnalogCal &cal) {
    auto set=[&](unsigned k,auto v){std::memcpy(cal.image+k,&v,4);};
    set(14400,31001u);set(15720,11.55f);set(17040,-0.000145f);
    set(720,45201u);set(680,5270.5f);
    for (unsigned i:{0u,4u}) {
        set(8064+i,-1.375e-9f);
        set(8144+i,2033u);set(8176+i,2080u);set(8208+i,1540.5f);set(8240+i,1562.f);
    }
    resealModel(cal);
    oneChannelRows(cal);
}

static void frontIOTests(const AnalogCal &cal,std::ofstream &file) {
    auto s=frontCheck(cal,1000);
    auto readPage=[](auto &run,auto &book,const PXIeLiveBusStamp *stamp=nullptr) {
        auto wave=[&](auto &w) {
            using W=std::remove_reference_t<decltype(w)>;
            struct TimedWave:SegmentWave {
                uint32_t source=PXIeClockControl;
                uint32_t clockControl() const {return source;}
            };
            auto data=std::make_unique<TimedWave>();
            data->reg(0x20e00)=data->source=run->choice.baseClock();
            data->extent=W::extent;data->verifyBulkHead=W::bulkWindow;
            data->center=run->index.at(0)->referenceGroup();
            data->initial=data->payloadBytes=W::limit;
            data->stride=W::slotSpan;data->seek=w.seek;
            if (w.resuming) data->reg(0x24800)=0x402;
            assert(w.begin());
            Test read(data.get(),7,*data,*data,w.bus,&w);
            read.run(true);
            return w.qualified();
        };
        uint64_t reply[16]{};
        auto page=std::make_unique<lr::Page>();
        if (stamp) page->bus=*stamp;
        assert(run->read(wave) && run->finish(book,456,*page,reply));
        return page;
    };
    busTests(s,cal,readPage,file);
    for (uint32_t hz:{10000000u,1250000000u,1687499123u,2500000000u}) {
        const auto source=hz==10000000u ? 2u:3u;
        const auto route=pxieLiveClockKey(source,hz);
        assert(pxieLiveClockSource(route)==source && pxieLiveClockHz(route)==hz);
        for (unsigned pos:{1u,2u,3u}) {
            const auto key=pxieInputSetpoint(1000,16,1,0,PXIeStampAPI);
            const unsigned tiles=pos==1 ? 1:pos==2 ? 4:16;
            const auto token=PXIeLiveRefPosition(PXIeLiveRefHold(1,key,tiles),pos);
            lr::Choice choice{};
            lr::Journal book{};
            assert(!book.select(PXIeLiveRefHold(1,key,tiles),false,choice,route));
            assert(!book.select(PXIeLiveRefPosition(PXIeLiveRefBatch(1,key,tiles,0),pos),false,choice,route));
            assert(!book.select(token,true,choice,route));
            assert(book.select(token,false,choice,route));
            auto bus=std::make_unique<IOBus>(s,choice,cal);
            auto &d=*bus;
            d.longMode=1; // one held arm uses the non-batch 6250 us probes
            auto run=std::make_unique<lr::Sweep>();
            assert(run->start(book,0,choice));
            run->acquire(&d,7,d,&d.board.available,&cal,&s,d,&d.stop,nullptr);
            const auto &e=run->result.frontend.edge;
            const bool valid=run->check(book);
            if (!valid) fprintf(stderr,"clock %x stage %u/%u ctl %u at %x flags %x\n",
                route,run->stage,e.stage,unsigned(e.control.error),e.control.errorAt,e.control.flags);
            assert(valid && run->hit() && !d.cmd && d.masterStarts==1 && !d.outputs);
            assert(e.clockBefore==choice.baseClock() && e.clockActive==(choice.baseClock()|0x100) &&
                   e.clockAfter==e.clockBefore && d.board.reg(0x20e00)==e.clockBefore);
            auto page=readPage(run,book);
            assert(run->header[28]>>32==route);
            if (file.is_open()) file.write(reinterpret_cast<const char *>(page.get()),lr::words*8+4096*tiles*4);
        }
    }
    assert(pxieLiveIOWithBand(0,0)==UINT32_MAX && pxieLiveIOWithBand(0,500)==UINT32_MAX &&
           pxieLiveIOWithBand(pxieLiveDCKey(3),175)==UINT32_MAX &&
           pxieLiveIOWithBand(0x51604000,300)==UINT32_MAX &&
           pxieLiveIOWithBand(pxieLiveClockKey(2,10000000),300)==UINT32_MAX);
    for (unsigned band:{20u,175u,300u}) {
    auto s=frontCheck(cal,1000,band);
    if (file.is_open() && band!=20) {
        uint64_t head[16]{};
        s.encode(head,456);
        file.write(reinterpret_cast<const char *>(head),sizeof head);
        for (auto &frame:s.frame) file.write(reinterpret_cast<const char *>(&frame.raw),sizeof frame.raw);
        assert(file);
    }
    const uint32_t tag=band==20 ? 0:band==175 ? 0x4000:0x8000;
    unsigned n=0,bad=0;
    for (unsigned source=0;source<5;++source)
    for (unsigned filter=0;filter<3;++filter)
    for (unsigned pin=0;pin<2;++pin)
    for (unsigned event=0;event<11;++event)
    for (unsigned edge=0;edge<2;++edge) {
        const bool digital=source>=2,coarse=digital && source!=4;
        const bool driveClock=bool((edge+event)&1);
        const uint32_t word=pxieLiveIOWithBand(pxieLiveIOKey(source,filter,pin,event,driveClock),band);
        if ((pin && !event) || (digital && (filter || (event && pin==(source==3 ? 1:0)))) ||
            (event==10 && coarse)) {
            assert(word==UINT32_MAX);
            ++bad;
            continue;
        }
        if (!word) continue;
        const auto wire=0x51600000|tag|(source==4 ? 0x1002:source)|(filter<<2)|(pin<<4)|
                        ((event&7)<<5)|(driveClock<<8)|((event>7)<<13);
        assert(word==wire);
        const auto key=pxieInputSetpoint(1000,digital?0:16,source?0:event&1,edge,PXIeStampAPI);
        const auto token=PXIeLiveRefPosition(PXIeLiveRefBatch(1,key,1,0),2);
        lr::Journal book;
        lr::Choice choice;
        assert(!book.select(token,false,choice,word|(1ull<<32)));
        assert(!book.select(token,false,choice,word|0xc000));
        assert(!book.select(PXIeLiveRefHold(1,key,1),false,choice,word));
        assert(book.select(token,false,choice,word));
        assert(choice.presetKey()==(1000|tag) && s.profile.key()==choice.presetKey());
        if (digital && event==1 && edge) {
            for (unsigned which:{1u,2u}) for (unsigned v:{0u,2u,0x3c076u,0x3c077u,coarse?0x46u:3u,~0u}) {
                auto fault=std::make_unique<IOBus>(s,choice,cal);
                auto trial=std::make_unique<lr::Sweep>();
                auto journal=book;
                analog::sense::HeldFront held{};
                fault->badRead=which; fault->badWord=v;
                assert(trial->start(journal,0,choice));
                trial->acquire(fault.get(),7,*fault,&fault->board.available,&cal,&s,*fault,&fault->stop,&held);
                assert(!trial->check(journal) && fault->observed==which && !fault->cmd &&
                    !fault->outputs && !fault->grants && !held.active && !fault->masterStarts);
            }
        }
        if (source==1 && driveClock && (event==0 || event==10)) {
            // Corrupt the enable echo, corrupt the release echo, or drop
            // the release write. Faults never enter a second arm. A clock
            // whose release could not be verified must retain the high-Z path.
            for (unsigned issue:{1u,2u,3u}) {
                auto fault=std::make_unique<IOBus>(s,choice,cal);
                auto trial=std::make_unique<lr::Sweep>();
                auto journal=book;
                analog::sense::HeldFront held{};
                fault->clockFault=issue;
                assert(trial->start(journal,0,choice));
                trial->acquire(fault.get(),7,*fault,&fault->board.available,&cal,&s,*fault,&fault->stop,&held);
                assert(!trial->check(journal) && !fault->cmd && !held.active && !fault->pinValue &&
                       fault->clockWrites==2 && fault->clockLive==(issue==3));
                if (issue==1) {
                    fault->verifyLoopback();
                    assert(!fault->outputs && !fault->grants && !fault->masterStarts);
                } else {
                    assert(fault->trigHighZ && !fault->clockReadOff);
                }
            }
        }
        if (event==10) {
            auto fault=std::make_unique<IOBus>(s,choice,cal);
            auto trial=std::make_unique<lr::Sweep>();
            auto journal=book;
            analog::sense::HeldFront held{};
            fault->inject=true;
            assert(trial->start(journal,0,choice));
            trial->acquire(fault.get(),7,*fault,&fault->board.available,&cal,&s,*fault,&fault->stop,&held);
            assert(!trial->check(journal) && !fault->cmd && !held.active && !fault->masterStarts &&
                   fault->outputs==3 && fault->exports==2 && !fault->pinValue && !fault->grants);
        }
        auto bus=std::make_unique<IOBus>(s,choice,cal);
        auto &d=*bus;
        d.inject=event==4 && source==1 && !edge;
        auto run=std::make_unique<lr::Sweep>();
        analog::sense::HeldFront front{};
        assert(run->start(book,0,choice));
        run->acquire(&d,7,d,&d.board.available,&cal,&s,d,&d.stop,&front);
        assert(!d.cmd && d.outputs==(event?3u:0u) && !d.pinValue && d.board.reg(0x20e00)==0x10df);
        assert(d.exports==(event==10 ? 2u:0u));
        if (d.inject) {assert(!run->check(book) && !front.active && !d.grants);continue;}
        if (!run->check(book)) {
            const auto &e=run->result.frontend.edge;
            fprintf(stderr,"I/O test %x stage=%u/%u error=%u at=%x state=%u credit=%u serial=%d\n",
                word,run->stage,e.stage,unsigned(e.control.error),e.control.errorAt,e.control.state,
                run->result.timing.observed,run->result.serialProof());
            assert(false);
        }
        assert(run->hit() && d.masterStarts==1 && front.active);
        if (digital) assert(d.observed==2);
        auto page=readPage(run,book);
        assert((run->header[28]>>32)==word && run->header[11]==(coarse?32:40));
        assert((run->header[20]==0)==coarse);
        if (file.is_open()) {
            file.write(reinterpret_cast<const char *>(page.get()),lr::words*8+4096*4);
            assert(file);
        }
        assert(front.release(&d,7,d,&d.board.available) && !d.cmd && !front.active);
        if (source==1) assert(d.serial==8);
        if (source==1 && driveClock) d.verifyLoopback();
        ++n;
    }
    assert(n==(band==20 ? 307u:308u) && bad==346);
    printf("Live front I/O at %u MHz: %u captures, %u rejected routes, event output fault cleanup passed\n",band,n,bad);
    // Separate selector and ticket. A 5 GS/s diagnostic only accepts
    // the local 20 MHz step with a fixed midpoint and matched comparator.
    for (unsigned input:{0u,1u}) for (bool rising:{false,true}) for (bool full:{false,true}) {
        const auto route=pxieLiveOneKey(input,band);
        const auto key=pxieInputSetpoint(1000,rising?-16:16,input,rising,PXIeStampAPI);
        const auto ticket=[full](unsigned k,unsigned tiles) {
            return full ? PXIeLiveRefSpan(1,k,tiles):PXIeLiveRefRequest(1,k,tiles,1);
        };
        const auto token=PXIeLiveRefPosition(ticket(key,16),2);
        lr::Choice choice{};
        lr::Journal book{};
        assert(!book.select(token,false,choice,route));
        assert(!book.select(token,true,choice,pxieLiveOneKey(1-input,band)));
        assert(!book.select(PXIeLiveRefPosition(PXIeLiveRefBatch(1,key,16,1),2),true,choice,route));
        for (unsigned tiles:{1u,4u,16u}) for (unsigned pos:{0u,1u,2u,3u}) {
            const auto t=PXIeLiveRefPosition(ticket(key,tiles),pos);
            assert(book.select(t,true,choice,route)==(band==20 && t==token));
        }
        if (band!=20) continue;
        for (int step=-25;step<=25;++step) {
            const auto k=pxieInputSetpoint(1000,step,input,rising,PXIeStampAPI);
            assert(book.select(PXIeLiveRefPosition(ticket(k,16),2),true,choice,route)==
                   (full ? step>=-24 && step<=24:step==(rising?-16:16)));
        }
        assert(book.select(token,true,choice,route) && choice.test && !choice.hold && !choice.oneRecord &&
               choice.traverse==full);
        auto bus=std::make_unique<RefBus>(s,choice);
        auto &d=*bus;
        d.incoming=true;
        auto run=std::make_unique<lr::Sweep>();
        assert(run->start(book,0,choice));
        run->acquire(&d,7,d,&d.board.available,&cal,&s,d,nullptr,nullptr);
        assert(run->check(book) && run->hit() && run->result.testUS && run->result.testBefore &&
               d.returned==1 && !d.cmd && d.masterStarts==1);
        auto page=readPage(run,book);
        assert(run->header[28]>>32==route);
        if (file.is_open()) {
            file.write(reinterpret_cast<const char *>(page.get()),lr::words*8+65536*4);
            assert(file);
        }
    }
    // All cores on one input. Same comparator, front and transfer layout as
    // an ordinary single hold. Only the route in the record names the mode.
    for (unsigned one:{0u,1u}) for (unsigned input:{0u,1u}) for (unsigned pos:{1u,2u,3u}) {
        const auto route=pxieLiveOneKey(one,band);
        const auto key=pxieInputSetpoint(1000,input?-16:16,input,!input,PXIeStampAPI);
        const unsigned tiles=pos==1 ? 1:pos==2 ? 4:16;
        const auto token=PXIeLiveRefPosition(PXIeLiveRefHold(1,key,tiles),pos);
        lr::Choice choice{};
        lr::Journal book{};
        assert(!book.select(PXIeLiveRefHold(1,key,tiles),false,choice,route));
        assert(!book.select(PXIeLiveRefPosition(PXIeLiveRefBatch(1,key,tiles,0),pos),false,choice,route));
        assert(!book.select(token,true,choice,route) && !book.select(token,false,choice,route|0xc000u));
        assert(!book.select(token,false,choice,(0x5246ull<<48)|(2ull<<32)|route));
        // The ordinary wideband route stays limited to a batched hold.
        assert(band==20 || !book.select(token,false,choice,pxieLiveOneFront(route)));
        assert(book.select(token,false,choice,route) && choice.oneInput()==one+1 && !choice.passiveInput() &&
               choice.presetKey()==s.profile.key() && choice.baseClock()==PXIeClockControl);
        auto bus=std::make_unique<IOBus>(s,choice,cal);
        auto &d=*bus;
        d.longMode=1;
        auto run=std::make_unique<lr::Sweep>();
        assert(run->start(book,0,choice));
        run->acquire(&d,7,d,&d.board.available,&cal,&s,d,&d.stop,nullptr);
        const auto &e=run->result.frontend.edge;
        const bool valid=run->check(book);
        if (!valid) fprintf(stderr,"one %x stage %u/%u ctl %u at %x=%x flags %x\n",route,run->stage,e.stage,
            unsigned(e.control.error),e.control.errorAt,e.control.errorValue,e.control.flags);
        assert(valid && run->hit() && !d.cmd && d.masterStarts==1 && !d.outputs);
        auto page=readPage(run,book);
        assert(run->header[28]>>32==route);
        if (file.is_open()) {
            file.write(reinterpret_cast<const char *>(page.get()),lr::words*8+4096*tiles*4);
            assert(file);
        }
    }
    }
    assert(pxieLiveDCKey(0)==UINT32_MAX && pxieLiveDCKey(6)==UINT32_MAX);
    assert(pxieLiveDCWithBand(1,500)==UINT32_MAX && pxieLiveDCWithBand(1,0)==UINT32_MAX);
    for (unsigned band:{20u,175u,300u}) {
    auto s=frontCheck(cal,1000,band);
    for (unsigned ch:{0u,1u}) for (unsigned dir:{0u,1u}) for (unsigned slot=1;slot<=5;++slot) {
        const auto key=pxieInputSetpoint(1000,dir?-16:16,ch,dir,PXIeStampAPI);
        const auto token=PXIeLiveRefPosition(PXIeLiveRefBatch(1,key,16,1),2);
        const auto word=pxieLiveDCWithBand(slot,band);
        lr::Choice choice;
        lr::Journal book;
        assert(!book.select(token,true,choice,word|0xc000));
        for (unsigned bit:{12u,13u}) assert(!book.select(token,true,choice,word|(1u<<bit)));
        for (unsigned bit=0;bit<9;++bit) assert(!book.select(token,true,choice,word|(1u<<bit)));
        assert(!book.select(PXIeLiveRefPosition(PXIeLiveRefBatch(1,key,16,0),2),false,choice,word));
        assert(!book.select(PXIeLiveRefPosition(PXIeLiveRefBatch(1,key,4,1),2),true,choice,word));
        assert(!book.select(PXIeLiveRefPosition(PXIeLiveRefBatch(1,key,16,1),1),true,choice,word));
        assert(book.select(token,true,choice,word));
        assert(choice.presetKey()==pxieTomicLivePreset(1000,band));
        if (band!=20 && slot==5) for (unsigned failure:{1u,2u}) {
            auto fault=std::make_unique<IOBus>(s,choice,cal);
            fault->preFault=failure;
            auto trial=std::make_unique<lr::Sweep>();
            auto journal=book;
            analog::sense::HeldFront held{};
            assert(trial->start(journal,0,choice));
            trial->acquire(fault.get(),7,*fault,&fault->board.available,&cal,&s,*fault,&fault->stop,&held);
            const auto &o=trial->result;
            const auto &e=o.frontend.edge;
            const auto &r=e.control;
            assert(!trial->check(journal) && trial->stage==2 && !trial->hit() &&
                r.error==decltype(r.error)::mode && (r.seen&(1u<<5)) && r.state==(failure==1 ? 10u:5u));
            assert(fault->applied && fault->progressChecks==failure && !o.testUS &&
                !fault->returned && !fault->grants && !fault->masterStarts && !fault->cmd &&
                !held.active && !journal.pending && !journal.ordinal && !journal.lastReference);
            assert(o.inlineRelease && e.io.dcSet && !e.io.dcReturned &&
                e.io.pinsReleased() && !e.io.proof());
        }
        auto bus=std::make_unique<IOBus>(s,choice,cal);
        auto &d=*bus;
        auto run=std::make_unique<lr::Sweep>();
        analog::sense::HeldFront front{};
        assert(run->start(book,0,choice));
        run->acquire(&d,7,d,&d.board.available,&cal,&s,d,&d.stop,&front);
        if (!run->check(book)) {
            const auto &e=run->result.frontend.edge;
            fprintf(stderr,"DC test %x stage=%u/%u error=%u at=%x state=%u serial=%d writes=%u/%u wait=%u\n",
                word,run->stage,e.stage,unsigned(e.control.error),e.control.errorAt,e.control.state,
                run->result.serialProof(),e.serialWrites,run->result.serialAtArm,e.waitUS);
            assert(false);
        }
        assert(run->hit() && front.active && !d.cmd && d.masterStarts==1 && !d.outputs &&
            d.peerChanges==(slot==3 ? 0:2) && d.board.reg(0x20e00)==0x10df);
        const auto &io=run->result.frontend.edge.io;
        assert(io.dcSet && io.dcReturned && io.proof());
        auto page=readPage(run,book);
        assert((run->header[28]>>32)==word && run->header[11]==40);
        if (file.is_open()) {
            file.write(reinterpret_cast<const char *>(page.get()),lr::words*8+65536*4);
            assert(file);
        }
        assert(front.release(&d,7,d,&d.board.available) && !front.active && !d.cmd);
    }
    printf("Disconnected ADC at %u MHz: 20 internal levels, trigger directions, restore and key isolation passed\n",band);
    }
}
