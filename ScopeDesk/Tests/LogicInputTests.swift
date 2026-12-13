import Foundation

@main enum LogicInputTests {
    static func main() throws {
        let data: [Double] = [90,0,0.95,1.05,1.2,1.02,0.95,0.5,0.98,19]
        func input(_ options: LogicOptions, untimed: Bool = false, channels: [String] = ["D", "S"]) throws -> LogicInput {
            let sample = try ScopeFrame(channels: ["D", "S"], values: ["D": data, "S": .init(repeating: 0, count: 10)],
                                        unit: "code", startS: untimed ? nil : -2e-6, intervalS: untimed ? nil : 1e-6,
                                        source: "test", first: 40, metadata: .init(format: "raw", origin: "test", totalSamples: 50))
            return try LogicInput(frame: sample, range: 1..<9, channels: channels, options: options)
        }
        func rejects(_ test: @autoclosure () throws -> Any) {
            do { _ = try test(); fatalError("bad logic input accepted") } catch {}
        }
        let auto = try input(LogicOptions())
        precondition(auto.levels == ["D": 0.6, "S": 0.6] && auto.signals["S"]!.edges.isEmpty)
        var options = LogicOptions()
        options.threshold = 1
        options.hysteresis = 0.1
        let selection = try input(options)
        let line = try selection.signal("D")
        precondition(line.edges == [3, 6] && line.bits == [0,0,0,1,1,1,0,0])
        let inverted = try selection.signal("D", inverted: true)
        precondition(inverted.edges == line.edges && !inverted[4] && inverted[7])
        let packet = try selection.rebase(.init(first: 2, count: 6, kind: "byte", value: "0xAA"))
        precondition(packet.first == 3 && packet.count == 6)
        rejects(try selection.rebase(packet))
        rejects(try input(options, untimed: true))
        rejects(try input(options, channels: ["D", "D"]))
        options.rateHz = 1_000_000
        rejects(try input(options))
        let clock = try input(options, untimed: true)
        precondition(clock.rateHz == 1e6 && clock.suppliedRate)
        options.rateHz = .infinity
        rejects(try input(options, untimed: true))
        var log = LogicOutput(offset: 3, limit: 2)
        for i in 0..<8 { log.append(.init(first: i, count: 1, kind: "byte", value: "A", errors: i == 0 ? ["bad"] : [])) }
        precondition(log.total == 8 && log.errorCount == 1 && log.events.map(\.first) == [3, 4])
        print("Logic input: threshold, hysteresis, inversion, coordinates and event pagination passed")
    }
}
