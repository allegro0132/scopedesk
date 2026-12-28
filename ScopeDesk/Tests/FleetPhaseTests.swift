import Foundation

/// Analytic test vectors. No interpolation by the code under test when
/// generating delayed peers. Keep the tones off a short periodic grid.
enum FleetPhaseTests {
    static func tone(_ t:Double) -> Double {
        42*sin(0.20985*t)+63*sin(0.5298*t)+44*sin(0.8619*t)+38*sin(1.3145*t)
          + 57*sin(1.81807*t)+34*sin(2.2375*t)+37*cos(1.65002*t)
    }
    static func pair(_ delay:Double,_ epoch:Int) -> FleetPhase.Window {
        let base=Double(epoch)*12471
        let reference=(0..<FleetPhase.width).map {tone(Double($0)+base).rounded()}
        let y=(0..<FleetPhase.width).map { i -> Double in
            let t=Double(i)+base
            return (tone(t-delay)*0.78+13+0.9*sin(2.51232*t)).rounded()
        }
        return FleetPhase.Window(reference:reference,peer:y)
    }

    static func run() throws {
        func reject(_ sets:[FleetPhase.Window],_ error:FleetPhase.Failure?=nil,
                    line:UInt=#line) {
            do {_=try FleetPhase.fit(sets);fatalError("False calibration at \(line)")}
            catch let e as FleetPhase.Failure {precondition(error==nil || e==error,"\(line) \(e)")}
            catch {fatalError("Wrong failure: \(error)")}
        }
        var worst=0.0
        for actual in [0,-30.75,-7.5,-2.331,-0.081,0.296,0.5,3.998,11.2,30.875] {
            let result=try FleetPhase.fit((0..<4).map {pair(actual,$0)})
            worst=max(worst,abs(result.samples-actual))
            precondition(abs(result.samples-actual)<0.002 && result.minimumCorrelation>0.999)
        }
        let y=(0..<FleetPhase.width).map {50*sin(.pi*Double($0)/4)}
        reject(Array(repeating:.init(reference:y,peer:y),count:4),.ambiguous)
        let zero=y.map {_ in 0.0}
        reject(Array(repeating:.init(reference:zero,peer:y),count:4),.signal)
        var clip=y
        clip[150]=511
        reject(Array(repeating:.init(reference:y,peer:clip),count:4),.signal)
        reject((0..<4).map {pair($0==3 ? 0.15:0.023,$0)},.drift)
        reject((0..<4).map {pair(140.55,$0)})
        reject((0..<4).map { w in .init(reference:pair(0,w).reference,peer:y)})
        reject([])
        for x in [Double.infinity,-.infinity,.nan,32.01,-32.1] {
            precondition((try? FleetPhase.corrected(y,delay:x))==nil)
        }
        let split=FleetPhase.width/2
        let a=pair(-7.3,0).peer
        let whole=try FleetPhase.corrected(a,delay:-7.3)
        let part1=try FleetPhase.corrected(Array(a[..<(split+FleetPhase.guardSamples)]),delay:-7.3)
        let part2=try FleetPhase.corrected(Array(a[(split-FleetPhase.guardSamples)...]),delay:-7.3)
        precondition(zip(whole,part1+part2).allSatisfy {abs($0-$1)<1e-9})
        print(String(format:"Group deskew: 10 signed delays, drift/ambiguity/clipping and block seams passed. Worst error %.6g samples",worst))
    }
}
#if FLEET_DSP_ONLY
@main
enum FleetPhaseRunner {
    static func main() throws {try FleetPhaseTests.run()}
}
#endif
