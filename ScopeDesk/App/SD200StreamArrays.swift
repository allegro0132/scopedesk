import Foundation
import CryptoKit
import Darwin

/// Same NPY framing and all-or-nothing folder publication for segmented
/// recordings and decimated streams. Their layouts and metadata differ.
enum SD200ArrayIO {
    // NPY 1.0, row-major signed samples. 10-byte prefix, 118-byte header.
    static func header(_ shape:[Int]) throws -> Data {
        var size=2
        for n in shape {
            guard n>0,size<=(Int.max-128)/n else {throw SD200Recording.invalid}
            size*=n
        }
        let dimensions=shape.map(String.init).joined(separator:", ")
        let dict="{'descr': '<i2', 'fortran_order': False, 'shape': (\(dimensions)), }"
        guard (2...3).contains(shape.count),shape.last==2,dict.utf8.count<118 else {throw SD200Recording.invalid}
        var bytes=Data([0x93,78,85,77,80,89,1,0,118,0])
        bytes.append(contentsOf:dict.utf8)
        bytes.append(Data(repeating:32,count:127-bytes.count))
        bytes.append(10)
        return bytes
    }

    static func write(_ url: URL, body: (FileHandle) throws -> Void) throws {
        let fd = Darwin.open(url.path,O_WRONLY|O_CREAT|O_NOFOLLOW|O_EXCL|O_CLOEXEC,0o600)
        guard fd >= 0 else {throw ScopeError(L("Could not create an array file."))}
        let f = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? f.close() }
        try body(f)
        try f.synchronize()
        try f.close()
    }

    static func publish<Result:Encodable>(_ url:URL, suffix:String, error:ScopeError,
                                        build:(URL)throws->Result) throws -> Result {
        try Task.checkCancellation()
        guard url.isFileURL, url.pathExtension==suffix, url.lastPathComponent.count>1+suffix.count,
              !FileManager.default.fileExists(atPath:url.path) else {throw error}
        let staging=url.deletingLastPathComponent().appendingPathComponent(".sd200-"+UUID().uuidString)
        guard Darwin.mkdir(staging.path,0o700)==0 else {throw error}
        var published=false
        defer { if !published {try? FileManager.default.removeItem(at:staging)} }
        let result=try build(staging)
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        try write(staging.appendingPathComponent("index.json")) { try $0.write(contentsOf:encoder.encode(result)) }
        try Task.checkCancellation()
        guard renamex_np(staging.path,url.path,UInt32(RENAME_EXCL))==0 else {throw error}
        published=true
        return result
    }
}

/// A checked .pxstream or AB.pxduo is the unit of export. Keep the two
/// clocks and both analog paths separate even when the cards share START.
struct SD200StreamArrays: Encodable, Equatable {
    struct Start: Encodable, Equatable {
        let source: String
        let route: String?
        let sourceCard: String?
        let input: Int?
        let rising: Bool?
        let requestedUV: Int?
        let estimate: StreamStartLevels?
    }
    struct Card: Encodable, Equatable {
        let card, registryID, file, frameSHA256, arraySHA256: String
        let shape: [Int]
        let fileBytes, retainedGroups, settlingGroups, physicalReads, logicalWindows: Int
        let referenceSource: String
        let circular, stoppedEarly: Bool
        let front: RingFront?
        let estimates: StreamLevels?
    }
    let format = "SD200A01", dtype = "<i2", unit = "code", layout = "candidate02_13"
    let columns = [[0,2],[1,3]]
    let timebaseVerified = false, voltageVerified = false, calibrated = false
    let physicalChannelsVerified = false, sampleOrderVerified = false, phaseVerified = false
    let independentOrigins = true, firstSample = 0
    let origin: String
    let probeVersion, divisor, nominalIntervalNS: Int
    let start: Start
    let duoManifestSHA256: String?
    let cards: [Card]

    static func header(groups:Int) throws -> Data {
        guard groups>0,groups<=(Int.max-128)/8 else {throw SD200Recording.invalid}
        return try SD200ArrayIO.header([groups*2,2])
    }

    private static var outputError: ScopeError {
        ScopeError(L("Choose a writable folder and a new .pxadc name. Existing files are kept."))
    }

    private static func writeCard(_ file: RingFile, _ levels: StreamLevels?, to folder: URL) throws -> Card {
        let r = file.report
        let prefix = try header(groups:r.groups)
        let name = r.card+".npy"
        var hash = SHA256()
        var size = 0
        try SD200ArrayIO.write(folder.appendingPathComponent(name)) { f in
            func append(_ data: Data) throws {
                try f.write(contentsOf:data)
                hash.update(data:data)
                size += data.count
            }
            try append(prefix)
            // Each retained group contains L0, L1, L2, L3, already in the
            // order of the two candidate rows. Only the alignment changes.
            try file.visitRetained { raw in
                try Task.checkCancellation()
                var samples = raw
                samples.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
                    for j in stride(from:0,to:p.count,by:2) {
                        let word = p.loadUnaligned(fromByteOffset:j,as:Int16.self)
                        let code = Int16(littleEndian:word) >> 6
                        p.storeBytes(of:code.littleEndian,toByteOffset:j,as:Int16.self)
                    }
                }
                try append(samples)
            }
            guard size == prefix.count+8*r.groups, try f.offset() == UInt64(size) else {throw SD200Recording.invalid}
        }
        let digest = hash.finalize().map {String(format:"%02x",$0)}.joined()
        return Card(card:r.card,registryID:r.registryID,file:name,frameSHA256:r.sha256,arraySHA256:digest,
                    shape:[2*r.groups,2],fileBytes:size,retainedGroups:r.groups,settlingGroups:r.settlingGroups,
                    physicalReads:r.frames,logicalWindows:r.logicalWindows,referenceSource:r.referenceSource,
                    circular:r.circular,stoppedEarly:r.stoppedEarly,front:r.front,estimates:levels)
    }

    static func export(_ item: SD200Recording, to url: URL, fixture: Bool = false) throws -> Self {
        guard item.supportsStreamArrays, let selected = item.streamFile,
              selected.report.origin == (fixture ? "fixture":"directDMA") else {throw SD200Recording.invalid}
        return try SD200ArrayIO.publish(url,suffix:"pxadc",error:outputError) { staging in
            try build(item, in:staging)
        }
    }

    private static func build(_ item:SD200Recording, in staging:URL) throws -> Self {
        // Reopen and compare both members, including plans, to the snapshot
        // on screen. Each DMA frame is checked again as the array is written.
        let current = try SD200Recording.open(item.file)
        guard current.supportsStreamArrays, item.streamStart == current.streamStart else {throw SD200Recording.invalid}
        let files: [(RingFile, StreamLevels?)]
        let manifest: String?
        let trigger: Start
        switch (item,current) {
        case (.stream(let old,let prior,_,_),.stream(let f,let values,_,_)):
            guard old.report == f.report, prior == values else {throw SD200Recording.invalid}
            files = [(f,values)]
            manifest = nil
            let edge = f.report.stimulus
            trigger = Start(source:edge.map {$0.passive ? "analogInputEdge":"internalAnalogStep"} ?? "local",
                            route:nil,sourceCard:f.report.card,input:edge?.channel,rising:edge?.rising,
                            requestedUV:edge?.levelUV,estimate:current.streamStart)
        case (.duo(let old,_,let prior,_,_),.duo(let pair,_,let values,_,_)):
            guard old.index == pair.index, old.a.report == pair.a.report, old.b.report == pair.b.report,
                  prior == values, values == nil || values?.count==2 else {throw SD200Recording.invalid}
            files = [(pair.a,values?[0]),(pair.b,values?[1])]
            manifest = try pair.codeReport().manifestSHA256
            let timing = pair.index.timing.start
            let edge = pair.a.report.sharedSetpoint
            let source = edge != nil ? (pair.a.report.sharedStart?.stepped == true ? "internalAnalogStep":"analogInputEdge")
                : (timing == nil ? "independent":"digitalPulse")
            trigger = Start(source:source,route:timing?.route,
                            sourceCard:timing?.source,input:edge?.input,rising:edge?.rising,
                            requestedUV:edge?.levelUV,estimate:current.streamStart)
        default: throw SD200Recording.invalid
        }
        let r = files[0].0.report
        let cards = try files.map { try writeCard($0.0,$0.1,to:staging) }
        let result = Self(origin:r.origin,probeVersion:r.probeVersion,divisor:r.divisor,
                          nominalIntervalNS:r.divisor*2/5,start:trigger,duoManifestSHA256:manifest,cards:cards)
        return result
    }
}

extension SD200Recording {
    var supportsStreamArrays: Bool {
        guard supportsStreamPairs else {return false}
        if case .duo(let pair,_,_,_,_) = self {
            return pair.a.report.hasPairedColumns && pair.b.report.hasPairedColumns
        }
        return true
    }
}
