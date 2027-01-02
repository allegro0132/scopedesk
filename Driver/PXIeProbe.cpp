#include <DriverKit/IOLib.h>
#include <DriverKit/IOUserServer.h>
#include <DriverKit/OSDictionary.h>
#include <DriverKit/OSNumber.h>
#include <PCIDriverKit/IOPCIDevice.h>
#include <PCIDriverKit/IOPCIFamilyDefinitions.h>
#include "PXIeProbe.h"
#include "InterfaceID.hpp"
#ifdef PXIE_TOPAZ_CLIENT
#include "ProbeState.hpp"
#include "Topaz/TopazLoader.hpp"
#if defined(PXIE_DMA_STAMP)
constexpr unsigned version = 309;
#elif defined(PXIE_DMA_WIDE)
constexpr unsigned version = 17;
#elif defined(PXIE_DMA_LINK)
constexpr unsigned version = 16;
#elif defined(PXIE_DMA_MAP)
constexpr unsigned version = 15;
#elif defined(PXIE_RESPONSE)
constexpr unsigned version = 14;
#elif defined(PXIE_FIFO)
constexpr unsigned version = 13;
#elif defined(PXIE_TOMIC)
constexpr unsigned version = 11;
#elif defined(PXIE_SURVEY)
constexpr unsigned version = 9;
#else
constexpr unsigned version = 7;
#endif

bool PXIeProbe::init()
{
    if (!super::init()) return false;
    ivars = new PXIeProbe_IVars{};
    return ivars != nullptr;
}

void PXIeProbe::free()
{
    if (ivars) {
#ifdef PXIE_DMA_STAMP
        delete ivars->tick;
        delete ivars->launch;
        delete ivars->comparator;
        delete ivars->jointGate;
        delete ivars->sense;
        delete ivars->edge;
        delete ivars->edgeRecords;
        delete ivars->analog;
        delete ivars->trim;
        delete ivars->calibration;
        delete ivars->stream;
#endif
        if (ivars->pci) ivars->pci->release();
        delete ivars;
    }
    super::free();
}

kern_return_t IMPL(PXIeProbe, Stop)
{
    __atomic_store_n(&ivars->online, 0u, __ATOMIC_RELEASE);
    return Stop(provider, SUPERDISPATCH);
}
#else
constexpr unsigned version = 4;
#endif

#ifdef PXIE_PIN_CHASSIS
#include <DriverKit/OSData.h>
#include "Topaz/TopazDevice.hpp"
#include "TopazChassis.h"
#ifndef PXIE_FLEET
static_assert(PXIE_PIN_A == PXIE_ENTRY_A && PXIE_PIN_B == PXIE_ENTRY_B);
#ifdef PXIE_TOPAZ_CLIENT
static_assert(PXIE_PIN_BDF_A == PXIE_BDF_A && PXIE_PIN_BDF_B == PXIE_BDF_B);
static_assert(PXIE_ALLOW_A && PXIE_ALLOW_B);
#else
constexpr topaz::Pair devices{{PXIE_ENTRY_A, PXIE_PIN_BDF_A, true},
                               {PXIE_ENTRY_B, PXIE_PIN_BDF_B, true}};
#endif

#endif
// No tunnel identifier is published. Never fall back to a PCI entry ID
// alone in a chassis-bound build, even on the boot that built the driver.
static bool sameChassis(IOPCIDevice *pci)
{
    OSContainer *property = nullptr;
    auto status = pci->SearchProperty("Tunnel Endpoint GUID", "IOService",
                                      kIOServiceSearchPropertyParents, &property);
    auto data = property ? OSDynamicCast(OSData, property) : nullptr;
    const bool same = status == kIOReturnSuccess && data &&
                      data->isEqualTo(pxieChassisGUID, sizeof(pxieChassisGUID));
    if (property) property->release();
    return same;
}
#endif

bool put(OSDictionary *dict, const char *key, uint64_t value)
{
    auto number = OSNumber::withNumber(value, 64);
    if (!number) return false;
    bool ok = dict->setObject(key, number);
    number->release();
    return ok;
}

kern_return_t IMPL(PXIeProbe, Start)
{
    auto pci = OSDynamicCast(IOPCIDevice, provider);
    if (!pci) return kIOReturnUnsupported;
    auto status = Start(provider, SUPERDISPATCH);
    if (status != kIOReturnSuccess) return status;

    uint32_t id = ~0u, classRev = ~0u, subsystem = ~0u;
    uint8_t bus = 0, device = 0, function = 0, index = 0, type = 0;
    uint64_t size = 0, pcie = 0;
    uint16_t command = 0xffff, link = 0xffff, control = 0xffff;
    pxie::InterfaceID identity{};
#if defined(PXIE_PIN_CHASSIS) || defined(PXIE_TOPAZ_CLIENT)
    topaz::Attachment attachment{};
#endif
    status = pci->Open(this);
    if (status == kIOReturnSuccess) {
        pci->ConfigurationRead32(kIOPCIConfigurationOffsetVendorID, &id);
        pci->ConfigurationRead32(kIOPCIConfigurationOffsetRevisionID, &classRev);
        pci->ConfigurationRead32(kIOPCIConfigurationOffsetSubSystemVendorID, &subsystem);
        if (id != 0xc4c41093u || (subsystem != 0x76d01093u && subsystem != 0x76d11093u) ||
            (classRev >> 8) != 0x118000) {
            status = kIOReturnNoDevice;
        } else {
            status = pci->GetBusDeviceFunction(&bus, &device, &function);
            if (status == kIOReturnSuccess)
                status = pci->GetBARInfo(kPCIMemoryRangeBAR0, &index, &size, &type);
            if (status == kIOReturnSuccess && (size != 0x40000 || type == kPCIBARTypeIO))
                status = kIOReturnNotReady;
            if (status == kIOReturnSuccess)
                status = pci->FindPCICapability(kIOPCICapabilityIDPCIExpress, 0, &pcie);
            if (status == kIOReturnSuccess && (pcie < 0x40 || pcie > 0xec || (pcie & 3)))
                status = kIOReturnNotReady;
            if (status == kIOReturnSuccess) {
                // PCI Express capability, not a device-specific BAR offset.
                pci->ConfigurationRead16(kIOPCIConfigurationOffsetCommand, &command);
                pci->ConfigurationRead16(pcie + 0x08, &control);
                pci->ConfigurationRead16(pcie + 0x12, &link);
                if (command == 0xffff || control == 0xffff || link == 0xffff ||
                    !(link & 0xf) || !(link & 0x3f0))
                    status = kIOReturnNotReady;
            }
#if defined(PXIE_ENTRY_A) || defined(PXIE_FLEET)
            identity.status = pxie::IDStatus::ineligible;
            uint64_t entry = 0;
            if (status == kIOReturnSuccess && subsystem == pxie::twoChannel &&
                (classRev & 255) == 0 && type == kPCIBARTypeM32 &&
                (link & 0xbff) == 0x41 && pci->GetRegistryEntryID(&entry) == kIOReturnSuccess &&
                entry != 0) {
#if defined(PXIE_PIN_CHASSIS) || defined(PXIE_TOPAZ_CLIENT)
                const auto bdf = (uint32_t(bus) << 8) | (uint32_t(device) << 3) | function;
#endif
#ifdef PXIE_PIN_CHASSIS
                attachment = topaz::attach(devices, entry, bdf, topaz::Policy::chassis, sameChassis(pci));
                if (attachment.matches(devices, entry, bdf)) {
#else
                // Exact-ID single-card builds still identify both cards for
                // the host's topology checks but authorize only the selected one.
                if (entry == PXIE_ENTRY_A || entry == PXIE_ENTRY_B) {
#ifdef PXIE_TOPAZ_CLIENT
                attachment = topaz::attach(devices, entry, bdf, topaz::Policy::exact, false);
#endif
#endif
#ifdef PXIE_CHECK_FPGA
                identity = pxie::identify<true>(pci, index, command);
#ifdef PXIE_TOPAZ_CLIENT
                bool eligible = topaz::cold(identity);
#ifdef PXIE_SURVEY
                // A previously configured card may only be inspected. Mark its
                // loader unavailable before publishing the service, even if it
                // subsequently loses power without a fresh PCI enumeration.
                if (identity.status == pxie::IDStatus::matched &&
                    identity.fpga == pxie::FPGAProbe::matched) {
                    eligible = true;
                    ivars->used = 1;
                    ivars->verified = true;
                }
#endif
                if (attachment.matches(devices, entry, bdf) && command == 0 && eligible) {
                    pci->retain();
                    ivars->pci = pci;
                    ivars->attachment = attachment;
                    __atomic_store_n(&ivars->online, 1u, __ATOMIC_RELEASE);
                }
#endif
#else
                identity = pxie::identify(pci, index, command);
#endif
                }
            }
#endif
        }
        pci->Close(this);
    }
    // Do not expose addresses or map any BAR into client tasks.
    if (status == kIOReturnSuccess) {
        auto props = OSDictionary::withCapacity(20);
        if (!props || !put(props, "PXIeBDF", (uint64_t(bus) << 8) | (uint64_t(device) << 3) | function) ||
            !put(props, "PXIeBAR0Bytes", size) ||
            !put(props, "PXIeBAR0Type", type) ||
            !put(props, "PXIeSubsystem", subsystem) ||
            !put(props, "PXIeLinkStatus", link) ||
            !put(props, "PXIeDeviceControl", control) ||
            !put(props, "PXIePCICommand", command) ||
            !put(props, "PXIeIDStatus", uint32_t(identity.status)) ||
            !put(props, "PXIeChipSignature", identity.signature) ||
            !put(props, "PXIeChipSubsystem", identity.subsystem) ||
            !put(props, "PXIeCoreDescriptor", identity.core) ||
            !put(props, "PXIeIOPortDescriptor", identity.ioPort) ||
            !put(props, "PXIeDMABase", identity.dmaBase) ||
            !put(props, "PXIeFPGAProbe", uint32_t(identity.fpga)) ||
            !put(props, "PXIeConfigStatus", identity.configStatus) ||
            !put(props, "PXIeFPGASignature", identity.fpgaSignature) ||
#if defined(PXIE_IPAD) && !defined(PXIE_TOPAZ_CLIENT)
            !put(props, "PXIeiPadSurvey", 1) ||
#endif
#ifdef PXIE_FLEET
            !put(props, "PXIeFleetProtocol", attachment.entry ? 1 : 0) ||
            !put(props, "PXIePassiveTriggerProtocol", attachment.entry ? 1 : 0) ||
            !put(props, "PXIePassiveBusProtocol", attachment.entry && devices.count>1 && PXIeSharedClock ? PXIePassiveBusProtocol : 0) ||
            !put(props, "PXIeMultiRecordDepthProtocol", attachment.entry ? PXIeRecordRingDepthProtocol : 0) ||
            !put(props, "PXIeMultiRecordGroupProtocol", attachment.entry ? PXIeRecordGroupProtocol : 0) ||
            !put(props, "PXIeFreePositionProtocol", attachment.entry ? PXIeFreePositionProtocol : 0) ||
            !put(props, "PXIePassiveRateProtocol", attachment.entry ? 1 : 0) ||
            !put(props, "PXIeExtendedTriggerRateProtocol", attachment.entry ? 1 : 0) ||
            !put(props, "PXIePreparedRateProtocol", attachment.entry ? 1 : 0) ||
            !put(props, "PXIePassivePFIProtocol", attachment.entry ? 1 : 0) ||
            !put(props, "PXIePassivePFIAfterRef", attachment.entry ? 1 : 0) ||
            !put(props, "PXIeOneChannelProtocol", attachment.entry ? PXIeLiveOneProtocol : 0) ||
            !put(props, "PXIeOneStepProtocol", attachment.entry ? PXIeOneStepProtocol : 0) ||
            !put(props, "PXIeQuadReferenceProtocol", attachment.entry ? PXIeQuadReferenceProtocol : 0) ||
            !put(props, "PXIeRoutedLoadProtocol", attachment.entry ? 1 : 0) ||
            !put(props, "PXIeLiveLoadProtocol", attachment.entry ? 1 : 0) ||
            !put(props, "PXIeRateD27", attachment.entry ? 1 : 0) ||
            !put(props, "PXIeSingleLiveProtocol", attachment.entry ? PXIeSingleLiveProtocol : 0) ||
            !put(props, "PXIeOneRecordProtocol", attachment.entry ? PXIeOneRecordProtocol : 0) ||
            !put(props, "PXIeIdleTemperatureProtocol", attachment.entry ? 1 : 0) ||
            !put(props, "PXIePassiveLiveProtocol", attachment.entry ? 1 : 0) ||
            !put(props, "PXIeLiveRefProtocol", attachment.entry ? PXIeLiveRefVersion : 0) ||
            !put(props, "PXIeLiveRefInFlight", 0) ||
            !put(props, "PXIeMultiRecordProtocol", attachment.entry ? PXIeRecordRingProtocol : 0) ||
            !put(props, "PXIeMultiRecordPolicyProtocol", attachment.entry ? PXIeRecordRingPolicyProtocol : 0) ||
            !put(props, "PXIeMultiRecordMemoryMiB", attachment.entry ? PXIeRecordRingMiB : 0) ||
            !put(props, "PXIeFleetSlots", devices.count) ||
#endif
#ifdef PXIE_PIN_CHASSIS
            !put(props, "PXIeChassisPort", attachment.port) ||
#endif
#ifdef PXIE_DMA_STAMP
            !put(props, "PXIeUpgradeProtocol", 1) ||
#ifdef PXIE_IPAD
            !put(props, "PXIeiPadClientPolicy", 1) ||
#endif
#endif
            !put(props, "PXIeProbeVersion", version) ||
            !put(props, "PXIeChannels", subsystem == 0x76d01093u ? 2 : 4) ||
            !put(props, "PXIeRevision", classRev & 255)) {
            status = kIOReturnNoMemory;
        } else {
            status = SetProperties(props);
        }
        if (props) props->release();
    }
    if (status == kIOReturnSuccess) status = RegisterService();
    if (status != kIOReturnSuccess) {
        IOLog("PXIeProbe: probe failed 0x%x (id %x, sub %x, size %llu, PCIe %llu)\n",
              status, id, subsystem, size, pcie);
        Stop(provider, SUPERDISPATCH);
    }
    return status;
}
