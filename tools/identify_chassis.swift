// Build-time identity check for the optional SD200 chassis binding.
// No user client, mapped memory, USB command or parameter derived from a file.
import Foundation
import IOKit

func refuse(_ reason:String) -> Never {
    FileHandle.standardError.write(Data(("SD200: " + reason + "\n").utf8))
    exit(1)
}
func value(_ entry:io_registry_entry_t, _ key:String) -> Any? {
    IORegistryEntryCreateCFProperty(entry,key as CFString,kCFAllocatorDefault,0)?.takeRetainedValue()
}
func number(_ entry:io_registry_entry_t, _ key:String) -> Int? {
    if let d=value(entry,key) as? Data, d.count==4 {
        return d.reversed().reduce(0) { $0<<8 | Int($1) }
    }
    return (value(entry,key) as? NSNumber)?.intValue
}
func entryID(_ entry:io_registry_entry_t) -> UInt64 {
    var result:UInt64=0
    guard IORegistryEntryGetRegistryEntryID(entry,&result)==KERN_SUCCESS, result>0 else {
        refuse("could not verify PCI identity")
    }
    return result
}
func parent(_ entry:io_registry_entry_t) -> io_registry_entry_t {
    var result:io_registry_entry_t=0
    guard IORegistryEntryGetParentEntry(entry,kIOServicePlane,&result)==KERN_SUCCESS,
          result != 0 else {refuse("missing bridge")}
    return result
}
struct Location {
    let id,root:UInt64
    let bdf:Int
    let guid:Data
}

func inspect(fleet:Bool = false) -> [Int:Location] {
    var found=[Int:Location]()
    var iterator:io_iterator_t=0
    guard IOServiceGetMatchingServices(kIOMainPortDefault,IOServiceMatching("IOPCIDevice"),&iterator)==KERN_SUCCESS
        else {refuse("PCI inventory unavailable")}
    defer {IOObjectRelease(iterator)}
    while case let pci=IOIteratorNext(iterator),pci != 0 {
        defer {IOObjectRelease(pci)}
        guard number(pci,"vendor-id")==0x1093,number(pci,"subsystem-vendor-id")==0x1093,
              number(pci,"IOPCITunnelled")==1,number(pci,"IOPCITunnelRootDeviceModelID")==0x7605,
              number(pci,"IOPCITunnelRootDeviceVendorID")==0x39 else {continue}
        let bridge=parent(pci)
        defer {IOObjectRelease(bridge)}
        let port=parent(bridge)
        defer {IOObjectRelease(port)}
        let root=parent(port)
        defer {IOObjectRelease(root)}
        guard number(port,"vendor-id")==0x10b5,number(port,"device-id")==0x8632,
              number(port,"class-code")==0x060400, let cap=number(port,"IOPCIExpressLinkCapabilities"),
              let guid=IORegistryEntrySearchCFProperty(pci,kIOServicePlane,"Tunnel Endpoint GUID" as CFString,
                kCFAllocatorDefault,IOOptionBits(kIORegistryIterateRecursively|kIORegistryIterateParents)) as? Data,
              guid.count==8,Set(guid).count>1,number(pci,"IOPCIResourced")==1,
              let name=value(pci,"pcidebug") as? String else {refuse("missing endpoint or switch information")}
        let slot=(cap>>24)&255
        let bus=name.split(separator:":",omittingEmptySubsequences:false)
        guard bus.count==3,let n=UInt8(bus[0]),n>0,name=="\(n):0:0",
              found[slot]==nil else {refuse("ambiguous PCI address")}
        if slot != 4 && (fleet || slot == 2 || slot == 3) {
            guard number(pci,"device-id")==0xc4c4,number(pci,"subsystem-id")==0x76d0,
                  number(pci,"class-code")==0x118000,number(pci,"revision-id")==0,
                  let link=number(pci,"IOPCIExpressLinkStatus"), link&0xbff==0x41,
                  let memory=value(pci,"IODeviceMemory") as? [[[String:Any]]],
                  (memory.first?.first?["length"] as? NSNumber)?.intValue==0x40000
                else {refuse("unsupported digitizer or resources")}
        } else if slot == 4 {
            guard number(pci,"device-id")==0x727e,number(pci,"subsystem-id")==0x7605,
                  number(pci,"class-code")==0xff0000 else {refuse("missing PXIe-8379")}
        } else {refuse("extra NI function on the trigger backplane")}
        found[slot]=Location(id:entryID(pci),root:entryID(root),bdf:Int(n)<<8,guid:guid)
    }
    guard IOIteratorIsValid(iterator) != 0,found[4] != nil,found.count>1,(fleet || Set(found.keys)==[2,3,4]),
          Set(found.values.map(\.guid)).count==1,Set(found.values.map(\.root)).count==1,
          Set(found.values.map(\.bdf)).count==found.count,Set(found.values.map(\.id)).count==found.count else {
        refuse("the 8379 and all selected 5160s must share a single switch and a single Thunderbolt endpoint")
    }
    return found
}

func registryID(_ word:String)->UInt64? {
    guard word.hasPrefix("0x"),let n=UInt64(word.dropFirst(2),radix:16),
          word=="0x"+String(n,radix:16) else {return nil}
    return n
}
let args=CommandLine.arguments
if args.count==3 && args[1]=="--fleet" {
    let found=inspect(fleet:true)
    let verified=inspect(fleet:true)
    guard found.keys==verified.keys,let controller=found[4],found.allSatisfy({port,item in
        guard let other=verified[port] else {return false}
        return item.guid==other.guid && item.id==other.id && item.bdf==other.bdf && item.root==other.root
    }) else {refuse("PCI topology changed during the build")}
    let pins=found.keys.sorted().filter {$0 != 4}.map {port -> String in
        let p=found[port]!
        return "{\(p.id)ULL,\(p.bdf)u,\(port)u}"
    }
    let header="""
    #pragma once
    static constexpr unsigned char pxieChassisGUID[8]={\(controller.guid.map(String.init).joined(separator:","))};
    static constexpr topaz::Pin pxieFleetPins[]={\(pins.joined(separator:","))};

    """
    let file=URL(fileURLWithPath:args[2])
    do {
        try Data(header.utf8).write(to:file,options:.withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
    } catch {refuse("could not create private fleet pins")}
    print("Verified PXIe-8379 with \(pins.count) dual-input PXIe-5160 modules")
    exit(0)
}
guard args.count==4, let a=registryID(args[1]),let b=registryID(args[2]),a>0,b>0,a != b
else {refuse("expected two verified PCI identities and a new header path")}
let ports=inspect()
guard let first=ports[2],let second=ports[3],first.id==a,second.id==b else {
    refuse("PCI topology changed during the build")
}
let header="""
#pragma once
#define PXIE_PIN_A \(a)ULL
#define PXIE_PIN_B \(b)ULL
#define PXIE_PIN_BDF_A \(first.bdf)u
#define PXIE_PIN_BDF_B \(second.bdf)u
static constexpr unsigned char pxieChassisGUID[8]={\(first.guid.map(String.init).joined(separator:","))};

"""
let file=URL(fileURLWithPath:args[3])
do {
    try Data(header.utf8).write(to:file,options:.withoutOverwriting)
    try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
} catch {refuse("could not create the private development header")}
print("PXIe-8379 and two dual-input PXIe-5160s verified on ports 4, 2, 3")
