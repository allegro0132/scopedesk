#include "stream_bus.hpp"
static bool fixture=false;
static void emitFixture(const seq::Session &s) {
    uint64_t values[16]{};
    auto output=[&](unsigned method) {
        printf("%u",method);
        for (auto n:values) printf(" %llu",(unsigned long long)n);
        printf("\n");
    };
    s.summary(values); output(PXIeStreamRun);
    s.control.meta(values);
    values[1]=topaz::dma::pair(s.control.flags,s.accepted);
    output(PXIeStreamMeta);
    s.control.trace(values);
    values[6]=topaz::dma::pair(PXIeRecordPoints,PXIeStreamStride);
    values[7]=topaz::dma::pair(PXIeStreamDivisor,PXIeStreamBlockBytes);
    output(PXIeStreamTrace);
    for (unsigned i=0;i<seq::count;++i) {
        const auto &w=s.blocks[i].wave;
        const auto base=PXIeStreamFirst+i*PXIeStreamSelectorStride;
        s.progress(i,values); output(base+PXIeStreamProgress);
        w.meta(values); output(base+PXIeWaveQuery);
        w.details(values); output(base+PXIeWaveDetails);
        for (unsigned selector=PXIeWaveFirst;selector<=PXIeStreamLast;++selector) {
            assert(w.block(selector,values));
            output(base+selector);
        }
    }
}
static unsigned trials=0;
static unsigned probe(unsigned bad=0,unsigned which=0,unsigned fault=0,unsigned loss=0,unsigned config=0,unsigned firstFive=2,unsigned prior=0,unsigned baseline=0) {
    ++trials;
    Controller c;
    c.waits.assign(firstFive-1,3);
    c.waits.push_back(5);
    c.initialRecords=baseline;
    c.failure=bad; c.gone=loss; c.badCfg=config;
    auto storage=std::make_unique<seq::Session>();
    auto &session=*storage;
    session.priorFiniteRounds=prior;
    seq::Run run(&c,7,c,session,&c.available);
    const bool watch=(fixture || trials<=10 || bad==11 || bad==13 || prior);
    auto pages=std::make_unique<uint64_t[]>(watch ? PXIeFeedBytes/8 : 1);
    topaz::preview::Feed feed{reinterpret_cast<PXIeFeedHeader*>(pages.get())};
    if (watch) {
        assert(feed.begin(123));
        run.feed=&feed;
    }
    auto read=[&](topaz::dma::StreamWave &w) {
        const unsigned i=c.reads++;
        if (watch) {
            assert(PXIeFeedCount(feed.base)==i && !PXIeFeedRead(feed.base,123,i));
            if (i) {
                auto last=PXIeFeedRead(feed.base,123,i-1);
                const auto &b=session.blocks[i-1];
                assert(last && last->rawBytes==session.points[i-1].raw && last->atUS==b.end &&
                       !memcmp(last->data,b.wave.payload,PXIeStreamWindowBytes));
            }
        }
        assert(c.cmd==0 && c.arm && !c.stopCommands && c.armed==1 && i<seq::count &&
               w.seek==i*seq::step && w.activeWindow && w.streamBlock==i);
        Window d;
        assert(w.resuming==(i!=0 || prior));
        if (prior) d.reg(0x24800)=0x402;
        d.initial=d.payloadBytes=PXIeStreamWindowBytes;
        d.stride=PXIeStreamStride;
        d.seek=i*seq::step;
        constexpr uint32_t states[]={0x93,0x13,0xd3};
        d.seekStatus=states[i/3%3];
        d.confirmStatus=states[i%3];
        if (i==which && bad==16) d.endStatus=0x93;
        if (i==which) {
            d.fault=fault;
            d.shift=bad==11;
            d.wrong=bad==12;
        }
        Test t(&d,7,d,d,w.bus,&w);
        t.run(true);
        assert(d.grants<=1 && d.issues<=1 && !d.cmd);
        c.time+=bad==13 && i==which ? PXIeStreamDeadlineUS : 850;
    };
    run.run(true,read);
    auto &r=session.control;
    assert(c.captures<=1 && c.armed<=1 && !c.pulses && c.adc<=2 && r.finished);
    const auto accesses=c.io+c.writes;
    run.run(true,read);
    assert(accesses==c.io+c.writes && session.entered==c.reads);
    const bool ok=session.accepted;
    if (watch) {
        feed.finish(ok);
        assert(PXIeFeedCount(feed.base)==session.completed);
        assert(PXIeFeedState(feed.base)==(ok ? PXIeFeedComplete : PXIeFeedRejected));
        assert(bool(PXIeFeedRead(feed.base,123,0))==ok);
    }
    const auto badAt=bad==11 && !which ? 1 : which;
    if (trials==1 || ((fault || (bad>=11 && bad<=13)) && (c.reads!=badAt+1 || session.completed!=badAt)) || ok!=(!bad&&!fault&&!loss&&!config))
        fprintf(stderr,"stream %u/%u/%u/%u/%u error=%u stage=%u flags=%x finished=%u R/W=%u/%u p=%u/%u/%u/%u\n",
            bad,which,fault,loss,config,unsigned(r.error),unsigned(r.failedAt),r.flags,session.completed,
            r.reads,r.writes,r.polls,r.idlePolls,r.readyPolls,r.configPolls);
    assert(ok==(!bad&&!fault&&!loss&&!config));
    if (!config && !loss) assert(!c.cmd && !c.arm && !c.testMode);
    if (fault || bad==11 || bad==12 || bad==13) assert(c.reads==badAt+1 && session.completed==badAt);
    if (bad==15) {
        assert(!c.reads && session.cursorPolls==0 && session.fresh.raw>=seq::target(0));
        assert(r.error==topaz::record::Error::count);
    }
    if (bad==14) {
        assert(!c.reads && session.cursorPolls==0 && session.startupPolls==PXIeStreamStartupPolls);
        assert(r.error==topaz::record::Error::timeout);
    }
    if (ok) {
        assert(session.startupPolls==firstFive && session.cursorPolls==seq::count+1);
        assert(r.polls==firstFive+seq::count+1 && session.points[seq::count].valid());
        if (fixture) emitFixture(session);
        assert(session.valid() && c.captures==1 && session.stop1==seq::span-65536);
        uint64_t output[16]{};
        session.summary(output);
        assert(output[10]==prior && r.initialRecords==baseline && r.rearmed==bool(prior));
        assert(output[0]==topaz::dma::pair(seq::count,seq::count) && output[1]==topaz::dma::pair(seq::count-1,1));
        for (unsigned i=0;i<seq::count;++i) {
            session.progress(i,output);
            assert(output[0]==topaz::dma::pair(i,i*seq::step));
            auto &w=session.blocks[i].wave;
            unsigned cursor=0;
            for (unsigned p=0;p<PXIeStreamPageCount;++p) {
                seq::Selector selector;
                assert(selector.decode(PXIeStreamFirst+i*PXIeStreamSelectorStride+PXIeStreamPageFirst+p));
                assert(selector.page() && selector.index==i && cursor==selector.offset() && selector.bytes()>0 &&
                       selector.bytes()<=PXIeStreamPageBytes && selector.bytes()%128==0);
                for (unsigned j=0;j<selector.bytes();j+=128) {
                    assert(w.block(PXIeWaveFirst+(cursor+j)/128,output));
                    assert(!memcmp(output,w.payload+(cursor+j)/8,128));
                }
                cursor+=selector.bytes();
            }
            assert(cursor==PXIeStreamWindowBytes);
            w.seek+=128;
            if (!i || i+1==seq::count) assert(!session.valid());
            assert(!session.validBlock(i));
            w.seek-=128;
            if (i) for (unsigned j=0;j<seq::overlap/8;++j) {
                w.payload[j]^=64;
                assert(!session.validBlock(i));
                w.payload[j]^=64;
            }
        }
    }
    return c.io;
}
int main(int argc,char **) {
    if (argc==2) { fixture=true; probe(); return 0; }
    for (unsigned i=0;i<1280+512*(seq::count+1);++i) {
        seq::Selector s;
        unsigned m=(i+512-1280%512)%512;
        assert(s.decode(i)==((i>=1024 && i<=1027) ||
            (i>=1280 && i<1280+512*seq::count && (m==35 || m==36 || m==57 || (m>=64 && m<=305) || (m>=320 && m<=328)))));
    }
    auto n=probe();
    for (unsigned i : {1u,53u,55u,56u,57u,127u,128u}) probe(0,0,0,0,0,i);
    probe(14,0,0,0,0,129);
    probe(15,0,0,0,0,128);
    for (unsigned prior:{1,2}) {
        for (unsigned baseline:{0,2}) probe(0,0,0,0,0,2,prior,baseline);
        probe(17,0,0,0,0,2,prior,1);
        probe(17,0,0,0,0,2,prior,3);
        probe(18,0,0,0,0,2,prior,2);
    }
    probe(17,0,0,0,0,2,0,2);
    probe(17,0,0,0,0,2,3,0);
    probe(16,0);
    probe(16,seq::count-1);
    for (unsigned i=1;i<=10;++i) probe(i);
    // Preserve the complete short-run fault matrix. Also inject each type
    // across width, counter and allocation boundaries of the longer run.
    for (unsigned i=0;i<seq::count;++i) {
        if (i<16 || i+2>=seq::count || i%32==0 || i%32==31) {
            for (unsigned fault=1;fault<=24;++fault) probe(0,i,fault);
            for (unsigned f=11;f<=13;++f) probe(f,i);
        }
    }
    for (unsigned i=1;i<=n;++i)
        if (i<230 || i+48>=n || i%64==0) probe(0,0,0,i);
    for (unsigned i=1;i<=2*seq::count+2;++i)
        if (i<35 || i+6>=2*seq::count || i%32<=1) probe(0,0,0,0,i);
    printf("Stream blocks: %u trials, one arm, %u overlaps, isolated DMA and cleanup passed\n",trials,seq::count-1);
}
