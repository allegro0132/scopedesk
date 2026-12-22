import Foundation
import CryptoKit
import Darwin

/// Keep the physical bytes out of the retained recording. At 16 records
/// they would add 405 MiB, and a FileHandle read per display page can
/// leave multiple such buffers in the surrounding autorelease pool.
final class FullRecordInput {
    private let url:URL
    private let fd:Int32
    private var hash=SHA256()
    private var position=0
    let identity:Identity
    var count:Int { Int(identity.size) }

    struct Identity:Equatable {
        let device:dev_t
        let inode:ino_t
        let size:off_t
        let seconds,nanos,changed,changeNanos:Int
        init(_ s:stat) {
            device=s.st_dev
            inode=s.st_ino
            size=s.st_size
            seconds=s.st_mtimespec.tv_sec
            nanos=s.st_mtimespec.tv_nsec
            changed=s.st_ctimespec.tv_sec
            changeNanos=s.st_ctimespec.tv_nsec
        }
    }

    init(_ url:URL) throws {
        guard url.isFileURL else {throw FullAnalogSource.invalid}
        let descriptor=url.withUnsafeFileSystemRepresentation { path in
            path.map {Darwin.open($0,O_RDONLY|O_CLOEXEC|O_NONBLOCK|O_NOFOLLOW)} ?? -1
        }
        guard descriptor>=0 else {throw FullAnalogSource.invalid}
        var s=stat()
        guard fstat(descriptor,&s)==0,(s.st_mode & S_IFMT)==S_IFREG,s.st_size>0 else {
            Darwin.close(descriptor)
            throw FullAnalogSource.invalid
        }
        self.url=url
        fd=descriptor
        identity=Identity(s)
    }

    deinit {Darwin.close(fd)}

    private func fill(_ buffer:UnsafeMutableRawBufferPointer,bytes:Int) throws {
        guard let base=buffer.baseAddress,bytes>0,bytes<=buffer.count,bytes<=count-position else {
            throw FullAnalogSource.invalid
        }
        var offset=0
        while offset<bytes {
            let n=Darwin.read(fd,base.advanced(by:offset),bytes-offset)
            if n<0 && errno==EINTR {continue}
            guard n>0 else {throw FullAnalogSource.invalid}
            offset+=n
        }
        hash.update(bufferPointer:UnsafeRawBufferPointer(start:base,count:bytes))
        position+=bytes
    }

    func read(_ bytes:Int) throws -> Data {
        guard bytes>0,bytes<=FullAnalogAudit.size || bytes==FullReadLayout.pair.pageBytes(at:1) else {throw FullAnalogSource.invalid}
        var page=Data(count:bytes)
        try page.withUnsafeMutableBytes {try fill($0,bytes:bytes)}
        return page
    }

    func hashRemaining() throws {
        var buffer=Data(count:512*1024)
        try buffer.withUnsafeMutableBytes { (p:UnsafeMutableRawBufferPointer) in
            while position<count { try fill(p,bytes:min(p.count,count-position)) }
        }
    }

    private func current() throws {
        var descriptor=stat(),path=stat()
        guard fstat(fd,&descriptor)==0,Identity(descriptor)==identity,
              url.withUnsafeFileSystemRepresentation({ name in
                  name.map {lstat($0,&path)==0} ?? false
              }),Identity(path)==identity else {throw FullAnalogSource.invalid}
    }

    func finish() throws -> Data {
        guard position==count else {throw FullAnalogSource.invalid}
        try current()
        return Data(hash.finalize())
    }

    /// Only render bytes already copied into the immutable, validated recording.
    /// The open descriptor and the directory entry must still name that exact
    /// file, with its original length and nanosecond modification/change times.
    /// No bytes from the current path enter the frame. Data export and audits
    /// independently hash the complete physical source, including DMA padding.
    static func display<Page>(_ url:URL,identity:Identity,read:() throws -> Page) throws -> Page {
        let file=try FullRecordInput(url)
        guard identity==file.identity else {throw FullAnalogSource.invalid}
        try file.current()
        let page=try read()
        try file.current()
        return page
    }
}

/// Interpret evidence only after the archive reader has checked every page.
/// A valid digest establishes file integrity. It cannot attest to the device
/// that produced the bytes. Device authorization must use the live binding.
struct FullRecordProvenance: Encodable, Equatable {
    let encodedOrigin, displayOrigin, evidence:String
    let simulated:Bool
    let hardwareVerified=false
    let cards, registryIDs:[String]
    let bindings:[String]?

    init(_ tag:String, _ tables:[CalibrationReport], _ ids:[String]?) {
        self.init(tag,tables.map{($0.card,$0.registryID)},ids)
    }

    init(_ tag:String, _ endpoints:[(String,String)], _ ids:[String]?, returnStep:Bool=false) {
        // ReturnTest reuses the same isolated endpoint for its A and B
        // offset-return cases. No other reader may infer this exception.
        let virtual=["A":"0x1c8","B":"0x1c9"]
        let returnB=returnStep && endpoints.count==1 && endpoints[0].0=="B" && endpoints[0].1=="0x1c8"
        let standard=(endpoints.count==1 || endpoints.map{$0.0}==["A","B"]) &&
            endpoints.allSatisfy { virtual[$0.0]==$0.1 }
        let match=tag=="directDMA" && ids==["0x111","0x112"] && (standard || returnB)
        encodedOrigin=tag
        displayOrigin=match ? "simulation":tag
        evidence=match ? "virtualBindingsAndRegistryIDs":tag=="fixture" ? "fixtureTag":"fileOnly"
        simulated=match || tag=="fixture"
        cards=endpoints.map{$0.0}
        registryIDs=endpoints.map{$0.1}
        bindings=ids
    }
}

/// SD200F01 stores two analog references from one board. Preserve every
/// physical DMA frame (including discarded split bytes) for audit. The
/// SHA-256 values detect damage and do not establish acquisition provenance.
protocol FullCaptureSource:Codable {
    var provenance:FullRecordProvenance {get}
    static var fileMarker:String { get }
    func audit(replay:Bool) throws -> FullAnalogAudit
    func edgePreview(_ retained:Data) -> FullEdgeReadout?
}

extension FullAnalogSource:FullCaptureSource {
    var provenance:FullRecordProvenance {FullRecordProvenance(source,[table],bindings)}
    static var fileMarker:String { "SD200F01" }
    func audit(replay:Bool) throws -> FullAnalogAudit { try FullAnalogAudit(self,replay:replay) }
    func edgePreview(_ retained:Data) -> FullEdgeReadout? {
        FullEdgeReadout(retained,source:self)
    }
}

typealias FullAnalogFile = FullCaptureFile<FullAnalogSource>

/// A source supplies its own marker, receipt checks, and visual measurements.
/// File framing, canonical metadata and physical page checks stay identical.
struct FullCaptureFile<Source:FullCaptureSource> {
    static var marker:String { Source.fileMarker }
    static var headerSize:Int { 65536 }
    static var size:Int { byteCount(FullAnalogAudit.pages) }
    private static func byteCount(_ pages:Int)->Int { headerSize+pages*FullAnalogAudit.size }
    private static var allowedDepths:[InputDepth] { marker=="SD200B01" ? [.four,.eight,.sixteen]:marker=="SD200I01" ? InputDepth.allCases:marker=="SD200M01" ? [.two,.four,.eight,.sixteen]:[.two] }
    static var pageSize:Int { 120000 }
    static var pages:Int { (FullAnalogRecord.groups+pageSize-1)/pageSize }
    static var referencePage:Int { 1+PXIeDepthPre/pageSize }
    static var invalid:ScopeError { FullAnalogSource.invalid }

    struct Header: Codable {
        let source: Source
        let summary: FullAnalogAudit.Summary

        func bytes() throws -> Data {
            let encoder=JSONEncoder()
            encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
            let data=try encoder.encode(self)
            guard data.count <= headerSize-48 else { throw invalid }
            var output=Data(marker.utf8)
            var size=UInt64(data.count).littleEndian
            withUnsafeBytes(of:&size) { output.append(contentsOf:$0) }
            output.append(contentsOf:SHA256.hash(data:data))
            output.append(data)
            output.append(Data(count:headerSize-output.count))
            return output
        }

        static func decode(_ header:Data) throws -> Self {
            guard header.count==headerSize, header.prefix(8)==Data(marker.utf8),
                  header.startIndex==0 else { throw invalid }
            let count=FullAnalogAudit.words(header,8,1)[0]
            guard count>0,count<=headerSize-48 else { throw invalid }
            let data=header.subdata(in:48..<(48+Int(count)))
            guard Data(SHA256.hash(data:data))==header[16..<48] else { throw invalid }
            let decoded=try JSONDecoder().decode(Self.self,from:data)
            // Reject duplicate, unknown, noncanonical and trailing fields.
            guard try decoded.bytes()==header else { throw invalid }
            return decoded
        }
    }

    let url: URL
    let source: Source
    let report: FullAnalogAudit.Summary
    let records: [FullAnalogRecord]
    let edges: [FullEdgeReadout?]
    let levels:CenteredLevels?
    let returnResponse:ReturnResponse?
    private let retained: [Data]
    private let digest: Data
    private let opened:FullRecordInput.Identity
    var sourceDigest:Data { digest }

    static func open(_ url:URL) throws -> Self {
        let file=try FullRecordInput(url)
        let layouts:[FullReadLayout]=marker==ManualSource.fileMarker ? [.regular,.legacyPair,.segmented,.pair]:[.regular]
        guard allowedDepths.contains(where:{ depth in
            layouts.contains { $0.allows(depth) && file.count==headerSize+$0.bodyBytes(depth) }
        }) else { throw invalid }
        let header=try Header.decode(file.read(headerSize))
        var audit=try header.source.audit(replay:true)
        guard let depth=InputDepth(rawValue:audit.records.count),audit.layout.allows(depth),
              file.count==headerSize+audit.layout.bodyBytes(depth) else {throw invalid}
        let observe=SD200ReadStage.observer
        let card=observe == nil ? "":header.source.provenance.cards.first ?? ""
        try observe?(.pages(card,0,audit.totalPages))
        for i in 0..<audit.totalPages {
            let size=audit.layout.pageBytes(at:i)
            try autoreleasepool {try audit.accept(file.read(size))}
            try observe?(.pages(card,i+1,audit.totalPages))
        }
        let (summary,retained)=try audit.result()
        guard header.summary==summary else { throw invalid }
        var levels=try (header.source as? any CenteredCapture).map {
            try CenteredLevels($0,retained,audit.records,summary.dataSHA256)
        }
        if header.source.provenance.displayOrigin=="simulation" { levels?.simulated=true }
        let response=try (header.source as? ReturnSource).map {
            try ReturnResponse($0,retained,summary.physicalReads)
        }
        return Self(url:url,source:header.source,report:summary,records:audit.records,
                    edges:retained.map { header.source.edgePreview($0) },levels:levels,returnResponse:response,
                    retained:retained,digest:try file.finish(),opened:file.identity)
    }

    /// Create a private sibling temporary and hard-link only after all
    /// checks and acknowledgement. A pre-existing destination is never
    /// modified, even if it appears between preflight and publication.
    static func write(to url:URL, source:Source, preview:FullReadMonitor?=nil,
                      read:(Int) throws -> Data, commit:() throws -> Void) throws -> FullAnalogAudit.Summary {
        var published=false
        defer { if !published { preview?.invalidate() } }
        let manager=FileManager.default
        guard url.isFileURL,!manager.fileExists(atPath:url.path) else { throw invalid }
        var audit=try source.audit(replay:false)
        let temp=url.deletingLastPathComponent().appendingPathComponent(".sd200-"+UUID().uuidString)
        let fd=temp.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
        }
        guard fd>=0 else { throw invalid }
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {
            try? handle.close()
            try? manager.removeItem(at:temp)
        }
        try handle.seek(toOffset:UInt64(headerSize))
        for sequence in 1...audit.totalPages {
            try autoreleasepool {
                let page=try read(sequence)
                try audit.accept(page)
                try handle.write(contentsOf:page)
                if let preview { audit.preview(preview) }
            }
        }
        let (summary,_)=try audit.result()
        let header=try Header(source:source,summary:summary).bytes()
        guard let depth=InputDepth(rawValue:audit.records.count),audit.layout.allows(depth),
              try handle.offset()==headerSize+audit.layout.bodyBytes(depth) else { throw invalid }
        try handle.seek(toOffset:0)
        try handle.write(contentsOf:header)
        try handle.synchronize()
        try commit()
        try manager.linkItem(at:temp,to:url)
        published=true
        return summary
    }

    private func check() throws -> FullRecordInput.Identity {
        let file=try FullRecordInput(url)
        guard file.identity.size==opened.size else {throw Self.invalid}
        try file.hashRemaining()
        guard try file.finish()==digest else {throw Self.invalid}
        return file.identity
    }

    /// One read-only operation over the immutable samples. The callback
    /// cannot retain its reader. Verify every physical byte both before
    /// and after the operation, including padding and split-frame tails.
    /// A change prevents publication of the index or a successful audit.
    func withVerifiedPages<Result>(_ body:(_ read:(Int,Int)throws->(first:Int,columns:[[Int16]]))throws->Result) throws -> Result {
        let before=try check()
        let result=try body { n,i in
            let page=try samples(n,slot:i,stepView:false)
            return (page.first,page.columns)
        }
        guard try check()==before else {throw Self.invalid}
        return result
    }

    struct Page {
        let first: Int
        let columns: [[Int16]]
    }
    func displayPage(_ number:Int,slot:Int,stepView:Bool=false) throws -> Page {
        try FullRecordInput.display(url,identity:opened) {
            try samples(number,slot:slot,stepView:stepView)
        }
    }

    func page(_ number:Int,slot:Int,stepView:Bool=false) throws -> Page {
        guard (1...Self.pages).contains(number),retained.indices.contains(slot) else { throw Self.invalid }
        _=try check()
        return try samples(number,slot:slot,stepView:stepView)
    }

    private func samples(_ number:Int,slot:Int,stepView:Bool) throws -> Page {
        guard (1...Self.pages).contains(number),retained.indices.contains(slot) else {throw Self.invalid}
        let span=FullEdgeReadout.stepWindow
        guard !stepView || (number==Self.referencePage && edges.indices.contains(slot) && edges[slot] != nil &&
                            span.lowerBound>=0 && span.upperBound<=FullAnalogRecord.groups) else { throw Self.invalid }
        let offset=stepView ? span.lowerBound:(number-1)*Self.pageSize
        let n=stepView ? span.count:min(Self.pageSize,FullAnalogRecord.groups-offset)
        var columns=[[Int16]](repeating:[],count:4)
        for i in 0..<4 { columns[i].reserveCapacity(n) }
        retained[slot].withUnsafeBytes { (buf:UnsafeRawBufferPointer) in
            for j in 0..<(4*n) {
                let word=buf.loadUnaligned(fromByteOffset:offset*8+2*j,as:Int16.self)
                columns[j&3].append(Int16(littleEndian:word)>>6)
            }
        }
        return Page(first:offset,columns:columns)
    }
}

