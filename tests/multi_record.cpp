#include "multi_bus.hpp"
#include <cstdio>
#include <cmath>
#include <fstream>

// Complete multi-record requests on the self-rearming virtual card. Every
// published sample is compared with the record that the FPGA model wrote.
using Reason=multi::Fault;
using End=multi::End;

struct Setup {
    unsigned tiles=1,quarter=2,divider=1,level=0,input=0,rising=1;
    uint32_t io=0;
    // Free position in 1/1000 of the record. Needs quarter 4.
    unsigned permille=0;
    lr::Choice choice(uint32_t ordinal) const {
        lr::Choice c{ordinal,pxieInputSetpoint(1000,int(level),input,rising,PXIeStampAPI),tiles,false,true,true,false,quarter};
        c.io=io;
        c.divider=divider;
        c.permille=permille;
        return c;
    }
};

struct Run {
    MultiBus bus;
    std::vector<uint64_t> memory=std::vector<uint64_t>(PXIeRecordRingBytes/8,0x5a5a5a5a5a5a5a5aull);
    alignas(64) uint8_t page[4096]{};
    std::unique_ptr<multi::Report> out=std::make_unique<multi::Report>();
    Setup setup{};
    lr::Choice choice{};
    PXIeTomicTDC tdc{80,180};
    // Host behaviour.
    uint32_t taken=0,stopAfter=20;
    uint64_t hostEveryUS=400,nextHost=0,stopAtUS=UINT64_MAX,stallFrom=UINT64_MAX,stallTo=0;
    std::function<void(const PXIeRecordRingReceipt&,const uint8_t*)> log;
    bool beats=true,badAck=false;
    uint64_t lastTrigger=UINT64_MAX,lastOverwritten=0;
    uint32_t firsts=0,witnesses=0,wraps=0,maximumBacklog=0;
    unsigned waveFail=0,stampFail=0,waveCorrupt=0;
    // Records on the card at the moment of STOP.
    uint32_t doneAtStop=UINT32_MAX;
    uint32_t total=PXIeRecordRingRun,policy=PXIeRecordRingCircular,limit=0;
    static constexpr uint64_t registry=456;
    // Fill up to `records`, or up to the onboard capacity.
    void fill(uint32_t records=0) {
        policy=PXIeRecordRingFill;
        limit=records;
        stopAfter=UINT32_MAX;
        total=records ? records:bus.slots;
    }
    PXIeLiveRefControl *control() {return reinterpret_cast<PXIeLiveRefControl*>(page);}
    PXIeRecordRingControl *counters() {return PXIeRecordRingControlAt(page);}
    uint8_t *ring() {return reinterpret_cast<uint8_t*>(memory.data());}
    const PXIeRecordRingHeader *header() {return reinterpret_cast<const PXIeRecordRingHeader*>(ring());}

    explicit Run(Setup s,uint32_t ordinal=1):setup(s),choice(s.choice(ordinal)) {
        multi::Geometry g;
        assert(choice.passiveInput() && g.make(choice));
        bus.divider=s.divider;
        bus.span=g.board.span;
        bus.slots=g.board.slots;
        bus.lead=g.depth.lead();
        bus.trail=g.depth.trail();
        bus.digital=(s.io&3)>=2 && !(s.io&0x1000);
        if (bus.digital) bus.receiver=0x10110u+(s.io&3)-2;
    }
    uint64_t center(const MultiBus::Record &x) const {
        const uint64_t dt=x.reference-x.start;
        if (bus.digital) return dt*8/setup.divider;
        const long double scale=tdc.maxCode-tdc.minCode,code=std::min(std::max(x.code,tdc.minCode),tdc.maxCode)-tdc.minCode;
        return uint64_t(std::floor(((long double)dt*8+x.phase/2.0L-code/(2*scale))/setup.divider));
    }
    void take(uint32_t s) {
        const auto *h=header();
        const auto &x=*PXIeRecordRingReceiptAt(ring(),s%h->capacity);
        assert(x.sequence==s && x.commit==s+1 && x.bytes==h->points*4 && x.slot==x.record%h->boardSlots);
        assert(lastTrigger==UINT64_MAX || x.trigger>lastTrigger);
        assert(x.overwritten>=lastOverwritten);
        // A step of the trigger number is always explained by the counter.
        const uint64_t before=lastTrigger==UINT64_MAX ? 0:lastTrigger+1;
        if (x.overwritten==lastOverwritten) assert(x.trigger==before);
        lastTrigger=x.trigger;
        lastOverwritten=x.overwritten;
        const auto &r=bus.record(x.run+1,x.record);
        constexpr uint64_t mask=multi::valueMask;
        assert((x.event[0]&mask)==r.start && (x.event[1]&mask)==r.reference && (x.event[2]&mask)==r.reference);
        assert(bool(x.event[3])!=bus.digital && x.armedUS<=x.observedUS && x.observedUS<=x.readUS && x.readUS<=x.publishedUS);
        const uint64_t middle=center(r),first=middle-choice.depth().visibleBefore();
        assert(x.skipGroups==first%16);
        const auto *data=PXIeRecordRingDataAt(ring(),h->points,s%h->capacity);
        for (uint32_t i=0;i<x.bytes/8;++i)
            assert(payload::read(data+8*i)==MultiBus::sample(x.run+1,x.record,first+i));
        const unsigned parts=x.flags&PXIeRecordRingWrapped ? 2:1;
        assert(x.transfers>=parts && (x.flags&PXIeRecordRingWitnessed ? x.transfers>parts:x.transfers==parts));
        for (unsigned i=0;i<parts;++i)
            assert(PXIeRollingDMAValid(&x.dma[i],i,choice.depth().transfer()*8,x.armedUS,x.readUS,29999));
        firsts+=(x.flags&PXIeRecordRingFirst)!=0;
        witnesses+=(x.flags&PXIeRecordRingWitnessed)!=0;
        wraps+=parts==2;
        maximumBacklog=std::max(maximumBacklog,x.backlog);
        if (log) log(x,data);
    }
    void host() {
        const auto now=bus.nowUS();
        if (now<nextHost) return;
        nextHost=now+hostEveryUS;
        const auto *h=header();
        if (h->signature!=PXIeRecordRingSignature) return;
        if (beats) PXIeRecordRingBeat(counters());
        if (now>=stopAtUS) stop();
        if (now>=stallFrom && now<stallTo) return;
        const auto ready=PXIeRecordRingProduced(h);
        assert(ready-taken<=h->capacity);
        while (taken!=ready) take(taken++);
        PXIeRecordRingAcknowledge(counters(),badAck && taken ? taken+h->capacity+1:taken);
        if (taken>=stopAfter) stop();
    }
    void stop() {
        if (!PXIeLiveRefCancelled(control())) doneAtStop=bus.done;
        PXIeLiveRefCancel(control());
    }
    void run(const AnalogCal &cal,lr::Journal book={},uint64_t rolling=0) {
        bus.host=[this]() {host();};
        bus.expectedRun=total;
        PXIeRecordRingChoose(counters(),policy,limit);
        MultiBus::Backend waves(bus),stamps(bus);
        waves.failAt=waveFail;
        stamps.failAt=stampFail;
        waves.corrupt=waveCorrupt;
        multi::Session<MultiBus,MultiBus,MultiBus::Backend,MultiBus::Backend>
            session(&bus,7,bus,&bus.live,*out,waves,stamps,ring(),control());
        // Only a circular run can be shortened from outside.
        session.run(&cal,nullptr,choice,book,rolling,registry,policy==PXIeRecordRingFill ? uint32_t(PXIeRecordRingRun):total);
        bus.host=nullptr;
        if (header()->signature!=PXIeRecordRingSignature) explain();
        assert(header()->signature==PXIeRecordRingSignature);
        if (bus.live && !bus.gone) while (taken!=PXIeRecordRingProduced(header())) take(taken++);
        assert(out->finished);
        if (out->retained) for (auto *m:bus.maps) m->prepared=false; // kept by the driver object
    }
    const PXIeRecordRingStatus &totals() const {return out->totals;}
    void explain() const {
        std::fprintf(stderr,"fault %u step %u at %x value %x detail %x flags %x end %u, triggers %llu published %llu lost %llu runs %u\n",
            unsigned(out->fault),unsigned(out->failedStep),out->faultAt,out->faultValue,out->detail,out->flags,unsigned(out->end),
            out->totals.triggers,out->totals.published,out->totals.overwritten,out->totals.runs);
    }
    void finished(End end=End::cancelled) {
        if (!out->ok() || out->end!=end) explain();
        assert(out->ok() && out->end==end && bus.quiet() && bus.frontReleased() && out->front.edge.io.pinsReleased());
        const auto &t=totals();
        assert(t.triggers==t.published+t.overwritten+t.discarded && t.published==taken &&
               out->stoppedCount.fromRef && !out->stoppedCount.records);
        assert(PXIeRecordRingPhase(header())==PXIeRecordRingClosed && header()->fault==0);
        PXIeRecordRingStatus copy{};
        assert(PXIeRecordRingSnapshot(header(),&copy) && copy.published==t.published && copy.triggers==t.triggers);
        assert(!taken || firsts);
        assert(header()->policy==policy && header()->total==total);
        if (policy==PXIeRecordRingFill) {
            // Nothing is lost up to the last delivered record, and the
            // card never takes more triggers than it can keep.
            assert(!t.overwritten && t.runs==1 && t.triggers<=total && firsts<=1 &&
                   (!taken || lastTrigger==taken-1) && (end!=End::full || (t.published==total && !t.discarded)));
            // STOP delivers what was complete by then, and does not go on
            // to wait for the rest. The driver notices it within 2 ms.
            if (doneAtStop!=UINT32_MAX && end!=End::abandoned)
                assert(taken>=doneAtStop && taken<=doneAtStop+2+2000/bus.periodUS);
        }
    }
    void failed(Reason f,bool restored=true) {
        if (out->fault!=f || out->restored()!=restored) explain();
        assert(out->fault==f && out->end==End::failed && out->restored()==restored);
        assert(PXIeRecordRingPhase(header())==PXIeRecordRingFailed && header()->fault==uint32_t(f));
        if (restored) assert(!out->retained && bus.quiet() && (!bus.commands || bus.frontReleased()));
    }
};

static void timelines() {
    auto t=std::make_unique<multi::Timeline>();
    const auto word=[](unsigned tag,uint64_t v) {return (uint64_t(tag)<<61)|v;};
    // Any order inside the reference triplet, and an early next START.
    unsigned order[3]={3,7,5};
    do {
        for (bool exchanged:{false,true}) {
            t->begin(3,false);
            for (unsigned j=0;j<3;++j) {
                if (!(j && exchanged)) assert(t->add(word(2,100+j)));
                for (auto tag:order) assert(t->add(word(tag,200+j)));
                assert(t->complete()==j);
                if (exchanged && j<2) assert(t->add(word(2,101+j)));
                assert(t->add(word(4,50+j)) && t->complete()==j+1);
            }
            assert(!t->add(word(2,900)));
            assert(t->at(2,multi::Timeline::stop)==52 && t->at(1,multi::Timeline::reference)==201);
        }
    } while (std::next_permutation(order,order+3));
    const auto rejects=[&](std::initializer_list<unsigned> tags,bool pins=false) {
        t->begin(8,pins);
        unsigned n=0;
        for (auto tag:tags) {
            const bool ok=t->add(word(tag,n+1));
            assert(ok==(++n<tags.size()));
        }
    };
    rejects({3});rejects({2,4});rejects({2,2});rejects({2,3,7,2});rejects({2,3,3});rejects({2,3,7,5,4,3});
    rejects({2,6});rejects({2,1});rejects({2,0});rejects({2,3,5},true);
    t->begin(8,true);
    for (auto tag:{2u,3u,7u,4u,2u,3u,7u,2u,4u}) assert(t->add(word(tag,5)));
    assert(t->complete()==2);
    t->begin(8,false);
    assert(!t->add(word(2,0)));
}

// The same positions as the existing single-record planner while the
// record fits the 512 MiB slot there, and split reads only inside one slot.
static void plans() {
    std::mt19937_64 random(3);
    unsigned splits=0;
    for (unsigned tiles:{1u,4u,16u}) for (unsigned place:{250u,500u,750u,0u,1u,87u,333u,612u,963u,999u,1000u})
        for (unsigned divider:{1u,15u,16u,19u,25u,38u,50u,500u,2500u}) for (unsigned n=0;n<400;++n) {
        Setup s;
        const unsigned quarter=place%250 || !place || place==1000 ? 4:place/250;
        s.tiles=tiles;s.quarter=quarter;s.divider=divider;s.permille=quarter==4 ? place:0;
        multi::Geometry g;
        assert(g.make(s.choice(1)));
        const auto &d=g.depth;
        const uint64_t start=10000000000ull+random()%100000,dt=d.lead()+divider+random()%(uint64_t(n%4==0 ? 40:4000)*divider);
        const uint64_t ref=start+dt,tag=uint64_t(1)<<61;
        uint64_t row[5]={2*tag|start,3*tag|ref,7*tag|ref,5*tag|((ref+random()%3)<<12)|((random()%16)<<8)|(random()%256),
                         4*tag|((dt+d.trail())/divider+random()%9)};
        multi::Plan p;
        const auto issue=p.build(g,row,false,start-d.trail(),{80,180});
        if (issue!=multi::Plan::Issue::none)
            fprintf(stderr,"plan %u tiles %u quarter %u divider %u dt %llu lead %llu\n",unsigned(issue),tiles,quarter,divider,dt,d.lead());
        assert(issue==multi::Plan::Issue::none);
        uint64_t fields[8]{};
        for (auto w:row) fields[w>>61]=w&multi::valueMask;
        topaz::analog::fullRate::Record old;
        assert(old.checkPlan<2*topaz::analog::fullRate::slot>(fields,start-d.trail(),{80,180},{},0,d)==
               topaz::analog::fullRate::Record::PlanIssue::none);
        topaz::analog::fullRate::Request witness,frame;
        assert(old.liveWindows(witness,frame) && frame.logical==p.begin && old.first%16==p.skip && old.written==p.written);
        const uint32_t span=g.board.span,size=g.frameBytes();
        uint64_t at=p.begin;
        for (unsigned i=0;i<p.parts;++i) {
            const auto &x=p.part[i];
            assert(x.seek%128==0 && x.seek+size<=span && x.skip+x.keep<=size && (at%span)==x.seek+x.skip);
            // Every byte of the transfer is still retained by the slot.
            const uint64_t whole=at-x.skip;
            assert(whole+size<=p.written && whole+span>=p.written);
            at+=x.keep;
        }
        assert(at==p.begin+size);
        splits+=p.parts==2;
        for (unsigned bad=0;bad<6;++bad) {
            uint64_t wrong[5];
            std::copy(row,row+5,wrong);
            if (bad==0) wrong[0]=2*tag|ref;
            if (bad==1) wrong[2]+=1;
            if (bad==2) wrong[4]=4*tag|((dt+d.trail())/divider+9);
            if (bad==3) wrong[4]=4*tag|((dt+d.trail())/divider-1);
            if (bad==4) wrong[3]=5*tag|((ref+128*divider)<<12);
            if (bad==5) wrong[0]=2*tag|(ref-d.lead()+1);
            assert(p.build(g,wrong,false,0,{80,180})!=multi::Plan::Issue::none);
        }
        assert(p.build(g,row,false,start,{80,180})==multi::Plan::Issue::reference);
        // The first permitted tick. The detector can move it one group back.
        uint64_t edge[5]={row[0],3*tag|(start+d.lead()),7*tag|(start+d.lead()),5*tag|((start+d.lead())<<12)|180,
                          4*tag|((d.lead()+d.trail())/divider)};
        assert(p.build(g,edge,false,0,{80,180})==multi::Plan::Issue::none && p.skip==15 && p.begin/8+16==d.transfer());
        // A STOP counter with only 32 bits, after a long wait.
        const uint64_t far=start+dt+(uint64_t(divider)<<33);
        uint64_t slow[5]={row[0],3*tag|far,7*tag|far,5*tag|(far<<12),4*tag|uint32_t((far-start+d.trail())/divider)};
        assert(p.build(g,slow,false,0,{80,180})==multi::Plan::Issue::none && p.written>uint64_t(64)<<33);
        assert(p.part[0].seek<span);
    }
    assert(splits>50);
}

static void retention() {
    topaz::record::SlotRing r{PXIeRecordRingShortSpan,8192,12288};
    assert(r.valid());
    assert(!r.retains(0,0) && r.retains(0,1) && r.retains(0,8191) && !r.retains(0,8192) && !r.retains(5,5));
    // The last record of a run leaves the oldest slot untouched.
    assert(r.retains(12288-8192,12288) && !r.retains(12287-8192,12288));
    r.total=8192;
    assert(r.retains(0,8192));
    // Only the whole 2 GiB, and no run beyond one timestamp grant.
    for (topaz::record::SlotRing bad:{topaz::record::SlotRing{PXIeRecordRingShortSpan,2048,3968},
                                      {PXIeRecordRingShortSpan,16384,3968},{PXIeRecordRingLongSpan,8192,3968},
                                      {PXIeRecordRingShortSpan,8192,12289},{PXIeRecordRingShortSpan,8192,0}}) assert(!bad.valid());
    assert((topaz::record::SlotRing{PXIeRecordRingLongSpan,2048,12288}).valid());
    // The host also knows the quarter of the memory used by build 407.
    for (auto [points,early,slots]:{std::array<uint32_t,3>{4096,2048,8192},{16384,2048,8192},{65536,512,2048},{8192,0,0}}) {
        assert(PXIeRecordRingSlotsOf(points,512)==early && PXIeRecordRingSlotsOf(points,2048)==slots &&
               PXIeRecordRingSlots(points)==slots && !PXIeRecordRingSlotsOf(points,1024) && !PXIeRecordRingSlotsOf(points,4096));
        assert(PXIeRecordRingTotalOf(points,512,PXIeRecordRingCircular,0)==(early ? 3968u:0u) &&
               PXIeRecordRingTotalOf(points,2048,PXIeRecordRingCircular,0)==(early ? 12288u:0u) &&
               PXIeRecordRingTotalOf(points,512,PXIeRecordRingFill,0)==early &&
               !PXIeRecordRingTotalOf(points,512,PXIeRecordRingFill,early+1) &&
               !PXIeRecordRingTotalOf(points,1024,PXIeRecordRingCircular,0));
    }
}

// Comparator, TRIG and PFI rows as used by the front-panel Live tests.
static AnalogCal calibration() {
    auto cal=tableFixture();
    const auto set=[&](unsigned at,auto value) {std::memcpy(cal.image+at,&value,4);};
    set(14400,31001u);set(15720,11.55f);set(17040,-0.000145f);
    set(720,45201u);set(680,5270.5f);
    for (unsigned i:{0u,4u}) {
        set(8064+i,-1.375e-9f);
        set(8144+i,2033u);set(8176+i,2080u);set(8208+i,1540.5f);set(8240+i,1562.f);
    }
    resealModel(cal);
    return cal;
}

// Header, receipts, samples and reply exactly as the driver leaves them, in
// the order of publication. The Swift test plays them back through a ring.
static void fixture(AnalogCal cal,const char *path) {
    cal.elapsed=7011;
    std::ofstream file(path,std::ios::binary);
    const auto write=[&](const auto &x) {file.write(reinterpret_cast<const char*>(&x),sizeof x);};
    uint64_t v[16]{};
    cal.encode(v,Run::registry);
    write(v);write(cal.image);
    struct Shot {Setup s;unsigned period,records,hostUS;uint64_t prior;bool fills=false;uint32_t limit=0;};
    Setup a,b,c,d,e,f,g,h;
    b.tiles=4;b.quarter=1;b.input=1;b.rising=0;b.divider=16;
    c.tiles=16;c.quarter=3;c.level=8;
    d.io=pxieLiveIOKey(PXIeFrontPFI1,0,0,0,0);d.divider=50;
    e.tiles=4;
    f.quarter=g.quarter=h.quarter=4;
    f.permille=1000;
    g.tiles=16;g.divider=25;
    h.tiles=4;h.permille=333;h.divider=2500;
    // Plain, wrapped slots, a prior reference, a pin trigger, records lost
    // on the card behind a slow host, and two software arms. Then the
    // same engine stops by itself: when full, after one, and early.
    const Shot shots[]={{a,300,200,400,0},{b,5200,60,400,0},{c,2000,24,400,MultiBus::tickOrigin-9000000},
        {d,900,40,400,0},{e,40,200,60000,0},{a,10,9000,400,0},{c,90,0,9000,0,true,512},{b,700,0,400,0,true,1},{a,20,70,400,0,true},
        // Free positions: the end, the start, and between.
        {f,300,70,400,0},{g,2300,24,400,0},{h,130000,24,400,0}};
    write(uint64_t(std::size(shots)));
    uint32_t ordinal=7;
    for (const auto &x:shots) {
        Run r(x.s,ordinal);
        lr::Journal book{};
        book.ordinal=ordinal-1;
        book.lastReference=x.prior;
        r.bus.periodUS=x.period;
        r.hostEveryUS=x.hostUS;
        if (x.fills) r.fill(x.limit);
        if (x.records) r.stopAfter=x.records;
        std::vector<uint8_t> samples;
        r.log=[&](const PXIeRecordRingReceipt &q,const uint8_t *data) {
            const auto *raw=reinterpret_cast<const uint8_t*>(&q);
            samples.insert(samples.end(),raw,raw+sizeof q);
            samples.insert(samples.end(),data,data+q.bytes);
        };
        r.run(cal,book);
        r.finished(x.fills && !x.records ? End::full:End::cancelled);
        const bool committed=multi::commit(book,r.choice,*r.out);
        assert(committed && r.totals().published==r.taken && r.taken);
        uint64_t reply[PXIeRecordRingWords]{};
        multi::encode(*r.out,Run::registry,r.choice.token(),reply);
        const uint64_t about[]={x.s.tiles,x.s.quarter,x.s.divider,x.s.level,x.s.input,x.s.rising,x.s.io,ordinal,x.prior,r.taken,r.policy,r.limit,x.s.permille};
        write(about);write(reply);
        file.write(reinterpret_cast<const char*>(r.ring()),PXIeRecordRingReceiptOffset);
        file.write(reinterpret_cast<const char*>(samples.data()),std::streamsize(samples.size()));
        printf("fixture %u: %llu triggers, %llu published, %llu lost, %llu discarded, %u split\n",ordinal,r.totals().triggers,
            r.totals().published,r.totals().overwritten,r.totals().discarded,r.wraps);
        ++ordinal;
    }
    assert(file);
}

// Input for tools/trace_multirecord.py. The production slot layout, record
// positions and overwrite rule are printed and compared with NI-SCOPE.
//   p tiles quarter total first count minCode maxCode words...
//   v tiles total record completed
static bool compare() {
    char kind=0;
    while (std::scanf(" %c",&kind)==1) {
        lr::Choice c=Setup{}.choice(7);
        multi::Geometry g;
        if (kind=='v') {
            unsigned total=0;
            unsigned long long record=0,completed=0;
            if (std::scanf("%u %u %llu %llu",&c.tiles,&total,&record,&completed)!=4 || !g.make(c,total)) return false;
            printf("%u\n",unsigned(g.board.retains(record,completed)));
            continue;
        }
        unsigned total=0,first=0,count=0,low=0,high=0;
        if (kind!='p' || std::scanf("%u %u %u %u %u %u %u",&c.tiles,&c.quarter,&total,&first,&count,&low,&high)!=7 ||
            !g.make(c,total) || first>=total || count>total-first) return false;
        printf("%u %u %u %llu %llu %u\n",g.board.span,g.board.slots,total,g.depth.lead(),g.depth.trail(),g.frameBytes());
        auto line=std::make_unique<multi::Timeline>();
        line->begin(count,false);
        for (unsigned i=0;i<5*count;++i) {
            unsigned long long word=0;
            if (std::scanf("%llu",&word)!=1 || !line->add(word)) return false;
        }
        if (line->complete()!=count) return false;
        uint64_t prior=0;
        for (unsigned i=0;i<count;++i) {
            multi::Plan plan;
            if (plan.build(g,line->row[i],false,prior,{low,high})!=multi::Plan::Issue::none) return false;
            prior=line->at(i,multi::Timeline::reference);
            const uint32_t from=g.board.slot(first+i)*g.board.span;
            printf("%llu %u %llu %u\n",(unsigned long long)plan.begin,plan.skip,(unsigned long long)plan.written,plan.parts);
            for (unsigned k=0;k<plan.parts;++k)
                printf("%u %u %u %u %u\n",from,from+g.board.span,from+plan.part[k].seek,plan.part[k].skip,plan.part[k].keep);
        }
    }
    return std::feof(stdin);
}

int main(int argc,char **argv) {
    if (argc==2 && !std::strcmp(argv[1],"--compare")) return compare() ? 0:1;
    const auto cal=calibration();
    if (argc==3 && !std::strcmp(argv[1],"--fixture")) {
        fixture(cal,argv[2]);
        return 0;
    }
    assert(argc==1);
    timelines();
    plans();
    retention();
    puts("Multi-record: 6 word orders, 39600 slot plans and the overwrite rule passed");

    unsigned cases=0,wraps=0;
    uint64_t shared=0;
    for (unsigned tiles:{1u,4u,16u}) for (unsigned place:{250u,500u,750u,0u,333u,1000u}) for (unsigned divider:{1u,16u,25u,50u}) {
        Setup s;
        s.tiles=tiles;s.divider=divider;
        s.quarter=place==333 || !place || place==1000 ? 4:place/250;s.permille=s.quarter==4 ? place:0;
        s.input=cases&1;s.rising=(cases>>1)&1;
        Run r(s);
        r.bus.periodUS=(tiles==16 ? 900:tiles==4 ? 400:250);
        r.stopAfter=tiles==16 ? 12:30;
        r.run(cal);
        r.finished();
        assert(r.totals().published>=r.stopAfter && !r.totals().overwritten && r.totals().runs==1 && r.firsts==1 && r.witnesses);
        assert(r.bus.arm==1);
        wraps+=r.wraps;
        shared+=r.bus.overlapping;
        ++cases;
    }
    assert(shared>1000000);
    printf("Multi-record: %u geometries, all samples equal, %llu KiB read while the card stayed armed\n",cases,shared/1024);

    for (uint32_t io:{pxieLiveIOKey(PXIeFrontPFI0,0,0,0,0),pxieLiveIOKey(PXIeFrontPFI1,0,0,0,0),pxieLiveIOKey(PXIeFrontTRIG,0,0,0,0)}) {
        Setup s;
        s.io=io;
        Run r(s);
        r.run(cal);
        r.finished();
        assert(r.header()->eventWords==(r.bus.digital ? 4u:5u));
    }

    {
        // Slow triggers wrap many times inside one slot.
        Setup s;
        s.tiles=4;
        Run r(s);
        r.bus.periodUS=5200;
        r.stopAfter=150;
        r.run(cal);
        r.finished();
        assert(r.wraps>5);
        wraps+=r.wraps;
    }
    {
        // More than one ARM. Each run starts at slot zero again.
        Setup s;
        Run r(s);
        r.total=64;
        r.stopAfter=400;
        r.bus.periodUS=20;
        r.run(cal);
        r.finished();
        assert(r.totals().runs>=6 && r.firsts==r.totals().runs && r.bus.arm==r.totals().runs && r.totals().gapUS &&
               !r.totals().overwritten && r.bus.starts[2]==r.totals().runs+1);
    }
    {
        // Back-to-back triggers. The board ring wraps, the reader skips
        // forward, and no published frame mixes two records.
        Setup s;
        Run r(s);
        r.bus.periodUS=1;
        r.stopAfter=9000;
        r.run(cal);
        r.finished();
        const auto &t=r.totals();
        assert(t.overwritten>500 && t.runs>=2 && r.maximumBacklog>4096);
        printf("Multi-record: %llu triggers in %llu ms, %llu published, %llu overwritten and counted\n",
               t.triggers,t.armedUS/1000,t.published,t.overwritten);
    }
    {
        // The host stops reading. The board absorbs 8192 records before
        // the first one is lost, four times as many as in build 407.
        Setup s;
        Run r(s);
        r.bus.periodUS=150;
        r.stallFrom=300000;r.stallTo=1200000;
        r.stopAfter=3000;
        r.run(cal);
        r.finished();
        assert(!r.totals().overwritten && r.maximumBacklog>4096);
        Run longer(s);
        longer.bus.periodUS=150;
        longer.stallFrom=300000;longer.stallTo=2300000;
        longer.stopAfter=3000;
        longer.run(cal);
        longer.finished();
        assert(longer.totals().overwritten);
    }
    {
        // No trigger, then a normal cancel. A wait of 40 s is accepted.
        Setup s;
        Run r(s);
        r.bus.triggers=false;
        r.stopAtUS=900000;
        r.run(cal);
        r.finished();
        assert(!r.totals().triggers && r.out->lastReference==0);
        Run slow(s);
        slow.bus.periodUS=40e6;
        slow.bus.narrowStop=true;
        slow.stopAfter=2;
        slow.run(cal);
        slow.finished();
        assert(slow.totals().published==2);
    }
    {
        // The host exits without a cancel, or acknowledges nonsense.
        Setup s;
        Run r(s);
        r.beats=false;
        r.stopAfter=UINT32_MAX;
        r.bus.periodUS=9000;
        r.run(cal);
        r.finished(End::abandoned);
        Run wrong(s);
        wrong.badAck=true;
        wrong.run(cal);
        wrong.failed(Reason::host);
    }
    {
        // Handoff from the rolling recorder, from a normal Live arm with
        // one record, and between two multi-record requests.
        Setup s;
        lr::Journal book{};
        Run a(s);
        a.bus.warm=true;
        a.bus.retainedRaw=PXIeBulkWindowBytes*4ull;
        a.run(cal,book,a.bus.retainedRaw);
        a.finished();
        assert(multi::commit(book,a.choice,*a.out) && book.ordinal==1 && book.pending && book.stopped.fromRef &&
               book.lastReference==a.out->lastReference && !multi::commit(book,a.choice,*a.out));
        lr::Choice next{};
        assert(book.select(s.choice(2).token(),false,next,0));
        Run b(s,2);
        b.bus.warm=true;
        b.bus.ns=a.bus.ns+5000000;
        b.bus.retainedRaw=book.stopped.raw;
        b.run(cal,book);
        b.finished();
        assert(multi::commit(book,b.choice,*b.out) && book.ordinal==2);
        uint64_t words[PXIeRecordRingWords]{};
        multi::encode(*b.out,0x1234,b.choice.token(),words);
        assert(uint32_t(words[0])==PXIeRecordRingSignature && words[6]==b.totals().triggers && words[13]>>32==3 && !uint32_t(words[3]));
        Run c(s,3);
        c.bus.warm=true;
        c.bus.ns=b.bus.ns+5000000;
        c.bus.retainedRaw=book.stopped.raw+64;
        c.run(cal,book);
        c.failed(Reason::arm);
        lr::Journal single{};
        single.ordinal=6;single.pending=true;single.lastReference=5000;
        single.stopped={0,1,false,true,false};
        Run d(s,7);
        d.bus.warm=true;
        d.bus.retained=1;
        d.run(cal,single);
        d.finished();
    }

    {
        // Stop when full. Triggers come much faster than the reader, and
        // the host pauses. Still every slot is delivered exactly once.
        unsigned kept=0;
        for (unsigned tiles:{1u,4u,16u}) for (unsigned divider:{1u,25u}) {
            Setup s;
            s.tiles=tiles;s.divider=divider;s.quarter=1+tiles%3;s.input=divider&1;
            Run r(s);
            r.fill();
            r.bus.periodUS=tiles==16 ? 90:12;
            r.stallFrom=0;r.stallTo=250000;
            r.run(cal);
            r.finished(End::full);
            assert(r.total==(tiles==16 ? 2048u:8192u) && r.maximumBacklog>40 && r.bus.arm==1 &&
                   uint64_t(r.bus.slots)*r.bus.span==2ull<<30);
            // The FPGA is no longer armed while the rest is read.
            const auto &all=r.bus.past.at(1);
            const uint64_t busy=(all.back().end-all.front().start)*4/625,armed=r.totals().armedUS;
            assert(armed+20>=busy && armed<busy+3000);
            kept+=r.taken;
        }
        // The same request with a smaller count. One record is a single shot.
        for (uint32_t n:{1u,2u,7u,3969u}) {
            Setup s;
            s.io=n==7 ? pxieLiveIOKey(PXIeFrontPFI1,0,0,0,0):0;
            Run r(s);
            r.fill(n);
            r.bus.periodUS=n==1 ? 700000:30;
            r.run(cal);
            r.finished(End::full);
            assert(r.taken==n);
        }
        // STOP with a long backlog. What was complete is delivered first,
        // later triggers are only counted.
        for (uint64_t at:{uint64_t(2000),uint64_t(9000),uint64_t(20000)}) {
            Setup s;
            Run r(s);
            r.fill();
            r.bus.periodUS=11;
            uint32_t complete=0;
            r.hostEveryUS=300;
            r.stopAtUS=100000+at;
            r.log=[&](const PXIeRecordRingReceipt &,const uint8_t *) {
                if (!complete && PXIeLiveRefCancelled(r.control())) complete=r.bus.done;
            };
            r.run(cal);
            r.finished(r.taken==r.total ? End::full:End::cancelled);
            assert(complete);
        }
        // STOP while waiting ends at once, however few records there are.
        for (unsigned at:{100u,22000u}) {
            Setup s;
            Run r(s);
            r.fill();
            r.bus.periodUS=5000;
            r.stopAtUS=100000+at;
            r.run(cal);
            r.finished();
            assert(r.taken==r.doneAtStop && r.taken<100);
        }
        // STOP and a new record within one short sleep. That record was
        // complete at the time of STOP, so it belongs to the buffer.
        for (unsigned i=0;i<40;++i) {
            Setup s;
            Run r(s);
            r.fill();
            r.bus.periodUS=310;
            r.hostEveryUS=1;
            r.stopAtUS=100000+i*137;
            r.run(cal);
            r.finished();
        }
        // Without a host the rest cannot be delivered. It is counted.
        Setup s;
        Run lost(s);
        lost.fill();
        lost.bus.periodUS=40;
        lost.stallFrom=0;lost.stallTo=UINT64_MAX;lost.beats=false;
        lost.run(cal);
        lost.finished(End::abandoned);
        assert(lost.totals().discarded && lost.totals().published==PXIeRecordRingCapacity(4096));
        // Only complete, valid combinations reach the card.
        const std::pair<uint32_t,uint32_t> wrong[]={{PXIeRecordRingFill,8193},{PXIeRecordRingFill,UINT32_MAX},
            {PXIeRecordRingCircular,5},{2,0},{UINT32_MAX,1}};
        for (auto [policy,limit]:wrong) {
            Run r(s);
            r.policy=policy;r.limit=limit;
            PXIeRecordRingChoose(r.counters(),policy,limit);
            MultiBus::Backend waves(r.bus),stamps(r.bus);
            multi::Session<MultiBus,MultiBus,MultiBus::Backend,MultiBus::Backend>
                session(&r.bus,7,r.bus,&r.bus.live,*r.out,waves,stamps,r.ring(),r.control());
            session.run(&cal,nullptr,r.choice,{},0,Run::registry);
            assert(r.out->fault==Reason::context && !r.bus.arm && !r.bus.cmd && r.header()->signature!=PXIeRecordRingSignature);
        }
        printf("Multi-record: stop when full kept %u records in 6 runs, limits 1 to 3969, STOP with a backlog passed\n",kept);
    }

    // Some faults surface in the step that happens to run at that moment.
    struct Case {MultiBus::Bad bad;Reason fault;bool restored;Reason other=Reason::none;};
    const Case faults[]={
        {MultiBus::statusBit,Reason::status,false},{MultiBus::stuckCount,Reason::count,true},
        {MultiBus::overCount,Reason::count,true},{MultiBus::zeroTag,Reason::event,true},
        {MultiBus::extraStart,Reason::event,true},{MultiBus::missingStop,Reason::plan,true},
        {MultiBus::wrongSync,Reason::plan,true},{MultiBus::engineError,Reason::link,true,Reason::transfer},
        {MultiBus::noLink,Reason::link,true},{MultiBus::seekStuck,Reason::seek,false},
        {MultiBus::seekFault,Reason::seek,false},{MultiBus::shortRead,Reason::transfer,true},
        {MultiBus::hole,Reason::payload,true},{MultiBus::adcBits,Reason::payload,true},
        {MultiBus::corruptWitness,Reason::witness,true},{MultiBus::stateIdle,Reason::state,true},
        {MultiBus::streamError,Reason::stream,true},{MultiBus::creditStuck,Reason::transfer,true},
        {MultiBus::stampHole,Reason::event,true},{MultiBus::noStop,Reason::stop,false},
        {MultiBus::noMasterOff,Reason::master,false},{MultiBus::noModeBack,Reason::revert,false},
        {MultiBus::neutralCount,Reason::neutral,false},{MultiBus::routeStuck,Reason::release,false},
        {MultiBus::deadRead,Reason::none,false},{MultiBus::offline,Reason::none,false},
    };
    unsigned checked=0;
    for (bool fills:{false,true})
    for (const auto &f:faults) for (uint64_t at:{uint64_t(0),uint64_t(3000000),uint64_t(20000000)}) {
        Setup s;
        s.tiles=at ? 1:4;
        Run r(s);
        if (fills) r.fill(300);
        r.bus.bad=f.bad;
        r.bus.faultAt=at;
        r.bus.periodUS=300;
        r.stopAfter=300;
        r.run(cal);
        if (f.fault==Reason::none) {
            assert(r.out->fault!=Reason::none && !r.out->restored() && r.out->retained);
        } else {
            const auto seen=f.other!=Reason::none && r.out->fault==f.other ? f.other:f.fault;
            if (r.out->fault!=seen || r.out->restored()!=f.restored) fprintf(stderr,"injected %u at %llu\n",f.bad,at);
            r.failed(seen,f.restored);
        }
        // No buffer may be returned while an engine can still write.
        if (!r.out->restored() && (r.bus.cmd&4)) assert(r.out->retained);
        ++checked;
    }
    for (unsigned which=0;which<2;++which) for (unsigned call=1;call<=9;++call) {
        Setup s;
        Run r(s);
        (which ? r.stampFail:r.waveFail)=call;
        r.stopAfter=3;
        r.run(cal);
        r.out->retained ? assert(call>6 && !r.out->restored()):assert(call<=6 && r.out->restored() && !r.bus.arm);
        assert(r.out->fault==(call<=6 ? Reason::buffers:Reason::unmap));
        ++checked;
    }
    {
        Setup s;
        Run r(s);
        r.waveCorrupt=1;
        r.stopAfter=3;
        r.run(cal);
        r.failed(Reason::unmap,false);
        Run waits(s);
        waits.bus.seekDeferrals=3;
        waits.run(cal);
        waits.finished();
        assert(waits.out->seekWaits>10);
        lr::Choice c=s.choice(1);
        multi::Geometry g;
        c.dual=true;assert(!g.make(c));c.dual=false;
        c.holdoff=1;assert(!g.make(c));c.holdoff=0;
        c.quarter=0;assert(!g.make(c));c.quarter=2;
        c.test=true;assert(!g.make(c));c.test=false;
        c.io=pxieLiveIOKey(0,0,0,1,0);assert(!g.make(c));c.io=0;
        assert(g.make(c) && !g.make(c,PXIeRecordRingRun+1));
    }
    printf("Multi-record: %u faults closed the card or kept its buffers, %u split slots, handoffs and host timeouts passed\n",checked,wraps);
}
