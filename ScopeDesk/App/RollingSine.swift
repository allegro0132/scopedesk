import Foundation

/// A result belongs to one display snapshot. No ring pointer, card access
/// or live acquisition object is passed to the worker.
struct RollingSine:Sendable {
    struct Key:Equatable,Sendable {
        let revision:UInt64
        let rate:RollingRate
        let channel:Int
        let paired:Bool
    }
    struct Answer:Sendable {
        let key:Key
        let result:Result<RollingInterleave.Overlay,RollingInterleave.Failure>
        var overlay:RollingInterleave.Overlay? {try? result.get()}
    }
    let key:Key
    let frame:RollingMemory.View
    init?(_ display:RollingDisplay,channel:Int) {
        let n=RollingInterleave.count
        guard let v=display.trace,let rate=display.rate,v.detail?.samples==n,
              v.endSample>=v.firstSample,v.endSample-v.firstSample==UInt64(n),
              v.columns.count==n,(v.other?.count ?? n)==n,
              (0..<(v.other==nil ? 2:4)).contains(channel) else {return nil}
        key=Key(revision:display.revision,rate:rate,channel:channel,paired:v.other != nil)
        frame=v
    }
    func analyze()throws -> Answer {
        try Task.checkCancellation()
        let columns=key.channel>=2 ? (frame.other ?? []):frame.columns
        var codes=[Int16]()
        codes.reserveCapacity(columns.count)
        for c in columns {
            guard c.lo0==c.hi0,c.lo1==c.hi1 else {return Answer(key:key,result:.failure(.window))}
            codes.append(key.channel.isMultiple(of:2) ? c.lo0:c.lo1)
        }
        do {
            let fit=try RollingInterleave.preview(codes,firstSample:frame.firstSample,
                                                 sampleHz:key.rate.samplesPerSecond)
            return Answer(key:key,result:.success(fit))
        } catch let error as RollingInterleave.Failure {return Answer(key:key,result:.failure(error))}
    }
    func run() async throws -> Answer {
        let job=Task.detached(priority:.utility) {try analyze()}
        return try await withTaskCancellationHandler(operation:{try await job.value},onCancel:{job.cancel()})
    }
}
