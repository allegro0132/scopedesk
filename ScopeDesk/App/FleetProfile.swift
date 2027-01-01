import Foundation

/// A reusable recipe names physical switch ports, never driver service
/// handles. Resolving a recipe creates an idle draft with a new identity.
/// No hardware operations are performed by this file format.
struct FleetProfile:Codable,Equatable,Sendable {
    struct Port:Codable,Equatable,Sendable {
        let number:Int
        let rate:RollingRate
        let windowMiB:Int
        let edge:FleetPlan.Edge?
        let setup:FleetPlan.Setup
        var liveInput:Int?
    }
    static let schema="ScopeDesk PXIe-5160 group settings 1"
    var format=Self.schema
    let name:String
    let timing:FleetPlan.Timing
    let sourcePort:Int?
    let buffer:FleetPlan.Buffer?
    let ports:[Port]

    init(_ plan:FleetPlan,preset:(FleetBinding)->TomicFrontPreset) throws {
        try plan.validate()
        name=plan.name
        timing=plan.timing
        sourcePort=plan.source?.port
        buffer=plan.buffer
        ports=try plan.members.map {m in
            let front=plan.buffer==nil ? TomicFrontPreset(rangeMV:1000,bandMHz:20)! :
                m.setup?.preset ?? preset(m.id)
            guard !front.split else {throw StreamFrontPlan.invalid}
            return Port(number:m.id.port,rate:m.rate,windowMiB:m.windowMiB,
                        edge:plan.buffer?.analog==true ? m.edge:nil,setup:.init(front),liveInput:m.liveInput)
        }
    }

    func draft(_ inventory:[FleetDevice]) throws -> FleetPlan {
        let rows=FleetDevice.inventory(inventory)
        guard format==Self.schema,(1...255).contains(ports.count),
              Set(ports.map(\.number)).count==ports.count,
              (sourcePort==nil)==(timing == .independent),
              ports.allSatisfy({$0.setup.preset != nil && (buffer?.analog==true || $0.edge==nil)})
        else {throw Self.invalid}
        let members=try ports.map {p -> FleetPlan.Member in
            let candidates=rows.filter {$0.id.port==p.number}
            guard candidates.count==1,let item=candidates.first,item.state != .unavailable else {
                throw ScopeError(L("The profile needs an unambiguous PXIe-5160 on P{0}.",p.number))
            }
            return .init(id:item.id,rate:p.rate,windowMiB:p.windowMiB,edge:p.edge,setup:p.setup,liveInput:p.liveInput)
        }
        let plan=FleetPlan(id:UUID(),name:name,members:members,timing:timing,
                           source:members.first(where:{$0.id.port==sourcePort})?.id,buffer:buffer)
        try plan.validate()
        return plan
    }

    static var invalid:ScopeError {ScopeError(L("Invalid acquisition group settings."))}
    func encoded() throws -> Data {
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        return try encoder.encode(self)
    }
    static func load(_ file:URL) throws -> Self {
        let reader=try FullRecordInput(file)
        guard reader.count>0,reader.count<=256*1024 else {throw invalid}
        let data=try reader.read(reader.count)
        _=try reader.finish()
        guard let profile=try? JSONDecoder().decode(Self.self,from:data),try profile.encoded()==data else {throw invalid}
        return profile
    }
}
