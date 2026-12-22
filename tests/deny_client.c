// No host entitlements. Attempt only the query and isolated CPU pages.
#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "../Shared/Headers/TopazAPI.h"
#include "../Shared/Headers/TriggerBarrier.h"
#include "../Shared/Headers/PreviewFeed.h"
#include "../Shared/Headers/StreamRing.h"

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    char *tail = NULL;
    uint64_t id = strtoull(argv[1], &tail, 0);
    if (!id || *tail) return 2;
    io_service_t device = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id));
    if (!device) return 3;
    io_iterator_t it = 0;
    IOReturn status = IORegistryEntryGetChildIterator(device, kIOServicePlane, &it);
    IOObjectRelease(device);
    if (status != kIOReturnSuccess) return 3;
    int result = 4;
    io_service_t service;
    while ((service = IOIteratorNext(it))) {
        CFTypeRef cls = IORegistryEntryCreateCFProperty(service, CFSTR("IOUserClass"), NULL, 0);
        int match = cls && CFEqual(cls, CFSTR("PXIeProbe"));
        if (cls) CFRelease(cls);
        if (match) {
            io_connect_t client = 0;
            status = IOServiceOpen(service, mach_task_self(), 0, &client);
            printf("Unprivileged open 0x%08x\n", (unsigned)status);
            if (status == kIOReturnSuccess) {
                uint64_t args[] = {PXIeStampAPI, id}, output[3] = {0};
                uint32_t size = 3;
                status = IOConnectCallScalarMethod(client, PXIeTopazQuery, args, 2, output, &size);
                printf("Unprivileged query 0x%08x\n", (unsigned)status);
                const uint32_t types[]={PXIeBarrierMemory,PXIeFeedMemory,PXIeRingMemory,PXIeRingControlMemory,PXIeDepthMemory,PXIeFullMemory};
                for(unsigned i=0;i<sizeof types/sizeof *types;++i) {
                    mach_vm_address_t addr = 0;
                    mach_vm_size_t bytes = 0;
                    IOReturn mapped = IOConnectMapMemory64(client, types[i],
                        mach_task_self(), &addr, &bytes, kIOMapAnywhere | kIOMapReadOnly);
                    if (mapped == kIOReturnSuccess)
                        IOConnectUnmapMemory64(client, types[i], mach_task_self(), addr);
                    if (mapped != kIOReturnNotPermitted && mapped != kIOReturnNotPrivileged) {
                        fprintf(stderr, "Unexpected shared page response 0x%08x\n", (unsigned)mapped);
                        status = kIOReturnError;
                    }
                }
                IOServiceClose(client);
            }
            result = (status == kIOReturnNotPermitted || status == kIOReturnNotPrivileged) ? 0 : 1;
        }
        IOObjectRelease(service);
        if (match) break;
    }
    IOObjectRelease(it);
    return result;
}
