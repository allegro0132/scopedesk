import Foundation
@main struct CrossDecode {
    static func main() throws {
        var rows=[[UInt64]]()
        for _ in 0..<8 {
            guard let line=readLine() else {fatalError("missing source or receiver")}
            rows.append(line.split(separator:" ").map { UInt64($0)! })
        }
        func read() throws -> ReferencePair {
            func burst(_ j:Int) throws -> ReferenceBurst {
                try ReferenceBurst(card:j==0 ? "A" : "B",id:j==0 ? "0x123" : "0x234",
                    path:rows[j],control:rows[j+1],trace:rows[j+2],times:rows[j+3])
            }
            return try ReferencePair(a:burst(0),b:burst(4))
        }
        let e=try read()
        precondition(e.verified && e.a.verified && e.b.verified && e.observationWindowsUS.count==2)
        precondition(!e.sampleSkewCalibrated && !e.waveformsTransferred)
        var tests=0
        for j in [0,4] {
            for (k,n,bit) in [(0,0,0),(0,1,0),(0,2,32),(0,3,32),(0,4,0),(0,5,0),(0,6,0),
                (0,7,3),(0,8,0),(0,9,60),(0,10,60),(0,11,60),(0,12,0),(0,14,32),(0,15,32),
                (1,0,1),(1,1,0),(1,2,32),(1,3,0),(1,4,0),(1,5,0),(1,6,32),(1,7,0),(1,8,0),
                (1,9,0),(1,10,0),(1,11,0),(1,12,0),(1,13,0),(1,14,0),(1,15,1),
                (2,0,0),(2,1,32),(2,2,32),(2,3,0),(2,4,0),(2,5,0),(2,6,0),(2,7,0),
                (2,8,0),(2,9,0),(2,10,0),(2,13,0),(2,14,0),(2,15,0)] {
                rows[j+k][n] ^= 1<<bit
                let bad=try read()
                precondition(!bad.verified,"accepted \(j+k) / \(n)")
                rows[j+k][n] ^= 1<<bit
                tests+=1
            }
            for i in 0..<16 {
                rows[j+3][i] ^= 1<<62
                let bad=try read()
                precondition(!bad.verified)
                rows[j+3][i] ^= 1<<62
                tests+=1
            }
        }
        for i in 1..<3 { rows[7][i]-=4000 }
        let early=try read()
        precondition(early.b.verified && !early.verified)
        if CommandLine.arguments.last=="--evidence" {
            print(String(decoding:try JSONEncoder().encode(e),as:UTF8.self))
            return
        }
        print("Swift pair: \(tests) altered results and an early input edge rejected")
    }
}

