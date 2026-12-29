#pragma once
#include "TomicFullBatch.hpp"
#include "../../Shared/Headers/TomicTermination.h"
#include "../../Shared/Headers/SegmentBuffer.h"

// Completed, fixed-offset local capture. The host supplies only a sequence
// number. Both the layout and every seek derive from sealed events. Large
// transactions always occupy one page. Wrapped short reads carry both
// physical proofs, including the bytes discarded at the slot boundary.
namespace topaz::analog::fullRate {
// The pair uses a distinct, read-only CPU mapping. A page contains
// precisely one physical proof. The on-disk representation stops after
// the actual payload, so the witness never consumes a full data page.
struct PairPage {
    static constexpr unsigned capacity=1;
    uint64_t receipt[16]{};
    struct Transaction {
        uint64_t header[8]{};
        Evidence bus{};
        uint64_t data[PXIePairBufferWindow/8]{};
    } transfers[1]{};
    void clear() { __builtin_memset(static_cast<void *>(this),0,sizeof *this); }
    void acknowledgeCommit(uint64_t *out) {
        __builtin_memcpy(out,receipt,sizeof receipt);
        out[9]=PXIeFullCommitted;
        clear();
    }
};
static_assert(sizeof(PairPage)==PXIePairProofBytes+PXIePairBufferWindow &&
              sizeof(PairPage)<=PXIeEightBufferBytes && alignof(PairPage)==8);
template<bool pair> struct PageFor {using type=Page;};
template<> struct PageFor<true> {using type=PairPage;};

template<unsigned slots,bool joint=false>
class BufferSlots {
    static_assert(slots==2 || slots==4 || slots==8 || slots==16);
    static constexpr bool pairOnly=slots==2 && !joint;
public:
    using Witness=typename SlotReader<slots>::Witness;
    using Compact=typename SlotReader<slots>::Deep;
    using Page=typename PageFor<pairOnly>::type;
    using Deep=dma::WaveTransfer<true,true,false,false,slots,false,true,pairOnly ? PXIeSweep8M:PXIeSweep512K>;
    static constexpr unsigned windows=pairOnly ? 3u:unsigned(PXIeBufferWindows), span=2*slot/slots;
    static constexpr unsigned frames=pairOnly ? PXIePairBufferPerSlot:PXIeSegmentBufferFrames;
    static constexpr unsigned perSlot=joint ? unsigned(PXIeJointBlockPages):
        pairOnly ? PXIePairBufferPerSlot:PXIeSegmentBufferPerSlot;
    static constexpr unsigned total=slots*perSlot, payload=pairOnly ? PXIePairBufferWindow:PXIeBulkWindowBytes;
    static constexpr unsigned marker=pairOnly ? PXIePairBufferMarker:PXIeSegmentBufferMarker;
    static constexpr unsigned stride=pairOnly ? PXIePairBufferBlock:PXIeBulkBlockBytes, last=bytes+align-payload;
    static constexpr unsigned seam=payload-stride, finalSeam=(windows-2)*stride+payload-last;
    static_assert(bytes==PXIeSegmentBytes && (pairOnly ? windows+1==frames :
                  (windows==43 && windows*PXIeBulkUnits==count && last==PXIeSegmentLast)));
    static_assert(pairOnly ? (Deep::stoppedPair && Deep::extent==PXIeEightBufferBytes) : !Deep::stoppedPair);
    static_assert(seam==256 && finalSeam==(pairOnly ? 896u:16256u) && last%align==0 &&
                  last>(windows-2)*stride && last<(windows-1)*stride);
    static_assert(Deep::limit==payload && Deep::slotSpan==span && Witness::limit==shortSize &&
                  Compact::limit==longSize && Compact::slotSpan==span && Witness::slotSpan==span);
    static_assert(128+320+payload<=sizeof(Page) && sizeof(Evidence)==256);
    bool active=false;
    Fault fault=Fault::none;
    unsigned accepted=0, transfers=0;
    bool beginJoint(SlotReader<slots> &index,Response *diagnostic) {
        static_assert(joint && !pairOnly && perSlot==Page::perSlot);
        if (attempted || (diagnostic && slots!=2)) return false;
        attempted=true;
        response=diagnostic;
        if (!index.handoff(records)) return fail(Fault::plan);
        return validate();
    }
    bool complete() const {
        return attempted && !active && !executing && fault==Fault::none && pages==total &&
               accepted==slots*frames && transfers==planned && anchors==slots &&
               seams==slots*(frames-2) && retained==slots*bytes;
    }
    bool beginReceiver(const uint64_t *events,unsigned n,uint64_t prior=0) {
        static_assert(pairOnly);
        if (attempted) return false;
        attempted=true;
        Receiver rx{};
        if (!rx.parse(events,n) || prior>=(uint64_t(1)<<61) ||
            (prior && rx.slots.record[0].start<prior+PXIeCrossPostTicks)) return fail(Fault::plan);
        for (unsigned i=0;i<slots;++i) records[i]=rx.slots.record[i];
        resumed=prior!=0;
        return validate();
    }
    bool beginSegments(const Segmented<slots,false> &index) {
        static_assert(!pairOnly);
        if (attempted) return false;
        attempted=true;
        if (!index.valid()) return fail(Fault::plan);
        for (unsigned i=0;i<slots;++i) records[i]=*index.at(i);
        return validate();
    }

    template<class Get>
    bool next(unsigned number,Page &page,Get get) {
        if (!active || executing || fault!=Fault::none || number!=pages || number>=total) return false;
        executing=true;
        page.clear();
        const unsigned segment=number/perSlot, before=transfers;
        const auto &r=records[segment];
        const auto range=pageAt(r,number%perSlot);
        if (!range.count || range.first+range.count>frames ||
            accepted!=segment*frames+range.first) return fail(Fault::plan);
        for (unsigned j=0;j<range.count;++j) {
            const unsigned local=range.first+j;
            Plan p;
            if (!plan(r,local,p) || (p.length==payload && range.count!=1)) return fail(Fault::plan);
            const uint8_t *data=nullptr;
            if (!local) data=receive<Witness>(page,before,segment,p,get);
            else if (p.length==payload) data=receive<Deep>(page,before,segment,p,get);
            else if constexpr (!pairOnly) data=receive<Compact>(page,before,segment,p,get);
            if (!data) return fail(Fault::transfer);
            if (!local) {
                witnessAt=p.logical;
                matched=0;
                __builtin_memcpy(reference,data,shortSize);
            } else if (!consume(segment,local,p,data)) return false;
            ++accepted;
        }
        ++pages;
        executing=false;
        if (pages==total) {
            active=false;
            if (!complete()) return fail(Fault::length);
        }
        auto *v=page.receipt;
        v[2]=pages;v[3]=transfers-before;v[4]=accepted;v[5]=transfers;v[6]=retained;
        v[7]=peak;v[8]=masterUS;v[9]=pages==total;v[10]=2;
        return true;
    }
private:
    struct Plan:Request {
        unsigned skip=0,keep=0,overlap=0;
    };
    Record records[slots]{};
    Response *response=nullptr;
    bool attempted=false,executing=false,resumed=false;
    unsigned pages=0,planned=0,anchors=0,seams=0,retained=0,matched=0,peak=0,priorLength=0;
    uint64_t masterUS=0,witnessAt=0;
    uint8_t reference[shortSize]{},previous[pairOnly ? finalSeam:longSize]{},joined[pairOnly ? 1:longSize]{};
    bool fail(Fault f) {
        active=executing=false;
        fault=f;
        return false;
    }
    static PXIeSegmentPage pageAt(const Record &r,unsigned page) {
        if constexpr (pairOnly) return {page,1};
        if constexpr (joint) return PXIeJointBlockPageAt(PXIeSegmentGroup(r.base(),span),page);
        return PXIeSegmentPageAt(PXIeSegmentGroup(r.base(),span),page);
    }
    static PXIeSegmentWindow at(const Record &r,unsigned local) {
        if constexpr (pairOnly) return {local==windows ? last:(local-1)*stride,payload};
        return PXIeSegmentAt(PXIeSegmentGroup(r.base(),span),local);
    }
    static bool plan(const Record &r,unsigned local,Plan &out) {
        if (local>=frames) return false;
        out.skip=local>1 ? 0:unsigned(r.first*width-r.base());
        if (!local) {
            out.keep=PXIeRecordPoints*width;
            return r.anchor<span>(out) && (!pairOnly || out.parts==1) &&
                   out.logical>=r.first*width && out.logical+shortSize<=(r.first+groups)*width;
        }
        const auto w=at(r,local);
        const uint64_t start=r.base()+w.offset;
        if (w.length==payload) {
            const unsigned seek=start%span;
            if (seek%align || seek>span-payload || start>r.written ||
                r.written-start<payload || r.written-start>span) return false;
            out.logical=start;out.length=payload;out.parts=1;
            out.read[0]={seek,0,payload};
        } else if (pairOnly || w.length!=longSize || !out.template build<span>(start,longSize,r.written)) return false;
        const bool more=local+1<frames;
        const uint64_t end=more ? r.base()+at(r,local+1).offset:(r.first+groups)*width;
        if (end<=start+out.skip || end>start+w.length) return false;
        out.keep=unsigned(end-start-out.skip);
        out.overlap=more ? unsigned(start+w.length-end):0;
        return !more || (out.overlap>=seam && out.overlap<=sizeof(previous) &&
                        out.overlap<at(r,local+1).length);
    }
    bool validate() {
        for (const auto &r:records) {
            if ((pairOnly && r.written>span) || (!joint && (r.first%8 || r.tdc)) || r.origin.code ||
                r.live.enabled() ||
                r.base()+last+payload>r.written || r.written-r.base()>span) return fail(Fault::plan);
            unsigned physical=0;
            for (unsigned i=0;i<frames;++i) {
                Plan p;
                if (!plan(r,i,p)) return fail(Fault::plan);
                physical+=p.parts;
            }
            if (physical<frames || physical>frames+(pairOnly ? 0:3)) return fail(Fault::plan);
            planned+=physical;
        }
        active=true;
        return true;
    }
    bool consume(unsigned segment,unsigned local,const Plan &p,const uint8_t *data) {
        if (p.logical+p.skip!=records[segment].first*width+(retained-segment*bytes))
            return fail(Fault::length);
        if (local>1) {
            if (!priorLength || priorLength>=p.length || __builtin_memcmp(previous,data,priorLength))
                return fail(Fault::overlap);
            ++seams;
        }
        if (matched<shortSize && witnessAt+matched<p.logical+p.length) {
            const uint64_t next=witnessAt+matched;
            if (next<p.logical) return fail(Fault::anchor);
            const unsigned at=unsigned(next-p.logical), available=p.length-at;
            const unsigned compare=available<shortSize-matched ? available:shortSize-matched;
            if (__builtin_memcmp(data+at,reference+matched,compare)) return fail(Fault::anchor);
            matched+=compare;
            if (matched==shortSize) ++anchors;
        }
        if constexpr (joint) {
            if (response && !response[segment].addBytes(data+p.skip,p.keep)) return fail(Fault::response);
        }
        priorLength=p.overlap;
        if (priorLength) __builtin_memcpy(previous,data+p.length-priorLength,priorLength);
        retained+=p.keep;
        if (local+1==frames && (matched!=shortSize || retained!=(segment+1)*bytes))
            return fail(Fault::length);
        return true;
    }
    template<class Wave,class Get>
    const uint8_t *receive(Page &page,unsigned before,unsigned segment,const Plan &p,Get &get) {
        if (!p.parts || p.parts>2 || p.length!=Wave::limit ||
            (p.parts==2 && p.length>sizeof(joined))) return nullptr;
        unsigned copied=0;
        for (unsigned part=0;part<p.parts;++part) {
            const auto &s=p.read[part];
            const unsigned number=transfers-before;
            const bool resume=resumed || transfers;
            if (number>=Page::capacity || (Wave::bulkWindow && number) ||
                s.seek%align || s.seek>span-p.length || !s.keep || s.keep>p.length ||
                s.skip>p.length-s.keep || copied>p.length-s.keep || (s.keep|s.skip)%align ||
                s.seek+s.skip!=(p.logical+copied)%span) return nullptr;
            auto &item=page.transfers[number];
            auto *h=item.header;
            h[2]=dma::pair(pages+1,accepted);
            h[3]=dma::pair(part,p.parts);
            h[4]=p.logical;
            h[5]=dma::pair(s.seek,p.length);
            h[6]=dma::pair(p.skip,p.keep);
            h[7]=dma::pair(segment,transfers);
            ++transfers;
            const auto *w=get(static_cast<const Wave *>(nullptr),segment,s.seek,resume);
            if (!w || w->slot!=segment || w->seek!=s.seek || w->resuming!=resume ||
                !w->validSeek() || !w->qualified()) return nullptr;
            w->meta(item.bus.link);
            w->details(item.bus.details);
            // Keep a large copy within the entire byte carrier. Never
            // index past the shorter Physical::data member.
            const auto *raw=reinterpret_cast<const uint8_t *>(w->payload);
            if constexpr (Wave::bulkWindow && !pairOnly)
                __builtin_memcpy(reinterpret_cast<uint8_t *>(&page)+128+320,raw,Wave::limit);
            else __builtin_memcpy(item.data,raw,Wave::limit);
            if (peak<w->bus.masterUS) peak=w->bus.masterUS;
            masterUS+=w->bus.masterUS;
            if (p.parts==1) return s.keep==p.length ? raw:nullptr;
            if constexpr (!pairOnly && !Wave::bulkWindow) __builtin_memcpy(joined+copied,raw+s.skip,s.keep);
            else return nullptr;
            copied+=s.keep;
        }
        return copied==p.length ? joined:nullptr;
    }
};
using BufferReader=BufferSlots<2>;

template<class Owner,unsigned slots=2>
class BufferBatch {
    Owner *owner=nullptr;
    uint64_t entry=0;
    unsigned pages=0,frames=0,physical=0;
    bool busy=false,failed=false,closed=false;
public:
    using WindowReader=BufferSlots<slots>;
    using Page=typename WindowReader::Page;
    static constexpr unsigned perSlot=WindowReader::perSlot;
    bool bind(Owner &s,uint64_t registry) {
        if (owner || !registry || !s.ready() || s.framesRead() || s.transfers() ||
            s.outcome().change.key || !pxieTomicBufferLayout(PXIeStampAPI,slots,s.outcome().request()) ||
            s.report().channel!=2 || s.report().rising || s.report().selection)
            return false;
        owner=&s;
        entry=registry;
        return true;
    }
    unsigned delivered() const {return pages;}
    bool accepted() const {return closed && !failed;}
    bool aborted() const {return failed;}
    bool mayRead(uint64_t registry,uint64_t sequence) const {
        return owner && registry==entry && pages<WindowReader::total && sequence==pages+1 &&
               !busy && !failed && !closed && owner->ready() &&
               owner->framesRead()==frames && owner->transfers()==physical;
    }
    template<class Get>
    bool next(uint64_t registry,uint64_t sequence,Page &page,Get get) {
        if (!mayRead(registry,sequence)) return false;
        busy=true;
        if (!owner->next(pages,page,get) || page.receipt[2]!=sequence ||
            page.receipt[3]<1 || page.receipt[3]>Page::capacity ||
            page.receipt[4]<=frames || page.receipt[4]!=owner->framesRead() ||
            page.receipt[5]!=physical+page.receipt[3] || page.receipt[5]!=owner->transfers() ||
            (sequence==WindowReader::total ? !owner->complete():!owner->ready())) {
            page.clear();
            failed=true;
            busy=false;
            return false;
        }
        frames=owner->framesRead();
        physical=owner->transfers();
        page.receipt[0]=dma::pair(PXIeStampAPI,WindowReader::marker);
        page.receipt[1]=entry;
        for (unsigned i=0;i<page.receipt[3];++i) {
            page.transfers[i].header[0]=page.receipt[0];
            page.transfers[i].header[1]=entry;
        }
        ++pages;
        busy=false;
        return true;
    }
    bool commit(uint64_t registry,uint64_t sequence) {
        if (!owner || busy || failed || closed || entry!=registry || pages!=WindowReader::total ||
            sequence!=WindowReader::total+1 || !owner->complete()) return false;
        closed=true;
        return true;
    }
};
} // namespace topaz::analog::fullRate
