#pragma once
#include "../../Shared/Headers/TomicTables.h"

// EV10AQ190A adjustment in Topaz two-input mode. Each session belongs
// to one binding. The transport must enforce its own address and time limits.
namespace topaz::tomic {

struct TrimDelta {
    enum Changed : uint32_t { offset=8, gain=32, phase=128 };
    static constexpr uint32_t all=offset|gain|phase;
    static uint32_t compare(const PXIeTomicTrim &a,const PXIeTomicTrim &b) {
        return (a.offset!=b.offset ? offset:0u) | (a.gain!=b.gain ? gain:0u) |
               (a.phase!=b.phase ? phase:0u);
    }
    static bool valid(const PXIeTomicTrim &value) {
        return (value.gain|value.offset|value.phase)<=1023;
    }
    template<class Put>
    static bool stage(unsigned lane,const PXIeTomicTrim &to,uint32_t mask,bool first,Put put) {
        if (lane>=4 || !valid(to) || (mask&~all) || (first && mask!=all)) return false;
        if (!mask) return true;
        // The production preview has no fine-trimmer override. In the
        // pinned Tomic graph this additional field starts and stays at 7.
        return put(0x8f0001+lane) && (!first || put(0x930007)) &&
            (!(mask&gain) || put(0xa20000|to.gain)) &&
            (!(mask&offset) || put(0xa00000|to.offset)) &&
            (!(mask&phase) || put(0xa40000|to.phase)) &&
            put(0x900000|mask);
    }
};

class TrimSession {
    // CoreVisit alone may seed an incremental transaction with four
    // just-read, verified register triples on a disconnected module.
    template<class,class> friend class CoreVisit;
public:
    using Values=PXIeTomicTrim[4];
    enum class Fault { none, invalid, stage, read, disconnected, busy, clock, clear, reentry };
    struct Result {
        Fault fault=Fault::none;
        unsigned lane=4,writes=0,reads=0,committed=0;
        uint32_t mask[4]{};
    };
    // These are local limits for each converter. No time unit
    // is inferred from the arguments of the NI timeout constructor.
    static constexpr unsigned maxPolls=128;
    static constexpr uint64_t limitUS=10000;
    bool valid() const { return trusted && !active && last.fault==Fault::none; }
    const Result &evidence() const { return last; }
    bool matches(const Values &request) const {
        if (!valid()) return false;
        for (unsigned i=0;i<4;++i) if (TrimDelta::compare(current[i],request[i])) return false;
        return true;
    }

    // A transport receives only ADC commands. Status always refers to
    // register 0x11. Never expose a command word or address to the caller.
    template<class Wire> bool apply(const Values &request,Wire &wire) {
        if (last.fault!=Fault::none) return false;
        if (active) return fail(Fault::reentry);
        active=true;
        last={};
        Values desired{};
        for (unsigned i=0;i<4;++i) {
            desired[i]=request[i];
            if (!TrimDelta::valid(desired[i])) { last.lane=i; return fail(Fault::invalid); }
            last.mask[i]=trusted ? TrimDelta::compare(current[i],desired[i]):TrimDelta::all;
        }
        for (unsigned i=0;i<4;++i) {
            if (!last.mask[i]) continue;
            last.lane=i;
            auto put=[&](uint32_t value) {
                if (last.fault!=Fault::none || !wire.command(value)) return false;
                ++last.writes;
                return last.fault==Fault::none;
            };
            if (!TrimDelta::stage(i,desired[i],last.mask[i],!trusted,put)) return fail(Fault::stage);
            const uint64_t start=wire.nowUS();
            uint64_t prior=start;
            bool idle=false;
            for (unsigned n=0;n<=maxPolls;++n) {
                uint32_t status=0xffffffff;
                if (last.fault!=Fault::none || !wire.status(status)) return fail(Fault::read);
                ++last.reads;
                if (status==0xffffffff) return fail(Fault::disconnected);
                const uint64_t t=wire.nowUS();
                if (t<prior || t-start>limitUS) return fail(Fault::clock);
                prior=t;
                if (idle) {
                    if (status&1u) return fail(Fault::busy);
                    if (!put(0x900000)) return fail(Fault::clear);
                    last.committed|=1u<<i;
                    break;
                }
                idle=!(status&1u);
            }
            if (!(last.committed&(1u<<i))) return fail(Fault::busy);
        }
        // Do not update the shadow until all chips have acknowledged
        // their adjustments. A fault is terminal for this session.
        if (last.fault!=Fault::none) return false;
        for (unsigned i=0;i<4;++i) current[i]=desired[i];
        last.lane=4;
        trusted=true;
        active=false;
        return true;
    }
private:
    bool fail(Fault f) {
        if (last.fault==Fault::none) last.fault=f;
        active=trusted=false;
        return false;
    }
    Result last{};
    bool active=false,trusted=false;
    Values current{};
};

} // namespace topaz::tomic

