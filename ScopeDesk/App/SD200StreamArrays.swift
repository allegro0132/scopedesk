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
        guard (shape.count==2 && shape.last==1) || ((2...3).contains(shape.count) && shape.last==2) else {throw SD200Recording.invalid}
        return try numpyHeader(dict)
    }
    static func floatVector(_ count:Int) throws -> Data {
        guard count>0,count<=(Int.max-128)/4 else {throw SD200Recording.invalid}
        return try numpyHeader("{'descr': '<f4', 'fortran_order': False, 'shape': (\(count),), }")
    }
    private static func numpyHeader(_ dict:String) throws -> Data {
        guard dict.utf8.count<118 else {throw SD200Recording.invalid}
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
                                        progress:StreamSaveProgress?=nil,build:(URL)throws->Result) throws -> Result {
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
        try progress?.update(.publishing)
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

    static func header(groups:Int,sampledInput:Int?=nil) throws -> Data {
        guard groups>0,groups<=(Int.max-128)/8 else {throw SD200Recording.invalid}
        guard sampledInput.map({(0...1).contains($0)}) ?? true else {throw SD200Recording.invalid}
        return try SD200ArrayIO.header(sampledInput==nil ? [groups*2,2]:[groups*4,1])
    }

    private static var outputError: ScopeError {
        ScopeError(L("Choose a writable folder and a new .pxadc name. Existing files are kept."))
    }

    /// Reuse one output page. Load relative to the slice, including on
    /// odd byte boundaries, without modifying the evidence in the frame.
    static func unpack(_ raw:Data,into samples:inout Data) throws {
        guard !raw.isEmpty,raw.count%8==0 else {throw SD200Recording.invalid}
        if samples.count != raw.count {samples=Data(count:raw.count)}
        raw.withUnsafeBytes { (input:UnsafeRawBufferPointer) in
            samples.withUnsafeMutableBytes { (output:UnsafeMutableRawBufferPointer) in
                var i=0
                #if _endian(little)
                // Two complete groups per vector. Arithmetic shift preserves
                // negative 10-bit codes. The last group can be unpaired.
                while i+16<=input.count {
                    let words=input.loadUnaligned(fromByteOffset:i,as:SIMD8<Int16>.self)
                    output.storeBytes(of:words &>> 6,toByteOffset:i,as:SIMD8<Int16>.self)
                    i+=16
                }
                #endif
                while i<input.count {
                    let word=input.loadUnaligned(fromByteOffset:i,as:Int16.self)
                    let code=Int16(littleEndian:word) >> 6
                    output.storeBytes(of:code.littleEndian,toByteOffset:i,as:Int16.self)
                    i+=2
                }
            }
        }
    }

    private static func writeCard(_ file: RingFile, _ levels: StreamLevels?, to folder: URL,
                                  progress:StreamSaveProgress?) throws -> Card {
        let r = file.report
        try progress?.update(.writing(r.card,0,r.groups))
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
            var samples=Data()
            try file.visitRetained { raw in
                try Task.checkCancellation()
                try unpack(raw,into:&samples)
                try append(samples)
                try progress?.update(.writing(r.card,(size-prefix.count)/8,r.groups))
            }
            guard size == prefix.count+8*r.groups, try f.offset() == UInt64(size) else {throw SD200Recording.invalid}
        }
        let digest = hash.finalize().map {String(format:"%02x",$0)}.joined()
        return Card(card:r.card,registryID:r.registryID,file:name,frameSHA256:r.sha256,arraySHA256:digest,
                    shape:[2*r.groups,2],fileBytes:size,retainedGroups:r.groups,settlingGroups:r.settlingGroups,
                    physicalReads:r.frames,logicalWindows:r.logicalWindows,referenceSource:r.referenceSource,
                    circular:r.circular,stoppedEarly:r.stoppedEarly,front:r.front,estimates:levels)
    }

    static func export(_ item: SD200Recording, to url: URL, fixture: Bool = false,
                       progress:StreamSaveProgress?=nil) throws -> Self {
        guard item.supportsStreamArrays, let selected = item.streamFile,
              selected.report.origin == (fixture ? "fixture":"directDMA") else {throw SD200Recording.invalid}
        try progress?.begin()
        let prior=SD200ReadStage.observer
        let observer:SD200ReadStage.Observer={ stage in
            try Task.checkCancellation()
            if case .frames(let card,let n,let total)=stage {
                try progress?.update(.checking(card,n,total))
            }
            try prior?(stage)
        }
        return try SD200ReadStage.$observer.withValue(observer) {
            try SD200ArrayIO.publish(url,suffix:"pxadc",error:outputError,progress:progress) { staging in
                try build(item,in:staging,progress:progress)
            }
        }
    }

    private static func build(_ item:SD200Recording,in staging:URL,progress:StreamSaveProgress?) throws -> Self {
        // Reopen and compare both members, including plans, to the snapshot
        // on screen. Each DMA frame is checked again as the array is written.
        let current = try SD200Recording.recheckStream(item)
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
        let cards = try files.map { try writeCard($0.0,$0.1,to:staging,progress:progress) }
        let result = Self(origin:r.origin,probeVersion:r.probeVersion,divisor:r.divisor,
                          nominalIntervalNS:r.divisor*2/5,start:trigger,duoManifestSHA256:manifest,cards:cards)
        return result
    }
}

extension RingFile {
    /// A live RAM capture carries its own evidence. Missing attachments
    /// remain reviewable as raw codes, without offering a doomed export.
    var supportsArrayExport:Bool {
        guard report.hasPairedColumns,ScopeFrame.streamDivisors.contains(report.divisor)
        else {return false}
        if let image {return (report.front != nil)==(image.front != nil)}
        return url.isFileURL
    }
}

extension SD200Recording {
    var supportsStreamArrays: Bool {
        if case .duo(let pair,_,_,_,_) = self {
            return pair.a.supportsArrayExport && pair.b.supportsArrayExport
        }
        return streamFile?.supportsArrayExport==true
    }
}

final class SD200LiveRecording:Sendable {
    struct Manifest:Encodable,Equatable {
        var format="PXIe-5160 rolling ADC 1"
        let file:String
        let receipt:RollingReceipt
        let estimatedScale:[CenteredLevels.Scale]?
        let tableSHA256:String?
        let dtype="<i2"
        let shape:[Int]
        let channels:[String]
        let nominalTiming=true,verifiedVoltage=false
        let arraySHA256:String
        var paired:[Manifest]?=nil

        func withPeer(_ other:Self?) throws -> Self {
            guard paired==nil else {throw RollingMemory.invalid}
            guard let other else {
                guard receipt.launch==nil else {throw RollingMemory.invalid}
                return self
            }
            guard other.paired==nil else {throw RollingMemory.invalid}
            try receipt.validatePair(other.receipt)
            var result=self
            result.format="PXIe-5160 paired rolling ADC 1"
            result.paired=[other]
            return result
        }
    }
    let companion:SD200LiveRecording?
    let memory:RollingMemory
    let receipt:RollingReceipt
    struct Levels:Sendable {
        let scales:[CenteredLevels.Scale]
        let tableSHA256:String
    }
    let scale:Levels?
    let replay:Bool

    init(replay:RollingMemory,receipt:RollingReceipt,scale:Levels?,companion:SD200LiveRecording?=nil) {
        self.memory=replay;self.receipt=receipt;self.scale=scale;self.replay=true
        self.companion=companion
    }
    init(memory:RollingMemory,scale:StreamPreviewScale?,companion:SD200LiveRecording?=nil) throws {
        guard let r=memory.receipt,scale.map({
            $0.card==r.card && $0.registryID==r.registryID && $0.frontKey==PXIeRollingFront &&
            $0.version==r.version && $0.scales.count==2 && $0.scales.map(\.offsetDAC)==r.centers
        }) ?? true else {throw RollingMemory.invalid}
        if let companion {
            guard companion.companion==nil,memory.companion===companion.memory else {throw RollingMemory.invalid}
            try r.validatePair(companion.receipt)
        } else if memory.companion != nil || (r.launch != nil && r.card != "B") {throw RollingMemory.invalid}
        self.companion=companion
        self.memory=memory;self.receipt=r;self.replay=false
        self.scale=scale.map {Levels(scales:$0.scales,tableSHA256:$0.tableSHA256)}
    }
    // A shared-start source may have more than one listener. The enclosing
    // FleetRecording validates the complete set before exposing any track.
    init(fleet memory:RollingMemory,scale:StreamPreviewScale?,peers:[RollingReceipt],plan:FleetPlan) throws {
        _=try FleetRecording.validate(plan,peers)
        guard let r=memory.receipt,peers.contains(r),memory.companion==nil,
              scale.map({$0.card==r.card && $0.registryID==r.registryID && $0.frontKey==PXIeRollingFront &&
                  $0.version==r.version && $0.scales.count==2 && $0.scales.map(\.offsetDAC)==r.centers}) ?? true else {
            throw RollingMemory.invalid
        }
        self.memory=memory
        self.receipt=r
        self.scale=scale.map {Levels(scales:$0.scales,tableSHA256:$0.tableSHA256)}
        companion=nil
        replay=false
    }
    var groups:Int {receipt.retainedBytes/8}
    var allowsEstimate:Bool {scale != nil && (companion==nil || companion?.scale != nil)}
    var cards:String {companion==nil ? receipt.card:"AB"}
    static let pageGroups=262144

    func frame(start:Int,count:Int=pageGroups,estimate:Bool=false,port:Int?=nil) throws -> ScopeFrame {
        let a=try boardFrame(start:start,count:count,estimate:estimate,port:companion==nil ? port:nil)
        guard let companion else {return a}
        try receipt.validatePair(companion.receipt)
        let b=try companion.boardFrame(start:start,count:count,estimate:estimate)
        guard a.channels==b.channels,a.count==b.count,a.first==b.first,a.intervalS==b.intervalS,a.startS==b.startS,
              a.unit==b.unit else {throw RollingMemory.invalid}
        let labels=ScopeFrame.jointStreamLabels(receipt.rate.divisor)
        var values=[String:[Double]]()
        for (i,name) in a.channels.enumerated() {
            values[labels[i]]=a.values[name]
            values[labels[i+2]]=b.values[name]
        }
        var info=a.metadata
        info.details["card"]="AB"
        info.details["liveRoundB"]=String(companion.receipt.round)
        info.details["commonStart"]="PXI_Trig0"
        info.details["relativeDelayVerified"]="false"
        info.details["hardwarePhaseVerified"]="false"
        if estimate {info.details["perCardScale"]="true"}
        info.details["tableSHA256B"]=companion.scale?.tableSHA256
        return try ScopeFrame(channels:labels,values:values,unit:a.unit,startS:a.startS,intervalS:a.intervalS,
                              source:"PXIe-5160 · A + B · Live",first:a.first,metadata:info)
    }

    private func boardFrame(start:Int,count:Int,estimate:Bool,port:Int?=nil) throws -> ScopeFrame {
        guard (0..<groups).contains(start),(1...Self.pageGroups).contains(count),
              !estimate || scale != nil else {throw RollingMemory.invalid}
        let first=receipt.firstGroup+UInt64(start),n=min(count,groups-start)
        let raw=try memory.read(first..<first+UInt64(n))
        let rate=receipt.rate,labels=ScopeFrame.streamPairLabels(rate.divisor)
        var details=["card":receipt.card,"encoding":"signed10","timingMode":"nominal",
                     "firstGroupSinceArm":String(first),"liveRound":String(receipt.round),
                     "retainedGroups":String(groups),"probeVersion":String(receipt.version)]
        let label=port.map {"P"+String($0)} ?? receipt.card
        if let port {
            details["card"]=label
            details["physicalPort"]=String(port)
        }
        ScopeFrame.describeStreamPairs(rate.divisor,in:&details,sampledInput:receipt.sampledInput)
        if let scale {
            details["tableSHA256"]=scale.tableSHA256
            if estimate {details["levelEstimate"]="fixedOffsetTable"}
        }
        var values=[String:[Double]]()
        let samples=receipt.samplesPerGroup
        raw.withUnsafeBytes { (src:UnsafeRawBufferPointer) in
            for i in memory.activeInputs {
                let v=estimate ? scale?.scales[i]:nil
                let gain=v?.mvPerCode ?? 1,zero=v?.zeroMV ?? 0
                var row=[Double](repeating:0,count:n*samples)
                for j in row.indices {
                    let offset=receipt.sampledInput==nil ? 4*j+i*2:2*j
                    let word=src.loadUnaligned(fromByteOffset:offset,as:Int16.self)
                    row[j]=Double(Int16(littleEndian:word)>>6)*gain+zero
                }
                values[labels[i]]=row
            }
        }
        let dt=Double(rate.divisor)/2.5e9
        return try ScopeFrame(channels:memory.activeInputs.map {labels[$0]},values:values,unit:estimate ? ScopeFrame.estimatedMV:"code",
            startS:Double(start*samples)*dt,intervalS:dt,source:"PXIe-5160 · \(label) · Live",
            first:samples*start,metadata:.init(format:"live",origin:replay ? "archive":"SD200",totalSamples:samples*groups,details:details))
    }

    /// Saving is a separate operation on a sealed ring. Copy chronological
    /// pages in bounded space. The original lowest six bits are all zero.
    func export(_ url:URL) throws -> Manifest {
        try SD200ArrayIO.publish(url,suffix:"pxlive",error:RollingMemory.invalid) {folder in
            try writeBoard(folder).withPeer(companion?.writeBoard(folder))
        }
    }

    func writeBoard(_ folder:URL,member:FleetBinding?=nil) throws -> Manifest {
        if let member {
            guard member.valid,receipt.registryID=="0x"+String(member.registryID,radix:16) else {
                throw RollingMemory.invalid
            }
        }
        let name=(member?.label ?? receipt.card)+".npy"
        var hash=SHA256()
        let file=folder.appendingPathComponent(name)
        try SD200ArrayIO.write(file) {handle in
            let header=try SD200StreamArrays.header(groups:groups,sampledInput:receipt.sampledInput)
            try handle.write(contentsOf:header)
            hash.update(data:header)
            var samples=Data()
            for i in stride(from:0,to:groups,by:Self.pageGroups) {
                try Task.checkCancellation()
                let start=receipt.firstGroup+UInt64(i)
                let bytes=try memory.read(start..<start+UInt64(min(groups-i,Self.pageGroups)))
                try SD200StreamArrays.unpack(bytes,into:&samples)
                try handle.write(contentsOf:samples)
                hash.update(data:samples)
            }
            guard try handle.offset()==128+receipt.retainedBytes else {throw RollingMemory.invalid}
        }
        let digest=hash.finalize()
        let verify=try FileHandle(forReadingFrom:file)
        defer {try? verify.close()}
        var readback=SHA256()
        while let bytes=try verify.read(upToCount:2<<20),!bytes.isEmpty {
            try Task.checkCancellation()
            readback.update(data:bytes)
        }
        guard digest==readback.finalize() else {throw RollingMemory.invalid}
        return Manifest(file:name,receipt:receipt,estimatedScale:scale?.scales,
                tableSHA256:scale?.tableSHA256,shape:[receipt.retainedSamples,memory.activeInputs.count],
                channels:ScopeFrame.streamInputLabels(receipt.rate.divisor,sampledInput:receipt.sampledInput),
                arraySHA256:digest.map{String(format:"%02x",$0)}.joined())
    }
}
