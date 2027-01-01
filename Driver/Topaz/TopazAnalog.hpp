#pragma once
#include "TopazCalibration.hpp"
#include "TopazFifo.hpp"
#include "../../Shared/Headers/TomicTables.h"
#include "../../Shared/Headers/TomicTermination.h"
#include "../DMA/FiniteRecord.hpp"

// Disconnected high-impedance qualification. Only a complete preset
// comes from the caller. No user relay word, DAC code or data pointer.
namespace topaz::analog {
using record::Error;
using dma::pair;
constexpr unsigned frames = 7, channels = 2, lanes = 4;
constexpr unsigned samples = fifo::count / lanes;
static_assert(samples == 24 && PXIeADCMode == 4 && PXIeClockControl == 0x10df);
// Both inputs use 1 MΩ DC. Each has its own span and bandwidth.
// Qualified bandwidth IDs 6, 15 and 18 use the same range-specific
// conditioner with bits 31:30 set to 1, 2 and 0 respectively.
static_assert(PXIeTomicTestFilterMHz==20);
// Keep the whole 37-bit word together. For sub-volt presets the high
// gain bits are 16, 8 or 4, including during shifts that only change the bias.
// The cold and unused third path always retain the original 4.
constexpr uint64_t cold = 0x4111fd6ddull;
constexpr uint64_t preset(uint64_t key) {
    if (key>=0xc000) return 0;
    const uint64_t filter=(key>>14)==0 ? 0x40000000ull:(key>>14)==1 ? 0x80000000ull:0;
    switch (key&0x3fff) {
        case 50: return 0x10111f56dcull|filter;
        case 100: return 0x10031f56dcull|filter;
        case 200: return 0x8091f56dcull|filter;
        case 500: return 0x4111f56dcull|filter;
        case 1000: return 0x4031f56dcull|filter;
        case 2000: return 0x8091f56deull|filter;
        case 5000: return 0x4111f56deull|filter;
        case 10000: return 0x4031f56deull|filter;
        case PXIeTomic20VKey: return 0x8091fd6ddull|filter;
        case PXIeTomic50VKey: return cold|filter;
        default: return 0;
    }
}
constexpr uint32_t mid = 0x8000, latch = 0xa;
constexpr uint32_t selectCommand=0x02520701, startupSource=0x80, normalSource=0xa0, toneSource=0xe0;
enum Step : unsigned { center, up, down };
constexpr uint32_t packed(uint32_t a, uint32_t b) { return a | (b << 16); }

// Positive internal excursion means a *negative* requested input center.
// Compare all three settings to the actual, independently checked tables.
struct Profile {
    uint32_t rangeMV=1000, bandMHz=20, acMask=0, loadMask=0;
    double scale() const { return rangeMV/1000.0; }
    uint32_t otherPreset=0;
    bool split() const { return otherPreset!=0; }
    uint32_t member(unsigned i) const {
        if (i>1) return 0;
        return i && split() ? otherPreset:pxieTomicLivePreset(rangeMV,bandMHz);
    }
    uint32_t key() const {
        return split() ? pxieTomicSweepKey(member(0),member(1),PXIeStampAPI):member(0);
    }
    uint64_t word(unsigned i) const {return preset(member(i));}
    // Deliberately invalid for split sweeps. Algorithms requiring a
    // common span must not silently use just the first input.
    uint32_t filterMHz() const { return bandMHz==300 ? 0:bandMHz; }
    uint64_t word() const { return preset(key()); }
    uint32_t bias[2][3]{};
    uint32_t low[2]{}, high[2]{};
    uint32_t cap[2]{};
    // Six front-end or nine edge-test steps each wait 30 ms. For
    // enable and release, k3579 can skip either DAC.
    bool accounting(bool edge,bool rising,uint32_t writes,uint32_t commands,uint32_t waitUS) const {
        if (!word(0) || !word(1) || (edge && split())) return false;
        uint32_t count=edge?48:30, delay=(edge?272000:180000)+30500;
        for (unsigned slot=0;slot<2;++slot) {
            PXIeTomicPreset cfg{};
            if (cap[slot]>65535 || !pxieTomicPreset(member(slot),PXIeStampAPI,&cfg)) return false;
            const auto last=edge ? (rising?up:down) : center;
            for (unsigned i=0;i<2;++i) {
                const bool offset=bias[slot][i?last:center]!=mid;
                const bool vcap=cap[slot]!=0;
                count+=offset+vcap;
                delay+=pxieTomicTransitionUS(cfg.rangeMV,(offset?30000:0)+(vcap?10000:0));
            }
        }
        return commands==count && writes==2*count+(edge?17:10) && waitUS==delay;
    }
    // Use only on a private copy of a freshly recomputed, matched sweep.
    // Preserve both endpoints and capabilities. Update the held DAC pair
    // atomically so that a bad second row cannot program the first input.
    bool position(const calibration::Result &cal,uint64_t request) {
        PXIeTomicPosition choice{};
        if (!cal.ok() || !pxieTomicRingPosition(request,PXIeStampAPI,&choice) || choice.loadMask || choice.preset!=key()) return false;
        const int32_t steps[]={choice.first,choice.second};
        uint32_t held[2]{};
        for (unsigned i=0;i<2;++i) {
            PXIeTomicPreset cfg{};
            if (!pxieTomicPreset(member(i),PXIeStampAPI,&cfg)) return false;
            const double span=cfg.rangeMV/1000.;
            const auto v=span*steps[i]/32;
            const auto p=pxieTomicFront(cal.image,sizeof cal.image,i,1000000,0,cfg.filterMHz,cfg.rangeMV,v,1,0);
            const auto &b=bias[i];
            if (p.status!=PXIeTomicOK || p.adc!=2*i || p.bandMHz!=cfg.bandMHz ||
                !(p.actualRange>=0.75*span && p.actualRange<=1.25*span) ||
                !(p.actualOffset>=v-0.001*span && p.actualOffset<=v+0.001*span) ||
                p.offsetDAC<b[down] || p.offsetDAC>b[up] ||
                (steps[i]==0 && p.offsetDAC!=b[center]) ||
                (steps[i]>0 && p.offsetDAC>=b[center]) || (steps[i]<0 && p.offsetDAC<=b[center]) ||
                (steps[i]==4 && p.offsetDAC!=b[down]) || (steps[i]==-4 && p.offsetDAC!=b[up])) return false;
            held[i]=p.offsetDAC;
        }
        // Mode 4 uses the same numeric high-Z cells for DC and AC.
        // Resolve before assigning to the capture's private profile.
        acMask=choice.acMask;
        for (unsigned i=0;i<2;++i) bias[i][center]=held[i];
        return true;
    }
    // A separate branch keeps the seven-frame high-Z sweep immutable.
    // Recompute both requested rows before publishing either one.
    bool heldPosition(const calibration::Result &cal,uint64_t request) {
        PXIeTomicPosition pos{};
        if (!cal.ok() || !pxieTomicRingPosition(request,PXIeStampAPI,&pos) || pos.preset!=key()) return false;
        if (!pos.loadMask) return position(cal,request);
        Profile copy=*this;
        if (!copy.position(cal,request&0x3ffffffu)) return false;
        for (unsigned i=0;i<2;++i) if ((pos.loadMask>>i)&1) {
            PXIeTomicPlan channel{};
            PXIeTomicCompensation c{};
            PXIeTomicPreset cfg{};
            if (!pxieTomicPreset(member(i),PXIeStampAPI,&cfg) ||
                !pxieTomicTerminatedInput(cal.image,sizeof cal.image,i,cfg.rangeMV,cfg.filterMHz,
                    (pos.acMask>>i)&1,i ? pos.second:pos.first,&channel) ||
                !pxieTomicCompensation(cal.image,sizeof cal.image,i,50,cfg.rangeMV,&c) ||
                c.offset!=700+12*i || c.keyMV!=20000) return false;
            copy.bias[i][center]=channel.offsetDAC;
            copy.cap[i]=c.code;
        }
        copy.loadMask=pos.loadMask;
        *this=copy;
        return true;
    }
    bool fixedAccounting(uint32_t serialAtArm,uint32_t writes,uint32_t commands,uint32_t waitUS) const {
        const uint32_t n=pxieTomicLoadCount(loadMask);
        uint32_t count=12+4*n,delay=30500+2000*n;
        for (unsigned i=0;i<2;++i) {
            PXIeTomicPreset cfg{};
            if (!pxieTomicPreset(member(i),PXIeStampAPI,&cfg)) return false;
            const bool hasBias=bias[i][center]!=mid,hasCap=cap[i]!=0;
            count+=2*(hasBias+hasCap);
            const uint32_t dacUS=(hasBias?30000:0)+(hasCap?10000:0);
            delay+=pxieTomicHeldWait(cfg.rangeMV,acMask,loadMask,i,dacUS,0);
            delay+=pxieTomicHeldWait(cfg.rangeMV,acMask,loadMask,i,dacUS,1);
        }
        return commands==count && writes==2*count+4+2*n &&
               serialAtArm==count+4+n && waitUS==delay;
    }
    bool sameInputs(const Profile &previous) const {
        if (!word(0) || !word(1) || !key() || key()!=previous.key() || acMask!=previous.acMask || loadMask!=previous.loadMask) return false;
        for (unsigned i=0;i<2;++i) {
            if (cap[i]!=previous.cap[i]) return false;
            for (unsigned j=0;j<3;++j) if (bias[i][j]!=previous.bias[i][j]) return false;
        }
        return true;
    }
    bool resolve(const calibration::Result &cal, bool rising=true, uint64_t request=1000) {
        if (!preset(request)) return false;
        return resolveSweep(cal,request,rising);
    }
    bool resolveSweep(const calibration::Result &cal,uint64_t request,bool rising=true) {
        const uint32_t a=pxieTomicSweepMember(request,PXIeStampAPI,0);
        const uint32_t b=pxieTomicSweepMember(request,PXIeStampAPI,1);
        PXIeTomicPreset cfg{};
        if (!cal.ok() || !preset(a) || !preset(b) || !pxieTomicPreset(a,PXIeStampAPI,&cfg)) return false;
        acMask=loadMask=0;
        rangeMV=cfg.rangeMV;
        bandMHz=cfg.bandMHz;
        otherPreset=a==b ? 0:b;
        if (key()!=request) return false;
        constexpr auto area=calibration::sections[3];
        uint16_t sum=0;
        for (unsigned i=area.begin;i<area.end;++i) sum+=cal.image[i];
        if (sum!=cal.expected[3] || sum!=cal.actual[3]) return false;
        for (unsigned channel = 0; channel < channels; ++channel) {
            if (!pxieTomicPreset(member(channel),PXIeStampAPI,&cfg)) return false;
            const auto span=cfg.rangeMV;
            const unsigned bucket=span>=20000 ? 2:span>=2000 ? 1:0;
            const double factor=span/1000.0;
            PXIeTomicCompensation row{};
            if (!pxieTomicCompensation(cal.image,sizeof cal.image,channel,1000000,span,&row) ||
                row.keyMV!=(bucket==2?20000u:bucket?2000u:50u) || row.offset!=692+4*bucket+12*channel) return false;
            cap[channel]=row.code;
            for (unsigned step = 0; step < 3; ++step) {
                const double offset = factor*(step == up ? -0.125 : step == down ? 0.125 : 0);
                const auto p = pxieTomicResolve(cal.image,sizeof cal.image,channel,1000000,0,
                                                cfg.filterMHz,span,offset,rising,0);
                if (p.status != PXIeTomicOK || p.adc != channel*2 || p.bandMHz != cfg.bandMHz ||
                    p.actualRange < 0.75*factor || p.actualRange > 1.25*factor ||
                    p.offsetDAC < 8192 || p.offsetDAC > 57344 ||
                    p.actualOffset < offset-0.001*factor || p.actualOffset > offset+0.001*factor) return false;
                bias[channel][step]=p.offsetDAC;
                if (step == center) {
                    if (p.offsetDAC < 24576 || p.offsetDAC > 40960 ||
                        p.lowDAC < 1024 || p.highDAC < 1024 || p.lowDAC > 3072 || p.highDAC > 3072)
                        return false;
                    low[channel]=p.lowDAC;
                    high[channel]=p.highDAC;
                }
            }
            const auto &v=bias[channel];
            // At 50 mVpp the endpoint excursion is 6.25 mV. Accept
            // 40k..60k DAC counts/V here, retaining the older span limits.
            const unsigned minimum=span==50 ? 250:500;
            const unsigned maximum=span==50 ? 375:12000;
            if (v[up] < v[center]+minimum || v[center] < v[down]+minimum ||
                v[up] > v[center]+maximum || v[center] > v[down]+maximum ||
                v[up]+v[down]+1 < 2*v[center] || v[up]+v[down] > 2*v[center]+1)
                return false;
        }
        return true;
    }
};

template<class Control,bool steps=false,unsigned records=4> struct Serial {
    // Only the disconnected observer performs five extra bias moves
    // per additional crossing. Each move has exactly seven BAR writes.
    static_assert(records==4 || (steps && (records==8 || records==16)));
    static constexpr unsigned writeLimit=129u+(steps ? 35u*(records-2):0u);
    Control &c;
    uint32_t writes=0, commands=0, spent=0, touched=0;
    bool uncertain=false, selecting=false, returned=false;
    bool command(uint16_t expected) {
        uint16_t value=0xffff;
        c.pci->ConfigurationRead16(4,&value);
        return value==expected || c.r.fail(Error::command);
    }
    bool set(uint16_t value) {
        c.pci->ConfigurationWrite16(4,value);
        return command(value);
    }
    bool is(uint32_t address, uint32_t expected) {
        uint32_t got=0;
        return c.get(address,got) && (got==expected || c.r.fail(Error::identity));
    }
    bool identity() {return identity(dma::expectedClock(c.timer,0));}
    bool identity(uint32_t clock) {
        return command(2) && is(0,0xc0107ad0) && is(0x10ac,0x76d01093) &&
               is(0x448,32) && is(0x20000,0x4f68696f) && is(0x20010,0x728) &&
               is(0x20e00,clock) && is(0x20e04,0x10211) && is(0x20e08,0x80000440) &&
               is(0x20e14,0) && is(0x20100,0x8e0);
    }
    bool delay(unsigned us) {
        const auto begin=c.timer.nowUS();
        c.timer.delayUS(us);
        if (!c.available() || c.timer.nowUS()-begin < us) return c.r.fail(Error::timeout);
        spent+=us;
        return true;
    }
    bool ready() {
        uint32_t v=0;
        return c.waitFor(0x20e58,1,1,v,c.r.readyPolls,Error::serial);
    }
    bool put(uint32_t reg,uint32_t v) {
        if (writes>=writeLimit) return c.r.fail(Error::budget);
        if (!c.put(reg,v)) return false;
        ++writes;
        return true;
    }
    bool send(uint32_t cmd, uint32_t value, uint32_t upper=0) {
        if (uncertain || !command(2) || !c.available()) return false;
        uncertain=true;
        if (!ready() || (upper && !put(0x20e60,upper)) || !put(0x20e5c,value) ||
            !put(0x20e54,cmd) || !ready()) return false;
        ++commands;
        uncertain=false;
        return true;
    }
    uint32_t activePreset=0;
    // From a zero startup latch. Each high-Z DC input sets bit 1 of
    // its own two-bit field. An AC input leaves both of its bits zero.
    // Apply this mask on release too, so releasing input 0 never
    // switches the remaining input from AC to DC.
    uint32_t dcLatch=latch, latchCount=0, latchLog=0;
    // The two completed entry commands. Preserve across relay release.
    // This is serial command evidence, not physical contact readback.
    uint64_t heldWords[2]{};
    uint32_t loadMask=0, loadAC=0, loadRange=0, loadLatch=0, applied=0;
    // While a 50 Ω path is active we use its table-derived word and
    // preserve the other channel on every latch, including on release.
    uint32_t latchProof() const {
        if (loadMask) {
            if (loadMask>3 || loadAC>3 || applied || loadLatch || touched) return 0xffffffffu;
            const uint32_t witness=pxieTomicSweepProof(activePreset,PXIeStampAPI,loadAC,loadMask);
            const uint32_t a=witness&15,ab=(witness>>4)&15,b=(witness>>8)&15;
            uint32_t expected=0,n=0;
            auto word=[&](uint32_t v) {expected|=v<<(4*n++);};
            word(a);
            if (loadMask&1) word(a);
            word(ab);
            if (loadMask&2) word(ab);
            if (loadMask&1) word(ab);
            word(b);
            if (loadMask&2) word(b);
            word(0);
            return latchCount==n && latchLog==expected ? witness:0xffffffffu;
        }
        if (dcLatch==latch) return 0;
        if (latchCount!=4 || latchLog>0xfff) return 0xffffffffu;
        return 0x1000u|latchLog;
    }
    bool routeInput(unsigned i,const Profile &profile,uint32_t route) {
        if (i>=2 || (route!=1 && route!=2) || profile.key()!=activePreset ||
            profile.loadMask!=loadMask || applied!=loadMask || touched!=3u) return c.r.fail(Error::context);
        if (!loadMask) return condition(i,profile.word(i),route);
        // The reference selection writes the conditioner again. Keep
        // the actual per-input relay word, including the impedance bit.
        const bool low=(loadMask>>i)&1;
        const uint32_t mode=(loadAC>>i)&1u;
        PXIeTomicPreset cfg{};
        if (!pxieTomicPreset(profile.member(i),PXIeStampAPI,&cfg)) return c.r.fail(Error::context);
        const PXIeTomicInput path={low ? 50u:1000000u,mode,cfg.filterMHz,cfg.rangeMV,0};
        PXIeTomicRelay relay{};
        if (loadAC!=profile.acMask || loadRange!=profile.rangeMV ||
            !pxieTomicRelay(path,&relay) || relay.word!=heldWords[i] || bool(relay.word&(1ull<<24))==low ||
            (relay.word&(3ull<<32)) || (relay.word>>37) ||
            ((loadLatch>>(2*i))&3)!=relay.latch) return c.r.fail(Error::context);
        return send(0x0f422410+(i<<18),uint32_t(relay.word),uint32_t(relay.word>>32)|route);
    }
    bool condition(unsigned slot,uint64_t word,uint32_t route) {
        if ((slot<2 && loadMask) || slot>2 || route>2 || !word || (word!=cold && (slot>=2 || word!=preset(pxieTomicSweepMember(activePreset,PXIeStampAPI,slot)))))
            return c.r.fail(Error::context);
        return send(0x0f422410+(slot<<18),uint32_t(word),uint32_t(word>>32)|route);
    }
    // Expert default 10230, kernel selection 10. Only this trace is
    // available here. The caller has already set the event register.
    // The selector's upper bits choose the source. Keep them through
    // the comparator write (NI frontend commit, virtual route 1).
    uint32_t sourceBase=normalSource;
    bool selectNormal(bool reference=false) {
        if (selecting || touched || !is(0x2024c,16)) return false;
        selecting=true;
        sourceBase=reference ? toneSource:normalSource;
        for (unsigned i=0;i<2;++i)
            if (!send(selectCommand,sourceBase) || !delay(10000)) return false;
        return send(selectCommand,sourceBase) && delay(500);
    }
    bool restoreSource() {
        if (!selecting || returned) return false;
        if (sourceBase==toneSource && (!send(selectCommand,normalSource) || !delay(500))) return false;
        if (!send(selectCommand,startupSource) || !delay(10000)) return false;
        returned=true;
        return true;
    }
    uint32_t offsets[2]{mid,mid},capacitors[2]{},targets[2]{};
    bool input(unsigned slot,uint32_t dac,uint32_t shadow,unsigned route=0,bool release=false,
               uint64_t *latched=nullptr) {
        if (loadMask || slot>=2 || dac<8192 || dac>57344 || (shadow&~latch) || targets[slot]>65535 ||
            route>2 || (release && (dac!=mid || route!=0))) return c.r.fail(Error::context);
        const unsigned bit=1u<<slot;
        const bool transition=release || !(touched&bit);
        PXIeTomicPreset cfg{};
        const auto member=pxieTomicSweepMember(activePreset,PXIeStampAPI,slot);
        if (!pxieTomicPreset(member,PXIeStampAPI,&cfg)) return c.r.fail(Error::context);
        const uint32_t cap=release ? 0:targets[slot];
        const uint32_t channel=0x180000+(slot<<16);
        uint32_t settle=0;
        touched|=bit;
        if (offsets[slot]!=dac) {
            if (!send(0x065a1701,channel|dac)) return false;
            offsets[slot]=dac;
            settle+=30000;
        }
        if (capacitors[slot]!=cap) {
            if (!send(0x060e1701,channel|cap)) return false;
            capacitors[slot]=cap;
            settle+=10000;
        }
        if (transition) settle=pxieTomicTransitionUS(cfg.rangeMV,settle);
        // A static step during the edge stimulus would invalidate the test.
        if (!settle) return c.r.fail(Error::context);
        const uint32_t issued=shadow&dcLatch;
        if (dcLatch!=latch && latchCount>=4) return c.r.fail(Error::context);
        if (!condition(slot,release?cold:preset(member),route) || !send(0x025e0701,issued)) return false;
        if (dcLatch!=latch) {
            latchLog|=issued<<(4*latchCount);
            ++latchCount;
        }
        if (latched) *latched=c.timer.nowUS();
        if (!delay(settle)) return false;
        if (release) touched&=~bit;
        else heldWords[slot]=preset(member)|(uint64_t(route)<<32);
        return true;
    }
    template<bool tone=false>
    bool heldInput(unsigned i,uint32_t dac,bool restore) {
        PXIeTomicPreset cfg{};
        if (i>1 || !loadMask || loadMask>3 || loadAC>3 || dac<8192 || dac>57344 ||
            (restore && dac!=mid)) return c.r.fail(Error::context);
        const unsigned bit=1u<<i;
        const bool low=(loadMask&bit)!=0;
        if (restore!=bool(touched&bit)) return c.r.fail(Error::context);
        PXIeTomicRelay relay{};
        if constexpr (tone) {
            // Pinned two-input ADC balance only. This path has no public
            // range ID and cannot be selected with an acquisition preset.
            if (activePreset || loadRange!=631 || loadAC || loadMask!=3 || !selecting ||
                (!restore && (dac<12000 || dac>28000))) return c.r.fail(Error::context);
            cfg.rangeMV=631;
            relay={0x04081fd6ddull,19,19,2,2650,42650,2};
        } else {
            if (!pxieTomicPairMember(activePreset,PXIeStampAPI,i,&cfg) ||
                (!i && cfg.rangeMV!=loadRange) || (low && cfg.rangeMV>5000))
                return c.r.fail(Error::context);
            const PXIeTomicInput request={low ? 50u:1000000u,(loadAC>>i)&1,cfg.filterMHz,cfg.rangeMV,0};
            if (!pxieTomicRelay(request,&relay)) return c.r.fail(Error::context);
        }
        if (relay.transitions!=(low?2u:1u) ||
            (relay.latch<<(2*i))!=pxieTomicChannelLatch(cfg.rangeMV,loadAC,loadMask,i) ||
            bool(relay.word&(1ull<<24))==low) return c.r.fail(Error::context);
        auto issue=[&](uint64_t word,uint32_t state) {
            if (latchCount>=8 || state>15 || !word || word>>37) return c.r.fail(Error::context);
            if (!send(0x0f422410+(i<<18),uint32_t(word),uint32_t(word>>32)) ||
                !send(0x025e0701,state)) return false;
            loadLatch=state;
            latchLog|=state<<(4*latchCount++);
            return true;
        };
        const uint64_t open=relay.word|(1ull<<24);
        // Leave a terminated input first. A partial entry that never
        // selected low impedance needs only the normal startup restore.
        if (restore && (applied&bit)) {
            if (!low || !issue(open,loadLatch)) return false;
            applied&=~bit;
            if (!delay(1000)) return false;
        }
        touched|=bit;
        const uint32_t channel=0x180000+(i<<16);
        const uint32_t cap=restore ? 0:targets[i];
        uint32_t dacUS=0;
        if (dac!=offsets[i]) {
            if (!send(0x065a1701,channel|dac)) return false;
            offsets[i]=dac;
            dacUS+=30000;
        }
        if (cap!=capacitors[i]) {
            if (!send(0x060e1701,channel|cap)) return false;
            capacitors[i]=cap;
            dacUS+=10000;
        }
        const uint32_t next=(loadLatch&~(3u<<(2*i)))|((restore ? 0u:relay.latch)<<(2*i));
        const uint32_t wait=pxieTomicHeldWait(cfg.rangeMV,loadAC,loadMask,i,dacUS,restore);
        // On return a 50 V high-Z member already in AC, with unchanged
        // DACs and a terminated peer, needs no additional settling wait.
        if (!issue(restore ? cold:open,next) || (wait && !delay(wait))) return false;
        if (!restore && low) {
            // From this command on, a cleanup needs the separate
            // high-impedance step even if the settling delay fails.
            if (!issue(relay.word,next)) return false;
            applied|=bit;
            if (!delay(1000)) return false;
        }
        if (restore) touched&=~bit;
        else heldWords[i]=relay.word;
        return true;
    }
    bool enable(const Profile &profile) {
        if (touched || loadMask || !profile.word(0) || !profile.word(1) || !profile.key() ||
            profile.acMask>3 || profile.loadMask>3 ||
            (profile.cap[0]|profile.cap[1])>65535) return c.r.fail(Error::context);
        activePreset=profile.key();
        dcLatch=(profile.acMask&1 ? 0u:2u)|(profile.acMask&2 ? 0u:8u);
        for (unsigned i=0;i<2;++i) targets[i]=profile.cap[i];
        if (profile.loadMask) {
            loadRange=profile.rangeMV;
            loadAC=profile.acMask;
            loadMask=profile.loadMask;
            return heldInput(0,profile.bias[0][center],false) && heldInput(1,profile.bias[1][center],false);
        }
        return input(0,profile.bias[0][center],2) && input(1,profile.bias[1][center],latch);
    }
    bool release() {
        if (uncertain || !identity()) return false;
        if (loadMask) {
            if ((touched&1) && !heldInput(0,mid,true)) return false;
            if ((touched&2) && !heldInput(1,mid,true)) return false;
            if (applied || loadLatch) return c.r.fail(Error::cleanup);
        } else {
            if ((touched&1) && !input(0,mid,(touched&2)?8:0,0,true)) return false;
            if ((touched&2) && !input(1,mid,0,0,true)) return false;
        }
        return !touched && !capacitors[0] && !capacitors[1] && offsets[0]==mid && offsets[1]==mid;
    }
};

struct Sweep {
    record::Result control;
    Profile profile;
    fifo::Record frame[frames]{};
    uint32_t serialWrites=0, serialCommands=0, waitUS=0, words=0, fifoWrites=0;
    uint32_t filled=0, mask[2]{}, affected=0, stage=0, failure=0;
    uint64_t issued[2]{};
    bool returned=false, healthy=false;
    static int code(uint32_t word) { return int((word&1023)^512)-512; }
    int sum(unsigned n,unsigned lane) const {
        int v=0;
        for (unsigned j=lane; j<fifo::count; j+=lanes) v+=code(frame[n].raw[j]);
        return v;
    }
    // Do not infer FIFO ordering from DMA. A one-core or a two-core path
    // must have the same independent sign, a stable return and no clipping.
    bool response(unsigned i) {
        if (i>=2 || filled!=4+3*i) return false;
        const unsigned base=3*i;
        for (unsigned lane=0;lane<lanes;++lane) {
            int start=sum(base,lane),finish=sum(base+3,lane);
            const int plus=sum(base+1,lane)-start, minus=start-sum(base+2,lane);
            constexpr int n=samples;
            if (start < -120*n || start > 120*n || finish-start < -12*n || finish-start > 12*n)
                return false;
            if (plus>=32*n && minus>=32*n && plus<=288*n && minus<=288*n &&
                plus-minus>=-32*n && plus-minus<=32*n) mask[i]|=1u<<lane;
            else if (plus < -12*n || plus > 12*n || minus < -12*n || minus > 12*n) return false;
        }
        if (!mask[i] || __builtin_popcount(mask[i])>2 || (affected&mask[i])) return false;
        affected|=mask[i];
        return !i || __builtin_popcount(mask[0])==__builtin_popcount(mask[1]);
    }
    bool ok() const {
        return control.finished && control.error==Error::none && (control.flags&record::restored) &&
               (!profile.split() || (issued[0]==profile.word(0) && issued[1]==profile.word(1) &&
                   profile.member(0)!=profile.member(1) && profile.key()>=PXIeDualPresetBase)) &&
               profile.accounting(false,false,serialWrites,serialCommands,waitUS) && stage==6 &&
               control.writes==serialWrites+2 && control.event==16 && !(control.oldEvent&~2u) &&
               control.finalEvent==control.oldEvent && words==frames*fifo::count && filled==frames &&
               fifoWrites>=4*frames && fifoWrites<=5*frames && mask[0] && mask[1] &&
               !(mask[0]&mask[1]) && returned && healthy;
    }
    void encode(uint64_t *out,uint64_t entry) const {
        out[0]=PXIeStampAPI;
        out[1]=entry;
        out[2]=pair(uint32_t(control.error),stage);
        out[3]=pair(control.errorAt,control.errorValue);
        out[4]=pair(filled,failure);
        out[5]=pair(serialWrites,packed(serialCommands,profile.key()));
        out[6]=pair(fifoWrites,words);
        out[7]=pair(waitUS,control.elapsed);
        out[8]=pair(control.readyPolls,control.reads);
        out[9]=pair(mask[0],mask[1]);
        out[10]=pair(control.flags,(returned?1:0)|(healthy?2:0)|(ok()?4:0)|
                     ((control.oldEvent&255)<<8)|((control.event&255)<<16)|((control.finalEvent&255)<<24));
        out[11]=pair(control.afterMask,control.stoppedMask);
        for (unsigned i=0;i<2;++i) {
            auto v=profile.bias[i];
            out[12+i]=pair(packed(v[center],v[up]),packed(v[down],profile.cap[i]));
            out[14+i]=pair(profile.low[i],profile.high[i]);
        }
    }
};

template<class PCI,class Timer> struct Qualify {
    using Capture=record::Capture<PCI,Timer,true,true,record::Layout::standard,1000,true>;
    Sweep &s;
    record::Result &r;
    Capture c;
    Serial<Capture> serial;
    bool eventTouched=false;
    Qualify(PCI *pci,uint8_t bar,Timer &timer,Sweep &report,uint32_t *online):
        s(report),r(s.control),c{pci,bar,timer,r,online},serial{c} {}
    bool collect() {
        const unsigned i=s.filled;
        auto &f=s.frame[i];
        if (f.attempted || !serial.identity() || !serial.is(0x21030,0xd3) ||
            !serial.is(fifo::statusReg,0x60202004) || !serial.is(fifo::configReg,0)) return false;
        f.attempted=f.diagnostic=true;
        f.sequence=uint16_t(i+1);
        f.source=fifo::Source::normal;
        fifo::detail::Reader<PCI,Timer>(c.pci,c.bar,c.timer,f).run();
        s.fifoWrites+=f.writes;
        s.words+=f.samples;
        if (f.error==fifo::Error::read) c.lost=true;
        if (!f.filled() || f.initial!=0x60202004 || f.final!=f.initial ||
            f.previous || f.adc!=0x8e0 || f.pll) {
            s.failure=uint32_t(f.error);
            r.lastOffset=f.offset; r.last=f.last;
            return r.fail(Error::state);
        }
        for (auto word:f.raw) {
            const int v=Sweep::code(word);
            if (v<=-512 || v>=511) return r.fail(Error::status);
        }
        ++s.filled;
        return c.available();
    }
    bool once() {
        s.stage=1;
        if (!c.preflight() || !serial.identity() || !serial.is(0x21030,0xd3) ||
            !serial.is(fifo::configReg,0)) return false;
        s.stage=2;
        if (!serial.command(2) || !c.put(0x2024c,16)) return false;
        eventTouched=true;
        if (!c.get(0x2024c,r.event) || r.event!=16) return r.fail(Error::mode);
        if (!serial.selectNormal() || !serial.enable(s.profile) || !collect()) return false;
        for (unsigned i=0;i<channels;++i) {
            s.stage=3+i;
            constexpr Step steps[]={up,down,center};
            for (auto step:steps) {
                if (!serial.input(i,s.profile.bias[i][step],latch) || !collect()) return false;
            }
            if (!s.response(i)) return r.fail(Error::count);
        }
        s.stage=5;
        return true;
    }
    void run(const calibration::Result *cal, uint64_t request=1000) {
        if (!r.begin()) return;
        r.finished=true;
        if (!cal || !s.profile.resolveSweep(*cal,request) || !c.online) { r.fail(Error::context); return; }
        c.start=c.timer.nowUS();
        if (!c.available() || !serial.command(0)) return;
        if (serial.set(2)) {
            const bool good=once();
            if (!good) r.fail(Error::context);
            c.cleaning=true;
            c.cleanupStart=c.timer.nowUS();
            const bool released=serial.touched && !c.lost && serial.release();
            const bool source=serial.selecting && !c.lost && serial.restoreSource();
            // A stalled serial command cannot justify another SPI command.
            // The independent event latch can still be put back when online.
            const bool event=eventTouched && !c.lost && serial.command(2) &&
                c.put(0x2024c,r.oldEvent) && c.get(0x2024c,r.finalEvent) && r.finalEvent==r.oldEvent;
            if (released && source && event) {
                s.returned=true;
                if (serial.identity() && serial.is(fifo::statusReg,0x60202004) &&
                    serial.is(fifo::configReg,0) && c.health()) s.healthy=true;
            }
            if (!s.returned || !s.healthy) r.fail(Error::cleanup);
        }
        if (serial.set(0)) r.flags|=record::restored;
        else r.fail(Error::restore);
        r.elapsed=uint32_t(c.timer.nowUS()-c.start);
        s.serialWrites=serial.writes; s.serialCommands=serial.commands; s.waitUS=serial.spent;
        for (unsigned i=0;i<2;++i) s.issued[i]=serial.heldWords[i];
        if (r.error==Error::none) {
            s.stage=6;
            if (!s.ok()) r.fail(Error::context);
        }
    }
};
} // namespace topaz::analog
