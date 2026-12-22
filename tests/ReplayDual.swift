import Foundation
import CryptoKit

/// Offline replay check of all retained groups via the same page decoder
/// as the desktop. The independent Python inspector hashes unshifted DMA
/// bytes. Reconstruct those bytes from every code shown in ScopeDesk.
@main enum VerifyDuoReplay {
    struct Details:Decodable {
        let retainedSHA256:String
    }
    struct Proof:Decodable {
        let cards:[String:Details]
        let index:DuoRecording.Index
    }
    static func main() throws {
        let args=CommandLine.arguments
        guard args.count==3 else {throw SD200Plan.changed}
        let manifest=URL(fileURLWithPath:args[1])
        let proof=try JSONDecoder().decode(Proof.self,from:boundedFile(URL(fileURLWithPath:args[2]),maxMiB:2))
        let pair=try SD200Recording.open(manifest)
        guard case .duo(let reader,0,_,_,_)=pair,reader.index==proof.index,pair.sections==["A","B"] else {throw SD200Plan.changed}
        for name in pair.sections {
            let entry=try pair.selecting(name)
            guard !entry.supportsPairs,entry.supportsNominalClock,entry.focus==1 else {throw SD200Plan.changed}
            var digest=SHA256(),offset=0
            for n in 1...entry.pages {
                let frame=try autoreleasepool {try entry.frame(page:n,nominalClock:true)}
                let interval=Double(reader.index.divisor)/1.25e9
                let tags=frame.metadata.details
                guard frame.channels==ScopeFrame.laneNames,frame.unit=="code",
                      frame.metadata.totalSamples==reader.index.groupsPerCard,frame.first==offset,
                      frame.intervalS==interval,frame.startS==Double(offset)*interval,
                      tags["requestedSeconds"]==String(reader.index.duration),tags["divisor"]==String(reader.index.divisor),
                      tags["card"]==name,tags["timeOrigin"]=="firstRetainedGroup",
                      tags["independentOrigins"]=="true",tags["phaseVerified"]=="false",
                      tags["sharedTrigger"]=="false",tags["calibrated"]=="false",
                      tags["timebaseVerified"]=="false" else { throw SD200Plan.changed }
                if let front=reader.index.fronts?[name=="A" ? 0:1] {
                    for i in 0...1 {
                        let k=String(i)
                        guard tags["requestedRangeMV"+k]==String(front.rangesMV[i]),
                              tags["preflightBandwidthMHz"+k]==String(front.bandsMHz[i]),
                              tags["requestedImpedanceOhms"+k]==String(front.impedanceOhms[i]) else {throw SD200Plan.changed}
                    }
                    let common:String?=front.split ? nil:String(front.rangeMV)
                    guard tags["requestedRangeMV"]==common,
                          tags["requestedBandwidthMHz0"]==String(front.bandwidthMHz[0]),
                          tags["requestedBandwidthMHz1"]==String(front.bandwidthMHz[1]),
                          tags["inputSource"]=="fixedOffsetStream",tags["tableSHA256"]==front.tableSHA256,
                          tags["frontRestored"]=="true" else {throw SD200Plan.changed}
                } else if tags["frontRestored"] != nil {throw SD200Plan.changed}
                let lanes=frame.channels.compactMap{frame.values[$0]}
                guard lanes.count==4,lanes.allSatisfy({$0.count==frame.count}) else {throw SD200Plan.changed}
                var raw=[UInt16]()
                raw.reserveCapacity(frame.count*4)
                for i in 0..<frame.count {
                    for c in 0..<4 {
                        guard let x=Int16(exactly:lanes[c][i]),(-512...511).contains(x) else {throw SD200Plan.changed}
                        raw.append(UInt16(bitPattern:x<<6).littleEndian)
                    }
                }
                raw.withUnsafeBytes{digest.update(bufferPointer:$0)}
                offset+=frame.count
            }
            let hash=digest.finalize().map{String(format:"%02x",$0)}.joined()
            guard offset==reader.index.groupsPerCard,hash==proof.cards[name]?.retainedSHA256 else {throw SD200Plan.changed}
            print(name,reader.index.origin,entry.pages,"pages",offset,"groups",hash)
        }
    }
}
