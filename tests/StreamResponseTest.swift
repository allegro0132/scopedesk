import Foundation

@main enum ResponseTest {
    static func check() throws {
        var count=0
        for strength in [32.0,71,96,139,190] {
            for sign in [-1.0,1.0] {
                let exp=[strength*sign,-strength*sign]
                for k in 0...3 {
                    for selected in 0...1 {
                        func trial(_ a:Double,_ b:Double,_ drift:Double,_ rails:Int) throws -> Int? {
                            var sample=[-drift/2,0,0,drift/2]
                            sample[1+selected]=a
                            sample[2-selected]=b
                            let r=try StreamResponse.identify(column:k,observed:sample,rails:rails,expected:exp)
                            count+=1
                            precondition(r.column==k && r.deltaCodes[selected]==a && r.railHits==rails)
                            return r.internalInput
                        }
                        let x=exp[selected],threshold=max(4,0.12*strength)
                        for (a,b,d,c,val) in [(x,3.0,3.0,0,Optional(selected)),
                                              (x,-3,-3,0,selected),(x,-3.01,0,0,nil),
                                              (x,0,3.01,0,nil),(x,0,0,1,nil),
                                              (x+threshold-0.001,0,0,0,selected),
                                              (x+threshold+0.001,0,0,0,nil),
                                              (-x,0,0,0,nil),(x,exp[1-selected],0,0,nil)] {
                            let result=try trial(a,b,d,c)
                            precondition(result==val)
                        }
                    }
                }
            }
        }
        for v in [Double.infinity,Double.nan,0,31.9,-190.01] {
            do {
                _=try StreamResponse.identify(column:0,observed:[0,96,0,0],rails:0,expected:[96,v])
                preconditionFailure()
            } catch {}
        }
        precondition(count==720)
    }

    static func groups() {
        let root=URL(fileURLWithPath:"/response",isDirectory:true)
        let exists:(URL)->Bool={_ in true}
        for outside in [Int.min,-1,0,17,Int.max] {
            precondition(StreamResponse.responseGroup(outside)==nil && StreamResponse.folderNames(outside).isEmpty)
        }
        for current in 1...16 {
            let block=StreamResponse.responseGroup(current)!
            precondition(block.count==4 && block.lowerBound%4==1 && block.contains(current))
            for digits in [1,2] {
                func url(_ n:Int)->URL {
                    let name=digits==2 && n<10 ? "round-0\(n)" : "round-\(n)"
                    return root.appendingPathComponent(name).appendingPathComponent("A.pxstream")
                }
                for other in 1...16 {
                    let out=StreamResponse.sibling(url(current),ordinal:current,other:other,exists:{$0==url(other)})
                    precondition(out==(block.contains(other) && current != other ? url(other):nil))
                    if other<10 {
                        precondition(StreamResponse.sibling(url(current),ordinal:current,other:other,exists:exists)==nil)
                    }
                    precondition(StreamResponse.sibling(url(current),ordinal:current,other:other,exists:{_ in false})==nil)
                }
            }
        }
        precondition(StreamResponse.sibling(root.appendingPathComponent("round-00/A.pxstream"),ordinal:1,other:2,exists:exists)==nil)
    }

    static func main() throws {
        groups()
        try check()
        let args=CommandLine.arguments.dropFirst()
        if args.isEmpty {
            print("Stream response: 16 rounds, 512 sibling selections, 720 comparisons, both directions, five invalid table predictions rejected")
            return
        }
        let urls=args.map {URL(fileURLWithPath:$0)}
        do {
            let result=try StreamResponse(urls)
            let anchor=try RingFile.open(urls[2]).report
            guard try StreamResponse(urls,anchor:anchor)==result else {throw StreamResponse.invalid}
            precondition(result.csv().split(separator:"\n").count==5)
            FileHandle.standardOutput.write(try DuoRecording.bytes(result))
        } catch { FileHandle.standardError.write(Data("invalid sequence\n".utf8));exit(2) }
    }
}
