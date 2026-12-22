import Foundation
@main enum CenteredTest {
    static func main() throws {
        let args=CommandLine.arguments
        precondition(args.count==4)
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        let input=URL(fileURLWithPath:args[1])
        let passive=URL(fileURLWithPath:args[2])
        let out=URL(fileURLWithPath:args[3])
        try FileManager.default.createDirectory(at:out,withIntermediateDirectories:false)
        func check(_ v:CenteredLevels?,_ n:String) throws {
            guard let v else {fatalError("missing scale")}
            print(n,v.origin,v.bandMHz,v.comparator!.input,v.slots[0].lanes.map{$0.closestCrossingGroups ?? -9999})
            precondition(v.slots.count==2 && v.scales.count==2 && !v.physicalChannelsVerified && !v.voltageVerified)
            precondition(v.scales.allSatisfy{$0.mvPerCode>0 && $0.mv(0)==$0.zeroMV && $0.mv(512)==nil && $0.mv(-513)==nil})
            for record in v.slots {
                precondition(record.lanes.count==4)
                for (j,s) in record.lanes.enumerated() {
                    precondition(s.column==j && s.input==j/2)
                    if s.input==v.comparator!.input {
                        if n=="model-33554444" {
                            // AC1 at +1.5 V passes the active level but never rearms.
                            let scale=v.scales[s.input],c=v.comparator!
                            precondition(!c.rising && c.requestedMV==1500 && v.coupling==["DC","AC"])
                            precondition(scale.mv(s.minCode)!<c.activeMV && c.activeMV<scale.mv(s.maxCode)!)
                            precondition(scale.mv(s.maxCode)!<c.rearmMV)
                            precondition(s.crossings==0 && s.closestCrossingGroups==nil)
                        } else {
                            precondition(s.crossings==1 && s.closestCrossingGroups==0)
                        }
                    } else {
                        precondition(s.crossings==nil && s.closestCrossingGroups==nil)
                    }
                    precondition(s.atMaxRail==0 && s.atMinRail==0 && s.rmsMV>=s.acRMSMV)
                }
            }
            try encoder.encode(v).write(to:out.appendingPathComponent(n+".json"),options:.withoutOverwriting)
        }
        for name in ["A","B"] {
            let file=try PassiveFile.open(passive.appendingPathComponent(name+".pxpassive"))
            try check(file.levels,name)
        }
        for name in ["model-9","model-12","model-360","model-363","model-512","model-515","model-520","model-671","model-16777728","model-33554444","model-50332319","model-83886592","model-184549923","model-201327263","model-67109379","model-1536","model-2563","model-93916672"] {
            let file=try InputFile.open(input.appendingPathComponent(name+".fixture"))
            try check(file.levels,name)
        }
        let groups=FullAnalogRecord.groups
        let scale=CenteredLevels.Scale(input:0,columns:[0,1],offsetDAC:0x8000,mvPerCode:2,zeroMV:0)
        func perform(_ data:[Int16],_ rising:Bool=true,_ column:Int=0) throws -> CenteredLevels.Lane {
            let c=CenteredLevels.Comparator(input:0,rising:rising,requestedMV:rising ? 10:-10,lowDAC:1500,
                                            highDAC:1800,lowMV:-10,highMV:10,requestedHysteresisMV:nil)
            return try data.withUnsafeBytes {try CenteredLevels.measure($0,column:column,scale:scale,trigger:c)}
        }
        var data=[Int16](repeating:-32768,count:groups*4)
        let flat=try perform(data)
        precondition(flat.atMinRail==groups && flat.atMaxRail==0 && flat.sumOfSquares==Int64(groups)*262144)
        precondition(flat.acRMSMV==0 && flat.rmsMV==1024 && flat.peakToPeakMV==0 && flat.meanMV == -1024)
        precondition(flat.crossings==0 && flat.closestCrossingGroups==nil)
        for j in [-20,20] {
            data[4*(PXIeDepthPre+j)]=511<<6
        }
        let ties=try perform(data)
        precondition(ties.crossings==2 && ties.closestCrossingGroups == -20 && ties.atMaxRail==2)
        precondition(ties.atMinRail==groups-2 && ties.peakToPeakMV==2046)
        let down=try perform(data,false)
        precondition(down.crossings==2 && down.closestCrossingGroups == -19)
        // No rearm when the entire neighborhood stays above both thresholds.
        for k in (PXIeDepthPre-4096)...(PXIeDepthPre+4096) {data[4*k]=64*11}
        let held=try perform(data)
        precondition(held.crossings==0 && held.closestCrossingGroups==nil)
        precondition((try? perform(data,true,2))==nil)
        data[0] |= 1
        precondition((try? perform(data))==nil)
        data.removeLast(4)
        precondition((try? perform(data))==nil)
        print("Fixed levels: 13 models, 26 slots and 104 lane statistics")
    }
}
