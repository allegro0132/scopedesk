#pragma once
#include "TomicInput.hpp"
#include "../DMA/DMAWindowObjects.hpp"
#include "../../Shared/Headers/ModuleRoute.h"
#include "../../Shared/Headers/RollingRing.h"
#include "../../Shared/Headers/RecordRing.h"

namespace topaz::analog::liveRef {
struct BusInput;
struct HeldInput {
    static constexpr bool paired=false;
    const PXIeLiveRefControl *control=nullptr;
    template<class Run> bool acquire(Run &t) {
        return control && t.out.longLive() && t.out.heldReference && t.observe();
    }
    template<class Run> bool sample(Run &t) {
        // Finish observed tails and holdoff. In state 5, use the same
        // post-STOP proof as a timeout or a receiver-first bus close.
        t.out.cancelled=t.b.r.state==5 && PXIeLiveRefCancelled(control);
        return true;
    }
};
static_assert(PXIeLiveRefHoldUS%PXIeLiveRefPeriodUS==0);
// Every idle poll writes the snapshot/latch pair. Preserve room for
// setup, STOP and cleanup, including the last incomplete tail poll.
static_assert(2u*(PXIeLiveRefHoldUS/PXIeLiveRefSteadyUS+2u+PXIeLiveRefQuickPolls)+200u<=PXIeStreamMaxWrites);
static_assert(uint64_t(PXIeLiveRefStrideLimit)*PXIeCrossStride>(PXIeLiveRefHoldUS+20000ull)*10000);
}
namespace topaz::dma::link {
template<class P,class T,unsigned N>
inline constexpr uint32_t prepareLimitUS<analog::passive::Transfer<P,T,analog::liveRef::BusInput,N>> =
    PXIeLiveRefHoldUS+500000u;
// Only the pre-master wait may grow. The transfer, STOP and cleanup
// watchdogs are identical to the short passive path.
template<class P,class T>
inline constexpr uint32_t prepareLimitUS<analog::passive::Transfer<P,T,analog::liveRef::HeldInput,1>> =
    PXIeLiveRefHoldUS+500000u;
template<class P,class T>
inline constexpr uint32_t prepareLimitUS<analog::passive::Transfer<P,T,analog::liveRef::HeldInput,2>> =
    PXIeLiveRefHoldUS+500000u;
}

// One or two physical analog references per arm. The host may ask again
// only after STOP, timestamp validation, the witnessed read and PCI restore.
// No host address, free-form seek, trigger pulse, timeout or register value.
namespace topaz::analog::liveRef {
namespace fast=fullRate;
using dma::pair;
using Result=passive::SlotOutcome<1>;
using Reader=fast::SlotReader<1>;
// This read-only descriptor is independent of the Buffer transport.
// The publisher is outside the frame. Only the host can acknowledge
// a copied frame using its distinct, writable control descriptor.
struct Page {
    uint64_t contents[PXIeLiveDMAOffset/8]{};
    PXIeLiveDMATrace trace{};
    PXIeLiveBusStamp bus{};
    PXIeLiveRefTrailer trailer{};
    void clear() {__builtin_memset(contents,0,sizeof contents);}
};
constexpr unsigned tile=PXIeLiveRefTile, limit=PXIeLiveRefLimit*tile;
constexpr unsigned words=PXIeLiveRefWords, overlap=PXIeStreamOverlap/8;
static_assert(sizeof(Page)>=(words+limit)*8 && words==32 && tile==2048);
static_assert(__builtin_offsetof(Page,trace)==PXIeLiveDMAOffset && sizeof(PXIeLiveDMATrace)==448);
static_assert(__builtin_offsetof(Page,bus)==PXIeLiveBusOffset && sizeof(PXIeLiveBusStamp)==64);
static_assert(sizeof(Page)==PXIeLiveRefDataBytes && __builtin_offsetof(Page,trailer)==PXIeLiveRefTrailerOffset &&
              PXIeLiveRefTrailerOffset+sizeof(PXIeLiveRefTrailer)==PXIeLiveRefDataBytes);
static_assert(Reader::span==2u*PXIeCrossStride && overlap==32);
static_assert(PXIeLiveRefPairWords==40 && (PXIeLiveRefPairWords+2u*limit)*8<=PXIeLiveDMAOffset);

// Wait for the matching STOP on the other board after closing PCI.
// A passive hit has already committed before a user can stop the
// readout. Finish that one pair on a matching permit. A missing peer
// never authorizes a transfer. No PCI access while waiting.
template<class Timer> bool awaitRead(Timer &timer,PXIeLiveDMATrace &trace,
                                    const PXIeLiveRefControl &control,uint32_t ordinal,
                                    uint64_t captured,const uint32_t *online,uint32_t mode=PXIeLiveReadDiagnostic) {
    if ((mode!=PXIeLiveReadDiagnostic && mode!=PXIeLiveReadPassive) ||
        !ordinal || !captured || !online || PXIeLiveParked(&trace)>=ordinal ||
        PXIeLiveReadPermit(&control)!=PXIeLiveParked(&trace) ||
        PXIeLiveWantsPairedReads(&control)!=mode) return false;
    PXIeLivePark(&trace,ordinal);
    for (unsigned i=0;i<1800;++i) {
        const auto now=timer.nowUS();
        if (now<captured || now-captured>=PXIeLiveGateUS || !__atomic_load_n(online,__ATOMIC_ACQUIRE) ||
            (mode!=PXIeLiveReadPassive && PXIeLiveRefCancelled(&control)) ||
            PXIeLiveWantsPairedReads(&control)!=mode) return false;
        const auto permit=PXIeLiveReadPermit(&control);
        if (permit==ordinal) {
            trace.releasedUS=timer.nowUS();
            return trace.releasedUS>=now && trace.releasedUS-captured<PXIeLiveGateUS;
        }
        if (permit>ordinal) return false;
        timer.delayUS(80);
    }
    return false;
}
template<class Wave> bool traceRead(PXIeLiveDMATrace &log,const Wave &w,uint64_t start,uint64_t end) {
    if (!w.traceLive || !w.liveRefWindow || log.count>=PXIeLiveDMAMax || !start || end<start ||
        (log.count && log.slots[log.count-1].doneUS>start)) return false;
    auto slot=w.progress;
    slot.index=log.count;
    slot.bytes=w.limit;
    if (!PXIeRollingDMAValid(&slot,log.count,w.limit,start,end,w.bus.masterUS)) return false;
    log.masterUS[log.count]=w.bus.masterUS;
    log.slots[log.count++]=slot;
    return true;
}


// Only empty object shells live across an ACK. There are distinct sets for
// timestamps, the witness and the chosen frame size. Never hold a Mapping,
// IOVA, PCI open, or command with DMA in progress while waiting on the host.
template<class Backend>
class Objects {
    template<unsigned bytes> using Pool=dma::WindowObjects<Backend,0,bytes>;
    Pool<dma::page> stamps;
    Pool<PXIeWaveBufferBytes> anchors,shorts;
    Pool<PXIeBulkBufferBytes> frames;
    unsigned credit=0;
    template<class Wave>
    auto &select() {
        static_assert(Wave::engine==1 && (Wave::slotSpan==Reader::span ||
            (Wave::slotSpan==fast::slot && Wave::limit<=PXIeLiveRefLongBytes)));
        if constexpr (Wave::limit==fast::shortSize) return anchors;
        else if constexpr (Wave::limit==fast::longSize) return shorts;
        else {
            static_assert(Wave::limit==PXIeLiveRefMediumBytes || Wave::limit==PXIeLiveRefLongBytes);
            return frames;
        }
    }
public:
    unsigned arms() const {return stamps.closed();}
    unsigned reads() const {return anchors.closed()+shorts.closed()+frames.closed();}
    unsigned reuse() const {
        return arms()+reads()-unsigned(bool(arms()))-unsigned(bool(anchors.closed()))-
            unsigned(bool(shorts.closed()))-unsigned(bool(frames.closed()));
    }
    void endLease() {
        stamps.endLease();
        anchors.endLease();
        shorts.endLease();
        frames.endLease();
        credit=0;
    }
    template<class Create,class Acquire,class Check>
    bool arm(dma::link::Result &r,Backend *&held,Create create,Acquire acquire,Check check) {
        if (arms()>=PXIeLiveRefBatchLimit) return false;
        return stamps.reference(r,held,create,acquire,check);
    }
    template<class Wave,class Access>
    bool read(Wave &w,Access &access) {
        if (!arms() || !w.liveSeek() || !w.validSeek() ||
            access.retained() || !access.available() || !w.begin()) return false;
        if constexpr (Wave::limit!=fast::shortSize) {
            if (credit && credit!=Wave::limit) return false;
            credit=Wave::limit;
        }
        if (!access.identify(w.bus)) {
            w.bus.finished=true;
            w.bus.fail(dma::link::Fault::context);
            return false;
        }
        return select<Wave>().reference(w.bus,access.retained(),[&](){return access.create();},
            [&](auto &window){access.transfer(w,window);},[&](){return w.ok() && access.available();});
    }
};

struct Choice {
    uint32_t ordinal=0,key=0,tiles=0;
    bool test=false,hold=false,batch=false,traverse=false;
    unsigned quarter=0;
    bool dual=false,incomplete=false;
    unsigned holdoff=0;
    uint32_t io=0;
    unsigned divider=1;
    bool resident=false;
    unsigned residentGroups=PXIeDeepGroups;
    unsigned permille=0;
    // Only the MR selector can request a grouped compact record.
    bool compactGroup=false;
    // Only the Multi-Record selector may hold this converter mode open.
    bool oneRecord=false;
    unsigned liveLoad=0;
    // Only the Multi-Record selector can dynamically select a passive band.
    bool multiRecord=false;
    bool recordInput() const {return oneRecord ? oneInput() && valid():passiveInput();}
    bool freePosition() const {return quarter==PXIeFreePosition;}
    uint64_t route() const {return uint64_t(PXIeLiveRefRate(divider,quarter,permille))<<32|io;}
    // A local or multi-record arm may only listen. The two-ended
    // backplane handshake has its own admission check below.
    bool passiveInput() const {
        return (presetKey()==PXIeRollingFront || ((multiRecord || liveLoad) && presetKey())) && inputOnly();
    }
    bool inputOnly() const {
        if (!hold || !batch || test || traverse || incomplete || clockSource() || oneInput() ||
            pxieLiveBusRole(io) || io==PXIeLivePilotRoute || pxieLiveStepPilot(io) ||
            !valid()) return false;
        PXIeLiveIOPlan route{};
        return !io || (pxieLiveIOSetting(io,key,&route) && !route.event && !route.clockOut && !route.dcSlot);
    }
    // Full slots may share only PXI_Trig0 on the passively prepared
    // high-Z front. No pilot, calibration, DC, clock or event output.
    bool groupInput() const {
        if ((!resident && !compactGroup) || (!dual && !pxieLiveBusRole(io)) || !valid() ||
            (!oneRecord && !multiRecord && !liveLoad && presetKey()!=PXIeRollingFront) || !hold || !batch || test || traverse || incomplete || !quarter) return false;
        if (!pxieLiveBusRole(io)) return recordInput();
        PXIeLiveIOPlan route{};
        return PXIeSharedClock && ((io>>16)==0x53ac || (io>>16)==0x53ca) &&
            pxieLiveIOSetting(io,key,&route) && !route.pin && !route.event && !route.clockOut &&
            !route.dcSlot && (pxieLiveBusRole(io)==PXIeLiveBusListener ?
                route.source==PXIeFrontBackplane:!route.digital);
    }
    bool automaticReference() const {
        if (!pxieLiveBusRole(io)) return passiveInput();
        // Only the fixed PXI_Trig0 source and listener are available
        // on the prepared passive front. No steps, phase pilots, CLK
        // or PFI outputs, free-running DMA, or per-card rate changes.
        if (!PXIeSharedClock || !hold || !batch || !quarter || test || traverse || incomplete ||
            resident || divider!=1 || presetKey()!=PXIeRollingFront ||
            ((io>>16)!=0x53ac && (io>>16)!=0x53ca) || !valid()) return false;
        PXIeLiveIOPlan route{};
        return pxieLiveIOSetting(io,key,&route) && !route.event && !route.clockOut && !route.dcSlot;
    }
    bool permitsPairedReads(uint32_t mode) const {
        if (!batch || !quarter || traverse || incomplete) return false;
        const bool source=io>>16==0x53ac,listener=io>>16==0x53ca;
        if (mode==PXIeLiveReadDiagnostic)
            return (source && test && !hold) || (listener && hold && !test);
        return mode==PXIeLiveReadPassive && hold && !test &&
            (source || listener) && (tiles==4 || tiles==16);
    }
    unsigned clockSource() const {return pxieLiveClockSource(io);}
    unsigned baseClock() const {
        return clockSource()==2 ? 0x20dfu:clockSource()==3 ? 0x10ddu:unsigned(PXIeClockControl);
    }
    // One-based input that owns all four converter cores, or zero.
    unsigned oneInput() const {return pxieLiveOneInput(io);}
    uint32_t frontCode() const {return clockSource() ? 0:oneInput() ? pxieLiveOneFront(io):io;}
    uint32_t presetKey() const {return pxieLiveIOPreset(frontCode());}
    record::LiveDepth depth() const {
        return quarter ? record::LiveDepth{tiles,quarter,divider,resident,residentGroups,permille}:record::LiveDepth{};
    }
    uint64_t baseToken() const {
        if (batch) return traverse || test==hold ? 0:PXIeLiveRefBatch(ordinal,key,tiles,test);
        if (traverse) return test && !hold ? PXIeLiveRefSpan(ordinal,key,tiles):0;
        return hold ? (test ? 0:PXIeLiveRefHold(ordinal,key,tiles)):PXIeLiveRefRequest(ordinal,key,tiles,test);
    }
    uint64_t token() const {
        const auto t=PXIeLiveRefPosition(baseToken(),quarter);
        return dual ? PXIeLiveRefHoldoff(t,incomplete,holdoff):((incomplete || holdoff) ? 0:t);
    }
    bool valid() const {
        PXIeSenseChoice p{};
        PXIeTomicPosition pos{};
        if (liveLoad) {
            PXIeLiveIOPlan route{};
            if (liveLoad>3 || !hold || !batch || test || incomplete || traverse || !quarter ||
                !presetKey() || clockSource() || (oneInput() && !oneRecord) ||
                (frontCode() && (!pxieLiveIOSetting(frontCode(),key,&route) ||
                 route.event || route.clockOut || route.dcSlot || route.pin))) return false;
        }
        if (oneRecord && (!oneInput() || !batch)) return false;
        if (resident && (!quarter || !depth().valid() || !hold || !batch || test ||
            traverse || incomplete || clockSource() || (pxieLiveBusRole(io) && ((io>>16)!=0x53ac && (io>>16)!=0x53ca)) ||
            io==PXIeLivePilotRoute || pxieLiveStepPilot(io) || (!oneRecord && !multiRecord && !liveLoad && presetKey()!=PXIeRollingFront))) return false;
        if (divider!=1 && (!quarter || !depth().valid() || !hold || !batch || test ||
            traverse || incomplete || clockSource() || oneInput() || (!resident && !compactGroup && pxieLiveBusRole(io)) || io==PXIeLivePilotRoute ||
            pxieLiveStepPilot(io) || !presetKey())) return false;
        // A free position belongs to a passive input, on one card or two.
        if (permille && !freePosition()) return false;
        if (freePosition() && (!depth().valid() || !hold || test || traverse || incomplete ||
            io==PXIeLivePilotRoute || pxieLiveStepPilot(io))) return false;
        if (!token() || !pxieInputSetting(key,1000,&p,&pos) || p.input>1 || p.rising>1 ||
            p.levelUV%2500 || p.levelUV< -250000 || p.levelUV>250000 ||
            (key&~0xc00u)!=pxieInputSetpoint(1000,p.levelUV/2500,p.input,p.rising,PXIeStampAPI)) return false;
        const int32_t width=int32_t(pxieInputHysteresisPercent(key));
        const auto role=pxieLiveBusRole(io);
        if (role && (!PXIeSharedClock || !batch || !quarter || incomplete || traverse ||
            (role==PXIeLiveBusListener && (test || !hold)))) return false;
        if (pxieLiveStepPilot(io) && (!test || hold || dual || tiles!=16 || quarter!=2)) return false;
        if (io==PXIeLivePilotRoute && (test || !hold || dual || tiles!=16 || quarter!=2)) return false;
        if (clockSource()) {
            if (test || !hold || batch || dual || !quarter || incomplete || traverse ||
                pxieLiveClockKey(clockSource(),pxieLiveClockHz(io))!=io) return false;
        } else if (oneInput()) {
            // Comparator input and sampled input are independent. Every
            // batched request must use the guarded Multi-Record session.
            PXIeLiveIOPlan extra{};
            // Only a disconnected self-test may move the selected input.
            // 0x53 returns to center. 0x56 traverses the normal bias range
            // once for a comparator check, at the same guarded depth.
            if (test && (hold || batch || quarter!=2 || tiles!=16 || width ||
                p.input+1u!=oneInput() || frontCode())) return false;
            if ((!test && (!hold || traverse)) || batch!=oneRecord || !quarter || incomplete ||
                (!oneRecord && (dual || holdoff || resident || compactGroup)) ||
                (dual && !resident && !compactGroup) ||
                (frontCode() && !pxieLiveIOSetting(frontCode(),key,&extra))) return false;
        } else if (io) {
            PXIeLiveIOPlan extra{};
            if (!pxieLiveIOSetting(io,key,&extra) ||
                (test && (extra.source || extra.filter)) || incomplete) return false;
            if (traverse) {
                // Wide filters use the same single-point comparator sweep.
                // Reject any route, output, extra step, or alternate depth.
                if (!test || batch || dual || hold || quarter || width || tiles!=16 ||
                    io!=pxieLiveIOWithBand(0,pxieLiveIOBand(io))) return false;
            } else if (!batch || !quarter) return false;
            if (extra.dcSlot && (!test || dual || tiles!=16 || quarter!=2 || width || hold || traverse))
                return false;
        }
        if (test && width && (!traverse || (p.rising?-p.levelUV:p.levelUV)+10000*width>70000))
            return false;
        return !test || (traverse ? (p.levelUV>=-60000 && p.levelUV<=60000) :
                          p.levelUV==(p.rising?-40000:40000));
    }
    // Do not let an alternative reset threshold change the active DAC.
    // Both plans are local calculations against the attached card's table.
    bool plan(const uint8_t *data,unsigned bytes,PXIeTomicPlan &selected) const {
        const uint32_t loaded=key|(liveLoad<<26);
        if (!valid() || !pxieInputPlanForPreset(data,bytes,loaded,presetKey(),&selected)) return false;
        PXIeLiveIOPlan extra{};
        if (frontCode() && !pxieLiveIOPlan(data,bytes,frontCode(),loaded,&extra)) return false;
        const auto width=pxieInputHysteresisPercent(key);
        if (!width) return true;
        PXIeSenseChoice p{};
        PXIeTomicPlan automatic{};
        if (!pxieInputLevel(key,1000,&p) ||
            !pxieInputPlanForPreset(data,bytes,loaded&~0xc00u,presetKey(),&automatic) ||
            automatic.offsetDAC!=selected.offsetDAC ||
            (p.rising ? automatic.highDAC!=selected.highDAC:automatic.lowDAC!=selected.lowDAC)) return false;
        const double delta=(selected.highV-selected.lowV)-(automatic.highV-automatic.lowV);
        const double difference=delta-(double(width)/100.-.025);
        return difference>=-.0015 && difference<=.0015;
    }
};

struct Journal {
    uint32_t ordinal=0;
    bool pending=false,pairStamp=false;
    uint64_t lastReference=0;
    record::Handoff stopped{};
    bool pinPairStamp=false;
    // Zero for a local acquisition, a timeout, a partial pair or STOP.
    uint32_t acceptedBus=0,busListener=0;
    bool diagnosticBus=false;
    uint64_t busReadyUS=0;
    // The trailing aperture belongs to the preceding REF. Zero if
    // cancelled during its tail. Never infer it from the next request.
    uint64_t lastTrailTicks=0;
    // An automatic acquisition keeps the local timing history, but
    // must never qualify as a phase calibration or a pilot.
    void forgetBus() {
        acceptedBus=busListener=0;
        diagnosticBus=false;
        busReadyUS=0;
    }
    bool hasStop() const {
        return pending && ordinal && stopped.fromRef && stopped.matches(stopped.raw,stopped.records);
    }
    bool select(uint64_t value,bool test,Choice &choice,uint64_t io=0,uint64_t points=0,bool multi=false) const {
        const unsigned tagRate=uint32_t(io>>32);
        const bool placed=tagRate>>22==PXIeFreePositionTag>>22;
        if (tagRate && !placed && (tagRate&0xffff0000u)!=PXIeDeepRateTag) return false;
        const unsigned wire=value>>56;
        const bool spaced=wire>=0x60 && wire<=0x6e && (wire&3u)!=3;
        const unsigned tag=spaced ? 0x5a+(wire&3u):wire;
        const unsigned holdoff=spaced ? 1+(wire-0x60)/4:0;
        const unsigned position=(value>>53)&7u;
        if (position<3 || placed!=(position==3u+PXIeFreePosition)) return false;
        const bool dual=tag>=0x5a && tag<=0x5c;
        Choice c{uint32_t(value>>16),uint32_t(value&65535u),uint32_t((value>>48)&31u),test,
                 tag==0x54 || tag==0x59 || tag==0x5a, tag==0x59 || tag==0x58 || dual,
                 tag==0x56,position-3,dual,tag==0x5c,holdoff,uint32_t(io)};
        c.multiRecord=multi;
        c.oneRecord=multi && c.oneInput();
        c.compactGroup=multi && !points && (dual || pxieLiveBusRole(c.io));
        if (points) {
            if (points>UINT32_MAX || !pxieRecordLength(uint32_t(points)) || c.tiles!=4) return false;
            c.resident=true;
            c.residentGroups=uint32_t(points)/2;
        }
        if (placed) c.permille=tagRate>>12&1023u;
        if (tagRate) c.divider=tagRate&(placed ? 4095u:65535u);
        if (c.route()!=io || !value || c.token()!=value || !c.valid() || c.ordinal!=ordinal+1 ||
            (pending && !hasStop())) return false;
        choice=c;
        return true;
    }
    bool permits(uint64_t op,bool passiveIdle=false) const {
        // A committed handoff belongs to the next ARM. The exclusive
        // passive pin lease touches neither the acquisition counter nor
        // the REF timer. Never consume the handoff or any bus evidence.
        if (pending && op==PXIePFI1Continuous)
            return passiveIdle && hasStop() && !acceptedBus && !busListener && !diagnosticBus && !busReadyUS;
        return !pending || op==PXIeMultiRecord || op==PXIeLiveRef || op==PXIeLiveRefSelfTest || op==PXIeClockInput || op==PXIeBoardTemperature ||
            op==PXIePanelOutput || op==PXIeADCMap || op==PXIeLivePhase || op==PXIeSyncPulse ||
            op==PXIeTopazQuery || op==PXIeTopazRecheck || op==PXIeAnalogQuery ||
            op==PXIeAnalogPage || op==PXIeTrimQuery || op==PXIeCalibrationQuery ||
            (op>=PXIeCalibrationFirst && op<PXIeCalibrationFirst+PXIeCalibrationPages) ||
            PXIeRollingDivisor(op);
    }
};

// The host copies this one frame before explicitly granting reuse of the
// same CPU memory. There is no acknowledgement path to any device DMA.
enum class Next {again,renew,stop,abandoned};
template<class Timer>
Next handoff(Timer &t,const PXIeLiveRefControl &control,PXIeLiveRefTrailer &mailbox,
             uint32_t current,uint32_t previous,uint64_t begin,uint32_t maxArms,
             const uint32_t *online,bool renewable=false) {
    const auto now=t.nowUS();
    if (!online || !__atomic_load_n(online,__ATOMIC_ACQUIRE) || !current || !maxArms ||
        !mailbox.firstOrdinal || current<mailbox.leaseFirst || mailbox.leaseFirst<mailbox.firstOrdinal ||
        current-mailbox.leaseFirst>=maxArms || (renewable && maxArms!=PXIeLiveRefBatchLimit) ||
        (!renewable && mailbox.leaseFirst!=mailbox.firstOrdinal) ||
        PXIeLiveRefConsumed(&control)!=previous || PXIeLiveRefPublished(&mailbox)!=previous ||
        begin>mailbox.beganUS || mailbox.beganUS>mailbox.armedUS ||
        mailbox.armedUS>mailbox.observedUS || mailbox.observedUS>mailbox.capturedUS ||
        mailbox.capturedUS>mailbox.readUS || mailbox.readUS>now) return Next::abandoned;
    const bool due=current-mailbox.leaseFirst+1>=maxArms || now-begin>=PXIeLiveRefBatchUS;
    mailbox.renewalOffered=renewable && due;
    mailbox.leaseBeganUS=begin;
    mailbox.publishedUS=now;
    PXIeLiveRefPublish(&mailbox,current);
    for (unsigned i=0;i<600 && __atomic_load_n(online,__ATOMIC_ACQUIRE);++i) {
        const auto elapsed=t.nowUS()-now;
        const auto ack=PXIeLiveRefConsumed(&control);
        if (elapsed>=PXIeLiveRefAckUS || (ack!=previous && ack!=current)) break;
        if (ack==current) {
            if (PXIeLiveRefCancelled(&control) || current>=UINT32_MAX-1) return Next::stop;
            const auto accepted=PXIeLiveRefRenewal(&control);
            if (accepted) return mailbox.renewalOffered && accepted==current ? Next::renew:Next::abandoned;
            return due ? Next::stop:Next::again;
        }
        t.delayUS(i<32 ? 50:1000);
    }
    return Next::abandoned;
}

// A diagnostic requires a different selector AND a different ticket. Only
// the selected input moves. Check state 5 and an empty event counter before
// moving back to the calibrated centre. A normal arm has no step code.
struct DisconnectedStep {
    static constexpr bool paired=false;
    template<class Run> bool acquire(Run &t) {
        auto &e=t.b.e;
        if (e.channel>1 || e.profile.key()!=pxieLiveIOPreset(e.io.code) || e.profile.loadMask || e.profile.acMask ||
            (!t.out.traverse && e.selection!=pxieInputSetpoint(1000,e.rising?-16:16,e.channel,e.rising,PXIeStampAPI)) ||
            !t.b.serial.identity(e.io.clock())) return false;
        const unsigned other=e.profile.bias[e.channel][e.rising?down:up];
        const unsigned mid=e.profile.bias[e.channel][center];
        if (other<8192 || other>57344 || (e.rising?other+500>=mid:mid+500>=other)) return false;
        // Start each repeated measurement from the same center. In the
        // wide single-step case only the intended crossing occurs armed.
        t.out.testBefore=other;
        if (t.out.parked) {
            if (t.out.traverse || t.out.heldReference || t.b.serial.offsets[e.channel]!=mid ||
                !e.io.parkDC(t.b.serial,e.profile,e.channel,false)) return false;
            // On wide filters a preparatory move away from threshold
            // produced a real completion before the intended edge. Move
            // while disarmed. No added serial command or DMA credit.
            if (!t.out.settledBeforeArm()) return t.observe();
            const auto begin=t.b.c.timer.nowUS();
            if (!t.b.bias(e.channel,!e.rising) || !t.b.serial.identity(e.io.clock()) ||
                t.b.serial.offsets[e.channel]!=other) return false;
            const auto spent=t.b.c.timer.nowUS()-begin;
            if (spent<30000 || spent>40000) return false;
            t.out.biasUS=uint32_t(spent);
            return t.observe();
        }
        const auto before=t.b.c.timer.nowUS();
        if (!t.b.bias(e.channel,!e.rising)) return false;
        const auto elapsed=t.b.c.timer.nowUS()-before;
        if (elapsed<30000 || elapsed>500000) return false;
        t.out.biasUS=uint32_t(elapsed);
        return t.observe();
    }
    template<class Run> bool sample(Run &t) {
        auto &s=t.out;
        auto &b=t.b;
        auto &c=b.c;
        auto &e=b.e;
        const bool second=s.testUS && s.steps()==2;
        auto &when=second ? s.secondTestUS:s.testUS;
        auto &bias=second ? s.secondBiasUS:s.biasUS;
        auto &cursor=second ? s.secondCursor:s.testCursor;
        if (when) return b.r.state==10 || b.r.state==6 || b.r.state==5;
        if (second && !bias && b.r.state==6) return true;
        if (b.r.state==3) return !s.parked || !bias || (s.settledBeforeArm() && !cursor);
        uint32_t status=0;
        const auto prior=cursor;
        if (b.r.state!=5 || !b.serial.command(2) || !b.serial.identity(e.io.clock()) ||
            !c.counts(cursor,s.stepCount) || s.stepCount!=unsigned(second) ||
            (second ? !s.secondProgress(c.timer.nowUS()-b.epoch) :
             (cursor<64 || cursor%8 || cursor>=passive::counterLimit)) ||
            !c.get(0x201f8,status) || !record::inputMatches(status,0)) return false;
        const auto elapsed=c.timer.nowUS()-b.epoch;
        const unsigned start=second ? s.testUS+30000u:0u;
        if (s.settledBeforeArm()) {
            if (second || bias<30000 || bias>40000 || !elapsed || elapsed>=9000 ||
                b.serial.offsets[e.channel]!=s.testBefore) return false;
            // Require two separate state-5 polls with an empty event
            // counter, valid receiver and advancing capture.
            if (!prior) return true;
            if (cursor<=prior) return false;
        } else if (s.parked && !bias) {
            if (elapsed<=start || elapsed>=start+(second?15000u:9000u) || prior ||
                b.serial.offsets[e.channel]!=e.profile.bias[e.channel][center]) return false;
            const auto before=c.timer.nowUS();
            if (!b.bias(e.channel,!e.rising) || !b.serial.identity(e.io.clock()) ||
                b.serial.offsets[e.channel]!=s.testBefore) return false;
            const auto spent=c.timer.nowUS()-before;
            if (spent<30000 || spent>40000) return false;
            bias=uint32_t(spent);
            // A separate, later poll must still show ready with no event
            // and advancing capture before stepping back through threshold.
            return true;
        }
        if (!s.settledBeforeArm() && (b.serial.offsets[e.channel]!=s.testBefore || !elapsed ||
            (s.parked ? (!prior || cursor<=prior || elapsed<=start+bias || elapsed>=start+(second?55000u:50000u)) :
                        elapsed>=9000))) return false;
        when=uint32_t(elapsed);
        const unsigned target=e.profile.bias[e.channel][s.traverse?(e.rising?up:down):center];
        return b.serial.input(e.channel,target,latch,2) && b.serial.identity(e.io.clock()) &&
            b.serial.offsets[e.channel]==target;
    }
};

// The two DriverKit instances do not share a BAR, DMA page or clock
// counter. The host relays the listener's state-5 ticket once per arm.
// Only the actual FPGA ReferenceTrigger can cross the backplane.
struct BusInput {
    // Reference::paired identifies the legacy, large Buffer acquisition.
    static constexpr bool paired=false;
    static constexpr uint32_t exportRX=0x640148,enable=0x2322,disable=0x2022;
    const PXIeLiveRefControl *control;
    PXIeLiveBusStamp *stamp;
    uint32_t ordinal;
    bool test;
    bool ready=false;
    // Both DMA credits and PCI bus mastering are still off. Overlap
    // only the idle setup of consecutive arms from the same call.
    // The first arm always uses the ordinary receiver-first path.
    template<class Capture> bool awaitGrant(Capture &c) const {
        const auto planned=PXIeLiveBusPrepared(control);
        if (!planned) return PXIeLiveBusPermit(control)==ordinal;
        if (planned!=ordinal || ordinal<2 || PXIeLiveRefConsumed(control)!=ordinal-1) return false;
        const auto start=c.timer.nowUS();
        for (unsigned i=0;i<300;++i) {
            if (c.timer.nowUS()-start>=175000 || !c.available() || PXIeLiveRefCancelled(control) ||
                PXIeLiveBusPrepared(control)!=ordinal || PXIeLiveRefConsumed(control)!=ordinal-1 ||
                PXIeLiveBusClosed(control)>=ordinal) return false;
            const auto ticket=PXIeLiveBusPermit(control);
            if (ticket==ordinal) return true;
            if (ticket!=ordinal-1) return false;
            c.timer.delayUS(i<32 ? 50:1000);
        }
        return false;
    }
    template<class Run> bool sample(Run &t) {
        auto &b=t.b;
        auto &c=b.c;
        if (b.e.io.backplane() && !ready && b.r.state!=3) {
            uint32_t out=dma::missing;
            uint64_t raw=0,records=0;
            if (b.r.state!=5 || !b.serial.command(2) ||
                !c.counts(raw,records) || records || raw<64 || raw%8 ||
                raw>=t.out.cursorBound() || !c.get(trigger::tx,out) || out) return false;
            stamp->readyUS=c.timer.nowUS();
            stamp->counter=raw;
            if (!stamp->readyUS || stamp->readyUS<t.out.armedAt) return false;
            ready=true;
            PXIeLiveBusPublish(stamp,ordinal);
        }
        if (test) return DisconnectedStep{}.sample(t);
        // Both cards stop at once. Neither may fire while the other leaves.
        t.out.cancelled=b.r.state==5 && PXIeLiveRefCancelled(control);
        if (!b.e.io.backplane() && b.r.state==5 && !t.out.cancelled &&
            PXIeLiveBusClosed(control)==ordinal) {
            if (PXIeLiveBusPermit(control)!=ordinal || c.timer.nowUS()-b.epoch<PXIeLiveBusMinimumUS)
                return false;
            t.out.busClosed=true;
        }
        return true;
    }
    template<class Run> bool acquire(Run &t) {
        auto &b=t.b;
        auto &c=b.c;
        auto &io=b.e.io;
        const auto role=pxieLiveBusRole(io.code);
        if (!control || !stamp || !ordinal || !t.out.parked || !t.out.longLive() ||
            !b.e.fixedSelection() || !b.serial.command(2) || !io.checked ||
            io.plan.pin || io.plan.event || bool(io.plan.clockOut)!=(io.code==PXIeLivePilotRoute) || io.plan.dcSlot ||
            io.baseClock!=PXIeClockControl || b.e.before.route || b.e.active.output ||
            PXIeLiveBusReady(stamp)>=ordinal) return b.r.fail(record::Error::context);
        stamp->code=io.code;
        if (role==PXIeLiveBusListener) {
            if (test || !io.backplane() || io.rx()!=trigger::selected || !t.out.heldReference ||
                PXIeLiveBusPermit(control) || PXIeLiveBusPrepared(control)) return b.r.fail(record::Error::mode);
            const bool result=t.observe();
            if (!ready || PXIeLiveBusReady(stamp)!=ordinal || stamp->code!=io.code)
                return b.r.fail(record::Error::context);
            return result;
        }
        if (role!=PXIeLiveBusSource || io.plan.digital || io.rx()!=analogRx ||
            t.out.heldReference==test || (test && io.plan.bnc) ||
            (PXIeLiveBusPrepared(control) && (io.code>>16)!=0x53ac) ||
            !awaitGrant(c)) return b.r.fail(record::Error::mode);
        const auto peer=PXIeLiveBusPeerOrdinal(control);
        const auto began=PXIeLiveBusPeerTime(control);
        const auto now=c.timer.nowUS();
        uint32_t tx=dma::missing;
        if (!peer || !began || now<began || now-began>=PXIeLiveBusLeadUS ||
            PXIeLiveBusClosed(control)>=ordinal ||
            !c.get(trigger::tx,tx) || tx || PXIeLiveBusPermit(control)!=ordinal ||
            PXIeLiveBusPeerOrdinal(control)!=peer || PXIeLiveBusPeerTime(control)!=began)
            return b.r.fail(record::Error::context);
        stamp->peerOrdinal=peer;
        stamp->peerReadyUS=began;
        // Install the route on the disarmed comparator. Waiting for the
        // first CPU poll after ARM loses a fast edge on the other card.
        if (!c.put(trigger::rx,exportRX)) return false;
        const auto at=c.timer.nowUS();
        const bool attempted=at>=now && at-began<PXIeLiveBusLeadUS &&
                             c.put(trigger::tx,enable);
        if (attempted) stamp->enabledUS=at;
        bool active=attempted && c.get(trigger::tx,stamp->enableRead) &&
            (!stamp->enableRead || stamp->enableRead==enable);
        const passive::ListenerStopWatch watch{(io.code>>16)==0x53ac ? control:nullptr,ordinal,peer,began};
        bool result=active && (test ? DisconnectedStep{}.acquire(t):t.observe(watch));
        // Failure and STOP follow the same deassert, clear and check path.
        // Timestamp DMA is still at zero credit throughout.
        if (c.lost || c.cleaning || !b.serial.command(2)) return b.r.fail(record::Error::restore);
        c.cleaning=true;
        c.cleanupStart=c.timer.nowUS();
        bool off=!attempted || c.put(trigger::tx,disable);
        if (!c.lost && attempted) off=c.put(trigger::tx,0) && off;
        stamp->idleChecks=0;
        for (unsigned i=0;i<2 && !c.lost;++i) {
            if (c.get(trigger::tx,tx) && !tx) ++stamp->idleChecks;
            else off=false;
        }
        off=off && stamp->idleChecks==2 && c.put(trigger::rx,analogRx);
        stamp->releasedUS=c.timer.nowUS();
        c.cleaning=false;
        if (!off) return b.r.fail(record::Error::restore);
        if (!active || (t.out.expired && !t.out.cancelled &&
            (!t.out.busClosed || PXIeLiveBusClosed(control)!=ordinal)) ||
            t.out.armedAt<at || t.out.armedAt-began>=PXIeLiveBusLeadUS ||
            stamp->releasedUS<t.out.armedAt || stamp->releasedUS-began>=PXIeLiveRefHoldUS ||
            PXIeLiveBusPermit(control)!=ordinal || PXIeLiveBusPeerOrdinal(control)!=peer ||
            PXIeLiveBusPeerTime(control)!=began) return b.r.fail(record::Error::context);
        PXIeLiveBusPublish(stamp,ordinal);
        return result;
    }
};
static_assert(PXIeLiveBusLeadUS+20000<PXIeLiveBusReserveUS);
static_assert(BusInput::exportRX==0x640148 && (BusInput::exportRX&analogRx)==analogRx);

// Allocated off the DriverKit stack. Only copy to client memory after the
// event proof, witness, each seam, and the entire last DMA have passed.
template<unsigned N> struct Series {
    static_assert(N==1 || N==2);
    using Reader=fast::SlotReader<N>;
    static constexpr unsigned headerWords=N==1 ? PXIeLiveRefWords:PXIeLiveRefPairWords;
    static constexpr unsigned frameBytes=PXIeLiveRefLongBytes;
    Choice choice{};
    passive::SlotOutcome<N> result{};
    fast::Segmented<N,true> index{};
    Reader reader{};
    fast::WindowFrame<frameBytes> frames[N]{};
    unsigned skips[N]{},counts[N]{},seekWaits=0,confirmWaits=0,discarded=0;
    uint64_t header[headerWords]{},scratch[fast::shortSize/8]{};
    uint32_t stage=0, maximumUS=0;
    fast::Controller::LastRead last{};
    bool hit() const {return result.status==passive::Status::recorded;}
    bool start(const Journal &book,uint64_t rollingStop,Choice c) {
        if (stage || c.resident || c.dual!=(N==2) || !c.valid() || !book.select(c.token(),c.test,choice,c.route())) return false;
        result.frontend.edge.io.code=c.frontCode();
        result.frontend.edge.io.baseClock=c.baseClock();
        auto &h=result.frontend.edge.control.handoff;
        if (book.pending) h=book.stopped;
        else if (rollingStop) h={rollingStop,0,false};
        result.liveReference=true;
        result.priorPairStamp=book.pairStamp && h.active();
        result.priorPinPairStamp=book.pinPairStamp && h.active();
        result.liveDepth=choice.depth();
        result.heldReference=c.hold;
        result.traverse=c.traverse;
        result.incompleteTest=c.incomplete;
        result.wait.window=choice.test && !choice.batch ? 0:2;
        result.wait.holdoff={choice.holdoff};
        stage=1;
        return true;
    }
    template<class Ref,class PCI,class Timer,class Backend>
    void arm(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,
             const calibration::Result *cal,const analog::Sweep *prior,Backend &backend,
             sense::HeldFront *front,Ref input={}) {
        if (stage!=1) return;
        stage=2;
        passive::Transfer<PCI,Timer,Ref,N> capture(pci,bar,timer,online,result);
        capture.reference=input;
        capture.front=front;
        capture.run(cal,prior,choice.key,backend,!prior && choice.automaticReference());
        if (capture.b.c.available() && capture.b.serial.command(0) &&
            result.tested()==choice.test && (hit() || result.status==passive::Status::expired)) stage=3;
    }
    template<class PCI,class Timer,class Backend>
    void acquire(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,const calibration::Result *cal,
                 const analog::Sweep *prior,Backend &backend,const PXIeLiveRefControl *control=nullptr,
                 sense::HeldFront *front=nullptr,PXIeLiveBusStamp *stamp=nullptr) {
        if ((choice.hold || choice.batch)!=(control!=nullptr) || choice.batch!=(front!=nullptr)) return;
        if (pxieLiveBusRole(choice.io)) {
            if (!stamp || !front || !control) return;
            arm<BusInput>(pci,bar,timer,online,cal,prior,backend,front,
                          BusInput{control,stamp,choice.ordinal,choice.test});
        } else if (choice.hold) arm<HeldInput>(pci,bar,timer,online,cal,prior,backend,front,HeldInput{control});
        else if (choice.test) arm<DisconnectedStep>(pci,bar,timer,online,cal,prior,backend,front);
        else arm<passive::LocalInput>(pci,bar,timer,online,cal,prior,backend,front);
        if (front && (!front->active || !front->matchesView(result.frontend.edge))) stage=2;
    }
    bool check(const Journal &book) {
        const auto &e=result.frontend.edge;
        const auto &r=e.control;
        const auto &d=result.timing;
        if (stage!=3 || book.ordinal+1!=choice.ordinal || e.profile.key()!=choice.presetKey() ||
            !(result.liveDepth==choice.depth()) || result.wait.holdoff.code!=choice.holdoff ||
            e.selection!=choice.key || e.io.code!=choice.frontCode() || e.io.baseClock!=choice.baseClock() ||
            e.profile.acMask || e.profile.loadMask ||
            !record::inputMatches(r.status,0) || !record::inputMatches(result.latchedStatus,0) ||
            !idleReceiver(e.after) || e.active.output || e.after.output || r.emitted ||
            r.afterRaw>=result.cursorBound() || r.afterRecords>N ||
            choice.incomplete!=result.incompleteTest) return false;
        if (hit()) {
            if (choice.incomplete || !result.received() ||
                !index.parseLive(d.events,d.changed,e.bounds,result.wait.window,nullptr,choice.hold,choice.depth(),e.io.coarse())) return false;
            const auto &a=*index.at(0);
            if ((book.lastReference && (a.start<=book.lastReference ||
                 a.start-book.lastReference<PXIeCrossPostTicks)) ||
                (choice.test && result.testCursor>(a.reference-a.start)*64)) return false;
            if constexpr (N==2) {
                const auto &b=*index.at(1);
                if (choice.test && result.secondCursor>(b.reference-b.start)*64) return false;
            }
            reader.rearmed=d.liveHandoff;
        } else if ((choice.test && (!choice.incomplete || r.records!=1)) ||
                   !result.noTransfer() || !result.idleStop()) return false;
        stage=4;
        return true;
    }
    template<class Run> bool read(Run run) {
        if (stage!=4) return false;
        if (!hit()) {stage=7;return true;}
        for (unsigned j=0;j<N;++j) {
            const auto before=reader.transfers;
            if (!readSegment(j,run)) return false;
            counts[j]=reader.transfers-before;
            if (counts[j]<2 || counts[j]>4) return false;
        }
        stage=7;
        return true;
    }
    template<class Run> bool readSegment(unsigned j,Run &run) {
        if (j>=N || !index.at(j) || stage!=(j?6u:4u) || counts[j] || (j && !counts[j-1])) return false;
        const auto &a=*index.at(j);
        const unsigned n=choice.tiles*tile;
        const uint64_t middle=a.referenceGroup();
        if (!(a.live==choice.depth()) || n>limit || n<tile) return false;
        const unsigned visible=a.live.enabled()?a.live.visibleBefore():n/2;
        if (middle<visible) return false;
        const uint64_t first=middle-visible, base=first/16*16;
        skips[j]=unsigned(first-base);
        uint64_t anchor=middle/16*16-tile/2;
        if (a.live.enabled()) {
            fast::Request witness,full;
            if (!a.template liveWindows<Reader::span>(witness,full) || full.logical!=base*8) return false;
            anchor=witness.logical/8;
        }
        if (choice.tiles==1) return readPair<typename Reader::Deep>(j,a,anchor,base,n,run);
        if (choice.tiles==4) return readPair<Wide<PXIeLiveRefMediumBytes>>(j,a,anchor,base,n,run);
        if (choice.tiles==16) return readPair<Wide<PXIeLiveRefLongBytes>>(j,a,anchor,base,n,run);
        return false;
    }
    template<unsigned bytes> using Wide=dma::WaveTransfer<true,true,false,false,N,false,true,0,bytes>;
    template<class W> struct Pair {using Witness=typename Reader::Witness;using Deep=W;};
    // The first read independently witnesses 4096 points including REF.
    // The second covers the entire requested frame, even at the largest
    // setting. Either read may need two separately guarded DMAs at a wrap.
    template<class Deep,class Run>
    bool readPair(unsigned j,const fast::Record &a,uint64_t anchor,uint64_t base,unsigned n,Run &run) {
        const auto skip=skips[j];
        auto &frame=frames[j];
        frame.segment=j;
        constexpr unsigned capacity=Deep::limit/8;
        static_assert(Deep::slotSpan==Reader::span && Deep::limit%128==0);
        if (skip>=16 || n+skip>capacity || anchor<base || anchor-base>capacity-fast::shortSize/8 ||
            (!Deep::bulkWindow ? n!=tile : n+overlap!=capacity)) return false;
        fast::Controller::WaveBuffers<N,Pair<Deep>> buffers;
        auto get=[&](auto tag,unsigned slot,unsigned seek,bool resume) {
            last.requested(slot,seek);
            auto fetch=[&](auto &w) {
                w.liveRefWindow=true;
                const bool ok=run(w);
                last.remember(w);
                if (w.deferred53) ++seekWaits;
                if (w.discardedSeek) {++confirmWaits;discarded=w.discardedSeek;}
                if (maximumUS<w.bus.masterUS) maximumUS=w.bus.masterUS;
                return ok;
            };
            return buffers.read(tag,slot,seek,resume,fetch);
        };
        stage=5;
        if (!reader.template focus<typename Reader::Witness>(a,anchor*8,frame,get)) return false;
        __builtin_memcpy(scratch,frame.data,fast::shortSize);
        stage=6;
        if (!reader.template focus<Deep>(a,base*8,frame,get) ||
            __builtin_memcmp(scratch,frame.data+(anchor-base),fast::shortSize) ||
            !maximumUS || reader.transfers!=last.number) return false;
        return true;
    }
    bool finish(Journal &book,uint64_t id,Page &page,uint64_t *reply) {
        if (stage!=7 || !id || !reply || book.ordinal+1!=choice.ordinal) return false;
        const auto &e=result.frontend.edge;
        const auto &r=e.control;
        const auto &d=result.timing;
        const auto &p=e.profile;
        const auto n=hit() ? choice.tiles*tile:0;
        header[0]=pair(PXIeLiveRefSignature,PXIeLiveRefVersion);
        header[1]=id;
        header[2]=choice.token();
        header[3]=pair(n,reader.transfers);
        header[4]=pair(result.doneUS,r.elapsed);
        header[5]=pair(packed(p.low[e.channel],p.high[e.channel]),packed(p.bias[0][center],p.bias[1][center]));
        header[6]=pair(packed(e.bounds.minCode,e.bounds.maxCode),r.flags);
        header[7]=pair(r.state,r.finalState);
        header[8]=pair(r.status,r.seen);
        header[9]=pair(e.before.input,e.active.input);
        header[10]=pair(e.after.input,e.clockAfter);
        header[11]=pair(d.observed,d.preArmCredit);
        header[12]=pair(r.polls,maximumUS);
        header[13]=r.afterRaw;
        header[14]=book.lastReference;
        header[15]=hit()?index.at(N-1)->reference:0;
        const unsigned events=e.io.coarse() ? 4u:5u;
        if (hit()) for (unsigned i=0;i<events;++i) header[16+i]=d.events[i];
        header[21]=choice.hold ? (result.busClosed ? 2ull:uint64_t(result.cancelled)):result.testCursor;
        header[22]=result.lateStop() ? pair(result.sealedUS,PXIeLiveRefStopTag|uint32_t(r.records)):
            pair(result.testUS,result.testBefore);
        header[23]=pair(r.ratio&0x01ffffffu,d.zeroCreditChecks);
        header[24]=r.initialRaw;
        header[25]=pair(uint32_t(r.initialRecords),r.handoff.clearedRecord(r.initialRaw,r.initialRecords)
                        ? 6:r.handoff.fromPair ? 2:0);
        header[26]=pair(e.clockBefore,e.clockActive);
        header[27]=pair(e.commands,e.serialWrites);
        header[28]=pair(result.armUS,choice.io);
        header[29]=r.raw;
        header[30]=pair(uint32_t(r.afterRecords),result.latchProof);
        header[31]=pair(d.bus.masterUS,e.waitUS);
        if constexpr (N==2) {
            if (hit()) for (unsigned i=0;i<events;++i) header[32+i]=d.events[events+i];
            header[37]=pair(counts[0],counts[1]);
            header[38]=result.secondCursor;
            header[39]=pair(result.secondTestUS,result.secondBiasUS);
        }
        const auto role=pxieLiveBusRole(choice.io);
        const auto &proof=page.bus;
        if (role && (PXIeLiveBusReady(&proof)!=choice.ordinal || proof.code!=choice.io || proof.reserved ||
            (role==PXIeLiveBusListener ?
              (!proof.readyUS || proof.counter<64 || proof.counter%8 || proof.counter>=result.cursorBound() ||
               proof.peerReadyUS || proof.enabledUS || proof.releasedUS || proof.peerOrdinal || proof.enableRead || proof.idleChecks):
              (proof.readyUS || proof.counter || !proof.peerReadyUS || !proof.peerOrdinal ||
               proof.enabledUS<proof.peerReadyUS || proof.enabledUS>result.armedAt ||
               proof.releasedUS<result.armedAt || proof.releasedUS-proof.peerReadyUS>=PXIeLiveRefHoldUS ||
               (proof.enableRead && proof.enableRead!=BusInput::enable) || proof.idleChecks!=2)))) return false;
        page.clear();
        auto *dst=reinterpret_cast<unsigned char *>(page.contents);
        if (n) for (unsigned j=0;j<N;++j)
            __builtin_memcpy(dst+sizeof header+j*n*8,frames[j].data+skips[j],n*8);
        __builtin_memcpy(dst,header,sizeof header);
        __builtin_memcpy(reply,header,sizeof(uint64_t)*16);
        book.ordinal=choice.ordinal;
        book.acceptedBus=role && hit() ? choice.io:0;
        book.diagnosticBus=book.acceptedBus && role==PXIeLiveBusSource && choice.test;
        book.busListener=book.acceptedBus ? (role==PXIeLiveBusSource ? proof.peerOrdinal:choice.ordinal):0;
        book.busReadyUS=book.acceptedBus ? (role==PXIeLiveBusSource ? proof.peerReadyUS:proof.readyUS):0;
        book.pending=true;
        book.pairStamp=hit() ? N==2 && !e.io.coarse():d.preArmCount==80;
        book.pinPairStamp=hit() ? N==2 && e.io.coarse():d.preArmCount==64;
        book.stopped={r.afterRaw,r.afterRecords,false,true,N==2};
        if (hit()) {
            book.lastReference=header[15];
            book.lastTrailTicks=choice.quarter ? choice.depth().trail():PXIeCrossPostTicks;
        }
        stage=8;
        return true;
    }
};
using Sweep=Series<1>;
} // namespace topaz::analog::liveRef
