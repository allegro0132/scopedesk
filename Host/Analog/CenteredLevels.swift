import Foundation

/// Only sources that held the same offset through all complete slots can
/// adopt this protocol. Step tests change the intercept during acquisition.
protocol CenteredCapture:FullCaptureSource {
    var source:String {get}
    var table:CalibrationReport {get}
    var front:AnalogReport {get}
    var receipt:[UInt64] {get}
    var choice:SenseChoice? {get}
}

extension PassiveSource:CenteredCapture {}
extension InputSource:CenteredCapture {}
extension ManualSource:CenteredCapture {}

/// Calibration-table estimates for raw full-rate columns. The input number
/// describes the internal signal path. It is not a claim of BNC verification.
struct CenteredLevels:Codable,Equatable {
    static var invalid:ScopeError {ScopeError("Fixed zero, range, raw codes or reference events disagree with the calibration table")}
    struct Scale:Codable,Equatable {
        let input:Int
        let columns:[Int]
        let offsetDAC:Int
        let mvPerCode,zeroMV:Double

        func mv(_ code:Int)->Double? {
            guard (-512...511).contains(code) else {return nil}
            return Double(code)*mvPerCode+zeroMV
        }
    }
    struct Comparator:Codable,Equatable {
        let input:Int
        let rising:Bool
        let requestedMV:Double
        let lowDAC,highDAC:Int
        let lowMV,highMV:Double
        let requestedHysteresisMV:Double?
        var activeMV:Double {rising ? highMV:lowMV}
        var rearmMV:Double {rising ? lowMV:highMV}
    }
    struct Lane:Codable,Equatable {
        let column,input:Int
        let minCode,maxCode,atMinRail,atMaxRail:Int
        let sum,sumOfSquares:Int64
        let meanMV,acRMSMV,rmsMV,peakToPeakMV:Double
        let crossings:Int?
        let closestCrossingGroups:Int?
    }
    struct Slot:Codable,Equatable {
        let record,firstGroup,referenceGroup:Int
        let referenceTicks:String
        let dataSHA256:String
        let lanes:[Lane]
    }
    let card,registryID,origin,tableSHA256:String
    // Only present for virtual recordings carrying a native wire tag.
    var simulated:Bool? = nil
    let version,rangeMV,bandMHz:Int
    let coupling:[String]?
    // bandMHz identifies the high-Z preflight. With an active load, the
    // unfiltered bandwidth can differ across inputs during acquisition.
    let impedanceOhms,bandwidthMHz:[Int]?
    let rangesMV,bandsMHz:[Int]?
    let requestedOffsetMV:[Double]?
    let groupsPerSlot,searchRadius:Int
    let physicalChannelsVerified,voltageVerified,timebaseVerified:Bool
    let scales:[Scale]
    let comparator:Comparator?
    let slots:[Slot]
    static let radius=4096

    init(_ capture:any CenteredCapture,_ retained:[Data],_ records:[FullAnalogRecord],_ hashes:[String]) throws {
        let t=capture.table
        let fixture=capture.source=="fixture"
        guard let depth=InputDepth(rawValue:records.count),depth == .two || capture is InputSource || capture is ManualSource ||
              (fixture && capture is PassiveSource && depth.permitsSharedInput(version:t.version)),
              retained.count==records.count,hashes.count==records.count,
              (fixture && capture is PassiveSource) ||
              (capture.source=="directDMA" && (capture is InputSource || capture is ManualSource)),
              capture.receipt.count==(capture is ManualSource ? depth.localWords:depth.receiptWords),
              let profile=TomicProfile(t,card:t.card,registryID:t.registryID,
                    use:.fastArchive(fixture:fixture))?.qualified(capture.front.preset),
              capture.front.verified(against:profile) else {throw Self.invalid}
        let applied:UInt64
        let position:TomicPosition
        let c:Comparator?
        if let manual=capture as? ManualSource {
            let checked=try manual.audit(replay:true)
            guard checked.records.count==records.count,zip(checked.records,records).allSatisfy({ a,b in
                a.first==b.first && a.reference==b.reference && a.start==b.start && b.tdcWord==0
            }) else {throw Self.invalid}
            guard let held=TomicPosition(local:Int(capture.receipt[2]&0xffff_ffff),
                               preset:profile.testPresetField,version:profile.version) else {throw Self.invalid}
            position=held
            applied=capture.receipt[2]>>32
            c=nil
        } else {
            applied=capture.receipt[3]
            guard let choice=capture.choice,let trigger=profile.sensePlan(key:choice.key,archive:true,receiver:true),
                  trigger.lowV.isFinite,trigger.highV.isFinite,trigger.lowV<trigger.highV,
                  Int((applied>>32)&0xffff)==Int(trigger.lowDAC),Int(applied>>48)==Int(trigger.highDAC)
            else {throw Self.invalid}
            position=choice.held
            let center=position.plan(profile,input:choice.input)
            guard trigger.actualOffset==center.actualOffset,trigger.offsetDAC==center.offsetDAC,
                  trigger.actualRange==center.actualRange else {throw Self.invalid}
            c=Comparator(input:choice.input,rising:choice.rising,requestedMV:choice.levelMV,
                         lowDAC:Int(trigger.lowDAC),highDAC:Int(trigger.highDAC),
                         lowMV:trigger.lowV*1000,highMV:trigger.highV*1000,
                         requestedHysteresisMV:choice.hysteresis.requestedMV(rangeMV:choice.rangeMV))
        }
        try self.init(profile:profile,origin:capture.source,position:position,applied:applied,
                      comparator:c,retained:retained,records:records,hashes:hashes)
    }

    /// Only the B receiver has a constant zero during a shared analog edge.
    /// PairedAnalogFile calls this after both cards and every DMA page pass.
    init(listener profile:TomicProfile,origin:String,receipt:[UInt64],
         retained:[Data],records:[FullAnalogRecord],hashes:[String]) throws {
        let paired=receipt.first.flatMap(InputOrigin.shared)
        let deadline=paired?.deadline ?? .standard
        let steps=receipt.first.flatMap(JointStepLayout.init(word:))
        let stimulus=steps != nil,front=steps?.front ?? 80
        let depth:InputDepth=steps?.depth ?? paired?.depth ?? .two
        let count=steps?.words ?? depth.jointLayout?.words ?? 0
        guard profile.card=="B",profile.version>=127,receipt.count==count,
              paired==nil || depth.permitsSharedInput(version:profile.version),
              let shared=records.first?.origin,shared.sharedAvailable(profile.api),
              let holdoff=stimulus ? InputHoldoff.off:InputHoldoff(jointWord:receipt[0]),holdoff.fits(depth,deadline:deadline,version:profile.version),records.count==depth.rawValue,
              zip(records,records.dropFirst()).allSatisfy({holdoff.acceptsReceiver($0.reference,$1.reference)}),
              records.allSatisfy({$0.origin==shared}),
              stimulus ? (shared == .standard && receipt[0]==steps?.word(profile.api) &&
                      receipt[11]==depth.rawValue && receipt[12]==profile.testPresetField &&
                      steps.map({JointSeriesPass.front(receipt,layout:$0,api:profile.api)})==true) :
              ((paired==nil && shared == .standard && receipt[0]==(UInt64(0x5160f102)<<32)|profile.api) ||
               (profile.version>=143 && receipt[0]==shared.jointWord(profile.api,closed:true,holdoff:holdoff,depth:depth,deadline:deadline))),
              "0x"+String(receipt[1],radix:16)==profile.registryID,receipt[2]==3,
              let position=TomicPosition.listener(receipt[front]&0xffff_ffff,preset:profile.testPresetField,version:profile.version),
              receipt[front]>>32==0x5160b127,
              position == .zero || (receipt[0]==shared.jointWord(profile.api,closed:true,holdoff:holdoff,depth:depth,deadline:deadline) && receipt[12]==receipt[front]&0xffff_ffff),
              receipt[front+1]&0xffff_0000_ffff_0000==0,records.allSatisfy({$0.tdcWord==0})
        else {throw Self.invalid}
        // B's receipt dedicates a 32-bit word to each unsigned DAC.
        let codes=(receipt[front+1]&0xffff)|((receipt[front+1]>>32)<<16)
        try self.init(profile:profile,origin:origin,position:position,applied:codes,
                      comparator:nil,retained:retained,records:records,hashes:hashes,listener:true)
    }

    // PXIe-5160 dual-input mode 4 packs undivided records and
    // decimated streams differently. This selects the internal input only,
    // without rearranging the DMA words or assuming aperture order.
    enum Layout {
        case fullRate, decimated
        func input(for column:Int)->Int {self == .fullRate ? column/2:column%2}
        func columns(for input:Int)->[Int] {
            self == .fullRate ? [2*input,2*input+1]:[input,input+2]
        }
    }
    static func conversion(_ profile:TomicProfile,_ position:TomicPosition,_ applied:UInt64,
                           layout:Layout = .fullRate) throws -> [Scale] {
        return try (0...1).map { i -> Scale in
            let center=position.plan(profile,input:i)
            guard center.adc==2*i,let scale=TomicPreviewScale(center),
                  Int(center.offsetDAC)==Int((applied>>(16*i))&0xffff)
            else {throw Self.invalid}
            return Scale(input:i,columns:layout.columns(for:i),offsetDAC:Int(center.offsetDAC),
                         mvPerCode:scale.voltsPerCode*1000,zeroMV:scale.zeroCodeVolts*1000)
        }
    }

    private init(profile:TomicProfile,origin:String,position:TomicPosition,applied:UInt64,
                 comparator c:Comparator?,retained:[Data],records:[FullAnalogRecord],
                 hashes:[String],listener:Bool=false) throws {
        guard ["fixture","directDMA"].contains(origin),let depth=InputDepth(rawValue:records.count),
              depth == .two || (depth == .four && listener && profile.version>=200 && (profile.version>=201 || position == .zero)) ||
                  (listener && profile.version>=264 && (depth == .eight || depth == .sixteen) &&
                   position == .zero && profile.testPresetField==1000 && c==nil) ||
                  (listener && profile.version>=265 && (depth == .eight || depth == .sixteen) && c==nil) ||
                  (depth.rawValue>=4 && !listener && depth.permitsSharedInput(version:profile.version) &&
                   origin=="fixture" && c != nil) ||
                  (!listener && origin=="directDMA" &&
                  (c != nil ? profile.version>=depth.minimumVersion:depth.localAllowed(profile.version))),
              records.allSatisfy({$0.depth==depth}),retained.count==records.count,hashes.count==records.count else {throw Self.invalid}
        let conversion=try Self.conversion(profile,position,applied)
        card=profile.card;registryID=profile.registryID;self.origin=origin;tableSHA256=profile.sha256
        version=profile.version;rangeMV=profile.testRangeMV;bandMHz=profile.testBandMHz
        rangesMV=profile.split ? [profile.range(0),profile.range(1)]:nil
        bandsMHz=profile.split ? [profile.band(0),profile.band(1)]:nil
        requestedOffsetMV=(c==nil && !listener && !profile.split || position.centered) ? nil:
            [position.offsetMV(0,rangeMV:profile.range(0)),position.offsetMV(1,rangeMV:profile.range(1))]
        coupling=position.acMask==0 ? nil:position.coupling
        impedanceOhms=position.loadMask==0 ? nil:position.impedanceOhms
        bandwidthMHz=position.loadMask==0 && !profile.split ? nil:
            (0...1).map {position.bandwidthMHz(profile.band($0))[$0]}
        physicalChannelsVerified=false;voltageVerified=false;timebaseVerified=false
        groupsPerSlot=FullAnalogRecord.groups;searchRadius=c==nil ? 0:Self.radius
        scales=conversion;comparator=c
        let observe=SD200ReadStage.observer
        try observe?(.conversion(profile.card,0,records.count))
        slots=try records.indices.map { i in
            let data=retained[i],event=records[i]
            guard data.count==FullAnalogRecord.groups*8,CalibrationReport.digest(data)==hashes[i]
            else {throw Self.invalid}
            let rows=try data.withUnsafeBytes { (buf:UnsafeRawBufferPointer) in
                try (0...3).map { j in
                    try Self.measure(buf,column:j,scale:conversion[j/2],trigger:c,reference:event.origin.before)
                }
            }
            try observe?(.conversion(profile.card,i+1,records.count))
            return Slot(record:i+1,firstGroup:event.first,referenceGroup:event.first+event.origin.before,
                        referenceTicks:String(event.reference),dataSHA256:hashes[i],lanes:rows)
        }
    }

    /// Apply the two table rows in original word order before any optional
    /// interleave preview. An acquired page always belongs to exactly one slot.
    func estimatedPage(_ raw:[[Int16]], slot:Int, digest:String) throws -> [[Double]] {
        guard slots.indices.contains(slot), slots[slot].record == slot+1,
              slots[slot].dataSHA256 == digest, !voltageVerified, !physicalChannelsVerified,
              !timebaseVerified else {throw Self.invalid}
        return try Self.convert(raw,scales:scales,maxGroups:groupsPerSlot)
    }

    static func convert(_ raw:[[Int16]],scales:[Scale],maxGroups:Int,layout:Layout = .fullRate) throws -> [[Double]] {
        guard scales.count==2,raw.count==4,let n=raw.first?.count,n>0,n<=maxGroups else {throw Self.invalid}
        return try raw.enumerated().map { i,column in
            let input=layout.input(for:i), scale=scales[input]
            guard column.count==n, scale.input==input, scale.columns==layout.columns(for:input),
                  scale.mvPerCode.isFinite, scale.mvPerCode>0, scale.zeroMV.isFinite else {throw Self.invalid}
            return try column.map { code in
                guard let mv=scale.mv(Int(code)), mv.isFinite else {throw Self.invalid}
                return mv
            }
        }
    }

    /// Sum integer codes before scaling, so a flat plateau has exactly zero
    /// AC RMS. For 2,639,936 signed ten-bit samples, n*sum(code²) fits Int64.
    static func measure(_ bytes:UnsafeRawBufferPointer,column:Int,scale:Scale,trigger:Comparator?,reference:Int=PXIeDepthPre) throws -> Lane {
        let count=bytes.count/8
        guard reference>=radius,reference<count-radius,count==FullAnalogRecord.groups,count*8==bytes.count,
              (0..<4).contains(column),scale.input==column/2,scale.columns.contains(column),
              scale.mvPerCode.isFinite,scale.mvPerCode>0,scale.zeroMV.isFinite,
              trigger.map({ $0.lowMV.isFinite && $0.highMV.isFinite && $0.lowMV<$0.highMV }) ?? true
        else {throw invalid}
        @inline(__always) func value(_ i:Int)->Int {
            Int(Int16(littleEndian:bytes.loadUnaligned(fromByteOffset:i*8+column*2,as:Int16.self)))
        }
        var sum:Int64=0,squares:Int64=0,lower=0,upper=0
        var minCode=511,maxCode = -512,badBits=0
        for i in 0..<count {
            let word=value(i)
            badBits |= word
            let k=word>>6
            minCode=min(minCode,k);maxCode=max(maxCode,k)
            sum+=Int64(k);squares+=Int64(k*k)
            if k == -512 {lower+=1}
            if k == 511 {upper+=1}
        }
        guard badBits&63==0 else {throw invalid}
        let n=Int64(count)
        let mean=Double(sum)/Double(n)*scale.mvPerCode+scale.zeroMV
        let variance=n*squares-sum*sum
        let ac=sqrt(Double(variance))/Double(n)*scale.mvPerCode
        let peak=Double(maxCode-minCode)*scale.mvPerCode
        let rms=hypot(ac,mean)
        guard variance>=0,[mean,ac,peak,rms].allSatisfy({$0.isFinite}) else {throw invalid}

        // An independent sampled crossing is a useful comparison only.
        // Do not replace the FPGA timestamp when the comparison is absent.
        var edges:Int?,nearest:Int?
        if let trigger,trigger.input==scale.input {
            var armed=false,hits=0
            let sign=trigger.rising ? 1.0 : -1.0
            let on=sign*trigger.activeMV,off=sign*trigger.rearmMV
            for distance in -radius...radius {
                let code=value(reference+distance)>>6
                let x=sign*(Double(code)*scale.mvPerCode+scale.zeroMV)
                if x<=off {armed=true}
                if armed && x>=on {
                    if abs(distance)<abs(nearest ?? (radius+1)) {nearest=distance}
                    hits+=1;armed=false
                }
            }
            edges=hits
        }
        return Lane(column:column,input:scale.input,minCode:minCode,maxCode:maxCode,
                    atMinRail:lower,atMaxRail:upper,sum:sum,sumOfSquares:squares,
                    meanMV:mean,acRMSMV:ac,rmsMV:rms,peakToPeakMV:peak,
                    crossings:edges,closestCrossingGroups:nearest)
    }
}
