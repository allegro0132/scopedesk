import Foundation

extension RollingTests {
    /// Optional high-memory check. Use the real allocation policy and no
    /// files. Keep a formula for the expected data instead of a shadow ring.
    static func capacities() throws {
        precondition(RollingRate.allCases.allSatisfy {$0.windowSizes.last == 2048})
        var total=0
        for rate in [RollingRate.mb4,.mb200] {
            for size in rate.windowSizes where rate == .mb200 || size<16 {
                try autoreleasepool {total+=try exerciseCapacity(size,rate)}
            }
        }
        print("Rolling capacity · paired windows,",
              total,"retained bytes verified on four channels")
    }

    private static func exerciseCapacity(_ size:Int,_ rate:RollingRate) throws -> Int {
        let a=try RollingMemory(rate:rate,capacityMiB:size,paired:true)
        let b=a.companion!,tile=RollingMemory.tile
        let boards=[a,b]
        let count=a.capacity/tile
        let n=a.rate.block/tile
        // Put the oldest and newest samples away from aligned page and
        // transfer boundaries. Distinct periods for both boards and inputs.
        let extent=count+2*n+7
        func biases(_ k:Int,_ board:Int)->(Int,Int) {
            ((k*29+257*board)%939-480,(k*53+541*board)%947-460)
        }
        func fill(_ start:Int,_ tiles:Int,_ board:Int)->Data {
            var data=Data(count:tiles*tile)
            data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                let p=raw.bindMemory(to:Int16.self)
                for t in 0..<tiles {
                    let (x,y)=biases(start+t,board)
                    for i in 0..<512 {
                        p[t*1024+2*i]=Int16(x+(i&31))<<6
                        p[t*1024+2*i+1]=Int16(y-(i&15))<<6
                    }
                }
            }
            return data
        }
        var display=RollingDisplay(),cursor=0,frame=0
        while cursor<extent {
            let width=min(n,extent-cursor)
            frame+=1
            for (j,ring) in boards.enumerated() {
                let bytes=fill(cursor,width,j)
                // Also exercise the independent tail copy for the first
                // frame crossing the host boundary.
                let split=cursor<count && cursor+width>=count ? tile*3:0
                try ring.append(Data(bytes.dropFirst(split)),tail:Data(bytes.prefix(split)),
                                at:UInt64(cursor*tile),frames:frame,highWater:1,us:UInt64(1000*frame)) {true}
                if j==0 && cursor>0 && width<count {
                    display.poll(a,hold:false,division:1,detail:.init(samples:256),companion:b)
                    let common=display.trace!
                    precondition(common.endSample==UInt64(cursor*512) && common.other?.count==256)
                }
            }
            cursor+=width
        }
        let oldest=extent-count
        var inspected=0
        for (j,ring) in boards.enumerated() {
            expectFailure {try ring.read(UInt64(oldest*256-1)..<UInt64(oldest*256))}
            expectFailure {try ring.read(UInt64(extent*256)..<UInt64(extent*256+1))}
            // 503 tiles never coincide with native frame or page sizes.
            for start in stride(from:oldest,to:extent,by:503) {
                let stop=min(start+503,extent)
                let data=try ring.read(UInt64(start*256)..<UInt64(stop*256))
                data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                    let words=raw.bindMemory(to:Int16.self)
                    precondition(words.count==(stop-start)*1024)
                    for t in start..<stop {
                        let (x,y)=biases(t,j)
                        for k in 0..<512 {
                            let pos=(t-start)*1024+2*k
                            precondition(words[pos]==Int16((x+k%32)*64))
                            precondition(words[pos+1]==Int16((y-k%16)*64))
                        }
                    }
                }
                inspected+=data.count
            }
        }
        precondition(inspected==2*size*1024*1024)
        for requested in [1,127,1440,8191] {
            let columns=min(requested,count)
            var state=RollingDisplay()
            precondition(state.poll(a,hold:false,division:1,columns:columns,companion:b))
            let view=state.trace!
            precondition(view.firstSample==UInt64(oldest*512) && view.endSample==UInt64(extent*512))
            for (j,values) in [view.columns,view.other!].enumerated() {
                precondition(values.count==columns)
                for i in 0..<columns {
                    var left=512,right = -512,bottom=512,top = -512
                    let range=(oldest+i*count/columns)..<(oldest+(i+1)*count/columns)
                    for t in range {
                        let (x,y)=biases(t,j)
                        left=min(left,x);right=max(right,x+31)
                        bottom=min(bottom,y-15);top=max(top,y)
                    }
                    let z=values[i]
                    precondition(Int(z.lo0)==left && Int(z.hi0)==right)
                    precondition(Int(z.lo1)==bottom && Int(z.hi1)==top)
                }
            }
        }
        print("Full history",a.capacity,"bytes per card ·",inspected,"bytes and all four envelope widths")
        return inspected
    }
}
