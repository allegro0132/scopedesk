#pragma once
#include "DMALink.hpp"

namespace topaz::dma {
// Cache only the three empty DriverKit objects of each type. The link
// engine still owns Mapping, segment addresses, preparation and completion
// for ONE window. No mapping, PCI or stream state carries to the next.
template<class Backend>
class WindowObjects {
    Backend *owner=nullptr;
    uintptr_t cpu[3]{};
    unsigned done=0, width=0;
    bool failed=false;

    // Single-use view passed to link::Test. Guard capacity, direction,
    // ordering, preparation and completion independently of the link result.
    struct Window {
        WindowObjects &pool;
        unsigned acquired=0,prepared=0,pending=0;
        bool invalid=false;
        static constexpr uint32_t bad=UINT32_MAX;
        bool online() const {return !invalid && pool.owner->online();}
        uint32_t reject() { invalid=true;return bad; }
        uint32_t allocate(unsigned i,bool list,Mapping &m) {
            if (!online() || i>=3 || i!=acquired || acquired!=prepared || list!=(i!=0) ||
                m.bytes || m.count || m.flags || m.prepared ||
                m.capacity!=(i ? page:unsigned(PXIeWaveBufferBytes))) return reject();
            auto &b=*pool.owner;
            const auto rc=pool.done ? b.refresh(i,list,m):b.allocate(i,list,m);
            if (rc) { invalid=true;return rc; }
            if (!m.bytes || m.prepared || m.count || m.flags ||
                m.capacity!=(i ? page:unsigned(PXIeWaveBufferBytes))) return reject();
            const uintptr_t address=uintptr_t(m.bytes);
            if (pool.done && address!=pool.cpu[i]) return reject();
            pool.cpu[i]=address;
            ++acquired;
            return 0;
        }
        uint32_t prepare(unsigned i,Mapping &m) {
            if (!online() || i>=3 || i!=prepared || i+1!=acquired ||
                m.capacity!=(i ? page:unsigned(PXIeWaveBufferBytes)) || m.prepared ||
                uintptr_t(m.bytes)!=pool.cpu[i] || m.flags || m.count) return reject();
            const auto rc=pool.owner->prepare(i,m);
            // DriverKit may prepare successfully before segment validation fails.
            if (m.prepared) { ++prepared;pending|=1u<<i; }
            if (rc) { invalid=true;return rc; }
            return m.prepared ? 0:reject();
        }
        uint32_t complete(unsigned i) {
            // Even after a removal or a partial failure the caller must be
            // able to discharge each outstanding command exactly once.
            if (i>=3 || !(pending&(1u<<i))) return reject();
            const auto rc=pool.owner->complete(i);
            if (rc) invalid=true;
            else pending&=~(1u<<i);
            return rc;
        }
    };

public:
    WindowObjects()=default;
    WindowObjects(const WindowObjects &)=delete;
    WindowObjects &operator=(const WindowObjects &)=delete;
    ~WindowObjects() { if (owner) delete owner; }

    // Only the one-second, centered, single-card DC front-end profile.
    static bool eligible(bool single,uint64_t selector,uint64_t preset) {
        return single && (selector==PXIeRingOne || selector==PXIeRingDoubleOne) && preset==1000;
    }
    unsigned closed() const {return done;}

    template<class Wave,class Create,class Read>
    void read(Wave &w,Backend *&quarantine,Create create,Read transfer) {
        auto &r=w.bus;
        if (failed || quarantine || !w.activeWindow || w.slot || w.circular || w.multiTurn ||
            (width && width!=Wave::blockBytes) || w.streamBlock!=done ||
            done>=(Wave::doubleWindow ? PXIeDoubleCount:PXIeRingOneCount) ||
            w.seek!=done*Wave::blockBytes ||
            w.resuming!=(done!=0) || !w.validSeek() || !r.attempted || !r.wide || r.finished) {
            failed=true;
            r.finished=true;
            r.fail(link::Fault::context);
            return;
        }
        width=Wave::blockBytes;
        if (!owner) owner=create();
        if (!owner) {
            failed=true;
            r.finished=true;
            r.fail(link::Fault::allocation);
            return;
        }
        Window window{*this};
        transfer(window);
        if (window.pending || (r.flags&link::retained)) {
            // Transfer ownership to the existing binding quarantine even
            // if the lower layer failed to account for a pending mapping.
            quarantine=owner;
            owner=nullptr;
            r.flags|=link::retained;
            r.fail(link::Fault::complete);
            failed=true;
        } else if (window.invalid || window.acquired!=3 || window.prepared!=3 || !w.ok()) {
            failed=true;
            r.fail(link::Fault::context);
        } else {
            ++done;
        }
    }
};
} // namespace topaz::dma
