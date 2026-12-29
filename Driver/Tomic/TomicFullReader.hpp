#pragma once
#include "TomicPairIndex.hpp"
#include "TomicSegments.hpp"
#include "../DMA/DMAWave.hpp"

// A completed-board-slot reader. This class has no connection to
// IOUserClient and no caller-provided addresses, windows or controller
// commands. The dual-slot/analog combination is exercised offline.
namespace topaz::analog::fullRate {
struct Evidence {
    uint64_t link[PXIeWaveScalars]{}, details[PXIeWaveScalars]{};
};
template<unsigned bytes> struct WindowFrame {
    static_assert(bytes>=longSize && !(bytes%width));
    uint64_t logical=0;
    unsigned number=0, segment=0, parts=0, skip=0, keep=0;
    Evidence physical[2]{};
    uint64_t data[bytes/width]{};
};
using Frame=WindowFrame<longSize>;

enum class Fault { none, plan, transfer, overlap, anchor, length, response };
template<unsigned slots> struct SlotReader {
    using Witness=dma::WaveTransfer<false,true,false,true,slots>;
    using Deep=dma::WaveTransfer<true,true,false,false,slots>;
    static_assert(slots==1 || slots==2 || slots==4 || slots==8 || slots==16);
    static constexpr unsigned span=2u*slot/slots;
    static constexpr unsigned frames=count+1;
    static constexpr unsigned total=slots*frames;
    static_assert(Deep::limit==longSize && Witness::limit==shortSize &&
                  Deep::slotSpan==span && Witness::slotSpan==span);
    bool attempted=false,active=false,rearmed=false;
    Fault fault=Fault::none;
    unsigned accepted=0, transfers=0, anchors=0, seams=0, retained=0;
    // Live REF uses the identical split-slot transport, but reads just the
    // TDC-centred portion of a single completed slot. No physical seek
    // comes from a client. This path cannot advance a Buffer page reader.
    template<class Wave,class Get,unsigned bytes>
    bool focus(const Record &record,uint64_t absolute,WindowFrame<bytes> &out,Get &get) {
        static_assert(slots<=2 && Wave::slotSpan==span);
        Request request;
        if (attempted || active || fault!=Fault::none || out.segment>=slots ||
            !record.live.supports(slots) ||
            !request.template build<span,Wave::bulkWindow>(absolute,Wave::limit,record.written)) return false;
        return receive<Wave>(request,out,get);
    }
    bool complete() const {
        return attempted && !active && fault==Fault::none && accepted==total && anchors==slots &&
               seams==slots*(count-1) && retained==slots*bytes && transfers>=total && transfers<=total+slots*3;
    }
    bool begin(const uint64_t *events,unsigned n,PXIeTomicTDC bounds,bool repeated=false) {
        if (attempted) return false;
        attempted=true;
        static_assert(slots==2);
        Pair plan;
        if (!plan.parse(events,n,bounds)) return fail(Fault::plan);
        for (unsigned j=0;j<slots;++j) records[j]=plan.record[j];
        rearmed=repeated;
        active=true;
        return true;
    }
    bool beginReceiver(const uint64_t *events,unsigned n,uint64_t prior=0,record::Origin origin={}) {
        if (attempted) return false;
        attempted=true;
        Receiver input{};
        if ((prior && origin.code) || !input.parse(events,n,origin) || (prior && (prior>=(uint64_t(1)<<61) ||
            input.slots.record[0].start<=prior || input.slots.record[0].start-prior<PXIeCrossPostTicks)))
            return fail(Fault::plan);
        rearmed=prior!=0;
        static_assert(slots==2);
        for (unsigned j=0;j<slots;++j) records[j]=input.slots.record[j];
        active=true;
        return true;
    }
    template<bool analog,bool completedInput=false,bool completedJoint=false>
    bool beginSegments(const Segmented<slots,analog> &index,uint64_t previousReference=0) {
        if (attempted) return false;
        attempted=true;
        if (!index.valid()) return fail(Fault::plan);
        static_assert(!completedInput || analog);
        static_assert(!completedJoint || (slots==4 && !completedInput && PXIeStampAPI>=PXIeJointRearmAPI));
        if (previousReference && ((!completedJoint && (!analog ||
             (slots!=2 && (!completedInput || PXIeStampAPI<PXIeInputSeriesDepthAPI)))) ||
            previousReference>=(uint64_t(1)<<61) ||
            index.at(0)->start<=previousReference || index.at(0)->start-previousReference<PXIeCrossPostTicks)) return fail(Fault::plan);
        rearmed=previousReference!=0;
        for (unsigned j=0;j<slots;++j) records[j]=*index.at(j);
        active=true;
        return true;
    }

    // A joint block reader may consume this sealed plan exactly once,
    // before either transport has issued a seek for the record.
    bool handoff(Record (&out)[slots]) {
        if (!active || !attempted || executing || rearmed || fault!=Fault::none || accepted || transfers)
            return false;
        for (unsigned i=0;i<slots;++i) out[i]=records[i];
        active=false;
        return true;
    }
    // The wave allocator must return a fresh, single-use WaveTransfer.
    // The supplied buffers are driver storage. Export a frame only on
    // true, and commit a capture only after complete() passes.
    template<class Get>
    bool next(unsigned number,Frame &out,Get get) {
        if (!active || number!=accepted || accepted>=total || fault!=Fault::none || executing) return false;
        executing=true;
        const unsigned segment=accepted/frames, local=accepted%frames;
        const Record &r=records[segment];
        Request request;
        if (!(local ? r.window<span>(local-1,request) : r.anchor<span>(request))) return fail(Fault::plan);
        out.logical=request.logical;
        out.number=number;
        out.segment=segment;
        out.parts=request.parts;
        if (!local) {
            if (!receive<Witness>(request,out,get)) return false;
            out.skip=unsigned((r.first*width-r.base()));
            out.keep=PXIeRecordPoints*width;
            if (out.skip+out.keep>shortSize) return fail(Fault::length);
            for (unsigned k=0;k<shortSize/width;++k) reference[k]=out.data[k];
            for (unsigned k=shortSize/width;k<longSize/width;++k) out.data[k]=0;
            anchorPosition=request.logical;
            matched=0;
        } else {
            const unsigned i=local-1;
            if (!receive<Deep>(request,out,get)) return false;
            out.skip=r.skip(i);
            out.keep=r.keep(i);
            if (!out.keep || out.skip+out.keep>longSize ||
                out.logical+out.skip!=r.first*width+(retained-segment*bytes)) return fail(Fault::length);
            if (i) {
                const unsigned overlap=r.overlap(i)/width;
                if (!overlap || overlap>=longSize/width) return fail(Fault::overlap);
                for (unsigned k=0;k<overlap;++k)
                    if (previous[longSize/width-overlap+k]!=out.data[k]) return fail(Fault::overlap);
                ++seams;
            }
            // The independent witness can span two successive full windows.
            // Account for every byte once. The shared prefix has already
            // been compared against the previous window above.
            const uint64_t nextByte=anchorPosition+matched;
            if (matched<shortSize && nextByte<out.logical+longSize) {
                if (nextByte<out.logical) return fail(Fault::anchor);
                const unsigned at=unsigned(nextByte-out.logical);
                const unsigned available=longSize-at;
                const unsigned length=available<shortSize-matched ? available:shortSize-matched;
                if (!length || (at|matched|length)%width) return fail(Fault::anchor);
                for (unsigned k=0;k<length/width;++k)
                    if (out.data[at/width+k]!=reference[matched/width+k]) return fail(Fault::anchor);
                matched+=length;
                if (matched==shortSize) ++anchors;
            }
            for (unsigned k=0;k<longSize/width;++k) previous[k]=out.data[k];
            retained+=out.keep;
            if (i+1==count && (matched!=shortSize || retained!=(segment+1)*bytes)) return fail(Fault::length);
        }
        ++accepted;
        executing=false;
        if (accepted==total) {
            active=false;
            if (!complete()) return fail(Fault::length);
        }
        return true;
    }

private:
    Record records[slots]{};
    bool executing=false;
    unsigned matched=0;
    uint64_t anchorPosition=0;
    uint64_t previous[longSize/width]{},reference[shortSize/width]{};
    bool fail(Fault error) {
        active=false;
        executing=false;
        fault=error;
        return false;
    }
    template<class Wave,class Get,unsigned bytes>
    bool receive(const Request &p,WindowFrame<bytes> &out,Get &get) {
        static_assert(Wave::limit<=bytes);
        if (!p.parts || p.parts>2 || p.length!=Wave::limit) return fail(Fault::plan);
        unsigned copied=0;
        for (unsigned i=0;i<p.parts;++i) {
            const auto &slice=p.read[i];
            if (slice.seek%align || slice.seek>span-p.length || slice.skip%align || !slice.keep ||
                slice.keep%align || slice.keep>p.length || slice.skip>p.length-slice.keep ||
                copied>p.length-slice.keep || slice.seek+slice.skip!=(p.logical+copied)%span)
                return fail(Fault::plan);
            const bool resuming=rearmed || transfers!=0;
            ++transfers;
            const Wave *w=get(static_cast<const Wave *>(nullptr),out.segment,slice.seek,resuming);
            if (!w || w->slot!=out.segment || w->seek!=slice.seek || w->resuming!=resuming ||
                !w->validSeek() || !w->qualified()) return fail(Fault::transfer);
            w->meta(out.physical[i].link);
            w->details(out.physical[i].details);
            for (unsigned k=0;k<slice.keep/width;++k) out.data[copied/width+k]=w->payload[slice.skip/width+k];
            copied+=slice.keep;
        }
        if (p.parts==1) out.physical[1]={};
        return copied==p.length || fail(Fault::length);
    }
};
using Reader=SlotReader<2>;
} // namespace topaz::analog::fullRate

