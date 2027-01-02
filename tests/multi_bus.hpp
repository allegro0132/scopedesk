#pragma once
#include "analog_bus.hpp"
#include "band_fixture.hpp"
#include "../Driver/Tomic/TomicMultiRecord.hpp"
#include <algorithm>
#include <functional>
#include <map>
#include <memory>
#include <random>

// A card that rearms its trigger by itself. The model owns the simulated
// time: triggers, sample writes, timestamp words and both DMA engines go
// on between any two register accesses. Sample contents are a function of
// the record and position, so a late read returns the newer record.
namespace multi=topaz::analog::multi;
namespace lr=topaz::analog::liveRef;

struct MultiBus {
    uint32_t converter=PXIeADCMode;
    uint32_t converterMode() const {return converter;}
    using Bytes=std::vector<uint8_t>;
    static constexpr uint64_t tickOrigin=70000000;
    std::vector<uint32_t> mem=std::vector<uint32_t>(0x40000/4);
    uint32_t &reg(uint32_t a) {return mem[a/4];}
    uint64_t ns=1000000;
    uint16_t cmd=0;
    uint32_t live=1;
    bool gone=false;
    // Settings of one scenario.
    uint32_t divider=1,span=0,slots=0,expectedRun=PXIeRecordRingRun;
    uint64_t lead=0,trail=0;
    bool fullSlot=false;
    double periodUS=50;
    bool digital=false,triggers=true;
    unsigned role=0,txChanges=0,pinChanges=0;
    bool permitFixture=false,ignoreHoldoff=false,periodic=false;
    uint32_t receiver=0x200148;
    std::mt19937 random{7};
    double bytesPerNS=0.9;
    unsigned readNS=1500,writeNS=60;
    // One injected fault, active from faultAt (ns after the first ARM).
    enum Bad {
        none,statusBit,stuckCount,overCount,zeroTag,extraStart,missingStop,wrongSync,engineError,noLink,
        seekStuck,seekFault,shortRead,hole,corruptWitness,noStop,stateIdle,streamError,deadRead,offline,
        creditStuck,noMasterOff,noModeBack,adcBits,stampHole,neutralCount,routeStuck
    } bad=none;
    uint64_t faultAt=0,firstArm=0;
    unsigned seekDeferrals=0,holes=0;
    bool active(Bad b) const {return bad==b && firstArm && ns>=firstArm+faultAt;}

    MultiBus() {
        reg(0)=0xc0107ad0;reg(0x10ac)=0x76d01093;reg(0xc)=0x50489030;reg(0x10)=0x02090004;
        reg(0x1c)=0x2000;reg(0x100)=0x20091;reg(0x448)=0x20;reg(0x20000)=0x4f68696f;
        reg(0x20010)=0x728;reg(0x20e00)=PXIeClockControl;reg(0x20e04)=0x10211;
        reg(0x20e08)=0x80000440;reg(0x21030)=0xd3;reg(0x20100)=0x8e0;reg(0xa4)=link::originalMode;
        reg(0x24800)=link::waveOff;reg(0x26800)=link::stampOff;reg(0x20168)=0x60202004;
        reg(0x20e58)=1;reg(0x201f8)=0xc03;reg(0x2024c)=2;reg(0x20a58)=2;
        for (unsigned i=0;i<16;++i) {
            reg(0x2054+i*256)=0x10000002;
            reg(0x2058+i*256)=2;
            reg(0x2060+i*256)=0x10000000+i;
        }
    }
    // Host side. Called whenever simulated time has moved.
    std::function<void()> host,afterMaps;
    bool inHost=false;
    void step(uint64_t dt) {
        ns+=dt;
        advance();
        if (host && !inHost) {
            inHost=true;
            host();
            inHost=false;
        }
    }
    uint64_t nowUS() const {return ns/1000;}
    void pause() {step(10000);}
    void delayUS(unsigned us) {step(uint64_t(us)*1000);}
    bool online() const {return live!=0;}

    // ---- acquisition -------------------------------------------------
    struct Record {uint64_t start=0,reference=0,end=0;uint32_t phase=0,code=0;uint64_t blocks=0;};
    std::vector<Record> records;
    std::map<unsigned,std::vector<Record>> past;
    const Record &record(unsigned run,uint32_t n) const {
        const auto &list=past.count(run) ? past.at(run):records;
        assert(n<list.size());
        return list[n];
    }
    bool narrowStop=false;
    enum State {idle=1,fill=3,waiting=5,post=6,complete=10} state=idle;
    unsigned arm=0;                    // number of ARMs so far
    uint32_t requested=0,done=0,retained=0;
    uint64_t retainedRaw=0,stopTick=0,nextEdge=0;
    bool resetPending=false,software=false,latchedState=false;
    bool internal=false,refHigh=false;
    unsigned refPulses=0;
    uint32_t shownState=1;
    uint64_t tick() const {return tickOrigin+ns*10/64;}
    uint64_t periodTicks() {
        const double p=periodUS*1000/6.4;
        if (periodic) return uint64_t(p);
        return std::max<uint64_t>(1,uint64_t(p*(0.8+0.4*double(random()%1000)/1000)));
    }
    std::vector<uint64_t> wire;       // timestamp FIFO, words not yet moved
    bool stampOpen() const {return (reg0(0x26800)&0x470f)==0x101;}
    uint32_t reg0(uint32_t a) const {return mem[a/4];}
    void event(unsigned tag,uint64_t value) {
        if (!stampOpen()) return;
        if (active(zeroTag)) {tag=6;bad=none;}
        if (active(stampHole) && tag==3) {
            // The transfer count moves, the word never arrives.
            wire.push_back(UINT64_MAX);
            return;
        }
        wire.push_back((uint64_t(tag)<<61)|value);
    }
    void begin(uint64_t at) {
        records.push_back({at,0,0,0,0});
        event(2,at);
        if (active(extraStart)) {event(2,at+1);bad=none;}
        state=fill;
    }
    void advance() {
        const uint64_t now=tick();
        while (state!=idle && state!=complete) {
            auto &x=records.back();
            if (!x.reference) {
                uint64_t ready=x.start+lead;
                if (done && !ignoreHoldoff)
                    ready=std::max(ready,records[done-1].reference+reg(0x201cc));
                if (now<ready) {state=fill;break;}
                state=waiting;
                if (software || internal || !triggers) break;
                while (nextEdge<ready) nextEdge+=periodTicks();
                if (now<nextEdge) break;
                x.reference=nextEdge;
                x.phase=random()%16;
                x.code=90+random()%80;
                state=post;
                event(3,x.reference);
                event(7,x.reference+(active(wrongSync) ? 1:0));
                if (!digital) event(5,((x.reference+(random()%2)*2)<<12)|(x.phase<<8)|x.code);
            }
            if (now<x.reference+trail) break;
            x.end=x.reference+trail;
            const uint64_t blocks=(x.end-x.start)/divider+random()%3;
            x.blocks=blocks;
            if (!active(missingStop)) event(4,narrowStop ? uint32_t(blocks):blocks);
            else bad=none;
            ++done;
            if (done==requested) {state=complete;stopTick=x.end;break;}
            begin(x.end+3+random()%5);
        }
        moveStamps();
        moveWave();
    }
    uint64_t rawNow() const {
        if (state==idle) return retainedRaw;
        if (state==complete) return 0;
        const uint64_t t=tick();
        return t>records.back().start ? (t-records.back().start)/divider*64:0;
    }
    void armNow() {
        assert(state==idle && resetPending && reg(0x202a4)==0 && !reg(0x2102c));
        resetPending=false;
        requested=reg(0x202a0);
        software=reg(0x20a58)==0x18000 && cmd==2;
        if (software) assert(requested==1 && cmd==2 && !stampOpen());
        else {
            assert(requested==expectedRun && reg(0x21014)==span && reg(0x21010)==span*slots &&
                   slots==(2ull<<30)/span && cmd==6 && stampOpen() &&
                   engine[2].running && reg(0x26810)>=requested*(digital ? 32u:40u) &&
                   (uint64_t(reg(0x20294))<<32|reg(0x20290))==lead &&
                   (uint64_t(reg(0x2029c))<<32|reg(0x20298))==trail &&
                   (internal ? requested==2 && reg(0x20a58)==0x18000 && !reg(0x20b1c) &&
                    reg(0x20e00)==PXIeClockControl && source==0xe0 :
                    reg(0x20a58)==receiver && reg(0x20b1c)==0x6000f));
            for (uint32_t i=0;i<reg(0x26810);i+=8) assert(payload::read(engine[2].target+i)==payload::sentinel(i));
            if (!firstArm) firstArm=ns;
            if (arm) past[arm]=records;
            ++arm;
        }
        if (software) past[arm]=records;
        records.clear();
        done=0;
        if (nextEdge<tick()) nextEdge=tick()+periodTicks();
        begin(tick()+2);
    }
    void stopNow() {
        if (active(noStop)) return;
        if (state!=idle) {
            advance();
            retainedRaw=state==complete ? 0:rawNow()/8*8;
            retained=done;
            // A record of a software-only arm never completes.
            if (software) {assert(!done);if (bad==neutralCount) retained=1;}
        }
        state=idle;
    }

    // ---- sample memory -----------------------------------------------
    // Four 10-bit codes, left aligned as from the ADC.
    static uint64_t sample(unsigned arm,uint32_t record,uint64_t group) {
        uint64_t x=group*0x9e3779b97f4a7c15ull+(uint64_t(record)<<40)+(uint64_t(arm)*0xd1b54a32d192ed03ull);
        x^=x>>29;x*=0xbf58476d1ce4e5b9ull;x^=x>>32;
        return x&0xffc0ffc0ffc0ffc0ull;
    }
    uint64_t written(uint32_t n) const {
        const auto &x=records[n];
        // A full DRAM slot commits complete lines, even on an odd STOP.
        if (fullSlot && x.blocks) return (x.blocks+1)/2*128;
        const uint64_t now=std::min(tick(),x.end ? x.end:UINT64_MAX);
        return now>x.start ? (now-x.start)/divider*64:0;
    }
    uint64_t stored(uint32_t slot,uint32_t offset) const {
        // The most recent record of this slot whose writer has passed here.
        int64_t n=int64_t(records.size())-1;
        n-=(n-int64_t(slot)+int64_t(slots)*2)%slots;
        for (;n>=0;n-=slots) {
            const uint64_t w=written(uint32_t(n));
            if (w<offset+8) continue;
            const uint64_t logical=(w-8-offset)/span*span+offset;
            // Topaz can pad the final two half-lines. Reproduce the exact
            // offsets measured in the two ADC channels. The useful window
            // must never include this padding.
            const uint64_t closed=fullSlot && records[n].blocks;
            if (closed && logical>=w-64) return sample(arm,uint32_t(n),(logical-1024)/8);
            if (closed && logical>=w-128) return sample(arm,uint32_t(n),(logical-64)/8);
            return sample(arm,uint32_t(n),logical/8);
        }
        return sample(arm,0xffffff,offset/8);
    }

    // ---- DMA ----------------------------------------------------------
    struct Map {uint8_t *bytes=nullptr;uint32_t length=0;uint64_t address=0;bool prepared=false,list=false;};
    std::vector<Map*> maps;
    uint32_t nextAddress=0x34000000;
    uint8_t *resolve(uint64_t address,uint32_t length,bool list) {
        for (auto *m:maps)
            if (m->prepared && m->list==list && address>=m->address && address+length<=m->address+m->length)
                return m->bytes+(address-m->address);
        assert(!"DMA outside of a prepared mapping");
        return nullptr;
    }
    struct Engine {bool running=false,linked=false;uint8_t *target=nullptr;uint32_t head=0;uint64_t count=0,address=0;} engine[3];
    bool readout=false;
    uint32_t seek=0,readoutLeft=0;
    double carry=0;
    uint64_t lastMove=0,starts[3]{};
    uint32_t inputCredit[3]{};
    unsigned overlapping=0;           // waveform bytes moved while armed
    void moveStamps() {
        auto &e=engine[2];
        if (!e.running || !stampOpen() || !(cmd&4)) return;
        size_t used=0;
        while (used<wire.size() && reg(0x26810)>=8) {
            assert(e.count+8<=e.head);
            if (wire[used]!=UINT64_MAX) pxie::putLE64(e.target+e.count,wire[used]);
            ++used;
            e.count+=8;
            reg(0x26810)-=8;
        }
        wire.erase(wire.begin(),wire.begin()+long(used));
    }
    void moveWave() {
        auto &e=engine[1];
        const uint64_t dt=ns-lastMove;
        lastMove=ns;
        if (!readout || !e.running || (reg(0x24800)&0x470f)!=0x101 || !(cmd&4) || active(shortRead)) {carry=0;return;}
        carry+=dt*bytesPerNS;
        while (carry>=128 && reg(0x24810)>=128 && e.count<inputCredit[1]) {
            carry-=128;
            assert(e.count+128<=e.head);
            const uint32_t slot=reg(0x2101c)/span,at=(seek-reg(0x2101c))%span;
            for (unsigned i=0;i<128;i+=8) {
                uint64_t v=stored(slot,at+i);
                if (active(adcBits)) {v|=1;bad=none;}
                if (active(corruptWitness) && reg0(0x24810)<=PXIeWaveBytes && e.count>4096 && !readLong) v^=0x40;
                if (active(hole)) {bad=none;continue;}
                pxie::putLE64(e.target+e.count+i,v);
            }
            e.count+=128;
            seek+=128;
            if (!active(creditStuck)) reg(0x24810)-=128;
            if (state!=idle && state!=complete) overlapping+=128;
        }
    }
    bool readLong=false;

    // ---- PCI -----------------------------------------------------------
    std::vector<unsigned> config;
    void ConfigurationRead16(unsigned a,uint16_t *v) {assert(a==4);*v=cmd;}
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        assert(a==4 && (v==0 || v==2 || v==6));
        config.push_back(v);
        if (v==6) assert(cmd==2 && reg(0xa4)==link::ioMaster && !engine[1].running && !engine[2].running &&
                         state==idle && preparedMaps()==6);
        if (v==0) assert(reg(0xa4)==link::originalMode || bad!=none);
        if (cmd==6 && v==2 && bad==noMasterOff) return;
        cmd=v;
    }
    unsigned preparedMaps() const {unsigned n=0;for (auto *m:maps) n+=m->prepared;return n;}
    uint64_t gate64=0;
    void MemoryRead32(unsigned bar,uint32_t a,uint32_t *v) {
        assert(bar==7 && (cmd&2) && a<0x40000 && !(a&3));
        step(readNS);
        if (active(offline)) {live=0;gone=true;}
        if (active(deadRead)) gone=true;
        if (gone) {*v=UINT32_MAX;return;}
        uint32_t x=reg(a);
        const unsigned n=(a>>8)&15;
        if (a>=0x2100 && a<0x2300) {
            auto &e=engine[n];
            switch (a&255) {
            case 0xa0: x=uint32_t(e.count);break;
            case 0xa4: x=uint32_t(e.count>>32);break;
            case 0x38: x=uint32_t(e.address+e.count);break;
            case 0x3c: x=0;break;
            case 0x60: if (e.running && active(engineError) && n==1) x|=link::err;break;
            }
        }
        if (a==0x26800 && active(streamError) && stampOpen()) x|=8;
        if (a==0x201a0) x=shownState;
        if (a==0x2109c || a==0x210a0 || a==0x210a4 || a==0x210a8) x=reg(a);
        if (a==0x201f8) x=state==idle || state==complete || state==waiting ? 0xc03:0x803;
        if (a==0x201f8) x&=~(inputLoad ? inputLoad^wrongLoad:0);
        if (a==0x201f8 && active(statusBit)) x|=0x100;
        if (a==0x20a58) x=internal && reg(a)==0x18000 ? 3u:reg(0x20b1c)==0x6000f && selected ? (digital && role!=2 ? 3u:reg(0x20e00)==PXIeClockControl ? 0x3c076u:0x46u):
            warm || selected ? 0x3c076u:2u;
        if (a==0x21030) x=memoryStatus();
        *v=x;
    }
    bool warm=false,selected=false;
    unsigned seekPolls=0;
    uint32_t memoryStatus() {
        if (!seekPolls) return state==idle && !readout ? 0xd3:0x93;
        if (active(seekStuck)) return 0x17;
        if (active(seekFault)) return 0x33;
        const unsigned n=seekPolls++;
        if (n==1) return 0x17;
        if (seekDeferrals && n<2+seekDeferrals) return 0x53;
        return n%2 ? 0x13:0x93;
    }
    void MemoryWrite64(unsigned bar,uint32_t a,uint64_t v) {
        assert(bar==7 && (a==0x2148 || a==0x2248) && (cmd&2));
        step(writeNS);
        const unsigned n=(a>>8)&15;
        assert(!engine[n].running && !(v>>32));
        reg(a)=uint32_t(v);
        reg(a+4)=0;
        engine[n].linked=v!=0;
    }
    void streamWrite(unsigned n,uint32_t a,uint32_t v) {
        if (v==1) reg(a)=0x501;
        else if (v==0x200) reg(a)=(reg(a)&0x40000)|0x400|(reg(a)&3);
        else if (v==4) {reg(n==1 ? 0x24810:0x26810)=0;if (n==2) wire.clear();reg(a)=0x40401;}
        else if (v==0) reg(a)=0x40401;
        else if (v==2) reg(a)=0x40402;
        else {
            assert(v==0x100 && (reg(a)&~link::empty)==0x401);
            reg(a)=0x40101;
        }
    }
    void MemoryWrite32(unsigned bar,uint32_t a,uint32_t v) {
        assert(bar==7 && (cmd&2) && a<0x40000 && !(a&3));
        step(writeNS);
        if (gone) return;
        const unsigned n=(a>>8)&15;
        if (a==0xa4) {
            for (unsigned i=1;i<3;++i) assert(!engine[i].running);
            assert(cmd==2);
            if (v==link::originalMode && active(noModeBack)) return;
            reg(a)=v;
            return;
        }
        if (a>=0x2054 && a<0x3000 && ((a&255)==0x54 || (a&255)==0x58)) {
            auto &e=n==1 || n==2 ? engine[n]:engine[0];
            const uint32_t status=0x2060+n*256;
            if ((a&255)==0x54) {
                assert(!e.running || !n);
                reg(a)=0x10000000|v;
                reg(status)=0x10000000|n;
            } else if (v==5) {
                assert((n==1 || n==2) && cmd==6 && e.linked && reg(0xa4)==link::ioMaster && !e.running);
                assert(reg(n==1 ? 0x24810:0x26810)==0 && (reg(n==1 ? 0x24800:0x26800)&~link::empty)==0x401);
                assert(!(reg(status)&(link::done|link::err|link::last)) && reg(0x2050+n*256)==32);
                ++starts[n];
                e.count=0;
                e.running=true;
                reg(a)=1;
                if (active(noLink) && n==1) {e.address=e.head=0;return;}
                const auto *head=resolve(reg(0x2048+n*256),32,true);
                assert(payload::read(head)==48);
                const auto next=payload::read(head+8);
                e.head=uint32_t(payload::read(head+16));
                e.address=payload::read(head+24);
                e.target=resolve(e.address,e.head,false);
                resolve(next,48,true);
                reg(0x2048+n*256)=uint32_t(next);
                reg(0x2050+n*256)=48;
                reg(status)=0x10000000|link::ready|n;
                // The driver must not leave an old frame in the buffer.
                if (n==1) for (unsigned i=0;i<PXIeWaveBytes;i+=8)
                    assert(payload::read(e.target+i)==payload::sentinel(i));
            } else {
                assert(v==2);
                if (e.running) reg(status)=0x10000000|link::done|link::ready|n;
                e.running=false;
                reg(a)=2;
            }
            return;
        }
        switch (a) {
        case 0x2150: case 0x2250: assert(!engine[n].running);break;
        case 0x24800: streamWrite(1,a,v);return;
        case 0x26800: streamWrite(2,a,v);return;
        case 0x24810:
            assert(engine[1].running && (reg(0x24800)&~link::empty)==0x401 && !reg(a) && !(v%128));
            readLong=v>PXIeWaveBytes;
            inputCredit[1]=v;
            break;
        case 0x26810: assert(engine[2].running && !reg(a) && state==idle);inputCredit[2]=v;break;
        case 0x24904: case 0x26904: assert(v==0x1000 || v==0x2000 || !v);assert(cmd==2);
            if (!v && bad==routeStuck) return;
            break;
        case 0x24818: case 0x26818: assert(cmd==2);break;
        case 0x2101c: case 0x21020: assert(!engine[1].running && !readout);break;
        case 0x21018:
            assert(!engine[1].running && !readout && v>=reg(0x2101c) && v<reg(0x21020) &&
                   reg(0x21020)-reg(0x2101c)==span);
            seek=v;
            seekPolls=1;
            break;
        case 0x21088:
            if (v==0x10) {assert(engine[1].running && reg(0x24810) && !readout);readout=true;lastMove=ns;seekPolls=0;}
            else if (v==0x20) {assert(!engine[1].running);readout=false;}
            else assert((v==1 || v==2) && state==idle && cmd==2);
            break;
        case 0x20184:
            if (v==1) armNow();
            else if (v==8) latchedState=false;
            else if (v==0x28) {
                assert(!latchedState);
                latchedState=true;
                shownState=active(stateIdle) ? 1:internal && !triggers && state==waiting ? fill:state;
            } else if (v==0x24) {stopNow();shownState=active(noStop) ? 5:1;latchedState=true;}
            else {assert(v==4 || v==0);if (v==4) stopNow();latchedState=false;}
            reg(a)=v;
            return;
        case 0x21098:
            if (v==16) resetPending=true;
            else {
                assert(v==1);
                const uint64_t raw=rawNow();
                uint32_t count=state==idle ? retained:done;
                if (state!=idle && active(stuckCount)) count=done>3 ? 0:done;
                if (state!=idle && active(overCount)) count=done+5000;
                reg(0x2109c)=uint32_t(raw);reg(0x210a0)=uint32_t(raw>>32);
                reg(0x210a4)=count;reg(0x210a8)=0;
            }
            return;
        case 0x2102c: assert(v==1 && state==idle);reg(a)=0;return;
        case 0x21014: case 0x21010: case 0x202a0: case 0x202a4: case 0x21038:
        case 0x31054: case 0x31000: case 0x2104c: assert(state==idle);break;
        case 0x20420: reg(a)=v&~(1u<<27)&0x0fffffffu;return;
        case 0x20e60: upper=v;return;
        case 0x20e5c: lower=v;return;
        case 0x20e54: serial(v);return;
        case 0x20a58:
            if (internal && cmd==6) {
                assert(!software && digital && stampOpen() && !reg(0x20a10) && !reg(0x20a34) && !reg(0x20a30));
                if (refHigh) {assert(v==0x18000);refHigh=false;}
                else {
                    assert(v==0x14000 && state==waiting && triggers && done==refPulses && refPulses<2);
                    refHigh=true;
                    ++refPulses;
                    auto &x=records.back();
                    x.reference=tick();
                    state=post;
                    event(3,x.reference);
                    event(7,x.reference+(active(wrongSync) ? 1:0));
                }
                break;
            }
            assert(state==idle);
            if (v==receiver || (role==1 && v==0x200148)) selected=true;
            break;
        case 0x20a10:
            assert(role==1 && cmd==2 && txChanges<3 &&
                   v==(txChanges==0 ? 0x2322u:txChanges==1 ? 0x2022u:0u));
            assert(state==idle && reg(0x20a58)==0x640148);
            ++txChanges;
            break;
        case 0x20a34:
            assert(role==2 && permitFixture && !reg(0x20a10) && pinChanges<3 &&
                   v==(pinChanges==0 ? 0x130u:pinChanges==1 ? 0x30u:0u));
            ++pinChanges;
            break;
        case 0x20e20:
            assert(role==2 && permitFixture && pinChanges==1 && (v==1 || v==2));
            if (v==2) assert(state==waiting);
            break;
        }
        reg(a)=v;
    }
    // ---- front end -----------------------------------------------------
    unsigned inputLoad=0,wrongLoad=0;
    uint32_t upper=0,lower=0,offsets[2]{0x8000,0x8000},latchWord=0,source=0x80,levels[2]{};
    unsigned commands=0;
    std::vector<uint32_t> sourceLog;
    void serial(uint32_t v) {
        // The ADC data mode is restored even if the controller did not stop.
        assert(cmd==2 && !engine[1].running && !engine[2].running && (state==idle || (bad==noStop && v==0x02021710)));
        ++commands;
        if (v==0x065a1701 && (lower>>16)<0x1a) offsets[(lower>>16)&1]=lower&65535;
        if ((v&~0x40000u)==0x0f422410) {
            const unsigned bit=1u<<((v>>18)&1);
            inputLoad=lower&(1u<<24) ? inputLoad&~bit:inputLoad|bit;
        }
        if (v==0x025e0701) latchWord=lower;
        if (v==0x02520701) {source=lower;sourceLog.push_back(lower);}
        if (v==0x06561701) levels[(lower>>16)&1]=lower&65535;
    }
    bool frontReleased() const {
        return offsets[0]==0x8000 && offsets[1]==0x8000 && !latchWord && source==0x80 && !levels[0] && !levels[1] &&
            reg0(0x20e00)==PXIeClockControl && !reg0(0x20b1c) && reg0(0x20a58)==0x4000 && !reg0(0x20a10);
    }
    bool quiet() const {
        return cmd==0 && state==idle && !engine[1].running && !engine[2].running && !readout &&
            reg0(0xa4)==link::originalMode && link::stampIdle(reg0(0x24800)) && link::stampIdle(reg0(0x26800)) &&
            !reg0(0x24810) && !reg0(0x26810) && !reg0(0x24904) && !reg0(0x26904) && !reg0(0x24818) && !reg0(0x26818) &&
            !engine[1].linked && !engine[2].linked && !engine[2].count && preparedMaps()==0;
    }

    // One DriverKit mapping owner per engine.
    struct Backend {
        MultiBus &bus;
        Map map[3];
        Bytes bytes[3];
        unsigned failAt=0,calls=0,corrupt=0;
        uint32_t failure=0x77;
        explicit Backend(MultiBus &b):bus(b) {for (auto &m:map) bus.maps.push_back(&m);}
        ~Backend() {for (auto &m:map) bus.maps.erase(std::find(bus.maps.begin(),bus.maps.end(),&m));}
        bool online() const {return bus.live;}
        uint32_t allocate(unsigned i,bool list,topaz::dma::Mapping &m) {
            assert(i<3 && !bus.cmd && list==(i!=0));
            if (++calls==failAt) return failure;
            bytes[i].resize(m.capacity);
            m.bytes=bytes[i].data();
            return 0;
        }
        uint32_t prepare(unsigned i,topaz::dma::Mapping &m) {
            if (++calls==failAt) return failure;
            map[i]={bytes[i].data(),m.capacity,bus.nextAddress,true,i!=0};
            bus.nextAddress+=m.capacity+0x4000;
            m.count=1;
            m.flags=i ? 2:1;
            m.parts[0]={map[i].address,m.capacity};
            m.prepared=true;
            if (bus.afterMaps && bus.preparedMaps()==6) bus.afterMaps();
            return 0;
        }
        uint32_t complete(unsigned i) {
            assert(bus.cmd==0 && !bus.engine[1].running && !bus.engine[2].running && map[i].prepared);
            if (++calls==failAt) return failure;
            if (corrupt==i+1) bytes[i][bytes[i].size()-1]^=1;
            map[i].prepared=false;
            return 0;
        }
    };
};
