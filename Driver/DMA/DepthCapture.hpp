#pragma once
#include "../Trigger/CrossIndex.hpp"
#include "../../Shared/Headers/StreamRing.h"
#include "DMAWave.hpp"

namespace topaz::depth {
constexpr unsigned pre=PXIeDepthPre, post=PXIeDepthPost, groups=pre+post;
constexpr unsigned keptBytes=groups*8, stride=PXIeCrossStride, size=PXIeStreamWindowBytes;
constexpr unsigned step=PXIeStreamBlockBytes, count=PXIeDepthCount, width=PXIeDepthPerBatch;
constexpr unsigned tail=keptBytes+128-size, batches=PXIeDepthBatches;
static_assert(PXIeCrossDivisor==1 && pre==8*PXIeCrossPreTicks && post==8*(PXIeCrossPostTicks-9));
static_assert(tail%128==0 && tail>(count-2)*step && tail<(count-1)*step);
static_assert(count==width*batches && width>1 && dma::DepthWave::slotSpan==stride &&
              dma::DepthWave::limit==size && dma::DepthWave::seekShift==9 && size%128==0);
static_assert(PXIeDepthBatch>=PXIeStreamFirst+PXIeStreamBlocks*PXIeStreamSelectorStride &&
              PXIeDepthReceipt<PXIeRingFour && unsigned(PXIeDepthMemory)!=unsigned(PXIeRingMemory));
static_assert(PXIeDepthCount*PXIeStreamWindowBytes<UINT32_MAX/2);

// IOKit queries the original descriptor again on unmap. An existing
// read-only view on this same user client does not allocate a new view,
// start another batch or advance the recording journal.
enum class ViewAction { deny, allocate, reuse };
constexpr ViewAction viewAction(bool existing, bool otherView, bool fresh) {
    if (otherView) return ViewAction::deny;
    if (existing) return ViewAction::reuse;
    return fresh ? ViewAction::allocate : ViewAction::deny;
}

struct Frame {
    uint64_t header[8], link[16], details[16], payload[size/8];
};
static_assert(sizeof(Frame)==PXIeDepthFrameBytes && width*sizeof(Frame)<=PXIeDepthMemoryBytes);

struct Plan {
    uint32_t first=0,reference=0,stopBytes=0,base=0,anchor=0;
    bool derive(const cross::Window &w) {
        if (!w.start || w.reference<=w.start || w.reference-w.start<pre/8 ||
            w.reference-w.start>stride/64 || !w.stop || w.stop>stride/64) return false;
        const uint64_t ref=(w.reference-w.start)*8;
        const uint64_t origin=ref-pre, start=(origin*8)&~uint64_t(127);
        const uint64_t shortFirst=ref-PXIeRecordPoints/2;
        if (w.first!=shortFirst || w.seek!=((shortFirst*8)&~uint64_t(127)) ||
            start+tail+size>w.stop*64 || origin*8+keptBytes>start+tail+size ||
            w.seek<start || w.seek+PXIeWaveBytes>origin*8+keptBytes) return false;
        *this={uint32_t(origin),uint32_t(ref),uint32_t(w.stop*64),uint32_t(start),w.seek};
        return true;
    }
    unsigned seek(unsigned i) const {return base+(i+1==count ? tail:i*step);}
    unsigned overlap(unsigned i) const {return i ? seek(i-1)+size-seek(i):0;}
    unsigned skip(unsigned i) const {return i ? 0:first*8-base;}
    unsigned keep(unsigned i) const {
        const unsigned end=i+1<count ? seek(i+1):(first+groups)*8;
        return end-seek(i)-skip(i);
    }
    bool covers(unsigned i) const {
        return i<count && stopBytes<=stride && seek(i)%128==0 && seek(i)<=stopBytes &&
            size<=stopBytes-seek(i) && keep(i)>0 && skip(i)+keep(i)<=size &&
            (!i || (seek(i)>seek(i-1) && overlap(i)>=256 && overlap(i)<size));
    }
};

// Journal belongs to the device. A cursor and its read-only batch buffer
// belong to the connecting, code-signed client. A new connection cannot
// resume a partially published slot, change its position, or issue a retry.
struct Journal {
    unsigned closed=0;
    bool open=false,failed=false;
    bool fresh() const {return !failed && !open && closed<PXIeRecordSegments;}
};

struct Cursor {
    Frame *frames=nullptr;
    unsigned slot=PXIeRecordSegments,next=0,compared=0,matched=0,masterMax=0;
    uint64_t masterTotal=0;
    bool committed=false;
    enum class Error:uint32_t {none=0,layout,transfer,overlap,anchor,finish};
    Error error=Error::none;

    bool allowed(const Journal &j,uint64_t seq) const {
        if (!frames || j.failed || j.closed>=PXIeRecordSegments || committed ||
            next>=count || next%width || error!=Error::none ||
            seq!=1+j.closed*batches+next/width) return false;
        if (!next) return j.fresh() && slot==PXIeRecordSegments;
        return j.open && slot==j.closed;
    }
    bool fail(Journal &j,Error e) {
        j.failed=true;
        error=e;
        return false;
    }
    bool exact(const Plan &p,unsigned i,const dma::DepthWave &w) const {
        return w.slot==slot && w.seek==p.seek(i) && w.validSeek() && w.qualified();
    }
    bool copy(Journal &j,const Plan &p,const dma::CrossWave &anchorWave,
              const dma::DepthWave &w,uint64_t id) {
        const auto i=next;
        if (!exact(p,i,w)) return fail(j,Error::transfer);
        if (i) {
            const auto &last=frames[(i-1)%width];
            const unsigned n=p.overlap(i)/8;
            if (last.header[0]!=dma::pair(i-1,p.seek(i-1))) return fail(j,Error::overlap);
            for (unsigned k=0;k<n;++k)
                if (last.payload[size/8-n+k]!=w.payload[k]) return fail(j,Error::overlap);
            ++matched;
        }
        if (w.seek<=p.anchor && p.anchor+PXIeWaveBytes<=w.seek+size) {
            for (unsigned k=0;k<PXIeWaveBytes/8;++k)
                if (w.payload[(p.anchor-w.seek)/8+k]!=anchorWave.payload[k]) return fail(j,Error::anchor);
            ++compared;
        }
        auto &f=frames[i%width];
        f.header[0]=dma::pair(i,w.seek);
        f.header[1]=dma::pair(slot,1+slot*batches+i/width);
        f.header[2]=dma::pair(p.first,p.reference);
        f.header[3]=dma::pair(p.stopBytes,p.overlap(i));
        f.header[4]=dma::pair(p.skip(i),p.keep(i));
        f.header[5]=dma::pair(p.anchor,count);
        f.header[6]=dma::pair(PXIeStampAPI,0x5160d001u);
        f.header[7]=id;
        w.meta(f.link);
        w.details(f.details);
        for (unsigned k=0;k<size/8;++k) f.payload[k]=w.payload[k];
        masterTotal+=w.bus.masterUS;
        if (w.bus.masterUS>masterMax) masterMax=w.bus.masterUS;
        ++next;
        return true;
    }
    template<class Read>
    bool batch(Journal &j,uint64_t seq,const Plan &p,const dma::CrossWave &anchorWave,
               uint64_t id,Read &&read) {
        if (!allowed(j,seq) || !id || !anchorWave.qualified() ||
            anchorWave.slot!=j.closed || anchorWave.seek!=p.anchor) return false;
        if (!next) {slot=j.closed;j.open=true;}
        for (unsigned k=0;k<width;++k) {
            if (!p.covers(next)) return fail(j,Error::layout);
            // Allocate away from the DriverKit call stack. Retain no DMA
            // addresses or mappings in the CPU frame or the preceding batch.
            auto *w=new dma::DepthWave{};
            if (!w) return fail(j,Error::transfer);
            w->slot=slot;
            w->seek=p.seek(next);
            w->resuming=true;
            const bool success=read(*w,next);
            const bool copied=success && copy(j,p,anchorWave,*w,id);
            delete w;
            if (!success) return fail(j,Error::transfer);
            if (!copied) return false;
        }
        if (next==count && (compared!=1 || matched!=count-1)) return fail(j,Error::finish);
        return true;
    }
    bool canCommit(const Journal &j,uint64_t seq) const {
        return !committed && frames && !j.failed && j.open && slot==j.closed &&
            slot<PXIeRecordSegments && seq==1+slot && next==count &&
            error==Error::none && compared==1 && matched==count-1;
    }
    void commit(Journal &j) {j.open=false; ++j.closed; committed=true;}
    void report(uint64_t id,const Plan &p,uint64_t *out) const {
        out[0]=PXIeStampAPI; out[1]=id; out[2]=slot; out[3]=next;
        out[4]=p.first; out[5]=p.reference; out[6]=p.stopBytes; out[7]=p.base;
        out[8]=p.anchor; out[9]=matched; out[10]=compared; out[11]=masterMax;
        out[12]=masterTotal; out[13]=uint32_t(error); out[14]=committed; out[15]=keptBytes;
    }
};
} // namespace topaz::depth
