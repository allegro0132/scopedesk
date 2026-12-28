import Foundation
import CryptoKit
import Darwin

#if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
/// One explicitly selected slot. All four short windows must be complete;
/// each later request must present the successfully closed preceding file.
struct DepthRequest {
    let role:TopazClient
    let label:String
    let ids:[String:String]

    static func next(_ boards:[[String:Int]]) -> String? {
        guard let done=RingReport.depthCounts(boards) else {return nil}
        switch done {
        case [0,0]: return "A1"
        case [1,0]: return "A2"
        case [2,0]: return "B1"
        case [2,1]: return "B2"
        default: return nil
        }
    }
    /// Compare typed JSON, including all fields returned by both cached event
    /// readers. Foundation dictionary equality alone conflates true with 1.
    static func sameTrial(_ trial:ReferenceTrial, manifest:Data) throws -> Bool {
        guard trial.verified,
              let supplied=try JSONSerialization.jsonObject(with:manifest) as? [String:Any],
              ["directDMA","driverCache"].contains(supplied["source"] as? String ?? ""),
              let pair=supplied["sharedReference"] as? [String:Any] else {return false}
        let recalled=try JSONSerialization.jsonObject(with:JSONEncoder().encode(trial))
        return try JSONSerialization.data(withJSONObject:pair,options:.sortedKeys) ==
                   JSONSerialization.data(withJSONObject:recalled,options:.sortedKeys)
    }

    static func selected(_ chassis:Chassis) throws -> Self {
        let ids=try DirectRequest.checkedIDs(chassis)
        guard let label=next(chassis.cards.map(\.probe)),let role=TopazClient(rawValue:String(label.prefix(1)))
        else {throw ScopeError("Transfer all four short windows from a full-rate shared-trigger capture first. Read each deep record once, in A1, A2, B1, B2 order")}
        return Self(role:role,label:label,ids:ids)
    }
    func run(manifest:URL,directory:URL) throws -> DepthFile {
        #if os(macOS)
        let task=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                       reason:"PXIe-5160 read completed full-rate recording")
        defer {ProcessInfo.processInfo.endActivity(task)}
        #endif
        let manager=FileManager.default
        let before=try Chassis.scan()
        let request=try Self.selected(before)
        let source=try DepthSource.load(manifest,label:label)
        guard manifest.isFileURL,directory.isFileURL,request.role==role,request.label==label,
              request.ids==ids,source.registryID==ids[role.name],source.version==TopazClient.version,
              source.api==TopazClient.api,let ordinal=DepthSource.labels.firstIndex(of:label)
        else {throw ScopeError("Use the session saved by this dual-board capture and the current segment number")}
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        func bindings() throws -> [UInt64] {try before.cards.map {try Chassis.driverBinding($0.registryID)}}
        let tokens=try bindings()
        let trial=try TopazClient.recallPair(ids)
        guard try Self.sameTrial(trial,manifest:source.manifest) else {
            throw ScopeError("Shared trigger events do not match the current binding")
        }
        let short=try role.sharedWave(trial,ids:ids,record:source.slot+1,cached:true)
        guard short.payloadQualified,try short.data()==source.anchor else {
            throw ScopeError("This short window differs from the current driver cache")
        }
        func path(_ leaf:String)->URL {directory.appendingPathComponent(leaf)}
        func save<T:Encodable>(_ object:T,_ suffix:String) throws {
            try encoder.encode(object).write(to:path(label+"-"+suffix+".json"),options:.withoutOverwriting)
        }
        if ordinal==0 {
            guard Darwin.mkdir(directory.path,0o700)==0 else {throw ScopeError("Use a new directory for the first deep record")}
            try encoder.encode(tokens).write(to:path("bindings.json"),options:.withoutOverwriting)
        } else {
            let prior=DepthSource.labels[ordinal-1]
            let previous=try DepthFile.open(path(prior+".pxdepth"))
            let previousIndex=prior.first=="A" ? 0:1
            guard previous.report.origin=="directDMA",previous.report.label==prior,
                  previous.report.manifestSHA256==SHA256.hash(data:source.manifest).map({String(format:"%02x",$0)}).joined(),
                  previous.report.checkRegistry(before.cards[previousIndex].probe,closed:true),
                  try encoder.encode(tokens)==boundedFile(path("bindings.json"),maxMiB:1),
                  try encoder.encode(previous.report)==boundedFile(path(prior+"-report.json"),maxMiB:1),
                  try encoder.encode(before)==boundedFile(path(prior+"-closed.json"),maxMiB:1),
                  !manager.fileExists(atPath:path(prior+"-INCOMPLETE.txt").path)
            else {throw ScopeError("Incomplete previous deep record, dual-board state or binding evidence")}
        }
        for name in ["before.json","after.json","closed.json","report.json","failed.json","INCOMPLETE.txt"] {
            guard !manager.fileExists(atPath:path(label+"-"+name).path) else {throw ScopeError("This segment already has a verified recording")}
        }
        let space=try directory.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
        guard let space,space>=32*1024*1024,try tokens==bindings(),try before==Chassis.scan()
        else {throw ScopeError("Insufficient disk space or deep record state changed")}
        try save(before,"before")
        let index=role.name=="A" ? 0:1
        func matches(_ state:Chassis,_ report:DepthReport,_ closed:Bool) throws -> Bool {
            func otherFields(_ e:Endpoint) -> [String:Int] {e.probe.filter{!$0.key.hasPrefix("Depth")}}
            guard try DirectRequest.checkedIDs(state)==ids,try bindings()==tokens,
                  before.controllers==state.controllers,before.cards[1-index]==state.cards[1-index],
                  otherFields(state.cards[index])==otherFields(before.cards[index]),
                  report.checkRegistry(state.cards[index].probe,closed:closed) else {return false}
            return true
        }
        do {
            let writer=try DepthWriter(folder:directory,source:source)
            let file=try role.depth(writer,ids:ids) {report in
                let during=try Chassis.scan()
                try save(during,"after")
                guard try matches(during,report,false) else {throw ScopeError("Board state or peer changed after reading the deep record")}
                try save(report,"report")
            }
            let closed=try Chassis.scan()
            guard try matches(closed,file.report,true) else {throw ScopeError("Segment saved, but driver readback disagrees with the registry")}
            try save(closed,"closed")
            return file
        } catch {
            if let failed=try? Chassis.scan() {try? save(failed,"failed")}
            try? Data((error.localizedDescription+"\n").utf8).write(to:path(label+"-INCOMPLETE.txt"),options:.withoutOverwriting)
            throw error
        }
    }

    /// Select a fresh request for each segment, always after the previous
    /// receipt has closed. Stop is cooperative at segment boundaries.
    func remaining<Value>(stop:StreamStop,select:() throws -> Self,
                          read:(Self) throws -> Value) throws -> [Value] {
        guard let first=DepthSource.labels.firstIndex(of:label),
              String(label.prefix(1))==role.name,Set(ids.keys)==Set(["A","B"]) else {
            throw ScopeError("Missing deep record start or dual-board identity")
        }
        var result=[Value]()
        for target in DepthSource.labels[first...] {
            if stop.requested {break}
            let current=try select()
            guard current.label==target,current.ids==ids,
                  current.role.name==String(target.prefix(1)) else {
                throw ScopeError("Next segment or dual-board binding changed. Batch read stopped")
            }
            if stop.requested {break}
            result.append(try read(current))
        }
        return result
    }

    func runRemaining(manifest:URL,directory:URL,stop:StreamStop,
                      progress:@escaping @Sendable (String)->Void={_ in}) throws -> [DepthFile] {
        #if os(macOS)
        let marker=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                         reason:"PXIe-5160 sequential deep record transfer")
        defer {ProcessInfo.processInfo.endActivity(marker)}
        #endif
        return try remaining(stop:stop,select:{try Self.selected(Chassis.scan())}) { next in
            progress(next.label)
            return try next.run(manifest:manifest,directory:directory)
        }
    }
}
#endif
