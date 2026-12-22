import Darwin
import Foundation

/// A detached display of the same 408 zero-centre, zero-threshold choices
/// as TomicScreening. It cannot be converted into an acquisition request.
/// Retain the numerical results only, never the table bytes or a client.
struct DeskCalibrationMap: Identifiable, Sendable {
    var id:String { [card,String(version),hash,archived ? "saved":"current"].joined(separator:".") }
    struct Values: Equatable, Sendable {
        let centerDAC,triggerDAC,rearmDAC:Int
        let spanMV,centerMV,stepUV,triggerMV,rearmMV:Double

        init?(_ p:PXIeTomicPlan,rising:Bool) {
            guard let scale=TomicPreviewScale(p), p.highV>p.lowV else {return nil}
            centerDAC=Int(p.offsetDAC)
            triggerDAC=Int(rising ? p.highDAC:p.lowDAC)
            rearmDAC=Int(rising ? p.lowDAC:p.highDAC)
            spanMV=p.actualRange*1000
            centerMV=p.actualOffset*1000
            stepUV=scale.voltsPerCode*1e6
            triggerMV=(rising ? p.highV:p.lowV)*1000
            rearmMV=(rising ? p.lowV:p.highV)*1000
            guard [spanMV,centerMV,stepUV,triggerMV,rearmMV].allSatisfy(\.isFinite) else {return nil}
        }
    }

    struct Cell: Equatable, Sendable {
        let issues:Int
        let values:Values?
    }

    struct Row: Sendable {
        let ohm,bandMHz:Int
        let ac:Bool
        let cells:[Int:Cell]

        init(_ p:TomicProfile,input:Int,rising:Bool,ohm:Int,ac:Bool,band:Int) {
            self.ohm=ohm
            self.ac=ac
            bandMHz=band
            var draft=TomicProfile.Choice(input:input,ohm:ohm,ac:ac,bandMHz:band,rising:rising)
            var result=[Int:Cell]()
            for range in draft.ranges {
                draft.rangeMV=range
                let mask=draft.issues(p)
                let values=mask==0 ? Values(draft.plan(p),rising:rising):nil
                result[range]=Cell(issues:mask,values:values)
            }
            cells=result
        }
    }

    struct Section: Sendable {
        let input:Int
        let rising:Bool
        let rows:[Row]
        let usable:Int
        let total:Int

        init(_ p:TomicProfile,input:Int,rising:Bool) {
            self.input=input
            self.rising=rising
            var list=[Row]()
            for ohm in [1_000_000,50] {
                for ac in [false,true] {
                    for band in [20,175,0] {
                        list.append(Row(p,input:input,rising:rising,ohm:ohm,ac:ac,band:band))
                    }
                }
            }
            rows=list
            total=list.reduce(0){$0+$1.cells.count}
            usable=list.reduce(0){$0+$1.cells.values.filter{$0.values != nil}.count}
        }
    }

    let card,hash:String
    let archived:Bool
    let version:Int
    let sections:[Section]
    static let ranges=TomicProfile.testRanges
    var usable:Int { sections.reduce(0){$0+$1.usable} }
    var total:Int { sections.reduce(0){$0+$1.total} }

    private init(_ profile:TomicProfile,archived:Bool) {
        card=profile.card
        hash=profile.sha256
        version=profile.version
        self.archived=archived
        sections=[0,1].flatMap { input in
            [true,false].map { Section(profile,input:input,rising:$0) }
        }
    }

    static func current(_ profile:TomicProfile,card:String,observation:DeskObservation) -> Self? {
        DeskCalibrationSource.current(profile,card:card,observation:observation).map {
            Self($0.profile,archived:$0.archived)
        }
    }

    static func recorded(_ profile:TomicProfile) -> Self {Self(profile,archived:true)}

    static func saved(_ data:Data,card:String) -> Self? {
        DeskCalibrationSource.saved(data,card:card).map {Self($0.profile,archived:true)}
    }

    static func saved(_ url:URL,card:String) -> Self? {
        DeskCalibrationSource.saved(url,card:card).map {Self($0.profile,archived:true)}
    }
}

/// Both the channel grid and the separate TRIG comparator use these checks.
/// A table from a file always stays historical, even if its hash matches.
struct DeskCalibrationSource:Sendable {
    let profile:TomicProfile
    let archived:Bool
    private init(_ profile:TomicProfile,_ archived:Bool) {
        self.profile=profile
        self.archived=archived
    }

    static func current(_ profile:TomicProfile,card:String,observation:DeskObservation) -> Self? {
        guard let status=observation.trusted, let item=status.card(card),
              profile.card==card, profile.registryID==item.identity,
              profile.version==SD200Target.versionNumber, let target=try? SD200Target(status),
              card=="A" ? target.tables>=1 : card=="B" && target.tables==2 else {return nil}
        return Self(profile,false)
    }

    static func saved(_ data:Data,card:String) -> Self? {
        guard data.count<=131072,let report=try? JSONDecoder().decode(CalibrationReport.self,from:data),
              let profile=TomicProfile(report,card:card,registryID:report.registryID,use:.edgeArchive)
        else {return nil}
        return Self(profile,true)
    }

    static func saved(_ url:URL,card:String) -> Self? {
        guard url.isFileURL,url.pathExtension.lowercased()=="json",!url.path.utf8.contains(0) else {return nil}
        let fd=Darwin.open(url.path,O_RDONLY|O_NONBLOCK|O_NOFOLLOW|O_CLOEXEC)
        guard fd>=0 else {return nil}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? file.close()}
        var s=stat()
        guard fstat(fd,&s)==0,s.st_mode&S_IFMT==S_IFREG,(1...131072).contains(s.st_size),
              let data=try? file.read(upToCount:Int(s.st_size)+1),data.count==s.st_size else {return nil}
        return saved(data,card:card)
    }
}
