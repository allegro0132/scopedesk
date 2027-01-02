#include "multi_bus.hpp"
#include "passive_bus.hpp"
#include "../Driver/Tomic/TomicOneChannel.hpp"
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
    unsigned permille=0,points=0;
    bool dual=false;
    unsigned holdoff=0;
    lr::Choice choice(uint32_t ordinal) const {
        lr::Choice c{ordinal,pxieInputSetpoint(1000,int(level),input,rising,PXIeStampAPI),tiles,false,true,true,false,quarter};
        c.io=io;
        c.oneRecord=c.oneInput()!=0;
        c.multiRecord=true;
        c.divider=divider;
        c.permille=permille;
        c.dual=dual;
        c.holdoff=holdoff;
        c.compactGroup=!points && (dual || pxieLiveBusRole(io));
        if (points) assert(multi::selectDepth(c,points));
        return c;
    }
};

// one_channel.cpp exercises the full converter and SPI transaction list.
// Substitute only that list here. PCI state, DMA preflight, the live
// session and both guard transitions run on the same virtual device.
struct SimAlignment {
    bool run(MultiBus *pci,uint8_t bar,topaz::oneChannel::ModeTimer<MultiBus> &t,
             uint32_t *up,topaz::oneChannel::Alignment &a) {
        assert(&pci->live==up && *up && bar==7 && pci->quiet());
        // A fresh controller or an early STOP still has the power-on
        // receiver code 2. Once touched it must be back at 0x4000.
        if (pci->commands) assert(pci->frontReleased());
        else assert(pci->reg0(0x20a58)==2 && pci->source==0x80);
        const auto mode=t.converterMode();
        assert(mode==4 ? pci->converter==8 || pci->converter==10:
                         pci->converter==4 && (mode==8 || mode==10));
        t.delayUS(910000);
        a.writes=PXIeAlignFixedWrites+200;a.pattern=4;a.trim=236;a.verified=15;
        a.lanes=0x02020202;a.stage=4;
        pci->converter=mode;
        return true;
    }
};

struct Run {
    MultiBus bus;
    std::vector<uint64_t> memory=std::vector<uint64_t>(PXIeRecordRingBytes/8,0x5a5a5a5a5a5a5a5aull);
    alignas(64) uint8_t page[4096]{};
    std::unique_ptr<multi::Report> out=std::make_unique<multi::Report>();
    Setup setup{};
    lr::Choice choice{};
    topaz::oneChannel::Report adc{};
    PXIeTomicTDC tdc{80,180};
    // Host behaviour.
    uint32_t taken=0,packets=0,stopAfter=20,partial=0,aborted=0;
    uint64_t assembling=UINT64_MAX;
    uint64_t hostEveryUS=400,nextHost=0,stopAtUS=UINT64_MAX,stallFrom=UINT64_MAX,stallTo=0;
    std::function<void(const PXIeRecordRingReceipt&,const uint8_t*)> log;
    bool beats=true,badAck=false,stopInTail=false;
    bool closePeer=true,grantFixture=true,supplyREF=true,reference=false;
    uint64_t stopAfterArm=UINT64_MAX;
    unsigned malform=0;
    uint32_t packetStop=UINT32_MAX;
    uint32_t stopAction=0,stopAtRecord=UINT32_MAX;
    uint64_t abortAtUS=UINT64_MAX;
    uint64_t lastTrigger=UINT64_MAX,lastOverwritten=0;
    uint32_t firsts=0,witnesses=0,wraps=0,maximumBacklog=0;
    unsigned waveFail=0,stampFail=0,waveCorrupt=0;
    // Records on the card at the moment of STOP.
    uint32_t doneAtStop=UINT32_MAX;
    uint32_t total=PXIeRecordRingRun,policy=PXIeRecordRingCircular,limit=0;
    static constexpr uint64_t registry=456;
    uint64_t entry=registry;
    uint32_t peer=7;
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
        assert((choice.recordInput() || choice.groupInput()) && g.make(choice));
        bus.divider=s.divider;
        bus.fullSlot=choice.resident;
        total=g.board.total;
        bus.span=g.board.span;
        bus.slots=g.board.slots;
        bus.lead=g.depth.lead();
        bus.trail=g.depth.trail();
        bus.digital=(s.io&3)>=2 && !(s.io&0x1000);
        if (bus.digital) bus.receiver=0x10110u+(s.io&3)-2;
        bus.role=g.role;
        if (g.grouped) fill(g.board.total);
        if (bus.role==1) bus.receiver=0x640148;
        if (bus.role==2) {bus.receiver=0x10108;bus.digital=true;bus.triggers=false;}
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
        assert(x.sequence==taken && x.commit==s+1 && x.slot==x.record%h->boardSlots);
        const auto *data=PXIeRecordRingDataAt(ring(),h->points,s%h->capacity);
        const auto &r=bus.record(x.run+1,x.record);
        if (bus.fullSlot) {
            assert(h->depthProtocol==PXIeRecordRingDepthProtocol && h->capacity==8 && x.pages>=3 && x.page<=x.pages &&
                   h->points==setup.points && x.written==r.blocks*64 && h->boardSpan==h->points*4+1152);
            assert((uint64_t(h->leadHigh)<<32|h->leadTicks)==bus.lead &&
                   (uint64_t(h->trailHigh)<<32|h->trailTicks)==bus.trail);
            if (!x.page) {
                if (partial) {assert(assembling<x.trigger);++aborted;}
                assembling=x.trigger;
                partial=0;
            }
            assert(x.page==partial++ && x.trigger==assembling);
            const uint64_t end=(r.blocks+1)/2*128;
            const unsigned span=h->boardSpan;
            const auto first=(center(r)-choice.depth().residentBefore())*8;
            assert(first>=end-span && first+h->points*4<=end-128);
            assert(x.skipGroups==first%span/8 && x.seek%128==0 && x.seek+x.bytes<=span &&
                   x.bytes==(x.page ? PXIeBulkWindowBytes:PXIeWaveBytes) &&
                   PXIeRollingDMAValid(&x.dma[0],x.page,x.bytes,x.armedUS,x.readUS,29999));
            for (uint32_t i=0;i<x.bytes;i+=8) {
                const uint64_t logical=end-span+(x.seek+i+uint64_t(span)-end%span)%span;
                const uint64_t offset=logical>=end-64 ? 1024:logical>=end-128 ? 64:0;
                assert(payload::read(data+i)==MultiBus::sample(x.run+1,x.record,(logical-offset)/8));
            }
            if (log) log(x,data);
            if (x.page<x.pages) return;
            assert(x.seek+x.bytes==span && (x.flags&PXIeRecordRingWitnessed));
            partial=0;
        }
        ++taken;
        assert(lastTrigger==UINT64_MAX || x.trigger>lastTrigger);
        assert(x.overwritten>=lastOverwritten);
        // A step of the trigger number is always explained by the counter.
        const uint64_t before=lastTrigger==UINT64_MAX ? 0:lastTrigger+1;
        if (x.overwritten==lastOverwritten) assert(x.trigger==before);
        lastTrigger=x.trigger;
        lastOverwritten=x.overwritten;
        constexpr uint64_t mask=multi::valueMask;
        assert((x.event[0]&mask)==r.start && (x.event[1]&mask)==r.reference && (x.event[2]&mask)==r.reference);
        assert(bool(x.event[3])!=bus.digital && x.armedUS<=x.observedUS && x.observedUS<=x.readUS && x.readUS<=x.publishedUS);
        firsts+=(x.flags&PXIeRecordRingFirst)!=0;
        witnesses+=(x.flags&PXIeRecordRingWitnessed)!=0;
        maximumBacklog=std::max(maximumBacklog,x.backlog);
        if (bus.fullSlot) return;
        const uint64_t middle=center(r),first=middle-choice.depth().visibleBefore();
        assert(x.skipGroups==first%16 && x.bytes==h->points*4);
        for (uint32_t i=0;i<x.bytes/8;++i)
            assert(payload::read(data+8*i)==MultiBus::sample(x.run+1,x.record,first+i));
        const unsigned parts=x.flags&PXIeRecordRingWrapped ? 2:1;
        assert(x.transfers>=parts && (x.flags&PXIeRecordRingWitnessed ? x.transfers>parts:x.transfers==parts));
        for (unsigned i=0;i<parts;++i)
            assert(PXIeRollingDMAValid(&x.dma[i],i,choice.depth().transfer()*8,x.armedUS,x.readUS,29999));
        wraps+=parts==2;
        if (log) log(x,data);
    }
    void host() {
        const auto now=bus.nowUS();
        if (now<nextHost) return;
        nextHost=now+hostEveryUS;
        const auto *h=header();
        if (h->signature!=PXIeRecordRingSignature) return;
        if (beats) PXIeRecordRingBeat(counters());
        if (bus.role==1 && closePeer && PXIeRecordGroupStopped(h))
            PXIeLiveBusClose(control(),choice.ordinal);
        if (bus.role==2 && PXIeRecordGroupReady(h)) {
            if (bus.permitFixture && grantFixture)
                PXIeRecordGroupTestReady(counters(),choice.ordinal+malform);
            if (supplyREF && (!bus.permitFixture || bus.reg(0x20e20)==2) && !bus.triggers) {
                bus.nextEdge=bus.tick()+bus.periodTicks();
                bus.triggers=true;
            }
        }
        if ((bus.firstArm && now-bus.firstArm/1000>=stopAfterArm) || now>=stopAtUS || bus.done>=stopAtRecord || (stopInTail && bus.state==MultiBus::post)) stop();
        if (now>=abortAtUS) PXIeRecordRingOnStop(counters(),PXIeRecordRingAbort);
        if (now>=stallFrom && now<stallTo) return;
        const auto ready=PXIeRecordRingProduced(h);
        assert(ready-packets<=h->capacity);
        while (packets!=ready) take(packets++);
        PXIeRecordRingAcknowledge(counters(),badAck && packets ? packets+h->capacity+1:packets);
        if (taken>=stopAfter || packets>=packetStop) stop();
    }
    void stop() {
        if (!PXIeLiveRefCancelled(control())) doneAtStop=bus.done;
        PXIeLiveRefCancel(control());
    }
    void run(const AnalogCal &cal,lr::Journal book={},uint64_t rolling=0) {
        if (reference) bus.digital=bus.internal=true;
        bus.host=[this]() {host();};
        bus.expectedRun=total;
        PXIeRecordRingChoose(counters(),policy,limit);
        if (choice.groupInput()) PXIeRecordGroupChoose(counters(),bus.permitFixture);
        if (bus.role==1) PXIeLiveBusGrant(control(),choice.ordinal,peer,bus.nowUS()+malform);
        PXIeRecordRingOnStop(counters(),stopAction);
        MultiBus::Backend waves(bus),stamps(bus);
        waves.failAt=waveFail;
        stamps.failAt=stampFail;
        waves.corrupt=waveCorrupt;
        multi::Session<MultiBus,MultiBus,MultiBus::Backend,MultiBus::Backend>
            session(&bus,7,bus,&bus.live,*out,waves,stamps,ring(),control());
        // Only a circular run can be shortened from outside.
        analog::Sweep front{};
        const bool wide=choice.oneRecord && pxieLiveIOBand(choice.io)!=20;
        if (wide) front=frontCheck(cal,1000,pxieLiveIOBand(choice.io));
        auto body=[&] {
            session.run(&cal,wide ? &front:nullptr,choice,book,rolling,entry,
                policy==PXIeRecordRingFill ? uint32_t(PXIeRecordRingRun):total,bus.permitFixture,reference);
        };
        if (!choice.oneRecord) body();
        else {
            adc.key=choice.io;
            topaz::oneChannel::Scope<MultiBus,MultiBus,SimAlignment> gate{&bus,7,bus,&bus.live,adc,{}};
            const bool ok=gate.acquire([&](uint32_t mode) {
                assert(mode==bus.converter && mode==pxieLiveOneMode(choice.io));
                body();
                adc.unsafe=!out->restored();
                adc.stoppedBeforeArm=out->stoppedBeforeArm();
                return !adc.unsafe;
            },true);
            if (!ok && !adc.unsafe) {
                explain();
                std::fprintf(stderr,"mode fault %u at %x led to %x%c",unsigned(adc.fault),adc.at,adc.last,10);
            }
            assert(adc.entered && adc.streaming && ok==out->restored());
            assert(ok ? adc.captured() && bus.converter==4 && adc.elapsed-adc.captureUS>=1820000:
                        !adc.clean() && adc.leave.stage==0 && bus.converter!=4);
        }
        bus.host=nullptr;
        if (header()->signature!=PXIeRecordRingSignature) explain();
        assert(header()->signature==PXIeRecordRingSignature);
        assert(header()->converterKey==(choice.oneRecord ? choice.io:0));
        assert(header()->referenceTag==(reference ? uint32_t(PXIeQuadReferenceTag):choice.liveLoad));
        if (!reference) assert(std::none_of(bus.sourceLog.begin(),bus.sourceLog.end(),[](auto v){return v>=0xe0;}));
        if (bus.live && !bus.gone) while (packets!=PXIeRecordRingProduced(header())) take(packets++);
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
static void fixture(AnalogCal cal,const char *path,bool scopeOnly=false,unsigned quadBand=0) {
    const bool quad=quadBand!=0;
    if (quad) {
        cal=withBands(cal);
        oneChannelRows(cal);
    }
    cal.elapsed=7011;
    std::ofstream file(path,std::ios::binary);
    const auto write=[&](const auto &x) {file.write(reinterpret_cast<const char*>(&x),sizeof x);};
    uint64_t v[16]{};
    cal.encode(v,Run::registry);
    write(v);write(cal.image);
    cal.encode(v,Run::registry+1);write(v);write(cal.image);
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
    Setup full,slow,pin;
    full.tiles=4;full.points=1u<<18;
    slow=h;slow.points=1u<<20;slow.permille=1000;
    pin=d;pin.tiles=4;pin.points=1u<<19;
    Setup pair=full;
    pair.dual=true;pair.holdoff=2;
    Setup rx=pair,tx=pair;
    rx.io=0x53ca0000;tx.io=0x53ac0000;
    rx.divider=tx.divider=25;
    Setup compact=pair,listen=rx,lead=tx;
    compact.points=listen.points=lead.points=0;
    compact.tiles=1;
    listen.tiles=lead.tiles=16;
    // Plain, wrapped slots, a prior reference, a pin trigger, records lost
    // on the card behind a slow host, and two software arms. Then the
    // same engine stops by itself: when full, after one, and early.
    const Shot shots[]={{a,300,200,400,0},{b,5200,60,400,0},{c,2000,24,400,MultiBus::tickOrigin-9000000},
        {d,900,40,400,0},{e,40,200,60000,0},{a,10,9000,400,0},{c,90,0,9000,0,true,512},{b,700,0,400,0,true,1},{a,20,70,400,0,true},
        // Free positions: the end, the start, and between.
        {f,300,70,400,0},{g,2300,24,400,0},{h,130000,24,400,MultiBus::tickOrigin-1000},
        {full,800,0,400,0,true,5},{slow,1000,0,400,0,true,2},
        {pin,2000,0,400,0,true,3},{full,20,4,100,0},{pair,200,0,400,0,true,2},
        {rx,80000,0,400,0,true,2},{tx,80000,0,400,0,true,2},
        {compact,80000,0,400,0,true,2},{listen,80000,0,400,0,true,2},{lead,80000,0,400,0,true,2}};
    // The scope only needs the two shared runs above, plus the same
    // 2.5 GS/s, 1 Mi-point pair used in the desktop launch check. Avoid
    // emitting the large wrap and backpressure traces for a UI test.
    std::vector<Shot> selected;
    for (const auto &shot:shots)
        if (!scopeOnly || pxieLiveBusRole(shot.s.io)) selected.push_back(shot);
    if (scopeOnly) {
        rx.points=tx.points=1u<<20;
        rx.divider=tx.divider=1;
        tx.level=60;
        selected.push_back({rx,80000,0,400,0,true,2});
        selected.push_back({tx,80000,0,400,0,true,2});
    }
    if (quad) {
        selected.clear();
        // Each calibration must survive a complete exit and re-entry.
        // Emit both reference arms before ordinary mixed-depth captures.
        for (unsigned input:{0u,1u}) {
            Setup s;
            s.tiles=16;s.level=50;s.input=input;s.io=pxieLiveOneKey(input,quadBand);
            for (int arm=0;arm<2;++arm) selected.push_back({s,2000,0,400,0,true,2});
        }
        for (unsigned input:{0u,1u}) for (auto s:{c,compact,full,pair}) {
            s.io=pxieLiveOneKey(input,quadBand);
            s.input=1-input;
            selected.push_back({s,2000,0,400,0,true,2});
        }
    }
    write(uint64_t(selected.size()));
    uint32_t ordinal=7;
    uint64_t peerReady=0;
    lr::Journal previous{};
    for (const auto &x:selected) {
        Run r(x.s,ordinal);
        r.reference=quad && x.s.level==50;
        lr::Journal book{};
        book.ordinal=ordinal-1;
        book.lastReference=x.prior;
        if (x.prior) book.lastTrailTicks=1553;
        if (quad && ordinal>7) {
            book=previous;
            r.bus.warm=true;
            r.bus.retainedRaw=book.stopped.raw;
            r.bus.ns+=uint64_t(ordinal-7)*1000000000;
        }
        const auto prior=book.lastReference;
        r.bus.periodUS=x.period;
        r.bus.periodic=r.bus.role!=0;
        if (r.bus.role==2) r.entry++;
        if (r.bus.role==1) {
            r.peer=ordinal-1;
            r.bus.ns=peerReady*1000;
        }
        r.hostEveryUS=x.hostUS;
        if (x.s.points && !x.fills) {r.stallFrom=88200;r.stallTo=336000;}
        if (x.fills) r.fill(x.limit);
        if (x.records) r.stopAfter=x.records;
        std::vector<uint8_t> samples;
        r.log=[&](const PXIeRecordRingReceipt &q,const uint8_t *data) {
            const auto *raw=reinterpret_cast<const uint8_t*>(&q);
            samples.insert(samples.end(),raw,raw+sizeof q);
            samples.insert(samples.end(),data,data+q.bytes);
            if (x.s.points) samples.resize(samples.size()+PXIeRecordRingPacketBytes-q.bytes);
        };
        r.run(cal,book);
        r.finished(x.fills && !x.records ? End::full:End::cancelled);
        const bool committed=multi::commit(book,r.choice,*r.out);
        assert(committed && r.totals().published==r.taken && r.taken);
        if (quad) previous=book;
        uint64_t reply[PXIeRecordRingWords]{};
        if (r.bus.role==2) peerReady=r.header()->group.readyUS;
        multi::encode(*r.out,r.entry,r.choice.token(),reply);
        const uint64_t about[]={x.s.tiles,x.s.quarter,x.s.divider,x.s.level,x.s.input,x.s.rising,x.s.io,
            ordinal,prior,r.taken,r.policy,r.limit,x.s.permille,r.packets,x.s.points,x.s.dual,x.s.holdoff};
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

// Change both the depth and time base on the same card. The first
// START of a new request must be checked against the preceding request.
static void changeRateAfterStop(const AnalogCal &cal) {
    lr::Journal book{};
    Setup fast,slow;
    slow.tiles=4;
    slow.points=1u<<18;
    slow.divider=2500;
    slow.quarter=1;
    Run a(fast);
    a.fill(1);
    a.run(cal);
    a.finished(End::full);
    assert(multi::commit(book,a.choice,*a.out) && book.lastTrailTicks==a.bus.trail);

    Run b(slow,2);
    b.fill(1);
    b.bus.warm=true;
    b.bus.ns=a.bus.ns;
    b.bus.retainedRaw=book.stopped.raw;
    b.run(cal,book);
    b.finished(End::full);
    assert(b.header()->priorTrailTicks==a.bus.trail &&
           b.bus.record(1,0).start-book.lastReference<b.bus.trail);
    assert(multi::commit(book,b.choice,*b.out) && book.lastTrailTicks==b.bus.trail);

    // Cancel after REF but before the ~197 ms post-trigger interval
    // finishes. Preserve that REF without inventing a completed tail.
    Run partial(slow,3);
    partial.bus.warm=true;
    partial.bus.ns=b.bus.ns;
    partial.bus.retainedRaw=book.stopped.raw;
    partial.stopAction=PXIeRecordRingKeepClosed;
    partial.stopInTail=true;
    partial.run(cal,book);
    partial.finished();
    assert(!partial.taken && !partial.totals().triggers && !partial.totals().discarded &&
           partial.out->lastReference>book.lastReference && !partial.out->lastTrailTicks);
    assert(multi::commit(book,partial.choice,*partial.out) && !book.lastTrailTicks);

    Run again(slow,4);
    again.fill(1);
    again.bus.warm=true;
    again.bus.ns=partial.bus.ns;
    again.bus.retainedRaw=book.stopped.raw;
    again.run(cal,book);
    again.finished(End::full);
    assert(!again.header()->priorTrailTicks && again.bus.record(1,0).start>book.lastReference &&
           again.bus.record(1,0).start-book.lastReference<again.bus.trail);
    assert(multi::commit(book,again.choice,*again.out) && book.lastTrailTicks==again.bus.trail);
    puts("Multi-record: fast to slow, STOP inside a slow tail and immediate rearm passed");
}

static void fullSlots(const AnalogCal &cal,bool large) {
    changeRateAfterStop(cal);
    Setup s;
    s.tiles=4;
    auto c=s.choice(1);
    for (uint64_t n:{0ull,65536ull,1ull<<17,(1ull<<18)+2,1ull<<29,1ull<<30,(1ull<<32)+(1ull<<20)})
        assert(!multi::selectDepth(c,n));
    c.tiles=16;
    assert(!multi::selectDepth(c,1u<<18));
    for (unsigned bits=18;bits<=30;++bits) {
        s.points=bits==29 ? uint32_t(PXIeRecordMaxPoints):bits==30 ? uint32_t(PXIeRecordPairPoints):1u<<bits;
        const unsigned span=s.points*4+1152;
        const unsigned n=(2ull<<30)/span;
        assert(PXIeRecordRingSlots(s.points)==n && !PXIeRecordRingSlotsOf(s.points,512));
        assert(PXIeRecordRingTotal(s.points,PXIeRecordRingCircular,0)==(n==1 ? 1:n*2) &&
               PXIeRecordRingTotal(s.points,PXIeRecordRingFill,0)==n &&
               !PXIeRecordRingTotal(s.points,PXIeRecordRingFill,n+1));
        for (unsigned rate=1;rate<=2500;++rate) if (pxieTriggerDivider(rate)) {
            s.divider=rate;
            for (unsigned place:{0u,1u,333u,500u,995u,1000u}) {
                s.quarter=place==500 ? 2:4;
                s.permille=place==500 ? 0:place;
                multi::Geometry g;
                assert(g.make(s.choice(1)) && g.board.slots==n && g.board.span==span);
                const uint64_t lead=g.depth.lead(),trail=g.depth.trail();
                assert(lead+trail==uint64_t(span/64)*rate);
                assert(lead>=(256u+10)*rate && trail>=(256u+8)*rate);
                const uint64_t dt=lead+rate*15u,stop=(dt+trail)/rate;
                uint64_t row[]={100,100+dt,100+dt,((100+dt)<<12)|133,stop};
                multi::Plan p{};
                assert(p.build(g,row,false,0,{80,180})==multi::Plan::Issue::none &&
                       p.written==stop*64 && p.skip==199 && p.witnessAt+128<=g.board.span);
                // Previous REF is 99 ticks before START. A fresh arm
                // compares against that request, not the new depth.
                assert(p.build(g,row,false,1,{80,180},99)==multi::Plan::Issue::none);
                assert(p.build(g,row,false,1,{80,180},100)==multi::Plan::Issue::reference);
                assert(p.build(g,row,false,100,{80,180},0)==multi::Plan::Issue::reference);
                assert(p.build(g,row,false,1,{80,180})==multi::Plan::Issue::reference);
                for (unsigned extra=0;extra<=8;++extra) {
                    row[4]=stop+extra;
                    assert(p.build(g,row,false,0,{80,180})==multi::Plan::Issue::none);
                    const auto tail=(row[4]+1)/2*128;
                    assert(p.begin>=tail-span && p.begin+g.visibleBytes()+256<=row[4]*64);
                }
                row[4]=stop+9;
                assert(p.build(g,row,false,0,{80,180})==multi::Plan::Issue::trail);
            }
        }
        multi::Pages scan;
        scan.start(span,span-128,0);
        assert(scan.position(0)+PXIeWaveBytes==scan.length && scan.position(1)==0);
        for (unsigned i=1;i<scan.count;++i) {
            const auto a=scan.position(i),b=scan.position(i+1);
            assert(a<b && !(b%128) && a+PXIeBulkBlockBytes>=b);
        }
        assert(scan.position(scan.count)+scan.size==scan.length);
    }
    s.quarter=2;s.permille=0;s.points=1<<18;s.divider=1;
    for (unsigned d:{1u,15u,2500u}) {
        s.divider=d;
        Run r(s);
        r.bus.periodUS=1000;
        r.fill(3);r.run(cal);r.finished(End::full);
        assert(r.taken==3 && r.packets==12 && r.witnesses==3);
    }
    s.divider=1;
    // Stop during a read. An older circular reader may disconnect at
    // once. New readers keep consuming through the last complete record.
    for (bool fill:{true,false}) for (bool keep:{true,false}) {
        Run r(s);
        if (fill) r.fill();
        if (keep) r.stopAction=PXIeRecordRingKeepClosed;
        r.bus.periodUS=400;
        r.bus.bytesPerNS=0.25;
        r.hostEveryUS=100;
        r.packetStop=2;
        r.run(cal);r.finished();
        assert(r.packets && ((fill || keep) ? r.taken>=2 && !r.partial && !r.totals().discarded &&
               r.lastTrigger+1==r.totals().triggers:!r.taken && r.partial));
    }
    {
        // An opt-in can be revoked after STOP, e.g. decoder fault with
        // a full CPU ring. Don't wait for a 5-second host timeout.
        Run r(s);
        r.stopAction=PXIeRecordRingKeepClosed;
        r.stallFrom=0;r.stallTo=UINT64_MAX;
        r.stopAtRecord=50;r.stopAfter=UINT32_MAX;
        r.bus.periodUS=500;
        r.abortAtUS=400000;
        r.run(cal);r.finished();
        assert(r.totals().discarded && r.totals().triggers>=50 && r.bus.nowUS()<500000 &&
               r.totals().armedUS<100000 && r.packets==PXIeRecordRingCapacity(s.points));
    }
    {
        Run r(s);
        r.bus.periodUS=20;
        r.hostEveryUS=100;
        r.stallFrom=88200;r.stallTo=336000;
        r.stopAfter=5;
        r.run(cal);r.finished();
        assert(r.aborted && r.totals().overwritten && r.taken>=5);
    }
    {
        Run r(s);
        r.total=3;r.stopAfter=7;r.bus.periodUS=1000;
        r.run(cal);r.finished();
        assert(r.firsts==3 && r.totals().runs==3);
    }
    if (large) {
        s.points=PXIeRecordMaxPoints;
        Run r(s);
        r.stopAfter=2;r.bus.periodUS=1000;
        r.run(cal);r.finished();
        assert(r.taken==2 && r.totals().runs>=2 && r.witnesses==2 && r.totals().gapUS>0);
        Run tail(s);
        tail.stopAction=PXIeRecordRingKeepClosed;
        tail.packetStop=30;tail.bus.periodUS=1000;
        tail.run(cal);tail.finished();
        assert(tail.taken==1 && tail.witnesses==1 && tail.totals().runs==1 &&
               !tail.partial && !tail.totals().discarded && !tail.totals().overwritten);
        Run slow(s);
        slow.setup.divider=slow.choice.divider=slow.bus.divider=2500;
        slow.bus.lead=slow.choice.depth().lead();
        slow.bus.trail=slow.choice.depth().trail();
        slow.stopAtUS=121000;
        slow.run(cal);slow.finished();
        assert(!slow.taken && !slow.packets && slow.header()->leadHigh && slow.header()->trailHigh);
        // Both dwell counters have nonzero high words for a centered
        // 536.87 s capture. Exercise their full duration and the switch
        // straight back to a 4k full-speed trigger in the same journal.
        Setup largest=s;
        largest.divider=2500;
        largest.quarter=2;
        largest.permille=0;
        Run held(largest);
        held.fill(1);
        held.stopAction=PXIeRecordRingKeepClosed;
        held.bus.periodUS=1000;
        held.run(cal);
        held.finished(End::full);
        lr::Journal book{};
        assert(held.taken==1 && held.totals().armedUS>=536870912 && held.totals().armedUS<537000000 &&
               held.header()->leadHigh && held.header()->trailHigh && multi::commit(book,held.choice,*held.out));
        Run rapid(Setup{},2);
        rapid.bus.warm=true;
        rapid.bus.ns=held.bus.ns+5000000;
        rapid.bus.retainedRaw=book.stopped.raw;
        rapid.fill(3);
        rapid.run(cal,book);
        rapid.finished(End::full);
        assert(rapid.taken==3 && multi::commit(book,rapid.choice,*rapid.out) && book.ordinal==2);
        puts("Multi-record: 2 GiB rearm, prefill STOP, 536.87 s at 1 MS/s and return to full speed passed");
    }
    puts("Multi-record: all 13 full-slot depths x 17 rates, overlap, lapped reads, rearm and drain passed");
}

static void groups(const AnalogCal &cal) {
    Setup s;
    unsigned tested=0;
    for (unsigned depth:{4096u,16384u,65536u,262144u})
    for (unsigned role:{0u,1u,2u}) for (bool dual:{true,false}) for (unsigned spacing=0;spacing<=4;++spacing) {
        if (role && !PXIeSharedClock) continue;
        if (!dual && (!role || spacing)) continue;
        s.io=role==1 ? 0x53ac0000u:role==2 ? 0x53ca0000u:0;
        s.points=depth>65536 ? depth:0;
        s.tiles=s.points ? 4:depth/4096;
        s.dual=dual;s.holdoff=spacing;s.divider=spacing==2 ? 16:1;
        Run r(s);
        lr::Choice decoded{};
        assert(lr::Journal{}.select(r.choice.token(),false,decoded,r.choice.route(),s.points,true) && decoded.groupInput());
        r.bus.permitFixture=role==2 && spacing%2;
        r.run(cal);r.finished(End::full);
        const auto &m=r.header()->group;
        assert(m.version==PXIeRecordGroupProtocol && m.role==role && m.io==s.io && m.armed==1 && m.stopped==1 &&
               m.count==1+unsigned(dual) && m.count==r.taken && r.bus.arm==1 && !r.totals().gapUS);
        assert(m.holdoffTicks==(role==2 || !spacing ? 0u:390625u<<(spacing-1)));
        assert(m.armedUS && m.stoppedUS>=m.armedUS && !r.bus.reg(0x20a10));
        if (role==1) assert(m.peerOrdinal==7 && m.enabledUS>=m.peerReadyUS && m.armedUS>=m.enabledUS &&
            m.releasedUS>=m.stoppedUS && m.idleChecks==2 && m.peerClosed==1 && r.bus.txChanges==3);
        if (role==2) assert(m.ready==1 && m.readyUS>=m.armedUS && m.readyBytes>=64 && !r.bus.txChanges);
        if (r.bus.permitFixture)
            assert(m.testChecks==2 && m.testOnUS>=m.readyUS && m.testOffUS>=m.testOnUS &&
                   r.bus.pinChanges==3 && !r.bus.reg(0x20a34) && r.bus.reg(0x20e20)==1);
        else assert(!r.bus.pinChanges && !m.testChecks && !m.testOnUS && !m.testOffUS);
        ++tested;
    }
    s.dual=true;
    s.holdoff=4;
    s.divider=1;
    unsigned layouts=0;
    for (unsigned role:{0u,1u,2u}) {
        if (role && !PXIeSharedClock) continue;
        s.io=role==1 ? 0x53ac0000u:role==2 ? 0x53ca0000u:0u;
        const unsigned depths[]={4096,16384,65536,1u<<18,1u<<19,1u<<20,1u<<21,1u<<22,1u<<23,
                                 1u<<24,1u<<25,1u<<26,1u<<27,PXIeRecordPairPoints,1u<<28,PXIeRecordMaxPoints};
        for (const auto points:depths) {
            s.points=points>65536 ? points:0;
            s.tiles=s.points ? 4:points/4096;
            // Five pairs and, on the shared routes, a single edge.
            for (unsigned mode=0;mode<(role ? 6u:5u);++mode) {
                s.dual=mode!=5;
                s.holdoff=s.dual ? mode:0u;
                const bool split=s.dual && points>PXIeRecordPairPoints;
                const unsigned count=s.dual && !split ? 2:1;
                for (unsigned d=1;d<=2500;++d) if (pxieTriggerDivider(d)) {
                    s.divider=d;
                    auto request=s.choice(1);
                    lr::Choice decoded{};
                    assert(lr::Journal{}.select(request.token(),false,decoded,request.route(),s.points,true) &&
                           decoded.groupInput() && decoded.divider==d && decoded.holdoff==s.holdoff);
                    multi::Geometry g;
                    assert(g.make(decoded) && g.points==points && g.board.total==count && g.board.slots>=count &&
                           g.spacing.code==(role!=2 && count==2 ? s.holdoff:0u) && g.role==role &&
                           !g.make(decoded,3-count));
                    if (split) assert(g.board.slots==1 && g.depth.lead()+g.depth.trail()>3125000u);
                    ++layouts;
                }
            }
        }
        s.dual=true;s.holdoff=4;
        s.points=262144;s.divider=1;
        {
            // Do not arm onto a stale completion or an arbitrary mode.
            Run r(s);
            auto accepts=[&](){return multi::RecordGroup::accepts(r.choice,r.control(),r.counters(),2);};
            PXIeRecordRingChoose(r.counters(),PXIeRecordRingFill,2);
            PXIeRecordGroupChoose(r.counters(),false);
            if (role==1) {
                assert(!accepts());
                PXIeLiveBusGrant(r.control(),1,2,3);
            }
            assert(accepts());
            PXIeRecordRingChoose(r.counters(),PXIeRecordRingCircular,0);assert(!accepts());
            PXIeRecordRingChoose(r.counters(),PXIeRecordRingFill,1);assert(!accepts());
            PXIeRecordRingChoose(r.counters(),PXIeRecordRingFill,2);assert(accepts());
            assert(!multi::RecordGroup::accepts(r.choice,r.control(),r.counters(),2,true));
            PXIeRecordGroupChoose(r.counters(),true);
            assert(!accepts());
            assert(multi::RecordGroup::accepts(r.choice,r.control(),r.counters(),2,true)==(role==2));
            PXIeRecordGroupChoose(r.counters(),false);PXIeRecordGroupTestReady(r.counters(),1);assert(!accepts());
        }
        {
            Run r(s);
            r.stopAtRecord=1;
            r.bus.periodUS=5000;
            r.hostEveryUS=100;
            r.run(cal);r.finished();
            assert(r.taken==1 && r.header()->group.count==1 && r.header()->group.stopped==1);
        }
        {
            s.divider=2500;
            Run r(s);
            r.stopAfterArm=8000;
            r.run(cal);r.finished();
            assert(!r.taken && r.header()->group.stopped==1 && !r.header()->group.ready);
            s.divider=1;
        }
        if (role!=2) {
            Run r(s);
            r.bus.ignoreHoldoff=true;
            r.run(cal);r.failed(Reason::spacing);
            assert(r.taken<=1 && !r.bus.reg(0x20a10));
        }
        if (role==1) {
            Run missed(s);
            missed.closePeer=false;
            missed.run(cal);missed.failed(Reason::gate);
            assert(missed.bus.txChanges==3 && missed.header()->group.idleChecks==2);
            Run stale(s);
            stale.malform=100000;
            stale.run(cal);stale.failed(Reason::routing);
            assert(!stale.bus.txChanges && !stale.bus.arm);
        }
        if (role==2) {
            Run invalid(s);
            invalid.bus.permitFixture=true;invalid.malform=1;
            invalid.run(cal);invalid.failed(Reason::fixture);
            assert(!invalid.bus.pinChanges);
            Run quiet(s);
            quiet.bus.permitFixture=true;quiet.supplyREF=false;
            quiet.stopAfterArm=1050000;
            quiet.run(cal);quiet.finished();
            const auto &m=quiet.header()->group;
            assert(!quiet.taken && m.testChecks==2 && quiet.bus.pinChanges==3 && m.testOffUS<m.stoppedUS &&
                   m.testOffUS-m.testOnUS>=PXIeRecordGroupProbeUS && !quiet.bus.reg(0x20a34));
        }
    }
    assert(layouts==16u*26u*(PXIeSharedClock ? 17u:5u));
    std::printf("Multi-record: %u group plans, cancellation and admission failures passed\n",layouts);
    std::printf("Multi-record: %u finite groups, both pulse routes and all holdoffs passed\n",tested);
}

static void references(const AnalogCal &cal) {
    for (unsigned input:{0u,1u}) for (unsigned band:{20u,175u,300u}) {
        Setup s;
        s.tiles=16;s.level=50;s.input=input;s.io=pxieLiveOneKey(input,band);
        auto approved=[](const lr::Choice &c) {return multi::referenceAllowed(c,PXIeRecordRingFill,2);};
        auto c=s.choice(1);
        assert(approved(c) && !multi::referenceAllowed(c,PXIeRecordRingCircular,0));
        for (unsigned n:{0u,1u,3u,4u,256u}) assert(!multi::referenceAllowed(c,PXIeRecordRingFill,n));
        for (unsigned k=0;k<9;++k) {
            auto bad=c;
            if (k==0) bad.io=pxieLiveOneKey(1-input,20);
            if (k==1) bad.tiles=4;
            if (k==2) bad.quarter=3;
            if (k==3) bad.resident=true;
            if (k==4) bad.key^=0x400u;
            if (k==5) bad.dual=bad.compactGroup=true;
            if (k==6) bad.oneRecord=false;
            if (k==7) bad.io=0;
            if (k==8) bad.key=pxieInputSetpoint(1000,50,input,0,PXIeStampAPI);
            assert(!approved(bad));
        }
        for (unsigned pass=0;pass<4;++pass) {
            Run r(s);
            r.reference=true;r.fill(2);
            r.bus.periodUS=1000;
            r.bus.triggers=pass==0 || pass==3;
            if (pass==2) r.stopAfterArm=20000;
            if (pass==3) r.bus.bad=MultiBus::wrongSync;
            r.run(cal);
            if (pass==3) r.failed(Reason::plan);
            else r.finished(pass ? End::cancelled:End::full);
            const std::vector<uint32_t> path{0xa0u,0xa0u,0xa0u,0xe0u,0xa0u,0x80u};
            assert(!r.bus.refHigh && r.bus.refPulses<3);
            if (pass!=3) assert(r.bus.refPulses==(pass ? 0u:2u));
            assert(r.bus.sourceLog==path && r.out->referenceSelected && r.out->referenceReleased);
            if (pass==0) assert(r.taken==2);
            if (pass==1 || pass==2) {
                const auto elapsed=r.bus.nowUS()-r.adc.leave.elapsed-r.out->referenceAt;
                assert(!r.taken && elapsed<PXIeQuadReferenceUS+100000);
                assert((pass==1)==(elapsed>=PXIeQuadReferenceUS));
            }
        }
        Run early(s);
        early.reference=true;early.fill(2);
        PXIeLiveRefCancel(early.control());
        early.run(cal);
        assert(early.adc.captured() && early.adc.stoppedBeforeArm && !early.adc.captureUS);
        assert(early.out->ok() && early.out->end==End::cancelled && !early.out->referenceSelected &&
            !early.out->referenceReleased && early.bus.sourceLog.empty());
    }
    std::puts("Quad reference: explicit selector only, fixed record plan, both paths, timeout, cancel and fault restoration passed");
}

static void oneRecords(AnalogCal cal,bool all=false) {
    cal=withBands(cal);
    oneChannelRows(cal);
    references(cal);
    unsigned cases=0;
    for (unsigned input:{0u,1u}) for (unsigned mhz:{20u,175u,300u}) {
        for (unsigned k=0;k<16;++k) for (bool dual:{false,true}) {
            Setup s;
            s.input=1-input; // comparator and ADC source are independent
            s.io=pxieLiveOneKey(input,mhz);
            s.dual=dual;s.holdoff=dual ? 1+k%3:0;
            s.quarter=k%2 ? PXIeFreePosition:2;
            s.permille=k%2 ? 317:0;
            s.tiles=k<3 ? 1u<<(k*2):4;
            s.points=k<3 ? 0:k==14 ? uint32_t(PXIeRecordMaxPoints):k==15 ? uint32_t(PXIeRecordPairPoints):1u<<(k+15);
            auto c=s.choice(1);
            lr::Choice d{};
            multi::Geometry g;
            assert(c.recordInput() && !c.passiveInput() && c.groupInput()==dual);
            assert(!lr::Journal{}.select(c.token(),false,d,c.route(),s.points));
            assert(lr::Journal{}.select(c.token(),false,d,c.route(),s.points,true));
            assert(d.oneRecord && d.io==s.io && d.presetKey()==c.presetKey() && d.dual==dual);
            assert(g.make(d) && g.grouped==dual);
            d.divider=2;
            assert(!d.valid());
            ++cases;
            if (k>3 && !all) continue;
            Run r(s);
            r.bus.periodUS=1000;
            // Limit the extended check to the largest record or pair
            // that fits in one arm. Full-slot reads are verified in
            // take() without keeping a second 2 GiB copy in RAM.
            const unsigned requested=dual ? g.board.total:(k>3 ? 1:3);
            if (!dual) r.fill(requested);
            r.run(cal);r.finished(End::full);
            assert(r.taken==requested && r.header()->converterKey==s.io);
            if (k>3) {
                assert(r.witnesses==r.taken && !r.partial && !r.totals().discarded);
                std::printf("quad CH%u, %u MHz, %u samples, %u record(s), %u packets verified%c",
                    input,mhz,g.points*2,r.taken,r.packets,10);
                std::fflush(stdout);
            }
        }
        if (mhz==20) {
            Setup s;
            s.io=pxieLiveOneKey(input,20);
            Run live(s);
            live.stopAfter=16;live.stopAction=PXIeRecordRingKeepClosed;
            live.run(cal);live.finished();
            assert(live.taken>=16 && !live.totals().discarded);
            // Never change the ADC while a DMA stop, PCI restore or board
            // cleanup is unproven. An unsafe DMA path also retains pages.
            // Neutral-count failure alone follows successful unmapping
            // prerequisites but still forbids a converter transition.
            for (const auto &fault : {
                std::make_pair(MultiBus::noMasterOff,Reason::master),
                std::make_pair(MultiBus::noModeBack,Reason::revert),
                std::make_pair(MultiBus::neutralCount,Reason::neutral)}) {
                Run failed(s);
                failed.bus.bad=fault.first;
                failed.fill(1);
                failed.run(cal);
                failed.failed(fault.second,false);
                assert(failed.adc.unsafe && !failed.adc.leave.stage);
                assert(failed.out->retained==(fault.first!=MultiBus::neutralCount));
                if (!failed.out->retained)
                    assert(!(failed.bus.cmd&6) && (failed.out->flags&multi::Report::unmapped));
            }
        }
    }
    std::printf("One-channel Multi-Record: %u plans, compact/full DMA, dual, fill and circular STOP passed\n",cases);
}

int main(int argc,char **argv) {
    if (argc==2 && !std::strcmp(argv[1],"--compare")) return compare() ? 0:1;
    const auto cal=calibration();
    if ((argc==3 || argc==4) && !std::strcmp(argv[1],"--quad-fixture")) {
        const unsigned band=argc==3 || !std::strcmp(argv[3],"20") ? 20:
                            !std::strcmp(argv[3],"175") ? 175:!std::strcmp(argv[3],"300") ? 300:0;
        if (!band) return 2;
        fixture(cal,argv[2],false,band);
        return 0;
    }
    if (argc==3 && !std::strcmp(argv[1],"--scope-fixture")) {
        fixture(cal,argv[2],true);
        return 0;
    }
    const bool loads=argc==2 && !std::strcmp(argv[1],"--loads");
    if (argc==1 || loads) for (unsigned mask:{1u,2u,3u}) {
        for (unsigned band:{20u,175u,300u}) {
            for (auto io:{pxieLiveIOWithBand(0,band),pxieLiveIOWithBand(pxieLiveIOKey(1,0,0,0,0),band),
                         pxieLiveIOWithBand(pxieLiveIOKey(2,0,0,0,0),band),pxieLiveIOWithBand(pxieLiveIOKey(3,0,0,0,0),band),
                         pxieLiveOneKey(0,band),pxieLiveOneKey(1,band),pxieLiveBusKey(1,0,0,band),pxieLiveBusKey(2,0,0,band)}) {
                uint32_t decoded=0;
                assert(pxieRecordLoadDecode(pxieRecordLoadRoute(io,mask),&decoded)==mask && decoded==io);
                Setup route{};
                route.io=io;
                Run capture(route);
                capture.choice.liveLoad=mask;
                auto table=terminatedBands(withBands(cal));
                oneChannelRows(table);
                capture.run(table);
                if (!capture.out->ok()) std::fprintf(stderr,"load %u io %x fault %u\n",mask,io,unsigned(capture.out->fault));
                capture.finished(capture.bus.role ? End::full:End::cancelled);
                assert(!capture.bus.inputLoad && capture.out->front.edge.profile.loadMask==mask);
            }
        }
        Run r(Setup{});
        r.choice.liveLoad=mask;
        r.run(terminatedBands(cal));
        r.finished();
        assert(!r.bus.inputLoad && r.out->front.edge.profile.loadMask==mask);
        Run mismatch(Setup{});
        mismatch.choice.liveLoad=mask;
        mismatch.bus.wrongLoad=1;
        mismatch.run(terminatedBands(cal));
        assert(mismatch.out->fault==Reason::status && !mismatch.bus.arm && !mismatch.bus.inputLoad);
    }
    if (loads) return 0;
    const bool quadFull=argc==2 && !std::strcmp(argv[1],"--quad-full");
    oneRecords(cal,quadFull);
    if (quadFull || (argc==2 && !std::strcmp(argv[1],"--one"))) return 0;
    groups(cal);
    if (argc==2 && !std::strcmp(argv[1],"--groups")) return 0;
    if (argc==2 && !std::strcmp(argv[1],"--full")) {fullSlots(cal,true);return 0;}
    if (argc==3 && !std::strcmp(argv[1],"--fixture")) {
        fixture(cal,argv[2]);
        return 0;
    }
    assert(argc==1);
    fullSlots(cal,false);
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
    {
        // Pausing consumption must not make the controller keep acquiring
        // after STOP. Freeze mid-turn, including the case where the oldest
        // slot is partially rewritten. Read every other intact slot.
        for (auto cut:{10u,8500u,12288u}) {
            Setup s;
            Run r(s);
            r.stopAction=PXIeRecordRingKeepClosed;
            r.bus.periodUS=40;r.hostEveryUS=25;
            r.stallFrom=0;r.stallTo=750000;
            r.stopAfter=UINT32_MAX;r.stopAtRecord=cut;
            r.run(cal);r.finished();
            const auto &t=r.totals();
            assert(r.doneAtStop>=cut && r.doneAtStop<=cut+32 && t.triggers>=r.doneAtStop && t.triggers<=r.doneAtStop+4 && !t.discarded && t.runs==1 &&
                   r.lastTrigger+1==t.triggers && t.armedUS<600000);
            if (cut<=r.bus.slots) assert(!t.overwritten && t.published==t.triggers);
            else assert(t.published==PXIeRecordRingCapacity(4096)+r.bus.slots-(cut!=r.total) && t.overwritten);
        }
    }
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
    // Cancellation on admission and during front preparation must
    // never turn an untouched board into a count or context fault.
    for (bool paged:{false,true}) for (bool filling:{false,true}) for (unsigned stage:{0u,1u,2u}) {
        const bool preparing=stage==2;
        Setup s;
        if (paged) {s.tiles=4;s.points=262144;}
        lr::Journal book{};
        book.pending=true;
        book.ordinal=1;
        book.stopped={256,0,false,true,false};
        book.lastReference=1000;
        Run r(s,2);
        if (filling) r.fill(1);
        r.bus.retainedRaw=256;
        r.bus.warm=true;
        r.stopAction=PXIeRecordRingKeepClosed;
        if (preparing) r.stopAtUS=2000;
        else if (stage==1) r.bus.afterMaps=[&r]() {r.stop();};
        else r.stop();
        r.run(cal,book);
        if (!r.out->ok()) r.explain();
        assert(r.out->ok() && r.out->end==End::cancelled && !r.totals().runs &&
               !r.totals().triggers && !r.taken && !r.out->transfers && r.bus.quiet());
        assert(r.out->lastReference==1000 && (preparing ? r.bus.frontReleased():r.bus.config.empty()));
        assert(multi::commit(book,r.choice,*r.out)==preparing);
        assert(book.ordinal==1+unsigned(preparing) && book.lastReference==1000 &&
               (preparing || book.stopped.raw==256));
        Run next(s,book.ordinal+1);
        next.bus.warm=true;
        next.bus.ns=r.bus.ns+5000000;
        next.bus.retainedRaw=book.stopped.raw;
        next.fill(1);
        next.run(cal,book);
        next.finished(End::full);
        assert(multi::commit(book,next.choice,*next.out) && book.lastReference>1000);
    }
    {
        // The STOP bit can never hide damage to a prepared map.
        Run bad(Setup{});
        bad.waveCorrupt=1;
        bad.bus.afterMaps=[&bad]() {bad.stop();};
        bad.run(cal);
        bad.failed(Reason::unmap,false);
        assert(bad.bus.config.empty());
    }
    std::puts("Multi-record: 12 pre-ARM stops preserved the journal or sealed a new counter, then rearmed");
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
