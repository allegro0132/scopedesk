#include <DriverKit/IOLib.h>
#include <DriverKit/IOUserServer.h>
#include <DriverKit/OSBoolean.h>
#include <DriverKit/OSString.h>
#include <DriverKit/OSNumber.h>
#include <DriverKit/OSData.h>
#include <PCIDriverKit/IOPCIFamilyDefinitions.h>
#include "PXIeClient.h"
#include "ProbeState.hpp"
#include "Topaz/TopazLoader.hpp"
#include "../Shared/Headers/TopazAPI.h"
#include "../Shared/Headers/ModuleRoute.h"
#ifdef PXIE_SURVEY
#include "Topaz/TopazSurvey.hpp"
#ifdef PXIE_TOMIC
#include "Tomic/TomicStart.hpp"
#if defined(PXIE_DMA_MAP)
#include "DMA/DriverKitDMA.hpp"
#if defined(PXIE_DMA_STAMP)
#include "Tomic/TomicJointBurstSession.hpp"
#include "DMA/DMAWindowObjects.hpp"
#include "DMA/RollingCapture.hpp"
#include "Tomic/TomicContinuous.hpp"
#ifdef PXIE_FLEET
#include "Tomic/TomicClockInput.hpp"
#include "Tomic/TomicTemperature.hpp"
#include "Tomic/TomicTone.hpp"
#include "Tomic/TomicCoreMap.hpp"
#include "Tomic/TomicPanelOutput.hpp"
#include "Tomic/TomicRelock.hpp"
#include "Tomic/TomicOneChannel.hpp"
#include "Tomic/TomicBufferTrace.hpp"
#include "Tomic/TomicMultiRecord.hpp"
#endif
constexpr uint64_t clientAPI = PXIeStampAPI;
#elif defined(PXIE_DMA_WIDE)
constexpr uint64_t clientAPI = PXIeWideAPI;
#elif defined(PXIE_DMA_LINK)
constexpr uint64_t clientAPI = PXIeLinkAPI;
#else
constexpr uint64_t clientAPI = PXIeMapAPI;
#endif
#elif defined(PXIE_RESPONSE)
constexpr uint64_t clientAPI = PXIeResponseAPI;
#elif defined(PXIE_FIFO)
constexpr uint64_t clientAPI = PXIeFifoAPI;
#else
constexpr uint64_t clientAPI = PXIeTomicAPI;
#endif
#else
constexpr uint64_t clientAPI = PXIeSurveyAPI;
#endif
#else
constexpr uint64_t clientAPI = PXIeTopazAPI;
#endif

// This section is included only in a private, opt-in development build. Its
// exact bytes are verified before linking and before code signing.
extern const uint8_t imageStart[] asm("section$start$__TEXT$__pxiecfg");
extern const uint8_t imageEnd[] asm("section$end$__TEXT$__pxiecfg");

struct PXIeClient_IVars {
    PXIeProbe *probe = nullptr;
    uint32_t reserved = 0;
#ifdef PXIE_DMA_STAMP
    IOBufferMemoryDescriptor *ticketMemory=nullptr;
    IOBufferMemoryDescriptor *launchMemory=nullptr;
    PXIeBarrier *launchControl=nullptr;
    bool gateMapping=false;
    topaz::cross::Barrier barrier{};
    IOBufferMemoryDescriptor *feedMemory=nullptr;
    topaz::preview::Feed feed{};
    IOBufferMemoryDescriptor *ringMemory=nullptr, *controlMemory=nullptr;
    topaz::stream::Producer ring{};
    IOBufferMemoryDescriptor *depthMemory=nullptr;
    topaz::depth::Cursor depth{};
    IOBufferMemoryDescriptor *fullMemory=nullptr;
#ifdef PXIE_FLEET
    topaz::tone::Burst *toneBurst=nullptr;
    uint32_t shortToneRound=0;
    IOBufferMemoryDescriptor *refMemory=nullptr;
    topaz::analog::liveRef::Page *refPage=nullptr;
    topaz::analog::fullRate::BufferTrace *bufferTrace=nullptr;
    PXIeLiveRefControl *refStop=nullptr;
    IOBufferMemoryDescriptor *recordMemory=nullptr;
    uint8_t *recordRing=nullptr;
#endif
    topaz::analog::fullRate::Page *fullPage=nullptr;
    topaz::analog::fullRate::PairPage *pairPage=nullptr;
    topaz::analog::fullRate::Controller *full=nullptr;
    topaz::analog::passive::Controller *receiver=nullptr;
    topaz::analog::passive::InputController<1> *single=nullptr;
    topaz::analog::passive::InputController<4> *four=nullptr;
    topaz::analog::passive::InputController<8> *eight=nullptr;
    topaz::analog::passive::InputController<16> *sixteen=nullptr;
    topaz::analog::passive::LocalController *baseline=nullptr;
    topaz::analog::passive::BufferController *buffer=nullptr;
    topaz::analog::passive::BufferedSlots<4> *buffer4=nullptr;
    topaz::analog::passive::BufferedSlots<8> *buffer8=nullptr;
    topaz::analog::passive::BufferedSlots<16> *buffer16=nullptr;
    topaz::analog::passive::LocalSlots<4> *local4=nullptr;
    topaz::analog::passive::BurstController *burst=nullptr;
    topaz::analog::passive::TrainController<8> *burst8=nullptr;
    topaz::analog::passive::TrainController<16> *burst16=nullptr;
    topaz::analog::passive::LocalSlots<8> *local8=nullptr;
    topaz::analog::passive::LocalSlots<16> *local16=nullptr;
    IOBufferMemoryDescriptor *jointMemory=nullptr;
    PXIeBarrier *jointControl=nullptr;
    topaz::analog::coupled::Controller *joint=nullptr;
    topaz::analog::jointBurst::Controller *jointBurst=nullptr;
    topaz::analog::jointBurst::TrainController<8> *jointEight=nullptr;
    topaz::analog::jointBurst::TrainController<16> *jointSixteen=nullptr;
    topaz::analog::coupled::FourController *jointFour=nullptr;
    topaz::analog::coupled::EightInputController *jointInputEight=nullptr;
    topaz::analog::coupled::SixteenInputController *jointInputSixteen=nullptr;
#endif
};

kern_return_t IMPL(PXIeProbe, NewUserClient)
{
    if (!userClient || type != 0) return kIOReturnUnsupported;
    *userClient = nullptr;
    if (!__atomic_load_n(&ivars->online, __ATOMIC_ACQUIRE)) return kIOReturnNotReady;
    IOService *connection = nullptr;
    auto status = Create(this, "PXIeClientProperties", &connection);
    if (status != kIOReturnSuccess) return status;
    *userClient = OSDynamicCast(PXIeClient, connection);
    if (*userClient) return kIOReturnSuccess;
    if (connection) connection->release();
    return kIOReturnUnsupported;
}

bool PXIeClient::init()
{
    if (!super::init()) return false;
    ivars = new PXIeClient_IVars{};
    return ivars != nullptr;
}

void PXIeClient::free()
{
    if (ivars) {

#ifdef PXIE_DMA_STAMP
        if (ivars->ticketMemory) ivars->ticketMemory->release();
        if (ivars->launchMemory) ivars->launchMemory->release();
        if (ivars->feedMemory) ivars->feedMemory->release();
        if (ivars->ringMemory) ivars->ringMemory->release();
        if (ivars->controlMemory) ivars->controlMemory->release();
        if (ivars->depthMemory) ivars->depthMemory->release();
        if (ivars->fullMemory) ivars->fullMemory->release();
#ifdef PXIE_FLEET
        delete ivars->toneBurst;
        if (ivars->refMemory) ivars->refMemory->release();
        if (ivars->recordMemory) ivars->recordMemory->release();
#endif
        delete ivars->full;
        delete ivars->receiver;
        delete ivars->single;
        delete ivars->four;
        delete ivars->eight;
        delete ivars->sixteen;
        delete ivars->baseline;
        delete ivars->buffer;
        delete ivars->buffer4;
        delete ivars->buffer8;
        delete ivars->buffer16;
        delete ivars->local4;
        delete ivars->burst;
        delete ivars->burst8;
        delete ivars->burst16;
        delete ivars->local8;
        delete ivars->local16;
        if (ivars->jointMemory) ivars->jointMemory->release();
        delete ivars->joint;
        delete ivars->jointBurst;
        delete ivars->jointEight;
        delete ivars->jointSixteen;
        delete ivars->jointFour;
        delete ivars->jointInputEight;
        delete ivars->jointInputSixteen;
#endif
        if (auto probe = ivars->probe) {
            auto &clients = probe->ivars->clients;
            if (ivars->reserved) __atomic_store_n(&clients, 0u, __ATOMIC_RELEASE);
            else __atomic_fetch_sub(&clients, 1u, __ATOMIC_ACQ_REL);
            probe->release();
        }
        delete ivars;
    }
    super::free();
}

kern_return_t IMPL(PXIeClient, Start)
{
    auto probe = OSDynamicCast(PXIeProbe, provider);
    if (!probe) return kIOReturnUnsupported;
    auto &clients = probe->ivars->clients;
    uint32_t count = __atomic_load_n(&clients, __ATOMIC_ACQUIRE);
    if (count >= UINT32_MAX - 1 || !__atomic_load_n(&probe->ivars->online, __ATOMIC_ACQUIRE) ||
        !__atomic_compare_exchange_n(&clients, &count, count+1, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
        return kIOReturnBusy;
    auto status = Start(provider, SUPERDISPATCH);
    if (status != kIOReturnSuccess) __atomic_fetch_sub(&clients, 1u, __ATOMIC_ACQ_REL);
    if (status == kIOReturnSuccess) {
        probe->retain();
        ivars->probe = probe;
    }
    return status;
}

static bool entitled(PXIeClient *client)
{
    OSDictionary *rights = nullptr;
    const auto status = client->CopyClientEntitlements(&rights);
    if (status != kIOReturnSuccess || !rights) {
        if (rights) rights->release();
        return false;
    }
    auto team = OSDynamicCast(OSString, rights->getObject("com.apple.developer.team-identifier"));
#ifdef PXIE_IPAD
    // iPadOS uses a different App ID key and grants the host permission to
    // talk to drivers, never permission to install macOS system extensions.
    auto app = OSDynamicCast(OSString, rights->getObject("application-identifier"));
    const bool allowed = team && app && team->isEqualTo(PXIE_TEAM) && app->isEqualTo(PXIE_HOST_APP)
        && rights->getObject("com.apple.developer.driverkit.communicates-with-drivers") == kOSBooleanTrue;
#else
    auto app = OSDynamicCast(OSString, rights->getObject("com.apple.application-identifier"));
    const bool allowed = team && app && team->isEqualTo(PXIE_TEAM) && app->isEqualTo(PXIE_HOST_APP)
        && rights->getObject("com.apple.developer.system-extension.install") == kOSBooleanTrue;
#endif
    rights->release();
    return allowed;
}

namespace {
struct Port {
    IOPCIDevice *pci;
    uint8_t bar;
    mach_timebase_info_data_t scale;
    uint32_t source=PXIeClockControl;
    uint32_t converter=PXIeADCMode;
    uint32_t clockControl() const {return source;}
    uint32_t converterMode() const {return converter;}

    uint64_t nowUS() const {
        const uint64_t t = mach_continuous_time();
        return (t / scale.denom * scale.numer + t % scale.denom * scale.numer / scale.denom) / 1000;
    }
    void pause() const { IODelay(10); }
#ifdef PXIE_TOMIC
    void delayUS(uint32_t us) const {
        const auto begin = nowUS();
        if (us >= 1000) IOSleep(us / 1000);
        const auto elapsed = nowUS() - begin;
        if (elapsed < us) IODelay(us - elapsed + 1);
    }
#endif
    uint32_t read(topaz::Register reg) const {
        uint32_t result = 0xffffffff;
        pci->MemoryRead32(bar, static_cast<uint32_t>(reg), &result);
        return result;
    }
    void write(topaz::Register reg, uint32_t value) const {
        pci->MemoryWrite32(bar, static_cast<uint32_t>(reg), value);
    }
};

bool validTarget(IOPCIDevice *pci, uint8_t &bar, const PXIeProbe_IVars *state)
{
    uint64_t id = 0, size = 0, pcie = 0;
    uint8_t type = 0xff, bus = 0, device = 0, function = 0;
    uint32_t primary = 0, sub = 0, revision = 0;
    uint16_t link = 0;
    if (!state || !pci || pci != state->pci || pci->GetRegistryEntryID(&id) != kIOReturnSuccess ||
        pci->GetBusDeviceFunction(&bus, &device, &function) != kIOReturnSuccess ||
        !state->attachment.matches(devices, id, (uint32_t(bus) << 8) | (uint32_t(device) << 3) | function) ||
        pci->GetBARInfo(kPCIMemoryRangeBAR0, &bar, &size, &type) != kIOReturnSuccess ||
        size != 0x40000 || type != kPCIBARTypeM32 ||
        pci->FindPCICapability(kIOPCICapabilityIDPCIExpress, 0, &pcie) != kIOReturnSuccess ||
        pcie < 0x40 || pcie > 0xec || (pcie & 3)) return false;
    pci->ConfigurationRead32(kIOPCIConfigurationOffsetVendorID, &primary);
    pci->ConfigurationRead32(kIOPCIConfigurationOffsetSubSystemVendorID, &sub);
    pci->ConfigurationRead32(kIOPCIConfigurationOffsetRevisionID, &revision);
    pci->ConfigurationRead16(pcie + 0x12, &link);
    return primary == 0xc4c41093 && sub == pxie::twoChannel && revision == 0x11800000 &&
           (link & 0xbff) == 0x41;
}

void publish(PXIeProbe *probe, const topaz::Report &r)
{
    using F = pxie::FPGAProbe;
    const F verdict = r.ok() ? (r.finalStatus & 0x20 ? F::matched : F::doneClear) :
        (r.failure == topaz::Failure::wrongSignature ? F::wrongSignature : F::unreadable);
    OSDictionary *fields = OSDictionary::withCapacity(17);
    if (!fields) return;
    if (put(fields, "PXIeTopazStage", uint32_t(r.stage)) &&
        put(fields, "PXIeTopazFailure", uint32_t(r.failure)) &&
        put(fields, "PXIeTopazWords", r.words) &&
        put(fields, "PXIeTopazDrains", r.drains) &&
        put(fields, "PXIeTopazDoneStatus", r.status) &&
        put(fields, "PXIeTopazFinalStatus", r.finalStatus) &&
        put(fields, "PXIeTopazSignature", r.signature) &&
        put(fields, "PXIeConfigStatus", r.ok() ? r.finalStatus : r.status) &&
        put(fields, "PXIeFPGASignature", verdict == F::doneClear ? 0 : r.signature) &&
        put(fields, "PXIeFPGAProbe", uint32_t(verdict)) &&
        put(fields, "PXIeInfo14", r.info14) && put(fields, "PXIeInfo18", r.info18) &&
        put(fields, "PXIeTopazRestored", r.restored) &&
        (r.restored || r.failure == topaz::Failure::busy ||
         r.failure == topaz::Failure::wrongCard || r.failure == topaz::Failure::image ||
         put(fields, "PXIeIDStatus", uint32_t(pxie::IDStatus::restoreFailed)))) {
        probe->SetProperties(fields);
    }
    fields->release();
}

void publishCheck(PXIeProbe *probe, const topaz::Check &r, uint32_t sequence)
{
    auto fields = OSDictionary::withCapacity(6);
    if (!fields) return;
    if (put(fields, "PXIeConfigStatus", r.status) &&
        put(fields, "PXIeFPGASignature", r.signature) &&
        put(fields, "PXIeFPGAProbe", uint32_t(r.verdict)) &&
        put(fields, "PXIeRecheck", sequence) &&
        put(fields, "PXIeRecheckRestored", r.restored) &&
        (r.restored || put(fields, "PXIeIDStatus", uint32_t(pxie::IDStatus::restoreFailed))))
        probe->SetProperties(fields);
    fields->release();
}
#ifdef PXIE_SURVEY
void publishSurvey(PXIeProbe *probe, const topaz::inventory::Survey &r)
{
    auto fields = OSDictionary::withCapacity(21);
    if (!fields) return;
    const bool restored = r.restoredSPI && r.restoredPCI;
    bool ok = put(fields, "PXIeSurveyFailure", uint32_t(r.error)) &&
        put(fields, "PXIeTableFailure", uint32_t(r.caps.error)) &&
        put(fields, "PXIeSurveyRestored", restored) &&
        put(fields, "PXIeTableReads", r.caps.reads) &&
        put(fields, "PXIeTableNodes", r.caps.nodes) &&
        (restored || put(fields, "PXIeIDStatus", uint32_t(pxie::IDStatus::restoreFailed)));
    if (r.succeeded()) {
        const auto &table = r.caps.table;
        ok = ok && put(fields, "PXIeTableCRC", table.crc) &&
             put(fields, "PXIeFPGAOptions", r.options) && put(fields, "PXIeADCStatus", r.adc) &&
             put(fields, "PXIeClockStatus", r.clock) && put(fields, "PXIePLLStatus", r.pll);
        auto field = [&](uint16_t id, const char *key) {
            uint16_t v;
            return !table.get(id, v) || put(fields, key, v);
        };
        ok = ok && field(1, "PXIeTableRevision") && field(0x100, "PXIeHardwareWord") &&
            field(0x101, "PXIeOldestHW") && field(0x105, "PXIeBankTypes") &&
            field(0x106, "PXIeBank0MiB") && field(0x107, "PXIeBank1MiB");
    }
    if (ok) probe->SetProperties(fields);
    fields->release();
}
#endif
#ifdef PXIE_TOMIC
#ifdef PXIE_FIFO
#ifdef PXIE_RESPONSE
void publishResponse(PXIeProbe *probe, const topaz::response::Report &r) {
    auto fields = OSDictionary::withCapacity(10);
    if (!fields) return;
    if (put(fields,"PXIeResponseFailure",uint32_t(r.error)) &&
        put(fields,"PXIeResponseRestored",r.restored) && put(fields,"PXIeResponseCenter",r.atMiddle) &&
        put(fields,"PXIeResponseFrame",r.frame) && put(fields,"PXIeResponseCount",r.valid) &&
        put(fields,"PXIeResponseWrites",r.writes) && put(fields,"PXIeResponseReady",r.ok()) &&
        (r.restored || r.error == topaz::response::Error::busy ||
            put(fields,"PXIeIDStatus",uint32_t(pxie::IDStatus::restoreFailed))))
        probe->SetProperties(fields);
    fields->release();
}
#endif
void publishFifo(PXIeProbe *probe, const topaz::fifo::Record &r) {
    auto fields = OSDictionary::withCapacity(8);
    if (!fields) return;
    const bool normal = r.source == topaz::fifo::Source::normal;
    const bool ok = put(fields, normal ? "PXIePreviewFailure" : "PXIePatternFailure", uint32_t(r.error)) &&
        put(fields, normal ? "PXIePreviewRestored" : "PXIePatternRestored",
            r.pciRestored && r.restored && r.released) &&
        put(fields, normal ? "PXIePreviewCount" : "PXIePatternCount", r.samples) &&
        (!normal || (put(fields, "PXIePreviewSequence", r.sequence) &&
                     put(fields, "PXIePreviewPulsed", r.pulsed))) &&
        put(fields, normal ? "PXIePreviewReady" : "PXIePatternMatched", normal ? r.ok() : r.matchesPattern()) &&
        (r.pciRestored || r.error == topaz::fifo::Error::busy ||
            put(fields, "PXIeIDStatus", uint32_t(pxie::IDStatus::restoreFailed)));
    if (ok) probe->SetProperties(fields);
    fields->release();
}
#endif
void publishTomic(PXIeProbe *probe, topaz::tomic::Step step, const topaz::tomic::Report &r)
{
    auto fields = OSDictionary::withCapacity(16);
    if (!fields) return;
    const bool align = step == topaz::tomic::Step::align;
    bool ok = put(fields, align ? "PXIeAlignStage" : "PXIeStartStage", uint32_t(r.stage)) &&
              put(fields, align ? "PXIeAlignFailure" : "PXIeStartFailure", uint32_t(r.error)) &&
              put(fields, align ? "PXIeAlignRestored" : "PXIeStartRestored", r.restored) &&
              put(fields, align ? "PXIeAlignWrites" : "PXIeStartWrites", r.writes) &&
              put(fields, align ? "PXIeAlignFrames" : "PXIeStartFrames", r.frames) &&
              put(fields, align ? "PXIeAlignMemory" : "PXIeStartMemory", r.memory) &&
              put(fields, align ? "PXIeAlignADC" : "PXIeStartADC", r.adc) &&
              put(fields, align ? "PXIeAlignClock" : "PXIeStartClock", r.clock) &&
              put(fields, align ? "PXIeAlignPLL" : "PXIeStartPLL", r.pll) &&
              put(fields, align ? "PXIeAlignFirst" : "PXIeStartFirst", r.asserted) &&
              put(fields, align ? "PXIeAlignSecond" : "PXIeStartSecond", r.released) &&
              put(fields, align ? "PXIeADCIdentifier" : "PXIeStartControl", align ? r.id : r.control) &&
              put(fields, align ? "PXIeAlignCycles" : "PXIeStartRouting", align ? r.cycles : r.routing);
    if (ok && (r.restored || r.error == topaz::tomic::Failure::busy ||
               put(fields, "PXIeIDStatus", uint32_t(pxie::IDStatus::restoreFailed))))
        probe->SetProperties(fields);
    fields->release();
}
#endif
} // namespace

// CPU-only mappings. A connection owns one recording path. Paired
// records use the immutable full-rate page and two private CPU tickets.
// No writable page supplies a DMA command or register value.
#ifdef PXIE_DMA_STAMP
// No address, stride, length or number of triggers comes from the caller.
// Derive both slots before opening the first data view and before each batch.
static bool depthPlans(PXIeProbe_IVars *s,topaz::depth::Plan (&plan)[2],bool completed=false) {
    using namespace topaz;
    uint32_t seek[2]{}, rounds=0;
    if (!s->pci || !s->verified || !s->loadedHere || !s->compatible || !s->started ||
        !s->aligned || !s->pattern.matchesPattern() || s->checked<2 || s->checked>3 ||
        s->previews.next!=1 || s->response.attempted || s->quarantine ||
        !s->stamp.ok() || !s->link.ok() || !s->link.wide || !dma::link::acceptable(s->mapping) ||
        !devices.a.enabled || !devices.b.enabled ||
        (!s->attachment.isA() && !s->attachment.isB()) ||
        s->stream || (!completed && s->recordings.attempted) || s->listen.attempted || s->active[0].control.attempted ||
        !record::beforeStream(s->shots,rounds) || rounds || s->depth.failed ||
        (completed && (s->depth.closed!=PXIeRecordSegments || s->depth.open ||
                       s->cross.control.afterRaw || s->cross.control.afterRecords!=PXIeRecordSegments)) ||
        !cross::waveformPositions(s->cross,s->crossEvents,s->attachment.isA(),seek)) return false;
    cross::Index events{};
    if (!events.parse(s->crossEvents.events,s->crossEvents.changed)) return false;
    for (unsigned i=0;i<2;++i) {
        const auto &w=s->crossWave[i];
        if (!plan[i].derive(events.slots[i]) || w.slot!=i || w.seek!=seek[i] ||
            plan[i].anchor!=seek[i] || !w.qualified()) return false;
    }
    return true;
}

// Only a fully read and committed passive capture or a certified
// timeout may surrender the service. An open map is not a receipt.
static bool inputHandoff(const PXIeProbe_IVars *s) {
    const auto &l=s->inputLease;
    return l.closed() && !l.internal && !l.stimulus && l.receipt[1]==s->attachment.entry &&
        s->sealedInput.fromBuffer && s->sealedInput.matches(s->sealedInput.raw,s->sealedInput.records) &&
        s->verified && s->compatible && !s->quarantine && !s->jointSession &&
        s->fullPhase==topaz::analog::fullRate::Phase::fresh && s->analog && s->analog->ok() &&
        s->analog->profile.key()==PXIeRollingFront;
}

// Derive the predecessor entirely from this device's journal. The scalar
// sequence from the signed host can only veto a stale selection.
static bool streamOrigin(PXIeProbe_IVars *s,bool ring,uint32_t &prior,uint32_t &source,bool allowPassive=false) {
    source=0;
    if (!topaz::record::beforeStream(s->shots,prior) || s->depth.failed || s->depth.open)
        return false;
    if (s->trim) {
        bool passive=false;
#ifdef PXIE_FLEET
        passive=allowPassive && !s->analog && s->inputLease.fresh() && s->attachment.entry;
#endif
        if (!ring || prior || s->cross.attempted || s->depth.closed || (!s->inputLease.fresh() && !inputHandoff(s)) ||
            s->edge || s->edgeRecords || s->jointSession || s->sense || s->tick || s->comparator || s->jointGate ||
            !s->trim->ok() || (!passive && (!s->analog || !s->analog->ok())) ||
            !s->calibration || !s->calibration->ok()) return false;
        source=PXIeRingAfterFront;
        return s->recordings.accepts(source);
    }
    if (!ring) return !s->cross.attempted && !s->depth.closed;
    if (s->cross.attempted) {
        topaz::depth::Plan plans[2]{};
        if (prior || !depthPlans(s,plans,true)) return false;
        source=PXIeRingAfterDepth;
        prior=1;
    } else {
        if (s->depth.closed || prior>PXIeShotCount) return false;
        source=prior;
    }
    return s->recordings.accepts(source);
}
#endif


// A full-rate trial owns both slots through commit. Evaluate the gate only
// after taking the card lock, including for calls from another connection.
struct MethodLock {
    topaz::Lock held;
    bool flag;
    MethodLock(PXIeProbe_IVars *s,uint64_t selector):held(s->busy),flag(held.flag!=nullptr) {
#ifdef PXIE_DMA_STAMP
        if (flag) flag=topaz::analog::fullRate::permits(s->fullPhase,selector,s->jointSession,s->jointSteps,s->jointFixed,
                                         s->jointSeries.admitsCommitted(selector) ||
                                         (selector==PXIeClockAlign && s->oscillator.allows(s->jointSeries))) &&
                       topaz::tomic::permitsTrim(s->trim,selector) &&
                       topaz::analog::sense::permits(s->sense,selector) &&
                       topaz::tick::permits(s->tick,selector) &&
                       topaz::launch::permits(s->launch,selector) &&
                       topaz::analog::comparator::permits(s->comparator,selector) &&
                       topaz::analog::jointgate::permits(s->jointGate,selector) &&
                       (s->inputLease.permits(selector) ||
                        (PXIeRollingDivisor(selector) && inputHandoff(s)));
#ifdef PXIE_FLEET
        if (flag) flag=s->liveRef.permits(selector,!s->analog && !s->livePhase.active() && !s->livePhase.pending) &&
            !(s->livePhase.active() && (selector==PXIeClockInput || PXIeRollingDivisor(selector)));
#endif
#else
        (void)selector;
#endif
    }
};

#ifdef PXIE_DMA_STAMP
namespace fast=topaz::analog::fullRate;
namespace coupled=topaz::analog::coupled;
namespace jointBurst=topaz::analog::jointBurst;

// The normal stream checks have already verified trim, clock, service
// identity and the two read-only sources. Only paired selectors may
// issue a single backplane pulse. PFI requires a separate control request.
template<unsigned divider>
kern_return_t rollingRequest(PXIeProbe *probe,PXIeClient_IVars *client,Port &port,
                             uint32_t method,uint64_t request,uint64_t *out) {
    namespace stream=topaz::stream;
    namespace link=topaz::dma::link;
    using Pair=stream::RollingPair<divider>;
    using Backend=topaz::dma::MapBackend;
    using Pool=topaz::dma::WindowObjects<Backend>;
    auto state=probe->ivars;
    auto &book=state->recordings;
    auto pci=state->pci;
    stream::Front<IOPCIDevice,Port> front(pci,port.bar,port,&state->online);
    if (!client->ringMemory || !client->controlMemory || client->launchMemory ||
        !(state->analog ? front.resolve(state->calibration,state->analog) :
                          front.resolvePassive(state->calibration)) || front.key()!=PXIeRollingFront ||
        method<PXIeRolling4 || PXIeRollingDivisor(method)!=divider) return kIOReturnNotReady;
    unsigned load=0;
#ifdef PXIE_FLEET
    if (!PXIeRollingPaired(method) && (request&0xffff0000u)) {
        load=(request>>16)&3u;
        if (!load || request!=(PXIeRollingRequest(uint16_t(request))|((0x5040ull+load)<<16)) ||
            !front.terminateLive(state->calibration,load)) return kIOReturnBadArgument;
        request=PXIeRollingRequest(uint16_t(request));
    }
#endif
    uint32_t role=0;
    if (PXIeRollingPaired(method)) {
        bool first=state->attachment.isA();
#ifdef PXIE_FLEET
        if ((request>>48)==0x464c) {
            const auto source=uint8_t(request>>32);
            const auto members=uint16_t(request>>16);
            const auto round=uint16_t(request);
            if (members>devices.count || !devices.contains(source) ||
                request!=PXIeFleetRollingRequest(round,state->attachment.port,source,members))
                return kIOReturnBadArgument;
            first=state->attachment.port==source;
            request=PXIeRollingPairRequest(round);
        } else if (!devices.a.enabled || !devices.b.enabled || first==state->attachment.isB()) {
            return kIOReturnNotPermitted;
        }
#else
        if (first==state->attachment.isB()) return kIOReturnNotPermitted;
#endif
        if (!state->trim || !state->trim->ok() ||
            state->edge || state->edgeRecords || state->jointSession || state->cross.attempted ||
            state->sense || state->tick) return kIOReturnNotPermitted;
        role=first ? PXIeLaunchSource:PXIeLaunchListener;
    }
    auto pair=new Pair{};
    if (!pair) return kIOReturnNoMemory;
    stream::RollingState session(client->ring,state->attachment.entry,method,book,role);
    session.loadMask=load;
    if (!session.begin(book,request)) {delete pair;return kIOReturnNotReady;}
    auto &r=session.result;
    if (inputHandoff(state)) r.handoff=state->sealedInput;
#ifdef PXIE_FLEET
    if (state->liveRef.pending) {
        const auto &stopped=state->liveRef.stopped;
        r.handoff={stopped.raw,stopped.records,true,false,false,stopped.partialPair()};
    }
#endif
    const auto status=pci->Open(probe);
    if (status!=kIOReturnSuccess) {
        r.begin();
        r.code=uint32_t(status);
        r.fail(topaz::record::Error::context);
        r.finished=true;
    } else {
        const bool valid=validTarget(pci,port.bar,state);
        front.c.bar=port.bar;
        stream::RollingRun<IOPCIDevice,Port,divider> run(pci,port.bar,port,&state->online,session,front);
        Pool *objects=nullptr;
        auto fetch=[&](auto &w) {
            if (!w.streamBlock) {
                if (objects && objects->closed()!=PXIeRollingLapSize(method)) {
                    w.bus.finished=true;
                    w.bus.fail(link::Fault::context);
                    return;
                }
                delete objects;
                objects=new Pool(w.resuming,Pair::limit);
            }
            if (!objects) {
                w.bus.finished=true;
                w.bus.fail(link::Fault::allocation);
                return;
            }
            objects->read(w,state->quarantine,[&](){return new Backend(pci,&state->online);},
                [&](auto &window) {
                    link::Test test(pci,port.bar,port,window,w.bus,&w);
                    test.run(!state->quarantine && window.online());
                });
        };
        run.run(valid,*pair,fetch);
        delete objects;
        pci->Close(probe);
    }
    // The outer record's last read (often the normal high-Z status)
    // cannot diagnose a rejected DMA window. Preserve the failed link's
    // first phase and counters before its two-slot staging area is freed.
    // Only 0x21030 status reads are included. No DMA address or sample.
    const bool rejectedWindow=session.step==stream::Step::data && !session.accepted;
    topaz::dma::link::Result failedLink{};
    uint32_t seekFirst=0, seekSecond=0, seekFinal=0, seekPolls=0, seekFlags=0, seekPrior=0;
    if (rejectedWindow) {
        const auto &wave=pair->items[session.q.next&1].wave;
        failedLink=wave.bus;
        seekFirst=wave.firstSeek;
        seekSecond=wave.controller;
        seekFinal=wave.finalController;
        seekPolls=wave.seekPolls;
        seekFlags=wave.flags;
        seekPrior=wave.discardedSeek;
    }
    delete pair;
    bool published=false;
    if (auto fields=OSDictionary::withCapacity(56)) {
        const auto &p=front.profile;
        if (put(fields,"PXIeRollingMethod",method) &&
            put(fields,"PXIeRollingRound",book.attempted) &&
            put(fields,"PXIeRollingFrames",session.q.next) &&
            put(fields,"PXIeRollingRaw",session.raw) &&
            put(fields,"PXIeRollingStop",session.stop) &&
            put(fields,"PXIeRollingPrevious",session.previous) &&
            put(fields,"PXIeRollingBytes",session.last.end) &&
            put(fields,"PXIeRollingHighWater",session.q.highWater) &&
            put(fields,"PXIeRollingPaceGapUS",session.paceGapUS) &&
            put(fields,"PXIeRollingPacePending",session.pacePending) &&
            put(fields,"PXIeRollingRestored",(r.flags&topaz::record::restored)!=0) &&
            put(fields,"PXIeRollingRetained",state->quarantine!=nullptr) &&
            put(fields,"PXIeRollingStage",uint32_t(session.step)) &&
            put(fields,"PXIeRollingIssue",uint32_t(session.issue)) &&
            put(fields,"PXIeRollingLinkKnown",rejectedWindow) &&
            put(fields,"PXIeRollingLinkFault",uint32_t(failedLink.fault)) &&
            put(fields,"PXIeRollingLinkPhase",uint32_t(failedLink.failedAt)) &&
            put(fields,"PXIeRollingLinkFlags",failedLink.flags) &&
            put(fields,"PXIeRollingLinkAt",failedLink.errorAt) &&
            put(fields,"PXIeRollingLinkElapsed",failedLink.elapsed) &&
            put(fields,"PXIeRollingLinkMasterUS",failedLink.masterUS) &&
            put(fields,"PXIeRollingLinkPrepared",failedLink.prepared) &&
            put(fields,"PXIeRollingLinkCompleted",failedLink.completed) &&
            put(fields,"PXIeRollingLinkSnapshot",failedLink.snapshotIssues) &&
            put(fields,"PXIeRollingLinkFetch",failedLink.fetchPolls) &&
            put(fields,"PXIeRollingLinkEvidence",failedLink.evidence) &&
            put(fields,"PXIeRollingSeekWaits",session.seekWaits) &&
            put(fields,"PXIeRollingSeekConfirmWaits",session.confirmWaits) &&
            put(fields,"PXIeRollingSeekLastFrame",session.lastConfirmFrame) &&
            put(fields,"PXIeRollingSeekDiscarded",session.lastDiscarded) &&
            put(fields,"PXIeRollingSeekAccepted1",session.lastFirst) &&
            put(fields,"PXIeRollingSeekAccepted2",session.lastSecond) &&
            put(fields,"PXIeRollingSeekFirst",seekFirst) &&
            put(fields,"PXIeRollingSeekCurrent",seekSecond) &&
            put(fields,"PXIeRollingSeekFinal",seekFinal) &&
            put(fields,"PXIeRollingSeekPolls",seekPolls) &&
            put(fields,"PXIeRollingSeekFlags",seekFlags) &&
            put(fields,"PXIeRollingSeekPrior",seekPrior) &&
            put(fields,"PXIeRollingSeekError",failedLink.errorAt==0x21030 ? failedLink.errorValue:0) &&
            put(fields,"PXIeRollingStartupRelatch",session.startupRelatch) &&
            put(fields,"PXIeRollingFailure",uint32_t(r.error)) &&
            put(fields,"PXIeRollingErrorAt",r.errorAt) &&
            put(fields,"PXIeRollingErrorValue",r.errorValue) &&
            put(fields,"PXIeRollingClock",r.clockSteps) &&
            put(fields,"PXIeRollingRatio",r.ratio) &&
            put(fields,"PXIeRollingFront",front.key()) &&
            put(fields,"PXIeRollingOffset0",p.bias[0][topaz::analog::center]) &&
            put(fields,"PXIeRollingOffset1",p.bias[1][topaz::analog::center]) &&
            put(fields,"PXIeRollingReturned",front.ok()) &&
            put(fields,"PXIeRollingReady",session.accepted) &&
            ((r.flags&topaz::record::restored) || put(fields,"PXIeIDStatus",uint32_t(pxie::IDStatus::restoreFailed))))
            published=probe->SetProperties(fields)==kIOReturnSuccess;
        fields->release();
    }
    session.finish(book,out,published && !state->quarantine);
    if (!session.accepted) state->verified=state->compatible=false;
    else if (r.handoff.fromBuffer) {
#ifdef PXIE_FLEET
        state->liveRef.pending=false;
#endif
        state->inputLease={};
        state->sealedInput={};
    }
    return kIOReturnSuccess;
}

// The host can request an ordinal, never a DMA coordinate. Only the three
// completed-record page paths below instantiate this connection, after
// their method lock and sequence check. Every physical read rechecks the
// card, opens a fresh DMA mapping, stops the engine and restores PCI.
class BufferConnection {
    PXIeProbe *probe;
    PXIeProbe_IVars *state;
    Port port;
    bool opened=false;
    bool borrowed=false;
public:
    using Backend=topaz::dma::MapBackend;
    explicit BufferConnection(PXIeProbe *p):probe(p),state(p->ivars),port{state->pci,0,{}} {}
    // All borrowed reads finish synchronously inside a single CLK IN
    // arm. The enclosing scope owns the existing provider open.
    BufferConnection(PXIeProbe *p,const Port &base):probe(p),state(p->ivars),port(base),borrowed(true) {}
    ~BufferConnection() {if (opened) port.pci->Close(probe);}
    BufferConnection(const BufferConnection &)=delete;
    BufferConnection &operator=(const BufferConnection &)=delete;
    Backend *&retained() const {return state->quarantine;}
    bool available() const {
        return __atomic_load_n(&state->online,__ATOMIC_ACQUIRE) && state->verified && state->compatible &&
               port.pci && state->pci==port.pci;
    }
    bool identify(topaz::dma::link::Result &result) {
        if (!opened && !borrowed) {
            if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
                return false;
            const auto status=port.pci->Open(probe);
            if (status!=kIOReturnSuccess) {result.code=uint32_t(status);return false;}
            opened=true;
        }
        return available() && validTarget(port.pci,port.bar,state);
    }
    Backend *create() const {return new Backend(port.pci,&state->online);}
    template<class Wave,class Window>
    void transfer(Wave &wave,Window &window) {
        topaz::dma::link::Test test(port.pci,port.bar,port,window,wave.bus,&wave);
        test.run(available() && !retained() && window.online());
    }
};
using BufferInput=topaz::dma::CompletedPage<BufferConnection,fast::Page::capacity>;

// The counter and analog trim paths both consume a fresh calibrated card.
static bool freshCalibrated(PXIeProbe_IVars *state) {
    auto pci=state->pci;
    uint32_t prior=0;
    if (state->trim || state->sense || state->tick || state->launch || state->comparator || state->jointGate || state->analog || state->edge || state->edgeRecords ||
        !state->calibration || !state->calibration->ok() || !moduleAllowed(state->attachment) ||
        !pci || !state->verified || !state->loadedHere || !state->compatible ||
        !state->started || !state->aligned || !state->pattern.matchesPattern() ||
        state->checked!=2 || state->previews.next!=1 || state->response.attempted ||
        state->quarantine || !topaz::dma::link::acceptable(state->mapping) ||
        !state->link.wide || !state->stamp.ok() || !state->link.ok() ||
        state->listen.attempted || state->cross.attempted || state->stream ||
        state->recordings.attempted || state->active[0].control.attempted ||
        !topaz::record::beforeStream(state->shots,prior) || prior ||
        !__atomic_load_n(&state->online,__ATOMIC_ACQUIRE)) return false;
    return state->fullPhase==fast::Phase::fresh && state->inputLease.fresh() &&
        !state->jointSession && state->depth.fresh();
}

static bool fullPrerequisites(PXIeProbe_IVars *s,bool local,bool receiverPath,bool allowRenew,
                              bool passiveProfile=false) {
    uint32_t prior=0;
    return (s->inputLease.fresh() || (local && s->inputLease.repeatable()) ||
            (allowRenew && s->inputLease.resumable())) &&
        (passiveProfile ? (!s->analog && receiverPath && !local && s->inputLease.fresh()) :
            (s->analog && s->analog->ok() && (local || receiverPath || !s->analog->profile.split()))) &&
        !s->edge && !s->edgeRecords && s->calibration && s->calibration->ok() &&
        ((local || (allowRenew && receiverPath)) ? moduleAllowed(s->attachment) :
            (devices.a.enabled && devices.b.enabled && (s->attachment.isA() || s->attachment.isB()))) &&
        s->pci && s->verified && s->loadedHere && s->compatible && s->started && s->aligned &&
        s->pattern.matchesPattern() && s->checked==2 && s->previews.next==1 && !s->response.attempted &&
        !s->quarantine && topaz::dma::link::acceptable(s->mapping) && s->link.wide && s->link.ok() &&
        s->stamp.ok() && !s->listen.attempted && !s->cross.attempted && !s->stream &&
        (!s->recordings.attempted || (allowRenew && s->recordings.rollingReady() &&
          (passiveProfile || s->analog->profile.key()==PXIeRollingFront))) && !s->active[0].control.attempted &&
        topaz::record::beforeStream(s->shots,prior) && !prior &&
        __atomic_load_n(&s->online,__ATOMIC_ACQUIRE);
}

static bool canArmFull(PXIeProbe_IVars *s,bool local=false,bool receiverPath=false,bool allowRenew=false,bool passiveProfile=false) {
    return !s->jointSession && s->jointSeries.fresh() && s->fullSeries.available(s->fullPhase) &&
           fullPrerequisites(s,local,receiverPath,allowRenew,passiveProfile);
}

#ifdef PXIE_FLEET
static bool publishClockInput(PXIeProbe *probe,const topaz::clockInput::Report &report,bool refused=false) {
    bool published=false;
    if (auto m=OSDictionary::withCapacity(38)) {
        published=put(m,"PXIeClockInputMode",uint32_t(report.q.mode())) &&
            put(m,"PXIeClockInputAlignment",report.backplaneADC.summary()) &&
            put(m,"PXIeClockInputAlignUS",report.backplaneADC.elapsed) &&
            put(m,"PXIeClockInputAlignStage",report.backplaneADC.stage) &&
            put(m,"PXIeClockInputAlignError",report.backplaneADC.error) &&
            put(m,"PXIeClockInputADCInitial",report.backplaneADC.initial) &&
            put(m,"PXIeClockInputADCWrites",report.backplaneADC.writes) &&
            put(m,"PXIeClockInputPatternWrites",report.backplaneADC.pattern) &&
            put(m,"PXIeClockInputTrimWrites",report.backplaneADC.trim) &&
            put(m,"PXIeClockInputHz",report.q.hz()) && put(m,"PXIeClockInputBefore",report.before) &&
            put(m,"PXIeClockInputAfter",report.after) && put(m,"PXIeClockInputFirst",report.first) &&
            put(m,"PXIeClockInputSecond",report.second) && put(m,"PXIeClockInputHigh",report.high) &&
            put(m,"PXIeClockInputLow",report.low) && put(m,"PXIeClockInputStatus",report.lock) &&
            put(m,"PXIeClockInputResult",uint32_t(report.result)) && put(m,"PXIeClockInputReady",report.good()) &&
            put(m,"PXIeClockInputRestored",report.clean()) && put(m,"PXIeClockInputWrites",report.writes) &&
            put(m,"PXIeClockInputElapsed",report.elapsed) && put(m,"PXIeClockInputFailure",uint32_t(report.fault)) &&
            put(m,"PXIeClockInputAt",report.at) && put(m,"PXIeClockInputLast",report.last) &&
            put(m,"PXIeClockInputArmFirst",report.armFirst) &&
            put(m,"PXIeClockInputArmSecond",report.armSecond) &&
            put(m,"PXIeClockInputArmLow",report.armLow) &&
            put(m,"PXIeClockInputArmHigh",report.armHigh) &&
            put(m,"PXIeClockInputArmAlignment",report.externalADC.summary()) &&
            put(m,"PXIeClockInputArmAlignUS",report.externalADC.elapsed) &&
            (!refused || put(m,"PXIeLiveRefInFlight",0)) &&
            probe->SetProperties(m)==kIOReturnSuccess;
        m->release();
    }
    return published;
}
// Evidence for one 5 GS/s record. The lane words are four flash groups,
// one byte per transfer column. The host must find them equal to weave.
static bool putOneChannel(OSDictionary *m,const topaz::oneChannel::Report &r) {
    return put(m,"PXIeOneChannelStreaming",r.streaming) && put(m,"PXIeOneChannelKey",r.key) && put(m,"PXIeOneChannelMode",r.mode()) &&
        put(m,"PXIeOneChannelLanes",r.enter.lanes) && put(m,"PXIeOneChannelHomeLanes",r.leave.lanes) &&
        put(m,"PXIeOneChannelPreAlignment",r.enter.summary()) &&
        put(m,"PXIeOneChannelPostAlignment",r.leave.summary()) &&
        put(m,"PXIeOneChannelPreAlignUS",r.enter.elapsed) &&
        put(m,"PXIeOneChannelPostAlignUS",r.leave.elapsed) &&
        put(m,"PXIeOneChannelStage",r.enter.stage) && put(m,"PXIeOneChannelHomeStage",r.leave.stage) &&
        put(m,"PXIeOneChannelError",r.enter.error) && put(m,"PXIeOneChannelHomeError",r.leave.error) &&
        put(m,"PXIeOneChannelAt",r.at) && put(m,"PXIeOneChannelValue",r.last) &&
        put(m,"PXIeOneChannelStatus",uint32_t(r.fault)) &&
        put(m,"PXIeOneChannelCaptureUS",r.captureUS) && put(m,"PXIeOneChannelElapsed",r.elapsed) &&
        put(m,"PXIeOneChannelRestored",r.clean()) && put(m,"PXIeOneChannelVerified",r.captured());
}
static bool idleCheckAllowed(PXIeClient_IVars *client,PXIeProbe_IVars *s,bool mailbox=false,
                             unsigned preset=PXIeRollingFront,bool sensor=false) {
    // The LM83 transaction does not use the analog front. Keep every
    // ownership, DMA and idle check even when no sweep has been run.
    const bool passive=sensor && !s->analog && !mailbox && preset==PXIeRollingFront;
    return s->inputLease.fresh() && s->trim && s->trim->ok() &&
        !s->jointSession && s->jointSeries.fresh() && s->fullSeries.available(s->fullPhase) &&
        fullPrerequisites(s,false,true,true,passive) && s->fullPhase==fast::Phase::fresh &&
        (passive || (s->analog && preset && s->analog->profile.key()==preset &&
                     !s->analog->profile.acMask && !s->analog->profile.loadMask)) &&
        !s->comparator && !s->jointGate &&
        !s->tick && !s->launch && !s->sense && !s->quarantine && !client->fullMemory && !client->refPage &&
        !client->fullPage && !client->pairPage && !client->full && !client->jointMemory &&
        (mailbox ? (client->controlMemory && client->ring.control):!client->controlMemory) &&
        !client->ringMemory && !client->refMemory && !client->refStop && !client->ticketMemory &&
        !client->feedMemory && !client->depthMemory && !client->launchMemory && s->verified && s->compatible;
}

static kern_return_t panelOutput(PXIeClient_IVars *client,PXIeProbe *probe,IOUserClientMethodArguments *args) {
    namespace o=topaz::panelOutput;
    auto *s=probe->ivars;
    MethodLock lock(s,PXIePanelOutput);
    if (!lock.flag) return kIOReturnBusy;
    o::Report r{};
    r.token=args->scalarInput[2];
    if (!o::next(r.token,s->panelRound) || args->structureOutput ||
        args->structureOutputMaximumSize || args->scalarOutputCount!=PXIePanelWords) return kIOReturnBadArgument;
    if (!idleCheckAllowed(client,s,true) || !s->recordings.canMap()) return kIOReturnNotReady;
    auto pci=s->pci;
    Port port{pci,0,{}};
    if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom ||
        !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE) || !pci || pci->Open(probe)!=kIOReturnSuccess)
        return kIOReturnNotReady;
    bool announced=false;
    if (auto m=OSDictionary::withCapacity(2)) {
        announced=put(m,"PXIePanelOutputInFlight",s->panelRound+1) &&
            put(m,"PXIePanelOutputSource",uint32_t(r.token>>32)&0xffu) &&
            probe->SetProperties(m)==kIOReturnSuccess;
        m->release();
    }
    if (!announced) {pci->Close(probe);return kIOReturnNoResources;}
    ++s->panelRound;
    r.ordinal=s->liveRef.ordinal;
    if (validTarget(pci,port.bar,s)) {
        o::Probe<IOPCIDevice,Port> test{pci,port.bar,port,&s->online,r,client->ring.control};
        test.run();
    } else r.fail(o::Fault::pci);
    pci->Close(probe);
    if (!__atomic_load_n(&s->online,__ATOMIC_ACQUIRE)) r.fail(o::Fault::offline);
    bool published=false;
    if (auto m=OSDictionary::withCapacity(18)) {
        published=put(m,"PXIePanelOutputInFlight",0u) &&
            put(m,"PXIePanelOutputRound",s->panelRound) &&
            put(m,"PXIePanelOutputOrdinal",r.ordinal) &&
            put(m,"PXIePanelOutputFailure",uint32_t(r.fault)) &&
            put(m,"PXIePanelOutputEnd",uint32_t(r.end)) &&
            put(m,"PXIePanelOutputReleased",r.released) &&
            put(m,"PXIePanelOutputRestored",r.clean()) &&
            put(m,"PXIePanelOutputElapsed",r.elapsed) &&
            put(m,"PXIePanelOutputBegan",r.began) &&
            put(m,"PXIePanelOutputActive",r.active) &&
            put(m,"PXIePanelOutputOff",r.off) &&
            put(m,"PXIePanelOutputPolls",r.polls) &&
            put(m,"PXIePanelOutputReads",r.reads) &&
            put(m,"PXIePanelOutputWrites",r.writes) &&
            put(m,"PXIePanelOutputClock",r.clock) &&
            put(m,"PXIePanelOutputEcho",r.echo) &&
            probe->SetProperties(m)==kIOReturnSuccess;
        m->release();
    }
    if (!published) r.fail(o::Fault::publish);
    if (!r.clean()) {
        s->verified=s->compatible=false;
        s->fullPhase=fast::Phase::fault;
    }
    r.encode(args->scalarOutput,s->attachment.entry);
    return kIOReturnSuccess;
}

static kern_return_t readTonePage(PXIeClient_IVars *client,PXIeProbe *probe,IOUserClientMethodArguments *args) {
    auto *s=probe->ivars;
    MethodLock lock(s,PXIeADCTonePage);
    if (!lock.flag) return kIOReturnBusy;
    if (args->structureOutput || args->structureOutputMaximumSize!=PXIeToneBytes ||
        args->scalarInputCount!=4 || args->scalarOutputCount!=PXIeACPageWords)
        return kIOReturnBadArgument;
    auto *b=client->toneBurst;
    if (!b || !s->verified || !s->compatible || uint32_t(b->token)!=s->toneRound ||
        !idleCheckAllowed(client,s) || s->liveRef.pending || !s->recordings.canMap())
        return kIOReturnNotReady;
    const auto *d=b->page(s->attachment.entry,args->scalarInput[2],args->scalarInput[3],args->scalarOutput);
    if (!d) return kIOReturnBadArgument;
    args->structureOutput=OSData::withBytes(d,sizeof *d);
    if (!args->structureOutput) return kIOReturnNoMemory;
    if (++b->nextPage>topaz::tone::pages) {
        client->toneBurst=nullptr;
        delete b;
    }
    return kIOReturnSuccess;
}

static kern_return_t checkADCTone(PXIeClient_IVars *client,PXIeProbe *probe,IOUserClientMethodArguments *args,bool extended) {
    namespace t=topaz::tone;
    auto *s=probe->ivars;
    MethodLock lock(s,extended ? PXIeADCToneBurst:PXIeADCTone);
    if (!lock.flag) return kIOReturnBusy;
    t::Report report{};
    report.token=args->scalarInput[2];
    const bool valid=extended ? t::extend(report.token,s->toneRound,client->shortToneRound):
                                t::next(report.token,s->toneRound);
    if (!valid || args->structureOutput || args->structureOutputMaximumSize!=sizeof report.data ||
        args->scalarOutputCount!=(extended ? PXIeACBurstWords:PXIeToneWords)) return kIOReturnBadArgument;
    if (client->toneBurst || !idleCheckAllowed(client,s) || s->liveRef.pending || !s->recordings.canMap())
        return kIOReturnNotReady;
    struct Allocation {
        t::Burst *data;
        ~Allocation() {delete data;}
    } store{extended ? new t::Burst{}:nullptr};
    if (extended && !store.data) return kIOReturnNoMemory;
    report.burst=store.data;
    auto pci=s->pci;
    Port port{pci,0,{}};
    if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom ||
        !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE) || !pci || pci->Open(probe)!=kIOReturnSuccess)
        return kIOReturnNotReady;
    bool announced=false;
    if (auto m=OSDictionary::withCapacity(2)) {
        announced=put(m,"PXIeToneInFlight",s->toneRound+1) && put(m,"PXIeToneRestored",0u) &&
            probe->SetProperties(m)==kIOReturnSuccess;
        m->release();
    }
    if (!announced) {pci->Close(probe);return kIOReturnNotReady;}
    client->shortToneRound=0;
    ++s->toneRound;
    report.ordinal=s->liveRef.ordinal;
    auto &r=report.control;
    if (validTarget(pci,port.bar,s)) {
        t::Probe<IOPCIDevice,Port> test{pci,port.bar,port,report,&s->online};
        test.run(s->calibration);
    } else r.fail(topaz::record::Error::identity);
    pci->Close(probe);
    if (!__atomic_load_n(&s->online,__ATOMIC_ACQUIRE)) r.fail(topaz::record::Error::offline);
    bool published=false;
    if (auto m=OSDictionary::withCapacity(20)) {
        published=put(m,"PXIeToneInFlight",0u) && put(m,"PXIeToneRound",s->toneRound) &&
            put(m,"PXIeToneOrdinal",report.ordinal) && put(m,"PXIeToneStage",report.stage) &&
            put(m,"PXIeToneFailure",uint32_t(r.error)) && put(m,"PXIeToneFIFOFailure",report.fifoFault) &&
            put(m,"PXIeToneErrorAt",r.errorAt) && put(m,"PXIeToneObserved",r.errorValue) &&
            put(m,"PXIeToneBurstFrames",extended ? store.data->frames:0u) &&
            put(m,"PXIeToneBurstReads",extended ? store.data->reads:0u) &&
            put(m,"PXIeToneFrames",report.filled+(extended ? store.data->frames:0u)) &&
            put(m,"PXIeToneWrites",r.writes+report.fifoWrites+(extended ? store.data->writes:0u)) &&
            put(m,"PXIeToneElapsedUS",r.elapsed) && put(m,"PXIeToneLatches",report.latchLog) &&
            put(m,"PXIeToneRestored",report.returned && report.healthy && (r.flags&topaz::record::restored)) &&
            put(m,"PXIeToneOK",report.ok()) && probe->SetProperties(m)==kIOReturnSuccess;
        m->release();
    }
    if (!published || !report.ok()) {
        s->verified=s->compatible=false;
        s->fullPhase=fast::Phase::fault;
        return kIOReturnError;
    }
    const auto entry=s->attachment.entry;
    if (!report.encode(args->scalarOutput,entry,args->scalarOutputCount) ||
        (extended && !store.data->seal(entry,report.token,report.data.rows[5].atUS,report.normal)))
        return kIOReturnError;
    args->structureOutput=OSData::withBytes(&report.data,sizeof report.data);
    if (!args->structureOutput) return kIOReturnNoMemory;
    if (extended) {
        client->toneBurst=store.data;
        store.data=nullptr;
    } else client->shortToneRound=s->toneRound;
    return kIOReturnSuccess;
}

static kern_return_t adjustLivePhase(PXIeClient_IVars *client,PXIeProbe *probe,IOUserClientMethodArguments *args) {
    namespace osc=topaz::oscillator;
    auto *s=probe->ivars;
    MethodLock lock(s,PXIeLivePhase);
    if (!lock.flag) return kIOReturnBusy;
    osc::live::Ticket q{args->scalarInput[2]};
    if (!q.valid() || args->structureOutput || args->structureOutputMaximumSize ||
        args->scalarOutputCount!=16) return kIOReturnBadArgument;
    auto &state=s->livePhase;
    auto &book=s->liveRef;
    if (!PXIeSharedClock || !s->analog || !state.accepts(book,q)) return kIOReturnNotReady;
    if ((q.refine() || (state.step==6 && q.step()==4)) &&
        (!s->syncPulse.witnessed(state) || book.lastReference<=s->syncPulse.reference))
        return kIOReturnNotReady;
    if ((q.step()==3 || q.step()==4) && book.diagnosticBus &&
        !pxieLiveStepPilot(book.acceptedBus) &&
        (!pxieInternalClockRoute(PXIeLiveBusSource,book.acceptedBus) ||
         !s->syncPulse.witnessed(state))) return kIOReturnNotReady;
    const auto preset=s->analog->profile.key();
    if ((preset!=pxieTomicLivePreset(1000,20) && preset!=pxieTomicLivePreset(1000,175) &&
         preset!=pxieTomicLivePreset(1000,300)) || (!q.home() && preset!=pxieLiveIOPreset(book.acceptedBus)) ||
        !idleCheckAllowed(client,s,false,preset) || !s->recordings.canMap() || client->toneBurst)
        return kIOReturnNotReady;
    auto pci=s->pci;
    Port port{pci,0,{}};
    if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom ||
        !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE) || !pci || pci->Open(probe)!=kIOReturnSuccess)
        return kIOReturnNotReady;
    osc::Trial r;
    const unsigned before=state.current;
    if (!state.begin(book,q,r)) {pci->Close(probe);return kIOReturnNotReady;}
    if (validTarget(pci,port.bar,s)) {
        osc::Set<IOPCIDevice,Port> op{pci,port.bar,port,&s->online,r};
        op.run(true,q.source(),*s->calibration);
    } else r.fail(osc::Error::target);
    pci->Close(probe);
    if (!__atomic_load_n(&s->online,__ATOMIC_ACQUIRE)) r.fail(osc::Error::disconnected);
    const bool ok=state.finish(book,q,r);
    if (!ok) r.fail(osc::Error::target);
    bool published=false;
    if (auto m=OSDictionary::withCapacity(24)) {
        published=put(m,"PXIeLivePhaseStep",q.step()) && put(m,"PXIeLivePhaseRole",q.role()) &&
            put(m,"PXIeLivePhaseSequence",state.sequence) && put(m,"PXIeLivePhaseActive",state.active()) &&
            put(m,"PXIeLivePhaseOrdinal",book.ordinal) && put(m,"PXIeLivePhaseReference",book.lastReference) &&
            put(m,"PXIeLivePhaseSessionUS",state.sessionUS) &&
            put(m,"PXIeLivePhasePrevious",before) && put(m,"PXIeLivePhaseAmount",r.request.amount()) &&
            put(m,"PXIeLivePhaseZero",r.scale.zero) && put(m,"PXIeLivePhaseStepAS",r.scale.stepAS) &&
            put(m,"PXIeLivePhaseCode",r.code) && put(m,"PXIeLivePhaseReads",r.reads) &&
            put(m,"PXIeLivePhaseWrites",r.writes) && put(m,"PXIeLivePhaseReady",r.ready) &&
            put(m,"PXIeLivePhaseChecks",r.checks) && put(m,"PXIeLivePhaseElapsed",r.elapsed) &&
            put(m,"PXIeLivePhaseRestored",r.restored) && put(m,"PXIeLivePhaseFailure",uint32_t(r.error)) &&
            put(m,"PXIeLivePhaseAt",r.at) && put(m,"PXIeLivePhaseLast",r.last) &&
            probe->SetProperties(m)==kIOReturnSuccess;
        m->release();
    }
    if (!published || !ok) {
        s->verified=s->compatible=false;
        s->fullPhase=fast::Phase::fault;
        return kIOReturnIOError;
    }
    r.encode(args->scalarOutput,s->attachment.entry,book.lastReference);
    args->scalarOutput[12]=q.wire;
    args->scalarOutput[13]=topaz::dma::pair(before,state.sequence);
    args->scalarOutput[14]=book.acceptedBus;
    args->scalarOutput[15]=preset;
    return kIOReturnSuccess;
}

static kern_return_t measureSyncPulse(PXIeClient_IVars *client,PXIeProbe *probe,IOUserClientMethodArguments *args) {
    namespace cp=topaz::clockPulse;
    auto *s=probe->ivars;
    MethodLock lock(s,PXIeSyncPulse);
    if (!lock.flag) return kIOReturnBusy;
    const cp::Token t{args->scalarInput[2]};
    if (!t.valid() || args->structureOutput || args->structureOutputMaximumSize ||
        args->scalarOutputCount!=16) return kIOReturnBadArgument;
    auto &journal=s->syncPulse;
    const auto &phase=s->livePhase;
    const auto &book=s->liveRef;
    PXIeTomicTDC bounds{};
    const auto preset=pxieLiveIOPreset(book.acceptedBus);
    if (!preset || !s->analog || s->analog->profile.key()!=preset ||
        !PXIeSharedClock || !journal.accepts(t,phase,book) || !s->calibration || !s->calibration->ok() ||
        !pxieTomicTDC(s->calibration->image,sizeof s->calibration->image,&bounds) ||
        bounds.minCode<60 || bounds.maxCode>200 ||
        !idleCheckAllowed(client,s,t.role()!=0,preset) ||
        !s->recordings.canMap() || client->toneBurst) return kIOReturnNotReady;

    cp::Gate bridge{};
    bridge.role=t.role();
    if (bridge.paired()) bridge.pages=PXIeDuoStartGates(client->ring.control);
    if (!bridge.fresh()) return kIOReturnNotReady;
    auto pci=s->pci;
    Port port{pci,0,{}};
    if (!pci || mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom ||
        !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE) || pci->Open(probe)!=kIOReturnSuccess)
        return kIOReturnNotReady;
    auto backend=new topaz::dma::MapBackend(pci,&s->online);
    if (!backend) {pci->Close(probe);return kIOReturnNoMemory;}
    const bool valid=validTarget(pci,port.bar,s);
    auto *pulse=new cp::Probe<IOPCIDevice,Port>(pci,port.bar,port,&s->online);
    if (!pulse || !valid) {
        delete pulse;
        delete backend;
        pci->Close(probe);
        return valid ? kIOReturnNoMemory:kIOReturnNotReady;
    }
    auto &p=*pulse;
    journal.pending=t.wire;
    p.bridge=bridge;
    auto &pinned=bridge.listener() ? journal.listenEcho:journal.armEcho;
    p.expectedArm=pinned;
    if (bridge.source()) p.expectedTX=journal.outputEcho;
    bool ok=p.run(*backend,book.stopped,bounds,journal.prior(book.lastReference));
    pci->Close(probe);
    if (p.bus.flags&topaz::dma::link::retained) s->quarantine=backend;
    else delete backend;
    ok=ok && !s->quarantine && __atomic_load_n(&s->online,__ATOMIC_ACQUIRE) &&
        journal.finish(t,p.reading.start,p.reading.ref);
    if (ok) {
        journal.accepted(phase);
        pinned=p.armActive;
        if (bridge.source()) journal.outputEcho=p.bridge.echo;
    }
    bool published=false;
    if (auto m=OSDictionary::withCapacity(32)) {
        published=put(m,"PXIeSyncPulseSequence",t.sequence()) && put(m,"PXIeSyncPulseIndex",t.index()) &&
            put(m,"PXIeSyncPulseCheckpoint",ok && journal.witnessed(phase) ? phase.step:0u) &&
            put(m,"PXIeSyncPulseOrdinal",book.ordinal) && put(m,"PXIeSyncPulseStage",p.stage) &&
            put(m,"PXIeSyncPulseState",p.r.state) && put(m,"PXIeSyncPulseSeen",p.r.seen) &&
            put(m,"PXIeSyncPulseInitial",p.priorStatus) && put(m,"PXIeSyncPulseStatus",p.statusWord) &&
            put(m,"PXIeSyncPulseActiveRX",p.activeRX) && put(m,"PXIeSyncPulseFinalRX",p.finalRX) &&
            put(m,"PXIeSyncPulseArmProof",p.routeProof) && put(m,"PXIeSyncPulseArmBefore",p.armBefore) &&
            put(m,"PXIeSyncPulseArmActive",p.armActive) && put(m,"PXIeSyncPulseArmAfter",p.armAfter) &&
            put(m,"PXIeSyncPulseCountProof",p.countProof) && put(m,"PXIeSyncPulseDividerStatus",p.dividerStatus) &&
            put(m,"PXIeSyncPulseIssuedStatus",p.pulseStatus) && put(m,"PXIeSyncPulseCaptureStatus",p.captureStatus) &&
            put(m,"PXIeSyncPulseDividerWrites",p.dividerWrites) && put(m,"PXIeSyncPulseDividerAcks",p.dividerAcks) &&
            put(m,"PXIeSyncPulseDivider",p.programmed?125u:0u) && put(m,"PXIeSyncPulseCleared",p.cleared) &&
            put(m,"PXIeSyncPulseLatchAfter",p.latch.after) && put(m,"PXIeSyncPulseLatchUS",p.latch.elapsedUS) &&
            put(m,"PXIeSyncPulseAck",p.ackPolls) && put(m,"PXIeSyncPulsePolls",p.r.polls) &&
            put(m,"PXIeSyncPulseIssued",p.issued) && put(m,"PXIeSyncPulseRoute",p.bridge.role) &&
            put(m,"PXIeSyncPulseGates",p.bridge.passed) && put(m,"PXIeSyncPulseTxProof",p.bridge.proof) &&
            put(m,"PXIeSyncPulseTxEcho",p.bridge.echo) && put(m,"PXIeSyncPulseTxOn",p.bridge.attempted) &&
            put(m,"PXIeSyncPulseTxOff",p.bridge.dropped) && put(m,"PXIeSyncPulseTxClear",p.bridge.cleared) &&
            put(m,"PXIeSyncPulseOpen0",p.bridge.opened[0]) && put(m,"PXIeSyncPulseClose0",p.bridge.closed[0]) &&
            put(m,"PXIeSyncPulseOpen1",p.bridge.opened[1]) && put(m,"PXIeSyncPulseClose1",p.bridge.closed[1]) &&
            put(m,"PXIeSyncPulseOpen2",p.bridge.opened[2]) && put(m,"PXIeSyncPulseClose2",p.bridge.closed[2]) &&
            put(m,"PXIeSyncPulseOpen3",p.bridge.opened[3]) && put(m,"PXIeSyncPulseClose3",p.bridge.closed[3]) &&
            put(m,"PXIeSyncPulseOpen4",p.bridge.opened[4]) && put(m,"PXIeSyncPulseClose4",p.bridge.closed[4]) &&
            put(m,"PXIeSyncPulseLocalEcho",journal.armEcho) && put(m,"PXIeSyncPulseLineEcho",journal.listenEcho) &&
            put(m,"PXIeSyncPulseDriveEcho",journal.outputEcho) && put(m,"PXIeSyncPulseControl",uint32_t(p.r.error)) &&
            put(m,"PXIeSyncPulseAt",p.r.errorAt) && put(m,"PXIeSyncPulseLast",p.r.errorValue) &&
            put(m,"PXIeSyncPulseLink",uint32_t(p.bus.fault)) && put(m,"PXIeSyncPulseLinkAt",p.bus.errorAt) &&
            put(m,"PXIeSyncPulseMask",p.r.flags) && put(m,"PXIeSyncPulseBytes",p.observed) &&
            put(m,"PXIeSyncPulseCoarseDelta",p.delta(5)) && put(m,"PXIeSyncPulseSyncDelta",p.delta(7)) &&
            put(m,"PXIeSyncPulseTrailDelta",p.delta(4)) &&
            put(m,"PXIeSyncPulseTags",p.tags) && put(m,"PXIeSyncPulseMasterUS",p.bus.masterUS) &&
            put(m,"PXIeSyncPulseElapsed",p.r.elapsed) && put(m,"PXIeSyncPulseRetained",s->quarantine!=nullptr) &&
            put(m,"PXIeSyncPulseRestored",p.clean && p.released && !s->quarantine &&
                (p.bus.flags&topaz::dma::link::restored)) &&
            put(m,"PXIeSyncPulseFailure",ok?0:1) && probe->SetProperties(m)==kIOReturnSuccess;
        m->release();
    }
    if (ok && published) {
        using topaz::dma::pair;
        auto v=args->scalarOutput;
        v[0]=PXIeStampAPI;v[1]=s->attachment.entry;v[2]=t.wire;v[3]=book.lastReference;
        v[4]=pair(book.ordinal,phase.current);v[5]=pair(bounds.minCode,bounds.maxCode);
        v[6]=pair(uint32_t(p.reading.units),p.reading.width);
        v[7]=pair(p.r.elapsed,p.bus.masterUS);
        for (unsigned i=0;i<5;++i) v[8+i]=p.events[i];
        v[13]=pair(p.polling(),p.ackPolls);v[14]=pair(p.r.flags|((p.armActive|p.bridge.code())<<16)|(uint32_t(PXIeSyncPulseVersion)<<24),p.r.seen);
        v[15]=phase.sessionUS;
    } else {
        s->verified=s->compatible=false;
        s->fullPhase=fast::Phase::fault;
    }
    delete pulse;
    return ok && published ? kIOReturnSuccess:kIOReturnIOError;
}

static kern_return_t checkTemperature(PXIeClient_IVars *client,PXIeProbe *probe,IOUserClientMethodArguments *args) {
    namespace t=topaz::temperature;
    auto *s=probe->ivars;
    MethodLock lock(s,PXIeBoardTemperature);
    if (!lock.flag) return kIOReturnBusy;
    t::Report report{};
    report.token=args->scalarInput[2];
    if (!t::next(report.token,s->temperatureRound) || args->structureOutput ||
        args->structureOutputMaximumSize || args->scalarOutputCount!=12) return kIOReturnBadArgument;
    if (!idleCheckAllowed(client,s,false,PXIeRollingFront,true)) return kIOReturnNotReady;
    auto pci=s->pci;
    Port port{pci,0,{}};
    if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom ||
        !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE) || !pci || pci->Open(probe)!=kIOReturnSuccess)
        return kIOReturnNotReady;
    ++s->temperatureRound;
    report.ordinal=s->liveRef.ordinal;
    if (validTarget(pci,port.bar,s)) {
        t::Probe<IOPCIDevice,Port> test{pci,port.bar,port,&s->online,report};
        test.run();
    } else report.fail(t::Fault::pci);
    pci->Close(probe);
    if (!__atomic_load_n(&s->online,__ATOMIC_ACQUIRE)) report.fail(t::Fault::offline);
    bool published=false;
    if (auto m=OSDictionary::withCapacity(16)) {
        published=put(m,"PXIeTemperatureRound",s->temperatureRound) &&
            put(m,"PXIeTemperatureOrdinal",report.ordinal) &&
            put(m,"PXIeTemperatureFailure",uint32_t(report.fault)) &&
            put(m,"PXIeTemperatureResult",uint32_t(report.result)) &&
            put(m,"PXIeTemperatureAvailable",report.valid()) && put(m,"PXIeTemperatureC",report.celsius()) &&
            put(m,"PXIeTemperatureRestored",report.clean()) &&
            put(m,"PXIeTemperaturePre",report.pre) && put(m,"PXIeTemperaturePost",report.post) &&
            put(m,"PXIeTemperatureBefore",report.before) && put(m,"PXIeTemperatureReply",report.reply) &&
            put(m,"PXIeTemperatureLast",report.last) && put(m,"PXIeTemperatureReads",report.reads) &&
            put(m,"PXIeTemperatureWrites",report.writes) && put(m,"PXIeTemperatureElapsed",report.elapsed) &&
            probe->SetProperties(m)==kIOReturnSuccess;
        m->release();
    }
    if (!published) report.fail(t::Fault::publish);
    if (!report.clean()) {
        s->verified=s->compatible=false;
        s->fullPhase=fast::Phase::fault;
    }
    report.encode(args->scalarOutput,s->attachment.entry);
    return kIOReturnSuccess;
}

static kern_return_t checkClockInput(PXIeClient_IVars *client,PXIeProbe *probe,IOUserClientMethodArguments *args) {
    namespace ck=topaz::clockInput;
    auto *s=probe->ivars;
    MethodLock lock(s,PXIeClockInput);
    if (!lock.flag) return kIOReturnBusy;
    ck::Report report{};
    report.q.token=args->scalarInput[2];
    if (!report.q.valid() || args->structureOutput || args->structureOutputMaximumSize ||
        args->scalarOutputCount!=16) return kIOReturnBadArgument;
    if (!idleCheckAllowed(client,s)) return kIOReturnNotReady;
    auto pci=s->pci;
    Port port{pci,0,{}};
    if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom ||
        !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE) || pci->Open(probe)!=kIOReturnSuccess)
        return kIOReturnNotReady;
    if (validTarget(pci,port.bar,s)) {
        ck::Probe<IOPCIDevice,Port,ck::Relock> test{pci,port.bar,port,&s->online,report,{s->calibration,s->trim}};
        if (!test.run()) report.fail(ck::Fault::unsafe);
    } else report.fail(ck::Fault::pci);
    pci->Close(probe);
    if (!__atomic_load_n(&s->online,__ATOMIC_ACQUIRE)) report.fail(ck::Fault::offline);
    const bool published=publishClockInput(probe,report);
    if (!published) report.fail(ck::Fault::unsafe);
    if (!report.clean()) {
        s->verified=s->compatible=false;
        s->fullPhase=fast::Phase::fault;
    }
    report.encode(args->scalarOutput,s->attachment.entry);
    return kIOReturnSuccess;
}

static constexpr uint64_t registryCounter(uint64_t);
template<unsigned N>
static kern_return_t runLiveRef(PXIeClient_IVars *client,PXIeProbe *probe,IOUserClientMethodArguments *args,
                                topaz::analog::liveRef::Choice request,topaz::tomic::CoreMap *map=nullptr);
static kern_return_t receiveLiveRef(PXIeClient_IVars *client,PXIeProbe *probe,uint64_t selector,
                                    IOUserClientMethodArguments *args) {
    namespace ref=topaz::analog::liveRef;
    auto *s=probe->ivars;
    MethodLock lock(s,selector);
    if (!lock.flag) return kIOReturnBusy;
    ref::Choice request{};
    const bool diagnostic=selector==PXIeADCMap;
    const uint64_t extra=args->scalarInputCount==4 ? args->scalarInput[3]:0;
    const topaz::tomic::CorePoint point{uint32_t(extra)};
    if (args->structureOutput || args->structureOutputMaximumSize!=(diagnostic?sizeof(topaz::tomic::CoreData):0u) ||
        args->scalarOutputCount!=16 || (args->scalarInputCount==4 && !extra) ||
        !s->liveRef.select(args->scalarInput[2],diagnostic || selector==PXIeLiveRefSelfTest,request,
                          diagnostic ? 0:extra) ||
        (diagnostic && (point.token()!=extra || !point.accepts(request))) ||
        ((request.clockSource() || request.oneInput()) && s->livePhase.active()) ||
        (request.oneInput() && (!s->calibration || !pxieTomicOneCalibrated(s->calibration->image,
            sizeof s->calibration->image,pxieLiveOneMode(request.io)))) ||
        ((request.io==PXIeLivePilotRoute || pxieLiveStepPilot(request.io)) && (!s->livePhase.active() || s->livePhase.role!=PXIeLiveBusSource ||
            s->livePhase.pending || s->livePhase.step>=4 || s->livePhase.current==0)) ||
        (request.hold || request.batch)!=(client->refMemory!=nullptr) ||
        (request.hold || request.batch)!=(client->refStop!=nullptr))
        return kIOReturnBadArgument;
    const bool automatic=!s->analog;
    if (request.divider!=1 && !request.inputOnly()) return kIOReturnBadArgument;
    if (automatic && pxieLiveBusRole(request.io)) {
#ifdef PXIE_FLEET
        if (devices.count<2) return kIOReturnNotReady;
#else
        return kIOReturnNotReady;
#endif
    }
    if (!s->inputLease.fresh() || !s->trim || !s->trim->ok() || !canArmFull(s,false,true,true,automatic) ||
        s->fullPhase!=fast::Phase::fresh ||
        (automatic ? !request.automaticReference() : (s->analog->profile.key()!=request.presetKey() ||
          s->analog->profile.acMask || s->analog->profile.loadMask)) || s->comparator || s->jointGate ||
        s->tick || s->launch || s->sense || !client->fullMemory || !client->refPage || client->fullPage ||
        client->pairPage || client->full || client->jointMemory || client->controlMemory ||
        client->ringMemory || s->quarantine) return kIOReturnNotReady;
    PXIeTomicPlan plan{};
    if (!request.plan(s->calibration->image,sizeof s->calibration->image,plan)) return kIOReturnBadArgument;
    if (diagnostic) {
        auto map=new topaz::tomic::CoreMap{};
        if (!map) return kIOReturnNoMemory;
        map->point=point;
        const auto rc=runLiveRef<1>(client,probe,args,request,map);
        delete map;
        return rc;
    }
    return request.dual ? runLiveRef<2>(client,probe,args,request):runLiveRef<1>(client,probe,args,request);
}

template<unsigned N>
static kern_return_t runLiveRef(PXIeClient_IVars *client,PXIeProbe *probe,IOUserClientMethodArguments *args,
                                topaz::analog::liveRef::Choice request,topaz::tomic::CoreMap *map) {
    namespace ref=topaz::analog::liveRef;
    auto *s=probe->ivars;
    auto &page=*client->refPage;
    auto *mailbox=&page.trailer;
    const auto liveRole=pxieLiveBusRole(request.io);
    const bool monitor=request.batch && liveRole;
    const auto pairReads=request.batch ? PXIeLiveWantsPairedReads(client->refStop):0u;
    if (pairReads && (!monitor || PXIeLiveReadPermit(client->refStop) || !request.permitsPairedReads(pairReads)))
        return kIOReturnBadArgument;
    uint32_t previous=0;
    if (request.batch) {
        previous=PXIeLiveRefPublished(mailbox);
        if (PXIeLiveBusPrepared(client->refStop) || (previous && previous!=s->liveRef.ordinal) ||
            PXIeLiveRefConsumed(client->refStop)!=previous)
            return kIOReturnBadArgument;
    }
    page.clear();
    auto sweep=new ref::Series<N>{};
    if (!sweep) return kIOReturnNoMemory;
    auto pci=s->pci;
    Port port{pci,0,{}};
    if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom) {
        delete sweep;
        return kIOReturnError;
    }
    auto leaseStart=port.nowUS();
    const auto first=request.ordinal;
    auto leaseFirst=first;
    auto journal=s->liveRef;
    topaz::analog::sense::HeldFront front{};
    ref::Objects<topaz::dma::MapBackend> objects;
    topaz::clockInput::Report external{};
    if (request.clockSource()) {
        external.q.token=(uint64_t(PXIeClockInputTag|request.clockSource())<<32)|pxieLiveClockHz(request.io);
    }
    topaz::oneChannel::Report single{};
    if (request.oneInput()) single.key=request.io;
    bool good=false,abandoned=false,returned=!request.batch;
    uint32_t relatches=0,relatchOrdinal=0,relatchUS=0,relatchState=0,transitions=0,transitionStates=0;
    for (;;) {
        const auto start=port.nowUS();
        auto progress=OSDictionary::withCapacity(map ? 9:7);
        // Publish a request separately from the most recent terminal
        // result. This is outside the PCI transaction and carries no
        // hardware address. It proves neither a trigger nor a completed arm.
        const bool announced=progress && put(progress,"PXIeLiveRefInFlight",request.ordinal) &&
            put(progress,"PXIeLiveBusRequest",monitor ? request.token():0) &&
            put(progress,"PXIeLiveBusReadMode",pairReads) &&
            (!map || (put(progress,"PXIeADCMapInFlight",map->point.step) && put(progress,"PXIeADCMapRestored",0u))) &&
            (request.clockSource() ||
             (put(progress,"PXIeLiveRefIO",request.io) &&
              put(progress,"PXIeLiveRefPermille",request.permille) &&
              put(progress,"PXIeLiveRefVerifiedThrough",journal.ordinal) &&
              put(progress,"PXIeLiveRefBatch",request.batch))) &&
            probe->SetProperties(progress)==kIOReturnSuccess;
        if (progress) progress->release();
        good=false;
        if (announced && sweep->start(journal,s->recordings.rollingStop,request) &&
            __atomic_load_n(&s->online,__ATOMIC_ACQUIRE) && pci->Open(probe)==kIOReturnSuccess) {
            if (validTarget(pci,port.bar,s)) {
                auto create=[&](){return new topaz::dma::MapBackend(pci,&s->online);};
                auto acquire=[&](auto &backend) {
                    sweep->acquire(pci,port.bar,port,&s->online,s->calibration,s->analog,backend,
                                    client->refStop,request.batch ? &front:nullptr,&page.bus);
                };
                auto &bus=sweep->result.timing.bus;
                if (request.clockSource()) {
                    topaz::clockInput::Probe<IOPCIDevice,Port,topaz::clockInput::Relock>
                        gate{pci,port.bar,port,&s->online,external,{s->calibration,s->trim}};
                    good=gate.acquire([&](uint32_t clock) {
                        if (request.batch || N!=1 || clock!=request.baseClock() ||
                            clock==PXIeClockControl || s->quarantine) return false;
                        Port active=port;
                        active.source=clock;
                        auto *backend=create();
                        if (!backend) return false;
                        sweep->acquire(pci,active.bar,active,&s->online,s->calibration,s->analog,*backend,
                                       client->refStop,nullptr);
                        if (bus.flags&topaz::dma::link::retained) s->quarantine=backend;
                        else delete backend;
                        if (s->quarantine || !sweep->check(journal)) return false;
                        return sweep->read([&](auto &wave) {
                            BufferInput input(probe,active);
                            return input.read(wave);
                        }) && !s->quarantine;
                    });
                } else if (request.oneInput()) {
                    topaz::oneChannel::Scope<IOPCIDevice,Port,topaz::clockInput::Relock>
                        gate{pci,port.bar,port,&s->online,single,{s->calibration,s->trim}};
                    good=gate.acquire([&](uint32_t mode) {
                        if (request.batch || N!=1 || mode==PXIeADCMode ||
                            mode!=pxieLiveOneMode(request.io) || s->quarantine) return false;
                        Port active=port;
                        active.converter=mode;
                        auto *backend=create();
                        if (!backend) return false;
                        sweep->acquire(pci,active.bar,active,&s->online,s->calibration,s->analog,*backend,
                                       client->refStop,nullptr);
                        if (bus.flags&topaz::dma::link::retained) s->quarantine=backend;
                        else delete backend;
                        if (s->quarantine || !sweep->check(journal)) return false;
                        // Card memory is read before SYNC stops the converter clocks.
                        return sweep->read([&](auto &wave) {
                            BufferInput input(probe,active);
                            return input.read(wave);
                        }) && !s->quarantine;
                    });
                } else if (request.batch) {
                    good=objects.arms()==request.ordinal-leaseFirst &&
                        objects.arm(bus,s->quarantine,create,acquire,[&](){return sweep->check(journal);});
                } else if (auto backend=create()) {
                    bool mapped=true;
                    if (map) {
                        using Outcome=topaz::tomic::CoreMap::Outcome;
                        mapped=map->run(pci,port.bar,port,&s->online,s->calibration,s->trim,
                                        s->attachment.entry,request,[&]() {
                            acquire(*backend);
                            if ((bus.flags&topaz::dma::link::retained) || sweep->stage!=3 ||
                                !sweep->result.restored()) return Outcome::unsafe;
                            return sweep->hit() ? Outcome::ok:Outcome::failed;
                        });
                    } else acquire(*backend);
                    if (bus.flags&topaz::dma::link::retained) s->quarantine=backend;
                    else delete backend;
                    good=mapped && !s->quarantine && sweep->check(journal);
                }
            }
            pci->Close(probe);
        }
        const auto captured=port.nowUS();
        if (const auto &latch=sweep->result.latch; latch.count+latch.others) {
            relatches+=latch.count;
            transitions+=latch.others;
            transitionStates|=latch.passed;
            relatchOrdinal=request.ordinal;
            relatchState=latch.after;
            relatchUS=latch.elapsedUS;
        }
        if (good && monitor) {
            auto &trace=page.trace;
            trace.version=0;
            trace.ordinal=request.ordinal;
            trace.count=0;
            trace.releasedUS=0;
            trace.entry=s->attachment.entry;
            if (pairReads && sweep->hit())
                good=!s->quarantine && sweep->result.restored() &&
                    ref::awaitRead(port,trace,*client->refStop,request.ordinal,captured,&s->online,pairReads);
        }
        if (good && !request.clockSource() && !request.oneInput()) {
            // Do not carry a 64 KiB witness pool into the 512 KiB reader.
            // Both waveforms validate their own mapping and PCI restore.
            if (request.batch) {
                BufferConnection access(probe);
                const auto prior=objects.reads();
                good=sweep->read([&](auto &wave) {
                    if (!monitor) return objects.read(wave,access);
                    wave.traceLive=true;
                    wave.pairedProgress=pairReads!=0;
                    const auto startRead=port.nowUS();
                    return objects.read(wave,access) &&
                        ref::traceRead(page.trace,wave,startRead,port.nowUS());
                }) && objects.reads()==prior+sweep->reader.transfers;
                if (good && monitor && page.trace.count==sweep->reader.transfers)
                    page.trace.version=pairReads==PXIeLiveReadPassive ? PXIeLiveDMAPassiveVersion:PXIeLiveDMAProtocol;
                else if (monitor) good=false;
            } else if (request.tiles==1) {
                BufferInput input(probe);
                good=sweep->read([&](auto &wave){return input.read(wave);});
            } else {
                good=sweep->read([&](auto &wave){BufferInput input(probe);return input.read(wave);});
            }
        }
        const auto read=port.nowUS();
        good=good && !s->quarantine && __atomic_load_n(&s->online,__ATOMIC_ACQUIRE) &&
            sweep->finish(journal,s->attachment.entry,page,args->scalarOutput);
        if (!good || !request.batch) break;
        const auto &q=sweep->result;
        mailbox->beganUS=start;
        mailbox->armedUS=q.armedAt;
        mailbox->observedUS=q.armedAt+q.doneUS-q.armUS;
        mailbox->capturedUS=captured;
        mailbox->readUS=read;
        mailbox->firstOrdinal=first;
        mailbox->leaseFirst=leaseFirst;
        mailbox->readyDelayUS=q.readyDelay;
        mailbox->diagnosticBiasUS=q.biasUS;
        const auto next=ref::handoff(port,*client->refStop,*mailbox,request.ordinal,previous,leaseStart,
                                     request.test?64u:unsigned(PXIeLiveRefBatchLimit),&s->online,
                                     request.hold && !request.test);
        abandoned=next==ref::Next::abandoned;
        if (abandoned || next==ref::Next::stop || q.cancelled || PXIeLiveRefCancelled(client->refStop)) break;
        auto *fresh=new ref::Series<N>{};
        if (!fresh) break;
        delete sweep;
        sweep=fresh;
        previous=request.ordinal++;
        if (next==ref::Next::renew) {
            objects.endLease();
            leaseFirst=request.ordinal;
            leaseStart=port.nowUS();
        }
    }
    const auto poolArms=objects.arms(),poolReads=objects.reads(),poolReuse=objects.reuse();
    objects.endLease();
    if (front.active && !s->quarantine && __atomic_load_n(&s->online,__ATOMIC_ACQUIRE) &&
        pci->Open(probe)==kIOReturnSuccess) {
        returned=validTarget(pci,port.bar,s) && front.release(pci,port.bar,port,&s->online);
        pci->Close(probe);
    }
    good=good && returned && !front.active && !s->quarantine && __atomic_load_n(&s->online,__ATOMIC_ACQUIRE);
    // CLK IN can disappear between commissioning and the requested arm.
    // When the arm never ran and PXI was independently recovered, return
    // only the clock receipt. Keep the prior journal, ordinal and route.
    if (!good && request.clockSource() && !external.entered && external.clean() &&
        returned && !front.active && !s->quarantine && __atomic_load_n(&s->online,__ATOMIC_ACQUIRE) &&
        publishClockInput(probe,external,true)) {
        page.clear();
        external.encode(args->scalarOutput,s->attachment.entry);
        delete sweep;
        return kIOReturnSuccess;
    }
    // The one-channel alignment was refused, nothing was armed and the
    // two-input mode is proven again. Return its receipt, not a dead card.
    if (!good && request.oneInput() && !single.entered && single.clean() &&
        returned && !front.active && !s->quarantine && __atomic_load_n(&s->online,__ATOMIC_ACQUIRE)) {
        auto fields=OSDictionary::withCapacity(20);
        const bool told=fields && put(fields,"PXIeLiveRefInFlight",0) && put(fields,"PXIeLiveBusRequest",0) &&
            put(fields,"PXIeLiveBusReadMode",0) && putOneChannel(fields,single) &&
            probe->SetProperties(fields)==kIOReturnSuccess;
        if (fields) fields->release();
        if (told) {
            page.clear();
            single.encode(args->scalarOutput,s->attachment.entry);
            delete sweep;
            return kIOReturnSuccess;
        }
    }
    // Passive preparation never authorizes a subsequent clock or
    // calibration operation. Keep the committed STOP/REF and ordinal.
    if (!s->analog) journal.forgetBus();
    const auto &capture=sweep->result;
    const auto &edge=capture.frontend.edge;
    const auto &r=edge.control;
    auto fields=OSDictionary::withCapacity(84);
    if (fields) {
        const auto &bus=capture.timing.bus;
        // Diagnose only the already returned tags and relative intervals.
        // Never expose an unverified timestamp, address or sample on failure.
        const auto &d=capture.timing;
        uint64_t order=0;
        for (unsigned i=0;i<d.changed && i<5*N;++i) order=order*10+uint32_t(d.events[i]>>61);
        fast::Segmented<N,true> check;
        typename fast::Segmented<N,true>::Failure why{};
        if (d.changed) check.parseLive(d.events,d.changed,edge.bounds,capture.wait.window,&why,request.hold,request.depth(),edge.io.coarse());
        uint64_t restart=0,firstTail=0;
        if constexpr (N==2) {
            if (d.changed==10 && check.stepTriplet(d.events,1,0) && check.stepTriplet(d.events,6,1)) {
                constexpr uint64_t mask=(1ull<<61)-1;
                const bool exchanged=(d.events[4]>>61)==2;
                uint64_t ref=0;
                for (unsigned i=1;i<4;++i)
                    if ((d.events[i]>>61)==3) ref=d.events[i]&mask;
                const auto start=d.events[0]&mask, next=d.events[exchanged?4:5]&mask;
                const auto stop=d.events[exchanged?5:4]&mask;
                if (ref>start && next>=ref && stop>=ref-start) {
                    restart=next-ref;
                    firstTail=stop-(ref-start);
                }
            }
        }
        good=put(fields,"PXIeLiveRefInFlight",0) && put(fields,"PXIeLiveBusRequest",0) &&
            put(fields,"PXIeLiveBusReadMode",0) &&
            (!map || (put(fields,"PXIeADCMapInFlight",0u) &&
                      put(fields,"PXIeADCMapOrdinal",request.ordinal) &&
                      put(fields,"PXIeADCMapStep",map->point.step) &&
                      put(fields,"PXIeADCMapStage",map->stage) &&
                      put(fields,"PXIeADCMapFIFOFailure",map->fifoFault) &&
                      put(fields,"PXIeADCMapTrimFailure",map->trimFault) &&
                      put(fields,"PXIeADCMapFailedAt",map->failedAt) &&
                      put(fields,"PXIeADCMapFrames",map->frames) &&
                      put(fields,"PXIeADCMapWrites",map->writes) &&
                      put(fields,"PXIeADCMapRestored",map->returned) &&
                      put(fields,"PXIeADCMapOK",good && map->stage==5 && map->returned))) &&
            (!request.oneInput() || putOneChannel(fields,single)) &&
            put(fields,"PXIeLiveClockKey",request.clockSource() ? request.io:0u) &&
            (!request.clockSource() || (
                put(fields,"PXIeLiveClockFirst",external.first) &&
                put(fields,"PXIeLiveClockSecond",external.second) &&
                put(fields,"PXIeLiveClockLow",external.low) &&
                put(fields,"PXIeLiveClockHigh",external.high) &&
                put(fields,"PXIeLiveClockArmFirst",external.armFirst) &&
                put(fields,"PXIeLiveClockArmSecond",external.armSecond) &&
                put(fields,"PXIeLiveClockArmLow",external.armLow) &&
                put(fields,"PXIeLiveClockArmHigh",external.armHigh) &&
                put(fields,"PXIeLiveClockEndLow",external.endLow) &&
                put(fields,"PXIeLiveClockEndHigh",external.endHigh) &&
                put(fields,"PXIeLiveClockEndFirst",external.endFirst) &&
                put(fields,"PXIeLiveClockEndSecond",external.endSecond) &&
                put(fields,"PXIeLiveClockPreAlignment",external.externalADC.summary()) &&
                put(fields,"PXIeLiveClockPostAlignment",external.backplaneADC.summary()) &&
                put(fields,"PXIeLiveClockPreAlignUS",external.externalADC.elapsed) &&
                put(fields,"PXIeLiveClockPostAlignUS",external.backplaneADC.elapsed) &&
                put(fields,"PXIeLiveClockBefore",external.before) &&
                put(fields,"PXIeLiveClockAfter",external.after) &&
                put(fields,"PXIeLiveClockResult",uint32_t(external.result)) &&
                put(fields,"PXIeLiveClockStatus",uint32_t(external.fault)) &&
                put(fields,"PXIeLiveClockRestored",external.clean()) &&
                put(fields,"PXIeLiveClockVerified",external.captured()) &&
                put(fields,"PXIeLiveClockCaptureUS",external.captureUS) &&
                put(fields,"PXIeLiveClockSwitchUS",external.elapsed))) &&
            put(fields,"PXIeLiveRefVerifiedThrough",journal.ordinal) &&
            put(fields,"PXIeLiveRefBatch",request.batch) &&
            put(fields,"PXIeLiveRefBatchFirst",first) &&
            put(fields,"PXIeLiveRefLeaseFirst",leaseFirst) &&
            put(fields,"PXIeLiveRefPoolArms",poolArms) &&
            put(fields,"PXIeLiveRefPoolReads",poolReads) &&
            put(fields,"PXIeLiveRefPoolReuse",poolReuse) &&
            put(fields,"PXIeLiveRefInlineRelease",capture.inlineRelease) &&
            put(fields,"PXIeLiveRefFrontReleased",(returned || capture.inlineRelease) && !front.active) &&
            put(fields,"PXIeLiveRefAbandoned",abandoned) &&
            put(fields,"PXIeLiveRefOrdinal",request.ordinal) &&
            put(fields,"PXIeLiveRefEpoch",s->recordings.closed) &&
            put(fields,"PXIeLiveRefKey",request.key) &&
            put(fields,"PXIeLiveRefIO",request.io) &&
            put(fields,"PXIeLiveRefBand",pxieLiveIOBand(request.frontCode())) &&
            put(fields,"PXIeLiveRefPinsReleased",edge.io.pinsReleased()) &&
            put(fields,"PXIeLiveRefDCSet",edge.io.dcSet) &&
            put(fields,"PXIeLiveRefDCReturned",edge.io.dcReturned) &&
            put(fields,"PXIeLiveRefPrebiased",capture.settledBeforeArm() && capture.biasUS>=30000) &&
            put(fields,"PXIeLiveRefBiasUS",capture.biasUS) &&
            put(fields,"PXIeLiveRefInputActive",edge.active.input) &&
            put(fields,"PXIeLiveRefInputAfter",edge.after.input) &&
            put(fields,"PXIeLiveRefClockActive",edge.clockActive) &&
            put(fields,"PXIeLiveRefClockAfter",edge.clockAfter) &&
            put(fields,"PXIeLiveRefDivisor",r.ratio&0x01ffffffu) &&
            put(fields,"PXIeLiveRefClockRatio",r.ratio) &&
            put(fields,"PXIeLiveRefClockSteps",r.clockSteps) &&
            // 100 stands for a free position. The next field has its value.
            put(fields,"PXIeLiveRefPosition",request.quarter*25) &&
            put(fields,"PXIeLiveRefPermille",request.permille) &&
            put(fields,"PXIeLiveRefPreTicks",request.quarter?request.depth().lead():unsigned(PXIeCrossPreTicks)) &&
            put(fields,"PXIeLiveRefPostTicks",request.quarter?request.depth().trail():unsigned(PXIeCrossPostTicks)) &&
            put(fields,"PXIeLiveRefTest",request.test) &&
            put(fields,"PXIeLiveRefHold",request.hold) &&
            put(fields,"PXIeLiveRefCancelled",capture.cancelled) &&
            put(fields,"PXIeLiveRefReady",good) &&
            put(fields,"PXIeLiveRefStage",sweep->stage) &&
            put(fields,"PXIeLiveRefEdgeStage",edge.stage) &&
            put(fields,"PXIeLiveRefControl",uint32_t(r.error)) &&
            put(fields,"PXIeLiveRefAt",r.errorAt) && put(fields,"PXIeLiveRefValue",r.errorValue) &&
            put(fields,"PXIeLiveRefState",r.state) && put(fields,"PXIeLiveRefSeen",r.seen) &&
            put(fields,"PXIeLiveRefRelatches",relatches) &&
            put(fields,"PXIeLiveRefRelatchOrdinal",relatchOrdinal) &&
            put(fields,"PXIeLiveRefRelatchState",relatchState) &&
            put(fields,"PXIeLiveRefRelatchUS",relatchUS) &&
            put(fields,"PXIeLiveRefTransitions",transitions) &&
            put(fields,"PXIeLiveRefTransitionStates",transitionStates) &&
            put(fields,"PXIeLiveRefBefore",edge.before.input) &&
            put(fields,"PXIeLiveRefActive",edge.active.input) &&
            put(fields,"PXIeLiveRefAfter",edge.after.input) &&
            put(fields,"PXIeLiveRefElapsed",capture.doneUS) &&
            put(fields,"PXIeLiveRefRaw",registryCounter(r.afterRaw)) &&
            put(fields,"PXIeLiveRefInitialRaw",registryCounter(r.initialRaw)) &&
            put(fields,"PXIeLiveRefInitialRecords",registryCounter(r.initialRecords)) &&
            put(fields,"PXIeLiveRefPriorRaw",registryCounter(r.handoff.raw)) &&
            put(fields,"PXIeLiveRefPriorRecords",registryCounter(r.handoff.records)) &&
            put(fields,"PXIeLiveRefClearedRecord",r.handoff.clearedRecord(r.initialRaw,r.initialRecords)) &&
            put(fields,"PXIeLiveRefTimestampBytes",capture.timing.observed) &&
            put(fields,"PXIeLiveRefTransfers",sweep->reader.transfers) &&
            put(fields,"PXIeLiveRefLink",uint32_t(bus.fault)) &&
            put(fields,"PXIeLiveRefSnapshot",bus.snapshotIssues) &&
            put(fields,"PXIeLiveRefLinkAt",bus.errorAt) &&
            put(fields,"PXIeLiveRefReceiver",uint32_t(capture.status)) &&
            put(fields,"PXIeLiveRefFlags",r.flags) &&
            put(fields,"PXIeLiveRefTestUS",capture.testUS) &&
            put(fields,"PXIeLiveRefSlots",N) &&
            put(fields,"PXIeLiveRefSecondTestUS",capture.secondTestUS) &&
            put(fields,"PXIeLiveRefSecondBiasUS",capture.secondBiasUS) &&
            put(fields,"PXIeLiveRefStepCount",registryCounter(capture.stepCount)) &&
            put(fields,"PXIeLiveRefSecondProgress",registryCounter(capture.secondCursor)) &&
            put(fields,"PXIeLiveRefPartial",N==2 && !sweep->hit() && r.afterRecords==1) &&
            put(fields,"PXIeLiveRefWindow",capture.wait.window) &&
            put(fields,"PXIeLiveRefHoldoffTicks",capture.wait.holdoff.ticks()) &&
            put(fields,"PXIeLiveRefOrder",order) &&
            put(fields,"PXIeLiveRefIndex",uint32_t(why.kind)) &&
            put(fields,"PXIeLiveRefIndexSlot",why.index) &&
            put(fields,"PXIeLiveRefRestartTicks",registryCounter(restart)) &&
            put(fields,"PXIeLiveRefFirstTailTicks",registryCounter(firstTail)) &&
            put(fields,"PXIeLiveRefPlan",uint32_t(why.plan)) &&
            put(fields,"PXIeLiveRefLag",registryCounter(why.phaseLag)) &&
            put(fields,"PXIeLiveRefLead",registryCounter(why.phaseLead)) &&
            put(fields,"PXIeLiveRefTail",registryCounter(why.tail)) &&
            put(fields,"PXIeLiveRefRecordOK",edge.io.coarse() ? d.pinsReady():d.recordReady()) &&
            put(fields,"PXIeLiveRefSlotOK",r.template slotReady<N>(0)) &&
            put(fields,"PXIeLiveRefEventOK",d.ok()) &&
            put(fields,"PXIeLiveRefEventFlags",d.flags) &&
            put(fields,"PXIeLiveRefRecords",registryCounter(r.afterRecords)) &&
            put(fields,"PXIeLiveRefLastPhase",sweep->last.phase) &&
            put(fields,"PXIeLiveRefLastAt",sweep->last.at) &&
            put(fields,"PXIeLiveRefLastValue",sweep->last.value) &&
            put(fields,"PXIeLiveRefSeekPolls",sweep->last.seekPolls) &&
            put(fields,"PXIeLiveRefFirstSeek",sweep->last.firstSeek) &&
            put(fields,"PXIeLiveRefSeekStatus",sweep->last.seekStatus) &&
            put(fields,"PXIeLiveRefSeekWaits",sweep->seekWaits) &&
            put(fields,"PXIeLiveRefConfirmWaits",sweep->confirmWaits) &&
            put(fields,"PXIeLiveRefDiscarded",sweep->discarded) &&
            put(fields,"PXIeLiveRefLastMasterUS",sweep->last.masterUS) &&
            put(fields,"PXIeLiveRefLastRead",sweep->last.fault) &&
            put(fields,"PXIeLiveBusHit",good ? journal.acceptedBus:0u) &&
            put(fields,"PXIeLiveBusListener",good ? journal.busListener:0u) &&
            put(fields,"PXIeLiveBusReadyUS",good ? journal.busReadyUS:0u) &&
            put(fields,"PXIeLiveRefReference",journal.lastReference) &&
            put(fields,"PXIeLiveRefRetained",s->quarantine!=nullptr) &&
            put(fields,"PXIeLiveRefRestored",returned && !front.active && capture.restored() && !s->quarantine) &&
            put(fields,"PXIeLiveRefFailure",good?0:1) &&
            probe->SetProperties(fields)==kIOReturnSuccess && good;
        fields->release();
    } else good=false;
    delete sweep;
    if (!good) {
        if (!request.batch || !abandoned) page.clear();
        s->verified=s->compatible=false;
        return kIOReturnError;
    }
    s->liveRef=journal;
    if (map) {
        args->structureOutput=OSData::withBytes(&map->data,sizeof map->data);
        if (!args->structureOutput) return kIOReturnNoMemory;
    }
    return abandoned ? kIOReturnTimeout:kIOReturnSuccess;
}

// Hardware multi-record Live. This call returns when the host cancels, stops
// renewing its heartbeat, or a check fails. Until then the FPGA arms itself
// for each record and completed ones leave through the CPU ring.
static kern_return_t receiveRecords(PXIeClient_IVars *client,PXIeProbe *probe,uint64_t selector,
                                    IOUserClientMethodArguments *args) {
    namespace ref=topaz::analog::liveRef;
    namespace multi=topaz::analog::multi;
    using Backend=topaz::dma::MapBackend;
    auto *s=probe->ivars;
    MethodLock lock(s,selector);
    if (!lock.flag) return kIOReturnBusy;
    ref::Choice choice{};
    multi::Geometry geometry{};
    const bool reference=args->scalarInputCount==5 && args->scalarInput[4]==PXIeQuadReferenceTag;
    uint64_t route=args->scalarInputCount>=4 ? args->scalarInput[3]:0;
    uint32_t decodedIO=0;
    const unsigned load=pxieRecordLoadDecode(uint32_t(route),&decodedIO);
    if (load) route=(route&~uint64_t(UINT32_MAX))|decodedIO;
    if (args->structureOutput || args->structureOutputMaximumSize || args->scalarOutputCount!=PXIeRecordRingWords ||
        (args->scalarInputCount==4 && !route && !load) || (args->scalarInputCount==5 && !args->scalarInput[4]) ||
        !s->liveRef.select(args->scalarInput[2],false,choice,route,args->scalarInputCount==5 && !reference ? args->scalarInput[4]:0,true) ||
        !geometry.make(choice) || !client->refStop || !client->recordRing || !client->recordMemory ||
        PXIeRecordRingConsumed(PXIeRecordRingControlAt(client->refStop)))
        return kIOReturnBadArgument;
    choice.liveLoad=load;
    if (load && (reference || (!choice.recordInput() && !choice.groupInput()))) return kIOReturnBadArgument;
    // The session reads both words again and checks them itself.
    const auto *wish=PXIeRecordRingControlAt(client->refStop);
    const uint32_t policy=__atomic_load_n(&wish->policy,__ATOMIC_ACQUIRE);
    const uint32_t limit=__atomic_load_n(&wish->limit,__ATOMIC_RELAXED);
    const uint32_t count=PXIeRecordRingTotal(geometry.points,policy,limit);
    if (reference && !multi::referenceAllowed(choice,policy,limit)) return kIOReturnBadArgument;
    // The loopback is a single diagnostic restricted to the P3 receiver.
    // The shared trigger itself works on arbitrary eligible module pairs.
    const bool probeOutput=s->attachment.port==3 && PXIeRecordGroupLoad(&wish->fixture)==PXIeRecordGroupProbe;
    if ((probeOutput && load) || !count || !multi::RecordGroup::accepts(choice,client->refStop,wish,count,probeOutput) ||
        (geometry.grouped && count!=geometry.board.total)) return kIOReturnBadArgument;
    // An already verified clock pair may receive only its matching bus
    // role, at full rate, without converter changes or diagnostic outputs.
    if (s->livePhase.active() && (s->livePhase.step!=4 || s->livePhase.pending ||
        !s->livePhase.current || !s->analog || !geometry.grouped || !geometry.role ||
        geometry.role!=s->livePhase.role || choice.resident || choice.divider!=1 ||
        choice.oneRecord || reference || probeOutput)) return kIOReturnBusy;
    // A prepared front is eligible only for the same four-core, high-Z
    // preset selected by the request. The ordinary ring remains passive.
    const bool passive=!s->analog;
    if (choice.oneRecord && (!s->calibration || !pxieTomicOneCalibrated(s->calibration->image,
        sizeof s->calibration->image,pxieLiveOneMode(choice.io)))) return kIOReturnBadArgument;
    if ((passive ? choice.presetKey()!=PXIeRollingFront : ((!choice.oneRecord && !load && !geometry.role) ||
            s->analog->profile.key()!=choice.presetKey() || s->analog->profile.acMask || s->analog->profile.loadMask)) ||
        !s->inputLease.fresh() || !s->trim || !s->trim->ok() || !canArmFull(s,false,true,true,passive) ||
        s->fullPhase!=fast::Phase::fresh || s->comparator || s->jointGate || s->tick || s->launch || s->sense ||
        !client->fullMemory || !client->refPage || client->fullPage || client->pairPage || client->full ||
        client->jointMemory || client->controlMemory || client->ringMemory || s->quarantine || s->quarantineStamps)
        return kIOReturnNotReady;
    PXIeTomicPlan plan{};
    if (!choice.plan(s->calibration->image,sizeof s->calibration->image,plan)) return kIOReturnBadArgument;
    auto pci=s->pci;
    Port port{pci,0,{}};
    if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom) return kIOReturnError;
    client->refPage->clear();
    auto *report=new multi::Report{};
    auto *waves=new Backend(pci,&s->online);
    auto *stamps=new Backend(pci,&s->online);
    auto release=[&]() {delete stamps; delete waves; delete report;};
    if (!report || !waves || !stamps) {
        release();
        return kIOReturnNoMemory;
    }
    bool announced=false;
    // Announce the request only. Any other Live field would describe an arm
    // that a refused request never made.
    if (auto m=OSDictionary::withCapacity(10)) {
        announced=put(m,"PXIeLiveRefInFlight",choice.ordinal) && put(m,"PXIeMultiRecordIO",choice.io) &&
            put(m,"PXIeMultiRecordInFlight",choice.ordinal) &&
            put(m,"PXIeMultiRecordGroupRequest",geometry.grouped ? choice.token():0) &&
            put(m,"PXIeMultiRecordGroupPoints",geometry.grouped ? geometry.points:0) &&
            put(m,"PXIeMultiRecordGroupDivider",geometry.grouped ? choice.divider:0) &&
            put(m,"PXIeMultiRecordGroupPermille",geometry.grouped ? choice.permille:0) &&
            put(m,"PXIeMultiRecordGroupPrior",s->liveRef.ordinal) &&
            put(m,"PXIeMultiRecordGroupProbe",probeOutput) &&
            probe->SetProperties(m)==kIOReturnSuccess;
        m->release();
    }
    if (!announced || !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE) || pci->Open(probe)!=kIOReturnSuccess) {
        release();
        if (auto m=OSDictionary::withCapacity(2)) {
            if (put(m,"PXIeLiveRefInFlight",0) && put(m,"PXIeMultiRecordInFlight",0)) (void)probe->SetProperties(m);
            m->release();
        }
        return kIOReturnNotReady;
    }
    auto &r=*report;
    const bool present=validTarget(pci,port.bar,s);
    topaz::oneChannel::Report single{};
    if (present) {
        Port active=port;
        auto *session=new multi::Session<IOPCIDevice,Port,Backend,Backend>(
            pci,port.bar,active,&s->online,r,*waves,*stamps,client->recordRing,client->refStop);
        auto run=[&]() {
            session->run(s->calibration,s->analog,choice,s->liveRef,s->recordings.rollingStop,
                         s->attachment.entry,PXIeRecordRingRun,probeOutput,reference);
        };
        if (session && choice.oneRecord) {
            single.key=choice.io;
            topaz::oneChannel::Scope<IOPCIDevice,Port,topaz::clockInput::Relock>
                gate{pci,port.bar,port,&s->online,single,{s->calibration,s->trim}};
            // A single alignment covers all hardware rearms. Never stop
            // converter clocks under a DMA engine of unknown ownership.
            gate.acquire([&](uint32_t mode) {
                active.converter=mode;
                run();
                single.unsafe=!r.restored();
                single.stoppedBeforeArm=r.stoppedBeforeArm();
                return r.restored();
            },true);
        } else if (session) run();
        delete session;
    }
    pci->Close(probe);
    // Both mappings stay alive if either engine could not be proved idle.
    if (r.retained) {
        s->quarantine=waves;
        s->quarantineStamps=stamps;
        waves=stamps=nullptr;
    }
    auto journal=s->liveRef;
    const bool refused=choice.oneRecord && !single.entered && single.clean() && !r.attempted;
    const bool clean=present && (refused || (r.restored() && (!choice.oneRecord || single.captured()))) &&
        __atomic_load_n(&s->online,__ATOMIC_ACQUIRE);
    const bool committed=clean && multi::commit(journal,choice,r);
    bool published=false;
    if (auto m=OSDictionary::withCapacity(choice.oneRecord ? 92:64)) {
        const auto &t=r.totals;
        const auto &io=r.front.edge.io;
        published=put(m,"PXIeLiveRefInFlight",0) && put(m,"PXIeMultiRecordInFlight",0) &&
            (!choice.oneRecord || putOneChannel(m,single)) &&
            put(m,"PXIeQuadReferenceTag",r.reference ? uint32_t(PXIeQuadReferenceTag):0) &&
            put(m,"PXIeQuadReferenceSelected",r.referenceSelected) &&
            put(m,"PXIeQuadReferenceReleased",r.referenceReleased) &&
            put(m,"PXIeMultiRecordOrdinal",choice.ordinal) &&
            put(m,"PXIeMultiRecordFault",uint32_t(r.fault)) &&
            put(m,"PXIeMultiRecordStep",uint32_t(r.failedStep)) &&
            put(m,"PXIeMultiRecordAt",r.faultAt) && put(m,"PXIeMultiRecordValue",r.faultValue) &&
            put(m,"PXIeMultiRecordDetail",r.detail) &&
            put(m,"PXIeMultiRecordEnd",uint32_t(r.end)) &&
            put(m,"PXIeMultiRecordProof",r.flags) &&
            put(m,"PXIeMultiRecordRestored",clean) &&
            put(m,"PXIeMultiRecordCommitted",committed) &&
            put(m,"PXIeMultiRecordPoints",r.geometry.points) &&
            put(m,"PXIeMultiRecordSlots",r.geometry.board.slots) &&
            put(m,"PXIeMultiRecordPolicy",r.filling ? PXIeRecordRingFill:PXIeRecordRingCircular) &&
            put(m,"PXIeMultiRecordRequested",r.geometry.board.total) &&
            put(m,"PXIeMultiRecordGroupRole",r.geometry.role) &&
            put(m,"PXIeMultiRecordGroupHoldoff",r.geometry.spacing.ticks()) &&
            put(m,"PXIeMultiRecordGroupIdleChecks",reinterpret_cast<const PXIeRecordRingHeader*>(client->recordRing)->group.idleChecks) &&
            put(m,"PXIeMultiRecordGroupProbeChecks",reinterpret_cast<const PXIeRecordRingHeader*>(client->recordRing)->group.testChecks) &&
            put(m,"PXIeMultiRecordArms",t.runs) &&
            put(m,"PXIeMultiRecordTriggers",registryCounter(t.triggers)) &&
            put(m,"PXIeMultiRecordPublished",registryCounter(t.published)) &&
            put(m,"PXIeMultiRecordOverwritten",registryCounter(t.overwritten)) &&
            put(m,"PXIeMultiRecordDiscarded",registryCounter(t.discarded)) &&
            put(m,"PXIeMultiRecordArmedUS",registryCounter(t.armedUS)) &&
            put(m,"PXIeMultiRecordGapUS",registryCounter(t.gapUS)) &&
            put(m,"PXIeMultiRecordTransfers",r.transfers) &&
            put(m,"PXIeMultiRecordWitnesses",r.witnesses) &&
            put(m,"PXIeMultiRecordWraps",r.wraps) &&
            put(m,"PXIeMultiRecordDMAUS",r.maximumDMA) &&
            put(m,"PXIeMultiRecordBacklog",r.maximumBacklog) &&
            put(m,"PXIeMultiRecordSeekWaits",r.seekWaits) &&
            (clean || (put(m,"PXIeLiveRefRetained",s->quarantine!=nullptr) && put(m,"PXIeLiveRefReady",0) &&
                       put(m,"PXIeLiveRefRestored",0) && put(m,"PXIeLiveRefFailure",1))) &&
            // Report a closed arm to the readers of the Live journal only
            // if the counter really moved and every setting was returned.
            (!committed || (
                put(m,"PXIeLiveRefRetained",0) && put(m,"PXIeLiveRefIO",choice.io) &&
                put(m,"PXIeLiveRefBatch",1u) && put(m,"PXIeLiveRefOrdinal",choice.ordinal) &&
                put(m,"PXIeLiveRefVerifiedThrough",journal.ordinal) &&
                put(m,"PXIeLiveRefBatchFirst",choice.ordinal) &&
                put(m,"PXIeLiveRefLeaseFirst",choice.ordinal) &&
                put(m,"PXIeLiveRefEpoch",s->recordings.closed) &&
                put(m,"PXIeLiveRefKey",choice.key) &&
                put(m,"PXIeLiveRefTest",0) && put(m,"PXIeLiveRefHold",1) &&
                put(m,"PXIeLiveRefAbandoned",0) && put(m,"PXIeLiveRefReady",1) &&
                put(m,"PXIeLiveRefFailure",0) && put(m,"PXIeLiveRefRestored",1) &&
                put(m,"PXIeLiveRefFrontReleased",1) &&
                put(m,"PXIeLiveRefPinsReleased",io.pinsReleased()) &&
                put(m,"PXIeLiveRefReference",journal.lastReference) &&
                put(m,"PXIeLiveBusRequest",0) && put(m,"PXIeLiveBusReadMode",0) &&
                put(m,"PXIeLiveBusHit",0) && put(m,"PXIeLiveBusListener",0) &&
                put(m,"PXIeLiveBusReadyUS",0) && put(m,"PXIeLiveClockKey",0))) &&
            probe->SetProperties(m)==kIOReturnSuccess;
        m->release();
    }
    kern_return_t status=kIOReturnSuccess;
    if (!clean || !published) {
        // The card was not proved idle. Require a new load before any use.
        s->verified=s->compatible=false;
        status=kIOReturnError;
    } else if (refused) {
        // A restored refusal is a tagged scalar receipt. Neither DMA nor
        // the reference selector ran. Never manufacture an empty record.
        static_assert(PXIeRecordRingWords==16);
        uint64_t words[PXIeRecordRingWords]{};
        single.encode(words,s->attachment.entry);
        for (unsigned i=0;i<PXIeRecordRingWords;++i) args->scalarOutput[i]=words[i];
    } else {
        // A stopped run with a fault is still a complete answer: the words
        // say which check failed and whether the ordinal was used.
        uint64_t words[PXIeRecordRingWords]{};
        multi::encode(r,s->attachment.entry,choice.token(),words);
        for (unsigned i=0;i<PXIeRecordRingWords;++i) args->scalarOutput[i]=words[i];
        if (committed) s->liveRef=journal;
    }
    release();
    return status;
}
#endif

// The comparator bridge uses its own private CPU tickets and requires
// the matching centered 1 V, 20 MHz front preflight on both endpoints.
static bool canTestGate(PXIeProbe_IVars *s) {
    return !s->launch && !s->jointGate && !s->comparator && !s->sense && !s->tick &&
        s->fullPhase==fast::Phase::fresh && s->depth.fresh() && s->trim && s->trim->ok() &&
        canArmFull(s) && s->analog->profile.key()==1000;
}

// Each local pair needs a new ordinal after a commit. The connection must
// own the immutable CPU view, the event proof, and every returned page.
namespace receiver=topaz::analog::passive;
// The Registry clients use signed and unsigned 64-bit numbers respectively.
// Publish the unobserved-count sentinel outside the bounded record span,
// with the raw 64-bit value preserved in the controller.
static constexpr uint64_t registryCounter(uint64_t value) {
    return value==UINT64_MAX ? UINT32_MAX:value;
}
static_assert(PXIeCrossStride<UINT32_MAX && registryCounter(UINT64_MAX)==UINT32_MAX &&
              registryCounter(0)==0 && registryCounter(2)==2);
template<class S> static bool streamStop(OSDictionary *fields,const S &session) {
    if (session.accepted) return true;
    const auto *block=session.openWindow();
    if (!put(fields,"PXIeStreamStep",uint32_t(session.stepAtStop)) ||
        !put(fields,"PXIeStreamOpenWindow",block!=nullptr) ||
        !put(fields,"PXIeStreamStage",uint32_t(session.control.failedAt)) ||
        !put(fields,"PXIeStreamElapsedUS",session.control.elapsed)) return false;
    if (!block) return true;
    const auto &w=block->wave;
    const auto &bus=w.bus;
    const auto &point=session.points[session.completed];
    // The failed slot is still owned by the driver. Only counters,
    // status codes and relative times can leave it.
    return put(fields,"PXIeStreamIssue",uint32_t(block->issue(session.completed,session.control.rearmed))) &&
        put(fields,"PXIeStreamWindow",session.completed) &&
        put(fields,"PXIeStreamCursor",point.raw) &&
        put(fields,"PXIeStreamBeforeUS",point.before) &&
        put(fields,"PXIeStreamAfterUS",point.after) &&
        put(fields,"PXIeStreamBeginUS",block->begin) && put(fields,"PXIeStreamEndUS",block->end) &&
        put(fields,"PXIeStreamWaveFlags",w.flags) &&
        put(fields,"PXIeStreamSizeBefore",w.sizeOld) && put(fields,"PXIeStreamSizeAfter",w.sizeFinal) &&
        put(fields,"PXIeStreamWords",w.changed) && put(fields,"PXIeStreamBytes",w.observed) &&
        put(fields,"PXIeStreamFirstSeek",w.firstSeek) && put(fields,"PXIeStreamController",w.controller) &&
        put(fields,"PXIeStreamControllerEnd",w.finalController) &&
        put(fields,"PXIeStreamBusFlags",bus.flags) && put(fields,"PXIeStreamMasterUS",bus.masterUS) &&
        put(fields,"PXIeStreamBusCode",bus.code) && put(fields,"PXIeStreamBusFault",uint32_t(bus.fault)) &&
        put(fields,"PXIeStreamBusStage",uint32_t(bus.failedAt));
}

template<class C> static bool burstStop(OSDictionary *data,const C &run) {
    if constexpr (C::stimulus) {
        const auto &out=run.session.outcome();
        const auto &e=out.edge;
        const auto &r=e.control;
        const auto &d=out.timing;
        const auto &why=out.rejected;
        const auto &detail=why.record;
        // Relative counts only. Never publish the failed waveform, event
        // words, an absolute hardware timestamp or a mapped address.
        static constexpr const char *names[]={
            "PXIeInputOrder0","PXIeInputOrder1","PXIeInputOrder2","PXIeInputOrder3",
            "PXIeInputOrder4","PXIeInputOrder5","PXIeInputOrder6","PXIeInputOrder7"
        };
        const auto groups=out.orderGroups();
        if (groups>sizeof(names)/sizeof(*names)) return false;
        for (unsigned i=0;i<groups;++i) {
            if (!put(data,names[i],out.orderGroup(i))) return false;
        }
        return put(data,"PXIeInputIssue",uint32_t(why.issue)) &&
            put(data,"PXIeInputIssueIndex",why.index) &&
            put(data,"PXIeInputMeasured",registryCounter(why.measured)) &&
            put(data,"PXIeInputLimit",registryCounter(why.threshold)) &&
            put(data,"PXIeInputIndexIssue",uint32_t(detail.kind)) &&
            put(data,"PXIeInputPlanIssue",uint32_t(detail.plan)) &&
            put(data,"PXIeInputLeadTicks",registryCounter(detail.ticks)) &&
            put(data,"PXIeInputTrailTicks",registryCounter(detail.tail)) &&
            put(data,"PXIeInputPhaseLead",registryCounter(detail.phaseLead)) &&
            put(data,"PXIeInputPhaseLag",registryCounter(detail.phaseLag)) &&
            put(data,"PXIeInputWaitUS",e.waitUS) && put(data,"PXIeInputElapsedUS",r.elapsed) &&
            put(data,"PXIeInputBusUS",d.bus.elapsed) && put(data,"PXIeInputReads",r.reads) &&
            put(data,"PXIeInputReadyPolls",r.readyPolls) && put(data,"PXIeInputCheckpoints",out.taken) &&
            put(data,"PXIeInputOutputChecks",out.outputs) && put(data,"PXIeInputTags",d.tags) &&
            put(data,"PXIeInputWords",d.changed) && put(data,"PXIeInputCredit",d.left) &&
            put(data,"PXIeInputClockReturned",e.clockAfter==e.clockBefore);
    }
    return true;
}

template<class C> static bool publishInput(PXIeProbe *probe,const C &run) {
    auto state=probe->ivars;
    const auto &lease=state->inputLease;
    const auto &capture=run.session.outcome();
    const auto &e=run.session.report();
    const auto &r=e.control;
    const auto &a=capture.timing;
    const auto &link=a.bus;
    const bool failed=lease.phase==receiver::Phase::fault;
    PXIeTomicPreset trigger{};
    const auto span=!lease.internal && e.channel<2 &&
        pxieTomicPreset(e.profile.member(e.channel),PXIeStampAPI,&trigger) ? trigger.rangeMV:e.profile.rangeMV;
    auto data=OSDictionary::withCapacity(failed ? (C::stimulus ? 80:56):20);
    if (!data) return false;
    const bool diagnostics=!failed || (burstStop(data,run) &&
        put(data,"PXIeInputBeforeRX",e.before.input) &&
        put(data,"PXIeInputActiveRX",e.active.input) &&
        put(data,"PXIeInputAfterRX",e.after.input) &&
        put(data,"PXIeInputActiveTX",e.active.output) &&
        put(data,"PXIeInputActiveMux",e.active.route) &&
        put(data,"PXIeInputCommands",e.commands) &&
        put(data,"PXIeInputSerialAtArm",capture.serialAtArm) &&
        put(data,"PXIeInputSerialWrites",e.serialWrites) &&
        put(data,"PXIeInputPulses",r.emitted) &&
        put(data,"PXIeInputStates",r.seen) &&
        put(data,"PXIeInputFinal",r.finalState) &&
        put(data,"PXIeInputFrontReturned",e.returned) &&
        put(data,"PXIeInputMasterUS",link.masterUS) &&
        put(data,"PXIeInputEventError",uint32_t(link.fault)) &&
        put(data,"PXIeInputEventAt",link.errorAt) &&
        put(data,"PXIeInputIdleIssues",link.snapshotIssues) &&
        put(data,"PXIeInputIdleWave",link.idleWave) &&
        put(data,"PXIeInputIdleStamp",link.idleStamp) &&
        put(data,"PXIeInputIdleStopped",link.idleStopped) &&
        put(data,"PXIeInputEventFlags",link.flags) &&
        put(data,"PXIeInputControlAt",r.errorAt) &&
        put(data,"PXIeInputObserved",r.errorValue) &&
        put(data,"PXIeInputFlags",r.flags) &&
        put(data,"PXIeInputState",r.state) &&
        put(data,"PXIeInputStatus",r.status) &&
        put(data,"PXIeInputLatchedStatus",capture.latchedStatus) &&
        (!e.profile.loadMask || (put(data,"PXIeInputExpectedStatus",topaz::record::inputStatus(e.profile.loadMask)) &&
         put(data,"PXIeInputHeldStatus",a.statusAtCompletion) &&
         put(data,"PXIeInputReleasedStatus",capture.releasedStatus))) &&
        put(data,"PXIeInputRaw",registryCounter(r.raw)) &&
        put(data,"PXIeInputAfterRaw",registryCounter(r.afterRaw)) &&
        put(data,"PXIeInputEndCount",registryCounter(r.afterRecords)) &&
        put(data,"PXIeInputDraining",a.drainError) &&
        put(data,"PXIeInputLastPhase",run.last.phase) &&
        put(data,"PXIeInputLastFault",run.last.fault) &&
        put(data,"PXIeInputLastAttempt",run.last.number));
    // IORegistry merges dictionaries. Explicitly retire optional fields
    // when the next epoch has different depth, origin or wait settings.
    const bool epoch=lease.internal || (put(data,"PXIeInputEpoch",state->recordings.closed) &&
        put(data,"PXIeInputArm",0) && put(data,"PXIeInputCanWait",0) &&
        put(data,"PXIeInputTarget",2) && put(data,"PXIeInputOrigin",0) &&
        put(data,"PXIeInputSeries",0) && put(data,"PXIeInputCanPair",0) &&
        put(data,"PXIeInputHoldoffTicks",0) && put(data,"PXIeInputDeadlineUS",0));
    const bool ok=diagnostics && epoch &&
        (!lease.stimulus || put(data,"PXIeInputStimulus",1)) &&
        (!lease.internal || lease.stimulus || put(data,"PXIeManualSource",1)) &&
        (!lease.internal || lease.stimulus || topaz::analog::manual::returnKey(run.key) ||
         (put(data,"PXIeManualRound",run.prior.completed+1) &&
          put(data,"PXIeManualReceiver",e.after.input))) &&
        put(data,"PXIeInputReady",lease.closed()) &&
        put(data,"PXIeInputPhase",uint32_t(lease.phase)) &&
        put(data,"PXIeInputFailure",uint32_t(run.error)) &&
        put(data,"PXIeInputReadFailure",uint32_t(run.session.fault())) &&
        put(data,"PXIeInputControl",uint32_t(r.error)) &&
        put(data,"PXIeInputStage",e.stage) &&
        put(data,"PXIeInputKey",run.key) &&
        put(data,"PXIeInputRangeMV",span) &&
        (!lease.wait.number || (put(data,"PXIeInputArm",lease.wait.number) &&
                                  put(data,"PXIeInputCanWait",lease.renewable()))) &&
        (lease.target==2 || put(data,"PXIeInputTarget",lease.target)) &&
        (!lease.wait.series || (put(data,"PXIeInputSeries",1) && put(data,"PXIeInputCanPair",lease.nextPair()))) &&
        (!lease.wait.holdoff.code || put(data,"PXIeInputHoldoffTicks",lease.wait.holdoff.ticks())) &&
        (!lease.wait.window || put(data,"PXIeInputDeadlineUS",lease.wait.deadline())) &&
        (!lease.origin.code || put(data,"PXIeInputOrigin",lease.origin.code)) &&
        put(data,"PXIeInputRecords",registryCounter(r.records)) &&
        put(data,"PXIeInputPolls",r.polls) &&
        put(data,"PXIeInputObservedUS",capture.doneUS) &&
        put(data,"PXIeInputEventBytes",a.observed) &&
        put(data,"PXIeInputMaster",bool(link.flags&topaz::dma::link::requested)) &&
        put(data,"PXIeInputRestored",capture.restored() && state->verified && !state->quarantine) &&
        put(data,"PXIeInputRetained",state->quarantine!=nullptr) &&
        put(data,"PXIeInputPages",run.batch.delivered()) &&
        put(data,"PXIeInputFrames",run.session.framesRead()) &&
        put(data,"PXIeInputTransfers",run.session.transfers()) &&
        probe->SetProperties(data)==kIOReturnSuccess;
    data->release();
    return ok;
}

template<bool local,class Controller>
static kern_return_t inputLocked(PXIeClient_IVars *client,PXIeProbe *probe,uint64_t selector,
                                  IOUserClientMethodArguments *args,Controller *&run) {
    constexpr uint64_t begin=local?PXIeManualBegin:PXIeInputBegin;
    constexpr uint64_t next=local?PXIeManualPage:PXIeInputPage;
    constexpr uint64_t finish=local?PXIeManualCommit:PXIeInputCommit;
    constexpr uint64_t check=local?PXIeManualQuery:PXIeInputQuery;
    auto s=probe->ivars;
    if (args->structureOutput || args->structureOutputMaximumSize || args->scalarOutputCount!=16)
        return kIOReturnBadArgument;
    auto &lease=s->inputLease;
    if (!lease.fresh() && lease.target!=Controller::target) return kIOReturnNotReady;
    auto out=args->scalarOutput;
    if (!lease.fresh() && (lease.internal!=local || lease.stimulus!=Controller::stimulus)) return kIOReturnNotReady;
    if (selector==check)
        return lease.query(s->attachment.entry,out) ? kIOReturnSuccess:kIOReturnNotReady;
    auto *mapped=[&]() -> typename Controller::Page * {
        if constexpr (Controller::pairBuffer) return client->pairPage;
        else return client->fullPage;
    }();
    if (!mapped || !client->fullMemory || client->jointMemory || client->joint || client->jointBurst || client->jointEight || client->jointSixteen ||
        client->jointFour || client->jointInputEight || client->jointInputSixteen || client->full ||
        !s->pci || !s->verified || !s->compatible || s->quarantine ||
        !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE)) return kIOReturnNotReady;
    auto &page=*mapped;
    const uint64_t request=args->scalarInput[2];
    bool ok=false;
    if (selector==begin) {
        if (run || s->fullPhase!=fast::Phase::fresh ||
            !canArmFull(s,local,true,!local) || !s->trim || !s->trim->ok()) return kIOReturnNotReady;
        if constexpr (Controller::stimulus) {
            const bool a=devices.a.enabled && s->attachment.isA();
            const bool b=devices.b.enabled && s->attachment.isB();
            if (!lease.fresh() || a==b || !topaz::analog::burst::accepts(request,Controller::target) ||
                !topaz::analog::burst::matches(s->analog->profile,uint32_t(request)))
                return kIOReturnBadArgument;
        } else if constexpr (local) {
            // Only the historical offset-return experiment depends on the
            // physical A/B identity. Local references never export a line.
            const bool physical=topaz::analog::manual::returnKey(uint32_t(request));
            const bool a=physical ? devices.a.enabled && s->attachment.isA():moduleAllowed(s->attachment);
            const bool b=physical && devices.b.enabled && s->attachment.isB();
            if (!topaz::analog::manual::SlotReport<Controller::target>::accepts(request,lease.history) ||
                !topaz::analog::manual::matches(uint32_t(request),s->analog->profile.key(),a,b))
                return kIOReturnBadArgument;
        } else {
            PXIeTomicPlan plan{};
            if (!lease.accepts(s->attachment.entry,request) || receiver::requestedSlots(request)!=Controller::target ||
                !pxieInputPlanForPreset(s->calibration->image,sizeof s->calibration->image,uint32_t(request),
                               s->analog->profile.key(),&plan)) return kIOReturnBadArgument;
        }
        run=new Controller{};
        if (!run) return kIOReturnNoMemory;
        if constexpr (!local) {
            if (lease.fresh() && s->recordings.rollingReady())
                run->session.afterLive(s->recordings.rollingStop);
        }
        if (!run->begin(lease,s->attachment.entry,request)) return kIOReturnNotReady;
        s->sealedInput={};
        auto pci=s->pci;
        Port port{pci,0,{}};
        auto reason=fast::Failure::context;
        if (mach_timebase_info(&port.scale)==KERN_SUCCESS && port.scale.numer && port.scale.denom &&
            pci->Open(probe)==kIOReturnSuccess) {
            if (validTarget(pci,port.bar,s)) {
                using Backend=topaz::dma::MapBackend;
                auto pool=new Backend(pci,&s->online);
                reason=fast::Failure::allocation;
                if (pool) {
                    auto release=[&](Backend *backend,const topaz::dma::link::Result &bus) {
                        if (bus.flags&topaz::dma::link::retained) s->quarantine=backend;
                        else delete backend;
                    };
                    reason=fast::Failure::timing;
                    if constexpr (Controller::stimulus) {
                        ok=run->session.acquire(pci,port.bar,port,&s->online,
                            s->calibration,s->analog,run->key,*pool,release);
                    } else if constexpr (local) {
                        ok=run->session.acquire(pci,port.bar,port,&s->online,
                            s->calibration,s->analog,run->key,*pool,release,run->prior);
                    } else {
                        ok=run->session.acquire(pci,port.bar,port,&s->online,
                            s->calibration,s->analog,run->key,*pool,release);
                        const auto &observed=run->session.outcome();
                        ok=ok || (observed.status==receiver::Status::expired && observed.noTransfer());
                    }
                }
            }
            pci->Close(probe);
        }
        if (ok && !s->quarantine) ok=run->bootstrap(lease,page,out);
        else ok=run->abort(lease,page,reason);
    } else {
        if (!run || run->entry!=s->attachment.entry || !run->owns(lease)) return kIOReturnNotReady;
        if (selector==next) {
            if (!run->batch.mayRead(s->attachment.entry,request)) return kIOReturnNotReady;
            BufferInput input(probe);
            auto read=[&](auto &wave) {return input.read(wave);};
            ok=run->advance(lease,page,s->attachment.entry,request,out,read);
        } else if (selector==finish) {
            if (request!=Controller::pages+1) return kIOReturnBadArgument;
            ok=run->commit(lease,page,s->attachment.entry,request,out);
        } else return kIOReturnUnsupported;
    }
    if (ok && !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE))
        ok=run->abort(lease,page,fast::Failure::offline);
    if (!ok) {
        if (lease.phase!=receiver::Phase::fault) run->abort(lease,page,fast::Failure::context);
        s->verified=s->compatible=false;
    }
    if ((!ok || selector!=next || lease.phase==receiver::Phase::received ||
         run->batch.delivered()%Controller::perSlot==0) && !publishInput(probe,*run)) {
        run->abort(lease,page,fast::Failure::publish);
        s->verified=s->compatible=false;
        return kIOReturnError;
    }
    if constexpr (!local) {
        if (ok && lease.closed() && !s->quarantine) {
            const auto &capture=run->session.outcome();
            const auto &control=run->session.report().control;
            if (capture.restored() && control.finalState==1 &&
                (capture.received() || capture.noTransfer()))
                s->sealedInput={control.afterRaw,control.afterRecords,true};
        }
    }
    return ok ? kIOReturnSuccess:kIOReturnError;
}

// On failure retain the original observations. Reading the live registers
// after controller cleanup cannot recover a spurious reference or its time.
static bool publishFastTrace(OSDictionary *out,const topaz::analog::FullEdge &e) {
    static_assert(topaz::analog::checkpoints<=10);
    if (e.taken>topaz::analog::checkpoints) return false;
    for (unsigned i=0;i<e.taken;++i) {
        const auto &p=e.point[i];
        char state[]="PXIeFastPoint0State",status[]="PXIeFastPoint0Status";
        char us[]="PXIeFastPoint0US",position[]="PXIeFastPoint0Position",done[]="PXIeFastPoint0Done";
        constexpr auto digit=sizeof("PXIeFastPoint")-1;
        state[digit]=status[digit]=us[digit]=position[digit]=done[digit]=char('0'+i);
        if (!put(out,state,p.state) || !put(out,status,p.status) || !put(out,us,p.us) ||
            !put(out,position,p.raw) || !put(out,done,p.done)) return false;
    }
    return put(out,"PXIeFastBeforeTX",e.before.output) &&
        put(out,"PXIeFastBeforeRX",e.before.input) && put(out,"PXIeFastBeforeMux",e.before.route) &&
        put(out,"PXIeFastPriorRX",e.previousReceiver) && put(out,"PXIeFastControlValue",e.control.errorValue) &&
        put(out,"PXIeFastPCIRestored",(e.control.flags&topaz::record::restored)!=0) &&
        put(out,"PXIeFastFrontReturned",e.returned);
}

static bool publishFastTiming(OSDictionary *out,const topaz::dma::RecordEvents &events) {
    for (unsigned i=0;i<2;++i) {
        fast::TimingObservation t;
        if (!t.read(events,i)) return true;
        char pre[]="PXIeFastTime0Pre",stop[]="PXIeFastTime0Stop",phase[]="PXIeFastTime0Phase";
        char delta[]="PXIeFastTime0Distance",early[]="PXIeFastTime0Early";
        constexpr auto digit=sizeof("PXIeFastTime")-1;
        pre[digit]=stop[digit]=phase[digit]=delta[digit]=early[digit]=char('0'+i);
        if (!put(out,pre,t.pre) || !put(out,stop,t.stop) || !put(out,phase,t.phase) ||
            !put(out,delta,t.coarseDistance) || !put(out,early,t.early)) return false;
    }
    return true;
}

static bool publishFull(PXIeProbe *probe,const fast::Controller &run) {
    auto s=probe->ivars;
    const auto &report=run.session.report();
    const auto &events=run.session.events();
    const bool failed=s->fullPhase==fast::Phase::fault;
    auto data=OSDictionary::withCapacity(failed ? 112:16);
    if (!data) return false;
    // Registry diagnostics contain no raw samples, addresses of DMA
    // buffers, or calibration values. Success keeps the same fixed schema.
    const auto &last=run.last;
    const bool details=!failed || (publishFastTrace(data,report) && publishFastTiming(data,events) &&
        put(data,"PXIeFastControlFlags",report.control.flags) &&
        put(data,"PXIeFastControlAt",report.control.errorAt) &&
        put(data,"PXIeFastControlPoints",report.taken) &&
        put(data,"PXIeFastControlWrites",report.serialWrites) &&
        put(data,"PXIeFastEventFlags",events.bus.flags) &&
        put(data,"PXIeFastEventAt",events.bus.errorAt) &&
        put(data,"PXIeFastEventStage",uint32_t(events.bus.failedAt)) &&
        put(data,"PXIeFastAttempt",last.number) &&
        put(data,"PXIeFastSlot",last.slot) && put(data,"PXIeFastSeek",last.seek) &&
        put(data,"PXIeFastWaveFlags",last.flags) &&
        put(data,"PXIeFastLinkFlags",last.busFlags) &&
        put(data,"PXIeFastLinkStage",last.phase) &&
        put(data,"PXIeFastLinkFailure",last.fault) &&
        put(data,"PXIeFastLinkAt",last.at) && put(data,"PXIeFastMasterUS",last.masterUS));
    const bool valid=details && put(data,"PXIeFastPhase",uint32_t(s->fullPhase)) &&
        put(data,"PXIeFastFailure",uint32_t(run.error)) &&
        put(data,"PXIeFastReadFailure",uint32_t(run.session.fault())) &&
        put(data,"PXIeFastStage",report.stage) && put(data,"PXIeFastControl",uint32_t(report.control.error)) &&
        put(data,"PXIeFastChoice",report.selection) &&
        put(data,"PXIeFastRound",run.round) &&
        put(data,"PXIeFastLastLo",uint32_t(s->fullSeries.reference)) &&
        put(data,"PXIeFastLastHi",uint32_t(s->fullSeries.reference>>32)) &&
        put(data,"PXIeFastInput",report.channel) && put(data,"PXIeFastRising",report.rising) &&
        put(data,"PXIeFastRestored",report.ok() && !s->quarantine && s->verified) &&
        put(data,"PXIeFastRetained",s->quarantine!=nullptr) &&
        put(data,"PXIeFastEventFailure",uint32_t(events.bus.fault)) &&
        put(data,"PXIeFastEventBytes",events.observed) && put(data,"PXIeFastTags",events.tags) &&
        put(data,"PXIeFastPages",run.batch.delivered()) && put(data,"PXIeFastFrames",run.session.framesRead()) &&
        put(data,"PXIeFastTransfers",run.session.transfers()) &&
        put(data,"PXIeFastReady",run.batch.accepted() && s->fullPhase==fast::Phase::committed) &&
        probe->SetProperties(data)==kIOReturnSuccess;
    data->release();
    return valid;
}

// The start call arms one two-segment acquisition. The next 106 calls
// can only read completed slots, in sequence, through the same connection.
static kern_return_t fullCommand(PXIeClient_IVars *client,PXIeProbe *probe,uint64_t selector,
                                 IOUserClientMethodArguments *args) {
    auto s=probe->ivars;
    MethodLock lock(s,selector);
    if (!lock.flag) return kIOReturnBusy;
    if (args->structureOutput || args->structureOutputMaximumSize || args->scalarOutputCount!=16)
        return kIOReturnBadArgument;
    if (client->jointMemory || client->joint || client->jointBurst || client->jointEight || client->jointSixteen ||
        client->jointFour || client->jointInputEight || client->jointInputSixteen || !client->fullMemory || !client->fullPage || !s->pci || !s->verified || !s->compatible ||
        s->quarantine || !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE)) return kIOReturnNotReady;
    auto &phase=s->fullPhase;
    auto &page=*client->fullPage;
    auto &run=client->full;
    auto out=args->scalarOutput;
    bool ok=false;
    if (selector==PXIeFullBegin) {
        if (run || !canArmFull(s)) return kIOReturnNotReady;
        const uint64_t requestID=args->scalarInput[2];
        if (!s->fullSeries.accepts(phase,requestID)) return kIOReturnBadArgument;
        const topaz::analog::FullTrigger request(requestID&65535);
        PXIeTomicPlan plan{};
        if (!s->calibration || !pxieTomicEdgePlanForRange(s->calibration->image,sizeof s->calibration->image,
                request.key,s->analog->profile.filterMHz(),s->analog->profile.rangeMV,&plan)) return kIOReturnBadArgument;
        run=new fast::Controller{};
        if (!run) return kIOReturnNoMemory;
        if (!run->begin(phase,s->attachment.entry,s->fullSeries)) return kIOReturnNotReady;
        auto pci=s->pci;
        Port port{pci,0,{}};
        auto reason=fast::Failure::context;
        if (mach_timebase_info(&port.scale)==KERN_SUCCESS && port.scale.numer && port.scale.denom &&
            pci->Open(probe)==kIOReturnSuccess) {
            if (validTarget(pci,port.bar,s)) {
                using Backend=topaz::dma::MapBackend;
                auto pool=new Backend(pci,&s->online);
                reason=fast::Failure::allocation;
                if (pool) {
                    auto release=[&](Backend *backend,const topaz::dma::link::Result &bus) {
                        if (bus.flags&topaz::dma::link::retained) s->quarantine=backend;
                        else delete backend;
                    };
                    reason=fast::Failure::timing;
                    ok=run->session.acquire(pci,port.bar,port,&s->online,s->calibration,s->analog,
                                             request,*pool,release,run->prior,run->previousReceiver);
                }
            }
            pci->Close(probe);
        }
        if (ok && !s->quarantine) ok=run->bootstrap(phase,page,out);
        else ok=run->abort(phase,page,reason);
    } else {
        if (!run || run->entry!=s->attachment.entry || !s->fullSeries.matches(run->round,run->prior) ||
            s->fullSeries.receiver!=run->previousReceiver)
            return kIOReturnNotReady;
        const auto sequence=args->scalarInput[2];
        if (selector==PXIeFullPage) {
            if (!run->batch.mayRead(s->attachment.entry,sequence)) return kIOReturnNotReady;
            BufferInput input(probe);
            auto read=[&](auto &wave) {return input.read(wave);};
            ok=run->advance(phase,page,s->attachment.entry,sequence,out,read);
        } else {
            if (selector!=PXIeFullCommit || sequence!=PXIeFullBatches+1) return kIOReturnBadArgument;
            ok=run->commit(phase,page,s->attachment.entry,sequence,out,s->fullSeries);
        }
    }
    if (ok && !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE))
        ok=run->abort(phase,page,fast::Failure::offline);
    if (!ok) {
        if (phase!=fast::Phase::fault) run->abort(phase,page,fast::Failure::context);
        s->verified=s->compatible=false;
    }
    if ((!ok || selector!=PXIeFullPage || phase==fast::Phase::received ||
         run->batch.delivered()==fast::Page::perSlot) && !publishFull(probe,*run)) {
        run->abort(phase,page,fast::Failure::publish);
        s->verified=s->compatible=false;
        return kIOReturnError;
    }
    return ok ? kIOReturnSuccess:kIOReturnError;
}

static bool committedJoint(PXIeProbe_IVars *s) {
    return s->jointSession && s->jointSteps==4 && !s->jointFixed &&
           s->fullPhase==fast::Phase::committed && s->jointSeries.complete() && s->jointSeries.archived &&
           s->fullSeries.available(fast::Phase::fresh) && fullPrerequisites(s,false,true,false) &&
           !s->analog->profile.split() && (s->analog->profile.key()==1000 ||
            (s->oscillator.eligible && s->analog->profile.key()==PXIeWidePilotFront)) &&
           s->analog->profile.word(0) && s->analog->profile.word(1) && s->trim && s->trim->ok();
}

static bool canContinueJoint(PXIeProbe_IVars *s) {
    return s->jointSeries.next() && committedJoint(s);
}

// A client must finish and archive the complete record before this
// separate transaction. No DMA mapping or barrier is required here.
static kern_return_t alignClock(PXIeProbe *probe,PXIeProbe_IVars *s,IOUserClientMethodArguments *args) {
    namespace osc=topaz::oscillator;
    if (args->structureOutput || args->structureOutputMaximumSize || args->scalarOutputCount!=16)
        return kIOReturnBadArgument;
    const bool source=s->attachment.isA();
    auto &session=s->oscillator;
    auto &history=s->jointSeries;
    const osc::Request request{args->scalarInput[2]};
    if (!committedJoint(s) || !session.accepts(source,history,request)) return kIOReturnNotReady;
    auto pci=s->pci;
    Port port{pci,0,{}};
    if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
        return kIOReturnNotReady;
    osc::Trial r;
    if (!session.begin(source,history,request,r)) return kIOReturnNotReady;
    if (pci->Open(probe)==kIOReturnSuccess) {
        const bool valid=validTarget(pci,port.bar,s);
        osc::Set<IOPCIDevice,Port> op{pci,port.bar,port,&s->online,r};
        op.run(valid,source,*s->calibration);
        pci->Close(probe);
    } else r.fail(osc::Error::target);
    if (!__atomic_load_n(&s->online,__ATOMIC_ACQUIRE)) r.fail(osc::Error::disconnected);
    bool published=false;
    if (auto m=OSDictionary::withCapacity(20)) {
        published=put(m,"PXIeOscStep",request.step()) && put(m,"PXIeOscAmount",request.amount()) &&
            put(m,"PXIeOscReference",history.last) && put(m,"PXIeOscZero",r.scale.zero) &&
            put(m,"PXIeOscStepAS",r.scale.stepAS) && put(m,"PXIeOscPrior",r.prior) &&
            put(m,"PXIeOscCode",r.code) && put(m,"PXIeOscReads",r.reads) &&
            put(m,"PXIeOscWrites",r.writes) && put(m,"PXIeOscReadyPolls",r.ready) &&
            put(m,"PXIeOscChecks",r.checks) && put(m,"PXIeOscElapsed",r.elapsed) &&
            put(m,"PXIeOscRestored",r.restored) && put(m,"PXIeOscReady",r.good()) &&
            put(m,"PXIeOscFailure",uint32_t(r.error)) && put(m,"PXIeOscAt",r.at) &&
            put(m,"PXIeOscLast",r.last) && probe->SetProperties(m)==kIOReturnSuccess;
        m->release();
    }
    if (!published) r.fail(osc::Error::publish);
    session.close(history,r);
    if (!r.good() || session.done!=request.step()) {
        s->verified=s->compatible=false;
        s->fullPhase=fast::Phase::fault;
    }
    r.encode(args->scalarOutput,s->attachment.entry,history.last);
    return kIOReturnSuccess;
}

static bool canArmJoint(PXIeProbe_IVars *s,bool grouped=false) {
    if (grouped && (!s->inputLease.fresh() || s->fullPhase!=fast::Phase::fresh)) return false;
    if (s->fullPhase!=fast::Phase::fresh) return canContinueJoint(s);
    return canArmFull(s,grouped,true) && s->analog->profile.word(0) && s->analog->profile.word(1) &&
           s->trim && s->trim->ok();
}

// Publish first-failure evidence before the calling connection can vanish.
// The service, not a writable ticket or a caller-supplied argument, owns
// the phase, device role and the terminal state.
template<class Controller>
static bool publishJoint(PXIeProbe *probe,const Controller &run) {
    auto s=probe->ivars;
    const auto &e=run.endpoint;
    const auto &h=e.order;
    const auto &b=e.sink;
    const auto &events=e.timing;
    const auto &last=run.last;
    const bool source=s->moduleJoint ? s->moduleSender:s->attachment.isA();
    const auto &control=source ? e.edge.control:b.control;
    const bool failed=s->fullPhase==fast::Phase::fault;
    auto d=OSDictionary::withCapacity(failed ? 125:26);
    if (!d) return false;
    const bool extra=!failed || (
        (!source || publishFastTrace(d,e.edge)) &&
        put(d,"PXIeJointControlFlags",control.flags) &&
        put(d,"PXIeJointAt",control.errorAt) && put(d,"PXIeJointObserved",control.errorValue) &&
        put(d,"PXIeJointState",control.state) && put(d,"PXIeJointRecords",control.records) &&
        put(d,"PXIeJointTX",h.enableRead) && put(d,"PXIeJointTXOff",h.offRead) &&
        put(d,"PXIeJointRouteRestored",h.restored) && put(d,"PXIeJointPoints",e.edge.taken) &&
        put(d,"PXIeJointSerialWrites",source ? e.edge.serialWrites:e.front.writes) &&
        put(d,"PXIeJointFrontPhase",e.front.phase) && put(d,"PXIeJointFrontFailure",e.front.failure) &&
        put(d,"PXIeJointFrontAt",e.front.at) && put(d,"PXIeJointFrontChecks",e.front.checks) &&
        put(d,"PXIeJointArmedPolls",h.armed.polls) &&
        put(d,"PXIeJointReturnedPolls",source ? h.returned.polls:b.barrierPolls) &&
        put(d,"PXIeJointEntered",b.entered) && put(d,"PXIeJointPassed",b.passed) &&
        put(d,"PXIeJointB0",b.slots[0].raw) && put(d,"PXIeJointB1",b.slots[1].raw) &&
        put(d,"PXIeJointEventStage",uint32_t(events.bus.failedAt)) &&
        put(d,"PXIeJointEventFlags",events.bus.flags) &&
        put(d,"PXIeJointEventAt",events.bus.errorAt) &&
        put(d,"PXIeJointWaveSlot",last.slot) && put(d,"PXIeJointWaveFlags",last.flags) &&
        put(d,"PXIeJointLinkFlags",last.busFlags) && put(d,"PXIeJointLinkStage",last.phase) &&
        put(d,"PXIeJointLinkAt",last.at) && put(d,"PXIeJointLinkFailure",last.fault) &&
        put(d,"PXIeJointLinkObserved",last.value) && put(d,"PXIeJointWaveSeek",last.seek) &&
        put(d,"PXIeJointSeekPolls",last.seekPolls) && put(d,"PXIeJointFirstSeek",last.firstSeek) &&
        put(d,"PXIeJointSeekState",last.seekStatus) && put(d,"PXIeJointSeekWait",last.seekWait) &&
        put(d,"PXIeJointLinkMasterUS",last.masterUS));
    // An intentional two-card expiry cancels the deferred link before
    // any credit or bus mastering. Retain the link reason separately.
    // Separate latch, STOP and count evidence even if the exchange aborts.
    // These values are already in the context. No extra PCI I/O is needed.
    const bool observed=!failed || !e.natural || (
        put(d,"PXIeJointBeforeStopStatus",source ? e.exporter.beforeStopStatus:e.observation.status) &&
        put(d,"PXIeJointAfterStopStatus",control.status) &&
        put(d,"PXIeJointBeforeStopCount",control.records) &&
        put(d,"PXIeJointAfterStopCount",control.afterRecords) &&
        put(d,"PXIeJointStopState",control.finalState) &&
        put(d,"PXIeJointStopRaw",control.afterRaw) &&
        put(d,"PXIeJointStopAcknowledged",source ? !!e.exporter.stopAck:!!e.observation.stopChecked));
    const bool noCredit=!failed && e.acceptedExpiry() &&
        !h.masterOn && !b.masterRequested && !events.observed && !events.tags &&
        events.bus.fault==topaz::dma::link::Fault::prerequisite;
    const bool measured=!e.natural || (
        put(d,"PXIeJointNoCreditReason",noCredit ? uint32_t(events.bus.fault):0) &&
        put(d,"PXIeJointInput",1) && put(d,"PXIeJointInputCount",e.records()) &&
        (Controller::pageCount==106 || put(d,"PXIeJointInputTarget",Controller::pageCount/fast::Page::perSlot)) &&
        put(d,"PXIeJointExpired",e.expired) && put(d,"PXIeJointMaster",source ? h.masterOn!=0:b.masterRequested) &&
        put(d,"PXIeJointInputPolls",control.polls) &&
        (!e.holdoff.code || put(d,"PXIeJointHoldoffTicks",e.holdoff.ticks())) &&
        (!e.window || put(d,"PXIeJointDeadlineUS",e.window==1 ? PXIeInputMediumUS:PXIeInputLongUS)) &&
        (!e.origin.code || put(d,"PXIeJointPretrigger",e.origin.before())));
    const bool ok=observed && measured && extra &&
        (!s->moduleJoint || (put(d,"PXIeFleetJoint",1u) &&
                             put(d,"PXIeFleetReadbackExit",uint32_t(s->readbackExit)))) &&
        put(d,"PXIeJointPhase",uint32_t(s->fullPhase)) &&
        put(d,"PXIeJointChoice",source ? e.edge.selection:0u) &&
        put(d,"PXIeJointPreset",e.preset()) &&
        put(d,"PXIeJointSource",source) && put(d,"PXIeJointStage",source ? e.edge.stage:b.stage) &&
        put(d,"PXIeJointFailure",uint32_t(run.failure)) &&
        put(d,"PXIeJointControl",uint32_t(control.error)) &&
        put(d,"PXIeJointReadFailure",uint32_t(e.fault())) &&
        put(d,"PXIeJointEventFailure",noCredit ? 0:uint32_t(events.bus.fault)) &&
        put(d,"PXIeJointEventBytes",events.observed) && put(d,"PXIeJointTags",events.tags) &&
        put(d,"PXIeJointRestored",(control.flags&topaz::record::restored) && !s->quarantine && s->verified) &&
        put(d,"PXIeJointRetained",s->quarantine!=nullptr) && put(d,"PXIeJointPages",run.pages.delivered()) &&
        put(d,"PXIeJointFrames",e.framesRead()) && put(d,"PXIeJointTransfers",e.transfers()) &&
        put(d,"PXIeJointReady",run.pages.accepted() && s->fullPhase==fast::Phase::committed) &&
        probe->SetProperties(d)==kIOReturnSuccess;
    d->release();
    return ok;
}

template<unsigned N> static bool publishSteps(PXIeProbe *probe,const jointBurst::TrainController<N> &run) {
    auto s=probe->ivars;
    const auto &e=run.endpoint;
    const auto &r=e.control();
    const auto &d=e.timing();
    const auto &last=run.last;
    const bool source=s->attachment.isA();
    const bool failed=s->fullPhase==fast::Phase::fault;
    auto m=OSDictionary::withCapacity(failed ? 76:30);
    if (!m) return false;
    const bool details=!failed || (
        put(m,"PXIeJointAt",r.errorAt) && put(m,"PXIeJointObserved",r.errorValue) &&
        put(m,"PXIeJointControlFlags",r.flags) && put(m,"PXIeJointState",r.state) &&
        put(m,"PXIeJointRecords",r.records==UINT64_MAX ? UINT32_MAX:r.records) && put(m,"PXIeJointTX",e.order.enableRead) &&
        put(m,"PXIeJointIdleIssues",d.bus.snapshotIssues) && put(m,"PXIeJointIdleWave",d.bus.idleWave) &&
        put(m,"PXIeJointIdleStamp",d.bus.idleStamp) && put(m,"PXIeJointIdleStopped",d.bus.idleStopped) &&
        put(m,"PXIeJointOpenRX",source ? e.source.edge.before.input:e.sink.state.before.input) &&
        put(m,"PXIeJointOldCount",r.initialRecords==UINT64_MAX ? UINT32_MAX:r.initialRecords) &&
        put(m,"PXIeJointOldTimestampBytes",d.preArmCount==UINT64_MAX ? UINT32_MAX:d.preArmCount) &&
        put(m,"PXIeJointTXOff",e.order.offRead) && put(m,"PXIeJointRouteRestored",e.order.restored) &&
        put(m,"PXIeJointPoints",source ? e.source.taken:e.sink.visits) &&
        put(m,"PXIeJointFrontPhase",e.front.phase) && put(m,"PXIeJointFrontFailure",e.front.failure) &&
        put(m,"PXIeJointFrontAt",e.front.at) && put(m,"PXIeJointFrontChecks",e.front.checks) &&
        put(m,"PXIeJointArmedPolls",e.order.armed.polls) &&
        put(m,"PXIeJointReturnedPolls",source ? e.order.returned.polls:e.sink.state.barrierPolls) &&
        put(m,"PXIeJointEventStage",uint32_t(d.bus.failedAt)) &&
        put(m,"PXIeJointEventFlags",d.bus.flags) && put(m,"PXIeJointEventAt",d.bus.errorAt) &&
        put(m,"PXIeJointWaveSlot",last.slot) && put(m,"PXIeJointWaveFlags",last.flags) &&
        put(m,"PXIeJointLinkFlags",last.busFlags) && put(m,"PXIeJointLinkStage",last.phase) &&
        put(m,"PXIeJointLinkAt",last.at) && put(m,"PXIeJointLinkFailure",last.fault) &&
        put(m,"PXIeJointLinkObserved",last.value) && put(m,"PXIeJointWaveSeek",last.seek) &&
        put(m,"PXIeJointSeekPolls",last.seekPolls) && put(m,"PXIeJointFirstSeek",last.firstSeek) &&
        put(m,"PXIeJointSeekState",last.seekStatus) && put(m,"PXIeJointSeekWait",last.seekWait) &&
        put(m,"PXIeJointLinkMasterUS",last.masterUS));
    const auto &series=s->jointSeries;
    const bool reported=series.fresh() || (N==4 &&
        put(m,"PXIeJointPass",series.pass) && put(m,"PXIeJointPrevious",series.previous) &&
        put(m,"PXIeJointFirst",series.first) && put(m,"PXIeJointLast",series.last) &&
        put(m,"PXIeJointArchived",!failed && series.archived));
    const auto &gate=e.order.pulse;
    const bool pulseSafe=!failed || !e.pulse || (
        put(m,"PXIeJointPulseSource",gate.requested) &&
        put(m,"PXIeJointPulseWrites",gate.writes) && put(m,"PXIeJointPulseChecks",gate.checks) &&
        put(m,"PXIeJointPulseCount",gate.completed) && put(m,"PXIeJointPulseRouted",gate.routed) &&
        put(m,"PXIeJointPulseStarted",gate.started) && put(m,"PXIeJointPulseStopped",gate.stopped) &&
        put(m,"PXIeJointPulseReleased",gate.released) && put(m,"PXIeJointPulseRestored",gate.restored));
    const bool ok=details && reported && pulseSafe && put(m,"PXIeJointBurstCount",N) &&
        put(m,"PXIeJointPhase",uint32_t(s->fullPhase)) && put(m,"PXIeJointChoice",source ? e.source.request():0u) &&
        put(m,"PXIeJointPreset",source ? e.source.edge.profile.key():e.front.preset) &&
        put(m,"PXIeJointSource",source) &&
        put(m,"PXIeJointStage",source ? e.source.edge.stage:e.sink.state.stage) &&
        put(m,"PXIeJointFailure",uint32_t(run.failure)) && put(m,"PXIeJointControl",uint32_t(r.error)) &&
        put(m,"PXIeJointReadFailure",uint32_t(e.fault())) &&
        put(m,"PXIeJointEventFailure",uint32_t(d.bus.fault)) && put(m,"PXIeJointEventBytes",d.observed) &&
        put(m,"PXIeJointTags",d.tags) &&
        put(m,"PXIeJointRestored",(r.flags&topaz::record::restored) && !s->quarantine && s->verified) &&
        put(m,"PXIeJointRetained",s->quarantine!=nullptr) && put(m,"PXIeJointPages",run.pages.delivered()) &&
        put(m,"PXIeJointFrames",e.framesRead()) && put(m,"PXIeJointTransfers",e.transfers()) &&
        put(m,"PXIeJointReady",run.pages.accepted() && s->fullPhase==fast::Phase::committed) &&
        probe->SetProperties(m)==kIOReturnSuccess;
    m->release();
    return ok;
}

template<unsigned steps,unsigned fixed=0,class Controller>
static kern_return_t jointCommand(PXIeClient_IVars *client,PXIeProbe *probe,uint64_t selector,
                                  IOUserClientMethodArguments *args,Controller *&run) {
    constexpr bool burst=steps!=0;
    static_assert(!burst || (!fixed && fast::stepBegin(steps)));
    static_assert(!fixed || fast::fixedBegin(fixed));
    constexpr unsigned slots=fixed ? fixed:2;
    static_assert(Controller::pageCount==fast::Page::perSlot*(burst ? steps:slots));
    constexpr uint64_t begin=fixed ? fast::fixedBegin(fixed):burst ? fast::stepBegin(steps):PXIeJointBegin;
    constexpr uint64_t fetch=begin+1,finish=begin+2;
    auto s=probe->ivars;
    MethodLock lock(s,selector);
    if (!lock.flag) return kIOReturnBusy;
    if (args->structureOutput || args->structureOutputMaximumSize || args->scalarOutputCount!=16)
        return kIOReturnBadArgument;
    if (!client->fullMemory || !client->fullPage || !client->jointMemory || !client->jointControl ||
        client->full || !s->pci || !s->verified || !s->compatible || s->quarantine ||
        !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE)) return kIOReturnNotReady;
    auto &phase=s->fullPhase;
    auto &page=*client->fullPage;
    if ((steps!=4 && client->jointBurst) || (steps!=8 && client->jointEight) ||
        (steps!=16 && client->jointSixteen) || (fixed!=4 && client->jointFour) ||
        (fixed!=8 && client->jointInputEight) || (fixed!=16 && client->jointInputSixteen) ||
        ((fixed || burst) && client->joint)) return kIOReturnNotReady;
    auto out=args->scalarOutput;
    bool source=s->moduleJoint ? s->moduleSender:s->attachment.isA();
    const auto sequence=args->scalarInput[2];
    bool ok=false;
    if (selector==begin) {
        const bool grouped=args->scalarInputCount==4;
        bool blocks=false;
        if (run || !canArmJoint(s,grouped)) return kIOReturnNotReady;
        if (grouped) {
#ifdef PXIE_FLEET
            const coupled::Request route{sequence,slots};
            const auto raw=args->scalarInput[3];
            blocks=(raw&PXIeJointBlockFlag)!=0;
            const uint64_t wire=raw&~uint64_t(PXIeJointBlockFlag);
            if (blocks && PXIeJointBlockRequest(wire)!=raw) return kIOReturnBadArgument;
            const bool disconnected=devices.bufferTest(wire,slots,s->attachment.port,sequence,source);
            if (burst || !client->bufferTrace ||
                (!disconnected && !devices.joint(wire,slots,s->attachment.port,source)) ||
                !route.accepts(source) || route.fixed(source)==disconnected ||
                (disconnected && (s->analog->profile.key()!=PXIeRollingFront ||
                 s->analog->profile.loadMask || s->analog->profile.acMask))) return kIOReturnBadArgument;
#else
            return kIOReturnNotPermitted;
#endif
        }
        const jointBurst::PassRequest pass{sequence};
        const bool series=steps==4 && pass.valid(s->jointSeries.phaseQualified);
        if (!s->jointSeries.fresh() && !series) return kIOReturnNotReady;
        auto next=s->jointSeries;
        if (series && (!next.open(pass.pass(),pass.pulse()) ||
            (pass.pulse() && (s->analog->profile.key()!=PXIeWidePilotFront ||
             !topaz::oscillator::wiring(source,pass.base()) ||
             (pass.pass()>1 && s->oscillator.done!=((pass.pass()>4) ? 4:pass.pass()-1))))))
            return kIOReturnNotReady;
        const auto base=series ? pass.base():sequence;
        if (!s->oscillator.mayAcquire(s->jointSeries,series,base,source)) return kIOReturnNotReady;
        // Legacy acquisitions use the physical A entry. A group route
        // explicitly binds each wire role to its pinned switch port.
        auto first=client->jointControl;
        auto last=first+1;
        const coupled::Request request{sequence,slots};
        if constexpr (burst) {
            const jointBurst::Request stepped{base};
            if (!jointBurst::Profile<steps>::front(s->analog->profile.key(),series,source,stepped) ||
                s->analog->profile.split() || !s->analog->profile.word() ||
                !jointBurst::fresh(first)) return kIOReturnBadArgument;
            if (source) {
                PXIeTomicPlan plan{};
                if (!pxieTomicEdgePlanForRange(s->calibration->image,sizeof s->calibration->image,
                                                stepped.key(),s->analog->profile.filterMHz(),1000,&plan))
                    return kIOReturnBadArgument;
            }
        } else {
            if (!request.accepts(source) || (s->analog->profile.split() && !request.fixed(source)) ||
                !topaz::cross::Barrier{first+2}.fresh() ||
                !topaz::cross::Barrier{first+3}.fresh() || !topaz::cross::Barrier{first}.fresh() ||
                !topaz::cross::Barrier{last}.fresh()) return kIOReturnBadArgument;
            if (request.fixed(source) && !topaz::analog::jointInput::fresh(first,request.settings().origin(),
                    request.settings().holdoff(),slots,request.settings().window())) return kIOReturnBadArgument;
            if (source) {
                const auto &p=s->analog->profile;
                PXIeTomicPlan plan{};
                if (request.fixed(true)) {
                    const uint32_t key=request.settings().key();
                    if (!pxieInputPlanForPreset(s->calibration->image,sizeof s->calibration->image,
                                                key,p.key(),&plan)) return kIOReturnBadArgument;
                } else if (!pxieTomicEdgePlanForRange(s->calibration->image,sizeof s->calibration->image,
                            sequence>>8,p.filterMHz(),p.rangeMV,&plan)) return kIOReturnBadArgument;
            } else if (request.fixed(false)) {
                const auto held=request.settings().listenerKey();
                if (held && (held&0xffffu)!=s->analog->profile.key()) return kIOReturnBadArgument;
            }
        }
        run=new Controller{};
        if (!run) return kIOReturnNoMemory;
        if (!run->begin(phase,s->attachment.entry,s->jointSeries.fresh() ? nullptr:&s->jointSeries))
            return kIOReturnNotReady;
        if constexpr (steps==4) {
            if (series && next.pass==1) s->oscillator.eligible=topaz::oscillator::wiring(source,base);
            s->jointSeries=next;
            run->endpoint.passTicket=next.ticket();
            run->endpoint.pulse=series && pass.pulse();
        }
        s->moduleJoint=grouped;
        s->moduleSender=source;
        s->jointSession=true;
        s->jointSteps=steps;
        s->jointFixed=fixed;
        auto pci=s->pci;
        Port port{pci,0,{}};
        auto reason=fast::Failure::context;
        if (mach_timebase_info(&port.scale)==KERN_SUCCESS && port.scale.numer && port.scale.denom &&
            pci->Open(probe)==kIOReturnSuccess) {
            if (validTarget(pci,port.bar,s)) {
                using Backend=topaz::dma::MapBackend;
                auto pool=new Backend(pci,&s->online);
                reason=fast::Failure::allocation;
                if (pool) {
                    auto release=[&](Backend *backend,const topaz::dma::link::Result &bus) {
                        if (bus.flags&topaz::dma::link::retained) s->quarantine=backend;
                        else delete backend;
                    };
                    reason=fast::Failure::timing;
                    if constexpr (burst) {
                        ok=run->endpoint.acquire(pci,port.bar,port,&s->online,source,s->calibration,
                            s->analog,first,*pool,release,page,s->attachment.entry,jointBurst::Request{base});
                    } else ok=run->endpoint.acquire(pci,port.bar,port,&s->online,source,s->calibration,
                                               s->analog,first,last,*pool,release,request,first+2,first+3,&page,s->attachment.entry);
                }
            }
            pci->Close(probe);
        }
        if constexpr (steps==4) {
            const auto &e=run->endpoint;
            if (ok && series) ok=e.restoredForSeries() &&
                s->jointSeries.observed(e.passTicket,e.firstStart,e.firstReference,e.lastReference);
        }
        if (ok && !s->quarantine) ok=run->bootstrap(phase,page,out,blocks);
        else ok=run->abort(phase,page,reason);
    } else {
        if (!run || run->entry!=s->attachment.entry || !s->jointSession || s->jointSteps!=steps || s->jointFixed!=fixed || run->endpoint.sender!=source)
            return kIOReturnNotReady;
        // A terminal connection from a prior pass must never advance,
        // cancel or acknowledge the new client's journal.
        if constexpr (steps==4) {
            if (run->endpoint.passTicket!=s->jointSeries.ticket()) return kIOReturnNotReady;
        }
        if (selector==fetch) {
            if (!run->pages.mayRead(s->attachment.entry,sequence)) return kIOReturnNotReady;
            BufferInput input(probe);
#ifdef PXIE_FLEET
            auto *trace=s->moduleJoint ? client->bufferTrace:nullptr;
            if (trace) trace->clear();
            auto read=[&](auto &wave) {
                wave.traceBuffer=trace!=nullptr;
                return input.read(wave) && (!trace || trace->append(wave));
            };
#else
            auto read=[&](auto &wave) {return input.read(wave);};
#endif
            ok=run->advance(phase,page,s->attachment.entry,sequence,out,read);
#ifdef PXIE_FLEET
            if (ok && trace) ok=trace->publish(page,s->attachment.entry,sequence);
#endif
        } else {
            if (selector!=finish) return kIOReturnBadArgument;
            if (phase==fast::Phase::committed) {
                // The signed host has closed and fully reopened AB.pxjoint.
                // No PCI access, mapping, DMA, or register write in this step.
                if constexpr (steps==4) {
                    auto &series=s->jointSeries;
                    if (sequence!=Controller::pageCount+2 || !run->pages.accepted() ||
                        !run->endpoint.complete() || !series.acknowledge(run->endpoint.passTicket))
                        return kIOReturnNotReady;
                    const uint64_t receipt[16]={PXIeStampAPI,s->attachment.entry,series.ticket(),
                        series.first,series.last,run->endpoint.transfers(),series.pass,1};
                    __builtin_memcpy(out,receipt,sizeof receipt);
                    ok=true;
                } else return kIOReturnNotReady;
            } else {
                if (sequence!=Controller::pageCount+1) return kIOReturnBadArgument;
                ok=run->commit(phase,page,s->attachment.entry,sequence,out);
            }
        }
    }
    if (ok && !__atomic_load_n(&s->online,__ATOMIC_ACQUIRE))
        ok=run->abort(phase,page,fast::Failure::offline);
    if (!ok) {
        if (phase!=fast::Phase::fault) run->abort(phase,page,fast::Failure::context);
        s->verified=s->compatible=false;
    }
    if constexpr (!burst) {
        s->readbackExit=fast::readbackExit(s->moduleJoint,s->quarantine!=nullptr,ok,phase,
                                          run->failure,s->readbackExit,run->last);
    }
    auto publish=[&]() {
        if constexpr (burst) return publishSteps<steps>(probe,*run);
        else return publishJoint(probe,*run);
    };
    if ((!ok || selector!=fetch || phase==fast::Phase::received ||
         run->pages.delivered()==fast::Page::perSlot) && !publish()) {
        run->abort(phase,page,fast::Failure::publish);
        s->readbackExit=fast::ReadbackExit::none;
        s->verified=s->compatible=false;
        return kIOReturnError;
    }
    return ok ? kIOReturnSuccess:kIOReturnError;
}
#endif

kern_return_t IMPL(PXIeClient, CopyClientMemoryForType)
{
    if (!options || !memory) return kIOReturnBadArgument;
    *options=0;
    *memory=nullptr;
    if (!entitled(this)) return kIOReturnNotPermitted;
#ifdef PXIE_DMA_STAMP
    const bool preview=type==PXIeFeedMemory;
    const int large=type==PXIeEightMemory ? PXIeSweep8M:type==PXIeLargeMemory ? PXIeSweep2M:PXIeSweep512K;
    const bool payload=type==PXIeRingMemory || large;
    const bool rolling=payload || type==PXIeRingControlMemory;
    const bool pairBuffer=type==PXIePairBufferMemory;
#ifdef PXIE_FLEET
    const bool refData=type==PXIeLiveRefDataMemory;
#else
    const bool refData=false;
#endif
    const bool full=pairBuffer || refData || type==PXIeFullMemory;
    const bool joint=type==PXIeJointControlMemory;
    const bool comparatorGate=type==PXIeGateMemory;
    const bool startGate=type==PXIeLaunchMemory || comparatorGate;
    const bool depth=type==PXIeDepthMemory || full;
#ifdef PXIE_FLEET
    const bool refControl=type==PXIeLiveRefControlMemory;
    const bool recordRing=type==PXIeRecordRingMemory;
#else
    const bool refControl=false;
    const bool recordRing=false;
#endif
    if (!depth && !preview && !rolling && !joint && !startGate && !refControl && !recordRing && type!=PXIeBarrierMemory) return kIOReturnUnsupported;
    const auto probe=ivars->probe;
    if (!probe || !__atomic_load_n(&probe->ivars->online,__ATOMIC_ACQUIRE)) return kIOReturnNotReady;
    auto state=probe->ivars;
    topaz::Lock lock(state->busy);
    if (!lock.flag || state->sense || state->tick || state->comparator) return kIOReturnBusy;
    const bool a=devices.a.enabled && state->attachment.isA();
    const bool b=devices.b.enabled && state->attachment.isB();
    const bool localMemory=(rolling || full || joint || refControl || recordRing) && moduleAllowed(state->attachment);
#ifdef PXIE_FLEET
    if (refData && !localMemory) return kIOReturnNotPermitted;
    if (refControl) {
        // Only the same client's dedicated read-only Live descriptor
        // may have a control word. Neither descriptor is used for DMA.
        if (!localMemory || !ivars->fullMemory || !ivars->refPage || ivars->fullPage || ivars->pairPage || ivars->full ||
            ivars->jointMemory || ivars->launchMemory || ivars->ticketMemory || ivars->controlMemory ||
            ivars->ringMemory || ivars->feedMemory || ivars->depthMemory) return kIOReturnBusy;
        if (!ivars->refMemory) {
            if (state->quarantine || !state->verified || !state->compatible ||
                !state->inputLease.fresh() || state->fullPhase!=fast::Phase::fresh) return kIOReturnNotReady;
            IOBufferMemoryDescriptor *d=nullptr;
            auto rc=IOBufferMemoryDescriptor::Create(kIOMemoryDirectionInOut,PXIeRingPage,0,&d);
            IOAddressSegment range{};
            if (rc==kIOReturnSuccess && !d) return kIOReturnNoMemory;
            if (rc==kIOReturnSuccess) rc=d->SetLength(PXIeRingPage);
            if (rc==kIOReturnSuccess) rc=d->GetAddressRange(&range);
            if (rc!=kIOReturnSuccess || !range.address || range.address%8 || range.length!=PXIeRingPage) {
                if (d) d->release();
                return rc==kIOReturnSuccess ? kIOReturnBadArgument:rc;
            }
            bzero(reinterpret_cast<void*>(range.address),PXIeRingPage);
            ivars->refStop=reinterpret_cast<PXIeLiveRefControl*>(range.address);
            ivars->refMemory=d;
        }
        ivars->refMemory->retain();
        *memory=ivars->refMemory;
        return kIOReturnSuccess;
    }
    if (recordRing) {
        // Completed records for the CPU, read only for the host and never a
        // DMA target. Only the owner of both passive Live mappings adds it.
        if (!localMemory || !ivars->refMemory || !ivars->refPage || !ivars->fullMemory) return kIOReturnBusy;
        if (!ivars->recordMemory) {
            // Only receiveRecords can use this CPU buffer. A prepared
            // front still has to pass the four-core checks in that method.
            if (state->quarantine || (state->analog && (!state->analog->ok() || state->analog->profile.split() ||
                state->analog->profile.acMask || state->analog->profile.loadMask)) || !state->verified || !state->compatible ||
                !state->inputLease.fresh() || state->fullPhase!=fast::Phase::fresh) return kIOReturnNotReady;
            IOBufferMemoryDescriptor *d=nullptr;
            auto rc=IOBufferMemoryDescriptor::Create(kIOMemoryDirectionInOut,PXIeRecordRingBytes,0,&d);
            IOAddressSegment range{};
            if (rc==kIOReturnSuccess && !d) return kIOReturnNoMemory;
            if (rc==kIOReturnSuccess) rc=d->SetLength(PXIeRecordRingBytes);
            if (rc==kIOReturnSuccess) rc=d->GetAddressRange(&range);
            if (rc!=kIOReturnSuccess || !range.address || range.address%64 || range.length!=PXIeRecordRingBytes) {
                if (d) d->release();
                return rc==kIOReturnSuccess ? kIOReturnBadArgument:rc;
            }
            bzero(reinterpret_cast<void*>(range.address),PXIeRecordRingBytes);
            ivars->recordRing=reinterpret_cast<uint8_t*>(range.address);
            ivars->recordMemory=d;
        }
        ivars->recordMemory->retain();
        *options=kIOUserClientMemoryReadOnly;
        *memory=ivars->recordMemory;
        return kIOReturnSuccess;
    }
    if (ivars->refMemory && !refData) return kIOReturnBusy;
#endif
    if (!localMemory && !(b || ((preview || rolling || depth || joint || startGate) && a))) return kIOReturnNotPermitted;
    // Return only the same CPU descriptor when the owner unmaps it after STOP.
    if (startGate && ivars->launchMemory) {
        if (ivars->gateMapping!=comparatorGate) return kIOReturnBusy;
        ivars->launchMemory->retain();
        *memory=ivars->launchMemory;
        return kIOReturnSuccess;
    }
    if (state->launch || state->jointGate || ivars->launchMemory) return kIOReturnBusy;
    if (startGate && (ivars->ticketMemory || ivars->jointMemory || ivars->feedMemory ||
        ivars->depthMemory || ivars->fullMemory || ivars->ringMemory || ivars->controlMemory ||
        !(comparatorGate ? canTestGate(state):freshCalibrated(state)))) return kIOReturnNotReady;
    if (full && ivars->fullMemory) {
        // Unmap after success or fault requires the identical descriptor.
        if (pairBuffer!=(ivars->pairPage!=nullptr)) return kIOReturnBusy;
#ifdef PXIE_FLEET
        if (refData!=(ivars->refPage!=nullptr)) return kIOReturnBusy;
#endif
        ivars->fullMemory->retain();
        *options=kIOUserClientMemoryReadOnly;
        *memory=ivars->fullMemory;
        return kIOReturnSuccess;
    }
    if (!state->inputLease.fresh() && !(rolling && inputHandoff(state)) && !(full && (state->inputLease.repeatable() || state->inputLease.resumable()))) return kIOReturnBusy;
    if (joint) {
        if (ivars->jointMemory) {
            ivars->jointMemory->retain();
            *memory=ivars->jointMemory;
            return kIOReturnSuccess;
        }
        // The authenticated caller must map the immutable payload first.
        // A joint control page permanently excludes the stand-alone path.
        if (!ivars->fullMemory || !ivars->fullPage || ivars->full ||
            (!canArmJoint(state) && !canArmJoint(state,true)))
            return kIOReturnNotReady;
    } else if (full) {
        if (ivars->depthMemory || ivars->ringMemory || ivars->controlMemory ||
            ivars->feedMemory || ivars->ticketMemory ||
            (refData && !state->analog ?
                (!state->trim || !state->trim->ok() || !canArmFull(state,false,true,true,true)) :
                (!canArmFull(state,true,false,true) && !canContinueJoint(state)))) return kIOReturnNotReady;
    } else if (ivars->fullMemory) return kIOReturnBusy;
    else if (depth) {
        const bool other=ivars->ringMemory || ivars->controlMemory || ivars->feedMemory || ivars->ticketMemory;
        const auto action=topaz::depth::viewAction(ivars->depthMemory!=nullptr,other,state->depth.fresh());
        if (action==topaz::depth::ViewAction::deny) return other ? kIOReturnBusy:kIOReturnNotReady;
        // Preserve descriptor identity for the kernel's unmap lookup even
        // when this view has reached the end of its last batch.
        if (action==topaz::depth::ViewAction::reuse) {
            ivars->depthMemory->retain();
            *options=kIOUserClientMemoryReadOnly;
            *memory=ivars->depthMemory;
            return kIOReturnSuccess;
        }
    } else if (ivars->depthMemory) return kIOReturnBusy;
    else if (rolling) {
        if (ivars->feedMemory || ivars->ticketMemory ||
            (payload && ivars->ringMemory && large!=ivars->ring.largeMapping)) return kIOReturnBusy;
    } else if (ivars->ringMemory || ivars->controlMemory ||
               (preview ? ivars->ticketMemory!=nullptr : ivars->feedMemory!=nullptr)) return kIOReturnBusy;
    auto &descriptor=startGate ? ivars->launchMemory : joint ? ivars->jointMemory : full ? ivars->fullMemory : depth ? ivars->depthMemory : rolling ? (payload ? ivars->ringMemory : ivars->controlMemory) :
                               (preview ? ivars->feedMemory : ivars->ticketMemory);
    if (!descriptor) {
        if ((!full && state->fullPhase!=fast::Phase::fresh && !(joint && canContinueJoint(state))) ||
            !topaz::tomic::permitsTrimMapping(state->trim,full,joint || comparatorGate,rolling))
            return kIOReturnNotReady;
        if (depth && !full) {
            topaz::depth::Plan plans[2]{};
            if (!state->depth.fresh() || !depthPlans(state,plans)) return kIOReturnNotReady;
        } else if (!full && !joint && !startGate) {
        if (!state->verified || !state->compatible || state->stream ||
            (rolling ? !state->recordings.canMap() : state->recordings.attempted!=0) || state->quarantine ||
            !state->stamp.ok() || state->listen.attempted ||
            state->checked<2 || state->active[0].control.attempted) return kIOReturnNotReady;
        uint32_t prior=0,source=0;
        if (!streamOrigin(state,rolling,prior,source,rolling) ||
            (!rolling && !preview && (prior || state->checked!=2))) return kIOReturnNotReady;
        }
        const uint64_t bytes=refData ? uint64_t(PXIeLiveRefDataBytes) :
                                pairBuffer ? uint64_t(PXIeEightBufferBytes) : depth ? uint64_t(PXIeDepthMemoryBytes) : rolling ? (payload ? uint64_t(large==PXIeSweep8M ? PXIeEightBytes:large ? PXIeLargeBytes:PXIeRingBytes) : uint64_t(PXIeRingPage)) :
                                       (preview ? uint64_t(PXIeFeedBytes) : uint64_t(PXIeBarrierBytes));
        IOBufferMemoryDescriptor *d=nullptr;
        auto rc=IOBufferMemoryDescriptor::Create(kIOMemoryDirectionInOut,bytes,0,&d);
        IOAddressSegment range{};
        if (rc==kIOReturnSuccess && !d) rc=kIOReturnNoMemory;
        if (rc==kIOReturnSuccess) rc=d->SetLength(bytes);
        if (rc==kIOReturnSuccess) rc=d->GetAddressRange(&range);
        if (rc!=kIOReturnSuccess || !range.address || range.address%8 || range.length!=bytes) {
            if (d) d->release();
            return rc==kIOReturnSuccess ? kIOReturnBadArgument : rc;
        }
        bzero(reinterpret_cast<void*>(range.address),bytes);
        if (startGate) {
            ivars->gateMapping=comparatorGate;
            ivars->launchControl=reinterpret_cast<PXIeBarrier*>(range.address);
        }
        else if (joint) ivars->jointControl=reinterpret_cast<PXIeBarrier*>(range.address);
        else if (pairBuffer) ivars->pairPage=reinterpret_cast<fast::PairPage*>(range.address);
#ifdef PXIE_FLEET
        else if (refData) ivars->refPage=reinterpret_cast<topaz::analog::liveRef::Page*>(range.address);
#endif
        else if (full) {
            ivars->fullPage=reinterpret_cast<fast::Page*>(range.address);
#ifdef PXIE_FLEET
            ivars->bufferTrace=reinterpret_cast<fast::BufferTrace*>(range.address+PXIeFullBytes);
#endif
        }
        else if (depth) ivars->depth.frames=reinterpret_cast<topaz::depth::Frame*>(range.address);
        else if (payload) {
            ivars->ring.largeMapping=large;
            ivars->ring.header=reinterpret_cast<PXIeRingHeader*>(range.address);
        }
        else if (rolling) ivars->ring.control=reinterpret_cast<PXIeRingControl*>(range.address);
        else if (preview) ivars->feed.base=reinterpret_cast<PXIeFeedHeader*>(range.address);
        else ivars->barrier.page=reinterpret_cast<PXIeBarrier*>(range.address);
        descriptor=d;
    }
    if (preview || payload || depth) *options=kIOUserClientMemoryReadOnly;
    descriptor->retain();
    *memory=descriptor;
    return kIOReturnSuccess;
#else
    return kIOReturnUnsupported;
#endif
}

kern_return_t PXIeClient::ExternalMethod(uint64_t selector, IOUserClientMethodArguments *args,
    const IOUserClientMethodDispatch *, OSObject *, void *)
{
    // The plist requires entitlement keys. Check their values on every call.
    if (!entitled(this)) return kIOReturnNotPermitted;
    bool sequenced = false;
#ifdef PXIE_DMA_STAMP
    const bool passiveProbe=selector==PXIePFI1Passive;
    const bool probeBurst=selector==PXIePFI1One || passiveProbe;
    if (probeBurst) selector=PXIeRingOne;
    const bool depth=selector==PXIeDepthBatch || selector==PXIeDepthReceipt;
    const bool joint=(selector>=PXIeJointBegin && selector<=PXIeJointSixteenCommit) ||
                     (selector>=PXIeJointInputEightBegin && selector<=PXIeJointInputSixteenCommit);
    const bool receiverCall=selector>=PXIeInputBegin && selector<=PXIeInputQuery;
    const bool baselineCall=selector>=PXIeManualBegin && selector<=PXIeManualQuery;
    const bool rolling=PXIeRollingDivisor(selector)!=0;
    sequenced = selector==PXIeClockAlign || rolling || depth || joint || (receiverCall && selector!=PXIeInputQuery) ||
        (baselineCall && selector!=PXIeManualQuery) ||
        selector==PXIeEdgeDMABegin || selector==PXIeGateBegin || selector==PXIeComparatorBegin || selector==PXIeSenseStart || selector==PXIeAnalogStart || selector==PXIeFullBegin || selector==PXIeFullPage || selector==PXIeFullCommit || selector==PXIeCrossExport || selector==PXIeCrossTimedExport ||
        (selector>=PXIeRingFour && selector<=PXIeRingLast);
#ifdef PXIE_FLEET
    const bool refCall=selector==PXIeMultiRecord || selector==PXIeLiveRef || selector==PXIeLiveRefSelfTest || selector==PXIeADCMap;
    sequenced|=refCall || selector==PXIeSyncPulse || selector==PXIeLivePhase || selector==PXIeClockInput || selector==PXIeBoardTemperature || selector==PXIePanelOutput ||
        selector==PXIeADCTone || selector==PXIeADCToneBurst || selector==PXIeADCTonePage;
#endif
#endif
#ifdef PXIE_FIFO
    sequenced |= selector >= PXIePreviewFirst && selector <= PXIePreviewCapture;
#endif
#ifdef PXIE_RESPONSE
    sequenced |= selector >= PXIeResponseMeta && selector <= PXIeResponseLast;
#endif
    unsigned expected=sequenced ? 3u:2u;
#ifdef PXIE_FLEET
    if (selector==PXIeADCTonePage) expected=4;
    if (args && selector==PXIeMultiRecord && args->scalarInputCount==5) expected=5;
    if (args && args->scalarInputCount==4 && (refCall || selector==PXIeJointBegin || selector==PXIeJointFourBegin ||
        selector==PXIeJointInputEightBegin || selector==PXIeJointInputSixteenBegin)) expected=4;
#endif
    if (!args || args->completion || args->structureInput || args->structureInputDescriptor ||
        args->structureOutputDescriptor || !args->scalarOutput || !args->scalarInput ||
        args->scalarInputCount != expected || args->scalarInput[0] != clientAPI) return kIOReturnBadArgument;
    auto probe = ivars->probe;
    if (!probe || !__atomic_load_n(&probe->ivars->online, __ATOMIC_ACQUIRE))
        return kIOReturnNotReady;
    auto state = probe->ivars;
    if (!state->attachment.entry || args->scalarInput[1] != state->attachment.entry) return kIOReturnBadArgument;
#ifdef PXIE_FLEET
    if ((ivars->refMemory || ivars->refPage) && !refCall) return kIOReturnNotPermitted;
#endif
#ifdef PXIE_DMA_STAMP
    const bool reset = selector == PXIeReserveReset || selector == PXIeReleaseReset;
    if (reset || selector == PXIeReserveUpgrade || selector == PXIeReleaseUpgrade) {
        if (args->scalarOutputCount != 1) return kIOReturnBadArgument;
        topaz::Lock lock(state->busy);
        if (!lock.flag || state->quarantine || (!reset && !state->verified) ||
            !__atomic_load_n(&state->online, __ATOMIC_ACQUIRE)) return kIOReturnBusy;
        const bool reserve = selector == PXIeReserveUpgrade || selector == PXIeReserveReset;
        if (!reserve && ivars->reserved != selector) return kIOReturnNotPermitted;
        // A failed capture revokes acquisition privileges. Only allow the
        // existing service to exit, never clear the fault or enable decoding.
        if (reset) {
            auto pci=state->pci;
            const bool releasable=fast::mayDropReadback(state->moduleJoint,state->fullPhase,
                                                        state->readbackExit,ivars->fullMemory || ivars->jointMemory);
            if ((state->jointSession && !releasable) || !pci || pci->Open(probe)!=kIOReturnSuccess) return kIOReturnBusy;
            uint8_t bar=0;
            uint16_t command=0xffff;
            if (validTarget(pci,bar,state)) pci->ConfigurationRead16(4,&command);
            pci->Close(probe);
            if (command!=0) return kIOReturnBusy;
        }
        if (reserve) {
            uint32_t sole = 1;
            if (!__atomic_compare_exchange_n(&state->clients, &sole, UINT32_MAX, false,
                                             __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return kIOReturnBusy;
            ivars->reserved = reset ? PXIeReleaseReset : PXIeReleaseUpgrade;
        } else {
            // Asynchronous DriverKit teardown. Never terminate the PCI provider.
            auto result = probe->Terminate(0);
            if (result != kIOReturnSuccess) return result;
            __atomic_store_n(&state->online, 0u, __ATOMIC_RELEASE);
        }
        args->scalarOutput[0] = state->attachment.entry;
        return kIOReturnSuccess;
    }
    if (ivars->reserved) return kIOReturnBusy;
#endif
    if (selector == PXIeTopazQuery) {
        if (args->scalarOutputCount != 3) return kIOReturnBadArgument;
        args->scalarOutput[0] = clientAPI;
        args->scalarOutput[1] = state->attachment.entry;
        args->scalarOutput[2] = __atomic_load_n(&state->used, __ATOMIC_ACQUIRE);
        return kIOReturnSuccess;
    }
#ifdef PXIE_DMA_STAMP
    if (selector==PXIePFI1Continuous) {
        if (args->scalarOutputCount!=1 || args->structureOutput || args->structureOutputMaximumSize)
            return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag || !ivars->controlMemory || ivars->ringMemory || ivars->launchMemory ||
            !state->inputLease.fresh() || state->stream || state->listen.attempted ||
            state->active[0].control.attempted || !state->recordings.canMap()) return kIOReturnBusy;
        auto pci=state->pci;
        uint32_t prior=0,source=0;
        if (!pci || !state->verified || !state->loadedHere || !state->compatible || !state->started ||
            !state->aligned || !state->pattern.matchesPattern() || state->checked!=2 ||
            state->previews.next!=1 || state->response.attempted || state->quarantine ||
            !topaz::dma::link::acceptable(state->mapping) || !state->link.wide || !state->stamp.ok() ||
            !state->link.ok() || !streamOrigin(state,true,prior,source,true) || prior || source!=PXIeRingAfterFront ||
            (state->analog && state->analog->profile.key()!=PXIeRollingFront)) return kIOReturnNotReady;
        Port port{pci,0,{}};
        if (!state->analog) {
            topaz::stream::Front<IOPCIDevice,Port> front(pci,port.bar,port,&state->online);
            if (!front.resolvePassive(state->calibration)) return kIOReturnNotReady;
        }
        if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom ||
            pci->Open(probe)!=kIOReturnSuccess) return kIOReturnNotReady;
        struct PinIO {
            IOPCIDevice *pci;
            Port &timer;
            uint32_t *online;
            bool cleaning=false;
            uint64_t cleanupStart=0;
            bool available() const {return __atomic_load_n(online,__ATOMIC_ACQUIRE)!=0;}
            bool command(uint16_t expected) const {
                if (!available()) return false;
                uint16_t value=0xffff;
                pci->ConfigurationRead16(4,&value);
                return available() && value==expected;
            }
            bool get(uint32_t address,uint32_t &value) {
                if (!available()) return false;
                value=0xffffffff;
                pci->MemoryRead32(timer.bar,address,&value);
                return available() && value!=0xffffffff;
            }
            bool put(uint32_t address,uint32_t value) {
                if (!command(2)) return false;
                pci->MemoryWrite32(timer.bar,address,value);
                return available();
            }
        } io{pci,port,&state->online};
        bool success=false;
        if (validTarget(pci,port.bar,state) && io.command(0)) {
            pci->ConfigurationWrite16(4,2);
            success=topaz::stream::ContinuousPFI::run(io,ivars->ring.control);
            if (io.command(2)) pci->ConfigurationWrite16(4,0);
            if (!io.command(0)) success=false;
        }
        pci->Close(probe);
        if (!success) {
            state->verified=state->compatible=false;
            return kIOReturnIOError;
        }
        args->scalarOutput[0]=state->attachment.entry;
        return kIOReturnSuccess;
    }
    // Shared lifecycle for independent probe transfers. Only the
    // corresponding start selector reaches here with its per-flow lock held.
    auto runInput=[&](auto &s)->kern_return_t {
        namespace link=topaz::dma::link;
        auto &r=s.bus;
        auto pci=state->pci;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        if (!s.begin()) return kIOReturnBusy;
        auto backend=new topaz::dma::MapBackend(pci,&state->online);
        const auto status=backend ? pci->Open(probe) : kIOReturnNoMemory;
        if (status!=kIOReturnSuccess) {
            r.code=uint32_t(status);
            r.finished=true;
            r.fail(link::Fault::context);
        } else {
            const bool valid=validTarget(pci,port.bar,state);
            link::Test test(pci,port.bar,port,*backend,r,&s);
            test.run(valid);
            pci->Close(probe);
        }
        if (r.flags&link::retained) state->quarantine=backend;
        else delete backend;
        if (!s.ok()) state->verified=state->compatible=false;
        s.meta(args->scalarOutput);
        return kIOReturnSuccess;
    };
#ifdef PXIE_FLEET
    if (selector==PXIeMultiRecord) return receiveRecords(ivars,probe,selector,args);
    if (refCall) return receiveLiveRef(ivars,probe,selector,args);
    if (selector==PXIeClockInput) return checkClockInput(ivars,probe,args);
    if (selector==PXIeLivePhase) return adjustLivePhase(ivars,probe,args);
    if (selector==PXIeSyncPulse) return measureSyncPulse(ivars,probe,args);
    if (selector==PXIeBoardTemperature) return checkTemperature(ivars,probe,args);
    if (selector==PXIeADCTone || selector==PXIeADCToneBurst)
        return checkADCTone(ivars,probe,args,selector==PXIeADCToneBurst);
    if (selector==PXIeADCTonePage) return readTonePage(ivars,probe,args);
    if (selector==PXIePanelOutput) return panelOutput(ivars,probe,args);
#endif
    if (selector==PXIeClockAlign) {
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        return alignClock(probe,state,args);
    }
    if (receiverCall || baselineCall) {
        // Dispatch under the same probe lock as the lease mutation. Only
        // Begin carries a token. Query has no third scalar at all.
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        if (baselineCall) {
            const unsigned steps=selector==PXIeManualBegin ?
                topaz::analog::burst::requestedSlots(args->scalarInput[2]):
                state->inputLease.stimulus ? state->inputLease.target:0;
            switch (steps) {
                case 4: return inputLocked<true>(ivars,probe,selector,args,ivars->burst);
                case 8: return inputLocked<true>(ivars,probe,selector,args,ivars->burst8);
                case 16: return inputLocked<true>(ivars,probe,selector,args,ivars->burst16);
                case 0: break;
                default: return kIOReturnBadArgument;
            }
            const unsigned n=selector==PXIeManualBegin ?
                topaz::analog::manual::requestedSlots(args->scalarInput[2]):state->inputLease.target;
            // A continuation is pinned to the validated arm receipt. A page
            // sequence number must never be interpreted as an analog request.
            const auto key=uint32_t(selector==PXIeManualBegin ? args->scalarInput[2]:
                                    state->inputLease.receipt[2]);
            if (pxieTomicBufferLayout(PXIeStampAPI,n,key)) {
                switch (n) {
                    case 2: return inputLocked<true>(ivars,probe,selector,args,ivars->buffer);
                    case 4: return inputLocked<true>(ivars,probe,selector,args,ivars->buffer4);
                    case 8: return inputLocked<true>(ivars,probe,selector,args,ivars->buffer8);
                    case 16: return inputLocked<true>(ivars,probe,selector,args,ivars->buffer16);
                    default: return kIOReturnBadArgument;
                }
            }
            switch (n) {
                case 2: return inputLocked<true>(ivars,probe,selector,args,ivars->baseline);
                case 4: return inputLocked<true>(ivars,probe,selector,args,ivars->local4);
                case 8: return inputLocked<true>(ivars,probe,selector,args,ivars->local8);
                case 16: return inputLocked<true>(ivars,probe,selector,args,ivars->local16);
                default: return kIOReturnBadArgument;
            }
        }
        const unsigned n=selector==PXIeInputBegin ?
            receiver::requestedSlots(args->scalarInput[2]):state->inputLease.target;
        switch (n) {
            case 2: return inputLocked<false>(ivars,probe,selector,args,ivars->receiver);
            case 1: return inputLocked<false>(ivars,probe,selector,args,ivars->single);
            case 4: return inputLocked<false>(ivars,probe,selector,args,ivars->four);
            case 8: return inputLocked<false>(ivars,probe,selector,args,ivars->eight);
            case 16: return inputLocked<false>(ivars,probe,selector,args,ivars->sixteen);
            default:return kIOReturnBadArgument;
        }
    }
    if (joint) {
        if (selector>=PXIeJointInputSixteenBegin)
            return jointCommand<0,16>(ivars,probe,selector,args,ivars->jointInputSixteen);
        if (selector>=PXIeJointInputEightBegin)
            return jointCommand<0,8>(ivars,probe,selector,args,ivars->jointInputEight);
        if (selector>=PXIeJointSixteenBegin)
            return jointCommand<16>(ivars,probe,selector,args,ivars->jointSixteen);
        if (selector>=PXIeJointEightBegin)
            return jointCommand<8>(ivars,probe,selector,args,ivars->jointEight);
        if (selector>=PXIeJointFourBegin)
            return jointCommand<0,4>(ivars,probe,selector,args,ivars->jointFour);
        if (selector>=PXIeJointBurstBegin)
            return jointCommand<4>(ivars,probe,selector,args,ivars->jointBurst);
        return jointCommand<0>(ivars,probe,selector,args,ivars->joint);
    }
    if (selector>=PXIeFullBegin && selector<=PXIeFullCommit)
        return fullCommand(ivars,probe,selector,args);
    if (selector>=PXIeGateBegin && selector<=PXIeGateTimes) {
        namespace gate=topaz::analog::jointgate;
        using Error=topaz::record::Error;
        if (args->structureOutput || args->structureOutputMaximumSize ||
            args->scalarOutputCount!=PXIeStampScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &p=state->jointGate;
        if (selector!=PXIeGateBegin)
            return p && p->published && p->page(selector,state->attachment.entry,args->scalarOutput) ?
                kIOReturnSuccess:kIOReturnNotReady;
        if (p || !ivars->launchMemory || !ivars->launchControl || !ivars->gateMapping ||
            !canTestGate(state)) return kIOReturnNotReady;
        const bool source=state->attachment.isA();
        if (source==(state->attachment.isB())) return kIOReturnNotPermitted;
        const uint64_t key=args->scalarInput[2];
        PXIeTomicPlan checked{};
        PXIeTomicEdgeChoice choice{};
        if (!pxieTomicEdgeChoice(key,&choice) || (source &&
            !pxieTomicEdgePlanForRange(state->calibration->image,sizeof state->calibration->image,
                key,20,1000,&checked))) return kIOReturnBadArgument;
        auto pci=state->pci;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        auto fields=OSDictionary::withCapacity(28);
        if (!fields) return kIOReturnNoMemory;
        p=new gate::Report{};
        if (!p) {fields->release();return kIOReturnNoMemory;}
        if (pci->Open(probe)==kIOReturnSuccess) {
            if (validTarget(pci,port.bar,state)) {
                if (source) {
                    gate::Trial<IOPCIDevice,Port,true>(pci,port.bar,port,&state->online,*p,ivars->launchControl)
                        .run(state->calibration,state->analog,key);
                } else {
                    gate::Trial<IOPCIDevice,Port,false>(pci,port.bar,port,&state->online,*p,ivars->launchControl)
                        .run(state->calibration,state->analog,key);
                }
            }
            pci->Close(probe);
        }
        auto &data=p->local;
        auto &e=data.edge;
        auto &r=e.control;
        if (!r.finished) {r.finished=true;r.fail(Error::identity);}
        const bool passed=__atomic_load_n(&state->online,__ATOMIC_ACQUIRE) &&
            p->source==source && e.selection==key && (!source || (e.channel==choice.input &&
            e.channel<2 && e.profile.low[e.channel]==checked.lowDAC &&
            e.profile.high[e.channel]==checked.highDAC)) && p->page(selector,state->attachment.entry,args->scalarOutput);
        const bool saved=put(fields,"PXIeGateReady",passed) && put(fields,"PXIeGateStage",e.stage) &&
            put(fields,"PXIeGateFailure",uint32_t(r.error)) && put(fields,"PXIeGateAt",r.errorAt) &&
            put(fields,"PXIeGateObserved",r.errorValue) && put(fields,"PXIeGateKey",e.selection) &&
            put(fields,"PXIeGateSource",source) && put(fields,"PXIeGateMoved",p->moved()) &&
            put(fields,"PXIeGateBefore",data.start[0]) && put(fields,"PXIeGateSelected",data.start[1]) &&
            put(fields,"PXIeGateReleased",data.start[2]) && put(fields,"PXIeGatePins",data.pins) &&
            put(fields,"PXIeGateEcho",p->echo) && put(fields,"PXIeGateDriven",p->enabled!=0) &&
            put(fields,"PXIeGateDisabled",p->disabled!=0) && put(fields,"PXIeGateClock",e.clockAfter) &&
            put(fields,"PXIeGateReads",r.reads) && put(fields,"PXIeGateWrites",r.writes) &&
            put(fields,"PXIeGateCommands",e.commands) && put(fields,"PXIeGateSeen",r.seen) &&
            put(fields,"PXIeGateSamples",e.taken) && put(fields,"PXIeGateChecks",p->confirmed) &&
            put(fields,"PXIeGateFinal",r.finalState) && put(fields,"PXIeGateFlags",r.flags) &&
            put(fields,"PXIeGateRaw",registryCounter(r.raw)) && put(fields,"PXIeGateElapsed",r.elapsed) &&
            put(fields,"PXIeGateReturned",e.returned) && probe->SetProperties(fields)==kIOReturnSuccess;
        fields->release();
        state->compatible=false;
        p->published=saved && passed;
        if (!p->published) {
            state->verified=false;
            r.fail(Error::context);
            return kIOReturnError;
        }
        return kIOReturnSuccess;
    }
    if (selector>=PXIeComparatorBegin && selector<=PXIeComparatorStop) {
        namespace comparison=topaz::analog::comparator;
        using Error=topaz::record::Error;
        if (args->structureOutput || args->structureOutputMaximumSize ||
            args->scalarOutputCount!=PXIeStampScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &p=state->comparator;
        if (selector!=PXIeComparatorBegin)
            return p && p->published && p->page(selector,state->attachment.entry,args->scalarOutput) ?
                kIOReturnSuccess:kIOReturnNotReady;
        if (p || !canArmFull(state) || state->fullPhase!=fast::Phase::fresh ||
            !state->trim || !state->trim->ok() || state->analog->profile.key()!=1000)
            return kIOReturnNotReady;
        const uint64_t key=args->scalarInput[2];
        PXIeTomicPlan checked{};
        if (!pxieTomicEdgePlanForRange(state->calibration->image,sizeof state->calibration->image,
            key,20,1000,&checked)) return kIOReturnBadArgument;
        auto pci=state->pci;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        auto fields=OSDictionary::withCapacity(26);
        if (!fields) return kIOReturnNoMemory;
        p=new comparison::Report{};
        if (!p) {fields->release();return kIOReturnNoMemory;}
        if (pci->Open(probe)==kIOReturnSuccess) {
            if (validTarget(pci,port.bar,state)) {
                comparison::Trial<IOPCIDevice,Port>(pci,port.bar,port,*p,&state->online)
                    .run(state->calibration,state->analog,key);
            }
            pci->Close(probe);
        }
        const auto &e=p->edge;
        auto &r=p->edge.control;
        if (!r.finished) {r.finished=true;r.fail(Error::identity);}
        const bool passed=__atomic_load_n(&state->online,__ATOMIC_ACQUIRE) &&
            e.selection==key && e.channel<2 && e.profile.low[e.channel]==checked.lowDAC &&
            e.profile.high[e.channel]==checked.highDAC && p->page(selector,state->attachment.entry,args->scalarOutput);
        const bool saved=put(fields,"PXIeComparatorReady",passed) &&
            put(fields,"PXIeComparatorStage",e.stage) && put(fields,"PXIeComparatorFailure",uint32_t(r.error)) &&
            put(fields,"PXIeComparatorAt",r.errorAt) && put(fields,"PXIeComparatorObserved",r.errorValue) &&
            put(fields,"PXIeComparatorKey",e.selection) && put(fields,"PXIeComparatorMoved",p->moved()) &&
            put(fields,"PXIeComparatorBefore",p->start[0]) && put(fields,"PXIeComparatorSelected",p->start[1]) &&
            put(fields,"PXIeComparatorReleased",p->start[2]) && put(fields,"PXIeComparatorPins",p->pins) &&
            put(fields,"PXIeComparatorSamples",e.taken) && put(fields,"PXIeComparatorClock",e.clockAfter) &&
            put(fields,"PXIeComparatorWrites",r.writes) && put(fields,"PXIeComparatorReads",r.reads) &&
            put(fields,"PXIeComparatorCommands",e.commands) && put(fields,"PXIeComparatorSeen",r.seen) &&
            put(fields,"PXIeComparatorFinal",r.finalState) && put(fields,"PXIeComparatorFlags",r.flags) &&
            put(fields,"PXIeComparatorRaw",registryCounter(r.raw)) && put(fields,"PXIeComparatorElapsed",r.elapsed) &&
            put(fields,"PXIeComparatorReturned",e.returned) && probe->SetProperties(fields)==kIOReturnSuccess;
        fields->release();
        state->compatible=false;
        p->published=saved && passed;
        if (!p->published) {
            state->verified=false;
            r.fail(Error::context);
            return kIOReturnError;
        }
        return kIOReturnSuccess;
    }
    if (selector>=PXIeLaunchBegin && selector<=PXIeLaunchStop) {
        namespace start=topaz::launch;
        using Error=topaz::record::Error;
        if (args->structureOutput || args->structureOutputMaximumSize ||
            args->scalarOutputCount!=PXIeStampScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &p=state->launch;
        if (selector!=PXIeLaunchBegin)
            return p && p->published && p->page(selector,state->attachment.entry,args->scalarOutput) ?
                kIOReturnSuccess:kIOReturnNotReady;
        if (p || !ivars->launchMemory || !ivars->launchControl || ivars->gateMapping || !freshCalibrated(state))
            return kIOReturnNotReady;
        const bool source=state->attachment.isA();
        if (source==(state->attachment.isB())) return kIOReturnNotPermitted;
        auto pci=state->pci;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        auto fields=OSDictionary::withCapacity(26);
        if (!fields) return kIOReturnNoMemory;
        p=new start::Report{};
        if (!p) {fields->release();return kIOReturnNoMemory;}
        if (pci->Open(probe)==kIOReturnSuccess) {
            if (validTarget(pci,port.bar,state)) {
                if (source) {
                    start::Trial<IOPCIDevice,Port,true> tx(pci,port.bar,port,&state->online,*p,ivars->launchControl);
                    tx.run(true);
                } else {
                    start::Trial<IOPCIDevice,Port,false> rx(pci,port.bar,port,&state->online,*p,ivars->launchControl);
                    rx.run(true);
                }
            }
            pci->Close(probe);
        }
        auto &r=p->control;
        const auto &s=p->start;
        if (!r.finished) {r.finished=true;r.fail(Error::identity);}
        const bool passed=__atomic_load_n(&state->online,__ATOMIC_ACQUIRE) &&
            s.source==source && p->page(selector,state->attachment.entry,args->scalarOutput);
        const bool saved=put(fields,"PXIeLaunchReady",passed) &&
            put(fields,"PXIeLaunchStage",p->stage) && put(fields,"PXIeLaunchFailure",uint32_t(r.error)) &&
            put(fields,"PXIeLaunchAt",r.errorAt) && put(fields,"PXIeLaunchObserved",r.errorValue) &&
            put(fields,"PXIeLaunchSource",source) && put(fields,"PXIeLaunchBefore",s.before) &&
            put(fields,"PXIeLaunchAfterSetup",p->afterSetup) &&
            put(fields,"PXIeLaunchConfirm",s.trialEcho) &&
            put(fields,"PXIeLaunchSelected",s.selected) && put(fields,"PXIeLaunchReleased",s.released) &&
            put(fields,"PXIeLaunchEcho",s.echo) && put(fields,"PXIeLaunchDriven",s.enabled!=0) &&
            put(fields,"PXIeLaunchDisabled",s.disabled!=0) && put(fields,"PXIeLaunchPulsed",s.pulsed!=0) &&
            put(fields,"PXIeLaunchPins",s.pins) && put(fields,"PXIeLaunchQuiet",s.quiet) &&
            put(fields,"PXIeLaunchProgress",s.samples) && put(fields,"PXIeLaunchGates",s.confirmed) &&
            put(fields,"PXIeLaunchPolls",s.activePolls) && put(fields,"PXIeLaunchSeen",s.seen) &&
            put(fields,"PXIeLaunchFinal",r.finalState) && put(fields,"PXIeLaunchFlags",r.flags) &&
            put(fields,"PXIeLaunchRaw",registryCounter(r.raw)) && put(fields,"PXIeLaunchReads",r.reads) &&
            put(fields,"PXIeLaunchWrites",r.writes) && put(fields,"PXIeLaunchElapsed",r.elapsed) &&
            probe->SetProperties(fields)==kIOReturnSuccess;
        fields->release();
        state->compatible=false;
        p->published=saved && passed;
        if (!p->published) {
            state->verified=false;
            r.fail(Error::context);
            return kIOReturnError;
        }
        return kIOReturnSuccess;
    }
    if ((selector>=PXIeTickStart && selector<=PXIeTickEvents) || selector==PXIeToneStart) {
        namespace tick=topaz::tick;
        namespace link=topaz::dma::link;
        static_assert(PXIeTickStart>PXIeInputQuery && PXIeTickEvents==PXIeTickStart+4);
        if (args->structureOutput || args->structureOutputMaximumSize ||
            args->scalarOutputCount!=PXIeStampScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &p=state->tick;
        if (selector!=PXIeTickStart && selector!=PXIeToneStart)
            return p && p->page(selector,state->attachment.entry,args->scalarOutput) ?
                   kIOReturnSuccess:kIOReturnNotReady;
        if (p || !freshCalibrated(state)) return kIOReturnNotReady;
        auto pci=state->pci;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        auto fields=OSDictionary::withCapacity(36);
        if (!fields) return kIOReturnNoMemory;
        p=new tick::Report(selector==PXIeToneStart ? tick::Receiver::tone:tick::Receiver::frequency);
        if (!p) {fields->release();return kIOReturnNoMemory;}
        auto backend=new topaz::dma::MapBackend(pci,&state->online);
        if (backend && pci->Open(probe)==kIOReturnSuccess) {
            if (validTarget(pci,port.bar,state)) {
                tick::Trial<IOPCIDevice,Port> trial(pci,port.bar,port,&state->online,*p);
                trial.run(true,*backend);
            }
            pci->Close(probe);
        }
        auto &r=p->control;
        const auto &b=p->timing.bus;
        if (b.flags&link::retained) state->quarantine=backend;
        else delete backend;
        if (!r.finished) {r.finished=true; r.fail(topaz::record::Error::identity);}
        const bool passed=!state->quarantine && __atomic_load_n(&state->online,__ATOMIC_ACQUIRE) &&
            p->page(selector,state->attachment.entry,args->scalarOutput);
        if (!passed) p->outcome=tick::Outcome::fault;
        const bool publish=put(fields,"PXIeTickReady",passed) &&
            put(fields,"PXIeTickReceiver",uint32_t(p->receiver)) &&
            put(fields,"PXIeTickPhase",uint32_t(p->outcome)) &&
            put(fields,"PXIeTickFailure",uint32_t(r.error)) && put(fields,"PXIeTickStage",p->stage) &&
            put(fields,"PXIeTickSourceStarted",p->started) && put(fields,"PXIeTickSourceStopped",p->stopped) &&
            put(fields,"PXIeTickSelected",p->selected) && put(fields,"PXIeTickReleased",p->deselected) &&
            put(fields,"PXIeTickBefore",p->before.input) && put(fields,"PXIeTickActive",p->active.input) &&
            put(fields,"PXIeTickAfter",p->after.input) && put(fields,"PXIeTickMux",p->active.route) &&
            put(fields,"PXIeTickRouteChecks",p->routeChecks) &&
            put(fields,"PXIeTickChecks",p->checks) && put(fields,"PXIeTickQuiet",p->sampled) &&
            put(fields,"PXIeTickStartUS",p->startedUS) && put(fields,"PXIeTickStopUS",p->stoppedUS) &&
            put(fields,"PXIeTickAt",r.errorAt) && put(fields,"PXIeTickObserved",r.errorValue) &&
            put(fields,"PXIeTickFlags",r.flags) && put(fields,"PXIeTickStatus",r.status) &&
            put(fields,"PXIeTickState",r.state) && put(fields,"PXIeTickRecords",registryCounter(r.records)) &&
            put(fields,"PXIeTickRaw",registryCounter(r.raw)) && put(fields,"PXIeTickFinal",r.finalState) &&
            put(fields,"PXIeTickReads",r.reads) && put(fields,"PXIeTickWrites",r.writes) &&
            put(fields,"PXIeTickEventBytes",p->timing.observed) && put(fields,"PXIeTickDelta",p->delta()) &&
            put(fields,"PXIeTickDMAFault",uint32_t(b.fault)) && put(fields,"PXIeTickDMAPhase",uint32_t(b.failedAt)) &&
            put(fields,"PXIeTickDMAFlags",b.flags) && put(fields,"PXIeTickMasterUS",b.masterUS) &&
            put(fields,"PXIeTickRetained",state->quarantine!=nullptr) &&
            probe->SetProperties(fields)==kIOReturnSuccess;
        fields->release();
        state->compatible=false;
        if (!publish || !passed) {
            state->verified=false;
            p->outcome=tick::Outcome::fault;
            r.fail(topaz::record::Error::context);
            return kIOReturnError;
        }
        return kIOReturnSuccess;
    }
    if (selector==PXIeTrimStart || selector==PXIeTrimQuery) {
        namespace t=topaz::tomic;
        if (args->structureOutput || args->structureOutputMaximumSize || args->scalarOutputCount!=16)
            return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &proof=state->trim;
        if (selector==PXIeTrimStart) {
            auto pci=state->pci;
            if (!freshCalibrated(state)) return kIOReturnNotReady;
            Port port{pci,0,{}};
            if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
                return kIOReturnNotReady;
            auto fields=OSDictionary::withCapacity(10);
            if (!fields) return kIOReturnNoMemory;
            proof=new t::TrimProof{};
            if (!proof) { fields->release(); return kIOReturnNoMemory; }
            if (pci->Open(probe)==kIOReturnSuccess) {
                if (validTarget(pci,port.bar,state))
                    t::ApplyTrim<IOPCIDevice,Port>(pci,port.bar,port,*proof,&state->online).run(state->calibration);
                pci->Close(probe);
            }
            auto &r=proof->control;
            if (!r.finished) { r.finished=true; r.fail(topaz::record::Error::identity); }
            const bool published=put(fields,"PXIeTrimFailure",uint32_t(r.error)) &&
                put(fields,"PXIeTrimStage",proof->stage) && put(fields,"PXIeTrimFlags",r.flags) &&
                put(fields,"PXIeTrimBefore",proof->beforeMask) && put(fields,"PXIeTrimAfter",proof->afterMask) &&
                put(fields,"PXIeTrimApplied",proof->adjustment.committed) &&
                put(fields,"PXIeTrimStatus",proof->adjustment.reads) && put(fields,"PXIeTrimWrites",r.writes) &&
                put(fields,"PXIeTrimRestored",proof->restoredSelector) && put(fields,"PXIeTrimReady",proof->ok()) &&
                probe->SetProperties(fields)==kIOReturnSuccess;
            fields->release();
            if (!published || !proof->ok()) state->verified=state->compatible=false;
            if (!published) return kIOReturnError;
        }
        if (!proof) return kIOReturnNotReady;
        proof->encode(args->scalarOutput,state->attachment.entry);
        return kIOReturnSuccess;
    }
    if (selector==PXIeCalibrationHistory) {
        if (args->structureOutput || args->structureOutputMaximumSize ||
            args->scalarOutputCount!=PXIeCalibrationHistoryScalars) return kIOReturnBadArgument;
        // This view of the same immutable cache uses the same lifecycle
        // restrictions as the numeric table. No device or bus operations.
        MethodLock lock(state,PXIeCalibrationQuery);
        if (!lock.flag) return kIOReturnBusy;
        const auto r=state->calibration;
        if (!r || !state->verified || !state->compatible || state->quarantine ||
            !__atomic_load_n(&state->online,__ATOMIC_ACQUIRE) ||
            !r->encodeHistory(args->scalarOutput,state->attachment.entry)) return kIOReturnNotReady;
        return kIOReturnSuccess;
    }
    if (selector>=PXIeCalibrationStart && selector<PXIeCalibrationFirst+PXIeCalibrationPages) {
        namespace cal=topaz::calibration;
        const bool page=selector>=PXIeCalibrationFirst;
        if (args->structureOutput ||
            args->structureOutputMaximumSize!=(page?PXIeCalibrationBytes:0u) ||
            args->scalarOutputCount!=(page?PXIeStreamPageScalars:PXIeCalibrationScalars))
            return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &r=state->calibration;
        auto out=args->scalarOutput;
        if (page) {
            const auto data=r?r->page(unsigned(selector-PXIeCalibrationFirst)):nullptr;
            if (!data) return kIOReturnNotReady;
            args->structureOutput=OSData::withBytes(data,PXIeCalibrationBytes);
            if (!args->structureOutput) return kIOReturnNoMemory;
            out[0]=clientAPI; out[1]=state->attachment.entry; out[2]=selector; out[3]=PXIeCalibrationBytes;
            return kIOReturnSuccess;
        }
        if (selector==PXIeCalibrationStart) {
            auto pci=state->pci;
            uint32_t prior=0;
            if (r || !pci || !state->verified || !state->loadedHere || !state->compatible ||
                !state->started || !state->aligned || !state->pattern.matchesPattern() ||
                state->checked!=2 || state->previews.next!=1 || state->response.attempted ||
                state->quarantine || !topaz::dma::link::acceptable(state->mapping) ||
                !state->link.wide || !state->stamp.ok() || !state->link.ok() ||
                state->listen.attempted || state->cross.attempted || state->stream ||
                state->recordings.attempted || state->active[0].control.attempted ||
                !topaz::record::beforeStream(state->shots,prior) || prior ||
                !__atomic_load_n(&state->online,__ATOMIC_ACQUIRE)) return kIOReturnNotReady;
            Port port{pci,0,{}};
            if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
                return kIOReturnNotReady;
            auto fields=OSDictionary::withCapacity(12);
            if (!fields) return kIOReturnNoMemory;
            r=new cal::Result{};
            if (!r) { fields->release(); return kIOReturnNoMemory; }
            if (pci->Open(probe)==kIOReturnSuccess) {
                if (validTarget(pci,port.bar,state))
                    cal::load(pci,port.bar,port,state->calibrationBase,*r,&state->online);
                pci->Close(probe);
            }
            const bool published=put(fields,"PXIeCalFailure",uint32_t(r->error)) &&
                put(fields,"PXIeCalBase",r->offset) && put(fields,"PXIeCalCount",r->count) &&
                put(fields,"PXIeCalChanges",r->changes) && put(fields,"PXIeCalMatched",r->matched) &&
                put(fields,"PXIeCalUniform",r->uniform) && put(fields,"PXIeCalReady",r->ok()) &&
                put(fields,"PXIeCableMapRevision",r->cable.revision) &&
                put(fields,"PXIeCableVoltageMask",r->cable.channels) &&
                put(fields,"PXIeCableSectionUniform",r->cable.blank) &&
                put(fields,"PXIeVolatileCalProtocol",r->ok() ? 1u:0u) &&
                put(fields,"PXIeVolatileBandCalProtocol",r->ok() ? 1u:0u) &&
                put(fields,"PXIeClockInputProtocol",r->ok() ? 2u:0u) &&
                put(fields,"PXIeLiveIOProtocol",r->ok() ? 2u:0u) &&
                put(fields,"PXIeLiveBandProtocol",r->ok() ? 1u:0u) &&
                put(fields,"PXIeTemperatureProtocol",r->ok() ? 1u:0u) &&
                put(fields,"PXIeToneProtocol",r->ok() ? uint32_t(PXIeToneVersion):0u) &&
                put(fields,"PXIeACBurstProtocol",r->ok() ? uint32_t(PXIeACBurstVersion):0u) &&
                put(fields,"PXIeADCMapProtocol",r->ok() ? uint32_t(PXIeADCMapVersion):0u) &&
                put(fields,"PXIePanelOutputProtocol",r->ok() ? uint32_t(PXIePanelVersion):0u) &&
                put(fields,"PXIeLiveStepPilotProtocol",r->ok() && PXIeSharedClock ? uint32_t(PXIeLiveStepPilotProtocol):0u) &&
                put(fields,"PXIeLivePilotProtocol",r->ok() && PXIeSharedClock ? uint32_t(PXIeLivePilotProtocol):0u) &&
                put(fields,"PXIeSyncPulseProtocol",r->ok() && PXIeSharedClock ? uint32_t(PXIeSyncPulseVersion):0u) &&
                put(fields,"PXIeLivePhaseProtocol",r->ok() && PXIeSharedClock ? uint32_t(PXIeLivePhaseVersion):0u) &&
                put(fields,"PXIeLiveBusPassiveDMA",r->ok() && PXIeSharedClock ? uint32_t(PXIeLiveBusPassiveDMAProtocol):0u) &&
                put(fields,"PXIeLiveBusDMA",r->ok() && PXIeSharedClock ? uint32_t(PXIeLiveDMAProtocol):0u) &&
            put(fields,"PXIeLiveBusOverlap",r->ok() && PXIeSharedClock ? uint32_t(PXIeLiveBusOverlapProtocol):0u) &&
                put(fields,"PXIeLiveBusProtocol",r->ok() && PXIeSharedClock ? uint32_t(PXIeLiveBusProtocol):0u) &&
                put(fields,"PXIeLiveClockProtocol",r->ok() ? 2u:0u) &&
                put(fields,"PXIeParallelBuffer",r->ok() ? 1u:0u) &&
                put(fields,"PXIeBufferBlockProtocol",r->ok() ? 1u:0u) &&
                put(fields,"PXIeFleetReadbackExit",0u) &&
                put(fields,"PXIeCalRestored",r->restoredPCI && r->restoredPage) &&
                probe->SetProperties(fields)==kIOReturnSuccess;
            fields->release();
            if (!published || !r->ok()) state->verified=state->compatible=false;
            if (!published) return kIOReturnError;
        }
        if (!r) return kIOReturnNotReady;
        r->encode(out,state->attachment.entry);
        return kIOReturnSuccess;
    }
    // These selectors only read completed evidence. There is no user
    // controlled DMA length, slot address, or second arm.
    if ((selector>=PXIeEdgeEventLink && selector<=PXIeEdgeEventTrace) || selector>=PXIeEdgeWaveBank) {
        static_assert(PXIeEdgeWaveBank>=PXIeCrossWaveBank+PXIeShotStride &&
                      PXIeEdgeEventTrace<PXIeDepthBatch && PXIeLinkScalars==16);
        if (args->structureOutput || args->structureOutputMaximumSize || args->scalarOutputCount!=16)
            return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        const auto *capture=state->edgeRecords;
        if (!capture || !state->edge || !state->edge->control.finished) return kIOReturnNotReady;
        auto out=args->scalarOutput;
        if (selector==PXIeEdgeEventLink) capture->timing.meta(out);
        else if (selector==PXIeEdgeEventDetails) capture->timing.details(out);
        else if (selector==PXIeEdgeEventTrace) capture->timing.trace(out);
        else {
            uint32_t index=0,method=0;
            if (!topaz::dma::CrossWave::select(selector-PXIeEdgeWaveBank,index,method) ||
                method==PXIeWaveStart) return kIOReturnBadArgument;
            const auto &w=capture->wave[index];
            if (!w.bus.finished) return kIOReturnNotReady;
            if (method==PXIeWaveQuery) w.meta(out);
            else if (method==PXIeWaveDetails) w.details(out);
            else if (!w.block(method,out)) return kIOReturnNotReady;
        }
        return kIOReturnSuccess;
    }
    if (selector==PXIeSenseStart || selector==PXIeSenseQuery) {
        namespace sense=topaz::analog::sense;
        static_assert(PXIeSenseStart>PXIeEdgeEventTrace && PXIeSenseQuery<PXIeDepthBatch);
        if (args->structureOutput || args->structureOutputMaximumSize ||
            args->scalarOutputCount!=PXIeSenseWords) return kIOReturnBadArgument;
        const bool start=selector==PXIeSenseStart;
        const uint64_t key=start ? args->scalarInput[2]:0;
        if (start && !pxieSenseKeyValid(key,PXIeStampAPI)) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &p=state->sense;
        if (!start) return p && p->encode(args->scalarOutput,state->attachment.entry) ?
                           kIOReturnSuccess:kIOReturnNotReady;
        if (p || !canArmFull(state) || state->fullPhase!=fast::Phase::fresh ||
            !state->trim || !state->trim->ok()) return kIOReturnNotReady;
        PXIeTomicPlan checked{};
        if (!pxieSensePlanForPreset(state->calibration->image,sizeof state->calibration->image,
                                    key,state->analog->profile.key(),&checked)) return kIOReturnBadArgument;
        auto pci=state->pci;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        auto fields=OSDictionary::withCapacity(32);
        if (!fields) return kIOReturnNoMemory;
        p=new sense::Report{};
        if (!p) { fields->release(); return kIOReturnNoMemory; }
        if (pci->Open(probe)==kIOReturnSuccess) {
            if (validTarget(pci,port.bar,state)) {
                sense::Check<IOPCIDevice,Port>(pci,port.bar,port,*p,&state->online)
                    .run(state->calibration,state->analog,key);
            }
            pci->Close(probe);
        }
        auto &e=p->edge;
        auto &r=e.control;
        if (!r.finished) { r.finished=true; r.fail(topaz::record::Error::identity); }
        const bool passed=p->encode(args->scalarOutput,state->attachment.entry);
        const bool publish=put(fields,"PXIeSenseReady",passed) &&
            put(fields,"PXIeSenseFailure",uint32_t(r.error)) && put(fields,"PXIeSenseStage",e.stage) &&
            put(fields,"PXIeSenseAt",r.errorAt) && put(fields,"PXIeSenseObserved",r.errorValue) &&
            put(fields,"PXIeSenseFlags",r.flags) && put(fields,"PXIeSenseReturned",e.returned) &&
            put(fields,"PXIeSenseKey",e.selection) && put(fields,"PXIeSenseRangeMV",e.profile.rangeMV) &&
            put(fields,"PXIeSensePointCount",e.taken) && put(fields,"PXIeSensePolls",r.polls) &&
            put(fields,"PXIeSenseState",r.state) && put(fields,"PXIeSenseStopped",r.finalState) &&
            put(fields,"PXIeSenseAfterRecords",r.afterRecords) && put(fields,"PXIeSenseAfterRaw",r.afterRaw) &&
            put(fields,"PXIeSenseSerialWrites",e.serialWrites) &&
            put(fields,"PXIeSenseCommands",e.commands) && put(fields,"PXIeSenseWaitUS",e.waitUS) &&
            put(fields,"PXIeSenseElapsedUS",r.elapsed) && put(fields,"PXIeSenseStatus",r.status) &&
            put(fields,"PXIeSenseRXBefore",e.before.input) && put(fields,"PXIeSenseRXActive",e.active.input) &&
            put(fields,"PXIeSenseRXAfter",e.after.input) && put(fields,"PXIeSenseWrites",r.writes) &&
            put(fields,"PXIeSenseReads",r.reads) && put(fields,"PXIeSenseMask",r.afterMask) &&
            probe->SetProperties(fields)==kIOReturnSuccess;
        fields->release();
        state->compatible=false;
        if (!publish || !passed) {
            state->verified=false;
            r.fail(topaz::record::Error::context);
            return kIOReturnError;
        }
        return kIOReturnSuccess;
    }
    if (selector>=PXIeAnalogStart && selector<=PXIeEdgeDMABegin) {
        static_assert(PXIeAnalogStart>=PXIeCalibrationFirst+PXIeCalibrationPages &&
                      PXIeEdgeTrace<PXIeDepthBatch);
        namespace a=topaz::analog;
        // Reject unknown values before taking the gate or opening the card.
        if (selector==PXIeAnalogStart &&
            (!a::preset(pxieTomicSweepMember(args->scalarInput[2],PXIeStampAPI,0)) ||
             !a::preset(pxieTomicSweepMember(args->scalarInput[2],PXIeStampAPI,1))))
            return kIOReturnBadArgument;
        const bool edge=selector>=PXIeEdgeStart;
        const bool capture=selector==PXIeEdgeDMABegin;
        const a::FullTrigger request(capture ? args->scalarInput[2]:0);
        PXIeTomicEdgeChoice choice{};
        if (capture && !request.decode(choice)) return kIOReturnBadArgument;
        const bool data=selector==PXIeAnalogPage || selector==PXIeEdgeTrace;
        const unsigned bytes=edge?PXIeEdgeBytes:PXIeAnalogBytes;
        if (args->structureOutput || args->structureOutputMaximumSize!=(data?bytes:0u) ||
            args->scalarOutputCount!=(data?unsigned(PXIeStreamPageScalars):16u))
            return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &s=state->analog;
        auto &e=state->edge;
        auto out=args->scalarOutput;
        if (data) {
            if (edge) {
                if (!e || !e->control.finished) return kIOReturnNotReady;
                uint64_t trace[PXIeEdgeTraceWords]{};
                static_assert(sizeof trace==PXIeEdgeBytes);
                e->trace(trace);
                args->structureOutput=OSData::withBytes(trace,sizeof trace);
            } else {
                if (!s || !s->control.finished) return kIOReturnNotReady;
                uint32_t raw[a::frames][topaz::fifo::count]{};
                static_assert(sizeof raw==PXIeAnalogBytes);
                for (unsigned i=0;i<a::frames;++i)
                    __builtin_memcpy(raw[i],s->frame[i].raw,sizeof raw[i]);
                args->structureOutput=OSData::withBytes(raw,sizeof raw);
            }
            if (!args->structureOutput) return kIOReturnNoMemory;
            out[0]=clientAPI; out[1]=state->attachment.entry; out[2]=selector; out[3]=bytes;
            return kIOReturnSuccess;
        }
        if (selector==PXIeAnalogStart || selector==PXIeEdgeStart || capture) {
            auto pci=state->pci;
            uint32_t prior=0;
            if ((edge ? (!s || !s->ok() || s->profile.split()) : s!=nullptr) || e || !state->calibration ||
                !state->calibration->ok() || !moduleAllowed(state->attachment) ||
                !pci || !state->verified || !state->loadedHere || !state->compatible ||
                !state->started || !state->aligned || !state->pattern.matchesPattern() ||
                state->checked!=2 || state->previews.next!=1 || state->response.attempted ||
                state->quarantine || !topaz::dma::link::acceptable(state->mapping) ||
                !state->link.wide || !state->stamp.ok() || !state->link.ok() ||
                state->listen.attempted || state->cross.attempted || state->stream ||
                state->recordings.attempted || state->active[0].control.attempted ||
                !topaz::record::beforeStream(state->shots,prior) || prior ||
                !__atomic_load_n(&state->online,__ATOMIC_ACQUIRE)) return kIOReturnNotReady;
            Port port{pci,0,{}};
            if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
                return kIOReturnNotReady;
            if (capture) {
                PXIeTomicPlan plan{};
                auto &cal=*state->calibration;
                if (!pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,request.key,
                        s->profile.filterMHz(),s->profile.rangeMV,&plan) ||
                    s->profile.bias[choice.input][a::center]!=plan.offsetDAC) return kIOReturnBadArgument;
            }
            auto fields=OSDictionary::withCapacity(capture?25:14);
            if (!fields) return kIOReturnNoMemory;
            auto &records=state->edgeRecords;
            if (capture) {
                if (records) { fields->release(); return kIOReturnBusy; }
                records=new a::EdgeRecords{};
                if (!records) { fields->release(); return kIOReturnNoMemory; }
            }
            if (edge) e=new a::Edge{};
            else s=new a::Sweep{};
            if (!s || (edge && !e)) { fields->release(); return kIOReturnNoMemory; }
            if (pci->Open(probe)==kIOReturnSuccess) {
                if (validTarget(pci,port.bar,state)) {
                    if (capture) {
                        using Acquisition=a::EdgeTransfer<IOPCIDevice,Port>;
                        using Backend=topaz::dma::MapBackend;
                        auto pool=[&]() -> Backend * {
                            if (state->quarantine || !__atomic_load_n(&state->online,__ATOMIC_ACQUIRE)) return nullptr;
                            return new Backend(pci,&state->online);
                        };
                        auto release=[&](Backend *backend,const topaz::dma::link::Result &bus) {
                            if (bus.flags&topaz::dma::link::retained) state->quarantine=backend;
                            else delete backend;
                        };
                        if (auto first=pool()) {
                            Acquisition::Observer b(pci,port.bar,port,*e,&state->online);
                            records->acquire(b,state->calibration,s,request,*first,pool,release);
                        }
                    } else if (edge) a::Detect<IOPCIDevice,Port>(pci,port.bar,port,*e,&state->online)
                        .run(state->calibration,s,state->attachment.isB());
                    else a::Qualify<IOPCIDevice,Port>(pci,port.bar,port,*s,&state->online)
                        .run(state->calibration,args->scalarInput[2]);
                }
                pci->Close(probe);
            }
            auto &r=edge?e->control:s->control;
            if (!r.finished) { r.finished=true; r.fail(topaz::record::Error::identity); }
            const bool passed=edge ? e->ok() : s->ok();
            const bool validDMA=!capture || records->passed(*e,request);
            bool published;
            if (edge) {
                published=put(fields,"PXIeEdgeFailure",uint32_t(r.error)) && put(fields,"PXIeEdgeStage",e->stage) &&
                    put(fields,"PXIeEdgeReady",passed) && put(fields,"PXIeEdgeFlags",r.flags) &&
                    put(fields,"PXIeEdgeInput",e->channel) && put(fields,"PXIeEdgeRising",e->rising) &&
                    put(fields,"PXIeEdgePoints",e->taken) && put(fields,"PXIeEdgeReturned",e->returned);
                if (capture) {
                    const auto &t=records->timing;
                    const auto &a0=records->wave[0].bus;
                    const auto &a1=records->wave[1].bus;
                    published=published && put(fields,"PXIeEdgeChoice",e->selection) && put(fields,"PXIeEdgeDMAReady",validDMA) &&
                        put(fields,"PXIeEdgeDMAFailure",!validDMA) &&
                        put(fields,"PXIeEdgeDMARetained",state->quarantine!=nullptr) &&
                        put(fields,"PXIeEdgeEventBytes",t.observed) && put(fields,"PXIeEdgeEventTags",t.tags) &&
                        put(fields,"PXIeEdgeEventFailure",uint32_t(t.bus.fault)) &&
                        put(fields,"PXIeEdgeEventRestored",!!(t.bus.flags&topaz::dma::link::restored)) &&
                        put(fields,"PXIeEdgeClosed",records->closed) &&
                        put(fields,"PXIeEdgeWaveAttempts",unsigned(a0.attempted)+unsigned(a1.attempted)) &&
                        put(fields,"PXIeEdgeWaveFailure",uint32_t(a0.fault)) &&
                        put(fields,"PXIeEdgeSecondWaveFailure",uint32_t(a1.fault)) &&
                        put(fields,"PXIeEdgeWaveRestored",!!(a0.flags&topaz::dma::link::restored)) &&
                        put(fields,"PXIeEdgeSecondWaveRestored",!!(a1.flags&topaz::dma::link::restored));
                }
            } else {
                published=put(fields,"PXIeAnalogFailure",uint32_t(r.error)) && put(fields,"PXIeAnalogStage",s->stage) &&
                    put(fields,"PXIeAnalogReady",passed) && put(fields,"PXIeAnalogFlags",r.flags) &&
                    put(fields,"PXIeAnalogFrames",s->filled) && put(fields,"PXIeAnalogMask0",s->mask[0]) &&
                    put(fields,"PXIeAnalogMask1",s->mask[1]) && put(fields,"PXIeAnalogReturned",s->returned);
                const auto &p=s->profile;
                if (p.split()) {
                    // Omit both single-setting fields. A legacy client
                    // must not infer the first input describes the second.
                    PXIeTomicPreset other{};
                    published=published && pxieTomicPreset(p.member(1),PXIeStampAPI,&other) &&
                        put(fields,"PXIeAnalogSweep",p.key()) &&
                        put(fields,"PXIeAnalogRange0MV",p.rangeMV) && put(fields,"PXIeAnalogBandwidth0MHz",p.bandMHz) &&
                        put(fields,"PXIeAnalogRange1MV",other.rangeMV) && put(fields,"PXIeAnalogBandwidth1MHz",other.bandMHz);
                } else {
                    published=published && put(fields,"PXIeAnalogRangeMV",p.rangeMV) &&
                        put(fields,"PXIeAnalogBandwidthMHz",p.bandMHz);
                }
            }
            published=published && probe->SetProperties(fields)==kIOReturnSuccess;
            fields->release();
            // The successful analog-reference trial owns the two completed
            // records. Never let a different acquisition silently reuse them.
            if (edge || !published || !passed) state->compatible=false;
            if (!published || !passed || !validDMA) state->verified=false;
            if (!published) return kIOReturnError;
        }
        if (edge) {
            if (!e) return kIOReturnNotReady;
            e->meta(out,state->attachment.entry);
        } else {
            if (!s) return kIOReturnNotReady;
            s->encode(out,state->attachment.entry);
        }
        return kIOReturnSuccess;
    }
    if (selector==PXIeRingCommit) {
        if (args->structureOutput || args->structureOutputMaximumSize ||
            args->scalarOutputCount!=5) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &book=state->recordings;
        auto &writer=ivars->ring;
        if (!state->verified || state->quarantine || !ivars->ringMemory || !ivars->controlMemory ||
            !book.receipt(writer,state->attachment.entry,args->scalarInput[2])) return kIOReturnNotReady;
        // This receipt is CPU-only. It cannot open PCI or repeat a transfer.
        auto fields=OSDictionary::withCapacity(2);
        if (!fields) return kIOReturnNoMemory;
        // A stop can arrive after the last page. Publish the same decision
        // that will govern the next map, together with the closed ordinal.
        auto finished=book;
        finished.finish(writer);
        const bool ok=put(fields,"PXIeRingClosed",finished.closed) &&
                      (!book.duoSeries || put(fields,"PXIeRingDuoReady",finished.duoReady())) &&
                      probe->SetProperties(fields)==kIOReturnSuccess;
        fields->release();
        if (!ok) return kIOReturnError;
        book=finished;
        args->scalarOutput[0]=clientAPI;
        args->scalarOutput[1]=state->attachment.entry;
        args->scalarOutput[2]=book.closed;
        args->scalarOutput[3]=writer.next;
        args->scalarOutput[4]=book.previous;
        return kIOReturnSuccess;
    }
    if (selector==PXIeStreamPageCheck || selector==PXIeStreamTailCheck) {
        // Exercise the transport before any card is programmed.
        const unsigned n=selector==PXIeStreamPageCheck ? PXIeStreamPageBytes : PXIeStreamOverlap;
        if (args->structureOutput || args->scalarOutputCount!=PXIeStreamPageScalars ||
            args->structureOutputMaximumSize!=n) return kIOReturnBadArgument;
        uint64_t pattern[PXIeStreamPageBytes/8];
        for (unsigned i=0;i<n/8;++i) pattern[i]=state->attachment.entry^(selector<<32)^i;
        args->structureOutput=OSData::withBytes(pattern,n);
        if (!args->structureOutput) return kIOReturnNoMemory;
        args->scalarOutput[0]=clientAPI; args->scalarOutput[1]=state->attachment.entry;
        args->scalarOutput[2]=selector; args->scalarOutput[3]=n;
        return kIOReturnSuccess;
    }
    if (selector>=PXIeCrossEventLink && selector<=PXIeCrossEventTrace) {
        if (args->scalarOutputCount!=PXIeStampScalars || args->structureOutput ||
            args->structureOutputMaximumSize) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        const auto &log=state->crossEvents;
        if (!state->cross.attempted || !state->cross.control.finished || !log.bus.finished)
            return kIOReturnNotReady;
        if (selector==PXIeCrossEventLink) log.meta(args->scalarOutput);
        else if (selector==PXIeCrossEventDetails) log.details(args->scalarOutput);
        else log.trace(args->scalarOutput);
        return kIOReturnSuccess;
    }
    const bool scheduled=selector==PXIeCrossWaitReceive;
    const bool sendEvents=selector==PXIeCrossTimedExport;
    const bool timed=scheduled || sendEvents || selector==PXIeCrossTimedReceive;
    if (timed) selector=sendEvents ? PXIeCrossExport : PXIeCrossReceive;
    if (selector>=PXIeCrossReceive && selector<=PXIeCrossTimes) {
        if (args->scalarOutputCount!=PXIeRecordScalars || args->structureOutput ||
            args->structureOutputMaximumSize) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &s=state->cross;
        auto &r=s.control;
        auto v=args->scalarOutput;
        if (selector>=PXIeCrossPath) {
            if (!s.attempted || !r.finished) return kIOReturnNotReady;
            if (selector==PXIeCrossPath) s.path(v);
            else if (selector==PXIeCrossTimes) s.timestamps(v);
            else if (selector==PXIeCrossMeta) {
                r.meta(v);
                v[1]=topaz::dma::pair(r.flags,s.ready);
            } else {
                r.trace(v);
                v[6]=topaz::dma::pair(PXIeRecordPoints,PXIeCrossStride);
                v[7]=topaz::dma::pair(PXIeCrossDivisor,0);
            }
            return kIOReturnSuccess;
        }
        const bool tx=state->attachment.isA();
        if (!devices.a.enabled || !devices.b.enabled ||
            !(tx || state->attachment.isB()) ||
            selector!=(tx ? PXIeCrossExport : PXIeCrossReceive)) return kIOReturnNotPermitted;
        auto pci=state->pci;
        uint32_t prior=0;
        if (s.attempted || !pci || !state->verified || !state->loadedHere || !state->compatible ||
            !state->started || !state->aligned || !state->pattern.matchesPattern() || state->checked!=2 ||
            state->previews.next!=1 || state->response.attempted || state->quarantine ||
            !topaz::dma::link::acceptable(state->mapping) || !state->link.wide || !state->stamp.ok() ||
            !state->link.ok() || state->listen.attempted || state->stream || state->recordings.attempted || state->active[0].control.attempted ||
            !topaz::record::beforeStream(state->shots,prior) || prior) return kIOReturnNotReady;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        if (scheduled && !ivars->barrier.fresh()) return kIOReturnNotReady;
        auto backend=timed ? new topaz::dma::MapBackend(pci,&state->online) : nullptr;
        const auto status=timed && !backend ? kIOReturnNoMemory : pci->Open(probe);
        if (status!=kIOReturnSuccess) {
            s.attempted=true;
            s.source=tx;
            r.begin(); r.code=uint32_t(status);
            r.fail(topaz::record::Error::context);
            r.finished=true;
        } else {
            const bool valid=validTarget(pci,port.bar,state);
            if (tx) {
                topaz::cross::Burst<true,IOPCIDevice,Port> burst(pci,port.bar,port,s,&state->online);
                auto noNotify=[] {return false;};
                if (sendEvents) {
                    topaz::cross::EventTransfer<true,IOPCIDevice,Port,decltype(noNotify)> flow(burst,noNotify);
                    flow.run(valid,*backend,args->scalarInput[2]);
                    state->crossEvents=flow;
                } else burst.run(valid,noNotify,args->scalarInput[2]);
            } else {
                topaz::cross::Burst<false,IOPCIDevice,Port> burst(pci,port.bar,port,s,&state->online);
                auto notify=[&] {
                    auto d=OSDictionary::withCapacity(2);
                    if (!d) return false;
                    const bool sent=put(d,"PXIeCrossArmed",1) && put(d,"PXIeCrossWaitUS",s.slots[0].first)
                        && probe->SetProperties(d)==kIOReturnSuccess;
                    d->release();
                    return sent;
                };
                if (timed) {
                    topaz::cross::EventTransfer<false,IOPCIDevice,Port,decltype(notify)> flow(burst,notify);
                    if (scheduled) flow.barrier=&ivars->barrier;
                    flow.run(valid,*backend);
                    state->crossEvents=flow;
                } else burst.run(valid,notify);
            }
            pci->Close(probe);
        }
        const auto &event=state->crossEvents;
        const auto &bus=event.bus;
        if (bus.flags&topaz::dma::link::retained) state->quarantine=backend;
        else delete backend;
        const bool eventOK=timed && topaz::cross::routed(event);
        if (!s.ready || (timed && !eventOK)) state->verified=state->compatible=false;
        auto fields=OSDictionary::withCapacity(33);
        if (fields) {
            const bool logged=!timed || (put(fields,"PXIeCrossEventsReady",eventOK) &&
                put(fields,"PXIeCrossEventsFailure",uint32_t(bus.fault)) &&
                put(fields,"PXIeCrossEventsFlags",event.flags) && put(fields,"PXIeCrossEventsDMA",bus.flags) &&
                put(fields,"PXIeCrossEventsReads",bus.reads) && put(fields,"PXIeCrossEventsWrites",bus.writes) &&
                put(fields,"PXIeCrossEventsPrepared",bus.prepared) && put(fields,"PXIeCrossEventsCompleted",bus.completed) &&
                put(fields,"PXIeCrossEventsStopped",bus.finalMask) && put(fields,"PXIeCrossEventsTags",event.tags) &&
                put(fields,"PXIeCrossEventsChanged",event.changed) && put(fields,"PXIeCrossEventsEvidence",bus.evidence) &&
                put(fields,"PXIeCrossEventsBytes",bus.count<=event.limit ? bus.count : 0) &&
                put(fields,"PXIeCrossEventsStatus",event.statusAtCompletion) &&
                put(fields,"PXIeCrossEventsZero",event.zeroCreditChecks) &&
                put(fields,"PXIeCrossEventsRetained",state->quarantine!=nullptr));
            if (logged && put(fields,"PXIeCrossReady",s.ready) && put(fields,"PXIeCrossFailure",uint32_t(r.error)) &&
                put(fields,"PXIeCrossArmed",0) && put(fields,"PXIeCrossSource",tx) &&
                put(fields,"PXIeCrossStage",s.stage) && put(fields,"PXIeCrossFlags",r.flags) &&
                put(fields,"PXIeCrossReads",r.reads) && put(fields,"PXIeCrossWrites",r.writes) &&
                put(fields,"PXIeCrossIdle",r.finalState) && put(fields,"PXIeCrossStopped",r.afterMask) &&
                put(fields,"PXIeCrossEntered",s.entered) && put(fields,"PXIeCrossPassed",s.passed) &&
                put(fields,"PXIeCrossReleased",s.releaseIssued) && put(fields,"PXIeCrossPulses",r.pulses()) &&
                put(fields,"PXIeCrossRestored",(r.flags&topaz::record::restored)!=0) &&
                ((r.flags&topaz::record::restored) || put(fields,"PXIeIDStatus",uint32_t(pxie::IDStatus::restoreFailed))))
                probe->SetProperties(fields);
            fields->release();
        }
        s.path(v);
        return kIOReturnSuccess;
    }
    if (selector>=PXIeListenStart && selector<=PXIeListenTrace) {
        if (args->scalarOutputCount!=PXIeRecordScalars || args->structureOutput ||
            args->structureOutputMaximumSize) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &s=state->listen;
        auto &r=s.control;
        auto v=args->scalarOutput;
        if (selector!=PXIeListenStart) {
            if (!s.attempted || !r.finished) return kIOReturnNotReady;
            if (selector==PXIeListenStatus) s.report(v);
            else if (selector==PXIeListenMeta) {
                r.meta(v);
                v[1]=topaz::dma::pair(r.flags,s.ready);
            } else {
                r.trace(v);
                v[6]=topaz::dma::pair(PXIeRecordPoints,PXIeCrossStride);
                v[7]=topaz::dma::pair(PXIeCrossDivisor,0);
            }
            return kIOReturnSuccess;
        }
        auto pci=state->pci;
        uint32_t prior=0;
        if (s.attempted || !pci || !state->verified || !state->loadedHere || !state->compatible ||
            !state->started || !state->aligned || !state->pattern.matchesPattern() || state->checked<2 ||
            state->previews.next!=1 || state->response.attempted || state->quarantine ||
            !topaz::dma::link::acceptable(state->mapping) || !state->link.wide || !state->stamp.ok() ||
            !state->link.ok() || state->listen.attempted || state->cross.attempted || state->stream || state->recordings.attempted || state->active[0].control.attempted ||
            !topaz::record::beforeStream(state->shots,prior) || prior) return kIOReturnNotReady;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        const auto status=pci->Open(probe);
        if (status!=kIOReturnSuccess) {
            s.attempted=true;
            r.begin(); r.code=uint32_t(status);
            r.fail(topaz::record::Error::context);
            r.finished=true;
        } else {
            const bool valid=validTarget(pci,port.bar,state);
            topaz::trigger::Listen<IOPCIDevice,Port> path(pci,port.bar,port,s,&state->online);
            path.run(valid);
            pci->Close(probe);
        }
        if (!s.ready) state->verified=state->compatible=false;
        auto fields=OSDictionary::withCapacity(14);
        if (fields) {
            if (put(fields,"PXIeListenReady",s.ready) && put(fields,"PXIeListenFailure",uint32_t(r.error)) &&
                put(fields,"PXIeListenStage",s.stage) && put(fields,"PXIeListenFlags",r.flags) &&
                put(fields,"PXIeListenReads",r.reads) && put(fields,"PXIeListenWrites",r.writes) &&
                put(fields,"PXIeListenIdle",r.finalState) && put(fields,"PXIeListenStopped",r.afterMask) &&
                put(fields,"PXIeListenPoints",s.taken) && put(fields,"PXIeListenInput",s.active.input) &&
                put(fields,"PXIeListenRoute",s.active.route) &&
                put(fields,"PXIeListenRestored",(r.flags&topaz::record::restored)!=0) &&
                ((r.flags&topaz::record::restored) || put(fields,"PXIeIDStatus",uint32_t(pxie::IDStatus::restoreFailed))))
                probe->SetProperties(fields);
            fields->release();
        }
        s.report(v);
        return kIOReturnSuccess;
    }
    const bool deferred=selector==PXIeDeferredStart;
    if (deferred) selector=PXIeTimedStart;
    // Normalize only the explicit, disjoint cross-trigger wave methods.
    // No setup, event, live or ordinary capture selector is valid in this bank.
    static_assert(PXIeCrossWaveBank>PXIeStreamFirst+PXIeStreamBlocks*PXIeStreamSelectorStride);
    const bool crossWave=selector>=PXIeCrossWaveBank;
    if (crossWave) {
        uint32_t idx=0,op=0;
        selector-=PXIeCrossWaveBank;
        if (args->structureOutput || args->structureOutputMaximumSize ||
            !topaz::dma::CrossWave::select(selector,idx,op)) return kIOReturnBadArgument;
    }
    if (depth && (args->structureOutput || args->structureOutputMaximumSize ||
                  args->scalarOutputCount!=PXIeWaveScalars)) return kIOReturnBadArgument;
    if (!depth && selector>=PXIeStreamRun) {
        namespace stream=topaz::stream;
        namespace link=topaz::dma::link;
        static_assert(PXIeStreamRun==PXIeShotStride*PXIeShotCount && PXIeWaveScalars==16);
        stream::Selector sel;
        const unsigned windowLimit=selector<=PXIeRingLast ? PXIeRingLimit(unsigned(selector)) : 0;
        if ((!rolling && !windowLimit && !sel.decode(selector)) || args->structureOutput ||
            args->scalarOutputCount!=(sel.page() ? PXIeStreamPageScalars : PXIeWaveScalars) ||
            args->structureOutputMaximumSize!=sel.bytes()) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &session=state->stream;
        auto out=args->scalarOutput;
        if (!rolling && !windowLimit && selector!=PXIeStreamRun) {
            if (!session || !session->control.finished) return kIOReturnNotReady;
            const auto &w=session->blocks[sel.index].wave;
            if (sel.page()) {
                // This is a bounded copy of the retained payload. Never expose
                // a DMA address, the remainder of a page or a live mapping.
                if (!session->accepted) return kIOReturnNotReady;
                const auto data=OSData::withBytes(&w.payload[sel.offset()/8],sel.bytes());
                if (!data) return kIOReturnNoMemory;
                args->structureOutput=data;
                out[0]=clientAPI; out[1]=state->attachment.entry;
                out[2]=selector; out[3]=sel.bytes();
            }
            else if (sel.method==PXIeStreamQuery) session->summary(out);
            else if (sel.method==PXIeStreamMeta) {
                session->control.meta(out);
                out[1]=topaz::dma::pair(session->control.flags,session->accepted);
            }
            else if (sel.method==PXIeStreamTrace) {
                session->control.trace(out);
                out[6]=topaz::dma::pair(PXIeRecordPoints,PXIeStreamStride);
                out[7]=topaz::dma::pair(PXIeStreamDivisor,PXIeStreamBlockBytes);
            }
            else if (sel.method==PXIeStreamProgress) session->progress(sel.index,out);
            else if (sel.method==PXIeWaveQuery) w.meta(out);
            else if (sel.method==PXIeWaveDetails) w.details(out);
            else if (!session->accepted || !w.block(sel.method,out)) return kIOReturnNotReady;
            return kIOReturnSuccess;
        }
        uint32_t prior=0,source=0;
        if (session || (windowLimit || rolling ? !state->recordings.canMap() : state->recordings.attempted!=0) ||
            state->listen.attempted || state->active[0].control.attempted ||
            !streamOrigin(state,rolling || windowLimit!=0,prior,source,rolling))
            return kIOReturnBusy;
        auto pci=state->pci;
        if (!pci || !state->verified || !state->loadedHere || !state->compatible || !state->started ||
            !state->aligned || !state->pattern.matchesPattern() || state->checked<2 ||
            state->previews.next!=1 || state->response.attempted || state->quarantine ||
            !link::acceptable(state->mapping) || !state->link.wide || !state->stamp.ok() ||
            !state->link.ok()) return kIOReturnNotReady;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        if (ivars->ticketMemory) return kIOReturnBadArgument;
        auto feed=ivars->feedMemory ? &ivars->feed : nullptr;
        const bool conditioned=source==PXIeRingAfterFront;
        if (rolling) {
            if (!conditioned || feed || state->checked!=2 || prior || (!state->inputLease.fresh() && !inputHandoff(state)))
                return kIOReturnNotReady;
            const auto method=uint32_t(selector);
            const auto request=args->scalarInput[2];
            switch (PXIeRollingDivisor(selector)) {
            case 8: return rollingRequest<8>(probe,ivars,port,method,request,out);
            case 9: return rollingRequest<9>(probe,ivars,port,method,request,out);
            case 10: return rollingRequest<10>(probe,ivars,port,method,request,out);
            case 12: return rollingRequest<12>(probe,ivars,port,method,request,out);
            case 2500: return rollingRequest<2500>(probe,ivars,port,method,request,out);
            case 500: return rollingRequest<500>(probe,ivars,port,method,request,out);
            case 125: return rollingRequest<125>(probe,ivars,port,method,request,out);
            case 80: return rollingRequest<80>(probe,ivars,port,method,request,out);
            case 50: return rollingRequest<50>(probe,ivars,port,method,request,out);
            case 40: return rollingRequest<40>(probe,ivars,port,method,request,out);
            case 38: return rollingRequest<38>(probe,ivars,port,method,request,out);
            case 37: return rollingRequest<37>(probe,ivars,port,method,request,out);
            case 36: return rollingRequest<36>(probe,ivars,port,method,request,out);
            case 19: return rollingRequest<19>(probe,ivars,port,method,request,out);
            case 17: return rollingRequest<17>(probe,ivars,port,method,request,out);
            case 27: return rollingRequest<27>(probe,ivars,port,method,request,out);
            case 25: return rollingRequest<25>(probe,ivars,port,method,request,out);
            case 20: return rollingRequest<20>(probe,ivars,port,method,request,out);
            case 15: return rollingRequest<15>(probe,ivars,port,method,request,out);
            case 18: return rollingRequest<18>(probe,ivars,port,method,request,out);
            case 16: return rollingRequest<16>(probe,ivars,port,method,request,out);
            default: return kIOReturnBadArgument;
            }
        }
        stream::Front<IOPCIDevice,Port> front(pci,port.bar,port,&state->online);
        const bool repeatDuo=state->recordings.duoReady();
        if (repeatDuo && (selector!=PXIeRingDuoTwenty || !conditioned || prior ||
            args->scalarInput[2]>>32!=state->recordings.previous)) return kIOReturnNotReady;
        const bool sharedEdge=PXIeDuoGateMethod(unsigned(selector));
        const auto profileBits=PXIeDuoProfileBits(unsigned(selector));
        if ((profileBits || sharedEdge) &&
            (uint32_t(args->scalarInput[2]>>32)&(sharedEdge ? 0x03000000u:0xff000000u))!=profileBits)
            return kIOReturnBadArgument;
        const bool stepStart=selector==PXIeRingStepForty || PXIeRingPassive(unsigned(selector));
        const uint64_t marker=stepStart ? args->scalarInput[2]>>32:0;
        if (stepStart && (!conditioned || prior || state->checked!=2 || state->recordings.closed ||
            !PXIeRingGateMatches(unsigned(selector),marker))) return kIOReturnNotReady;
        // The dedicated output token never enters the normal position,
        // trigger or journal decoders. Ordinary methods cannot opt in.
        const uint64_t streamRequest=!windowLimit ? 0 :
            probeBurst ? args->scalarInput[2]&0xffffffffull:args->scalarInput[2];
        if (conditioned && (!windowLimit ||
            !front.resolve(state->calibration,state->analog,
                (stepStart || sharedEdge || profileBits || repeatDuo) ? ((streamRequest>>16)&0xffffu):streamRequest>>16,marker)))
            return kIOReturnNotReady;
        const unsigned clockSelector=PXIeClockSelectorForLimit(windowLimit);
        const bool singleFront=conditioned && windowLimit && !stepStart &&
            !PXIeDuoSelector(unsigned(selector)) && !PXIeFlowSelector(unsigned(selector));
        if (probeBurst) {
            if (selector!=PXIeRingOne || !singleFront || state->checked!=2 || prior ||
                !state->inputLease.fresh() || state->tick || !state->trim || !state->trim->ok() ||
                state->recordings.attempted!=state->recordings.closed ||
                !stream::ProbePulse::request(args->scalarInput[2],state->recordings.closed+1,source,front.key(),passiveProbe))
                return kIOReturnNotReady;
            front.probeRequested=true;
            front.probe.passive=passiveProbe;
            if (!front.canProbe()) return kIOReturnNotReady;
        }
        const bool bulk=PXIeBulkMethod(unsigned(selector));
        if (bulk && (!singleFront || front.key()!=1000 || prior || state->checked!=2 ||
            !state->inputLease.fresh() || state->recordings.closed!=state->recordings.attempted ||
            windowLimit!=PXIeRingLimit(unsigned(selector)))) return kIOReturnNotReady;
        if (selector==PXIeRingDoubleOne && (!singleFront || front.key()!=1000 || prior ||
            state->recordings.attempted || state->recordings.closed || state->recordings.previous ||
            state->checked!=2 || !state->inputLease.fresh())) return kIOReturnNotReady;
        if (singleFront && PXIeFrontClockMethod(unsigned(selector)) && (prior || state->checked!=2))
            return kIOReturnNotReady;
        if (clockSelector && (selector!=clockSelector || !conditioned || prior || state->checked!=2 ||
            !PXIeClockRequest(clockSelector,state->recordings.closed+1,front.key()))) return kIOReturnNotReady;
        auto acquire=[&](auto *session) {
            session->priorFiniteRounds=prior;
            auto &r=session->control;
            const auto status=pci->Open(probe);
            if (status!=kIOReturnSuccess) {
                r.begin();
                r.code=uint32_t(status);
                r.fail(topaz::record::Error::context);
                r.finished=true;
            } else {
                const bool valid=validTarget(pci,port.bar,state);
                stream::Run run(pci,port.bar,port,*session,&state->online);
                run.feed=feed;
                if (conditioned) {
                    front.c.bar=port.bar; // resolved by validTarget above
                    run.front=&front;
                }
                using Backend=topaz::dma::MapBackend;
                {
                    topaz::dma::WindowObjects<Backend> objects(bulk && session->priorRecordings,
                        PXIeTurnMethod(unsigned(selector)) ? windowLimit:0);
                    const bool reuse=singleFront && !prior && (bulk || !session->priorRecordings) &&
                        objects.eligible(singleFront,selector,front.key());
                    auto fetch=[&](auto &w) {
                        auto make=[&](){return new Backend(pci,&state->online);};
                        if (reuse) {
                            objects.read(w,state->quarantine,make,[&](auto &window) {
                                link::Test test(pci,port.bar,port,window,w.bus,&w);
                                test.run(!state->quarantine && window.online());
                            });
                            return;
                        }
                        auto backend=make();
                        if (!backend) {
                            w.bus.finished=true;
                            w.bus.fail(link::Fault::allocation);
                            return;
                        }
                        link::Test test(pci,port.bar,port,*backend,w.bus,&w);
                        test.run(!state->quarantine && backend->online());
                        if (w.bus.flags&link::retained) state->quarantine=backend;
                        else delete backend;
                    };
                    run.run(valid,fetch);
                } // release completed objects before closing the PCI provider
                pci->Close(probe);
            }
            if (feed) feed->finish(session->accepted);
            if (!session->accepted) state->verified=state->compatible=false;
            bool published=false;
            auto fields=OSDictionary::withCapacity((stepStart?96:conditioned?48:30)+(session->accepted?0:24));
            if (fields) {
                const auto &p=front.profile;
                if ((!conditioned || (
                     put(fields,"PXIeRingFrontKey",front.key()) &&
                     put(fields,"PXIeRingFrontOffset0",p.bias[0][topaz::analog::center]) &&
                     put(fields,"PXIeRingFrontOffset1",p.bias[1][topaz::analog::center]) &&
                     put(fields,"PXIeRingFrontCap0",p.cap[0]) &&
                     put(fields,"PXIeRingFrontCap1",p.cap[1]) &&
                     put(fields,"PXIeRingFrontCommands",front.serial.commands) &&
                     put(fields,"PXIeRingFrontWrites",front.serial.writes) &&
                     put(fields,"PXIeRingFrontAtArm",front.armEvidence()) &&
                     put(fields,"PXIeRingFrontReadyPolls",front.r.readyPolls) &&
                     put(fields,"PXIeRingFrontWaitUS",front.serial.spent) &&
                     put(fields,"PXIeRingFrontSetupUS",front.setupUS) &&
                     put(fields,"PXIeRingFrontReleaseUS",front.releaseUS) &&
                     put(fields,"PXIeRingFrontIdleChecks",front.checks) &&
                     (!p.loadMask || put(fields,"PXIeRingFrontTermination",front.termination())) &&
                     put(fields,"PXIeRingFrontReturned",front.returned) &&
                     put(fields,"PXIeRingFrontPhase",front.phase) &&
                     put(fields,"PXIeRingFrontFailure",uint32_t(front.r.error)) &&
                     (!front.paired || (put(fields,"PXIeRingFrontGate",front.paired) &&
                      put(fields,"PXIeRingFrontLevel",front.watching ?
                        topaz::analog::packed(p.low[front.channel],p.high[front.channel]):0))) &&
                     front.gate.publish([&](const char *key,uint64_t value){return put(fields,key,value);}) &&
                     put(fields,"PXIeRingFrontReady",front.ok()))) &&
                    (!probeBurst || front.probe.publish(state->recordings.attempted,
                        [&](const char *key,uint64_t value){return put(fields,key,value);})) &&
                    (!windowLimit || (put(fields,"PXIeRingLimit",windowLimit) &&
                     (!bulk || put(fields,"PXIeRingWindowBytes",PXIeSweepBlock(PXIeLargeMethod(unsigned(selector)))+PXIeStreamOverlap)) &&
                     (selector!=PXIeRingDoubleOne || put(fields,"PXIeRingWindowBytes",PXIeDoubleWindowBytes)) &&
                     (!ivars->ring.duo || (put(fields,"PXIeRingDuo",1) &&
                      put(fields,"PXIeRingTickets",ivars->ring.granted))) &&
                     (!ivars->ring.launchTag ||
                      (put(fields,"PXIeRingStart",ivars->ring.launchTag) &&
                       put(fields,"PXIeRingStartReady",ivars->ring.launched) &&
                       put(fields,"PXIeRingStartClosed",ivars->ring.launchClosed) &&
                       put(fields,"PXIeRingStartPolls",session->startProof.activePolls) &&
                       put(fields,"PXIeRingStartPins",session->startProof.pins) &&
                       put(fields,"PXIeRingStartPulse",session->startProof.pulsed!=0))) &&
                     (!session->quiet || !session->accepted || put(fields,"PXIeRingNoStart",1)) &&
                     put(fields,"PXIeRingSource",source) &&
                     put(fields,"PXIeRingRound",state->recordings.attempted) &&
                     put(fields,"PXIeRingClosed",state->recordings.closed) &&
                     (!state->recordings.duoSeries || put(fields,"PXIeRingDuoReady",0)) &&
                     put(fields,"PXIeRingPrevious",state->recordings.previous) &&
                     put(fields,"PXIeRingEarly",session->requestedStop) &&
                     put(fields,"PXIeRingHighWater",ivars->ring.highWater) &&
                     put(fields,"PXIeRingAck",ivars->ring.publishedAck))) &&
                    streamStop(fields,*session) &&
                    put(fields,"PXIeStreamReady",session->accepted && !session->quiet) &&
                    put(fields,"PXIeStreamPrior",session->priorFiniteRounds) &&
                    put(fields,"PXIeStreamFailure",uint32_t(r.error)) && put(fields,"PXIeStreamFlags",r.flags) &&
                    put(fields,"PXIeStreamEntered",session->entered) && put(fields,"PXIeStreamCompleted",session->completed) &&
                    put(fields,"PXIeStreamBias",r.biasTrace) && put(fields,"PXIeStreamMatches",session->matched) &&
                    // Write both fields every round so a new divider cannot
                    // inherit an earlier pair's clock proof in IORegistry.
                    (!singleFront || (put(fields,"PXIeStreamClockSteps",r.clockSteps) &&
                     put(fields,"PXIeStreamClockRatio",r.ratio))) &&
                    put(fields,"PXIeStreamDivisor",singleFront ? PXIeRingDivisor(unsigned(selector)) : r.ratio) &&
                    put(fields,"PXIeStreamReads",r.reads) && put(fields,"PXIeStreamWrites",r.writes) &&
                    put(fields,"PXIeStreamIdle",r.finalState) && put(fields,"PXIeStreamStopped",r.afterMask) &&
                    put(fields,"PXIeStreamStable",session->stop2) && put(fields,"PXIeStreamRetained",state->quarantine!=nullptr) &&
                    put(fields,"PXIeStreamRestored",(r.flags&topaz::record::restored)!=0) &&
                    ((r.flags&topaz::record::restored) || put(fields,"PXIeIDStatus",uint32_t(pxie::IDStatus::restoreFailed))))
                    published=probe->SetProperties(fields)==kIOReturnSuccess;
                fields->release();
            }
            if (conditioned && !published) {
                session->accepted=state->compatible=state->verified=false;
                r.fail(topaz::record::Error::context);
            }
        };
        if (windowLimit) {
            // The ordinary path and the qualified front-end path cannot
            // share a binding. Neither can follow a partial preparation.
            if (PXIeDuoSelector(unsigned(selector)) && (prior || (state->recordings.attempted && !repeatDuo) ||
                state->checked!=2 || (!conditioned && (source || state->calibration || state->analog || state->trim)) ||
                state->edge || state->edgeRecords || state->jointSession || state->cross.attempted ||
                state->sense || state->tick || !state->inputLease.fresh()))
                return kIOReturnNotReady;
            if (feed || !ivars->ringMemory || !ivars->controlMemory ||
                ivars->ring.largeMapping!=PXIeLargeMethod(unsigned(selector)))
                return kIOReturnNotReady;
            uint32_t role=0;
            if (PXIeDuoPulseMethod(unsigned(selector)) || sharedEdge) {
                const bool first=state->attachment.isA();
                if (first==(state->attachment.isB())) return kIOReturnNotPermitted;
                if (sharedEdge) {
                    const auto request=uint32_t(args->scalarInput[2]>>32)^profileBits;
                    if (!conditioned || !state->trim || !state->trim->ok()) return kIOReturnNotReady;
                    role=PXIeDuoGateFromRequest(first,front.key(),request,PXIeStampAPI);
                    if (!PXIeDuoGateMatches(unsigned(selector),role) || !front.resolveGate(state->calibration,role)) return kIOReturnNotReady;
                } else role=first ? PXIeLaunchSource:PXIeLaunchListener;
            }
            auto startRing=[&](auto *extended)->kern_return_t {
                if (!extended) return kIOReturnNoMemory;
                if (!state->recordings.begin(ivars->ring,state->attachment.entry,unsigned(selector),streamRequest,source,conditioned,front.tag,role,conditioned ? front.key():0)) {
                    delete extended;
                    return kIOReturnNotReady;
                }
                extended->finiteSource=source;
                extended->priorRecordings=state->recordings.closed;
                extended->previousStop=state->recordings.previous;
                extended->producer=&ivars->ring;
                extended->requested=windowLimit;
                acquire(extended);
                extended->seal(out);
                delete extended;
                return kIOReturnSuccess;
            };
            if (selector==PXIeRingEight200) return startRing(new stream::Series<true,40,true,false,false,true>{});
            if (selector==PXIeRingEight400) return startRing(new stream::Series<true,20,true,false,false,true>{});
            if (selector==PXIeRingEight500) return startRing(new stream::Series<true,16,true,false,false,true>{});
            if (selector==PXIeRingEight667) return startRing(new stream::Series<true,12,true,false,false,true>{});
            if (selector==PXIeRingLarge250) return startRing(new stream::Series<true,32,true>{});
            if (selector==PXIeRingLarge333) return startRing(new stream::Series<true,24,true>{});
            if (selector==PXIeRingLarge400) return startRing(new stream::Series<true,20,true>{});
            if (selector==PXIeRingLarge500) return startRing(new stream::Series<true,16,true>{});
            if (selector==PXIeRingTurn80) return startRing(new stream::Series<true,100,true>{});
            if (selector==PXIeRingTurn100) return startRing(new stream::Series<true,80,true>{});
            if (selector==PXIeRingTurn125) return startRing(new stream::Series<true,64,true>{});
            if (selector==PXIeRingTurn200) return startRing(new stream::Series<true,40,true>{});
            if (selector==PXIeRingBulk80) return startRing(new stream::Series<true,100>{});
            if (selector==PXIeRingBulk100) return startRing(new stream::Series<true,80>{});
            if (selector==PXIeRingBulk125) return startRing(new stream::Series<true,64>{});
            if (selector==PXIeRingBulk200) return startRing(new stream::Series<true,40>{});
            if (selector==PXIeRingDoubleOne) return startRing(new stream::Series<true,400,false,false,true>{});
            if (selector==PXIeRing180 || selector==PXIeRingDuo180) return startRing(new stream::Series<true,1000,true,true>{});
            if (selector==PXIeRing900 || selector==PXIeRingDuo900 || selector==PXIeRingDuoStart900 ||
                selector==PXIeRingDuoGate900) return startRing(new stream::Series<true,5000,true,true>{});
            if (selector==PXIeRingFortyFive || selector==PXIeRingDuoFortyFive) return startRing(new stream::Series<true,1000,true>{});
            switch (PXIeRingPeriodNS(unsigned(selector))) {
            case 400: return startRing(new stream::Series<true,400>{});
            case 600: return startRing(new stream::Series<true,600>{});
            case 1000: return startRing(new stream::LongSession{});
            case 2000: return startRing(new stream::Series<true,2000>{});
            case 4000: return startRing(new stream::Series<true,4000>{});
            case 5000: return startRing(new stream::Series<true,5000>{});
            case 10000: return startRing(new stream::Series<true,10000>{});
            default: return kIOReturnBadArgument;
            }
        } else {
            if (ivars->ringMemory || ivars->controlMemory) return kIOReturnBadArgument;
            if (feed && !feed->begin(state->attachment.entry)) return kIOReturnNotReady;
            session=new stream::Session{};
            if (!session) {
                if (feed) feed->finish(false);
                return kIOReturnNoMemory;
            }
            acquire(session);
            session->summary(out);
        }
        return kIOReturnSuccess;
    }
    unsigned shotIndex=0;
    if (!depth && !topaz::record::selectShot(selector,shotIndex)) return kIOReturnBadArgument;
    auto &shot=state->shots[shotIndex];
    // Keep the first round in the registry for both host validation and
    // offline comparison. The additional names are fixed driver literals.
    auto shotField=[&](OSDictionary *fields,const char *key,uint64_t val) {
        if (!shotIndex && !crossWave) return put(fields,key,val);
        char target[64]="PXIeAgain";
        if (crossWave) __builtin_memcpy(target,"PXIeCross",9);
        unsigned i=9;
        for (const char *p=key+4;*p;++p) {
            if (i+1>=sizeof(target)) return false;
            target[i++]=*p;
        }
        target[i]='\0';
        return put(fields,target,val);
    };
    if (depth) {
        namespace dp=topaz::depth;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &journal=state->depth;
        auto &reader=ivars->depth;
        dp::Plan plans[2]{};
        if (!ivars->depthMemory || journal.closed>=2 || !depthPlans(state,plans)) return kIOReturnNotReady;
        const unsigned slot=journal.closed;
        const auto &layout=plans[slot];
        const auto seq=args->scalarInput[2];
        auto publish=[&](unsigned closed) {
            auto data=OSDictionary::withCapacity(12);
            if (!data) return false;
            const bool ok=put(data,"PXIeDepthSlot",slot) && put(data,"PXIeDepthClosed",closed) &&
                put(data,"PXIeDepthFailure",uint32_t(reader.error)) &&
                put(data,"PXIeDepthCompleted",reader.next) && put(data,"PXIeDepthMatches",reader.matched) &&
                put(data,"PXIeDepthAnchor",reader.compared) && put(data,"PXIeDepthFirst",layout.first) &&
                put(data,"PXIeDepthStop",layout.stopBytes) && put(data,"PXIeDepthMaxUS",reader.masterMax) &&
                put(data,"PXIeDepthTotalUS",uint32_t(reader.masterTotal)) &&
                put(data,"PXIeDepthReady",!journal.failed && reader.next==dp::count) &&
                put(data,"PXIeDepthRestored",!journal.failed && !state->quarantine) &&
                probe->SetProperties(data)==kIOReturnSuccess;
            data->release();
            return ok;
        };
        if (selector==PXIeDepthReceipt) {
            if (!reader.canCommit(journal,seq)) return kIOReturnNotReady;
            if (!publish(slot+1)) {journal.failed=true;return kIOReturnError;}
            reader.commit(journal);
        } else {
            if (!reader.allowed(journal,seq)) return kIOReturnNotReady;
            auto read=[&](auto &w,unsigned) {
                return __atomic_load_n(&state->online,__ATOMIC_ACQUIRE) && !state->quarantine &&
                    runInput(w)==kIOReturnSuccess;
            };
            const bool ok=reader.batch(journal,seq,layout,state->crossWave[slot],state->attachment.entry,read);
            if (!ok) {
                journal.failed=true;
                state->verified=state->compatible=false;
            }
            if ((!ok || reader.next==dp::width || reader.next==dp::count) && !publish(slot)) {
                journal.failed=true;
                return kIOReturnError;
            }
            if (!ok) return kIOReturnError;
        }
        reader.report(state->attachment.entry,layout,args->scalarOutput);
        return kIOReturnSuccess;
    }
    auto publishEvents=[&]() {
        namespace link=topaz::dma::link;
        const auto &s=shot.events;
        const auto &r=s.bus;
        auto fields=OSDictionary::withCapacity(16);
        if (fields) {
            if (shotField(fields,"PXIeEventsFailure",uint32_t(r.fault)) &&
                shotField(fields,"PXIeEventsReady",s.ok()) && shotField(fields,"PXIeEventsFlags",s.flags) &&
                shotField(fields,"PXIeEventsRestored",(r.flags&link::restored)!=0) &&
                shotField(fields,"PXIeEventsDMA",r.flags) && shotField(fields,"PXIeEventsStopped",r.finalMask) &&
                shotField(fields,"PXIeEventsPrepared",r.prepared) && shotField(fields,"PXIeEventsCompleted",r.completed) &&
                shotField(fields,"PXIeEventsReads",r.reads) && shotField(fields,"PXIeEventsWrites",r.writes) &&
                shotField(fields,"PXIeEventsBytes",r.count<=topaz::dma::RecordEvents::limit ? r.count : 0) &&
                shotField(fields,"PXIeEventsEvidence",r.evidence) && shotField(fields,"PXIeEventsTags",s.tags) &&
                shotField(fields,"PXIeEventsChanged",s.changed) && shotField(fields,"PXIeEventsBaseline",s.baselineChecks) &&
                shotField(fields,"PXIeEventsRoute",s.route.verified()) &&
                (!s.deferred || (shotField(fields,"PXIeEventsDeferred",1) &&
                  shotField(fields,"PXIeEventsZeroCreditChecks",s.zeroCreditChecks) &&
                  (!s.controllerHeld || shotField(fields,"PXIeEventsCompletionStatus",s.statusAtCompletion)))) &&
                ((r.flags&link::restored) || put(fields,"PXIeIDStatus",uint32_t(pxie::IDStatus::restoreFailed))))
                probe->SetProperties(fields);
            fields->release();
        }
    };
    if (selector>=PXIeEventsQuery && selector<=PXIeEventsTrace) {
        static_assert(PXIeStampScalars==PXIeLinkScalars);
        if (args->scalarOutputCount!=PXIeStampScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &s=shot.events;
        if (!s.bus.finished) return kIOReturnNotReady;
        if (selector==PXIeEventsQuery) s.meta(args->scalarOutput);
        else if (selector==PXIeEventsTrace) s.trace(args->scalarOutput);
        else s.details(args->scalarOutput);
        return kIOReturnSuccess;
    }
    const auto passIndex=selector/PXIeWaveSelectorStride;
    const auto liveMethod=selector%PXIeWaveSelectorStride;
    if (passIndex<PXIeLivePasses && liveMethod>=PXIeLiveStart && liveMethod<=PXIeLiveCursor) {
        static_assert(PXIeRecordScalars==PXIeLinkScalars);
        if (args->scalarOutputCount!=PXIeRecordScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &e=state->active[passIndex];
        auto &c=e.control;
        if (liveMethod!=PXIeLiveStart) {
            if (!c.finished) return kIOReturnNotReady;
            if (liveMethod==PXIeLiveTrace) e.meta(args->scalarOutput);
            else if (liveMethod==PXIeLiveTiming) e.trace(args->scalarOutput);
            else if (liveMethod==PXIeLiveProgress) e.progress(args->scalarOutput);
            else if (liveMethod==PXIeLiveCredits) e.grants.report(args->scalarOutput);
            else e.cursor.report(args->scalarOutput);
            return kIOReturnSuccess;
        }
        namespace link=topaz::dma::link;
        auto pci=state->pci;
        if (!pci || !state->verified || !state->loadedHere || !state->compatible || !state->started ||
            !state->aligned || !state->pattern.matchesPattern() || state->checked<2 ||
            state->previews.next!=1 || state->response.attempted || state->quarantine ||
            !link::acceptable(state->mapping) || !state->link.wide || !state->stamp.ok() ||
            !state->link.ok()) return kIOReturnNotReady;
        if (state->listen.attempted || state->cross.attempted || state->stream || state->recordings.attempted || c.attempted || shot.record.attempted || shot.events.bus.attempted ||
            !topaz::live::canStart(unsigned(passIndex),state->active,shot.wave)) return kIOReturnBusy;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        auto flow=new topaz::live::Flow<IOPCIDevice,Port>(pci,port,e,&state->online,passIndex ? state->active[passIndex-1].cursor.stable : 0);
        if (!flow) return kIOReturnNoMemory;
        const auto result=runInput(*flow);
        if (result==kIOReturnSuccess) {
            flow->finish();
            shot.wave[passIndex]=static_cast<const topaz::dma::Wave &>(*flow);
            if (!e.ok()) state->verified=state->compatible=false;
            const auto &r=flow->bus;
            auto fields=OSDictionary::withCapacity(24);
            if (fields) {
                if (put(fields,passIndex ? "PXIeRepeatInitial" : "PXIeLiveInitial",uint32_t(c.initialRaw)) &&
                    put(fields,passIndex ? "PXIeRepeatFresh" : "PXIeLiveFresh",e.cursor.fresh.raw) &&
                    put(fields,passIndex ? "PXIeRepeatStable" : "PXIeLiveStable",e.cursor.stable) &&
                    put(fields,passIndex ? "PXIeRepeatIssued" : "PXIeLiveIssued",e.grants.issued) && put(fields,passIndex ? "PXIeRepeatCompletedGrants" : "PXIeLiveCompletedGrants",e.grants.completed) &&
                    put(fields,passIndex ? "PXIeRepeatReady" : "PXIeLiveReady",e.ok()) && put(fields,passIndex ? "PXIeRepeatFailure" : "PXIeLiveFailure",uint32_t(c.error)) &&
                    put(fields,passIndex ? "PXIeRepeatFlags" : "PXIeLiveFlags",c.flags) && put(fields,passIndex ? "PXIeRepeatState" : "PXIeLiveState",c.state) &&
                    put(fields,passIndex ? "PXIeRepeatIdle" : "PXIeLiveIdle",c.finalState) && put(fields,passIndex ? "PXIeRepeatObserved" : "PXIeLiveObserved",c.observations) &&
                    put(fields,passIndex ? "PXIeRepeatReads" : "PXIeLiveReads",c.reads) && put(fields,passIndex ? "PXIeRepeatWrites" : "PXIeLiveWrites",c.writes) &&
                    put(fields,passIndex ? "PXIeRepeatRatio" : "PXIeLiveRatio",c.ratio) && put(fields,passIndex ? "PXIeRepeatProgress" : "PXIeLiveProgress",e.progressing()) &&
                    put(fields,passIndex ? "PXIeRepeatPayload" : "PXIeLivePayload",e.payloadOK) && put(fields,passIndex ? "PXIeRepeatDMA" : "PXIeLiveDMA",r.flags) &&
                    put(fields,passIndex ? "PXIeRepeatDMAFailure" : "PXIeLiveDMAFailure",uint32_t(r.fault)) && put(fields,passIndex ? "PXIeRepeatStopped" : "PXIeLiveStopped",r.finalMask) &&
                    put(fields,passIndex ? "PXIeRepeatCompleted" : "PXIeLiveCompleted",r.completed) && put(fields,passIndex ? "PXIeRepeatPrepared" : "PXIeLivePrepared",r.prepared) &&
                    put(fields,passIndex ? "PXIeRepeatBytes" : "PXIeLiveBytes",r.count<=PXIeWaveBytes ? r.count : 0) &&
                    put(fields,passIndex ? "PXIeRepeatRestored" : "PXIeLiveRestored",(r.flags&link::restored)!=0) &&
                    ((r.flags&link::restored) || put(fields,"PXIeIDStatus",uint32_t(pxie::IDStatus::restoreFailed))))
                    probe->SetProperties(fields);
                fields->release();
            }
        }
        delete flow;
        return result;
    }
    uint32_t slot=0, waveMethod=0;
    if (topaz::dma::Wave::select(selector,slot,waveMethod)) {
        static_assert(PXIeWaveScalars==PXIeLinkScalars);
        if (args->scalarOutputCount!=PXIeWaveScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto performWave=[&](auto &waves)->kern_return_t {
            auto &s=waves[slot];
            auto &r=s.bus;
            if (waveMethod!=PXIeWaveStart) {
                if (!r.finished) return kIOReturnNotReady;
                if (waveMethod==PXIeWaveQuery) s.meta(args->scalarOutput);
                else if (waveMethod==PXIeWaveDetails) s.details(args->scalarOutput);
                else if (!s.block(waveMethod,args->scalarOutput)) return kIOReturnNotReady;
                return kIOReturnSuccess;
            }
            namespace link=topaz::dma::link;
            auto pci=state->pci;
            if (!pci || !state->verified || !state->loadedHere || !state->compatible || !state->started ||
                !state->aligned || !state->pattern.matchesPattern() || state->checked<2 ||
                state->previews.next!=1 || state->response.attempted || state->quarantine ||
                !state->stamp.ok() || !state->link.ok()) return kIOReturnNotReady;
            uint32_t positions[PXIeRecordSegments]{};
            if (crossWave) {
                uint32_t rounds=0;
                if (shotIndex || state->stream || state->recordings.attempted || state->listen.attempted ||
                    state->active[0].control.attempted || state->checked<2 || state->checked>3 ||
                    !topaz::record::beforeStream(state->shots,rounds) || rounds || !state->link.wide ||
                    !link::acceptable(state->mapping) ||
                    !topaz::cross::waveformPositions(state->cross,state->crossEvents,
                                                    state->attachment.isA(),positions))
                    return kIOReturnNotReady;
            } else if (state->cross.attempted || !shot.record.ok() ||
                       (PXIeRecordWaitReference && (!shot.record.pairedReference() || !shot.record.progressing())) ||
                       !shot.events.waveformReady(positions)) return kIOReturnNotReady;
            if (r.attempted) return kIOReturnBusy;
            for (unsigned i=0;i<slot;++i)
                if (waves[i].slot!=i || waves[i].seek!=positions[i] || !waves[i].ok() || !waves[i].qualified()) return kIOReturnNotReady;
            s.slot=slot;
            s.seek=positions[slot];
            s.resuming=shotIndex!=0;
            auto result=runInput(s);
            if (result!=kIOReturnSuccess) return result;
            if (crossWave && !s.qualified()) state->verified=state->compatible=false;
            auto fields=OSDictionary::withCapacity(16);
            if (fields) {
                if (shotField(fields,slot ? "PXIeSecondWaveFailure" : "PXIeWaveFailure",uint32_t(r.fault)) &&
                    shotField(fields,slot ? "PXIeSecondWaveReady" : "PXIeWaveReady",s.ok()) && shotField(fields,slot ? "PXIeSecondWaveFlags" : "PXIeWaveFlags",s.flags) &&
                    shotField(fields,slot ? "PXIeSecondWaveRestored" : "PXIeWaveRestored",(r.flags&link::restored)!=0) &&
                    shotField(fields,slot ? "PXIeSecondWaveDMA" : "PXIeWaveDMA",r.flags) && shotField(fields,slot ? "PXIeSecondWaveStopped" : "PXIeWaveStopped",r.finalMask) &&
                    shotField(fields,slot ? "PXIeSecondWavePrepared" : "PXIeWavePrepared",r.prepared) && shotField(fields,slot ? "PXIeSecondWaveCompleted" : "PXIeWaveCompleted",r.completed) &&
                    shotField(fields,slot ? "PXIeSecondWaveReads" : "PXIeWaveReads",r.reads) && shotField(fields,slot ? "PXIeSecondWaveWrites" : "PXIeWaveWrites",r.writes) &&
                    shotField(fields,slot ? "PXIeSecondWaveBytes" : "PXIeWaveBytes",r.count<=topaz::dma::Wave::limit ? r.count : 0) &&
                    shotField(fields,slot ? "PXIeSecondWaveEvidence" : "PXIeWaveEvidence",r.evidence) && shotField(fields,slot ? "PXIeSecondWaveChanged" : "PXIeWaveChanged",s.changed) &&
                    shotField(fields,slot ? "PXIeSecondWaveRoute" : "PXIeWaveRoute",s.route.verified()) &&
                    ((r.flags&link::restored) || put(fields,"PXIeIDStatus",uint32_t(pxie::IDStatus::restoreFailed))))
                    probe->SetProperties(fields);
                fields->release();
            }
            return kIOReturnSuccess;
        };
        return crossWave ? performWave(state->crossWave) : performWave(shot.wave);
    }
    if (selector==PXIeTimedStart || selector==PXIeRecordQuery || selector==PXIeRecordTrace || selector==PXIeRecordProgress) {
        if (args->scalarOutputCount!=PXIeRecordScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &r=shot.record;
        if (selector!=PXIeTimedStart) {
            if (!r.finished) return kIOReturnNotReady;
            if (selector==PXIeRecordQuery) r.meta(args->scalarOutput);
            else if (selector==PXIeRecordProgress) r.snapshot(args->scalarOutput);
            else r.trace(args->scalarOutput);
            return kIOReturnSuccess;
        }
        namespace rec=topaz::record;
        namespace link=topaz::dma::link;
        auto pci=state->pci;
        if (!pci || !state->verified || !state->loadedHere || !state->compatible || !state->started ||
            !state->aligned || !state->pattern.matchesPattern() || state->checked<2 ||
            state->previews.next!=1 || state->response.attempted || state->quarantine ||
            !link::acceptable(state->mapping) || !state->link.wide || !state->stamp.ok() ||
            !state->link.ok() || state->listen.attempted || state->cross.attempted || state->stream || state->recordings.attempted || state->active[0].control.attempted || shot.wave[0].bus.attempted) return kIOReturnNotReady;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale)!=KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        const auto last=shotIndex ? state->shots[shotIndex-1].completion() : 0;
        if (shotIndex && !last) return kIOReturnNotReady;
        auto &events=shot.events;
        if (r.attempted || events.bus.attempted || !r.begin() || !events.begin()) return kIOReturnBusy;
        auto backend=new topaz::dma::MapBackend(pci,&state->online);
        const auto status=backend ? pci->Open(probe) : kIOReturnNoMemory;
        if (status!=kIOReturnSuccess) {
            r.code=events.bus.code=uint32_t(status);
            r.finished=events.bus.finished=true;
            r.fail(rec::Error::context);
            events.bus.fail(link::Fault::context);
        } else {
            const bool valid=validTarget(pci,port.bar,state);
            rec::TimedRecord<IOPCIDevice,Port> flow(pci,port.bar,port,r,&state->online);
            flow.bus=events.bus;
            flow.previousReference=last;
            flow.deferred=deferred;
            link::Test test(pci,port.bar,port,*backend,flow.bus,&flow);
            test.run(valid);
            flow.finishRecord();
            events=flow;
            pci->Close(probe);
        }
        if (events.bus.flags&link::retained) state->quarantine=backend;
        else delete backend;
        if (!r.ok() || !events.recordReady()) state->verified=state->compatible=false;
        publishEvents();
        r.meta(args->scalarOutput);
        auto fields=OSDictionary::withCapacity(22);
        if (fields) {
            // Unavailable 64-bit counters otherwise appear as signed -1
            // in Swift's Int-valued registry snapshot. Meta retains full width.
            auto count=[](uint64_t v) { return v==UINT64_MAX ? uint64_t(UINT32_MAX) : v; };
            if (shotField(fields,"PXIeRecordProgressCount",r.observations) && shotField(fields,"PXIeRecordInitialBytes",count(r.initialRaw)) &&
                shotField(fields,"PXIeRecordInitialCount",count(r.initialRecords)) &&
                shotField(fields,"PXIeRecordStatus",r.status) && shotField(fields,"PXIeRecordSources",r.sources) && shotField(fields,"PXIeRecordPulses",r.emitted) &&
                shotField(fields,"PXIeRecordIdlePolls",r.idlePolls) && shotField(fields,"PXIeRecordFailure",uint32_t(r.error)) &&
                shotField(fields,"PXIeRecordReady",r.ok()) && shotField(fields,"PXIeRecordFlags",r.flags) &&
                shotField(fields,"PXIeRecordRestored",(r.flags&rec::restored)!=0) &&
                shotField(fields,"PXIeRecordState",r.state) && shotField(fields,"PXIeRecordIdle",r.finalState) &&
                shotField(fields,"PXIeRecordReads",r.reads) && shotField(fields,"PXIeRecordWrites",r.writes) &&
                shotField(fields,"PXIeRecordPolls",r.polls) && shotField(fields,"PXIeRecordStopped",r.afterMask) &&
                shotField(fields,"PXIeRecordBytes",count(r.raw)) && shotField(fields,"PXIeRecordCount",count(r.records)) &&
                shotField(fields,"PXIeRecordAfterBytes",count(r.afterRaw)) && shotField(fields,"PXIeRecordAfterCount",count(r.afterRecords)) &&
                ((r.flags&rec::restored) || put(fields,"PXIeIDStatus",uint32_t(pxie::IDStatus::restoreFailed))))
                probe->SetProperties(fields);
            fields->release();
        }
        return kIOReturnSuccess;
    }
    if ((selector>=PXIeStampStart && selector<=PXIeStampDetails) || selector==PXIeStampTrace) {
        static_assert(PXIeStampScalars==PXIeLinkScalars);
        if (args->scalarOutputCount!=PXIeStampScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &s=state->stamp;
        auto &r=s.bus;
        if (selector!=PXIeStampStart) {
            if (!r.finished) return kIOReturnNotReady;
            if (selector==PXIeStampQuery) s.meta(args->scalarOutput);
            else if (selector==PXIeStampTrace) s.trace(args->scalarOutput);
            else s.details(args->scalarOutput);
            return kIOReturnSuccess;
        }
        namespace link=topaz::dma::link;
        auto pci=state->pci;
        if (!pci || !state->verified || !state->loadedHere || !state->compatible || !state->started ||
            !state->aligned || !state->pattern.matchesPattern() || state->checked<2 ||
            state->previews.next!=1 || state->response.attempted || state->quarantine ||
            !link::acceptable(state->mapping) || !state->link.wide || !state->link.ok())
            return kIOReturnNotReady;
        auto result=runInput(s);
        if (result!=kIOReturnSuccess) return result;
        auto fields=OSDictionary::withCapacity(14);
        if (fields) {
            if (put(fields,"PXIeStampFailure",uint32_t(r.fault)) &&
                put(fields,"PXIeStampReady",s.ok()) && put(fields,"PXIeStampFlags",s.flags) &&
                put(fields,"PXIeStampRestored",(r.flags&link::restored)!=0) &&
                put(fields,"PXIeStampDMA",r.flags) && put(fields,"PXIeStampStopped",r.finalMask) &&
                put(fields,"PXIeStampPrepared",r.prepared) && put(fields,"PXIeStampCompleted",r.completed) &&
                put(fields,"PXIeStampReads",r.reads) && put(fields,"PXIeStampWrites",r.writes) &&
                put(fields,"PXIeStampBytes",r.count<=topaz::dma::Stamp::limit ? r.count : 0) &&
                put(fields,"PXIeStampEvidence",r.evidence) &&
                put(fields,"PXIeStampRoute",s.route.verified()) &&
                ((r.flags&link::restored) || put(fields,"PXIeIDStatus",uint32_t(pxie::IDStatus::restoreFailed))))
                probe->SetProperties(fields);
            fields->release();
        }
        return kIOReturnSuccess;
    }
#endif
#ifdef PXIE_DMA_LINK
    if (selector == PXIeLinkStart || selector == PXIeLinkQuery) {
        if (args->scalarOutputCount != PXIeLinkScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &r = state->link;
        if (selector == PXIeLinkQuery) {
            if (!r.finished) return kIOReturnNotReady;
            r.meta(args->scalarOutput);
            return kIOReturnSuccess;
        }
        namespace link = topaz::dma::link;
        auto pci = state->pci;
        if (!pci || !state->verified || !state->loadedHere || !state->compatible || !state->started ||
            !state->aligned || !state->pattern.matchesPattern() || state->checked < 2 ||
            state->previews.next != 1 || state->response.attempted || state->quarantine ||
            !link::acceptable(state->mapping)) return kIOReturnNotReady;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale) != KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        if (!r.begin()) return kIOReturnBusy;
#ifdef PXIE_DMA_WIDE
        r.wide = true;
#endif
        auto backend = new topaz::dma::MapBackend(pci,&state->online);
        const auto status = backend ? pci->Open(probe) : kIOReturnNoMemory;
        if (status != kIOReturnSuccess) {
            r.code = uint32_t(status);
            r.finished = true;
            r.fail(link::Fault::context);
        } else {
            const bool valid = validTarget(pci,port.bar,state);
            link::Test test(pci,port.bar,port,*backend,r);
            test.run(valid);
            pci->Close(probe);
        }
        if (r.flags&link::retained) state->quarantine = backend;
        else delete backend;
        if (!r.ok()) state->verified = state->compatible = false;
        r.meta(args->scalarOutput);
        auto fields = OSDictionary::withCapacity(11);
        if (fields) {
            if (put(fields,"PXIeLinkFailure",uint32_t(r.fault)) &&
                put(fields,"PXIeLinkReady",r.ok()) && put(fields,"PXIeLinkFlags",r.flags) &&
                put(fields,"PXIeLinkRestored",(r.flags&link::restored)!=0) &&
                put(fields,"PXIeLinkPrepared",r.prepared) && put(fields,"PXIeLinkCompleted",r.completed) &&
                put(fields,"PXIeLinkStopped",r.finalMask) && put(fields,"PXIeLinkEvidence",r.evidence) &&
                put(fields,"PXIeLinkReads",r.reads) && put(fields,"PXIeLinkWrites",r.writes) &&
                ((r.flags&link::restored) || put(fields,"PXIeIDStatus",uint32_t(pxie::IDStatus::restoreFailed))))
                probe->SetProperties(fields);
            fields->release();
        }
        return kIOReturnSuccess;
    }
#endif
#ifdef PXIE_DMA_MAP
    if (selector == PXIeMapStart || selector == PXIeMapQuery) {
        if (args->scalarOutputCount != PXIeMapScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        auto &r = state->mapping;
        if (selector == PXIeMapQuery) {
            if (!r.finished) return kIOReturnNotReady;
            r.meta(args->scalarOutput);
            return kIOReturnSuccess;
        }
        auto pci = state->pci;
        if (!pci || !state->verified || !state->loadedHere || !state->compatible ||
            !state->started || !state->aligned || !state->pattern.matchesPattern() ||
            state->checked < 2 || state->previews.next != 1 ||
            (state->response.attempted && !state->response.ok())) return kIOReturnNotReady;
        Port port{pci,0,{}};
        if (mach_timebase_info(&port.scale) != KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
            return kIOReturnNotReady;
        if (!r.begin()) return kIOReturnBusy;
        auto status = pci->Open(probe);
        if (status != kIOReturnSuccess) {
            state->compatible = false;
            r.code = uint32_t(status);
            r.finished = true;
        } else {
            const bool valid = validTarget(pci,port.bar,state) &&
                               __atomic_load_n(&state->online,__ATOMIC_ACQUIRE);
            {
                topaz::dma::MapBackend backend(pci);
                topaz::dma::survey(pci,port.bar,port,backend,r,valid);
            }
            pci->Close(probe);
        }
        if (!r.ok()) state->compatible = false;
        if (!r.restored) state->verified = false;
        r.meta(args->scalarOutput);
        auto fields = OSDictionary::withCapacity(9);
        if (fields) {
            if (put(fields,"PXIeMapFailure",uint32_t(r.error)) &&
                put(fields,"PXIeMapRestored",r.restored) && put(fields,"PXIeMapReady",r.ok()) &&
                put(fields,"PXIeMapPrepared",r.prepared) && put(fields,"PXIeMapCompleted",r.completed) &&
                put(fields,"PXIeMapActive",r.active) && put(fields,"PXIeMapStopped",r.stopped) &&
                put(fields,"PXIeMapReads",r.reads) &&
                (r.restored || put(fields,"PXIeIDStatus",uint32_t(pxie::IDStatus::restoreFailed))))
                probe->SetProperties(fields);
            fields->release();
        }
        return kIOReturnSuccess;
    }
#endif
    const bool check = selector == PXIeTopazRecheck;
#ifdef PXIE_SURVEY
    const bool survey = selector == PXIeTopazSurvey;
#else
    constexpr bool survey = false;
#endif
#ifdef PXIE_TOMIC
    const bool align = selector == PXIeTomicAlign;
    const bool board = selector == PXIeTomicStart || align;
#else
    constexpr bool board = false;
#endif
#ifdef PXIE_FIFO
    if (selector >= PXIePatternMeta && selector < PXIePreviewCapture) {
        if (args->scalarOutputCount != PXIeFifoScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        const bool normal = selector >= PXIePreviewMeta;
        const auto &record = normal ? state->previews.current : state->pattern;
        if (!record.attempted) return kIOReturnNotReady;
        const uint32_t part = uint32_t(selector) - (normal ? PXIePreviewMeta : PXIePatternMeta);
        if (!part) record.meta(args->scalarOutput);
        else if (!record.block(part-1, args->scalarOutput, sequenced ? args->scalarInput[2] : 0))
            return kIOReturnNotReady;
        return kIOReturnSuccess;
    }
    const bool preview = selector == PXIePreviewCapture;
#else
    constexpr bool preview = false;
#endif
#ifdef PXIE_RESPONSE
    if (selector >= PXIeResponseQuery && selector <= PXIeResponseLast) {
        if (args->scalarOutputCount != PXIeResponseScalars) return kIOReturnBadArgument;
        MethodLock lock(state,selector);
        if (!lock.flag) return kIOReturnBusy;
        const auto &response = state->response;
        if (!response.attempted) return kIOReturnNotReady;
        auto out = args->scalarOutput;
        if (selector == PXIeResponseQuery) {
            response.meta(out);
            return kIOReturnSuccess;
        }
        const auto seq = args->scalarInput[2];
        const auto record = response.get(seq);
        if (!record || record->sequence != seq || !record->diagnostic) return kIOReturnNotReady;
        if (selector == PXIeResponseMeta) record->meta(out);
        else if (!record->block(uint32_t(selector) - PXIeResponseFirst,out,seq)) return kIOReturnNotReady;
        return kIOReturnSuccess;
    }
    const bool response = selector == PXIeResponseStart;
#else
    constexpr bool response = false;
#endif
    if (response ? args->scalarOutputCount != PXIeResponseScalars :
        preview ? args->scalarOutputCount != PXIeFifoScalars :
        board ? args->scalarOutputCount != PXIeTomicCount :
        survey ? args->scalarOutputCount != PXIeSurveyCount :
        check ? args->scalarOutputCount != PXIeCheckCount :
        (selector != PXIeTopazConfigure || args->scalarOutputCount != PXIeTopazCount))
        return kIOReturnBadArgument;
    auto pci = state->pci;
    if (!pci) return kIOReturnNotReady;
    MethodLock lock(state,selector);
    if (!lock.flag) return kIOReturnBusy;
#ifdef PXIE_DMA_LINK
    if (state->quarantine || (state->link.attempted && (!state->link.ok() || !check)))
        return kIOReturnNotReady;
#endif
    if ((check || survey || board || preview || response) && !state->verified) return kIOReturnNotReady;

    Port port{pci, 0, {}};
    if (mach_timebase_info(&port.scale) != KERN_SUCCESS || !port.scale.numer || !port.scale.denom)
        return kIOReturnNotReady;
#ifdef PXIE_SURVEY
    if (survey) {
        if (state->surveyed) return kIOReturnBusy;
        state->surveyed = true;
    }
#endif
#ifdef PXIE_TOMIC
    if (board) {
        // A warm FPGA adopted on bind is read-only. Startup also needs
        // this binding's successful transfer, inventory and status recheck.
        if (!state->loadedHere || !state->compatible || !state->checked ||
            (align && !state->started)) return kIOReturnNotReady;
        bool &consumed = align ? state->alignConsumed : state->startupConsumed;
        if (consumed) return kIOReturnBusy;
        consumed = true;
    }
#endif
#ifdef PXIE_RESPONSE
    if (response || preview) {
        if (!state->loadedHere || !state->compatible || !state->aligned || !state->started ||
            !state->pattern.matchesPattern() || state->checked < 2) return kIOReturnNotReady;
        if (response) {
            if (state->previews.next != 1 || !state->response.begin()) return kIOReturnBusy;
        } else if (!state->response.ok()) return kIOReturnNotReady;
    }
#endif
#ifdef PXIE_FIFO
    if (preview) {
        if (!state->compatible || !state->aligned || !state->pattern.matchesPattern())
            return kIOReturnNotReady;
        if (!state->previews.begin(args->scalarInput[2])) return kIOReturnBusy;
    }
#endif
    if (!check && !survey && !board && !preview && !response && __atomic_exchange_n(&state->used, 1u, __ATOMIC_ACQ_REL))
        return kIOReturnBusy;
    const uint64_t startUS = port.nowUS();
    auto status = pci->Open(probe);
    if (status != kIOReturnSuccess) return status;
    auto out = args->scalarOutput;
    const bool valid = validTarget(pci, port.bar, state) &&
                       __atomic_load_n(&state->online, __ATOMIC_ACQUIRE);
#ifdef PXIE_RESPONSE
    if (response) {
        auto &r = state->response;
        topaz::response::measure(pci,port.bar,port,r,valid);
        pci->Close(probe);
        if (!r.ok()) state->compatible = false;
        if (!r.restored) state->verified = false;
        r.meta(out);
        publishResponse(probe,r);
        return kIOReturnSuccess;
    }
#endif
#ifdef PXIE_FIFO
    if (preview) {
        if (!valid) {
            pci->Close(probe);
            return kIOReturnNoDevice;
        }
        auto &r = state->previews.current;
        topaz::fifo::sample(pci,port.bar,port,r,topaz::fifo::Source::normal,true);
        pci->Close(probe);
        state->previews.finish();
        if (!r.pciRestored) state->verified = false;
        r.meta(out);
        publishFifo(probe,r);
        return kIOReturnSuccess;
    }
#endif
#ifdef PXIE_TOMIC
    if (board) {
        if (!valid) {
            pci->Close(probe);
            return kIOReturnNoDevice;
        }
        using namespace topaz::tomic;
        const auto step = align ? Step::align : Step::start;
        topaz::fifo::Record *pattern = nullptr;
#ifdef PXIE_FIFO
        if (align) pattern = &state->pattern;
#endif
        const auto r = perform(pci, port.bar, port, state->compatible, step, pattern);
        pci->Close(probe);
        if (!align) state->started = r.succeeded();
        if (!r.restored || !(align ? r.aligned() : r.succeeded())) state->compatible = false;
        if (!r.restored) state->verified = false;
        r.encode(step, out);
        publishTomic(probe, step, r);
#ifdef PXIE_FIFO
        if (align) {
            state->aligned = r.aligned();
            if (state->pattern.attempted) publishFifo(probe,state->pattern);
        }
#endif
        return kIOReturnSuccess;
    }
#endif
#ifdef PXIE_SURVEY
    if (survey) {
        if (!valid) {
            pci->Close(probe);
            return kIOReturnNoDevice;
        }
        const auto r = topaz::inventory::survey(pci, port.bar, port);
        pci->Close(probe);
        if (!r.restoredPCI || !r.restoredSPI) state->verified = false;
#ifdef PXIE_TOMIC
        state->compatible = state->loadedHere && topaz::tomic::matches(r);
#ifdef PXIE_DMA_STAMP
        state->calibrationBase=topaz::calibration::baseOf(r);
#endif
#endif
        r.encode(out);
        publishSurvey(probe, r);
        return kIOReturnSuccess;
    }
#endif
    if (check) {
        if (!valid) {
            pci->Close(probe);
            return kIOReturnNoDevice;
        }
        const auto result = topaz::recheck(pci, port.bar);
        pci->Close(probe);
        if (!result.restored) state->verified = false;
#ifdef PXIE_TOMIC
        if (result.verdict != pxie::FPGAProbe::matched) {
            state->compatible = false;
            state->loadedHere = false;
        }
#endif
        out[PXIeCheckVerdict] = uint32_t(result.verdict);
        out[PXIeCheckStatus] = result.status;
        out[PXIeCheckSignature] = result.signature;
        out[PXIeCheckRestored] = result.restored;
        out[PXIeCheckSequence] = ++state->checked;
        publishCheck(probe, result, state->checked);
        return kIOReturnSuccess;
    }
    topaz::Report r{};
    if (valid) {
        r = topaz::configure(pci, port.bar, port, imageStart, uintptr_t(imageEnd) - uintptr_t(imageStart));
    } else {
        r.failure = topaz::Failure::wrongCard;
    }
    pci->Close(probe);
    state->verified = r.ok();
#ifdef PXIE_TOMIC
    state->loadedHere = r.ok() && r.status == 0x20 && r.finalStatus == 0x20 &&
                        r.info14 == 0 && r.info18 == 0;
#endif
    out[PXIeTopazElapsedUS] = port.nowUS() - startUS;
    out[PXIeTopazStage] = uint32_t(r.stage);
    out[PXIeTopazFailure] = uint32_t(r.failure);
    out[PXIeTopazWords] = r.words;
    out[PXIeTopazDrains] = r.drains;
    out[PXIeTopazCommand] = r.command;
    out[PXIeTopazBefore] = r.before;
    out[PXIeTopazAfter] = r.after;
    out[PXIeTopazStatus] = r.status;
    out[PXIeTopazOhio] = r.signature;
    out[PXIeTopazInfo14] = r.info14;
    out[PXIeTopazInfo18] = r.info18;
    out[PXIeTopazRestored] = r.restored;
    out[PXIeTopazFinalStatus] = r.finalStatus;
    publish(probe, r);
    return kIOReturnSuccess; // transport completed, host must check the report
}
