import Foundation

// Executed only by test.sh. Each line is one selector and its 16 scalars
// from the simulated C++ bus. Consume every line exactly once.
@main
struct StreamDecode {
    static func main() throws {
        var items=[Int:[UInt64]]()
        while let line=readLine() {
            let fields=line.split(separator:" ")
            precondition(fields.count==17)
            let key=Int(fields[0])!
            precondition(items[key]==nil)
            items[key]=fields.dropFirst().map { UInt64($0)! }
        }
        var cache=StreamCache()
        func scalar(_ key:Int) throws -> [UInt64] {
            guard let v=items.removeValue(forKey:key) else { throw ScopeError("unexpected selector \(key)") }
            return v
        }
        func page(_ key:Int,_ bytes:Int) throws -> [UInt64] {
            let index=(key-PXIeStreamFirst)%PXIeStreamSelectorStride-PXIeStreamPageFirst
            let start=key-index-PXIeStreamPageFirst+PXIeWaveFirst+index*PXIeStreamPageBytes/128
            return try (0..<(bytes/128)).flatMap { try scalar(start+$0) }
        }
        let report=try StreamBlocks(card:"A",id:"0x123",summary:items.removeValue(forKey:PXIeStreamRun)!) {
            try cache.fetch($0,scalar:scalar,page:page)
        }
        precondition(cache.pagesRead==PXIeStreamBlocks*PXIeStreamPageCount)
        for key in [PXIeStreamFirst+PXIeWaveFirst,PXIeStreamFirst+PXIeStreamLast,
                    PXIeStreamFirst+PXIeStreamBlocks*PXIeStreamSelectorStride+PXIeWaveFirst] {
            do {
                _=try cache.fetch(key,scalar:scalar,page:{ _,n in [UInt64](repeating:0,count:n/8-1) })
                fatalError("truncated page accepted")
            } catch is ScopeError {}
        }
        FileHandle.standardOutput.write(try JSONEncoder().encode(report))
        guard report.verified, items.isEmpty else { throw ScopeError("simulated stream rejected") }
    }
}
