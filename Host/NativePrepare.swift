#if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
import Foundation
import IOKit

/// Restricted to a single, cold pair. No retry, reset, install, or maintenance
/// operation is part of this sequence. A failed step aborts the schedule.
struct NativePrepare:Equatable {
    enum Step:String,CaseIterable {
        case access, load, checkImage, inventory, startup, align, checkPattern, map, link, stamp
        var title:String {
            switch self {
            case .access:return "Access permissions"
            case .load:return "Volatile FPGA configuration"
            case .checkImage:return "Configuration recheck"
            case .inventory:return "Capability table"
            case .startup:return "Backplane reference and clock"
            case .align:return "ADC alignment and internal pattern"
            case .checkPattern:return "Alignment recheck"
            case .map:return "DMA mapping"
            case .link:return "Finite descriptor chain"
            case .stamp:return "Independent timestamps"
            }
        }
    }
    struct Action:Equatable {
        let role:TopazClient
        let step:Step
        var key:String {role.name+"-"+step.rawValue}
    }
    static var actions:[Action] {
        var result=[Action]()
        let both:[TopazClient]=[.a,.b]
        for role in both {result.append(Action(role:role,step:.access))}
        for role in both {
            for op:Step in [.load,.checkImage,.inventory,.startup,.align,.checkPattern] {
                result.append(Action(role:role,step:op))
            }
        }
        for op:Step in [.map,.link,.stamp] {
            for role in both {result.append(Action(role:role,step:op))}
        }
        return result
    }
    static func execute(_ step:(Action)throws->Void) throws {
        for action in actions {try step(action)}
    }
    let ids:[String:String]
    let bindings:[String:UInt64]

    static func selected(_ chassis:Chassis) throws -> Self {
        var ids=[String:String](),bindings=[String:UInt64]()
        for role in TopazClient.allCases {
            let card=try role.target(chassis)
            guard !card.probe.keys.contains(where:{ key in
                ["Recheck","Start","Pattern","Cross","Map","LinkFailure","Stamp","Record","Stream","Listen"]
                    .contains(where:{key.hasPrefix($0)})
            }) else {throw ScopeError("Preparation or capture evidence already exists. Reconfiguration refused")}
            ids[role.name]=TopazClient.id(card)
            bindings[role.name]=try Chassis.driverBinding(card.registryID)
        }
        guard ids.count==2, Set(bindings.values).count==2 else {throw ScopeError("Could not distinguish the two driver bindings")}
        try chassis.verifyTunnelMembers()
        return Self(ids:ids,bindings:bindings)
    }

    #if os(macOS)
    /// Verify the signed host, including its nested, unentitled test program.
    /// The helper has no register selectors. It only tries to open and query.
    static func checkProgram() throws -> URL {
        let app=Bundle.main.bundleURL
        let url=app.appendingPathComponent("Contents/Helpers/PXIeAccessCheck")
        guard Bundle.main.bundleIdentifier=="com.allegro.pxiehost",
              ["/Applications/ScopeDesk.app","/Applications/PXIeHost.app"].contains(app.path),FileManager.default.isExecutableFile(atPath:url.path)
        else {throw ScopeError("Install the signed PXIeHost with the access denial test")}
        let check=Process()
        check.executableURL=URL(fileURLWithPath:"/usr/bin/codesign")
        check.arguments=["--verify","--deep","--strict",app.path]
        try check.run();check.waitUntilExit()
        guard check.terminationReason == .exit,check.terminationStatus==0 else {
            throw ScopeError("Host or embedded component signature verification failed")
        }
        return url
    }
    static func denial(_ program:URL,_ id:String) throws -> String {
        let task=Process(), pipe=Pipe()
        task.executableURL=program
        task.arguments=[id]
        task.standardOutput=pipe
        try task.run()
        let bytes=try pipe.fileHandleForReading.readToEnd() ?? Data()
        task.waitUntilExit()
        let lines=String(decoding:bytes,as:UTF8.self).split(separator:"\n").map(String.init)
        guard task.terminationReason == .exit,task.terminationStatus==0,let last=lines.last,
              lines.count==1 || (lines.count==2 && lines[0]=="Unprivileged open 0x00000000"),
              ["0xe00002e1","0xe00002e2"].contains(where:{
                last=="Unprivileged "+(lines.count==1 ? "open " : "query ")+$0
              }) else {throw ScopeError("Unauthorized-client rejection test failed. Preparation stopped")}
        return last
    }
    #endif

    struct Manifest:Encodable {
        let probeVersion:Int
        let ids:[String:String]
        let bindings:[String:UInt64]
        let actions:[String]
        let referenceSource:String
        let verified:Bool
    }
    func confirm(_ chassis:Chassis) throws {
        try chassis.verifyTunnelMembers()
        for role in TopazClient.allCases {
            let item=try role.target(chassis,cold:false)
            guard TopazClient.id(item)==ids[role.name],
                  try Chassis.driverBinding(item.registryID)==bindings[role.name] else {
                throw ScopeError("Board identity or driver binding changed during preparation")
            }
        }
    }
    /// The same signed, one-shot steps apply to the legacy pair and to
    /// independently enrolled modules. The caller owns the binding lease.
    static func perform(_ action:Action,id:String,before:Chassis,program:URL?,
                        save:(any Encodable,String)throws->Void) throws -> Bool {
        let role=action.role,key=action.key
        var accepted=false
        switch action.step {
        case .access:
            let access=try role.queryTarget()
            try save(access,key)
            guard access.registryID==id,access.authorized,!access.consumed else {
                throw ScopeError("Host identity or binding usage state mismatch")
            }
            #if os(macOS)
            guard let program else {throw ScopeError("Missing denial helper")}
            try save(Self.denial(program,id),key+"-denied")
            #else
            // iPadOS cannot spawn the Mac's unentitled helper. Require
            // the iPad-specific access policy on this exact DEXT instance.
            let endpoint=try role.target(before)
            guard endpoint.probe["iPadClientPolicy"] == 1 else {
                throw ScopeError("Missing iPadOS driver authorization policy")
            }
            try save("iPadOS same-team client and pinned app verified",key+"-policy")
            #endif
            accepted=true
        case .load:
            let r=try role.configureOnce(id)
            try save(r,key)
            accepted=r.verified && r.pciRestored && r.doneBeforeRestore && r.words==1481666 && r.drains==185209
        case .checkImage,.checkPattern:
            let r=try role.recheck()
            try save(r,key)
            accepted=r.verified && r.pciRestored && r.sequence==(action.step == .checkImage ? 1 : 2)
        case .inventory:
            let r=try role.surveyOnce(id)
            try save(r,key)
            accepted=r.verified && r.spiRestored && r.pciRestored && r.bank0MiB==1024 && r.bank1MiB==1024
        case .startup,.align:
            let align=action.step == .align
            let r=try role.prepareOnce(id,align:align)
            try save(r,key)
            accepted=r.verified && r.pciRestored && (align ?
                (r.frames==9 && r.writes==227 && r.cycles==100 && r.pattern?.verified==true) :
                (r.frames==27 && r.writes==76))
        case .map:
            let r=try role.mapping(confirmation:id)
            try save(r,key)
            accepted=r.verified
        case .link:
            let r=try role.link(confirmation:id)
            try save(r,key)
            accepted=r.verified
        case .stamp:
            let r=try role.stamp(confirmation:id)
            try save(r,key)
            accepted=r.verified
        }
        return accepted
    }

    func run(directory:URL,progress:(String)->Void={_ in}) throws -> URL {
        guard try Self.selected(Chassis.scan())==self else {throw ScopeError("Board identities changed")}
        #if os(macOS)
        let program=try Self.checkProgram()
        #else
        let program:URL?=nil
        try SD200Native.checkIdentity()
        #endif
        let fm=FileManager.default
        guard directory.isFileURL,!fm.fileExists(atPath:directory.path) else {throw ScopeError("The preparation directory already exists")}
        try fm.createDirectory(at:directory,withIntermediateDirectories:false)
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
        func save<T:Encodable>(_ obj:T,_ name:String) throws {
            try encoder.encode(obj).write(to:directory.appendingPathComponent(name+".json"),options:.withoutOverwriting)
        }
        var last="before",completed=[String]()
        do {
            try save(Chassis.scan(),"before")
            try Self.execute { action in
                let role=action.role
                guard let id=ids[role.name] else {throw ScopeError("Missing physical board identity")}
                let key=action.key
                last=key
                progress("Board \(role.name) · \(action.step.title)")
                let before=try Chassis.scan()
                try confirm(before)
                let accepted=try Self.perform(action,id:id,before:before,program:program) { value,name in
                    try save(value,name)
                }
                let current=try Chassis.scan()
                try save(current,key+"-status")
                try confirm(current)
                let previous=try role.target(before,cold:false)
                let target=try role.target(current,cold:false)
                let other=role == .a ? TopazClient.b : TopazClient.a
                guard accepted,
                      try other.target(before,cold:false).probe==other.target(current,cold:false).probe,
                      action.step == .access ? previous.probe==target.probe : previous.probe != target.probe,
                      !target.probe.contains(where:{ ($0.key.hasSuffix("Failure") || $0.key.hasSuffix("Retained")) && $0.value != 0 })
                else {throw ScopeError("Board \(role.name) failed \(action.step.title). Preparation stopped")}
                completed.append(key)
            }
            let current=try Chassis.scan()
            try confirm(current)
            try current.verifyTriggerTopology()
            for role in TopazClient.allCases {
                let p=try role.target(current,cold:false).probe
                guard p["PatternMatched"]==1,p["PatternRestored"]==1,p["Recheck"]==2,
                      p["RecheckRestored"]==1,DMAMapping.published(p),
                      DMALink.published(p,wide:true),DMAStamp.published(p) else {
                    throw ScopeError("Incomplete dual-board preparation results")
                }
            }
            let m=Manifest(probeVersion:TopazClient.version,ids:ids,bindings:bindings,actions:completed,
                           referenceSource:"PXI_Clk10",verified:true)
            try save(m,"prepared")
            return directory.appendingPathComponent("prepared.json")
        } catch {
            try? save(Chassis.scan(),"stopped")
            let info=[last,error.localizedDescription].joined(separator:"\n")
            try? Data(info.utf8).write(to:directory.appendingPathComponent("INCOMPLETE.txt"),options:.withoutOverwriting)
            throw error
        }
    }
}
#endif

