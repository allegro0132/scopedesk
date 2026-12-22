import Foundation

#if PXIE_TEST_PREVIEW
extension DirectTests {
    // Immutable samples, including the 256 B overlap, supplied by the
    // stream fixture rather than a real user-client mapping.
    static func preview(_ stream:StreamBlocks) throws {
        let bytes=UnsafeMutableRawPointer.allocate(byteCount:PXIeFeedBytes,alignment:16)
        defer { bytes.deallocate() }
        bytes.initializeMemory(as:UInt8.self,repeating:0,count:PXIeFeedBytes)
        let header=bytes.assumingMemoryBound(to:PXIeFeedHeader.self)
        let registry=UInt64(stream.registryID.dropFirst(2),radix:16)!
        header.pointee.api=UInt64(PXIeStampAPI)
        header.pointee.registry=registry
        let start=MemoryLayout<PXIeFeedBlock>.offset(of:\.data)!
        for b in stream.windows {
            let base=bytes.advanced(by:PXIeFeedPage+b.index*PXIeFeedStride)
            base.storeBytes(of:UInt32(b.index+1),as:UInt32.self)
            base.storeBytes(of:UInt32(b.index*PXIeStreamBlockBytes),toByteOffset:4,as:UInt32.self)
            base.storeBytes(of:UInt32(b.before.rawBytes),toByteOffset:8,as:UInt32.self)
            base.storeBytes(of:UInt32(b.endUS),toByteOffset:12,as:UInt32.self)
            let data=try b.wave.data()
            data.withUnsafeBytes {
                base.advanced(by:start).copyMemory(from:$0.baseAddress!,byteCount:$0.count)
            }
        }
        header.pointee.published=UInt32(PXIeStreamBlocks)
        header.pointee.state=UInt32(PXIeFeedComplete)
        let box=PreviewMailbox()
        func run(_ id:UInt64)throws->ReadOnlyFeed {
            let f=ReadOnlyFeed(testing:header,registry:id)
            _=try f.capture({box.accept($0)}) {[]}
            reject {try f.capture({_ in}) {[]}}
            return f
        }
        let f=try run(registry)
        let evidence=try f.proof(stream)
        precondition(evidence.valid && evidence.beforeLastWindow==0 && evidence.initialBatch==0)
        precondition(evidence.receivedUS.count==264)
        let last=box.latest()!
        let cols=last.columns()
        precondition(last.card=="A" && last.index==263 && cols.count==4 && cols[0].count==3840)
        let samples=stream.windows.last!.wave.rawWords16
        for j in samples.indices.prefix(15360) {
            precondition(cols[j%4][j/4]==Int16(bitPattern:samples[j])>>6)
        }
        precondition(f.close() && f.close())
        reject { try f.proof(stream) }
        reject { try run(999).proof(stream) }
        for offset in [PXIeFeedPage,PXIeFeedPage+4,PXIeFeedPage+start+32,
                       PXIeFeedPage+PXIeFeedStride+start,PXIeFeedPage+PXIeFeedStride*263+start+49] {
            bytes.advanced(by:offset).assumingMemoryBound(to:UInt8.self).pointee ^= 1
            reject { try run(registry).proof(stream) }
            bytes.advanced(by:offset).assumingMemoryBound(to:UInt8.self).pointee ^= 1
        }
        header.pointee.published=263
        reject { try run(registry).proof(stream) }
        header.pointee.state=UInt32(PXIeFeedRejected)
        reject { try run(registry).proof(stream) }
        print("Preview: final cache, 264 copied blocks, 15360 raw words, stale and damaged slots checked")
    }
}
#endif

