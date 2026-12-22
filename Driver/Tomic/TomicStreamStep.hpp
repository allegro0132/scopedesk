#pragma once
#include "TomicComparatorStart.hpp"
#include "../../Shared/Headers/StreamRing.h"

namespace topaz::stream {

// Two bounded starts use the same comparator. An internal step returns
// both inputs to center. A passive wait never moves their biases. The main
// stream owns ARM, STOP and all DMA. This helper has no DMA interface.
struct StepStart {
    static constexpr unsigned count=PXIeComparatorSamples, gap=PXIeComparatorSpacingUS;
    static constexpr unsigned limit=PXIeComparatorLimitUS;
    static constexpr unsigned commands=21,writes=50,activeWrites=43,wait=122000;
    static_assert(count==9 && gap==2000 && limit==120000);
    uint32_t tag=0,channel=0;
    bool rising=false,source=false,route=false,clock=false;
    uint32_t state[3]{dma::missing,0,0},afterSetup=dma::missing,osc[3]{},pins=0,stagedUS=0,elapsedUS=0;
    uint32_t setupWord() const {
        const auto value=PXIeRingSetupPair(state[0],afterSetup);
        return value ? PXIeRingAnalogSetupTag|value:0;
    }
    uint32_t low=0,high=0,pre[2]{},begin[2]{},end[2]{};
    uint32_t issued=0,moving=0,waiting=0,isolated=0,empty=0;
    static constexpr unsigned maxWait=PXIeRingWaitMaximum;
    uint32_t t[maxWait]{},raw[maxWait]{},transition=0;
    bool passive() const {return PXIeRingWaitChoice(tag)!=0;}
    bool quiet() const {return passive() && issued==PXIeRingWaitQuiet && waiting==((1u<<PXIeRingWaitQuiet)-1);}
    unsigned last() const {return passive() && issued && issued<=maxWait ? issued-1:8;}
    unsigned first() const {return passive() && issued>=3 && issued<=maxWait ? issued-3:6;}
    unsigned delay() const {return quiet() ? elapsedUS:t[first()];}
    unsigned extraWrites() const {return !tag ? 0:passive() ? 22:writes;}
    unsigned setupWrites() const {return !tag ? 0:passive() ? 15:activeWrites;}
    unsigned extraCommands() const {return !tag ? 0:passive() ? 9:commands;}
    unsigned extraWait() const {return !tag ? 0:passive() ? 2000:wait;}
    unsigned controlWrites() const {return tag ? 7+3*issued:0;}

    bool configure(const calibration::Result &cal,analog::Profile &profile,uint64_t marker) {
        PXIeTomicEdgeChoice choice{};
        PXIeTomicPlan plan{};
        const auto key=PXIeRingStepChoice(marker);
        const auto waitKey=PXIeRingWaitChoice(marker);
        if (tag || profile.acMask || profile.loadMask ||
            profile.key()!=(waitKey ? PXIeRingWaitPreset(marker):1000u)) return false;
        if (waitKey) {
            PXIeSenseChoice x{};
            PXIeTomicPosition pos{};
            PXIeTomicPreset cfg{};
            if (!pxieInputFromSweep(waitKey,profile.key(),PXIeStampAPI,&x,&pos,&cfg) || x.input>1 ||
                !pxieInputPlanForPreset(cal.image,sizeof cal.image,waitKey,profile.key(),&plan) ||
                plan.offsetDAC!=profile.bias[x.input][analog::center]) return false;
            channel=x.input;
            rising=x.rising;
        } else {
            if (!pxieTomicEdgeChoice(key,&choice) || choice.input>1 ||
                !pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,key,20,1000,&plan) ||
                plan.offsetDAC!=profile.bias[choice.input][analog::center]) return false;
            channel=choice.input;
            rising=choice.rising;
        }
        low=profile.low[channel]=plan.lowDAC;
        high=profile.high[channel]=plan.highDAC;
        for (unsigned i=0;i<2;++i) pre[i]=profile.bias[i][waitKey ? analog::center:rising?analog::down:analog::up];
        tag=uint32_t(marker);
        return true;
    }
    bool matches(const analog::Profile &p) const {
        PXIeTomicEdgeChoice choice{};
        if (passive()) {
            PXIeSenseChoice x{};
            PXIeTomicPosition pos{};
            PXIeTomicPreset cfg{};
            if (p.key()!=PXIeRingWaitPreset(tag) ||
                !pxieInputFromSweep(PXIeRingWaitChoice(tag),p.key(),PXIeStampAPI,&x,&pos,&cfg) ||
                x.input!=channel || x.rising!=rising) return false;
        } else if (p.key()!=1000 || !pxieTomicEdgeChoice(PXIeRingStepChoice(tag),&choice) ||
            choice.input!=channel || choice.rising!=rising) return false;
        if (channel>1 || p.acMask || p.loadMask ||
            low!=p.low[channel] || high!=p.high[channel] || low<1024 || high<1024 ||
            low>3072 || high>3072 || low==high) return false;
        for (unsigned i=0;i<2;++i) {
            const auto center=p.bias[i][analog::center];
            if (passive()) {
                if (pre[i]!=center || center<24576 || center>40960) return false;
                continue;
            }
            if (pre[i]!=p.bias[i][rising?analog::down:analog::up] || pre[i]<8192 || pre[i]>57344 ||
                (rising ? pre[i]+500>center:pre[i]<center+500)) return false;
        }
        return true;
    }
    uint64_t levels() const {return dma::pair(analog::packed(low,high),analog::packed(pre[0],pre[1]));}
    uint64_t point(unsigned i) const {return dma::pair(t[i],raw[i]);}
    uint64_t anchor() const {return dma::pair(tag,delay());}
    // State 3 can cover the decimated pretrigger fill. It cannot become
    // a quiet timeout. A partial start or a late cursor is a failure.
    bool waitOK() const {
        if (issued<3 || issued>maxWait || stagedUS<1000 || stagedUS>=30000 ||
            elapsedUS<t[issued-1] || elapsedUS>=limit || !t[0]) return false;
        const uint32_t mask=(1u<<issued)-1;
        if (isolated!=mask || empty!=mask || (waiting|transition|moving)!=mask ||
            (waiting&transition) || (waiting&moving) || (transition&moving) ||
            (waiting&(waiting+1)) || waiting>=(1u<<PXIeRingWaitQuiet)) return false;
        if (quiet()) {
            if (moving || transition || elapsedUS<40000) return false;
        } else if (moving!=(7u<<(issued-3)) || waiting==((1u<<PXIeRingWaitQuiet)-1)) return false;
        for (unsigned i=0;i<issued;++i) {
            const auto x=raw[i],bit=1u<<i;
            if (t[i]>=limit || (i && t[i]<t[i-1]+gap) ||
                x>=64+PXIeStreamWindowBytes+PXIeStreamGuard || x%8 ||
                (i && x<raw[i-1]) || ((waiting&bit) && x) ||
                ((moving&bit) && (!analog::comparator::cursor(x) ||
                    (i && (moving&(bit>>1)) && x<=raw[i-1])))) return false;
        }
        return true;
    }
    bool started() const {
        if (!source || !route || !clock || !setupWord() ||
            !analog::comparator::localSelected(state[0],state[1]) ||
            osc[0]!=PXIeClockControl || osc[1]!=analog::analogClock) return false;
        if (passive()) return waitOK();
        if (!PXIeRingStepChoice(tag) || transition || issued!=count || waiting!=63 || moving!=448 || isolated!=511 || empty!=511 ||
            stagedUS<61000 || stagedUS>=100000 || elapsedUS<t[8] || elapsedUS>=limit) return false;
        for (unsigned j=0;j<2;++j) {
            if (begin[j]<t[2+3*j] || end[j]>=limit || begin[j]>=limit ||
                end[j]<begin[j]+30000 || t[3+3*j]<end[j]) return false;
        }
        for (unsigned i=0;i<count;++i) {
            if (t[i]>=limit || (i && t[i]<t[i-1]+gap) || (i<6 ? raw[i]!=0 :
                !analog::comparator::cursor(raw[i]) || raw[i]<=raw[i-1] ||
                raw[i]>=64+PXIeStreamWindowBytes+PXIeStreamGuard)) return false;
        }
        return true;
    }
    bool complete() const {
        return started() && pins==127 && osc[2]==osc[0] &&
            analog::comparator::localReleased(state[0],state[1],state[2]);
    }
    template<class S> bool idle(S &s,unsigned index) {
        if (pins!=(1u<<index)-1 || !s.command(2) || !s.is(0x20a10,0) ||
            !s.is(0x20a30,0) || !s.is(0x20a34,0)) return s.c.r.fail(record::Error::unsafe);
        pins|=1u<<index;
        return true;
    }
    template<class S> bool observe(S &s,uint64_t epoch,unsigned i) {
        auto &c=s.c;
        if (i!=issued || i>=(passive()?maxWait:count) || !s.command(2)) return c.r.fail(record::Error::context);
        if (passive()?i>0:i%3!=0) {
            const auto before=c.timer.nowUS();
            c.timer.delayUS(gap);
            if (c.timer.nowUS()-before<gap) return c.r.fail(record::Error::timeout);
        }
        uint32_t status=0,mode=0;
        uint64_t bytes=0,done=0;
        if (!c.put(0x20184,0x28) || !c.get(0x201a0,mode) ||
            (mode!=10 && !c.put(0x20184,8)) || !c.counts(bytes,done) ||
            !c.get(0x201f8,status)) return false;
        const auto elapsed=c.timer.nowUS()-epoch;
        if (elapsed>=limit || (i && elapsed<t[i-1]+gap)) return c.r.fail(record::Error::timeout);
        const auto bit=1u<<i;
        if (!done) empty|=bit;
        if (analog::comparator::statusOK(status)) isolated|=bit;
        if (mode==2) waiting|=bit;
        if (mode==5) moving|=bit;
        if (!(isolated&empty&bit)) return c.r.fail(record::Error::status);
        if (passive()) {
            if (mode==3) transition|=bit;
            if ((mode!=2 && mode!=3 && mode!=5) || (mode==2 && (bytes || transition || moving)) ||
                (mode==3 && moving) || bytes%8 || (i && bytes<raw[i-1]) ||
                (mode==5 && (!analog::comparator::cursor(bytes) ||
                    (i && (moving&(bit>>1)) && bytes==raw[i-1]))) ||
                bytes>=64+PXIeStreamWindowBytes+PXIeStreamGuard) return c.r.fail(record::Error::state);
        } else if (i<6 ? mode!=2 || bytes : mode!=5 || !analog::comparator::cursor(bytes) ||
            bytes<=raw[i-1] || bytes>=64+PXIeStreamWindowBytes+PXIeStreamGuard)
            return c.r.fail(record::Error::state);
        raw[i]=uint32_t(bytes);
        t[i]=uint32_t(elapsed);
        ++issued;
        return true;
    }
    template<class S,class Arm> bool start(S &s,const analog::Profile &p,uint64_t &epoch,Arm arm) {
        using namespace analog::comparator;
        auto &c=s.c;
        if (!matches(p) || source || epoch || !idle(s,0) ||
            afterSetup!=dma::missing || !coldStatus(state[0]) || !c.get(input,afterSetup) ||
            !setupWord() || !c.get(0x20e00,osc[0]) ||
            osc[0]!=PXIeClockControl) return c.r.fail(record::Error::unsafe);
        source=true;
        if (!analog::selectComparator(s,p,channel,rising)) return false;
        if (!passive()) for (unsigned i=0;i<2;++i) {
            if (!s.input(i,pre[i],analog::latch,i==channel?2:1)) return false;
        }
        route=true;
        if (!c.put(input,0x10000) || !c.put(input,selected)) return false;
        clock=true;
        if (!c.put(0x20e00,analog::analogClock) || !c.get(0x20e00,osc[1]) ||
            osc[1]!=analog::analogClock || !c.get(input,state[1]) ||
            !localSelected(state[0],state[1]) || !s.identity(analog::analogClock) ||
            !idle(s,1)) return c.r.fail(record::Error::mode);
        epoch=c.timer.nowUS();
        if (epoch-c.start<(passive()?1000u:61000u) || epoch-c.start>=(passive()?30000u:100000u))
            return c.r.fail(record::Error::timeout);
        stagedUS=uint32_t(epoch-c.start);
        if (!arm()) return false;
        if (passive()) {
            if (!idle(s,2)) return false;
            bool crossed=false;
            while (issued<maxWait) {
                if (!observe(s,epoch,issued)) return false;
                if (!crossed && (transition || moving || quiet())) {
                    if (!idle(s,3)) return false;
                    crossed=true;
                }
                if (quiet() || (issued>=3 && (moving>>(issued-3))==7)) break;
            }
            if (!idle(s,4)) return false;
        } else for (unsigned n=0;n<3;++n) {
            if (n) {
                const unsigned i=n==1 ? 1-channel:channel;
                const auto a=c.timer.nowUS()-epoch;
                if (a>=limit) return c.r.fail(record::Error::timeout);
                begin[n-1]=uint32_t(a);
                if (!s.input(i,p.bias[i][analog::center],analog::latch,i==channel?2:1)) return false;
                const auto b=c.timer.nowUS()-epoch;
                if (b>=limit || b<a+30000) return c.r.fail(record::Error::timeout);
                end[n-1]=uint32_t(b);
            }
            for (unsigned j=0;j<3;++j) if (!observe(s,epoch,3*n+j)) return false;
            if (!idle(s,n+2)) return false;
        }
        const auto used=c.timer.nowUS()-epoch;
        if (used>=limit) return c.r.fail(record::Error::timeout);
        elapsedUS=uint32_t(used);
        for (unsigned i=0;i<2;++i)
            if (s.offsets[i]!=p.bias[i][analog::center] || s.capacitors[i]!=p.cap[i] ||
                s.heldWords[i]!=(p.word(i)|(uint64_t(passive()?0:i==channel?2:1)<<32)))
                return c.r.fail(record::Error::context);
        return started() && pins==31;
    }
    // Always attempt the known gate release after a confirmed idle stop.
    // No further serial command is allowed on an uncertain interface.
    template<class S> bool releaseGate(S &s) {
        using namespace analog::comparator;
        auto &c=s.c;
        if (!s.command(2) || (clock && !c.put(0x20e00,PXIeClockControl)) ||
            (route && (!c.put(input,released) || !c.put(input,0x4000)))) return false;
        if (!route) return true;
        return c.get(0x20e00,osc[2]) && c.get(input,state[2]) &&
            osc[2]==PXIeClockControl && localReleased(state[0],state[1],state[2]);
    }
    template<class Put> bool publish(Put put) const {
        if (!tag) return true;
        if (passive()) {
            const char *points[maxWait]={"PXIeRingFrontEdge0","PXIeRingFrontEdge1","PXIeRingFrontEdge2",
                "PXIeRingFrontEdge3","PXIeRingFrontEdge4","PXIeRingFrontEdge5",
                "PXIeRingFrontEdge6","PXIeRingFrontEdge7","PXIeRingFrontEdge8",
                "PXIeRingFrontEdge9","PXIeRingFrontEdge10","PXIeRingFrontEdge11",
                "PXIeRingFrontEdge12","PXIeRingFrontEdge13","PXIeRingFrontEdge14",
                "PXIeRingFrontEdge15","PXIeRingFrontEdge16","PXIeRingFrontEdge17",
                "PXIeRingFrontEdge18","PXIeRingFrontEdge19","PXIeRingFrontEdge20",
                "PXIeRingFrontEdge21","PXIeRingFrontEdge22","PXIeRingFrontEdge23",
                "PXIeRingFrontEdge24","PXIeRingFrontEdge25","PXIeRingFrontEdge26",
                "PXIeRingFrontEdge27","PXIeRingFrontEdge28","PXIeRingFrontEdge29",
                "PXIeRingFrontEdge30"};
            if (issued>maxWait) return false;
            for (unsigned i=0;i<issued;++i) if (!put(points[i],point(i))) return false;
            return put("PXIeRingFrontEdgeTag",tag) && put("PXIeRingFrontEdgeDAC",analog::packed(low,high)) &&
                put("PXIeRingFrontEdgeCenter",analog::packed(pre[0],pre[1])) &&
                put("PXIeRingFrontEdgeBefore",dma::pair(setupWord(),osc[0])) &&
                put("PXIeRingFrontEdgeActive",dma::pair(state[1],osc[1])) &&
                put("PXIeRingFrontEdgeAfter",dma::pair(state[2],osc[2])) &&
                put("PXIeRingFrontEdgeChecks",dma::pair(issued,pins)) &&
                put("PXIeRingFrontEdgeModes",dma::pair(waiting,moving)) &&
                put("PXIeRingFrontEdgeFill",transition) &&
                put("PXIeRingFrontEdgeInputs",dma::pair(isolated,empty)) &&
                put("PXIeRingFrontEdgeElapsed",dma::pair(stagedUS,elapsedUS));
        }
        const char *names[count]={"PXIeRingFrontStep0","PXIeRingFrontStep1","PXIeRingFrontStep2",
            "PXIeRingFrontStep3","PXIeRingFrontStep4","PXIeRingFrontStep5",
            "PXIeRingFrontStep6","PXIeRingFrontStep7","PXIeRingFrontStep8"};
        for (unsigned i=0;i<count;++i) if (!put(names[i],point(i))) return false;
        return put("PXIeRingFrontStepTag",tag) && put("PXIeRingFrontStepDAC",analog::packed(low,high)) &&
            put("PXIeRingFrontStepFrom",analog::packed(pre[0],pre[1])) &&
            put("PXIeRingFrontStepBefore",dma::pair(setupWord(),osc[0])) &&
            put("PXIeRingFrontStepActive",dma::pair(state[1],osc[1])) &&
            put("PXIeRingFrontStepAfter",dma::pair(state[2],osc[2])) &&
            put("PXIeRingFrontStepChecks",dma::pair(issued,pins)) &&
            put("PXIeRingFrontStepModes",dma::pair(waiting,moving)) &&
            put("PXIeRingFrontStepInputs",dma::pair(isolated,empty)) &&
            put("PXIeRingFrontStepOther",dma::pair(begin[0],end[0])) &&
            put("PXIeRingFrontStepSelected",dma::pair(begin[1],end[1])) &&
            put("PXIeRingFrontStepElapsed",dma::pair(stagedUS,elapsedUS));
    }
};

} // namespace topaz::stream
