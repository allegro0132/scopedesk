#include "joint_input_bus.hpp"
#include "joint_pages.hpp"

// Run the endpoints on different simulated clocks. The receiver master
// must have shut down before the source can start its own event transfer.
template<unsigned slots=2> static void exercisePair(unsigned n,unsigned key,std::ofstream *file,unsigned issue=0,
                         unsigned failA=0,unsigned failB=0,unsigned requestB=0,bool mixed=false,unsigned option=0,
                         unsigned badRead=0,unsigned xorBits=0,unsigned interval=0,unsigned window=0,bool receiptsOnly=false,
                         unsigned receiver=457,bool readAll=false) {
    topaz::record::Holdoff holdoff{interval};
    topaz::record::Origin origin{option};
    constexpr unsigned alternate=slots==4 ? 2:4;
    using Controller=std::conditional_t<slots==16,co::SixteenInputController,
        std::conditional_t<slots==8,co::EightInputController,std::conditional_t<slots==4,co::FourController,co::Controller>>>;
    constexpr unsigned wireWords=slots==16 ? unsigned(PXIeJointInputSixteenWords):
        slots==8 ? unsigned(PXIeJointInputEightWords):slots==4 ? unsigned(PXIeJointFourWords):co::words;
    const auto tag=uint64_t(ji::requestTag(slots)+option+4*interval+window*PXIeJointWindowUnit)<<40;
    auto cal=terminatedBands(withBands(fixture()));
    auto table=terminatedBands(withBands(fixture(500)));
    auto s=mixed ? frontCheck(cal,1000,300,50,175):frontCheck(cal,1000,300);
    auto t=mixed ? frontCheck(table,5000,20,50000,300):frontCheck(table,100,175);
    auto left=std::make_unique<Controller>();
    auto right=std::make_unique<Controller>();
    auto preview=std::make_unique<fast::Page>();
    auto phase=fast::Phase::fresh,other=phase;
    if (file) {
        auto save=[&](const AnalogCal &c,const analog::Sweep &p,unsigned id) {
            const uint64_t preset[]={p.profile.rangeMV,p.profile.bandMHz};
            file->write(reinterpret_cast<const char *>(preset),sizeof preset);
            uint64_t meta[16]{};
            p.encode(meta,id);
            file->write(reinterpret_cast<const char *>(meta),sizeof meta);
            for (auto &f:p.frame) file->write(reinterpret_cast<const char *>(f.raw),sizeof f.raw);
            file->write(reinterpret_cast<const char *>(c.image),sizeof c.image);
            auto chip=std::make_unique<Chip>();
            auto trim=exercise(*chip,c,true);
            trim.encode(meta,id);
            file->write(reinterpret_cast<const char *>(meta),sizeof meta);
        };
        save(cal,s,456); save(table,t,receiver);
    }
    unsigned released=0;
    auto cleanup=[&](auto *pool,const auto &bus) {
        assert(!pool->cmd && !(bus.flags&ji::link::retained));
        ++released;
    };
    NaturalA a(s,key,n,slots);
    a.window=window;
    // Replay the non-echoing port as observed on A. Exercise both outcomes
    // for expiry and completed transfers in the origin matrix.
    a.echoMux=option==1 || n==1;
    a.time=a.board.time=1300000;
    a.board.expectedHoldoffTicks=holdoff.ticks();
    a.board.expectedPre=option ? 82498*option:160000;
    a.board.expectedPost=330001-a.board.expectedPre;
    assert(a.board.expectedPre==origin.lead() && a.board.expectedPost==origin.trail());
    auto &e=left->endpoint;
    assert(left->begin(phase,456));
    co::Request request{tag|(uint64_t(key)<<8)|2,slots};
    assert((!co::Request{request.wire,alternate}.accepts(true)));
    assert(request.accepts(true) && !request.accepts(false));
    assert(e.acquire(&a,7,a,&a.board.available,true,&cal,&s,a.page,a.page+1,a,cleanup,request,
                     a.page+2,a.page+3,preview.get(),456));
    if (e.records()!=n || e.expired!=(n<slots))
        std::fprintf(stderr,"input train %u requested %u/%u origin %u holdoff %u, recorded %u\n",key,n,slots,option,interval,e.records());
    assert(released==1 && e.natural && e.expired==(n<slots) && e.records()==n);
    const auto &h=e.exporter;
    NaturalB b(n,slots);
    b.entry=receiver;
    b.waitGrants=receiver==458 ? 20:0;
    b.window=window;
    b.time=b.board.time=1270000;
    b.board.expectedPre=a.board.expectedPre;
    b.board.expectedPost=a.board.expectedPost;
    b.serial.spanMV=t.profile.rangeMV; b.serial.bandMHz=t.profile.bandMHz;
    if (mixed) {b.serial.span1MV=50000;b.serial.band1MHz=300;}
    b.serial.loadMask=requestB>>26;
    b.prepared=true;
    b.preview=preview.get();
    b.problem=issue;
    b.badRead=badRead;
    b.xorBits=xorBits;
    b.canEnter=h.armed.opened+200;
    b.canRestore=(h.masterOff ? h.masterOff:h.end)+135000;
    b.stopAt=(n==slots ? h.finishTicket:h.observed)+200;
    b.lineRemoved=h.finishTicket+200;
    for (unsigned i=0;i<slots;++i) b.board.incoming[i]=i<n ? a.inputEdge[i]:UINT64_MAX;
    assert(right->begin(other,receiver));
    auto &z=right->endpoint;
    bool ok=z.acquire(&b,7,b,&b.board.available,false,&table,&t,b.gates,b.gates+1,b,cleanup,
                       {tag|3|(requestB ? (uint64_t(requestB|0x80000000u)<<8):0),slots},b.gates+2,b.gates+3,preview.get(),receiver);
    assert(!b.cmd && released==2 && !b.board.txWrites && !b.board.arm);
    if (badRead) {
        assert(!ok && !z.ready() && b.statusReads>=badRead);
        if (badRead==1) assert(!b.board.armed && !PXIeWaiting(b.gates));
        if (n!=slots || badRead<=3) assert(!b.grants && !b.grantsIssued);
        return;
    }
    if (issue) {
        assert(!ok && !z.ready());
        if (issue!=17) assert(!b.grants);
        return;
    }
    if (!ok) {
        const auto &r=z.sink.control;
        std::fprintf(stderr,"wait %u hold %u pos %u, B count %llu, after %llu, flags %x raw latch bias %llu\n",
            window,interval,option,(unsigned long long)r.raw,(unsigned long long)r.afterRaw,z.timing.flags,
            (unsigned long long)(z.observation.latched-z.sink.armed));
        std::fprintf(stderr,"B failed %u stage %u flags %x err %u at %x phase %u front %u at %x clocks %llu %llu %llu %llu %llu\n",
            n,z.sink.stage,r.flags,unsigned(r.error),r.errorAt,z.front.phase,z.front.failure,z.front.at,
            (unsigned long long)b.time,(unsigned long long)h.startTicket,(unsigned long long)b.stopAt,
            (unsigned long long)z.observation.waiting,(unsigned long long)z.observation.noticed);
    }
    assert(ok && z.front.complete && z.natural && z.expired==e.expired && z.records()==n);
    assert(e.origin==origin && z.origin==origin);
    assert(a.board.holdoffWrites==1 && b.board.holdoffWrites==1 && b.board.expectedHoldoffTicks==0);
    assert(e.holdoff.code==interval && z.holdoff.code==interval && z.observation.holdoff.code==interval);
    assert(e.window==window && z.window==window && z.observation.window==window);
    assert(ji::agrees(a.page,origin,holdoff,slots,window) && ji::agrees(b.gates,origin,holdoff,slots,window));
    for (unsigned w=0;w<=3;++w) if (w!=window) {
        assert(!ji::agrees(a.page,origin,holdoff,slots,w));
        assert(!ji::agrees(b.gates,origin,holdoff,slots,w));
    }
    if (slots>2 || interval || option || window) {
        assert(a.page[5].waiting==b.gates[5].waiting && a.page[5].waiting==ji::expected(origin,holdoff,slots,window));
        assert(!ji::agrees(a.page,origin,holdoff,alternate));
        assert(!ji::agrees(a.page,{option%3+1}));
    }
    assert(z.preset()==(requestB ? requestB:t.profile.key()));
    const uint32_t evidence=mixed ? z.preset():requestB;
    assert(z.front.heldWords[0]==pxieTomicListenerWord(evidence,PXIeStampAPI,0));
    assert(z.front.heldWords[1]==pxieTomicListenerWord(evidence,PXIeStampAPI,1));
    assert((uint32_t(z.front.words[4])>>16)==pxieTomicSweepProof(t.profile.key(),PXIeStampAPI,(requestB>>24)&3u,requestB>>26));
    if (b.serial.loadMask) {
        const auto word=0xc03u^b.serial.loadMask;
        assert(z.observation.load==b.serial.loadMask && z.observation.status==word && z.sink.control.status==word);
        assert(z.front.readyStatus==word && z.front.releasedStatus==0xc03 && b.statusReads==(n==slots ? 5u:4u));
        assert((z.front.words[7]>>48)==0xc03 && ((z.front.words[7]>>16)&65535)==word);
    }
    assert(h.armed.opened<=z.observation.waiting && z.observation.waiting<=h.armed.confirmed);
    assert(z.sink.finishedAt<=h.returned.confirmed);
    if (n<slots) {
        assert(h.observed<=z.observation.noticed && z.observation.latched<=z.observation.stopIssued);
        assert(z.observation.stopIssued<=z.observation.stopChecked && z.observation.stopChecked<=z.sink.barrierOpen);
        assert(z.sink.barrierOpen<=h.stopAck && h.stopAck<=h.released && h.finishTicket<=z.sink.barrierConfirmed);
    } else assert(h.released<=z.observation.noticed && !z.observation.stopIssued && !h.stopAck);
    assert(e.edge.fixedRoute() && e.edge.active.route==(a.echoMux?0x6000fu:0u));
    assert(e.edge.issuedRX==0x200148 && e.edge.issuedMux==0x6000f);
    e.edge.issuedMux^=1;
    assert(!e.edge.fixedRoute());
    e.edge.issuedMux^=1;
    e.edge.before.route=15;
    assert(!e.edge.fixedRoute());
    e.edge.before.route=0;
    e.edge.after.route=15;
    assert(!e.edge.fixedRoute());
    e.edge.after.route=0;
    assert(e.edge.fixedRoute());
    assert(z.front.after.opened<=h.returned.confirmed && h.end<=z.front.after.confirmed);
    assert(h.masterOff<=z.front.after.confirmed && !b.serial.cap[0] && !b.serial.cap[1]);
    if (n<slots) {
        assert(!a.masterStarts && !b.grantsIssued && !z.sink.masterRequested && !h.masterOn);
        for (auto p:{left.get(),right.get()}) {
            uint64_t words[16]{};
            auto &state=p==left.get() ? phase:other;
            assert(p->bootstrap(state,*preview,words) && state==fast::Phase::committed);
            assert(words[0]==topaz::dma::pair(PXIeStampAPI,topaz::record::timedMarker(holdoff.tag(origin.marker(ji::failure(slots))),window)) && words[11]==n && words[7]==origin.before());
            assert(!p->pages.delivered() && !p->pages.accepted() && !p->pages.mayRead(p->entry,1));
            assert(!p->endpoint.ready() && !p->endpoint.complete() && !p->endpoint.transfers());
            assert(!p->commit(state,*preview,p->entry,Controller::pageCount+1,words));
            if (file) file->write(reinterpret_cast<const char *>(preview.get()),8*wireWords);
        }
        return;
    }
    assert(a.masterStarts==1 && b.grantsIssued==1 && h.masterOn>=z.sink.masterReleased);
    auto &x=e.timing,&y=z.timing;
    if (window) {
        fast::Segmented<slots,true> send{};
        fast::Segmented<slots,false> receive{};
        assert(send.parse(x.events,x.changed,e.edge.bounds,origin,nullptr,window));
        assert((receive.template parse<true,false,false,true>(y.events,y.changed,{},origin,nullptr,window)));
        assert(x.observed==40*slots && y.observed==32*slots && x.left==8 && y.left==8*(slots+1));
        for (unsigned i=0;i<slots;++i) {
            assert(send.at(i)->tdc && !receive.at(i)->tdc);
            for (unsigned j=i+1;j<slots;++j) {
                const auto delta=send.at(j)->reference-send.at(i)->reference;
                assert(delta==receive.at(j)->reference-receive.at(i)->reference);
                assert(delta>=uint64_t(j-i)*holdoff.ticks());
            }
        }
        if (receiptsOnly) {
            // Preserve both complete headers including their physical event
            // words. This path never requests a waveform or commits a page.
            assert(file && !failA && !failB);
            for (auto p:{left.get(),right.get()}) {
                uint64_t receipt[16]{};
                auto &state=p==left.get() ? phase:other;
                assert(p->bootstrap(state,*preview,receipt));
                assert(receipt[3]==wireWords && receipt[11]==slots && !p->endpoint.transfers());
                file->write(reinterpret_cast<const char *>(preview.get()),8*wireWords);
            }
            return;
        }
        if (!file && !failA && !failB && !readAll) return;
        if constexpr (slots==2) {
            fast::Pair source{},dest{};
            for (unsigned i=0;i<slots;++i) {
                source.record[i]=*send.at(i);
                dest.record[i]=*receive.at(i);
            }
            readSlots(*left,phase,source,file,failA);
            if (!failA) readSlots(*right,other,dest,file,failB);
        } else {
            readSlots(*left,phase,send,file,failA);
            if (!failA) readSlots(*right,other,receive,file,failB);
        }
        return;
    }
    if constexpr (slots>2) {
        fast::CoupledTrain<slots> index{};
        assert(index.template parse<false>(x.events,x.changed,e.edge.bounds,y.events,y.changed,origin));
        assert(x.observed==40*slots && y.observed==32*slots && x.left==8 && y.left==8*(slots+1));
        assert(z.sink.control.changes==8 && z.observation.extraCount>0 && z.observation.extraCount<=4*slots-8);
        assert((z.observation.extra[z.observation.extraCount-1]&255)==10);
        for (unsigned i=0;i<slots;++i) {
            for (unsigned j=i+1;j<slots;++j) assert(index.gap(i,j).valid());
            // Moving either reference alone fails pair verification.
            auto broken=y;
            broken.events[i*4+1]+=2;broken.events[i*4+2]+=2;broken.events[i*4+3]+=2;
            fast::CoupledTrain<slots> wrong{};
            assert(!wrong.template parse<false>(x.events,x.changed,e.edge.bounds,broken.events,y.changed,origin));
        }
        for (unsigned j=0;j<=4;++j) if (j!=option) {
            fast::CoupledTrain<slots> wrong{};
            assert(!wrong.template parse<false>(x.events,x.changed,e.edge.bounds,y.events,y.changed,{j}));
        }
        if (!file && !failA && !failB && !readAll) return;
        readSlots(*left,phase,*index.sender(),file,failA);
        if (!failA) readSlots(*right,other,*index.receiver(),file,failB);
    } else {
        fast::CoupledIndex index;
        assert(index.parse(x.events,x.changed,e.edge.bounds,y.events,y.changed,origin) && index.sameSpacing());
        for (unsigned q=0;q<=4;++q) if (q!=option) {
            fast::CoupledIndex reject;
            assert(!reject.parse(x.events,x.changed,e.edge.bounds,y.events,y.changed,{q}));
            fast::Receiver digital;
            assert(!digital.parse(y.events,y.changed,{q}));
            fast::Pair analog;
            assert(!analog.parse(x.events,x.changed,e.edge.bounds,{q}));
        }
        if (interval) {
            auto shifted=z.timing;
            auto &t=shifted.events;
            for (int side=1;side>=-2;--side) {
                uint64_t drop=t[5]-t[1]-(holdoff.ticks()+side);
                assert(drop<(1ull<<32));
                t[5]-=drop;
                t[6]-=drop;
                t[7]-=drop;
                fast::Receiver layout;
                assert(layout.parse(t,shifted.changed,origin));
                assert(z.observation.valid(z.sink,shifted)==(side>=-1));
            }
        }
        readSlots(*left,phase,index.source,file,failA);
        if (!failA) readSlots(*right,other,index.receiver.slots,file,failB);
    }
}

static void four(std::ofstream *file=nullptr) {
    constexpr unsigned choices[]={512,544,547|(2u<<10)};
    for (unsigned k=0;k<=3;++k) for (unsigned pos=0;pos<=3;++pos) {
        for (unsigned n=0;n<=4;++n) {
            auto *save=(k==1 && pos==2) ? file:nullptr;
            exercisePair<4>(n,choices[n%3],save,0,0,0,0,false,pos,0,0,k);
        }
    }
    const auto a=pxieTomicSweepKey(pxieTomicLivePreset(1000,300),pxieTomicLivePreset(50,175),PXIeStampAPI);
    const auto b=pxieTomicSweepKey(pxieTomicLivePreset(5000,20),pxieTomicLivePreset(50000,300),PXIeStampAPI);
    const auto send=pxieTomicRingKey(a,-2,1,1,2);
    const auto hear=pxieTomicRingKey(b,0,-2,2,1);
    const unsigned key=(send&0xfff0000u)|547u|(2u<<10);
    for (unsigned n=0;n<=4;++n) exercisePair<4>(n,key,nullptr,0,0,0,hear,true,1);
    for (unsigned bad=1;bad<=17;++bad)
        exercisePair<4>(4,key,nullptr,bad,0,0,hear,true,2);
    for (unsigned n=0;n<4;++n) for (unsigned bad:{1u,2u,3u,5u,9u,11u,15u,17u,18u,19u})
        exercisePair<4>(n,512,nullptr,bad);
    for (unsigned seq:{1u,690u,1379u,2756u}) exercisePair<4>(4,544,nullptr,0,seq);
    exercisePair<4>(4,512,nullptr,0,0,2068);
    for (unsigned pos=0;pos<4;++pos) {
        const auto illegal=(uint64_t(PXIeJointFourTag+pos+16)<<40)|3;
        assert((!co::Request{illegal,4}.accepts(false)));
        assert((!co::Request{illegal}.accepts(false)));
    }
    std::puts("Four shared inputs: 16 trigger positions and holdoffs, all 4 partial stops, split front ends, 62 faults");
}
template<unsigned slots> static void train(std::ofstream *file) {
    static_assert(slots==8 || slots==16);
    constexpr unsigned choices[]={512,544,547|(2u<<10)};
    unsigned waits=0,rejected=0;
    for (unsigned k=0;k<=4;++k) for (unsigned pos=0;pos<=3;++pos) {
        const bool allowed=slots==8 ? k<=2:k==0;
        const auto prefix=uint64_t(ji::requestTag(slots)+pos+4*k)<<40;
        for (unsigned m:{2,4,8,16}) {
            const co::Request a{prefix|(uint64_t(512)<<8)|2,m},b{prefix|3,m};
            assert(a.accepts(true)==(allowed && m==slots) && !a.accepts(false));
            assert(b.accepts(false)==(allowed && m==slots) && !b.accepts(true));
            if (m!=slots || !allowed) ++rejected;
        }
        if (!allowed) continue;
        for (unsigned n=0;n<=slots;++n) {
            auto *save=(k==(slots==8 ? 2u:0u) && pos==(slots==8 ? 1u:3u)) ? file:nullptr;
            exercisePair<slots>(n,choices[n%3],save,0,0,0,0,false,pos,0,0,k);
            ++waits;
        }
    }
    std::printf("Shared hardware input %u records, %u quiet/partial/complete outcomes, %u rejected pairs\n",slots,waits,rejected);
}
template<unsigned slots> static void extended(unsigned window,std::ofstream *file,bool receiptsOnly=false) {
    const unsigned top=slots==16 ? (window==1 ? 2u:3u):(slots==8 && window==1) ? 3u:4u;
    unsigned runs=0,rejected=0;
    for (unsigned k=0;k<=5;++k) for (unsigned pos=0;pos<=3;++pos) {
        for (unsigned w:{window,3u,7u}) {
            const uint64_t tag=uint64_t(ji::requestTag(slots)+pos+4*k+w*PXIeJointWindowUnit)<<40;
            for (unsigned m:{2,4,8,16}) {
                const co::Request a{tag|(uint64_t(512)<<8)|2,m},b{tag|3,m};
                const bool valid=w==window && m==slots && k<=top;
                assert(a.accepts(true)==valid && b.accepts(false)==valid);
                assert(!a.accepts(false) && !b.accepts(true));
                rejected+=!valid;
            }
        }
        if (k>top) continue;
        for (unsigned n=0;n<=slots;++n) {
            auto *save=(receiptsOnly || (k==top && pos==(window==1 ? 1u:3u))) ? file:nullptr;
            exercisePair<slots>(n,window==1 ? 547:544,save,0,0,0,0,false,pos,0,0,k,window,receiptsOnly);
            ++runs;
        }
    }
    std::printf("Shared wait %u ms %u records, %u outcomes, %u wrong or obsolete requests rejected\n",
                window*100,slots,runs,rejected);
}
int main(int argc,char **argv) {
#ifdef PXIE_TEST_JOINT_BLOCKS
    if (argc==2 && !std::strcmp(argv[1],"--blocks-check")) {
        // Full native trains, including acquisition cleanup and exact page
        // counts. Don't write them to disk merely to exercise the driver.
        exercisePair<4>(4,515,nullptr,0,0,0,0,false,0,0,0,0,0,false,457,true);
        exercisePair<8>(8,544,nullptr,0,0,0,0,false,0,0,0,0,0,false,457,true);
        exercisePair<16>(16,515,nullptr,0,0,0,0,false,0,0,0,0,0,false,457,true);
        for (unsigned failure:{1u,2u,61u,240u}) exercisePair<4>(4,515,nullptr,0,failure);
        exercisePair<4>(4,515,nullptr,0,0,181);
        return 0;
    }
#endif
    if ((argc==3 || argc==4) && !std::strcmp(argv[1],"--modules")) {
        std::ofstream stream(argv[2],std::ios::binary);
        assert(stream.good());
        for (unsigned n:{0,1,2}) exercisePair(n,515,&stream);
        assert(stream.good());
        if (argc==4) {
            // A second device sees the exact same transmitter events and
            // waits for the first receiver before returning its own journal.
            std::ofstream second(argv[3],std::ios::binary);
            assert(second.good());
            for (unsigned n:{0,1,2}) exercisePair(n,515,&second,0,0,0,0,false,0,0,0,0,0,false,458);
            assert(second.good());
        }
        return 0;
    }
    if (argc==3 && !std::strcmp(argv[1],"--plans")) {
        std::ofstream stream(argv[2],std::ios::binary);
        assert(stream.good());
        for (unsigned w:{1,2}) {
            extended<2>(w,&stream,true);
            extended<4>(w,&stream,true);
            extended<8>(w,&stream,true);
            extended<16>(w,&stream,true);
        }
        stream.close();
        assert(stream.good());
        return 0;
    }
    if ((argc==2 || argc==3) && !std::strcmp(argv[1],"--extended")) {
        std::ofstream stream;
        if (argc==3) {stream.open(argv[2],std::ios::binary);assert(stream.good());}
        for (unsigned w:{1,2}) {
            extended<2>(w,nullptr); extended<4>(w,nullptr); extended<8>(w,nullptr);
            extended<16>(w,w==2 && argc==3 ? &stream:nullptr);
        }
        if (argc==3) {stream.close();assert(stream.good());}
        return 0;
    }
    if ((argc==2 || argc==3) && (!std::strcmp(argv[1],"--eight") || !std::strcmp(argv[1],"--sixteen"))) {
        std::ofstream out;
        if (argc==3) {out.open(argv[2],std::ios::binary);assert(out.good());}
        if (!std::strcmp(argv[1],"--eight")) train<8>(argc==3 ? &out:nullptr);
        else train<16>(argc==3 ? &out:nullptr);
        if (argc==3) {out.close();assert(out.good());}
        return 0;
    }
    if ((argc==2 || argc==3) && !std::strcmp(argv[1],"--four")) {
        if (argc==2) four();
        else {
            std::ofstream out(argv[2],std::ios::binary);
            assert(out.good());
            four(&out);
            out.close();
            assert(out.good());
        }
        return 0;
    }
    unsigned option=0,interval=0;
    if (argc==3) {
        if (!std::strcmp(argv[2],"--hold")) {option=2;interval=4;}
        for (unsigned j=1;j<=3;++j)
            if ("--pre"+std::to_string(j*25)==argv[2]) option=j;
    }
    if (argc==3 && (!std::strcmp(argv[2],"--mixed") || option)) {
        std::ofstream out(argv[1],std::ios::binary);
        assert(out.good());
        const auto a=pxieTomicSweepKey(pxieTomicLivePreset(1000,300),pxieTomicLivePreset(50,175),PXIeStampAPI);
        const auto b=pxieTomicSweepKey(pxieTomicLivePreset(5000,20),pxieTomicLivePreset(50000,300),PXIeStampAPI);
        const auto send=pxieTomicRingKey(a,-2,1,1,2);
        const auto hear=pxieTomicRingKey(b,0,-2,2,1);
        const unsigned key=(send&0xfff0000u)|547u|(2u<<10);
        PXIeTomicPosition check{};
        assert(send && hear && !pxieTomicListenerSetting(hear,PXIeJointSweepAPI-1,&check));
        assert(!pxieTomicListenerSetting(b,PXIeStampAPI,&check));
        assert(!pxieTomicListenerSetting(hear|(2u<<26),PXIeStampAPI,&check));
        assert(pxieTomicListenerSetting(hear,PXIeStampAPI,&check));
        for (unsigned n=0;n<=2;++n)
            exercisePair(n,n==0 ? 512:n==1 ? 544:key,&out,0,0,0,n==0 ? 0:hear,true,option,0,0,interval);
        out.close();
        assert(out.good());
        for (unsigned fault:{2u,12u,17u}) exercisePair(2,key,nullptr,fault,0,0,hear,true);
        exercisePair(2,key,nullptr,0,1,0,hear,true);
        exercisePair(2,key,nullptr,0,0,696,hear,true);
        std::puts("Shared split front: both expiries, 4 slots, 212 pages, 5 interrupted runs");
        return 0;
    }
    assert(argc==1 || argc==2);
    for (unsigned j=0;j<256;++j) {
        auto prefix=uint64_t(PXIeJointInputTag+j)<<40;
        assert(co::Request{prefix|(512ull<<8)|2}.accepts(true)==(j<20));
        assert(co::Request{prefix|3}.accepts(false)==(j<20));
    }
    for (unsigned pair=0;pair<20;++pair) {
        topaz::record::Origin at{pair%4};
        topaz::record::Holdoff hold{pair/4};
        PXIeBarrier gate[6]{};
        if (pair) assert(ji::notice(gate+5,ji::expected(at,hold)));
        for (unsigned other=0;other<20;++other)
            assert(ji::agrees(gate,{other%4},{other/4})==(pair==other));
        PXIeCancel(gate+5);
        assert(!ji::agrees(gate,at,hold) && !ji::fresh(gate,at,hold));
        if (hold.code) for (unsigned n=0;n<=2;++n)
            exercisePair(n,515,nullptr,0,0,0,0,false,at.code,0,0,hold.code);
    }
    std::puts("Shared holdoff: 48 outcomes, 400 timing comparisons, B always zero delay");
    for (unsigned option=1;option<=3;++option) {
        PXIeBarrier gates[6]{};
        assert(ji::fresh(gates,{option}) && ji::notice(gates+5,ji::expected({option})));
        assert(!ji::fresh(gates,{option}) && ji::agrees(gates,{option}));
        PXIeCancel(gates+5);
        assert(!ji::agrees(gates,{option}));
        for (unsigned n=0;n<=2;++n) exercisePair(n,515,nullptr,0,0,0,0,false,option);
    }
    for (uint64_t key=0;key<8192;++key) for (unsigned mask=0;mask<17;++mask) {
        uint64_t v=(key|(uint64_t(mask)<<24));
        auto q=ji::tag|(v<<8);
        assert(co::Request{q|2}.accepts(true)==bool(pxieInputKeyValid(v,PXIeStampAPI)));
        assert(co::Request{q|3}.accepts(false)==!v);
        assert(!co::Request{q|2}.accepts(false) && !co::Request{q|3}.accepts(true));
        assert(!co::Request{(q^(1ull<<45))|2}.accepts(true));
    }
    std::ofstream stream;
    if (argc>1) stream.open(argv[1],std::ios::binary);
    const auto preset=pxieTomicLivePreset(100,175);
    const unsigned listener[]={0,pxieTomicManualKey(preset,-1,-4,1,1),pxieTomicManualKey(preset,2,-1,2,2)};
    assert(listener[1] && listener[2]);
    unsigned failures=0;
    for (unsigned selected:{listener[1],listener[2],unsigned(pxieTomicManualKey(preset,0,0,3,3))}) {
        for (unsigned n=0;n<=2;++n) for (unsigned index=1;index<=(n==2 ? 5u:4u);++index) {
            for (unsigned mask:{1u,2u,3u,0x100u,0x400u,0x800u,0x20000u}) {
                exercisePair(n,515,nullptr,0,0,0,selected,false,0,index,mask);
                ++failures;
            }
        }
    }
    assert(failures==273);
    std::puts("B termination: 273 status faults, all rejected");
    for (unsigned mode=1;mode<=3;++mode)
        for (unsigned records=0;records<=2;++records)
            exercisePair(records,93913600u|(mode<<10),nullptr,0,0,0,listener[2]);
    for (unsigned i=0;i<=2;++i)
        exercisePair(i,i==0?512:i==1?12:93913600,argc==2?&stream:nullptr,0,0,0,listener[i]);
    for (auto mask:{0u,1u,2u,3u}) for (auto ac:{0u,1u,2u,3u}) {
        const auto held=pxieTomicManualKey(preset,-4,4,ac,mask);
        const auto q=ji::tag|3|(uint64_t(held|0x80000000u)<<8);
        assert(held && co::Request{q}.accepts(false) && !co::Request{q}.accepts(true));
        for (unsigned bit:{28u,29u,30u,31u}) assert(!co::Request{q^(1ull<<(8+bit))}.accepts(false));
        PXIeTomicPosition ref{};
        assert(!pxieTomicListenerSetting(held,PXIeListenerPathAPI-1,&ref));
        assert(!pxieTomicListenerWord(held,PXIeStampAPI,2));
        for (unsigned n=0;n<2;++n) exercisePair(n,512,nullptr,0,0,0,held);
    }
    assert(!co::Request{ji::tag|3|(uint64_t(preset|0x80000000u)<<8)}.accepts(false));
    if (argc==2) { stream.close();assert(stream.good()); }
    for (unsigned k:{2u,4u,5u,6u,7u,9u,10u,11u,12u,13u,14u,15u,16u,17u})
        for (unsigned n=0;n<=2;++n) exercisePair(n,515,nullptr,k,0,0,listener[2]);
    exercisePair(2,515,nullptr,0,1);
    exercisePair(2,515,nullptr,0,0,696);
    std::puts("Shared input: both timeouts, 212 pages, 32 listener holds, two endpoint profiles and 44 faults passed");
}
