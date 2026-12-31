#pragma once
#include "TomicLiveRef.hpp"

namespace topaz::analog::deep {
using dma::pair;
using Wave=dma::WaveTransfer<true,true,false,false,1,false,true,0,PXIeBulkWindowBytes,true>;
constexpr unsigned span=PXIeDeepGroups*8u, bytes=Wave::limit, align=128, maxOverlap=384;
static_assert(span==(1u<<31) && Wave::slotSpan==span && Wave::seekShift==8);
static_assert(PXIeDeepPages==4370 && bytes==491776 && PXIeDeepHeaderWords==48 &&
              PXIeDeepHeaderWords*8+bytes<=PXIeLiveDMAOffset);

// Distribute the last partial transfer over the whole slot. No request
// straddles the physical end. Adjacent windows share 256 or 384 bytes.
constexpr unsigned seekAt(unsigned i) {
    return unsigned(uint64_t(i)*((span-bytes)/align)/(PXIeDeepPages-1))*align;
}
static_assert(seekAt(0)==0 && seekAt(PXIeDeepPages-1)+bytes==span &&
              bytes-seekAt(1)==maxOverlap);

// Old three-word requests always mean the entire board at full rate. The
// optional fourth word is a point count per input. Its upper half carries
// the rate and position tag of ordinary Live. It is absent for a preset
// position at full rate, so every request has exactly one spelling. It is
// never an address.
constexpr uint64_t rateRoute(uint64_t extra) {return extra>>32<<32;}
inline bool resize(liveRef::Choice &c,uint64_t extra) {
    c.resident=true;
    c.residentGroups=PXIeDeepGroups;
    if (extra) {
        const auto points=uint32_t(extra);
        if (!points || points%2) return false;
        c.residentGroups=points/2;
    }
    return c.valid() && extra>>32==PXIeLiveRefRate(c.divider,c.quarter,c.permille);
}

// One object belongs to the client that armed this exact attachment.
// No mapped memory, IOVA, board lock or credit survives a method return.
struct Reader {
    unsigned length=span,pages=PXIeDeepPages;
    unsigned position(unsigned i) const {
        return unsigned(uint64_t(i)*((length-bytes)/align)/(pages-1))*align;
    }
    uint32_t ordinal=0,next=0,covered=0,rolling=0;
    uint64_t reference=0,written=0,center=0;
    unsigned witnessAt=0,verified=0,maxMasterUS=0;
    bool resumed=false;
    uint64_t tail[maxOverlap/8]{},witness[align/8]{};

    bool bind(const liveRef::Series<1> &s,unsigned epoch) {
        if (ordinal || s.stage!=8 || !s.hit() || !s.choice.resident || !s.choice.passiveInput() ||
            !s.index.at(0) || !s.choice.ordinal) return false;
        const auto &a=*s.index.at(0);
        if (!s.choice.depth().valid()) return false;
        length=s.choice.residentGroups*8u;
        pages=(length-PXIeStreamOverlap+PXIeBulkBlockBytes-1)/PXIeBulkBlockBytes;
        if (!(a.live==s.choice.depth()) || !a.reference || a.written<length || a.written%64 ||
            a.referenceGroup()<(a.written-length)/8 || a.referenceGroup()>=a.written/8) return false;
        ordinal=s.choice.ordinal;
        rolling=epoch;
        written=a.written;
        center=a.referenceGroup();
        reference=a.reference;
        resumed=s.reader.rearmed;
        witnessAt=unsigned(center%(length/8))*8/align*align;
        return true;
    }
    bool ready() const {return next==pages+1 && covered==length && verified==1;}
    bool accepts(uint64_t token,const liveRef::Journal &book,unsigned epoch,bool commit) const {
        return ordinal && epoch==rolling && ordinal==book.ordinal && book.pending &&
            book.lastReference==reference && book.stopped.fromRef && book.stopped.records==1 &&
            !book.stopped.raw && token==pair(next,ordinal) &&
            (commit ? ready():next<=pages);
    }
    unsigned seek() const {
        if (next) return position(next-1);
        // Independent read centred on the physical trigger, before the scan.
        const unsigned start=witnessAt>bytes/2 ? witnessAt-bytes/2:0;
        return start>length-bytes ? length-bytes:start;
    }
    bool append(unsigned at,const uint64_t *data) {
        if (!data || next>pages || at!=seek() || at%align || at>length-bytes) return false;
        const auto end=at+bytes;
        if (!next) {
            if (covered || witnessAt<at || witnessAt+align>end) return false;
            __builtin_memcpy(witness,data+(witnessAt-at)/8,align);
        } else {
            if (at>covered || end<=covered) return false;
            const unsigned shared=covered-at;
            if (next==1 ? shared!=0:(shared<PXIeStreamOverlap || shared>=bytes ||
                __builtin_memcmp(tail,data,shared<maxOverlap ? shared:maxOverlap))) return false;
            if (witnessAt>=covered && witnessAt<end) {
                if (verified || witnessAt+align>end ||
                    __builtin_memcmp(witness,data+(witnessAt-at)/8,align)) return false;
                verified=1;
            }
            // Small rings can have wider overlaps. Compare the next page's
            // prefix here and the complete overlap in the host audit.
            if (next<pages) {
                const unsigned start=position(next);
                if (start<=at || start+PXIeStreamOverlap>end) return false;
                const unsigned overlap=end-start;
                __builtin_memcpy(tail,data+(start-at)/8,overlap<maxOverlap ? overlap:maxOverlap);
            }
            covered=end;
        }
        ++next;
        return next<=pages || ready();
    }
    void receipt(uint64_t *h,uint64_t id,unsigned index,unsigned at,unsigned skip) const {
        h[0]=pair(PXIeDeepSignature,PXIeDeepVersion);
        h[1]=id;
        h[2]=pair(index,ordinal);
        h[3]=pair(at,skip);
        h[4]=written;
        h[5]=center;
        h[6]=reference;
        h[7]=pair(covered,next);
        h[8]=pair(witnessAt,verified);
        h[9]=pair(maxMasterUS,rolling);
        h[10]=pair(length,pages);
        h[11]=pair(bytes,PXIeDeepHeaderWords);
        h[12]=h[13]=h[14]=h[15]=0;
    }
    template<class Input>
    bool transfer(Input &input,Wave &wave,uint64_t id,liveRef::Page &page,uint64_t *reply) {
        if (next>pages || !id || !reply || !ordinal) return false;
        const unsigned index=next,at=seek(),skip=index ? covered-at:0;
        wave.residentSpan=length;
        wave.seek=at;
        wave.liveRefWindow=true;
        wave.resuming=resumed || index!=0;
        if (!wave.validSeek() || !input.read(wave) || !wave.qualified() ||
            wave.seek!=at || !append(at,wave.payload)) return false;
        if (wave.bus.masterUS>maxMasterUS) maxMasterUS=wave.bus.masterUS;
        auto *h=page.contents;
        receipt(h,id,index,at,skip);
        wave.details(h+16);
        wave.meta(h+32);
        __builtin_memcpy(h+PXIeDeepHeaderWords,wave.payload,bytes);
        __builtin_memcpy(reply,h,16*8);
        return true;
    }
};
} // namespace topaz::analog::deep
