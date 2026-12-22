import Foundation

@main
struct DMAFrameTests {
    static func reject<T>(_ operation:() throws -> T) {
        do { _=try operation(); preconditionFailure("missing DMA failure") }
        catch is ScopeError {}
        catch { preconditionFailure("incorrect failure") }
    }

    static func seals() throws {
        var guards=0
        for length in [PXIeWaveBytes,PXIeStreamWindowBytes] {
            // Verify every byte against the byte-at-a-time driver formula,
            // including all changes to the high byte of the index.
            var original=Data(repeating:0,count:length+3)
            for i in stride(from:0,to:length,by:8) {
                var slow:UInt64=0
                for j in 0..<8 {
                    let p=i+j
                    slow |= UInt64(UInt8(truncatingIfNeeded:0x79 ^ p ^ (p>>8))) << (j*8)
                }
                precondition(slow==DMAWave.canary(at:i))
                withUnsafeBytes(of:slow.littleEndian) {original.replaceSubrange(i+3..<i+11,with:$0)}
                reject {try DMAWave.unpackFrame(original[3...],limit:length)}
                original[i+3]^=1
                guards+=1
            }
            let bits=try DMAWave.unpackFrame(original[3...],limit:length)
            precondition(bits.count==length/2 && bits.withUnsafeBytes{Data($0)}==original[3...])
            reject {try DMAWave.unpackFrame(original[2...],limit:length)}
            reject {try DMAWave.unpackFrame(original[4...],limit:length)}
            reject {try DMAWave.unpackFrame(original[4...],limit:length-1)}
        }
        let adc=(0..<1024).map{UInt16($0<<6)}
        for i in 0...1024 {
            let words=Array(adc.prefix(i))+Array(adc.prefix(i).reversed())
            precondition(DMAWave.properties(words)==(true,i))
        }
        let all=Array(UInt16.min...UInt16.max)
        precondition(DMAWave.properties(all)==(false,65536))
        for value in [0x1,0x2,0x4,0x8,0x10,0x20] {
            precondition(DMAWave.properties(adc+[UInt16(value)])==(false,1025))
        }
        print("DMA guard positions",guards,"all 1024 ADC symbols, 65536 bit patterns and unaligned slices")
    }

    static func compare(_ input:Data) throws {
        let stride=PXIeStreamWindowBytes+320
        precondition(input.count==71*stride+416)
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        var checks=0
        for i in 0..<71 {
            let start=i*stride
            func vector(_ offset:Int) -> [UInt64] {
                input.withUnsafeBytes { p in
                    (0..<16).map {p.loadUnaligned(fromByteOffset:start+offset+$0*8,as:UInt64.self)}
                }
            }
            let link=vector(64),detail=vector(192)
            let bytes=input[start+320..<start+stride]
            func compareData(_ payload:Data, _ bus:[UInt64], _ proof:[UInt64]) throws -> DMAWave {
                var selectors=0
                let fast=try DMAWave(archive:payload,card:"A",id:"0x123",link:bus,details:proof,stream:true,ring:true)
                let direct=try DMAWave(card:"A",id:"0x123",link:bus,details:proof,normal:true,stream:true,ring:true) { selector in
                    precondition(selector==PXIeWaveFirst+selectors)
                    let offset=selectors*128
                    selectors+=1
                    return payload.withUnsafeBytes { p in
                        (0..<16).map {p.loadUnaligned(fromByteOffset:offset+$0*8,as:UInt64.self)}
                    }
                }
                let json=try encoder.encode(fast.metadata(sha256:"test"))
                let directJSON=try encoder.encode(direct.metadata(sha256:"test"))
                precondition(fast.rawWords16==direct.rawWords16 && json==directJSON)
                precondition(selectors==(fast.transferVerified ? PXIeStreamWindowBytes/128:0))
                checks+=1
                return fast
            }
            let wave=try compareData(bytes,link,detail)
            let restored=try wave.data()
            precondition(wave.payloadQualified && restored==bytes)
            precondition(wave.distinctWords==Set(wave.rawWords16).count && wave.signed10Aligned)
            if i==0 || i==70 {
                var malformed=bytes
                malformed[malformed.endIndex-2]^=1
                let invalid=try compareData(malformed,link,detail)
                precondition(!invalid.payloadQualified && !invalid.signed10Aligned)
                var noCredit=detail
                noCredit[7]^=1
                let blocked=try compareData(bytes,link,noCredit)
                precondition(!blocked.payloadQualified && blocked.rawWords16.isEmpty)
                reject {try DMAWave(archive:bytes.dropFirst(),card:"A",id:"0x123",link:link,
                                     details:detail,stream:true,ring:true)}
                let constant=try compareData(Data(repeating:0,count:bytes.count),link,detail)
                precondition(!constant.payloadQualified && constant.distinctWords==1)
            }
        }
        print("DMA direct and archive readers matched",checks,"payloads and all metadata")
    }

    static func main() throws {
        precondition(CommandLine.arguments.count==2)
        try seals()
        try compare(Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1])))
    }
}
