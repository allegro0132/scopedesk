#include "segment_bus.hpp"
#include "trim_bus.hpp"
#include <cstdio>
#include <fstream>
#include <type_traits>

template<unsigned N>
uint64_t request(unsigned key,rec::Origin pos,unsigned n,rec::Holdoff hold={}) {
    return pair(key,(N==2 ? 0:N==16 ? 12:N)|(hold.code<<4)|(pos.code<<8)|((n ? PXIeInputArmBase+n:0u)<<16));
}

// Each command gets a new client and a new mapping. Only the service lease
// and the simulated read-only state of the stopped device survive a close.
template<unsigned N>
void expires(passive::Lease &lease,const AnalogCal &cal,const analog::Sweep &s,unsigned key,
             unsigned id,rec::Origin pos,unsigned n,unsigned trouble=0,rec::Holdoff hold={}) {
    using C=passive::InputController<N>;
    auto run=std::make_unique<C>();
    auto page=std::make_unique<seg::Page>();
    auto chip=std::make_unique<SegmentsBus<N>>(s,key);
    auto &d=*chip;
    d.incoming=0;
    d.board.expectedPre=pos.lead();
    d.board.expectedHoldoffTicks=hold.ticks();
    d.board.expectedPost=pos.trail();
    d.previous=n>1;
    d.progress=n%2==0 ? lease.nextCursor:0;
    d.defect=trouble;
    uint64_t answer[16]{},old[16]{};
    const auto token=request<N>(key,pos,n,hold);
    if (n>1) {
        assert(lease.renewable() && lease.query(id,old));
        assert(!lease.permits(PXIeManualBegin) && !lease.permits(PXIeJointBegin));
        for (unsigned bit=0;bit<64;++bit) {
            assert(!run->begin(lease,id,token^(1ull<<bit)));
            assert(lease.query(id,answer) && !std::memcmp(old,answer,sizeof old));
        }
        assert(!run->begin(lease,id+1,token) && !run->begin(lease,id,request<N>(key,pos,0)));
        auto invalid=lease;
        invalid.nextCursor^=8;
        assert(!invalid.renewable() && !invalid.query(id,answer) && !run->begin(invalid,id,token));
        invalid=lease;
        invalid.receipt[10]=pair(1,1);
        assert(!invalid.renewable() && !invalid.query(id,answer) && !run->begin(invalid,id,token));
    }
    for (unsigned k=2;k<=5;++k) if (k!=n)
        assert(!run->begin(lease,id,request<N>(key,pos,k)));
    assert(lease.permits(PXIeInputBegin) && run->begin(lease,id,token) && !lease.nextCursor &&
           !lease.permits(PXIeInputBegin) && !lease.query(id,answer));
    unsigned releases=0;
    assert(!run->session.acquire(&d,7,d,&d.board.available,&cal,&s,key,d,[&](auto *,const auto &){++releases;}));
    const auto &out=run->session.outcome();
    const auto &e=out.frontend.edge;
    const auto &r=e.control;
    const bool ok=run->bootstrap(lease,*page,answer);
    assert(!d.cmd && !d.masterStarts && !d.grants && releases==1 && !d.board.steps && !d.board.pulses);
    if (trouble==8) {
        assert((key>>26) && !ok && d.board.armed==1 && !lease.nextCursor &&
               !lease.permits(PXIeInputBegin) && !lease.query(id,answer) &&
               lease.phase==passive::Phase::fault);
        return;
    }
    if (trouble>=1 && trouble<=4) {
        assert(!ok && !d.board.armed && !lease.nextCursor && !lease.permits(PXIeInputBegin) &&
               !lease.query(id,answer) && lease.phase==passive::Phase::fault);
        return;
    }
    const bool again=n<PXIeInputArmLimit && !trouble;
    if (!ok || again!=lease.renewable()) {
        std::fprintf(stderr,"renew %u x %u trouble %u error %u at %x flags %x status %u state %u seen %x "
            "count %llu raw %llu/%llu rx %x:%x mux %x:%x timing %x\n",n,N,trouble,unsigned(r.error),
            r.errorAt,r.flags,unsigned(out.status),r.state,r.seen,(unsigned long long)r.records,
            (unsigned long long)r.raw,(unsigned long long)r.afterRaw,e.before.input,e.after.input,
            e.before.route,e.after.route,out.timing.flags);
    }
    assert(ok && d.board.armed==1 && lease.phase==passive::Phase::expired &&
           lease.query(id,old) && !std::memcmp(answer,old,sizeof old) && run->wait.number==n);
    assert(lease.renewable()==again && lease.permits(PXIeInputBegin)==again &&
           bool(lease.nextCursor)==again && !lease.permits(PXIeInputCommit));
    assert(answer[0]>>32==(hold.tag(pos.marker(passive::SlotOutcome<N>::expiryMarker)) | (n<<4) |
                            (again ? unsigned(PXIeInputRenewable):0u)));
    assert(!run->begin(lease,id,token) && !run->bootstrap(lease,*page,answer));
}

template<unsigned N>
void run(const AnalogCal &cal,const analog::Sweep &s,unsigned key,unsigned input,std::ofstream *file,
         unsigned incoming,unsigned damage=0,unsigned scenario=0,unsigned fault=0,unsigned broken=0,rec::Origin pos={},unsigned corrupt=0,unsigned arm=0,rec::Holdoff hold={},passive::Lease *series=nullptr,unsigned window=0) {
    using C=passive::InputController<N>;
    using Phase=passive::Phase;
    using Outcome=passive::SlotOutcome<N>;
    using Small=typename seg::SlotReader<N>::Witness;
    using Large=typename seg::SlotReader<N>::Deep;
    const uint64_t id=456+input;
    auto save=[&](const auto &t) {
        if (file) {file->write(reinterpret_cast<const char *>(&t),sizeof t);assert(*file);}
    };
    auto chip=std::make_unique<SegmentsBus<N>>(s,key);
    auto &d=*chip;
    d.incoming=incoming;
    d.window=window;
    const unsigned lead[]={160000,82498,164996,247494};
    const unsigned trail[]={170001,247503,165005,82507};
    assert(pos.valid());
    d.board.expectedPre=lead[pos.code];
    assert(hold.valid(N,window));
    d.board.expectedHoldoffTicks=hold.ticks();
    d.board.expectedPost=trail[pos.code];
    d.damage=damage;
    d.scenario=scenario;
    d.fault=fault;
    d.shortArm=damage==16;
    auto control=std::make_unique<C>();
    auto session=&control->session;
    auto batch=&control->batch;
    auto page=std::make_unique<seg::Page>();
    passive::Lease temporary;
    auto &lease=series ? *series:temporary;
    const uint64_t previous=lease.nextReference;
    assert(!window || (!arm && !series && window<=2));
    const unsigned seriesBit=series ? unsigned(PXIeInputSeriesTag):window<<25;
    if (series) {
        assert(arm && arm<=4 && ((arm>1)==bool(previous)));
        if (previous) d.resumePair(previous,arm);
    } else for (unsigned j=1;j<arm;++j) expires<N>(lease,cal,s,key,unsigned(id),pos,j,0,hold);
    d.previous=arm>1;
    d.progress=lease.nextCursor;
    uint64_t out[16]{},token=request<N>(key,pos,arm,hold);
    if (series) {
        token|=16ull<<48;
        assert(passive::requestedSeries(token) && passive::requestedSlots(token)==N);
        for (unsigned upper=0;upper<16;++upper) {
            const auto probe=(token&~(15ull<<32))|(uint64_t(upper)<<32);
            if (upper && upper!=1 && upper!=4 && upper!=8 && upper!=12) assert(!passive::requestedSlots(probe));
            if (previous) assert(lease.accepts(id,probe)==(probe==token));
        }
        if (previous) {
            assert(lease.nextPair() && !lease.repeatable() && !lease.renewable());
            assert(!control->begin(lease,id+1,token));
            for (unsigned bit=0;bit<64;++bit) assert(!control->begin(lease,id,token^(1ull<<bit)));
            for (unsigned k=0;k<16;++k) if (k!=arm)
                assert(!control->begin(lease,id,(token&0xffffffffffffull)|(uint64_t(PXIeInputSeriesBase+k)<<48)));
            auto fake=lease;
            fake.nextReference=0;
            assert(!control->begin(fake,id,token));
            fake=lease;fake.receipt[13]^=uint64_t(3)<<32;
            assert(!control->begin(fake,id,token) && !fake.query(id,out));
        }
    }
    for (unsigned code=0;code<16;++code) {
        const unsigned max=N==1 || N==16 ? 0:N==2 ? 4:N==4 ? 3:2;
        const auto probe=request<N>(key,pos,arm,{code});
        assert(passive::requestedSlots(probe)==(code<=max ? N:0));
        if (code>max || (arm>1 && code!=hold.code))
            assert(!control->begin(lease,id,probe) && (arm>1 ? lease.resumable():lease.fresh()));
    }
    for (unsigned n:{0u,1u,2u,3u,4u,5u,6u,7u,8u,9u,10u,11u,12u,13u,14u,15u,80u,0xffffffffu}) {
        if (n==(N==2 ? 0:N==16 ? 12:N)) continue;
        assert(!control->begin(lease,id,pair(key,n)) && (arm>1 ? lease.resumable():lease.fresh()));
    }
    if constexpr (N==16) {
        for (unsigned j=1;j<=PXIeInputArmLimit;++j) {
            const auto repeat=request<N>(key,pos,j);
            assert(passive::requestedSlots(repeat)==16 && passive::requestedSlots(repeat|(16ull<<48))==16);
            const bool ordinal=j==(arm ? arm:1);
            assert(lease.accepts(id,repeat)==(ordinal && !previous));
            assert(lease.accepts(id,repeat|(16ull<<48))==(ordinal && (arm<=1 || series)));
        }
        assert(passive::requestedSlots(pair(key,16))==2); // legacy pair + 2500 us
        assert(!control->begin(lease,id,pair(key,16)) && (arm>1 ? lease.resumable():lease.fresh()));
    }
    if (window) {
        assert(!arm && !series);
        const unsigned last=N==1 ? 0:N<=4 ? 4:N==8 ? 2+window:1+window;
        const uint64_t prefix=uint64_t(0xa6a0+window)<<48;
        for (unsigned j=0;j<16;++j) {
            const auto test=request<N>(key,pos,0,{j})|prefix;
            assert(passive::requestedSlots(test)==(j<=last ? N:0));
            if (j>last) assert(!control->begin(lease,id,test) && lease.fresh());
        }
        const uint64_t selected=token|prefix;
        assert(passive::requestedSlots(selected)==N && passive::requestedWindow(selected)==window);
        token=selected;
        for (unsigned word=0xa6a0;word<0xa6b0;++word) {
            if (word==0xa6a1 || word==0xa6a2) continue;
            assert(!control->begin(lease,id,(token&0xffffffffffffull)|(uint64_t(word)<<48)));
        }
    }
    for (unsigned bit=42;bit<(arm || window ? 48u:64u);++bit)
        assert(!control->begin(lease,id,token|(1ull<<bit)) && (arm>1 ? lease.resumable():lease.fresh()));
    for (unsigned bit=28;bit<32;++bit)
        assert(!control->begin(lease,id,token|(1ull<<bit)) && (arm>1 ? lease.resumable():lease.fresh()));
    assert(!control->begin(lease,0,token) && !control->begin(lease,id,pair(0,N)));
    assert(control->begin(lease,id,token) && control->key==key && lease.target==N && control->owns(lease));
    assert(!control->begin(lease,id,token) && !lease.query(id,out) && !lease.permits(PXIeManualBegin));
    auto wrong=lease;
    wrong.wait.window=window ? 0:1;
    assert(!control->owns(wrong) && !control->bootstrap(wrong,*page,out));
    wrong=lease;
    wrong.wait.holdoff.code^=1;
    assert(!control->owns(wrong) && !control->bootstrap(wrong,*page,out));
    wrong=lease;
    wrong.origin.code^=1;
    assert(!control->owns(wrong) && !control->bootstrap(wrong,*page,out));
    wrong=lease;
    wrong.target=N==4 ? 8:4;
    assert(!control->owns(wrong) && !control->bootstrap(wrong,*page,out));
    const auto &result=session->outcome();
    uint64_t header[Outcome::wordCount]{};
    assert(!session->ready() && !batch->bind(*session,id) && !result.encode(header,id));
    bool released=false;
    auto stop=[&](auto *backend,const auto &r){
        assert(!released && backend==chip.get() && !d.cmd);
        if (!damage && !scenario && !fault && r.completed!=3)
            std::fprintf(stderr,"link %u/%u %u %u flags=%x motion=%u\n",
                unsigned(r.fault),unsigned(r.failedAt),r.prepared,r.completed,r.flags,incoming);
        released=true;
    };
    auto issue=[&]{return session->acquire(&d,7,d,&d.board.available,&cal,&s,control->key,d,stop);};
    const bool ok=issue();
    assert(released && !d.cmd && !d.board.steps && !d.board.pulses && d.board.armed<=1);
    const auto accesses=d.io+d.writes+d.board.access;
    assert(!issue() && accesses==d.io+d.writes+d.board.access);
    const bool failed=(damage && damage!=32) || scenario || fault;
    const Status expected=failed ? Status::failed : incoming==N ? Status::recorded:Status::expired;
    const auto &r=result.frontend.edge.control;
    const auto &t=result.timing;
    if (result.status!=expected) {
        std::fprintf(stderr,"N=%u got %u want %u partial=%u damage=%u scenario=%u fault=%u state=%u count=%llu control=%u phase=%u bus=%u timing=%x polls=%u adjusted=%u time=%u bytes=%u grants=%u\n",
            N,unsigned(result.status),unsigned(expected),incoming,damage,scenario,fault,r.state,
            (unsigned long long)r.records,unsigned(r.error),result.frontend.edge.stage,
            unsigned(t.bus.fault),t.flags,r.polls,result.serialAtArm,result.doneUS,t.observed,d.grants);
    }
    assert(result.status==expected && ok==session->ready() && ok==(expected==Status::recorded));
    if (failed) {
        if (window) {
            if (damage==17) assert(d.masterStarts==1 && t.observed==40*N);
            else assert(!d.masterStarts && !d.grants);
        }
        assert(!result.encode(header,id) && !batch->bind(*session,id));
        assert(!control->bootstrap(lease,*page,out) && lease.phase==Phase::fault);
        assert(!lease.query(id,out) && !lease.permits(PXIeInputBegin));
        return;
    }
    assert(d.board.holdoffWrites==1 && d.board.reg(0x201cc)==hold.ticks());
    assert(t.bus.completed==3);
    assert(result.encode(header,id) && !result.encode(header,0));
    assert(d.board.reg(0x21010)==536870912 && d.board.reg(0x21014)==536870912/N);
    assert(d.board.reg(0x202a0)==N && d.board.armed==1);
    assert(!batch->bind(*session,id,true) && !batch->bind(*session,0));
    assert(control->bootstrap(lease,*page,out) && !control->bootstrap(lease,*page,out));
    assert(!std::memcmp(header,out,sizeof out) && !std::memcmp(page.get(),header,sizeof header));
    const auto *raw=reinterpret_cast<const unsigned char *>(page.get());
    for (size_t i=sizeof header;i<sizeof *page;++i) assert(!raw[i]);
    save(header);
    if (window) {
        const unsigned budget=window==1 ? 100000:200000;
        assert(header[8]>>48==budget/80 && ((header[8]>>32)&65535)==r.polls &&
               r.polls<=81 && r.polls>1 && result.wait.window==window && !lease.resumable());
        assert(result.doneUS>=budget*9/10 && (ok ? result.doneUS<budget:
               (result.doneUS>=budget && result.doneUS<budget+10000)));
        if (!ok) {
            assert(header[9]>>32==(damage==32 ? 0x80000000u:window==1 ? 1000000064u:2000000064u));
            auto copy=lease;
            copy.receipt[8]^=1ull<<48;
            assert(!copy.query(id,out));
            copy=lease;
            copy.wait.window=0;
            assert(!copy.query(id,out));
        }
    }
    if (!ok) {
        assert(!d.masterStarts && !d.grants && result.noTransfer() && !batch->bind(*session,id));
        const bool again=!series && arm && arm<PXIeInputArmLimit && !incoming;
        assert(lease.renewable()==again && lease.permits(PXIeInputBegin)==again);
        assert(header[0]>>32==(seriesBit|hold.tag(pos.marker(Outcome::expiryMarker))|(arm<<4)|(again ? 128u:0u)) && r.records==incoming && r.afterRecords==incoming);
        assert(lease.phase==Phase::expired && lease.query(id,out) && !lease.permits(PXIeInputPage));
        assert(!lease.query(id+1,out) && !std::memcmp(header,out,sizeof out));
        lease.wait.holdoff.code^=1;
        assert(!lease.query(id,out));
        lease.wait.holdoff.code^=1;
        lease.origin.code^=1;
        assert(!lease.query(id,out));
        lease.origin.code^=1;
        lease.target=N==2 ? 4:2;
        assert(!lease.query(id,out));
        for (unsigned j=16;j<Outcome::wordCount;++j) assert(!header[j]);
        return;
    }
    assert(result.received() && d.masterStarts==1 && d.grants==1 && d.confirm==2);
    assert(header[0]>>32==(seriesBit|hold.tag(pos.marker(Outcome::successMarker))|(arm<<4)) && !batch->bind(*session,0));
    assert(!batch->bind(*session,id) && lease.phase==Phase::reading && !lease.query(id,out));
    if (series) {
        assert(!lease.resumable() && !lease.permits(PXIeInputBegin));
        assert(t.previousReference==previous && t.repeatedAnalog==bool(previous));
        const unsigned retained=d.priorRecords ? 1u+unsigned(__builtin_ctz(N)):0;
        assert(header[48+5*N]==(previous|(uint64_t(retained)<<61)));
        assert(r.resumedInputDepth==(previous && N!=2 ? N:0));
        assert(!previous || t.eventValue(2)>=previous+PXIeCrossPostTicks);
    }
    assert(t.observed==40*N && t.changed==5*N && t.left==8);
    seg::Segmented<N,true> index;
    assert(index.parse(t.events,t.changed,result.frontend.edge.bounds,pos,nullptr,window));
    if (window) {
        if (!file) {
            const auto &bounds=result.frontend.edge.bounds;
            std::printf("DELAY %u %u %u %u %u %u",window,N,pos.code,result.doneUS,bounds.minCode,bounds.maxCode);
            for (unsigned j=0;j<5*N;++j) std::printf(" %llu",(unsigned long long)t.events[j]);
            for (unsigned j=0;j<N;++j) std::printf(" %llu",(unsigned long long)index.at(j)->first);
            std::puts("");
        }
        const auto elapsed=index.at(0)->reference-index.at(0)->start;
        const auto tail=uint64_t(hold.ticks())*(N-1);
        const uint64_t expected=window==1 ? 7031250u:18906250u;
        const uint64_t end=window==1 ? 14218750u:29062500u;
        assert(elapsed==std::min(expected,end-tail));
        if (hold.code) for (unsigned j=1;j<N;++j)
            assert(index.at(j)->reference-index.at(j-1)->reference==hold.ticks());
        if (N==16 && window==2 && !hold.code) {
            seg::Segmented<N,true> original;
            assert(!original.parse(t.events,t.changed,result.frontend.edge.bounds,pos));
        }
    }
    for (unsigned code=0;code<=4;++code) if (code!=pos.code) {
        seg::Segmented<N,true> bad;
        assert(!bad.parse(t.events,t.changed,result.frontend.edge.bounds,{code}));
    }
    unsigned calls=0;
    auto get=[&](auto &wave) {
        auto *w=&wave;
        using W=std::remove_reference_t<decltype(wave)>;
        static_assert(std::is_same_v<W,Small> || std::is_same_v<W,Large>);
        const unsigned slot=w->slot,seek=w->seek;
        const bool resume=w->resuming;
        assert(!d.cmd && slot<N && seek%128==0 && resume==bool(previous || calls));
        if (++calls==broken) return false;
        SegmentWave data;
        data.second=input;
        data.corrupt=corrupt;
        data.center=index.at(slot)->first+8u*d.board.expectedPre;
        data.initial=data.payloadBytes=W::limit;
        data.stride=W::slotSpan;
        data.slot=slot; data.seek=seek;
        if (resume) data.reg(0x24800)=0x402;
        assert(w->begin());
        Test read(&data,7,data,data,w->bus,w);
        read.run(true);
        assert(w->qualified() && !data.cmd && data.completed==3 && data.grants==1 && data.seeks==3);
        return true;
    };
    constexpr unsigned pages=N*seg::Page::perSlot;
    for (unsigned sequence=1;sequence<=pages;++sequence) {
        assert(!batch->commit(id,sequence) && !batch->mayRead(id+1,sequence) &&
               !batch->mayRead(id,sequence+1) && !batch->mayRead(id,sequence-1));
        assert(!control->advance(lease,*page,id,sequence+1,out,get) &&
               !control->advance(lease,*page,id+1,sequence,out,get) &&
               !control->commit(lease,*page,id,sequence,out));
        if (!control->advance(lease,*page,id,sequence,out,get)) {
            assert(batch->aborted() && !session->complete());
            if (corrupt) {
                assert(!broken && sequence>1 && sequence<seg::Page::perSlot && session->fault()==seg::Fault::anchor);
            } else assert(broken==calls);
            const auto *p=reinterpret_cast<const uint8_t *>(page.get());
            for (unsigned i=0;i<sizeof *page;++i) assert(!p[i]);
            assert(lease.phase==Phase::fault && !lease.query(id,out) && !lease.permits(PXIeInputPage));
            assert(!control->advance(lease,*page,id,sequence,out,get) && !batch->commit(id,pages+1));
            return;
        }
        const auto &v=page->receipt;
        assert(!std::memcmp(out,v,sizeof out) && control->last.number==calls);
        assert(v[0]==header[0] && v[1]==id && v[2]==sequence && v[5]==calls &&
               v[9]==(sequence==pages) && v[10]==input && v[11]==!input && v[12]==key);
        if (previous)
            assert(v[13]==pair(arm,key) && v[14]==previous && v[15]==pair(0x3c076,d.priorRecords));
        for (unsigned i=0;i<v[3];++i) {
            const auto &packet=page->transfers[i];
            const auto &h=packet.header;
            const unsigned slot=(sequence-1)/seg::Page::perSlot;
            const unsigned frame=unsigned(h[2]>>32)%seg::Reader::frames;
            const auto detail=unsigned(packet.bus.details[0]>>32);
            typename seg::Segmented<N,true>::Location x{};
            assert(index.locate(slot,frame,unsigned(h[3]),x));
            assert(unsigned(h[7])==slot && h[5]==pair(x.seek-x.lower,x.length));
            assert(detail==(1u|(slot<<8)|((unsigned(h[5])/128)<<Small::seekShift)));
        }
        save(*page);
    }
    assert(!broken && !corrupt && session->complete() && !session->ready() && !batch->commit(id+1,pages+1));
    assert(page->receipt[6]==N*seg::bytes && session->framesRead()==689*N);
    assert(lease.phase==Phase::received && lease.permits(PXIeInputCommit) && !lease.query(id,out));
    assert(!control->commit(lease,*page,id,N==2 ? 54:107,out) && !control->commit(lease,*page,id+1,pages+1,out));
    assert(control->commit(lease,*page,id,pages+1,out) && out[9]==PXIeFullCommitted);
    assert(lease.phase==Phase::committed && batch->accepted() && !lease.repeatable() && !lease.renewable());
    assert(!control->commit(lease,*page,id,pages+1,out) && !control->advance(lease,*page,id,pages+1,out,get));
    assert(lease.query(id,out) && !std::memcmp(header,out,sizeof out) && !lease.query(id+1,out));
    auto stale=lease;
    stale.target=N==2 ? 4:2;
    assert(!stale.query(id,out));
    if (series) {
        assert(lease.nextPair()==(arm<4) && lease.permits(PXIeInputBegin)==(arm<4));
        if (arm<4) assert(lease.nextReference==t.eventValue(3,true));
        assert(!lease.permits(PXIeManualBegin) && !lease.accepts(id,token));
    }
    std::printf("%u segments input %u, %u time bytes, %u DMA reads, %u pages, %u seams\n",
                N,input,t.observed,calls,pages,N*(seg::count-1));
}

template<unsigned N>
void suite(unsigned input,std::ofstream *file,rec::Origin pos={},unsigned arm=0,rec::Holdoff hold={},bool series=false,unsigned window=0,bool checkEarlyInterval=false) {
    auto table=terminatedBands(withBands(fixture()));
    auto chip=std::make_unique<Chip>();
    auto trim=exercise(*chip,table,true);
    table.elapsed=7011;
    auto sweep=input ? frontCheck(table,50000,300,2000,175):frontCheck(table,50,300,20000,20);
    const auto high=pxieTomicRingKey(sweep.profile.key(),-2,1,1u<<input,1u<<input);
    const unsigned level=N==1 && pos.code==1 ? 0xe008u :
                         N==4 && pos.code==3 ? (0xe004u|(39u<<3)) :
                         N==16 ? pxieRecordSetpoint(50,-387,0,1,PXIeStampAPI):544u;
    const unsigned other=N==8 ? pxieRecordSetpoint(2000,381,1,0,PXIeStampAPI):539u;
    const unsigned key=(high&0xfff0000u)|(input ? (other|(2u<<10)):(level|(1u<<10)));
    if (!file && !arm && !series && !window && !hold.code && !pos.code) {
        auto bus=std::make_unique<SegmentsBus<N>>(sweep,key);
        bus->previous=true;
        bus->progress=PXIeBulkWindowBytes;
        bus->afterLive(bus->progress);
        auto session=std::make_unique<passive::SlotSession<N>>();
        session->afterLive(bus->progress);
        assert(session->acquire(bus.get(),7,*bus,&bus->board.available,&table,&sweep,key,*bus,
            [](auto *,const auto &link){assert(link.completed==3);}));
        assert(session->outcome().received() && !session->outcome().timing.previousReference);
    }
    if (file) {
        const unsigned entry=456+input;
        uint64_t v[16]{};
        table.encode(v,entry);
        file->write(reinterpret_cast<const char *>(v),sizeof v);
        file->write(reinterpret_cast<const char *>(table.image),sizeof table.image);
        trim.encode(v,entry);
        file->write(reinterpret_cast<const char *>(v),sizeof v);
        sweep.encode(v,entry);
        file->write(reinterpret_cast<const char *>(v),sizeof v);
        for (auto &frame:sweep.frame) file->write(reinterpret_cast<const char *>(frame.raw),sizeof frame.raw);
    }
    if (series) {
        passive::Lease lease;
        for (unsigned j=1;j<=4;++j) {
            if (!file && j==2) {
                for (unsigned trouble=18;trouble<=24;++trouble) {
                    auto warm=lease;
                    run<N>(table,sweep,key,input,nullptr,N,trouble,0,0,0,pos,0,j,hold,&warm);
                    assert(warm.phase==passive::Phase::fault && !warm.resumable());
                }
                for (unsigned partial=0;partial<N;++partial) {
                    auto expired=lease;
                    run<N>(table,sweep,key,input,nullptr,partial,0,0,0,0,pos,0,j,hold,&expired);
                    assert(expired.phase==passive::Phase::expired && !expired.resumable());
                }
                auto bad=lease;
                run<N>(table,sweep,key,input,nullptr,N,0,0,0,2,pos,0,j,hold,&bad);
                assert(bad.phase==passive::Phase::fault && !bad.resumable());
            }
            run<N>(table,sweep,key,input,file,N,0,0,0,0,pos,0,j,hold,&lease);
        }
        assert(!lease.nextPair() && !lease.nextReference && !lease.resumable());
        if constexpr (N==2) std::puts("Four committed pairs, four separate mappings, no fifth arm");
        else std::printf("Four committed sets of %u, four separate mappings, no fifth arm\n",N);
        return;
    }
    if (window) {
        assert(!series && !arm);
        if (hold.code && !file && checkEarlyInterval)
            run<N>(table,sweep,key,input,nullptr,N,17,0,0,0,pos,0,0,hold,nullptr,window);
        if (N==2 && !file && !hold.code) {
            for (unsigned i=25;i<=31;++i)
                run<N>(table,sweep,key,input,nullptr,0,i,0,0,0,pos,0,0,hold,nullptr,window);
            run<N>(table,sweep,key,input,nullptr,N,33,0,0,0,pos,0,0,hold,nullptr,window);
            if (window==2) run<N>(table,sweep,key,input,nullptr,0,32,0,0,0,pos,0,0,hold,nullptr,window);
        }
        for (unsigned n=0;n<=N;++n)
            run<N>(table,sweep,key,input,file,n,0,0,0,0,pos,0,0,hold,nullptr,window);
        return;
    }
    if (arm && !file && !hold.code) {
        passive::Lease lease;
        expires<N>(lease,table,sweep,key,456+input,pos,1);
        for (unsigned j=1;j<=8;++j) {
            auto isolated=lease;
            expires<N>(isolated,table,sweep,key,456+input,pos,2,j);
        }
        for (unsigned j=2;j<=4;++j) expires<N>(lease,table,sweep,key,456+input,pos,j);
        assert(!lease.permits(PXIeInputBegin) && !lease.renewable());
    }
    for (unsigned i=0;i<=N;++i) run<N>(table,sweep,key,input,file,i,0,0,0,0,pos,0,arm,hold);
    if (hold.code && !file) run<N>(table,sweep,key,input,nullptr,N,17,0,0,0,pos,0,arm,hold);
    if (arm || hold.code) return;
    if (!file && pos.code && N==1) {
        for (unsigned j:{1u,unsigned(PXIeWaveBytes/8)})
            run<N>(table,sweep,key,input,nullptr,N,0,0,0,0,pos,j);
    }
    if (file || pos.code) return;
    for (unsigned j=1;j<=16;++j) run<N>(table,sweep,key,input,nullptr,N,j);
    for (unsigned j=1;j<=6;++j) run<N>(table,sweep,key,input,nullptr,N,0,j);
    for (unsigned j:{1,4,6,10,11,12,13,16}) run<N>(table,sweep,key,input,nullptr,N,0,0,j);
    for (unsigned j:{1u,13u,((N==1) ? 201u:690u),((N==1) ? 601u:2070u),N*689u}) run<N>(table,sweep,key,input,nullptr,N,0,0,0,j);
}

int main(int argc,char **argv) {
    if (argc==2 && !std::strcmp(argv[1],"hold-window")) {
        for (unsigned w:{1u,2u}) {
            for (unsigned h=1;h<=4;++h) {
                suite<2>(0,nullptr,{h%4},0,{h},false,w,true);
                suite<4>(0,nullptr,{h%4},0,{h},false,w,true);
                if (h<=2+w) suite<8>(1,nullptr,{h%4},0,{h},false,w,true);
                if (h<=1+w) suite<16>(0,nullptr,{h%4},0,{h},false,w,true);
            }
        }
        std::puts("Long holdoff: 28 full trains, 184 records, 184 partial stops, 28 one-tick faults");
        return 0;
    }
    if (argc==3 && !std::strcmp(argv[1],"long-sixteen")) {
        std::ofstream out(argv[2],std::ios::binary|std::ios::out);
        assert(out);
        suite<16>(0,&out,{},0,{3},false,2);
        out.close();assert(out);
        return 0;
    }
    if ((argc==2 || argc==4) && !std::strcmp(argv[1],"wait")) {
        if (argc==4) {
            std::ofstream out(argv[3],std::ios::binary|std::ios::out);
            assert(out);
            if (!std::strcmp(argv[2],"100")) suite<1>(0,&out,{},0,{},false,1);
            else {assert(!std::strcmp(argv[2],"200"));suite<2>(0,&out,{},0,{},false,2);}
            out.close();assert(out);
            return 0;
        }
        for (unsigned w:{1u,2u}) {
            suite<1>(0,nullptr,{},0,{},false,w);
            suite<2>(0,nullptr,{},0,{},false,w);
            suite<4>(0,nullptr,{1},0,{2},false,w);
            suite<8>(1,nullptr,{2},0,{},false,w);
            suite<16>(0,nullptr,{3},0,{},false,w);
        }
        std::puts("Two single-use wait windows, 62 completed slots, 62 partial/empty reports and 16 faults");
        return 0;
    }
    if (argc==1 || (argc==2 && !std::strcmp(argv[1],"sixteen"))) {
        suite<16>(0,nullptr);
        for (unsigned i=1;i<4;++i) suite<16>(i&1,nullptr,{i});
        std::puts("Single arm 16 slots: all four pretrigger choices, 0..15 partial records, 848 pages and terminal faults");
        if (argc==2) return 0;
    }
    if ((argc==2 || argc==4) && !std::strcmp(argv[1],"repeat")) {
        std::ofstream out;
        auto file=argc==4 ? &out:nullptr;
        if (file) {out.open(argv[3],std::ios::binary|std::ios::out);assert(out);}
        auto depth=[&](const char *s){return !file || !std::strcmp(argv[2],s);};
        assert(depth("1") || depth("4") || depth("8") || depth("16"));
        if (depth("1")) suite<1>(0,file,{1},0,{},true);
        if (depth("4")) suite<4>(0,file,{3},0,{3},true);
        if (depth("8")) suite<8>(1,file,{2},0,{2},true);
        if (depth("16")) suite<16>(0,file,{},0,{},true);
        if (file) {out.close();assert(out);}
        return 0;
    }
    if (argc==3 && !std::strcmp(argv[1],"series")) {
        std::ofstream out(argv[2],std::ios::binary|std::ios::out);
        assert(out);
        suite<2>(0,&out,{2},0,{3},true);
        out.close();
        assert(out);
        return 0;
    }
    if (argc==1 || (argc==2 && !std::strcmp(argv[1],"series"))) {
        suite<2>(0,nullptr,{2},0,{3},true);
        suite<2>(1,nullptr,{},0,{},true);
        suite<2>(0,nullptr,{1},0,{1},true);
        suite<2>(1,nullptr,{3},0,{4},true);
        if (argc==2) return 0;
    }
    if (argc==1 || (argc==2 && !std::strcmp(argv[1],"hold"))) {
        for (unsigned code=1;code<=4;++code) {
            suite<2>(0,nullptr,{code%4},code,{code});
            if (code<=3) suite<4>(0,nullptr,{code},code,{code});
            if (code<=2) suite<8>(1,nullptr,{code},0,{code});
        }
        std::puts("Reference holdoff: 9 allowed profiles, 1-tick early events, partial expiries and lease checks");
        if (argc==2) return 0;
    }
    if (argc==1 || (argc==2 && !std::strcmp(argv[1],"arm"))) {
        suite<1>(0,nullptr,{1},2);
        suite<2>(0,nullptr,{2},3);
        suite<4>(0,nullptr,{3},4);
        suite<8>(1,nullptr,{},2);
        for (unsigned i=0;i<4;++i) suite<16>(i&1,nullptr,{i},i+1);
        std::puts("Explicit hardware edge waits: 5 depths, 64 stop conditions, immutable leases and stale ordinals checked");
        if (argc==2) return 0;
        suite<1>(0,nullptr);
        suite<4>(0,nullptr);
        suite<8>(1,nullptr);
        for (unsigned index=1;index<4;++index) {
            suite<1>(0,nullptr,{index});
            suite<2>(0,nullptr,{index});
            suite<4>(0,nullptr,{index});
            suite<8>(1,nullptr,{index});
        }
        return 0;
    }
    assert(argc>=3 && argc<=6);
    unsigned arm=0;
    rec::Holdoff hold{};
    if (argc==6) {
        assert(std::strlen(argv[5])==1 && argv[5][0]>='1' && argv[5][0]<='4');
        hold.code=unsigned(argv[5][0]-'0');
    }
    if (argc>=5) {
        assert(std::strlen(argv[4])==1 && argv[4][0]>='1' && argv[4][0]<='4');
        arm=unsigned(argv[4][0]-'0');
    }
    rec::Origin pos{};
    if (argc>=4) {
        assert(std::strlen(argv[3])==1 && argv[3][0]>='1' && argv[3][0]<='3');
        pos.code=unsigned(argv[3][0]-'0');
    }
    std::ofstream out(argv[2],std::ios::binary|std::ios::out);
    assert(out);
    if (!std::strcmp(argv[1],"1")) suite<1>(0,&out,pos,arm,hold);
    else if (!std::strcmp(argv[1],"2")) suite<2>(0,&out,pos,arm,hold);
    else if (!std::strcmp(argv[1],"4")) suite<4>(0,&out,pos,arm,hold);
    else if (!std::strcmp(argv[1],"16")) {assert(!hold.code);suite<16>(0,&out,pos,arm);}
    else { assert(!std::strcmp(argv[1],"8"));suite<8>(1,&out,pos,arm,hold); }
    out.close();
    assert(out);
}
