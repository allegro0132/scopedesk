#pragma once
#include "DMALink.hpp"
#include "../../Shared/Headers/BulkFlow.h"
#include "../../Shared/Headers/ModuleRoute.h"

namespace topaz::dma {
// Cache only the three empty DriverKit objects of each type. The link
// engine still owns Mapping, segment addresses, preparation and completion
// for ONE window. No mapping, PCI or stream state carries to the next.
template<class Backend, unsigned pageCapacity=0,unsigned refBytes=0>
class WindowObjects {
    static_assert(!pageCapacity || pageCapacity==16);
    static_assert(!refBytes || (!pageCapacity && (refBytes==page || refBytes==PXIeWaveBufferBytes ||
                                                  refBytes==PXIeBulkBufferBytes)));
    Backend *owner=nullptr;
    uintptr_t cpu[3]{};
    unsigned done=0, width=0, capacity=0;
    unsigned turnLimit=0;
    bool resumed=false;
    bool failed=false;
    unsigned slot=0,slotSpan=0;

    // PacketStream owns the sealed event and checks the exact coordinates.
    // A page cannot span two records. Only an initial reference anchor
    // (possibly split) and the routed, inactive depth reads can share it.
    template<bool deep,unsigned slots,bool bulk,int large,unsigned focus,bool resident>
    bool pageGeometry(const WaveTransfer<deep,true,false,!deep,slots,false,bulk,large,focus,resident> &w) {
        // A completed large window owns the entire page. Never mix buffer
        // sizes or reuse that mapping for an anchor or another read.
        if (done && (bulk || capacity!=PXIeWaveBufferBytes)) return false;
        if (done>=pageCapacity || resumed || w.activeWindow || w.circular ||
            w.multiTurn || w.streamBlock || !w.validSeek() || (done && !w.resuming) ||
            (!deep && (done>=2 || width==PXIeStreamBlockBytes+PXIeStreamOverlap))) return false;
        if (!done) {slot=w.slot;slotSpan=w.slotSpan;}
        return slot==w.slot && slotSpan==w.slotSpan;
    }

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
                m.capacity!=(i ? page:pool.capacity)) return reject();
            auto &b=*pool.owner;
            const auto rc=pool.done ? b.refresh(i,list,m):b.allocate(i,list,m);
            if (rc) { invalid=true;return rc; }
            if (!m.bytes || m.prepared || m.count || m.flags ||
                m.capacity!=(i ? page:pool.capacity)) return reject();
            const uintptr_t address=uintptr_t(m.bytes);
            if (pool.done && address!=pool.cpu[i]) return reject();
            pool.cpu[i]=address;
            ++acquired;
            return 0;
        }
        uint32_t prepare(unsigned i,Mapping &m) {
            if (!online() || i>=3 || i!=prepared || i+1!=acquired ||
                m.capacity!=(i ? page:pool.capacity) || m.prepared ||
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
    explicit WindowObjects(bool prior=false,unsigned turns=0) : turnLimit(turns),resumed(prior) {}
    WindowObjects(const WindowObjects &)=delete;
    WindowObjects &operator=(const WindowObjects &)=delete;
    ~WindowObjects() { if (owner) delete owner; }

    // Active streams use a fresh pool per centered single-card run.
    // Completed Buffer pages have no stream selector or active writer.
    static bool eligible(bool single,uint64_t selector,uint64_t preset) {
        return !pageCapacity && !refBytes && single && (selector==PXIeRingOne || selector==PXIeRingDoubleOne ||
               (selector>=PXIeRingBulk80 && selector<=PXIeRingEight667)) && preset==1000;
    }
    unsigned closed() const {return done;}

    template<class Wave,class Create,class Read>
    void read(Wave &w,Backend *&quarantine,Create create,Read transfer) {
        static_assert(!refBytes);
        auto &r=w.bus;
        bool geometry=false;
        if constexpr (pageCapacity) geometry=!turnLimit && pageGeometry(w);
        else if (turnLimit) geometry=PXIeTurnForLimit(turnLimit) && Wave::bulkWindow && w.activeWindow &&
            Wave::largeWindow==PXIeLargeMethod(PXIeTurnForLimit(turnLimit)) &&
            !w.slot && w.circular && !w.multiTurn && w.streamBlock==done && done<turnLimit &&
            (!width || width==Wave::blockBytes) && w.seek==PXIeSweepAt(done,Wave::largeWindow).seek &&
            w.resuming==(done!=0 || resumed) && w.validSeek();
        else geometry=w.activeWindow && !w.slot && !w.circular && !w.multiTurn &&
            (!width || width==Wave::blockBytes) && w.streamBlock==done &&
            (!resumed || Wave::bulkWindow) && done<(Wave::bulkWindow ? PXIeBulkMaxCount:Wave::doubleWindow ? PXIeDoubleCount:PXIeRingOneCount) &&
            w.seek==done*Wave::blockBytes && w.resuming==(done!=0 || resumed) && w.validSeek();
        if (failed || quarantine || !geometry || !r.attempted || !r.wide || r.finished) {
            failed=true;
            r.finished=true;
            r.fail(link::Fault::context);
            return;
        }
        static_assert((Wave::bulkWindow && Wave::extent==(Wave::largeWindow==PXIeSweep8M ? PXIeEightBufferBytes:Wave::largeWindow ? PXIeLargeBufferBytes:PXIeBulkBufferBytes)) ||
                      (!Wave::bulkWindow && Wave::extent==PXIeWaveBufferBytes));
        capacity=Wave::extent;
        width=pageCapacity ? Wave::limit:Wave::blockBytes;
        run(r,quarantine,create,transfer,[&](){return w.ok();});
    }

    // One role and one fixed allocation size per Live REF lease. The
    // caller supplies a new link machine with no addresses on each use.
    // This path cannot be called on a Buffer page or a rolling stream.
    template<class Create,class Submit,class Verify>
    bool reference(link::Result &r,Backend *&quarantine,Create create,Submit submit,Verify verify) {
        static_assert(refBytes);
        if (failed || quarantine || resumed || turnLimit || r.finished || bool(owner)!=bool(done) ||
            (done && capacity!=refBytes) || done>=2u*PXIeLiveRefBatchLimit) {
            failed=true;
            r.finished=true;
            r.fail(link::Fault::context);
            return false;
        }
        capacity=refBytes;
        run(r,quarantine,create,submit,[&](){
            return r.finished && r.attempted && r.wide && r.prepared==3 && r.completed==3 &&
                (r.flags&link::restored) && verify();
        });
        return !failed;
    }
    void endLease() {
        static_assert(refBytes);
        if (owner) delete owner;
        owner=nullptr;
        done=0;
        for (auto &p:cpu) p=0;
    }
private:
    template<class Create,class Submit,class Verify>
    void run(link::Result &r,Backend *&quarantine,Create &create,Submit &transfer,Verify verify) {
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
        } else if (window.invalid || window.acquired!=3 || window.prepared!=3 || !verify()) {
            failed=true;
            r.fail(link::Fault::context);
        } else {
            ++done;
        }
    }
};
// Lives on the stack of one accepted Buffer page, inside the method lock.
// Access releases the PCI provider *after* the empty objects are destroyed.
// Each wave still gets a complete link test, with new DMA addresses and
// an independently checked restore. No page can reuse a failed pool.
template<class Access,unsigned capacity>
class CompletedPage {
    using Backend=typename Access::Backend;
    Access access;
    WindowObjects<Backend,capacity> objects;
    bool failed=false;
public:
    template<class... Args>
    explicit CompletedPage(Args... args):access(args...) {}
    CompletedPage(const CompletedPage &)=delete;
    CompletedPage &operator=(const CompletedPage &)=delete;

    template<class Wave>
    bool read(Wave &wave) {
        auto &result=wave.bus;
        if (failed || access.retained() || !access.available() || !wave.begin()) {
            failed=true;
            return false;
        }
        if (!access.identify(result)) {
            result.finished=true;
            result.fail(link::Fault::context);
        } else {
            objects.read(wave,access.retained(),[&](){return access.create();},
                         [&](auto &window){access.transfer(wave,window);});
        }
        if (!wave.ok() || access.retained() || !access.available()) failed=true;
        return !failed;
    }
};
} // namespace topaz::dma
