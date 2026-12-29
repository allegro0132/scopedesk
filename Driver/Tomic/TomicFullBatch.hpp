#pragma once
#include "TomicFullEdge.hpp"
#include "../../Shared/Headers/SegmentBuffer.h"

// Transport prototype for a completed, full-rate analog session. No
// UserClient selector. Neither the physical seeks nor the split points
// are parameters of the consuming API. A wire frame always contains a
// whole physical transaction, including any prefix/suffix discarded at
// a wrap. A host can therefore verify both DMA transfers independently.
namespace topaz::analog::fullRate {
struct Physical {
    uint64_t header[8]{};
    Evidence bus{};
    uint64_t data[longSize/width]{};
};
struct Page {
    // 689 logical requests = 53 pages of 13 per slot. At most three
    // additional physical transactions per slot (anchor + two windows).
    static constexpr unsigned logical=13, capacity=16;
    static constexpr unsigned perSlot=Reader::frames/logical, total=perSlot*2;
    static constexpr uint32_t marker=0x5160f101;
    uint64_t receipt[16]{};
    Physical transfers[capacity]{};
    // A last page proves receipt only. Both controllers must return a
    // distinct close acknowledgement after the service accepts the file.
    void acknowledgeCommit(uint64_t *out) {
        __builtin_memcpy(out,receipt,sizeof receipt);
        out[9]=PXIeFullCommitted;
        clear();
    }
    void clear() {
        // Do not manufacture a 489 KiB temporary in the driver stack.
        __builtin_memset(static_cast<void *>(this),0,sizeof *this);
    }
};
static_assert(sizeof(Physical)==PXIeDepthFrameBytes && sizeof(Page)==128+16*PXIeDepthFrameBytes);
static_assert(Reader::frames==Page::logical*Page::perSlot && Page::total==106 &&
              sizeof(Page)<=PXIeDepthMemoryBytes && alignof(Page)==8);
static_assert(longSize<step*2 && step>0 && bytes+longSize*2<slot);

template<class Owner,uint32_t marker,unsigned slots=2,bool allowBlocks=false>
class PacketStream {
    static_assert(slots==2 || (slots==1 && marker==PXIeSingleMarker) || 
                  (slots==4 && (marker==PXIeFourMarker || marker==PXIeLocalFourMarker || marker==PXIeBurstMarker ||
                                marker==PXIeJointBurstMarker || marker==PXIeJointFourMarker)) ||
                  (slots==8 && (marker==PXIeEightMarker || marker==PXIeLocalEightMarker || marker==PXIeBurstEightMarker ||
                                marker==PXIeJointEightMarker || marker==PXIeJointInputEightMarker)) ||
                  (slots==16 && (marker==PXIeSixteenMarker || marker==PXIeLocalSixteenMarker || marker==PXIeBurstSixteenMarker ||
                                 marker==PXIeJointSixteenMarker || marker==PXIeJointInputSixteenMarker)));
    static constexpr unsigned total=Page::perSlot*slots;
    Owner *owner=nullptr;
    uint32_t format=marker;
    Frame frame{};
    uint64_t entry=0,masterTotal=0;
    unsigned pages=0,physical=0,retained=0,maxUS=0;
    unsigned logicalFrames=0;
    bool busy=false,failed=false,closed=false;
    bool reject(Page &page) {
        page.clear();
        failed=true;
        busy=false;
        return false;
    }
public:
    using WindowReader=SlotReader<slots>;
    static constexpr unsigned perSlot=Page::perSlot;
    bool bind(Owner &s,uint64_t registry,bool jointInput=false,record::Origin jointOrigin={},record::Holdoff holdoff={},unsigned window=0) {
        constexpr bool fixedOnly=marker==PXIeJointFourMarker || marker==PXIeJointInputEightMarker ||
                                 marker==PXIeJointInputSixteenMarker;
        if (!jointOrigin.joint() || !holdoff.joint() || !record::jointWindow(window) || !holdoff.valid(slots,window) ||
            ((jointOrigin.code || holdoff.code || window) && !jointInput) ||
            (jointInput && marker!=0x5160f102u && !fixedOnly) ||
            (fixedOnly && !jointInput)) return false;
        if (owner || !registry || !s.ready() || s.framesRead() || s.transfers()) return false;
        if constexpr (marker==PXIeInputMarker || marker==PXIeSingleMarker ||
                      marker==PXIeFourMarker || marker==PXIeEightMarker || marker==PXIeSixteenMarker) {
            const auto origin=s.outcome().origin;
            if (!origin.valid()) return false;
            if (!s.outcome().wait.valid(slots)) return false;
            format=s.outcome().markerFor(marker);
        }
        if (jointInput) format=record::timedMarker(holdoff.tag(jointOrigin.marker(slots==2 ? unsigned(PXIeJointInputMarker):marker)),window);
        owner=&s;
        entry=registry;
        return true;
    }
    bool accepted() const { return closed && !failed; }
    bool aborted() const { return failed; }
    unsigned delivered() const { return pages; }
    bool mayRead(uint64_t registry,uint64_t sequence) const {
        return owner && !busy && !failed && !closed && registry==entry && pages<total &&
               owner->ready() && owner->framesRead()==logicalFrames &&
               owner->transfers()==physical && sequence==pages+1;
    }

    template<class Get>
    bool next(uint64_t registry,uint64_t sequence,Page &page,Get get) {
        if (!mayRead(registry,sequence)) return false;
        busy=true;
        if constexpr (allowBlocks) {
            if (owner->blocked) {
                if (!owner->nextBlock(pages,page,get)) return reject(page);
                auto *v=page.receipt;
                if (v[2]!=sequence || !v[3] || v[3]>Page::capacity ||
                    v[4]<=logicalFrames || v[4]!=owner->framesRead() ||
                    v[5]!=physical+v[3] || v[5]!=owner->transfers() ||
                    v[6]<retained || v[6]>slots*bytes ||
                    (sequence==total ? (!owner->complete() || v[6]!=slots*bytes) : !owner->ready()))
                    return reject(page);
                v[0]=dma::pair(PXIeStampAPI,format); v[1]=entry;
                for (unsigned i=0;i<v[3];++i) {
                    page.transfers[i].header[0]=v[0];
                    page.transfers[i].header[1]=entry;
                }
                v[10]=owner->report().channel; v[11]=owner->report().rising;
                v[12]=owner->report().selection;
                v[15]=PXIeJointBlocksTag;
                logicalFrames=unsigned(v[4]);
                physical=unsigned(v[5]);
                retained=unsigned(v[6]);
                ++pages;
                busy=false;
                return true;
            }
        }
        page.clear();
        const unsigned before=physical;
        for (unsigned i=0;i<Page::logical;++i) {
            const unsigned number=pages*Page::logical+i;
            const unsigned local=physical-before;
            auto receive=[&](auto tag,unsigned segment,unsigned seek,bool resume) -> decltype(tag) {
                if (physical-before>=Page::capacity) return nullptr;
                const auto *wave=get(tag,segment,seek,resume);
                if (!wave || !wave->qualified()) return nullptr;
                auto &record=page.transfers[physical-before];
                record.header[5]=dma::pair(seek,wave->limit);
                for (unsigned k=0;k<wave->limit/width;++k) record.data[k]=wave->payload[k];
                if (maxUS<wave->bus.masterUS) maxUS=wave->bus.masterUS;
                masterTotal+=wave->bus.masterUS;
                ++physical;
                return wave;
            };
            if (!owner->next(number,frame,receive) || frame.number!=number ||
                frame.segment!=pages/Page::perSlot || !frame.parts || frame.parts>2 ||
                physical-before!=local+frame.parts || physical!=owner->transfers())
                return reject(page);
            for (unsigned part=0;part<frame.parts;++part) {
                auto &record=page.transfers[local+part];
                auto *v=record.header;
                v[0]=dma::pair(PXIeStampAPI,format);
                v[1]=entry;
                v[2]=dma::pair(unsigned(sequence),number);
                v[3]=dma::pair(part,frame.parts);
                v[4]=frame.logical;
                v[6]=dma::pair(frame.skip,frame.keep);
                v[7]=dma::pair(frame.segment,before+local+part);
                record.bus=frame.physical[part];
            }
            if (number%Reader::frames) retained+=frame.keep;
        }
        const unsigned n=physical-before;
        if (n<Page::logical || n>Page::capacity || physical>owner->framesRead()+3*slots ||
            (pages+1==total ? (!owner->complete() || retained!=slots*bytes) : !owner->ready()))
            return reject(page);
        ++pages;
        logicalFrames=pages*Page::logical;
        auto *v=page.receipt;
        v[0]=dma::pair(PXIeStampAPI,format); v[1]=entry;
        v[2]=pages; v[3]=n; v[4]=owner->framesRead(); v[5]=physical; v[6]=retained;
        v[7]=maxUS; v[8]=masterTotal; v[9]=owner->complete();
        v[10]=owner->report().channel; v[11]=owner->report().rising;
        v[12]=owner->report().selection;
        // Remaining receipt words and unused page bytes are reserved zero.
        busy=false;
        return true;
    }

    // Host acknowledges only after validating the final page. No waveform
    // transaction can be repeated, including after a failed commit.
    bool commit(uint64_t registry,uint64_t sequence) {
        if (!owner || failed || busy || closed || pages!=total ||
            registry!=entry || sequence!=total+1 || !owner->complete() ||
            retained!=slots*bytes || physical!=owner->transfers()) return false;
        closed=true;
        return true;
    }
};
using Batch=PacketStream<Session,Page::marker>;
} // namespace topaz::analog::fullRate

