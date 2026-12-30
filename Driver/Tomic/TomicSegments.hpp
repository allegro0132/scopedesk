#pragma once
#include "TomicFullWindow.hpp"

// Board memory is fixed for a session. Changing the record count changes
// the physical slot size, never the total aperture or per-window credit.
// This index takes only captured events, not user-supplied seek addresses.
namespace topaz::analog::fullRate {
template<unsigned N, bool analog>
class Segmented {
    static_assert(N==1 || N==2 || N==4 || N==8 || N==16);
public:
    static constexpr unsigned slots=N, span=2*slot/N, memory=N*span;
    static constexpr unsigned words=(4+unsigned(analog))*N, reads=count+1;
    static constexpr unsigned timeBytes=8*words;
    static_assert(memory==(1u<<29) && span%align==0 && bytes+2*longSize<span);
    struct Location {
        uint32_t lower=0, upper=0, seek=0, length=0, skip=0, keep=0;
    };

    bool valid() const {return ready;}
    const Record *at(unsigned index) const {return ready && index<N ? &records[index] : nullptr;}
    // Frame zero is the independent short witness around the reference.
    // Data frames 1..688 must agree with it and all pairwise overlaps.
    bool request(unsigned index,unsigned frame,Request &out) const {
        const Record *r=at(index);
        if (!r || frame>=reads) return false;
        return frame ? r->window<span>(frame-1,out) : r->anchor<span>(out);
    }
    bool locate(unsigned index,unsigned frame,unsigned part,Location &out) const {
        Request x;
        if (!request(index,frame,x) || part>=x.parts) return false;
        const auto &p=x.read[part];
        if (p.seek%align || p.seek>span-x.length || !p.keep ||
            p.keep>x.length || p.skip>x.length-p.keep) return false;
        const unsigned start=index*span;
        out={start,start+span,start+p.seek,x.length,p.skip,p.keep};
        return true;
    }
    // Consume one index per acquisition. A failed attempt leaves no
    // readable prefix. A second parse cannot replace a sealed index.
    enum class Problem : uint32_t { none,reused,setup,tag,order,reference,plan,digital };
    struct Failure {
        Problem kind=Problem::none;
        Record::PlanIssue plan=Record::PlanIssue::none;
        unsigned index=0;
        uint64_t ticks=0,tail=0,phaseLead=0,phaseLag=0;
    };
    // The shared listener receives the same pre-trigger selection
    // as A. Only this explicit path may override the digital origin.
    // An internal offset step can deliver its reference, sync mirror and
    // phase in a different order. Require its own start and stop, allowing
    // the documented adjacent start/stop exchange at either boundary.
    // Never borrow a triplet word. Keep indexing all values by tag ordinal.
    static bool stepTriplet(const uint64_t *raw,unsigned i,unsigned j) {
        if (j>=N || (i!=5*j+1 && i!=5*j+2)) return false;
        const uint64_t *w=raw+5*j;
        const bool first=(w[0]>>61)==2 || (j && (w[-1]>>61)==2 && (w[0]>>61)==4);
        const bool last=(w[4]>>61)==4 || (j+1<N && (w[4]>>61)==2 && (w[5]>>61)==4);
        if (!first || !last) return false;
        unsigned mask=0;
        for (unsigned k=1;k<=3;++k) mask|=1u<<(w[k]>>61);
        return mask==0xa8; // 3, 5 and 7, exactly once
    }
    // Keep wire order in the receipt. Only canonicalize the independent
    // triplets and a single adjacent STOP / START exchange in a pair.
    bool parseLive(const uint64_t *raw,unsigned size,PXIeTomicTDC bounds,
                   unsigned window,Failure *why=nullptr,bool heldReference=false,record::LiveDepth depth={},
                   bool digital=false) {
        static_assert(N<=2 && analog);
        if (digital) return parsePins(raw,size,window,why,heldReference,depth);
        if (attempted || !raw || size!=words || !depth.supports(N) ||
            (N==2 && (window!=2 || !stepTriplet(raw,6,1))) || !stepTriplet(raw,1,0)) {
            if (why) {*why={};why->kind=attempted ? Problem::reused:Problem::order;}
            attempted=true;
            return false;
        }
        uint64_t local[words]{};
        for (unsigned j=0;j<N;++j) {
            const unsigned p=5*j;
            local[p]=raw[p];
            local[p+4]=raw[p+4];
            for (unsigned i=1;i<=3;++i) {
                const unsigned tag=raw[p+i]>>61;
                local[p+(tag==3 ? 1 : tag==7 ? 2 : 3)]=raw[p+i];
            }
        }
        if (heldReference) return parse<false,false,false,false,true>(local,words,bounds,{},why,window,depth);
        return parse(local,words,bounds,{},why,window,depth);
    }
    template<bool joint=false,bool steps=false,bool internalSteps=false,bool fixedListener=false,bool heldReference=false>
    bool parse(const uint64_t *raw,unsigned size,PXIeTomicTDC bounds={},record::Origin origin={},
               Failure *why=nullptr,unsigned inputWindow=0,record::LiveDepth depth={}) {
        if (why) *why={};
        auto fail=[&](Problem kind,unsigned index=0) {
            if (why) {why->kind=kind;why->index=index;}
            return false;
        };
        if (attempted) return fail(Problem::reused);
        attempted=true;
        static_assert(!heldReference || (N<=2 && analog && !joint && !steps && !internalSteps && !fixedListener));
        if (!depth.valid() || (depth.enabled() && (!depth.supports(N) || !analog || joint || steps || internalSteps || fixedListener)) ||
            (heldReference && !depth.supports(N)) || (N==2 && depth.enabled() && inputWindow!=2))
            return fail(Problem::setup);
        static_assert(!joint || (!analog && ((N==2 && fixedListener) || N==4 || N==8 || N==16)));
        if (inputWindow && (steps || internalSteps || inputWindow>2 ||
                            (fixedListener ? !record::jointWindow(inputWindow) :
                             (!analog || joint || PXIeStampAPI<PXIeInputWindowAPI)))) return fail(Problem::setup);
        // The listener arms first. Bound extra turns by its own arm
        // deadline. The physical read still has to fit in one slot.
        static_assert(!fixedListener || joint);
        constexpr bool trainListener=joint && N>4 && !fixedListener;
        constexpr uint64_t usual=trainListener ? uint64_t(PXIeBurstMaxTicks):16ull*span/64;
        const uint64_t maxTicks=inputWindow ?
            uint64_t(60000+(inputWindow==1 ? PXIeInputMediumUS:PXIeInputLongUS))*157+512:usual;
        static_assert(!steps || (!joint && analog && (N==8 || N==16)));
        static_assert(!internalSteps || (!joint && analog && (N==4 || steps)));
        if (!origin.valid() || (trainListener && origin.code) || (joint && !origin.joint()) || (!joint && !analog && origin.code) || !raw || size!=words || (!analog && (bounds.minCode || bounds.maxCode))) return fail(Problem::setup);
        unsigned seen[8]{};
        uint64_t fields[N][8]{};
        for (unsigned i=0;i<size;++i) {
            const unsigned tag=raw[i]>>61;
            const uint64_t value=raw[i]&((1ull<<61)-1);
            constexpr unsigned digital[4]={2,3,7,4};
            constexpr unsigned mask=analog ? 0xbc:0x9c;
            if (!value || !(mask & (1u<<tag)) || seen[tag]>=N ||
                (!analog && tag!=digital[i%4])) return fail(Problem::tag,i);
            const unsigned j=seen[tag]++;
            // Stop and fine phase can straddle the next start. Assign a
            // tag using its own ordinal, never by dividing a word offset.
            const bool early=(tag==5 || tag==7) && j>=seen[3];
            if ((tag==2 && j>seen[7]) || (tag==3 && j>=seen[2]) || (tag==4 && j>=seen[3]) ||
                (early && !(internalSteps && j==seen[3] && seen[2]==j+1 && seen[4]==j && stepTriplet(raw,i,j))))
                return fail(Problem::order,i);
            fields[j][tag]=value;
        }
        uint64_t prev=0;
        for (unsigned i=0;i<N;++i) {
            Record &r=records[i];
            auto &s=fields[i];
            if (!s[2] || s[2]<=prev || (i && s[2]-prev<(depth.enabled()?depth.trail():origin.trail())) ||
                s[3]<=s[2] || s[3]!=s[7]) return fail(Problem::reference,i);
            if constexpr (analog) {
                const auto issue=r.checkPlan<span,steps,heldReference>(s,prev,bounds,origin,inputWindow,depth);
                if (issue!=Record::PlanIssue::none) {
                    if (why) {
                        why->plan=issue;
                        why->ticks=s[3]-s[2];
                        if (s[4]>=why->ticks) why->tail=s[4]-why->ticks;
                        const uint64_t phase=s[5]>>12;
                        if (phase>s[3]) why->phaseLead=phase-s[3];
                        else why->phaseLag=s[3]-phase;
                    }
                    return fail(Problem::plan,i);
                }
            } else {
                const uint64_t dt=s[3]-s[2];
                if (dt<origin.lead() || dt>maxTicks ||
                    s[4]<dt+origin.trail() || s[4]>dt+origin.trail()+8)
                    return fail(Problem::digital,i);
                r={s[2],s[3],0,s[4]*64,dt*PXIeRecordTimeFactor-origin.before(),origin};
                if (!r.contained<span>()) return fail(Problem::digital,i);
            }
            prev=s[3];
        }
        if constexpr (N==2) {
            // Both segments share one deadline, even when they wrap
            // independently. The second writer cannot overlap the first.
            if (depth.enabled() && (fields[1][2]-fields[0][2]<(fields[0][4]-1)*depth.divider+1 ||
                prev-fields[0][2]>uint64_t(heldReference ? PXIeLiveRefHoldUS:PXIeInputLongUS)*157+512))
                return fail(Problem::reference,1);
        }
        ready=true;
        return true;
    }
private:
    // A PFI REF is quantized to the 156.25 MHz event counter. It has no
    // tag 5 or fine phase. Derive both reads directly from the coarse tick.
    bool parsePins(const uint64_t *raw,unsigned size,unsigned window,Failure *why,
                   bool held,record::LiveDepth depth) {
        if (why) *why={};
        auto fail=[&](Problem p,unsigned i=0) {
            if (why) {why->kind=p; why->index=i;}
            return false;
        };
        if (attempted) return fail(Problem::reused);
        attempted=true;
        if (!raw || size!=4*N || !held || !depth.enabled() || !depth.supports(N) ||
            window!=2 || !depth.valid()) return fail(Problem::setup);
        constexpr unsigned tags[]={2,3,7,4};
        constexpr uint64_t limit=uint64_t(PXIeLiveRefHoldUS)*157+512;
        for (unsigned j=0;j<N;++j) {
            uint64_t s[4]{};
            for (unsigned k=0;k<4;++k) {
                const auto v=raw[4*j+k];
                s[k]=v&((1ull<<61)-1);
                if (!s[k] || v>>61!=tags[k]) return fail(Problem::tag,j);
            }
            if (s[0]>=s[1] || s[1]!=s[2] || (j && (s[0]<=records[j-1].reference ||
                s[0]-records[j-1].reference<depth.trail()))) return fail(Problem::reference,j);
            const auto dt=s[1]-s[0];
            const auto stop=(dt+depth.trail())/depth.divider;
            if (dt<depth.lead() || dt>limit || s[3]<stop ||
                s[3]>stop+8 || dt*8/depth.divider<depth.before()) return fail(Problem::digital,j);
            records[j]={s[0],s[1],0,s[3]*64,dt*8/depth.divider-depth.before(),{},depth};
            Request a,b;
            if (!records[j].template liveWindows<span>(a,b) || s[1]-records[0].start>limit)
                return fail(Problem::digital,j);
        }
        return ready=true;
    }
    Record records[N]{};
    bool attempted=false,ready=false;
};
} // namespace topaz::analog::fullRate
