import CryptoKit
import Darwin
import Foundation

/// Recalculate the completed slot from the two cards' original events.
/// No host parameter can select an address or an arbitrary DMA extent.
struct DepthSource {
    static let labels = ["A1","A2","B1","B2"]
    static let kept = (PXIeDepthPre + PXIeDepthPost) * 8
    static let tail = kept + 128 - PXIeStreamWindowBytes
    static let invalid = ScopeError("Full-rate deep record timestamp, short window or range mismatch")
    let manifest: Data
    let anchors: [String:Data]
    let label, card, registryID: String
    let registry: UInt64
    let version, slot, firstGroup, referenceGroup, stopBytes, base, anchorSeek: Int
    var api: UInt64 { 0x51600000 + UInt64(version - 5) }
    var anchor: Data { anchors[label] ?? Data() }

    static func load(_ url: URL, label: String) throws -> Self {
        let short = try DMAWindow.open(url,selection:label)
        guard short.sharedIntervalDelta != nil, short.position?.divisor == 1 else {throw invalid}
        let dir = short.manifest.deletingLastPathComponent()
        var data = [String:Data]()
        for name in labels {
            let leaf = "v\(short.version)-\(name.prefix(1))-wave\(name.hasSuffix("2") ? "2" : "").raw"
            data[name] = try boundedFile(dir.appendingPathComponent(leaf),maxMiB:1)
        }
        let record = try boundedFile(short.manifest,maxMiB:1)
        guard Data(SHA256.hash(data:record)) == short.digest else {throw invalid}
        return try Self(short.manifest,record,data,label)
    }

    init(_ url: URL, _ content: Data, _ windows: [String:Data], _ selection: String) throws {
        let (w,id,stop) = try DMAWindow.depthAnchor(url,content,windows,selection)
        guard (82...308).contains(w.version), let pos = w.position, pos.divisor == 1,
              !pos.hasTDC, pos.referenceGroup >= PXIeDepthPre,
              id.hasPrefix("0x"),let entry = UInt64(id.dropFirst(2), radix:16),
              entry > 0,id == "0x"+String(entry,radix:16) else {throw Self.invalid}
        let origin = pos.referenceGroup - PXIeDepthPre
        let start = origin / 16 * 128
        guard start + Self.tail + PXIeStreamWindowBytes <= stop, stop <= PXIeCrossStride,
              (origin*8-start == 0 || origin*8-start == 64),
              pos.seekBytes == start+(PXIeDepthPre-1024)*8 else { throw Self.invalid }
        manifest=content;anchors=windows;label=selection;registryID=id;registry=entry
        card=w.card;version=w.version;slot=w.record-1
        firstGroup=origin;referenceGroup=pos.referenceGroup;stopBytes=stop
        base=start;anchorSeek=pos.seekBytes
    }

    func sequence(_ batch: Int) -> Int { 1 + slot * PXIeDepthBatches + batch }
    func seek(_ i: Int) -> Int { base + min(i * PXIeStreamBlockBytes, Self.tail) }
    func overlap(_ i: Int) -> Int { i == 0 ? 0 : seek(i-1)+PXIeStreamWindowBytes-seek(i) }
    func skip(_ i: Int) -> Int { i == 0 ? firstGroup*8-base : 0 }
    func keep(_ i: Int) -> Int {
        let end = i+1 == PXIeDepthCount ? firstGroup*8 + Self.kept : seek(i+1)
        return end - seek(i) - skip(i)
    }
}

struct DepthReport: Codable, Equatable {
    let origin, card, registryID: String
    let probeVersion, record, firstGroup, referenceGroup, stopBytes: Int
    let pretriggerGroups, posttriggerGroups, groups, retainedBytes, dmaBytes: Int
    let frames, batches, overlaps, anchorComparisons, maxMasterUS, totalMasterUS: Int
    let manifestSHA256, anchorSHA256, framesSHA256, retainedSHA256: String
    let commonReference, calibrated, timebaseVerified, physicalChannelsVerified, skewCalibrated: Bool
    var label: String {card + String(record)}
    func checkRegistry(_ fields:[String:Int],closed:Bool) -> Bool {
        let slot=record-1
        let expected=["DepthSlot":slot,"DepthClosed":closed ? record:slot,"DepthFailure":0,
                      "DepthCompleted":frames,"DepthMatches":overlaps,"DepthAnchor":anchorComparisons,
                      "DepthFirst":firstGroup,"DepthStop":stopBytes,"DepthMaxUS":maxMasterUS,
                      "DepthTotalUS":totalMasterUS,"DepthReady":1,"DepthRestored":1]
        return fields.filter{$0.key.hasPrefix("Depth")}==expected && fields["PCICommand"]==0
    }
}

private enum DepthFormat {
    static let prefix=Data("SD200D01".utf8)
    static let header=131072
    static let batch=PXIeDepthPerBatch*PXIeDepthFrameBytes
    static let bytes=header + batch*PXIeDepthBatches
    static let invalid=ScopeError("Full-rate deep record failed format, integrity or DMA state verification")
    static func hash(_ bytes:Data) -> String {
        SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()
    }
    static func word(_ data:Data,at offset:Int) -> UInt64 {
        data.withUnsafeBytes { UInt64(littleEndian:$0.loadUnaligned(fromByteOffset:offset,as:UInt64.self)) }
    }
    static func headerData(_ source:DepthSource,_ report:DepthReport) throws -> Data {
        let e=JSONEncoder()
        e.outputFormatting=[.sortedKeys]
        let json=try e.encode(report)
        var body=json
        body.append(source.manifest)
        for name in DepthSource.labels {
            guard let anchor=source.anchors[name],anchor.count==PXIeWaveBytes else {throw invalid}
            body.append(anchor)
        }
        guard 56+body.count<=header else {throw invalid}
        var result=prefix
        for n in [json.count,source.manifest.count] {
            var field=UInt64(n).littleEndian
            withUnsafeBytes(of:&field){result.append(contentsOf:$0)}
        }
        result.append(Data(SHA256.hash(data:body)))
        result.append(body)
        result.append(Data(count:header-result.count))
        return result
    }
    static func readHeader(_ bytes:Data,_ url:URL) throws -> (DepthSource,DepthReport) {
        guard bytes.count==Self.bytes, bytes.prefix(8)==prefix else {throw invalid}
        let n=word(bytes,at:8), m=word(bytes,at:16)
        guard n>0,n<=8192,m>0,m<=UInt64(header),n+m+56+UInt64(PXIeWaveBytes*4)<=UInt64(header)
        else {throw invalid}
        let a=56+Int(n),b=a+Int(m),end=b+4*PXIeWaveBytes
        guard Data(SHA256.hash(data:bytes[56..<end]))==bytes[24..<56],
              !bytes[end..<header].contains(where:{$0 != 0}) else {throw invalid}
        let report=try JSONDecoder().decode(DepthReport.self,from:bytes[56..<a])
        var anchors=[String:Data]()
        for (index,label) in DepthSource.labels.enumerated() {
            let offset=b+index*PXIeWaveBytes
            anchors[label]=bytes.subdata(in:offset..<offset+PXIeWaveBytes)
        }
        let source=try DepthSource(url,bytes.subdata(in:a..<b),anchors,report.label)
        return (source,report)
    }
}

/// Used by the live reader and the standalone archive decoder. DMAWave
/// checks the operation count, gate, masks, credit and ADC format.
struct DepthAudit {
    let source: DepthSource
    private(set) var retained=Data()
    private(set) var frames=0, compared=0, masterMax=0, masterTotal=0
    private var prior=Data(), frameHash=SHA256()
    init(_ source:DepthSource) {
        self.source=source
        retained.reserveCapacity(DepthSource.kept)
    }
    mutating func accept(_ batch:Data) throws {
        guard frames%PXIeDepthPerBatch==0, frames<PXIeDepthCount, batch.count==DepthFormat.batch
        else {throw DepthFormat.invalid}
        for n in 0..<PXIeDepthPerBatch {
            let a=n*PXIeDepthFrameBytes
            try frame(batch.subdata(in:a..<a+PXIeDepthFrameBytes))
        }
        frameHash.update(data:batch)
    }
    private mutating func frame(_ bytes:Data) throws {
        let i=frames, s=source, offset=s.seek(i), left=s.skip(i), keep=s.keep(i)
        let overlap=s.overlap(i), batch=i/PXIeDepthPerBatch
        let v=(0..<40).map {DepthFormat.word(bytes,at:$0*8)}
        func packed(_ a:Int,_ b:Int)->UInt64 { UInt64(a) | (UInt64(b)<<32) }
        guard v[0]==packed(i,offset),v[1]==packed(s.slot,s.sequence(batch)),
              v[2]==packed(s.firstGroup,s.referenceGroup),v[3]==packed(s.stopBytes,overlap),
              v[4]==packed(left,keep),v[5]==packed(s.anchorSeek,PXIeDepthCount),
              v[6]==s.api|(UInt64(0x5160d001)<<32),v[7]==s.registry,
              offset+left==s.firstGroup*8+retained.count,offset+PXIeStreamWindowBytes<=s.stopBytes,
              overlap>=0,overlap<PXIeStreamWindowBytes,keep>0,left+keep<=PXIeStreamWindowBytes
        else {throw DepthFormat.invalid}
        let payload=bytes.subdata(in:320..<bytes.count)
        guard i==0 || payload.prefix(overlap)==prior.suffix(overlap) else {
            throw ScopeError("Deep record window \(i+1) does not overlap the previous window correctly")
        }
        let wave=try DMAWave(archive:payload,card:s.card,id:s.registryID,link:Array(v[8..<24]),
                             details:Array(v[24..<40]),record:s.slot+1,stream:true,routedSeek:offset,depth:true)
        guard wave.payloadQualified,wave.slotOffsetBytes==offset,wave.slotStartBytes==s.slot*PXIeCrossStride,
              wave.transferLimit==PXIeStreamWindowBytes else {throw DepthFormat.invalid}
        if offset<=s.anchorSeek && s.anchorSeek+PXIeWaveBytes<=offset+payload.count {
            let j=s.anchorSeek-offset
            guard payload[j..<j+PXIeWaveBytes]==s.anchor else {throw ScopeError("Deep record differs from the existing short window for this segment")}
            compared+=1
        }
        masterMax=max(masterMax,wave.dma.busMasterWindowUS)
        masterTotal+=wave.dma.busMasterWindowUS
        retained.append(payload[left..<left+keep])
        prior=payload
        frames+=1
    }
    func verify(_ receipt:[UInt64],committed:Bool=false) throws {
        let s=source
        guard frames>0 else {throw DepthFormat.invalid}
        let expected=[s.api,s.registry]+[s.slot,frames,s.firstGroup,s.referenceGroup,s.stopBytes,s.base,
            s.anchorSeek,frames-1,compared,masterMax,masterTotal,0,committed ? 1:0,DepthSource.kept].map(UInt64.init)
        guard frames>0,(!committed || frames==PXIeDepthCount),receipt==expected else {throw DepthFormat.invalid}
    }
    func report(_ origin:String) throws -> DepthReport {
        let s=source
        guard frames==PXIeDepthCount,retained.count==DepthSource.kept,compared==1,
              origin=="fixture" || (origin=="directDMA" && s.version>=85)
        else {throw DepthFormat.invalid}
        let all=frameHash.finalize().map{String(format:"%02x",$0)}.joined()
        return DepthReport(origin:origin,card:s.card,registryID:s.registryID,probeVersion:s.version,
            record:s.slot+1,firstGroup:s.firstGroup,referenceGroup:s.referenceGroup,stopBytes:s.stopBytes,
            pretriggerGroups:PXIeDepthPre,posttriggerGroups:PXIeDepthPost,groups:retained.count/8,
            retainedBytes:retained.count,dmaBytes:frames*PXIeStreamWindowBytes,frames:frames,
            batches:PXIeDepthBatches,overlaps:frames-1,anchorComparisons:compared,
            maxMasterUS:masterMax,totalMasterUS:masterTotal,
            manifestSHA256:DepthFormat.hash(s.manifest),anchorSHA256:DepthFormat.hash(s.anchor),
            framesSHA256:all,retainedSHA256:DepthFormat.hash(retained),commonReference:true,
            calibrated:false,timebaseVerified:false,physicalChannelsVerified:false,skewCalibrated:false)
    }
}

struct DepthFile {
    fileprivate(set) var url:URL
    let report:DepthReport
    let samples:Data
    static let pageSize=120000
    var pages:Int {(report.groups+Self.pageSize-1)/Self.pageSize}
    var referencePage:Int {report.pretriggerGroups/Self.pageSize+1}

    static func open(_ url:URL) throws -> Self {
        guard url.isFileURL else {throw DepthFormat.invalid}
        let data=try boundedFile(url,maxMiB:22)
        let (source,report)=try DepthFormat.readHeader(data,url)
        var audit=DepthAudit(source)
        for i in 0..<PXIeDepthBatches {
            let a=DepthFormat.header+i*DepthFormat.batch
            try audit.accept(data.subdata(in:a..<a+DepthFormat.batch))
        }
        guard try audit.report(report.origin)==report else {throw DepthFormat.invalid}
        return Self(url:url,report:report,samples:audit.retained)
    }
    private func requirePeer(_ peer:DepthFile) throws {
        let a=report,b=peer.report
        guard a.card=="A",b.card=="B",a.record==b.record,a.registryID != b.registryID,
              a.origin==b.origin,a.probeVersion==b.probeVersion,a.commonReference,b.commonReference,
              a.manifestSHA256==b.manifestSHA256,a.groups==b.groups,
              a.pretriggerGroups==b.pretriggerGroups,a.posttriggerGroups==b.posttriggerGroups,
              a.referenceGroup-a.firstGroup==b.referenceGroup-b.firstGroup,
              a.retainedBytes==samples.count,b.retainedBytes==peer.samples.count else {
            throw ScopeError("Paired deep records must share a session and segment number and contain one record each from A and B")
        }
    }

    /// An explicit user action can open the other card in the same directory.
    /// It never scans for another session or chooses a different segment.
    func counterpart() throws -> DepthFile {
        let name=(report.card=="A" ? "B":"A")+String(report.record)+".pxdepth"
        let file=try Self.open(url.deletingLastPathComponent().appendingPathComponent(name))
        if report.card=="A" {try requirePeer(file)} else {try file.requirePeer(self)}
        return file
    }

    func page(_ number:Int,peer:DepthFile?=nil) throws -> DepthPage {
        if let peer {
            if report.card=="B" && peer.report.card=="A" {return try peer.page(number,peer:self)}
            try requirePeer(peer)
        }
        guard (1...pages).contains(number) else {throw ScopeError("Deep record page number out of range")}
        let offset=(number-1)*Self.pageSize
        let n=min(Self.pageSize,report.groups-offset)
        var columns=Array(repeating:[Int16](),count:4)
        for i in 0..<4 {columns[i].reserveCapacity(n)}
        samples.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
            for j in 0..<n*4 {
                let v=p.loadUnaligned(fromByteOffset:offset*8+j*2,as:Int16.self)
                columns[j&3].append(Int16(littleEndian:v)>>6)
            }
        }
        if let peer {columns.append(contentsOf:try peer.page(number).columns)}
        return DepthPage(file:self,peer:peer,number:number,firstGroup:report.firstGroup+offset,columns:columns)
    }
    /// Export a validated pair page by page, without staging millions of rows
    /// in RAM. A single link publishes the complete CSV without replacing files.
    func exportPair(_ b:DepthFile,to output:URL) throws {
        try requirePeer(b)
        guard output.isFileURL,!FileManager.default.fileExists(atPath:output.path)
        else {throw ScopeError("Choose a new dual-board CSV filename")}
        let temporary=output.deletingLastPathComponent().appendingPathComponent(".pxdepth-"+UUID().uuidString)
        let fd=Darwin.open(temporary.path,O_CREAT|O_EXCL|O_NOFOLLOW|O_WRONLY|O_CLOEXEC,0o600)
        guard fd>=0 else {throw ScopeError("Could not create the dual-board deep record export")}
        let f=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? f.close();try? FileManager.default.removeItem(at:temporary)}
        for n in 1...pages {
            try autoreleasepool {try f.write(contentsOf:page(n,peer:b).csv(header:n==1))}
        }
        try f.synchronize()
        try f.close()
        guard Darwin.link(temporary.path,output.path)==0 else {throw ScopeError("Dual-board CSV already exists or could not be published")}
    }

    func exportRaw(_ path:URL) throws {
        guard path.isFileURL else {throw DepthFormat.invalid}
        try samples.write(to:path,options:.withoutOverwriting)
    }
}

struct DepthPage {
    let file:DepthFile
    let peer:DepthFile?
    let number,firstGroup:Int
    let columns:[[Int16]]
    var referenceIndex:Int {file.report.referenceGroup-firstGroup}
    // Show precisely the 2048 groups cut from the original short transfer.
    // Keep the pan within this integer bin when it is rounded down by the view.
    var referenceFocus:(zoom:Double,pan:Double)? {
        let n=columns[0].count, first=referenceIndex-1024
        guard n>2048,first>=0,first+2048<=n else {return nil}
        return (Double(n)/2048,min(1,(Double(first)+0.25)/Double(n-2048)))
    }
    var peerGroup:Int? {peer.map{$0.report.referenceGroup-referenceIndex}}
    var label:String {peer == nil ? file.report.label:"AB"+String(file.report.record)}
    func csv(header:Bool=true) -> Data {
        if let peerGroup {
            var text=header ? SharedWindow.header:""
            for i in columns[0].indices {
                text+="\(file.report.record),\(i-referenceIndex),\(firstGroup+i),\(peerGroup+i)"
                for j in 0..<8 {text+=",\(columns[j][i])"}
                text+="\n"
            }
            return Data(text.utf8)
        }
        var text=header ? "sample,L0_signed10,L1_signed10,L2_signed10,L3_signed10\n":""
        for i in columns[0].indices {
            text+="\(firstGroup+i),\(columns[0][i]),\(columns[1][i]),\(columns[2][i]),\(columns[3][i])\n"
        }
        return Data(text.utf8)
    }
}

/// A file is linked into place only after a full independent reread.
/// On any failure the incomplete file is preserved for offline diagnosis.
final class DepthWriter {
    private let partial,final:URL
    private var handle:FileHandle?
    private(set) var audit:DepthAudit
    init(folder:URL,source:DepthSource) throws {
        audit=DepthAudit(source)
        partial=folder.appendingPathComponent(source.label+".depth-incomplete")
        final=folder.appendingPathComponent(source.label+".pxdepth")
        guard folder.isFileURL,!FileManager.default.fileExists(atPath:final.path)
        else {throw ScopeError("Deep record file already exists or its destination is invalid")}
        let fd=Darwin.open(partial.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard fd>=0 else {throw ScopeError("Could not create a temporary deep record file")}
        let f=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        try f.write(contentsOf:Data(count:DepthFormat.header))
        handle=f
    }
    deinit {try? handle?.close()}
    func append(_ data:Data,summary:[UInt64]) throws {
        guard let f=handle else {throw DepthFormat.invalid}
        try f.write(contentsOf:data)
        try audit.accept(data)
        try audit.verify(summary)
    }
    func finish(origin:String,beforePublish:(DepthReport)throws->Void) throws -> DepthFile {
        guard let f=handle else {throw DepthFormat.invalid}
        handle=nil
        defer {try? f.close()}
        let report=try audit.report(origin)
        try f.seek(toOffset:0)
        try f.write(contentsOf:DepthFormat.headerData(audit.source,report))
        try f.synchronize()
        try f.close()
        var file=try DepthFile.open(partial)
        guard file.report==report,file.samples==audit.retained else {throw DepthFormat.invalid}
        try beforePublish(report)
        guard Darwin.link(partial.path,final.path)==0 else {throw ScopeError("Could not publish the deep record. Temporary file retained")}
        try FileManager.default.removeItem(at:partial)
        file.url=final
        return file
    }
}
