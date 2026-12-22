import Foundation

/// Live packets on the signed host's anonymous stdout pipe. Previews
/// may be skipped. When both ends agree, also stage every acknowledged
/// frame, independently of rendering. A zero ends this section. The
/// terminal envelope is mandatory for both protocols.
enum SD200PreviewPipe {
    static let command="desk-ram-preview-disconnected"
    static let forwardCommand="desk-ram-forward-disconnected"
    static let limit=128*1024
    // A live request includes a final marker after all predecessor data.
    // If the viewer cancels an import, even EOF after its last byte is
    // insufficient to arm the board. The v1 transport stays unchanged.
    static let begin=Data("SD200GO1".utf8)
    static let forwardBegin=Data("SD200GO2".utf8)
    static func finishRequest(_ input:FileHandle,live:Bool,forward:Bool=false) throws {
        guard live || !forward else {throw StreamMemory.invalid}
        if live,try StreamMemory.exactRead(input,count:begin.count) != (forward ? forwardBegin:begin) {throw StreamMemory.invalid}
        try StreamMemory.checkEOF(input)
    }

    struct Handoff:Equatable,Sendable {
        let receiving:Bool
        let done,total:Int
        var fraction:Double {Double(done)/Double(total)}
    }
    static func ready(live:Bool,forward:Bool=false) -> Data {
        Data((forward ? "SD200OK3":live ? "SD200OK2":"SD200OK1").utf8)
    }

    // The signed host makes these projections from qualified front-end
    // plans. Never deserialize an arbitrary calibration into a capture plan.
    fileprivate struct Projection:Codable {
        let card,registryID,tableSHA256:String
        let version,frontKey:Int
        let binding:UInt64
        let scales:[CenteredLevels.Scale]

        init(_ value:StreamPreviewScale) {
            card=value.card
            registryID=value.registryID
            tableSHA256=value.tableSHA256
            version=value.version
            frontKey=value.frontKey
            binding=value.binding
            scales=value.scales
        }
    }

    private struct Packet:Codable {
        let id:UUID
        let windows:[SD200StreamMonitor.Window]
        let scales:[Projection]
    }

    private static func size(_ n:Int)->Data {
        var value=UInt64(n).littleEndian
        return withUnsafeBytes(of:&value) { Data($0) }
    }

    // Exactly one queue owns encoding and pipe I/O. A slow reader can hold
    // one write, never a driver slot, a series of old previews or the DMA
    // loop. Timer events coalesce. Only final delivery waits for this queue.
    private final class Sender:@unchecked Sendable {
        let id:UUID
        let monitor:SD200StreamMonitor
        let stop:SD200Stop
        let output:FileHandle
        var last = -1
        var failed=false,closed=false

        init(_ output:FileHandle,id:UUID,monitor:SD200StreamMonitor,stop:SD200Stop) {
            self.id=id
            self.output=output
            self.monitor=monitor
            self.stop=stop
        }

        func publish() {
            guard !failed,!closed else {return}
            let (windows,scales)=monitor.previewSnapshot()
            guard let index=windows.first?.index,index>last else {return}
            last=index
            let packet=Packet(id:id,windows:windows,scales:scales.map(Projection.init))
            // An optional preview may be dropped. A broken pipe means the
            // client is gone, so request normal stop at the next safe point.
            guard let data=try? JSONEncoder().encode(packet),data.count<=limit else {return}
            do {
                try output.write(contentsOf:size(data.count))
                try output.write(contentsOf:data)
            } catch {
                failed=true
                stop.request()
            }
        }
    }

    static func whileCapturing(_ output:FileHandle,id:UUID,monitor:SD200StreamMonitor?,
                               stop:SD200Stop,frames:RingForwarder?=nil,capture:() throws -> Data) throws -> Data {
        guard let monitor else {return try capture()}
        let sender=Sender(output,id:id,monitor:monitor,stop:stop)
        let queue=frames?.queue ?? DispatchQueue(label:"com.allegro.pxiehost.stream-preview",qos:.utility)
        let timer=DispatchSource.makeTimerSource(queue:queue)
        timer.schedule(deadline:.now() + .milliseconds(75),repeating:.milliseconds(125),leeway:.milliseconds(5))
        timer.setEventHandler {sender.publish()}
        timer.resume()
        defer {timer.cancel()}
        let result=try capture()
        timer.cancel()
        try queue.sync {
            sender.publish()
            sender.closed=true
            guard !sender.failed else {throw StreamMemory.invalid}
            try output.write(contentsOf:size(0))
        }
        return result
    }

    static func receive(_ reader:FileHandle,id:UUID,target:SD200Target,monitor:SD200StreamMonitor,
                        inbox:RingInbox?=nil) throws {
        try receive(id:id,target:target,monitor:monitor,inbox:inbox) {try StreamMemory.exactRead(reader,count:$0)}
    }

    static func receive(id:UUID,target:SD200Target,monitor:SD200StreamMonitor,
                        inbox:RingInbox?=nil,read:(Int) throws -> Data) throws {
        guard monitor.forward==(inbox != nil),inbox==nil || inbox?.id==id else {throw StreamMemory.invalid}
        while true {
            let prefix=try read(8)
            guard prefix.count==8 else {throw StreamMemory.invalid}
            let n=prefix.withUnsafeBytes {UInt64(littleEndian:$0.loadUnaligned(as:UInt64.self))}
            if n==0 {
                try inbox?.closeFrames()
                return
            }
            if n>>63 != 0 {
                guard let inbox else {throw StreamMemory.invalid}
                try autoreleasepool {try inbox.accept(n,read:read)}
                try monitor.received(windows:inbox.windows)
                continue
            }
            guard n<=UInt64(limit) else {throw StreamMemory.invalid}
            let data=try read(Int(n))
            guard data.count==Int(n),let packet=try? JSONDecoder().decode(Packet.self,from:data),
                  packet.id==id,(1...2).contains(packet.windows.count),
                  packet.scales.isEmpty || packet.scales.count==packet.windows.count else {throw StreamMemory.invalid}
            let plans=try packet.scales.map {try StreamPreviewScale(preview:$0,target:target)}
            try monitor.acceptPreview(packet.windows,plans:plans)
        }
    }
}

private extension StreamPreviewScale {
    /// Only for read-only preview math on the authenticated child pipe.
    /// Switched clocks still have to pass StreamPreviewClock.matches for
    /// every displayed window. Final measurements use the verified archive.
    init(preview p:SD200PreviewPipe.Projection,target:SD200Target) throws {
        guard p.version==target.version,["A","B"].contains(p.card),target.cards.count==2,
              case let board=target.cards[p.card=="A" ? 0:1],
              p.registryID==board.identity,p.binding>0,p.binding==board.serviceID,
              p.tableSHA256.utf8.count==64,p.tableSHA256.allSatisfy(\.isHexDigit),
              p.scales.count==2,p.scales.enumerated().allSatisfy({ i,s in
                  s.input==i && s.columns==CenteredLevels.Layout.decimated.columns(for:i) &&
                  (0...65535).contains(s.offsetDAC) && s.mvPerCode>0 &&
                  (512*s.mvPerCode+abs(s.zeroMV)).isFinite
              }) else {throw StreamMemory.invalid}
        card=p.card
        registryID=p.registryID
        tableSHA256=p.tableSHA256
        version=p.version
        frontKey=p.frontKey
        binding=p.binding
        scales=p.scales
    }
}
