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
        else {throw ScopeError("需先完成全速共用触发的四段短窗回传，每段长记录按 A1、A2、B1、B2 顺序读取一次")}
        return Self(role:role,label:label,ids:ids)
    }
    func run(manifest:URL,directory:URL) throws -> DepthFile {
        let task=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                       reason:"PXIe-5160 读取已完成的全速记录")
        defer {ProcessInfo.processInfo.endActivity(task)}
        let manager=FileManager.default
        let before=try Chassis.scan()
        let request=try Self.selected(before)
        let source=try DepthSource.load(manifest,label:label)
        guard manifest.isFileURL,directory.isFileURL,request.role==role,request.label==label,
              request.ids==ids,source.registryID==ids[role.name],source.version==TopazClient.version,
              source.api==TopazClient.api,let ordinal=DepthSource.labels.firstIndex(of:label)
        else {throw ScopeError("请使用本次双卡采集保存的会话与当前段号")}
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        func bindings() throws -> [UInt64] {try before.cards.map {try Chassis.driverBinding($0.registryID)}}
        let tokens=try bindings()
        let trial=try TopazClient.recallPair(ids)
        guard try Self.sameTrial(trial,manifest:source.manifest) else {
            throw ScopeError("共用触发事件与当前绑定不符")
        }
        let short=try role.sharedWave(trial,ids:ids,record:source.slot+1,cached:true)
        guard short.payloadQualified,try short.data()==source.anchor else {
            throw ScopeError("本段短窗与当前驱动缓存不同")
        }
        func path(_ leaf:String)->URL {directory.appendingPathComponent(leaf)}
        func save<T:Encodable>(_ object:T,_ suffix:String) throws {
            try encoder.encode(object).write(to:path(label+"-"+suffix+".json"),options:.withoutOverwriting)
        }
        if ordinal==0 {
            guard Darwin.mkdir(directory.path,0o700)==0 else {throw ScopeError("首段长记录须使用新目录")}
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
            else {throw ScopeError("前一段长记录、双卡状态或绑定回执不完整")}
        }
        for name in ["before.json","after.json","closed.json","report.json","failed.json","INCOMPLETE.txt"] {
            guard !manager.fileExists(atPath:path(label+"-"+name).path) else {throw ScopeError("本段已有验证记录")}
        }
        let space=try directory.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
        guard let space,space>=32*1024*1024,try tokens==bindings(),try before==Chassis.scan()
        else {throw ScopeError("磁盘空间不足或长记录状态已改变")}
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
                guard try matches(during,report,false) else {throw ScopeError("长记录结束后卡状态或对端改变")}
                try save(report,"report")
            }
            let closed=try Chassis.scan()
            guard try matches(closed,file.report,true) else {throw ScopeError("本段已保存，驱动回执与注册表不一致")}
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
            throw ScopeError("长记录起点或双卡身份不完整")
        }
        var result=[Value]()
        for target in DepthSource.labels[first...] {
            if stop.requested {break}
            let current=try select()
            guard current.label==target,current.ids==ids,
                  current.role.name==String(target.prefix(1)) else {
                throw ScopeError("下一段或双卡绑定已改变，停止批量读取")
            }
            if stop.requested {break}
            result.append(try read(current))
        }
        return result
    }

    func runRemaining(manifest:URL,directory:URL,stop:StreamStop,
                      progress:@escaping @Sendable (String)->Void={_ in}) throws -> [DepthFile] {
        let marker=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                         reason:"PXIe-5160 顺序回传长记录")
        defer {ProcessInfo.processInfo.endActivity(marker)}
        return try remaining(stop:stop,select:{try Self.selected(Chassis.scan())}) { next in
            progress(next.label)
            return try next.run(manifest:manifest,directory:directory)
        }
    }
}
#endif
