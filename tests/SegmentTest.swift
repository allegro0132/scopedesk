import Foundation

/// Drives the exact file writer from segmented_wire.cpp without using IOKit.
/// Keep these private files under *.fixture names, never publish a model run.
@main enum SegmentTest {
    /// A semantic check on a valid digest is separate from the check
    /// that the opened file has not changed during an export.
    static func testReader(_ source:URL) throws {
        let manager=FileManager.default
        let dir=source.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at:dir,withIntermediateDirectories:false)
        defer {try? manager.removeItem(at:dir)}
        let copy=dir.appendingPathComponent("checked.fixture")
        let alias=dir.appendingPathComponent("redirect.fixture")
        try manager.copyItem(at:source,to:copy)
        try manager.createSymbolicLink(at:alias,withDestinationURL:copy)
        let file=try InputFile.open(copy)
        precondition(file.records.count==16)
        var rejected=0
        func invalid(_ body:() throws -> Void) {
            do {try body();preconditionFailure("Changed recording accepted")}
            catch {rejected+=1}
        }
        invalid {_=try InputFile.open(alias)}
        invalid {_=try InputFile.open(dir)}
        let first=try file.page(1,slot:0)
        let last=try file.page(InputFile.pages,slot:15)
        let seen=try file.withVerifiedPages { read in
            let a=try read(1,0)
            let b=try read(InputFile.pages,15)
            precondition(a.columns==first.columns && b.columns==last.columns)
            invalid {_=try read(0,0)}
            invalid {_=try read(1,16)}
            invalid {_=try read(InputFile.pages+1,0)}
            return b.first+b.columns[0].count
        }
        precondition(seen==FullAnalogRecord.groups)
        let handle=try FileHandle(forUpdating:copy)
        defer {try? handle.close()}
        let size=try handle.seekToEnd()
        try handle.seek(toOffset:size-1)
        let byte=try handle.read(upToCount:1)!.first!
        func lastByte(_ b:UInt8) throws {
            try handle.seek(toOffset:size-1)
            try handle.write(contentsOf:Data([b]))
        }
        var entered=false
        invalid {
            try file.withVerifiedPages { read in
                try lastByte(byte ^ 1)
                entered=true
                // Sample arrays always come from the validated snapshot.
                let stable=try read(1,0)
                precondition(stable.columns==first.columns)
            }
        }
        precondition(entered)
        invalid {_=try file.page(1,slot:0)}
        invalid {try file.withVerifiedPages {_ in preconditionFailure("Read changed data")}}
        try lastByte(byte)
        try handle.write(contentsOf:Data([0]))
        invalid {_=try file.page(1,slot:0)}
        try handle.truncate(atOffset:size)
        let restored=try file.page(InputFile.pages,slot:15)
        precondition(restored.columns==last.columns)
        // Same length, same contents, different object during a batch.
        let replacement=dir.appendingPathComponent("replacement.fixture")
        try manager.copyItem(at:source,to:replacement)
        var swapped=false
        invalid {
            try file.withVerifiedPages { _ in
                try manager.moveItem(at:copy,to:dir.appendingPathComponent("old.fixture"))
                try manager.moveItem(at:replacement,to:copy)
                swapped=true
            }
        }
        precondition(swapped)
        let other=try FileHandle(forWritingTo:copy)
        try other.truncate(atOffset:size-1)
        try other.close()
        invalid {_=try file.page(1,slot:0)}
        precondition(rejected==11)
        print("16-record reader: first and last pages, full digest, replacement and",rejected,"rejections")
    }

    static func main() throws {
        let dir=URL(fileURLWithPath:CommandLine.arguments[1])
        if CommandLine.arguments.count==3 && CommandLine.arguments[2]=="long-sixteen" {
            try autoreleasepool {try test(.sixteen,.standard,dir,hold:.us10000,deadline:.long)}
            return
        }
        if CommandLine.arguments.count==3 && CommandLine.arguments[2]=="wait" {
            try autoreleasepool {try test(.one,.standard,dir,deadline:.medium)}
            try autoreleasepool {try test(.two,.standard,dir,deadline:.long)}
            return
        }
        if CommandLine.arguments.count==3 && CommandLine.arguments[2]=="reader" {
            try testReader(dir.appendingPathComponent("segments-16.fixture"))
            return
        }
        if CommandLine.arguments.count>=3 && CommandLine.arguments[2]=="series" {
            precondition(CommandLine.arguments.count<=4)
            let d=CommandLine.arguments.count==4 ? InputDepth(rawValue:Int(CommandLine.arguments[3])!)!:.two
            try series(dir,d)
            return
        }
        for d in InputDepth.allCases {
            for o in InputOrigin.allCases {
                for id in [d.success,d.expiry] {
                    let marker=FullAnalogAudit.packed(PXIeStampAPI,o.marker(id))
                    precondition(InputDepth(marker:marker)==d && InputOrigin(marker:marker)==o)
                    for n in 0...7 {
                        for flag in [false,true] {
                            let raw=o.marker(id)|(n<<4)|(flag ? 128:0)
                            let word=FullAnalogAudit.packed(PXIeStampAPI,raw)
                            let valid=n<=4 && (!flag || ((1...3).contains(n) && id==d.expiry))
                            precondition((InputDepth(marker:word)==d)==valid)
                            precondition((InputOrigin(marker:word)==o)==valid)
                            if n>0 || flag {
                                let old=FullAnalogAudit.packed(0x5160009b,raw)
                                precondition(InputOrigin(marker:old)==nil && InputDepth(marker:old)==nil)
                            }
                        }
                    }
                    if o != .standard {
                        let old=FullAnalogAudit.packed(0x51600098,o.marker(id))
                        precondition(InputOrigin(marker:old)==nil && InputDepth(marker:old)==nil)
                    }
                }
            }
            precondition(InputDepth(marker:FullAnalogAudit.packed(PXIeStampAPI,d.success+1024))==nil)
            for code in 1...15 {
                let maximum=d == .one || d == .sixteen ? 0:d == .two ? 4:d == .four ? 3:2
                for base in [d.success,d.expiry] {
                    let id=base | (code<<16)
                    let tag=FullAnalogAudit.packed(PXIeStampAPI,id)
                    precondition((InputDepth(marker:tag)==d)==(code<=maximum))
                    precondition(InputDepth(marker:FullAnalogAudit.packed(0x516000a1,id))==nil)
                    if code<=maximum {
                        let hold=InputHoldoff(rawValue:code)!
                        let ticks=UInt64(hold.ticks)
                        let refs=(0..<d.rawValue).map { UInt64($0)*ticks+952 }
                        precondition(hold.matches(refs))
                        var early=refs
                        early[early.count-1]-=1
                        precondition(!hold.matches(early))
                    }
                }
            }
        }
        if CommandLine.arguments.count==3 && CommandLine.arguments[2]=="renew16" {
            try test(.sixteen,.quarter,dir)
            return
        }
        if CommandLine.arguments.count==3 && CommandLine.arguments[2]=="sixteen" {
            try test(.sixteen,.standard,dir)
            return
        }
        for (d,o) in [(InputDepth.one,InputOrigin.standard),(.four,.standard),(.eight,.standard),(.sixteen,.standard),
                      (.one,.quarter),(.two,.half),(.four,.threeQuarters)] {
            try autoreleasepool {try test(d,o,dir)}
        }
        try autoreleasepool {try test(.two,.half,dir,hold:.us10000)}
    }
    static func series(_ dir:URL,_ d:InputDepth) throws {
        let path=dir.appendingPathComponent("series4.bin")
        let bytes=try Data(contentsOf:path,options:.mappedIfSafe)
        var cursor=0,rejections=0
        func words(_ n:Int)->[UInt64] {
            defer {cursor+=8*n}
            return FullAnalogAudit.words(bytes,cursor,n)
        }
        func reject(_ body:() throws ->Void) {
            do {try body();preconditionFailure("unexpected series acceptance \(rejections)")} catch {rejections+=1}
        }
        let i=d == .eight ? 1:0,card=i==0 ? "A":"B"
        let table=try CalibrationReport(card:card,entry:UInt64(456+i),meta:words(16)) { _,n in words(n/8) }
        let base=TomicProfile(table,card:card,registryID:table.registryID)!
        let trim=try TomicTrimReport(profile:base,meta:words(16))
        let other=TomicFrontPreset(rangeMV:i==1 ? 2000:20000,bandMHz:i==1 ? 175:20)!
        let preset=TomicFrontPreset(rangeMV:i==1 ? 50000:50,bandMHz:300,second:other)!
        let profile=base.qualified(preset)!
        let front=try AnalogReport(test:.front,profile:profile,meta:words(16),words:words(PXIeAnalogBytes/8))
        let version=table.version
        func source(_ values:[UInt64])->InputSource {
            InputSource(source:"directDMA",table:table,front:front,trim:trim,bindings:["0x111","0x112"],receipt:values)
        }
        var previous:UInt64=0
        let o:InputOrigin,h:InputHoldoff
        switch d {
        case .one:(o,h)=(.quarter,.off)
        case .two:(o,h)=(.half,.us10000)
        case .four:(o,h)=(.threeQuarters,.us10000)
        case .eight:(o,h)=(.half,.us5000)
        case .sixteen:(o,h)=(.standard,.off)
        }
        let padding=48+5*d.rawValue
        let legacy=d == .two ? 167:266
        var lastPage:Data?
        for round in 1...4 {
            try autoreleasepool {
                let v=words(d.receiptWords),start=cursor,header=Array(v.prefix(16))
                let capture=source(v),choice=capture.choice!
                let args=choice.arguments+d.suffix+o.suffix+h.suffix+["series"+String(round)]
                let parsed=InputDepth.parse(args,preset:preset,version:version)!
                precondition(parsed.1 == d && parsed.2 == o && parsed.3==round && parsed.4 == h && parsed.5)
                precondition(InputDepth.parse(args,preset:preset,version:legacy)==nil)
                for suffix in ["series0","series5","series01","arm1","1r","series"] {
                    precondition(InputDepth.parse(args+[suffix],preset:preset)==nil)
                }
                let w=InputWait(marker:v[0])!
                precondition(w.number==round && w.series && !w.canWait && w.repeated==(round>1))
                precondition(w.prefix==((UInt64(0xa5f0+round)<<48)|h.prefix))
                let audit=try capture.audit(replay:false)
                precondition(audit.records.count==d.rawValue && v[padding]&((1<<61)-1)==previous)
                precondition(v[padding]>>61==([2,4].contains(round) ? d.retainedCode:0))
                let old=FullAnalogAudit.packed(0x51600000+legacy-5,Int(v[0]>>32))
                precondition(InputDepth(marker:old)==nil && InputOrigin(marker:old)==nil)
                if round>1 {
                    precondition(audit.records[0].start>=previous+170001)
                    for badPrior in [UInt64(0),160000,audit.records[0].start-UInt64(max(170001,o.trail))+1,
                                     audit.records[0].start,previous|(6<<61),previous|(7<<61)] {
                        var bad=v
                        bad[padding]=badPrior
                        reject {_=try source(bad).audit(replay:true)}
                    }
                }
                let beforeDepth = rejections
                for other in InputDepth.allCases where other != d {
                    var bad=v
                    bad[0]=FullAnalogAudit.packed(PXIeStampAPI,w.tag(o.marker(other.success)))
                    precondition(InputDepth(marker:bad[0]) != d)
                    reject {_=try source(bad).audit(replay:true)}
                }
                precondition(rejections == beforeDepth + 4)
                previous=audit.records.last!.reference
                let out=dir.appendingPathComponent("pair-\(round).fixture")
                var committed=0
                func block(_ n:Int)->Data {
                    let a=start+(n-1)*FullAnalogAudit.size
                    return bytes.subdata(in:a..<(a+FullAnalogAudit.size))
                }
                if let stale=lastPage {
                    reject {
                        _=try InputFile.write(to:out,source:capture,read:{n in n==1 ? stale:block(n)},commit:{committed+=1})
                    }
                    let old=previous
                    reject {
                        _=try InputFile.write(to:out,source:capture,read:{ n in
                            var page=block(n)
                            if n==1 {
                                var x=old.littleEndian
                                withUnsafeBytes(of:&x){page.replaceSubrange(112..<120,with:$0)}
                            }
                            return page
                        },commit:{committed+=1})
                    }
                    precondition(!FileManager.default.fileExists(atPath:out.path) && committed==0)
                }
                lastPage=block(1)
                let summary=try InputFile.write(to:out,source:capture,read:block,commit:{committed+=1})
                precondition(committed==1 && summary.pages==53*d.rawValue && summary.retainedBytes==21119488*d.rawValue)
                let report=try InputReport.decode(header,profile:profile,choice:choice,transfers:summary.physicalReads)
                precondition(report.series && report.arm==round && !report.canWait && report.canPair==(round<4))
                let opened=try InputFile.open(out)
                precondition(opened.report==summary && opened.source.receipt==v && opened.levels?.slots.count==d.rawValue)
                let json=try JSONEncoder().encode(report)
                try json.write(to:dir.appendingPathComponent("pair-\(round).json"),options:.withoutOverwriting)
                cursor+=d.pages*FullAnalogAudit.size
            }
        }
        // Four mismatched depths per arm, then six stale clocks and two stale pages per rearm.
        precondition(cursor==bytes.count && rejections == 4 * 4 + 3 * (6 + 2))
        print("Four simulated hardware edge captures of",d.rawValue,"records,",4*d.pages,"pages,",4*d.rawValue*10559744,"codes,",rejections,"rejections")
    }
    static func test(_ d:InputDepth,_ o:InputOrigin,_ dir:URL,hold:InputHoldoff = .off,deadline:InputDeadline = .standard) throws {
        let count=d.rawValue,i=d == .eight ? 1:0,card=i==0 ? "A":"B"
        let name=String(count)+(o == .standard ? "":"-"+String(o.rawValue))+(hold == .off ? "":"-h")
        let stem=deadline == .standard ? name:"wait"+String(deadline.us/1000)
        let target:Int?=d == .two ? nil:count
        let code:Int?=o == .standard ? nil:o.rawValue
        let attempt=o == .standard ? 0:o.rawValue+1
        let bytes=try Data(contentsOf:dir.appendingPathComponent("\(stem).bin"),options:.mappedIfSafe)
        let out=dir.appendingPathComponent("segments-\(stem).fixture")
        var cursor=0,rejections=0
        func words(_ n:Int)->[UInt64] {
            defer {cursor+=8*n}
            return FullAnalogAudit.words(bytes,cursor,n)
        }
        func reject(_ f:() throws -> Void,line:UInt=#line) {
            do {try f();preconditionFailure("unexpected acceptance \(rejections) at line \(line)")} catch {rejections+=1}
        }
        let cal=try CalibrationReport(card:card,entry:UInt64(456+i),meta:words(16)) { _,n in words(n/8) }
        let p=TomicProfile(cal,card:card,registryID:cal.registryID)!
        let trim=try TomicTrimReport(profile:p,meta:words(16))
        let other=TomicFrontPreset(rangeMV:i==1 ? 2000:20000,bandMHz:i==1 ? 175:20)!
        let preset=TomicFrontPreset(rangeMV:i==1 ? 50000:50,bandMHz:300,second:other)!
        let profile=p.qualified(preset)!
        let front=try AnalogReport(test:.front,profile:profile,meta:words(16),words:words(PXIeAnalogBytes/8))
        var view=front.published
        view["ProbeVersion"]=cal.version
        let pos=TomicPosition(-2,1,acMask:1<<i,loadMask:1<<i)!
        let high=pos.localKey(preset:preset.field,version:cal.version)!&0xfff0000
        let level=stem=="1-1" ? 0xe008:stem=="4-3" ? 0xe13c:d == .sixteen ? 0xb01c:544
        let choice=SenseChoice(key:high|(i==1 ? 0xa3eb|(2<<10):level|(1<<10)),preset:preset)!
        let value=stem=="1-1" ? "0.125":stem=="4-3" ? "-4.875":d == .sixteen ? "-9.675":i==1 ? "381":"1"
        precondition(choice.arguments[2]==value && SenseChoice.decode(choice.arguments,preset:preset)==choice)
        for h in InputHoldoff.allCases {
            let args=choice.arguments+d.suffix+o.suffix+h.suffix
            precondition((InputDepth.parse(args,preset:preset)?.4==h)==h.fits(d))
            if h != .off {
                precondition(InputDepth.parse(args,preset:preset,version:166)==nil)
                precondition(InputDepth.parse(args+h.suffix,preset:preset)==nil)
                precondition(InputDepth.parse(args+["arm1"]+h.suffix,preset:preset)==nil)
                precondition(h.prefix==UInt64(h.rawValue)<<36)
            }
        }
        for n in 1...4 {
            let args=choice.arguments+d.suffix+o.suffix+["arm"+String(n)]
            let wait=InputWait(n)!
            if d == .sixteen {
                precondition(!wait.supports(d,version:228) && wait.supports(d,version:229))
                precondition(InputDepth.parse(args,preset:preset,version:228)==nil)
                let repeated=choice.arguments+d.suffix+o.suffix+["series"+String(n)]
                precondition(InputDepth.parse(repeated,preset:preset,version:266)==nil)
                precondition(InputDepth.parse(repeated,preset:preset)?.5==true)
                for tag in [d.success,d.expiry] {
                    let bits=wait.tag(o.marker(tag))
                    let old=FullAnalogAudit.packed(0x516000df,bits)
                    let live=FullAnalogAudit.packed(PXIeStampAPI,bits)
                    precondition(InputDepth(marker:old)==nil && InputOrigin(marker:old)==nil)
                    precondition(InputDepth(marker:live)==d && InputOrigin(marker:live)==o)
                }
            }
            let parsed=InputDepth.parse(args,preset:preset)!
            precondition(parsed.0==choice && parsed.1==d && parsed.2==o && parsed.3==n)
            precondition(wait.prefix==UInt64(0xa5e0+n)<<48)
            precondition(InputDepth.parse(args,preset:preset,version:160)==nil)
            precondition(InputDepth.parse(args+wait.suffix,preset:preset)==nil)
        }
        if d == .sixteen {
            precondition(d.prefix==12<<32 && d.prefix != InputHoldoff.us2500.prefix && d.span==33554432)
            precondition(d.pages==848 && d.frames==11024 && d.receiptWords==134)
            precondition(d.localRequest(round:1,version:196)==nil && d.localMarker != d.success)
            for pos in InputOrigin.allCases {
                let args=choice.arguments+["16r"]+pos.suffix
                precondition(InputDepth.parse(args,preset:preset,version:195)==nil)
                let prior=SenseChoice(key:high|544|(1<<10),preset:preset)!
                precondition(InputDepth.parse(prior.arguments+["16r"]+pos.suffix,preset:preset,version:196)?.1==d)
                precondition(InputDepth.parse(args,preset:preset,version:223)==nil)
                precondition(InputDepth.parse(args,preset:preset,version:224)?.0==choice)
                for tag in [d.success,d.expiry] {
                    let old=FullAnalogAudit.packed(0x516000be,pos.marker(tag))
                    precondition(InputDepth(marker:old)==nil && InputOrigin(marker:old)==nil)
                }
            }
        }
        for bad in ["arm0","arm01","arm5","arm","arm-2","arm+2","ARM2"] {
            precondition(InputDepth.parse(choice.arguments+d.suffix+o.suffix+[bad],preset:preset)==nil)
        }
        if level>544 {
            precondition(SenseChoice.decode(choice.arguments,preset:preset,version:158)==nil)
            precondition(SenseChoice(key:choice.key,preset:preset,version:158)==nil)
        }
        func source(_ words:[UInt64])->InputSource {
            InputSource(source:"directDMA",table:cal,front:front,trim:trim,bindings:["0x111","0x112"],receipt:words)
        }
        let expectedLimit:Int?=deadline == .standard ? nil:deadline.us
        if deadline != .standard {
            let args=choice.arguments+d.suffix+o.suffix+hold.suffix+deadline.suffix
            let parsed=InputDepth.parse(args,preset:preset)!
            precondition(parsed.0==choice && parsed.1==d && parsed.2==o && parsed.3==0 &&
                         parsed.4==hold && !parsed.5 && parsed.6==deadline)
            precondition(InputDepth.parse(args,preset:preset,version:268)==nil)
            if hold != .off { precondition(InputDepth.parse(args,preset:preset,version:269)==nil) }
            for n in InputDepth.allCases {
                for option in InputDeadline.allCases {
                    for spacing in InputHoldoff.allCases {
                        let maximum:[Int:Int]
                        switch option {
                        case .standard:maximum=[2:4,4:3,8:2]
                        case .medium:maximum=[2:4,4:4,8:3,16:2]
                        case .long:maximum=[2:4,4:4,8:4,16:3]
                        }
                        let ok=spacing.rawValue<=maximum[n.rawValue,default:0]
                        let request=choice.arguments+n.suffix+o.suffix+spacing.suffix+option.suffix
                        precondition((InputDepth.parse(request,preset:preset) != nil)==ok)
                        precondition(spacing.fits(n,deadline:option)==ok)
                        precondition(spacing.fits(n,deadline:option,version:269)==spacing.fits(n))
                        let w=InputWait(0,holdoff:spacing,deadline:option)!
                        for tag in [n.expiry,n.success] {
                            let header=FullAnalogAudit.packed(PXIeStampAPI,w.tag(o.marker(tag)))
                            precondition((InputDepth(marker:header)==n)==ok)
                        }
                    }
                }
            }
            for opt in ["wait40ms","wait100ms","wait200ms","wait0ms","wait-1ms","series1","arm1"] {
                precondition(InputDepth.parse(args+[opt],preset:preset)==nil)
                precondition(InputDepth.parse(Array(args.dropLast())+[opt]+deadline.suffix,preset:preset)==nil)
            }
        }
        var expiries=[InputReport]()
        for seen in 0..<count {
            let v=words(d.receiptWords)
            precondition(v.dropFirst(16).allSatisfy({$0==0}))
            let x=Array(v.prefix(16))
            let r=try InputReport.decode(x,profile:profile,choice:choice,transfers:0)
            precondition(r.deadline==deadline && r.fields["InputDeadlineUS"]==expectedLimit)
            if deadline != .standard {
                precondition(deadline.expiry.contains(r.waitUS) && r.fields["InputPolls"]==81)
                for k in [0,1,2,3,4,5,6,7] {
                    var fake=x
                    switch k {
                    case 0:fake[0] ^= 1<<57
                    case 1:fake[8] ^= 1<<48
                    case 2:fake[6]=FullAnalogAudit.packed(1,deadline.us-1)
                    case 3:fake[6]=FullAnalogAudit.packed(1,deadline.us+10000)
                    case 4:fake[9]=FullAnalogAudit.packed(deadline.cursorBound,0)
                    case 5:fake[9]=FullAnalogAudit.packed(64,deadline.cursorBound)
                    case 6:fake[0] |= 1<<36
                    default:fake[0] |= 1<<59
                    }
                    reject {_=try InputReport.decode(fake,profile:profile,choice:choice,transfers:0)}
                }
            }
            let eligible=attempt>0 && attempt<4 && seen==0
            precondition(r.arm==attempt && r.canWait==eligible && r.holdoff==hold)
            if eligible {
                for j in [5,9,11,12] {
                    var forged=x
                    if j==9 { forged[j]&=0xffff_ffff }
                    else if j==11 { forged[j]=FullAnalogAudit.packed(3,1) }
                    else { forged[j]^=j==5 ? 1<<32:1 }
                    reject {_=try InputReport.decode(forged,profile:profile,choice:choice,transfers:0)}
                }
            } else {
                var forged=x
                forged[0]|=128<<32
                reject {_=try InputReport.decode(forged,profile:profile,choice:choice,transfers:0)}
            }
            expiries.append(r)
            precondition(r.depth==d && r.origin==o && r.fields["InputOrigin"]==code && r.expired && r.records==seen)
            precondition(r.fields["InputTarget"]==target && r.fields["InputMaster"]==0 && r.fields["InputEventBytes"]==0)
            let row=view.merging(r.fields){_,b in b}
            precondition(r.verified(profile:profile,choice:choice,row:row))
            reject {_=try source(v).audit(replay:true)}
            reject {_=try InputReport.decode(x,profile:profile,choice:choice,transfers:d.frames)}
            var bad=x
            bad[10]=FullAnalogAudit.packed(count,count)
            reject {_=try InputReport.decode(bad,profile:profile,choice:choice,transfers:0)}
        }
        let v=words(d.receiptWords),start=cursor,header=Array(v.prefix(16))
        precondition(start+d.pages*FullAnalogAudit.size==bytes.count)
        let capture=source(v)
        precondition(capture.choice==choice && choice.input==i && choice.rising==(i==0))
        let audit=try capture.audit(replay:false)
        precondition(audit.totalPages==d.pages && audit.records.allSatisfy({$0.depth==d && $0.origin==o}))
        reject {_=try PassiveSource(source:"fixture",table:cal,front:front,receipt:v).audit(replay:true)}
        reject {_=try source(Array(v.dropLast())).audit(replay:true)}
        reject {_=try source(v+[0]).audit(replay:true)}
        for alternate in InputOrigin.allCases where alternate != o {
            var bad=v
            bad[0]=FullAnalogAudit.packed(PXIeStampAPI,alternate.marker(d.success))
            reject {_=try source(bad).audit(replay:true)}
        }
        for index in [0,1,2,3,5,11,31,47,48,48+5*count-1,48+5*count,d.receiptWords-1] {
            var bad=v
            bad[index] ^= index==48 || index==48+5*count-1 ? 1<<61:1
            reject {_=try source(bad).audit(replay:true)}
        }
        for i in [1,2,4,8,16] where i != count {
            var bad=v
            bad[0]=FullAnalogAudit.packed(PXIeStampAPI,InputDepth(rawValue:i)!.success)
            reject {_=try source(bad).audit(replay:true)}
        }
        var bad=v
        bad.swapAt(48,49)
        reject {_=try source(bad).audit(replay:true)}
        reject {_=try InputReport.decode(header,profile:profile,choice:choice,transfers:d.frames-1)}
        reject {_=try InputReport.decode(header,profile:profile,choice:choice,transfers:d.transfers.upperBound+1)}
        if d == .sixteen {
            var early=header
            early[6]=FullAnalogAudit.packed(Int(header[6]&0xffffffff),32213)
            early[8]=FullAnalogAudit.packed(Int(header[8]&0xffffffff),64)
            reject {_=try InputReport.decode(early,profile:profile,choice:choice,transfers:d.frames)}
            precondition(!d.completed(in:32213) && d.completed(in:38000))
        }
        var committed=0
        func block(_ n:Int)->Data {
            let a=start+(n-1)*FullAnalogAudit.size
            return bytes.subdata(in:a..<(a+FullAnalogAudit.size))
        }
        reject {
            _=try InputFile.write(to:out,source:capture,read:{n in block(n==2 ? (count==1 ? 53:54):n)},commit:{committed+=1})
        }
        precondition(!FileManager.default.fileExists(atPath:out.path) && committed==0)
        let summary=try InputFile.write(to:out,source:capture,read:block,commit:{committed+=1})
        precondition(committed==1 && summary.pages==53*count && d.transfers.contains(summary.physicalReads))
        precondition(summary.anchors==count && summary.seams==687*count && summary.deltas.isEmpty)
        precondition(summary.retainedBytes==count*FullAnalogRecord.bytes && summary.dataSHA256.count==count)
        let r=try InputReport.decode(header,profile:profile,choice:choice,transfers:summary.physicalReads)
        precondition(r.depth==d && r.origin==o && r.fields["InputOrigin"]==code && !r.expired && r.records==count && r.fields["InputTarget"]==target)
        precondition(!r.canWait && r.arm==attempt && r.holdoff==hold)
        precondition(r.deadline==deadline && r.fields["InputDeadlineUS"]==expectedLimit)
        if deadline != .standard {
            precondition((40000..<deadline.us).contains(r.waitUS))
            for bit in [0,1,16,36,39,57,58,59] {
                var altered=v
                altered[0] ^= UInt64(1)<<bit
                reject {_=try source(altered).audit(replay:true)}
            }
            for mask in [1<<48,2<<48,UInt64(deadline.period)<<48] {
                var altered=v
                altered[8] ^= mask
                reject {_=try source(altered).audit(replay:true)}
            }
            for depth in InputDepth.allCases {
                for spacing in InputHoldoff.allCases where spacing.fits(depth,deadline:deadline) {
                    let minimum=(330001+(depth.rawValue-1)*max(330001,spacing.ticks)-512+156)/157
                    precondition(depth.completed(in:minimum,deadline:deadline,holdoff:spacing))
                    precondition(!depth.completed(in:minimum-1,deadline:deadline,holdoff:spacing))
                }
            }
            var late=header
            late[6]=FullAnalogAudit.packed(2,deadline.us)
            reject {_=try InputReport.decode(late,profile:profile,choice:choice,transfers:summary.physicalReads)}
        }
        if hold != .off {
            precondition(r.fields["InputHoldoffTicks"]==1562500)
            for (a,b) in zip(audit.records,audit.records.dropFirst()) {
                precondition(b.reference-a.reference==1562500)
            }
            if d == .sixteen {
                precondition(deadline == .long && audit.records[15].reference-audit.records[0].reference==23437500)
                var tooShort=header
                tooShort[6]=FullAnalogAudit.packed(2,148000)
                tooShort[8]=FullAnalogAudit.packed(Int(tooShort[8]&0xffffffff),56|(2500<<16))
                reject {_=try InputReport.decode(tooShort,profile:profile,choice:choice,transfers:summary.physicalReads)}
            }
            var tooLong=v
            tooLong[0]=FullAnalogAudit.packed(PXIeStampAPI,(4<<16)|o.marker(d.success))
            reject {_=try source(tooLong).audit(replay:true)}
        }
        var wrongRX=header
        // From v305 a standalone receiver may start from the idle state
        // left by Live. Only a continuation requires that exact state.
        if attempt<=1 {
            precondition(!InputWait.once.acceptsInitialRX(0x3c076,version:304))
            precondition(InputWait.once.acceptsInitialRX(0x3c076,version:305))
            var afterLive=header
            afterLive[13]=FullAnalogAudit.packed(0x3c076,0x3c076)
            _=try InputReport.decode(afterLive,profile:profile,choice:choice,transfers:summary.physicalReads)
        }
        wrongRX[13]=FullAnalogAudit.packed(attempt>1 ? 2:0x3c077,0x3c076)
        reject {_=try InputReport.decode(wrongRX,profile:profile,choice:choice,transfers:summary.physicalReads)}
        precondition(r.fields["InputEventBytes"]==count*40 && r.fields["InputMaster"]==1)
        let row=view.merging(r.fields){_,b in b}
        precondition(r.verified(profile:profile,choice:choice,row:row))
        for k in r.fields.keys {
            var bad=row
            bad[k]=nil
            precondition(!r.verified(profile:profile,choice:choice,row:bad))
            rejections+=1
        }
        let f=try InputFile.open(out)
        let levels=f.levels!
        precondition(f.report==summary && levels.slots.count==count && f.records.count==count)
        precondition(levels.rangesMV==[preset.rangeMV,preset.range1MV] && levels.comparator?.input==i)
        precondition(levels.bandwidthMHz==(i==1 ? [300,175]:[500,20]))
        precondition(levels.comparator?.requestedMV==choice.levelMV && !levels.voltageVerified)
        for j in f.records.indices {
            let slot=levels.slots[j]
            precondition(slot.record==j+1 && slot.dataSHA256==summary.dataSHA256[j])
            precondition(slot.referenceGroup==slot.firstGroup+o.before)
            let group=try f.page(1+o.before/InputFile.pageSize,slot:j)
            precondition(group.columns.count==4 && group.columns.allSatisfy({$0.count==InputFile.pageSize}))
            let preview=try levels.estimatedPage(group.columns,slot:j,digest:slot.dataSHA256)
            precondition(preview.count==4)
        }
        reject {_=try f.page(InputFile.pages,slot:count)}
        reject {_=try InputFile.write(to:out,source:capture,read:block,commit:{committed+=1})}
        reject {_=try FullAnalogFile.open(out)}
        reject {_=try ManualFile.open(out)}
        precondition(committed==1)
        func save<T:Encodable>(_ kind:String,_ value:T) throws {
            let file=dir.appendingPathComponent("\(kind)-\(stem).json")
            try JSONEncoder().encode(value).write(to:file,options:.withoutOverwriting)
        }
        try save("expired",expiries)
        try save("receipt",InputResult(report:r,recording:f.report))
        try save("levels",levels)
        if d == .sixteen {try testReader(out)}
        print("Segment model",stem,card,summary.pages,"pages",summary.retainedBytes,"bytes",rejections,"rejected changes")
    }
}
