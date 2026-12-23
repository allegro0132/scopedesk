import Foundation
import CryptoKit
import Darwin

/// Read-only display of the floating point output. Never materialize a
/// recording, clock receipt or reusable calibration from an exported index.
struct DeskPhaseArchive:Sendable {
    typealias Level=DeskAperture.Level
    typealias Display=ScopeFrame.FIRDisplay
    private typealias DSP=InterleaveDSP
    private typealias File=DeskAperture.Arrays.File

    private struct Segment:Decodable,Sendable {
        let segment,firstGroup,groups:Int
        let appliedDelayPS:Double
        let fifthShares:[Double]?
        let railCounts:[Int]
    }
    private struct Report:Decodable,Sendable {
        let format,acquisitionMode,fileSHA256,referenceSHA256:String
        let controlSHA256:String?
        let inputs:[String]
        let nominalHz,referenceHz:Double
        let spectralMethod:String?
        let sampleIntervalPS,taps:Int
        let simulated,nominalClock,absoluteDelayVerified,timebaseVerified:Bool
        let segments:[Segment]
        let corrections:[DSP.Pair]
        let thirdHarmonic:DSP.ThirdHarmonic?
        let levels:[Level]?
    }
    private struct Index:Decodable,Sendable {
        let format,dtype,unit:String
        let intervalS:Double
        let report:Report
        let arrays:[File]
    }
    private static var invalid:ScopeError {ScopeError(L("Unable to verify the corrected archive. Keep index.json and all original segment arrays together."))}
    let folder:URL
    let indexHash:String
    private let index:Index
    private let pretrigger:Int
    var slots:Range<Int> {index.arrays.indices}
    var focus:Int {1+pretrigger/FullAnalogFile.pageSize}
    var nominalHz:Double {index.report.nominalHz}
    var inputs:[String] {index.report.inputs}
    var simulated:Bool {index.report.simulated}
    var displays:[Display] {
        Level.choices(index.report.levels,inputs:inputs,control:index.report.controlSHA256,simulated:simulated)
    }
    static func folder(for url:URL)->URL? {
        if url.pathExtension.lowercased()=="pxphase" {return url}
        let root=url.deletingLastPathComponent()
        return root.pathExtension.lowercased()=="pxphase" && url.lastPathComponent=="index.json" ? root:nil
    }

    private static func isHash(_ s:String)->Bool {
        s.utf8.count==64 && s.utf8.allSatisfy{(48...57).contains($0) || (97...102).contains($0)}
    }
    private static func checkLevels(_ r:Report) throws {
        guard let levels=r.levels else {return}
        guard levels.map(\.input)==r.inputs else {throw invalid}
        for l in levels {
            guard !l.voltageVerified,isHash(l.tableSHA256),(0...65535).contains(l.offsetDAC),
                  l.mvPerCode>0,l.mvPerCode<(r.inputs.count==2 ? 10:100),
                  abs(l.tableZeroMV)<(r.inputs.count==2 ? 1000:100000) else {throw invalid}
            if r.inputs.count==2 {
                guard !r.simulated,l.declaredProbeFactor==10,let q=l.openSegmentsCode,q.count==4,
                      q.allSatisfy({abs($0)<511}),q.max()!-q.min()!<=2,
                      let avg=l.openMeanCode,abs(q.reduce(0,+)/4-avg)<1e-9 else {throw invalid}
            } else {
                guard l.openMeanCode==nil,l.openSegmentsCode==nil,l.declaredProbeFactor==nil else {throw invalid}
            }
        }
    }
    private static func validate(_ index:Index) throws -> Int {
        let r=index.report,n=r.inputs.count,total=FullAnalogRecord.groups
        let pulse=r.spectralMethod==PulsePilot.method
        let version=pulse ? "4":r.thirdHarmonic?.fifth != nil ? "3":r.thirdHarmonic==nil ? "1":"2"
        guard index.format=="SD200-FIR-"+version,r.format=="ScopeDesk.Interleave."+version,
              index.dtype=="<f4",index.unit=="ADC code",index.intervalS==4e-10,
              r.acquisitionMode=="fullRate",r.nominalClock,!r.timebaseVerified,!r.absoluteDelayVerified,
              r.sampleIntervalPS==400,r.taps==2*DSP.radius+1,
              isHash(r.fileSHA256),isHash(r.referenceSHA256),
              pulse ? n==2 && !r.simulated && r.thirdHarmonic==nil && r.nominalHz==PulsePilot.hz && r.referenceHz==PulsePilot.hz :
                  (2e6...500e6).contains(r.nominalHz) && abs(r.referenceHz/r.nominalHz-1)<0.025,
              [1,2,4,8,16].contains(index.arrays.count),index.arrays.count==r.segments.count,
              Display.codes.accepts(r.inputs,simulated:r.simulated),
              r.corrections.count==n,r.corrections.allSatisfy(\.valid) else {throw invalid}
        if n==2 {
            guard r.inputs==["A0","B1"],index.arrays.count==4,let quiet=r.controlSHA256,isHash(quiet)
            else {throw invalid}
        } else if r.controlSHA256 != nil {throw invalid}
        if let high=r.thirdHarmonic {
            if let fifth=high.fifth,!fifth.valid(baseHz:high.fundamentalHz,primary:r.corrections) {throw invalid}
            guard DSP.ThirdHarmonic.supported.contains(high.fundamentalHz),
                  abs(high.fundamentalHz-r.referenceHz)<1e-5,abs(high.frequencyHz/(3*high.fundamentalHz)-1)<0.0001,
                  high.pairs.count==n,zip(r.corrections,high.pairs).allSatisfy({a,b in
                    b.valid && abs(log(a.oddOverEven/b.oddOverEven))<0.015 && abs(a.skewPS-b.skewPS)<5
                  }) else {throw invalid}
        }
        try checkLevels(r)
        var origin:Int?
        for (k,a) in index.arrays.enumerated() {
            let segment=r.segments[k]
            // Rebuild the support and the per-lane limits before using the
            // segment geometry. The fit can shrink differently at each delay.
            let fir=try DSP.Transform(pairs:r.corrections,delayPS:segment.appliedDelayPS,third:r.thirdHarmonic)
            if r.thirdHarmonic?.fifth != nil {
                let computed=fir.filters.compactMap(\.fifthShare)
                guard let saved=segment.fifthShares,saved.count==2*n,computed.count==saved.count,
                      zip(computed,saved).allSatisfy({abs($0-$1)<1e-9 && (0.75...1).contains($1)})
                else {throw invalid}
            } else if segment.fifthShares != nil {throw invalid}
            let valid=fir.valid(total),sub=a.tdcFractionOfGroup ?? 0
            guard a.file=="segment-\(k+1).npy",a.segment==k+1,segment.segment==a.segment,
                  isHash(a.sha256),a.shape==[2*valid.count,n],
                  segment.firstGroup==valid.lowerBound,segment.groups==valid.count,
                  segment.railCounts.count==2*n,segment.railCounts.allSatisfy({(0...total).contains($0)}),
                  (0..<1).contains(sub),abs(a.firstTimeS)<0.01 else {throw invalid}
            let zero=Double(segment.firstGroup)-sub-a.firstTimeS/8e-10
            let before=Int(zero.rounded())
            guard abs(Double(before)-zero)<1e-7,(0..<total).contains(before),
                  origin==nil || origin==before else {throw invalid}
            origin=before
        }
        guard let origin else {throw invalid}
        return origin
    }

    private static func directory<T>(_ url:URL,_ body:(Int32)throws->T) throws -> T {
        let path=url.standardizedFileURL
        guard url.isFileURL,path.pathExtension.lowercased()=="pxphase",path.path==url.path,
              path.resolvingSymlinksInPath().path==path.path else {throw invalid}
        let dir=Darwin.open(path.path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard dir>=0 else {throw invalid}
        defer { Darwin.close(dir) }
        do {return try body(dir)}
        catch is CancellationError {throw CancellationError()}
        catch {throw invalid}
    }
    private static func member<T>(_ dir:Int32,_ name:String,_ size:ClosedRange<Int>,
                                  _ body:(FileHandle,Int)throws->T) throws -> T {
        let fd=openat(dir,name,O_RDONLY|O_NONBLOCK|O_NOFOLLOW|O_CLOEXEC)
        guard fd>=0 else {throw invalid}
        let f=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? f.close()}
        var st=stat()
        guard fstat(fd,&st)==0,st.st_mode&S_IFMT==S_IFREG,st.st_nlink==1,
              let length=Int(exactly:st.st_size),size.contains(length) else {throw invalid}
        let result=try body(f,length)
        guard try f.seekToEnd()==length else {throw invalid}
        return result
    }
    private static func read(_ f:FileHandle,_ count:Int) throws -> Data {
        guard let data=try f.read(upToCount:count),data.count==count else {throw invalid}
        return data
    }
    private static func manifest(_ dir:Int32) throws -> (json:Data,hash:String) {
        try member(dir,"index.json",1...(2<<20)) { file,size in
            let bytes=try read(file,size)
            return (bytes,SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined())
        }
    }
    /// Check every segment at open. Keep only a page in RAM, and recheck
    /// the whole selected segment on each read, including unit changes.
    static func open(_ folder:URL) throws -> Self {
        try directory(folder) { dir in
            let (data,hash)=try manifest(dir)
            let index=try JSONDecoder().decode(Index.self,from:data)
            let before=try validate(index)
            let expected=Set(index.arrays.map(\.file)+["index.json"])
            let names=Set(try FileManager.default.contentsOfDirectory(atPath:folder.path))
            if names.contains(".DS_Store") {
                try member(dir,".DS_Store",0...(16<<20)) { _,_ in }
            }
            guard names.subtracting([".DS_Store"])==expected else {throw invalid}
            let result=Self(folder:folder,indexHash:hash,index:index,pretrigger:before)
            for file in index.arrays { _=try scan(dir,file,rows:0..<0) }
            return result
        }
    }

    private static func scan(_ dir:Int32,_ a:File,rows:Range<Int>) throws -> Data {
        let stride=4*a.shape[1],length=128+a.shape[0]*stride
        return try member(dir,a.file,length...length) { f,_ in
            let header=try read(f,128)
            guard header==(try DeskAperture.Arrays.header(a.shape)) else {throw invalid}
            var hash=SHA256()
            hash.update(data:header)
            var result=Data(capacity:rows.count*stride)
            let wanted=(rows.lowerBound*stride)..<(rows.upperBound*stride)
            var base=0
            while base<length-128 {
                try Task.checkCancellation()
                let bytes=try read(f,min(1<<20,length-128-base))
                hash.update(data:bytes)
                try bytes.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                    for offset in Swift.stride(from:0,to:raw.count,by:4) {
                        let x=UInt32(littleEndian:raw.loadUnaligned(fromByteOffset:offset,as:UInt32.self))
                        // Bound the IEEE-754 magnitude, including NaN and infinity.
                        guard (x & 0x7fff_ffff)<=Float(4096).bitPattern else {throw invalid}
                    }
                }
                let part=wanted.clamped(to:base..<(base+bytes.count))
                if !part.isEmpty {result.append(bytes[(part.lowerBound-base)..<(part.upperBound-base)])}
                base+=bytes.count
            }
            guard result.count==wanted.count,
                  hash.finalize().map({String(format:"%02x",$0)}).joined()==a.sha256 else {throw invalid}
            return result
        }
    }

    func frame(slot:Int,page:Int,display:Display = .codes) throws -> ScopeFrame {
        guard slots.contains(slot),(1...FullAnalogFile.pages).contains(page),displays.contains(display)
        else {throw Self.invalid}
        let report=index.report,segment=report.segments[slot],a=index.arrays[slot]
        let first=(page-1)*FullAnalogFile.pageSize
        let valid=segment.firstGroup..<(segment.firstGroup+segment.groups)
        let range=valid.clamped(to:first..<(first+FullAnalogFile.pageSize))
        guard !range.isEmpty else {throw Self.invalid}
        let lo=2*(range.lowerBound-segment.firstGroup),count=2*range.count
        let bytes=try Self.directory(folder) { dir in
            guard try Self.manifest(dir).hash==indexHash else {throw Self.invalid}
            return try Self.scan(dir,a,rows:lo..<(lo+count))
        }
        var traces=[String:[Double]]()
        for (k,name) in inputs.enumerated() {
            let scale=try report.levels?[k].coefficients(display) ?? (gain:1.0,offset:0.0)
            let width=inputs.count
            traces[name]=bytes.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                (0..<count).map { i -> Double in
                    let bits=UInt32(littleEndian:raw.loadUnaligned(fromByteOffset:(i*width+k)*4,as:UInt32.self))
                    return Double(Float(bitPattern:bits))*scale.gain+scale.offset
                }
            }
        }
        let start=(Double(range.lowerBound-pretrigger)-(a.tdcFractionOfGroup ?? 0))*8e-10
        let label=L("Corrected export · {0} · segment {1} · page {2}",inputs.joined(separator:" + "),slot+1,page)
        var info=["timingMode":"nominal","simulated":String(simulated),"archiveSHA256":indexHash,
                  "arraySHA256":a.sha256,"originalVerified":"false","hardwareClockAdjusted":"false",
                  "railSamples":String(segment.railCounts.reduce(0,+)),
                  "timeOrigin":a.tdcFractionOfGroup==nil ? "referenceGroup":"analogTDC"]
        try Level.describe(&info,display:display,third:report.thirdHarmonic,levels:report.levels,control:report.controlSHA256)
        let title=display == .codes ? label:label+" · "+display.title
        return try ScopeFrame(channels:inputs,values:traces,unit:display.unit,startS:start,intervalS:4e-10,
                              source:title,first:range.lowerBound*2,
                              metadata:.init(format:"SD200-FIR-NPY",origin:simulated ? "simulation":"export",
                                             record:slot+1,records:slots.count,totalSamples:FullAnalogRecord.groups*2,details:info))
    }
}

struct DeskPhaseSelection:Sendable {
    let archive:DeskPhaseArchive
    var slot,page:Int
    var display:ScopeFrame.FIRDisplay = .codes
    init(_ archive:DeskPhaseArchive) {
        self.archive=archive
        slot=0
        page=archive.focus
    }
    func frame() throws -> ScopeFrame {try archive.frame(slot:slot,page:page,display:display)}
}
