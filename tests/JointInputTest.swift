import Foundation

@main struct JointInputTest {
    static func main() throws {
        let tag=CommandLine.arguments.last!
        let deadline:InputDeadline=tag=="--extended" ? .long:.standard
        let depth:InputDepth=tag=="--sixteen" || deadline == .long ? .sixteen:tag=="--eight" ? .eight:tag=="--four" ? .four:.two
        let slots=depth.rawValue,pages=53*slots
        let format=slots==4 ? "SD200J04":slots==8 ? "SD200J07":"SD200J08"
        let holdoff:InputHoldoff=deadline == .long ? .us10000:slots==8 ? .us5000:slots==4 ? .us2500:tag=="--hold" ? .us20000:.off
        let origin:InputOrigin=slots==16 ? .threeQuarters:slots==8 ? .quarter:slots==4 || tag=="--hold" ? .half:
            InputOrigin.allCases.first { $0 != .standard && tag=="--"+$0.suffix[0] } ?? .standard
        let mixed=CommandLine.arguments.count==4 && slots==2 && (tag=="--mixed" || origin != .standard)
        let path=URL(fileURLWithPath:CommandLine.arguments[1])
        let data=try Data(contentsOf:path,options:.mappedIfSafe)
        let folder=URL(fileURLWithPath:CommandLine.arguments[2])
        let boot=8*depth.jointLayout!.words
        let frontSize=144+PXIeAnalogBytes+CalibrationReport.bytes+128
        var offset=0,rejected=0
        func reject(_ run:() throws -> Void) {
            do {try run();preconditionFailure("bad shared input accepted \(rejected)")}
            catch {rejected+=1}
        }
        func endpoint(_ i:Int,start:Int,span:Int,boot:Int) throws -> PairedAnalogSource.Card {
            let id=UInt64(456+i),card=i==0 ? "A":"B"
            let index=offset+i*frontSize
            func words(_ byte:Int,_ count:Int) -> [UInt64] {
                FullAnalogAudit.words(data,index+byte,count)
            }
            let cal=144+PXIeAnalogBytes,end=cal+CalibrationReport.bytes
            let table=data.subdata(in:(index+cal)..<(index+end))
            var meta=[UInt64(PXIeStampAPI),id,0,16384,UInt64(CalibrationReport.bytes),8,50000,7,63,23,0,0,0,0,0,0]
            for (j,r) in [(3,CalibrationReport.external),(5,CalibrationReport.internalTable)] {
                meta[10+j]=UInt64(table[r].reduce(UInt16(0),{$0 &+ UInt16($1)}))*65537
            }
            let report=try CalibrationReport(card:card,entry:id,meta:meta) { k,length in
                words(cal+(k-PXIeCalibrationFirst)*length,length/8)
            }
            let preset=words(0,2)
            let second=mixed ? TomicFrontPreset(rangeMV:i==0 ? 50:50000,bandMHz:i==0 ? 175:300):nil
            let first=TomicFrontPreset(rangeMV:Int(preset[0]),bandMHz:Int(preset[1]),second:second)!
            let profile=TomicProfile(report,card:card,registryID:report.registryID)!.qualified(first)!
            let front=try AnalogReport(test:.front,profile:profile,meta:words(16,16),words:words(144,PXIeAnalogBytes/8))
            let trim=try TomicTrimReport(profile:profile,meta:words(end,16))
            let raw=FullAnalogAudit.words(data,start+i*span,boot/8)
            return .init(table:report,front:front,trim:trim,words:raw)
        }
        if tag=="--plans" {
            // Decode both bootstraps on every pair, including the 2-record
            // marker and the rare 20 ms holdoff. Do not create a DMA file.
            let output=URL(fileURLWithPath:CommandLine.arguments[2])
            let encoder=JSONEncoder()
            encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
            var first:PairedAnalogSource?
            var records=Data()
            var full=0,stopped=0
            for wait in [InputDeadline.medium,.long] {
                for d in [InputDepth.two,.four,.eight,.sixteen] {
                    let length=d.jointLayout!.words*8
                    for h in InputHoldoff.allCases where h.fits(d,deadline:wait) {
                        for pos in InputOrigin.allCases {
                            for n in 0...d.rawValue {
                                try autoreleasepool {
                                    let start=offset+2*frontSize
                                    precondition(start+2*length<=data.count)
                                    let a=try endpoint(0,start:start,span:length,boot:length)
                                    let b=try endpoint(1,start:start,span:length,boot:length)
                                    let source=PairedAnalogSource(source:"fixture",bindings:nil,a:a,b:b)
                                    let proof=try source.check(allowExpiry:true)
                                    precondition(proof.input?.records==n && proof.input?.deadline==wait)
                                    precondition(proof.input?.depth==d && proof.input?.holdoff==h && proof.input?.origin==pos)
                                    let complete=n==d.rawValue
                                    precondition(proof.input?.expired==(!complete) && proof.recordsA.count==(complete ? n:0))
                                    precondition(proof.recordsB.count==proof.recordsA.count)
                                    if complete {full+=1} else {
                                        precondition(a.words[24]==0 && b.words[75]==0)
                                        stopped+=1
                                    }
                                    if let cached=first {
                                        for (x,y) in [(a,cached.a),(b,cached.b)] {
                                            precondition(x.table==y.table && x.front==y.front && x.trim==y.trim)
                                        }
                                    } else {
                                        first=source
                                        records.append(try encoder.encode(source))
                                        records.append(10)
                                    }
                                    records.append(try encoder.encode([a.words,b.words]))
                                    records.append(10)
                                    offset=start+2*length
                                }
                            }
                        }
                    }
                }
            }
            precondition(offset==data.count && full==144 && stopped==976)
            try records.write(to:output,options:.withoutOverwriting)
            print("Shared hardware wait headers:",full,"complete,",stopped,"no-DMA stops")
            return
        }
        for n in 0...slots {
            let start=offset+2*frontSize
            let span=boot+(n==slots ? 128+FullAnalogAudit.pages*slots/2*FullAnalogAudit.size:0)
            let a=try endpoint(0,start:start,span:span,boot:boot)
            let b=try endpoint(1,start:start,span:span,boot:boot)
            let source=PairedAnalogSource(source:"fixture",bindings:nil,a:a,b:b)
            let checks=try source.check(allowExpiry:true)
            if slots>2 {
                precondition(source.sharedDeadline==deadline && checks.input?.deadline==deadline)
                precondition(source.inputDepth==depth && source.slots==slots && source.format==format)
                precondition(!source.sharedBurst && source.fixedInput && source.sharedOrigin==origin && source.sharedHoldoff==holdoff)
                precondition(checks.input?.depth==depth && checks.input?.records==n && checks.input?.expired==(n<slots))
                precondition(checks.recordsA.count==(n==slots ? slots:0) && checks.recordsB.count==checks.recordsA.count)
                let api=UInt64(PXIeStampAPI)
                func mutate(_ card:PairedAnalogSource.Card,_ i:Int,_ change:UInt64)->PairedAnalogSource.Card {
                    var v=card.words
                    v[i]^=change
                    return .init(table:card.table,front:card.front,trim:card.trim,words:v)
                }
                for i in Array(0..<16)+Array((134+5*slots)..<(boot/8)) {
                    reject {_=try PairedAnalogSource(source:"fixture",bindings:nil,a:mutate(a,i,UInt64.max),b:b).check(allowExpiry:true)}
                    reject {_=try PairedAnalogSource(source:"fixture",bindings:nil,a:a,b:mutate(b,i,UInt64.max)).check(allowExpiry:true)}
                }
                for shift in [32,36,40,48,52,57] {
                    let mask=UInt64(1)<<shift
                    reject {_=try PairedAnalogSource(source:"fixture",bindings:nil,a:mutate(a,0,mask),b:mutate(b,0,mask)).check(allowExpiry:true)}
                }
                if deadline != .standard {
                    for (k,mask) in [(32,UInt64(1)<<57),(40,UInt64(1)<<48),(40,UInt64(1)<<60)] {
                        reject {_=try PairedAnalogSource(source:"fixture",bindings:nil,a:mutate(a,k,mask),b:b).check(allowExpiry:true)}
                    }
                    if n<slots {
                        let bound=UInt64(deadline.cursorBound)
                        reject {_=try PairedAnalogSource(source:"fixture",bindings:nil,a:a,b:mutate(b,40,b.words[40]^bound)).check(allowExpiry:true)}
                    }
                }
                let decoder=JSONEncoder()
                decoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
                let head=Array(b.words.prefix(80))+Array(repeating:UInt64(0),count:16)+b.words.dropFirst(96)
                let early=try PairedAnalogSource.fixedReceiver(head,id:"0x1c9",api:api,preset:Int(b.words[12]),preview:true,
                                                              origin:origin,holdoff:holdoff,depth:depth,deadline:deadline)
                precondition(early.count==checks.recordsB.count)
                if deadline != .standard {
                    reject {_=try PairedAnalogSource.fixedReceiver(head,id:"0x1c9",api:api,preset:Int(b.words[12]),
                              preview:true,origin:origin,holdoff:holdoff,depth:depth)}
                }
                reject {_=try PairedAnalogSource.fixedReceiver(head,id:"0x1c9",api:api,preset:Int(b.words[12]),preview:true,
                                                              origin:origin,holdoff:holdoff)}
                reject {_=try PairedAnalogSource.fixedReceiver(b.words,id:"0x1c9",api:api,preset:Int(b.words[12]),preview:true,
                                                              origin:origin,holdoff:holdoff,depth:depth,deadline:deadline)}
                if n<slots {
                    let dest=folder.appendingPathComponent("expiry-\(n).json")
                    try decoder.encode(source).write(to:dest,options:.withoutOverwriting)
                    let read=try PairedAnalogTrial.expiry(dest)
                    precondition(read.a.words==a.words && read.b.words==b.words)
                    precondition(a.words[24]==0 && a.words[25]==0 && b.words[75]==0 && b.words[76]==0)
                    reject {_=try source.check()}
                } else {
                    precondition(b.words[57]>8 && b.words[57]<=4*slots && checks.spacings.count==slots*(slots-1)/2 && checks.sameSpacing)
                    let dest=folder.appendingPathComponent(PairedAnalogTrial.filename)
                    var last=[[UInt64]](repeating:[],count:2)
                    var commits=0
                    let reports=try PairedAnalogFile.write(to:dest,source:source,read:{i,k in
                        precondition(i==commits && k>0 && k<=pages)
                        let pos=start+i*span+boot+(k-1)*FullAnalogAudit.size
                        let page=data.subdata(in:pos..<(pos+FullAnalogAudit.size))
                        if k==pages {last[i]=FullAnalogAudit.words(page,0,16)}
                        return page
                    },commit:{i in
                        let actual=FullAnalogAudit.words(data,start+(i+1)*span-128,16)
                        let id=UInt64(456+i)
                        let expected=try PairedAnalogTrial.commitReceipt(last[i],id:id,fixed:true,origin:origin,holdoff:holdoff,depth:depth,deadline:deadline)
                        precondition(expected==actual && commits==i)
                        reject {_=try PairedAnalogTrial.commitReceipt(last[i],id:id,fixed:true,origin:origin,holdoff:holdoff)}
                        reject {_=try PairedAnalogTrial.commitReceipt(last[i],id:id,burst:true)}
                        reject {_=try PairedAnalogTrial.commitReceipt(last[i],id:id,fixed:true,origin:origin,holdoff:.us20000,depth:depth)}
                        commits+=1
                    })
                    let file=try PairedAnalogFile.open(dest)
                    precondition(file.format==format && file.header.source.slots==slots && file.checks.spacings==checks.spacings)
                    guard let levels=file.pairedLevels else {preconditionFailure()}
                    precondition(commits==2 && levels.count==2 && levels.allSatisfy{$0.slots.count==slots})
                    precondition(reports.count==2 && reports.allSatisfy{$0.seams==687*slots && $0.anchors==slots && $0.deltas.isEmpty})
                    try decoder.encode(levels).write(to:folder.appendingPathComponent("fixed-levels.json"),options:.withoutOverwriting)
                    for i in 0..<slots {
                        let page=try file.page(10,slot:i)
                        precondition(page.columns.count==8)
                    }
                    var wrong=try file.header.bytes()
                    let correct=wrong[7]
                    for version:UInt8 in 49...56 where version != correct {
                        wrong[7]=version
                        reject {_=try PairedAnalogFile.Header.decode(wrong)}
                    }
                    reject {_=try PairedAnalogTrial.expiry(dest)}
                }
                offset=start+2*span
                print("Fixed references",slots,n,checks.recordsA.count,rejected)
                continue
            }
            if n==0 {
                let file=folder.appendingPathComponent(JointInspection.filename)
                func attempt(_ stage:JointInspection.Stage?,_ fixed:Bool=true) throws -> Int {
                    try JointInspection.inspect(in:folder,source:source,choice:fixed ? checks.choice:nil,
                            listener:Int(b.words[12]),origin:origin,holdoff:holdoff) { progress in
                        if let stage {
                            progress=stage
                            throw PairedAnalogSource.invalid
                        }
                        return 76
                    }
                }
                let answer=try attempt(nil)
                precondition(answer==76 && !FileManager.default.fileExists(atPath:file.path))
                reject { _=try attempt(.decode,false) }
                precondition(!FileManager.default.fileExists(atPath:file.path))
                for stage in JointInspection.Stage.allCases {
                    reject { _=try attempt(stage) }
                    let bytes=try Data(contentsOf:file)
                    let diagnostic=try JSONDecoder().decode(JointInspection.Rejection.self,from:bytes)
                    precondition(diagnostic.format==JointInspection.format && !diagnostic.accepted)
                    precondition(diagnostic.stage==stage && diagnostic.choice==checks.choice?.key)
                    precondition(diagnostic.origin==origin.rawValue && diagnostic.holdoff==holdoff.rawValue)
                    precondition(diagnostic.listener==b.words[12])
                    precondition(diagnostic.evidence.a.words==a.words && diagnostic.evidence.b.words==b.words)
                    reject { _=try PairedAnalogTrial.expiry(file) }
                    reject { _=try attempt(stage == .save ? .decode:.save) }
                    let unchanged=try Data(contentsOf:file)
                    precondition(unchanged==bytes)
                    if stage == .decode {
                        try bytes.write(to:folder.appendingPathComponent("test-rejected.json"),options:.withoutOverwriting)
                    }
                    try FileManager.default.removeItem(at:file)
                }
                print("Rejected handoffs preserved at all ten inspection stages without overwrite")
            }
            precondition(checks.recordsA.count==(n==2 ? 2:0) && checks.recordsB.count==checks.recordsA.count)
            precondition(source.sharedOrigin==origin && checks.input?.origin==origin)
            precondition(TomicInputRoute.valid(0x46,0x6000f,version:188))
            precondition(!TomicInputRoute.valid(0x46,0,version:188))
            precondition(a.words[62]==0 && a.words[63]==0x0006000f00200148)
            precondition(a.words[56]==((n==1 || origin.before==659984) ? 0x0006000f00000046:0x46))
            for (index,bit) in [(56,1),(56,32),(62,0),(62,32),(63,0),(63,32),(64,0)] {
                var changed=a.words
                changed[index]^=1<<bit
                if n==2 && index==56 {changed[46]=changed[56]}
                let bad=PairedAnalogSource.Card(table:a.table,front:a.front,trim:a.trim,words:changed)
                reject { _=try PairedAnalogSource(source:"fixture",bindings:nil,a:bad,b:b).check(allowExpiry:true) }
            }
            precondition(source.sharedHoldoff==holdoff && checks.input?.holdoff==holdoff)
            precondition((checks.recordsA+checks.recordsB).allSatisfy({$0.origin==origin}))
            if n==2 {
                precondition(checks.sameSpacing && checks.recordsB.allSatisfy({$0.timing==nil}))
                for record in checks.recordsB {
                    precondition(record.first+origin.before==Int(record.reference-record.start)*8)
                }
            }
            precondition(checks.input?.records==n && checks.input?.expired==(n<2))
            let positions=mixed ? TomicPosition(-2,1,acMask:1,loadMask:2)!:TomicPosition(-2,3,acMask:1,loadMask:1)!
            let high=positions.localKey(preset:a.front.preset!.field,version:a.table.version)!&0xfff0000
            let keys=mixed ? [512,544,high|547|(2<<10)]:[512,12,93913600]
            precondition(checks.source==nil && checks.listener==nil && checks.choice?.key==keys[n])
            if n==2 {precondition(checks.choice?.held==positions)}
            let held=mixed ? (n==0 ? .zero:TomicPosition(0,-2,acMask:2,loadMask:1)!):
                [TomicPosition.zero,TomicPosition(-1,-4,acMask:1,loadMask:1)!,TomicPosition(2,-1,acMask:2,loadMask:2)!][n]
            precondition(source.listenerPosition==held)
            let rx=TomicProfile(b.table,card:"B",registryID:b.table.registryID)!.qualified(b.front.preset)!
            let bound=held.listenerKey(preset:rx.testPresetField,version:rx.version)!
            precondition((held.listenerKey(preset:rx.testPresetField,version:144) != nil)==(!mixed && n==0))
            if mixed {
                precondition(held.listenerKey(preset:rx.testPresetField,version:152)==nil)
                precondition(b.words[73] != 0 && b.words[74] != 0 && b.words[73] != b.words[74])
                let args=checks.choice!.arguments+held.listenerArguments+origin.suffix+holdoff.suffix
                let settings=PairedAnalogTrial.inputSettings(args,preset:a.front.preset!)
                precondition(settings?.0==checks.choice && settings?.1==held && settings?.2==origin && settings?.3==holdoff)
                if holdoff != .off {
                    precondition(PairedAnalogTrial.inputSettings(args,preset:a.front.preset!,version:177)==nil)
                    precondition(PairedAnalogTrial.inputSettings(args+holdoff.suffix,preset:a.front.preset!)==nil)
                }
                if origin != .standard {
                    precondition(PairedAnalogTrial.inputSettings(args,preset:a.front.preset!,version:164)==nil)
                    precondition(PairedAnalogTrial.inputSettings(args+origin.suffix,preset:a.front.preset!)==nil)
                    precondition(PairedAnalogTrial.inputSettings(args+["arm1"],preset:a.front.preset!)==nil)
                }
            }
            if n<2 {
                let x=a.words,y=b.words
                precondition(x[52]<=y[66] && y[67]<=y[62] && y[62]<=y[63] && y[63]<=y[77])
                precondition(y[77]<=x[60] && x[60]<=x[20] && x[21]<=y[78] && (1...80).contains(x[61]))
                func wrongTime(_ i:Int,_ value:UInt64,sender:Bool) {
                    var w=sender ? x:y
                    let c=sender ? a:b
                    w[i]=value
                    let bad=PairedAnalogSource.Card(table:c.table,front:c.front,trim:c.trim,words:w)
                    reject {_=try PairedAnalogSource(source:"fixture",bindings:nil,a:sender ? bad:a,b:sender ? b:bad).check(allowExpiry:true)}
                }
                wrongTime(60,y[77]-1,sender:true)
                wrongTime(60,x[20]+1,sender:true)
                wrongTime(61,0,sender:true)
                wrongTime(61,81,sender:true)
                wrongTime(62,y[67]-1,sender:false)
                wrongTime(62,y[63]+1,sender:false)
                wrongTime(63,y[77]+1,sender:false)
                wrongTime(63,0,sender:false)
            } else {
                precondition(a.words[60]==0 && a.words[61]==0 && b.words[62]==0 && b.words[63]==0)
            }
            let load=bound>>26
            if load != 0 {
                let active=UInt64(0xc03^load)
                precondition(b.words[44]&0xffff_ffff==active && b.words[69]&0xffff_ffff==active &&
                             (b.words[87]>>16)&65535==active && b.words[87]>>48==0xc03)
                for (j,shift) in [(44,0),(69,0),(87,16),(87,48),(143,0)] {
                    var altered=b.words
                    altered[j]^=UInt64(load)<<shift
                    let changed=PairedAnalogSource.Card(table:b.table,front:b.front,trim:b.trim,words:altered)
                    reject {_=try PairedAnalogSource(source:"fixture",bindings:nil,a:a,b:changed).check(allowExpiry:true)}
                }
            }
            var preview=b.words
            for j in 80..<96 {preview[j]=0}
            let records=try PairedAnalogSource.fixedReceiver(preview,id:b.table.registryID,api:rx.api,preset:bound,preview:true,origin:origin,holdoff:holdoff)
            precondition(records.count==checks.recordsB.count)
            for other in InputHoldoff.allCases where holdoff != other {
                reject { _=try PairedAnalogSource.fixedReceiver(preview,id:b.table.registryID,api:rx.api,preset:bound,preview:true,origin:origin,holdoff:other) }
            }
            for other in InputOrigin.allCases where origin != other {
                reject { _=try PairedAnalogSource.fixedReceiver(preview,id:b.table.registryID,api:rx.api,preset:bound,preview:true,origin:other,holdoff:holdoff) }
                var w=b.words
                w[0]=other.jointWord(rx.api,closed:n==2)
                w[5]=UInt64(other.lead)
                w[6]=UInt64(other.trail)
                w[7]=UInt64(other.before)
                w[8]=UInt64(other.after)
                let changed=PairedAnalogSource.Card(table:b.table,front:b.front,trim:b.trim,words:w)
                reject {_=try PairedAnalogSource(source:"fixture",bindings:nil,a:a,b:changed).check(allowExpiry:true)}
            }
            if n>0 {
                reject { _=try PairedAnalogSource.fixedReceiver(preview,id:b.table.registryID,api:rx.api,preset:rx.testPresetField,preview:true,origin:origin,holdoff:holdoff) }
                for k in [12,73,74] {
                    var bad=preview
                    bad[k]^=65536
                    reject { _=try PairedAnalogSource.fixedReceiver(bad,id:b.table.registryID,api:rx.api,preset:bound,preview:true,origin:origin,holdoff:holdoff) }
                }
            }
            reject { _=try PairedAnalogSource.fixedReceiver(b.words,id:b.table.registryID,api:rx.api,preset:bound,preview:true,origin:origin,holdoff:holdoff) }
            reject { _=try PairedAnalogSource(source:"directDMA",bindings:nil,a:a,b:b).check(allowExpiry:true) }
            reject { _=try PairedAnalogSource(source:"fixture",bindings:nil,a:b,b:a).check(allowExpiry:true) }
            for i in 0...1 {
                let c=i==0 ? a:b
                for j in c.words.indices where c.words[j] != UInt64.max {
                    var w=c.words
                    w[j]=UInt64.max
                    let bad=PairedAnalogSource.Card(table:c.table,front:c.front,trim:c.trim,words:w)
                    reject {
                        _=try PairedAnalogSource(source:"fixture",bindings:nil,a:i==0 ? bad:a,b:i==1 ? bad:b)
                            .check(allowExpiry:true)
                    }
                }
            }
            let dest=folder.appendingPathComponent(n==2 ? "input-AB.pxjoint":"expiry-\(n).json")
            if n<2 {
                reject {_=try source.check()}
                reject {
                    _=try PairedAnalogFile.write(to:dest,source:source,read:{_,_ in fatalError()},commit:{_ in fatalError()})
                }
                precondition(!FileManager.default.fileExists(atPath:dest.path))
                let encoder=JSONEncoder()
                encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
                let raw=try encoder.encode(source)
                try raw.write(to:dest,options:.withoutOverwriting)
                let expired=try PairedAnalogTrial.expiry(dest)
                precondition(expired.a.words==a.words && expired.b.words==b.words)
                let other=folder.appendingPathComponent("noncanonical-\(n).json")
                try (raw+Data([10])).write(to:other,options:.withoutOverwriting)
                reject {_=try PairedAnalogTrial.expiry(other)}
                reject {_=try PairedAnalogFile.open(dest)}
            } else {
                let reads=FullAnalogAudit.pages
                var last=[[UInt64]](repeating:[],count:2)
                var commits=0
                func page(_ i:Int,_ k:Int)->Data {
                    let pos=start+i*span+boot+(k-1)*FullAnalogAudit.size
                    return data.subdata(in:pos..<(pos+FullAnalogAudit.size))
                }
                let reports=try PairedAnalogFile.write(to:dest,source:source,read:{ i,k in
                    precondition(i==commits)
                    let d=page(i,k)
                    if k==reads {last[i]=FullAnalogAudit.words(d,0,16)}
                    return d
                },commit:{ i in
                    let actual=FullAnalogAudit.words(data,start+(i+1)*span-128,16)
                    let expected=try PairedAnalogTrial.commitReceipt(last[i],id:UInt64(456+i),fixed:true,origin:origin,holdoff:holdoff)
                    for other in InputHoldoff.allCases where other != holdoff {
                        reject {_=try PairedAnalogTrial.commitReceipt(last[i],id:UInt64(456+i),fixed:true,origin:origin,holdoff:other)}
                    }
                    for other in InputOrigin.allCases where other != origin {
                        reject {_=try PairedAnalogTrial.commitReceipt(last[i],id:UInt64(456+i),fixed:true,origin:other,holdoff:holdoff)}
                    }
                    precondition(actual==expected && commits==i)
                    reject {_=try PairedAnalogTrial.commitReceipt(last[i],id:UInt64(456+i))}
                    commits+=1
                })
                let file=try PairedAnalogFile.open(dest)
                guard let sender=file.senderLevels, let listener=file.listenerLevels else {preconditionFailure()}
                precondition(file.pairedLevels==[sender,listener])
                let encoder=JSONEncoder()
                encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
                try encoder.encode(file.pairedLevels).write(to:folder.appendingPathComponent("fixed-levels.json"),options:.withoutOverwriting)
                reject {_=try PairedAnalogTrial.expiry(dest)}
                precondition(file.format=="SD200J02" && file.edges.allSatisfy{$0==nil} && file.checks.sameSpacing)
                precondition(sender.card=="A" && sender.rangeMV==1000 && sender.coupling==["AC","DC"])
                if mixed {
                    precondition(sender.rangesMV==[1000,50] && sender.bandsMHz==[300,175])
                    precondition(sender.impedanceOhms==[1000000,50] && sender.bandwidthMHz==[300,175])
                    precondition(sender.requestedOffsetMV==[-62.5,1.5625] && listener.requestedOffsetMV==[0,-3125])
                    precondition(sender.comparator?.input==1 && sender.comparator?.requestedMV==1)
                    precondition(sender.comparator?.rising==false && sender.comparator?.requestedHysteresisMV==2.5)
                    precondition(listener.rangesMV==[5000,50000] && listener.bandsMHz==[20,300])
                    precondition(listener.coupling==["DC","AC"] && listener.impedanceOhms==[50,1000000])
                    precondition(listener.bandwidthMHz==[20,300] && listener.comparator==nil)
                } else {
                precondition(sender.impedanceOhms==[50,1000000] && sender.bandwidthMHz==[500,300])
                precondition(sender.requestedOffsetMV==[-62.5,93.75] && listener.requestedOffsetMV==[6.25,-3.125])
                precondition(sender.comparator?.requestedMV==0 && sender.comparator?.input==0)
                precondition(listener.coupling==["DC","AC"] && listener.impedanceOhms==[1000000,50])
                precondition(listener.bandwidthMHz==[175,175])
                precondition(listener.card=="B"  && listener.comparator==nil && listener.rangeMV==100 && listener.bandMHz==175)
                }
                precondition(sender.slots.count==2 && listener.slots.count==2 && reports.count==2 && commits==2)
                precondition(reports.allSatisfy{$0.deltas.isEmpty && $0.seams==1374 && $0.anchors==2})
                for slot in 0...1 {
                    let frame=try file.page(FullAnalogFile.referencePage,slot:slot)
                    precondition(frame.columns.count==8)
                    for i in 0..<4 {
                        let x=sender.slots[slot].lanes[i]
                        precondition(x.crossings==(i/2==(mixed ? 1:0) ? 1:nil))
                        precondition(listener.slots[slot].lanes[i].crossings==nil)
                    }
                }
                var bad=try file.header.bytes()
                bad[7]=49
                reject {_=try PairedAnalogFile.Header.decode(bad)}
                reject { _=try PairedAnalogFile.write(to:dest,source:source,read:page,commit:{_ in fatalError()}) }
            }
            offset=start+2*span
            print("Shared receiver",n,checks.recordsA.count,rejected)
        }
        precondition(offset==data.count)
        if slots>4 {print("Shared fixed input",slots,"expiries",2*pages,"verified pages",rejected,"rejected changes");return}
        if slots==4 {print("Four shared inputs: 4 clean expiries, 424 verified pages, \(rejected) rejected mutations");return}
        print("Shared inputs: both clean expiries, four records, 212 pages and \(rejected) rejected changes")
    }
}
