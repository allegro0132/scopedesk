import Foundation

// These checks use generated values in memory. No device operations.
private var checks = 0

private func check(_ condition: @autoclosure () throws -> Bool,
                   _ label: String = #function, line: Int = #line) throws {
    guard try condition() else { throw ScopeError("ScopeTests.swift \(line): \(label)") }
    checks += 1
}

private func near(_ actual: Double?, _ expected: Double, _ margin: Double = 1e-10,
                  line: Int = #line) throws {
    try check(actual.map { abs($0 - expected) <= margin } ?? false,
              "expected \(expected), got \(String(describing: actual))", line: line)
}

private func rejects<T>(_ action: @autoclosure () throws -> T, line: Int = #line) throws {
    do { _ = try action() }
    catch { checks += 1; return }
    throw ScopeError("ScopeTests.swift \(line): expected an error")
}

private func setting(_ samples: Int, pre: Int = 0, records: Int = 1) -> ScopeSettings {
    var s = ScopeSettings()
    for name in ["A1", "B0", "B1"] { s.channels[name]?.enabled = false }
    s.samples = samples
    s.pretrigger = pre
    s.records = records
    return s
}

private func planning() throws {
    let plan = try ScopeSettings().plan()
    try check(!plan.memoryCapacityVerified && !plan.appliedToHardware && plan.requiresBoardSync)
    try check(plan.onboardBytesByCard == ["A": 41_984, "B": 41_984])
    try check(plan.payloadBytes == 80_000)
    try near(plan.candidateRateHz, 125e6)
    try near(plan.recordDurationS, 80e-6)
    try near(plan.startS, -20e-6)
    try near(plan.lastSampleS, 59.992e-6)

    var s = setting(1, pre: 1, records: 100_000)
    try check(try s.plan().onboardBytesByCard == ["A": 102_400_000])
    try check(try !s.plan().requiresBoardSync)
    s.records = 100_001
    try rejects(s.plan())
    s = setting(64)
    try check(try s.plan().onboardBytesByCard["A"] == 1024)
    s.samples = 65
    try check(try s.plan().onboardBytesByCard["A"] == 1152)
    s.samples = 1_073_741_824
    try rejects(s.plan())
    s.samples = Int.max
    try rejects(s.plan())
    s = setting(100)
    s.pretrigger = -1
    try rejects(s.plan())
    s.pretrigger = 101
    try rejects(s.plan())
    s = setting(100, pre: 100)
    try near(try s.plan().lastSampleS, -8e-9)
    s.trigger.delayS = 10e-9
    try near(try s.plan().lastSampleS, 2e-9)
    for bad in [Double.nan, .infinity, -1, 0, 76_298, 2_500_000_001] {
        s.minimumRateHz = bad
        try rejects(s.plan())
    }
    for (requested, clock) in [(2.5e9, 2.5e9), (1.26e9, 2.5e9), (1.25e9, 1.25e9),
                               (625e6, 625e6), (500e6, 625e6), (125e6, 125e6), (76_299, 1.25e9 / 16_382)] {
        s.minimumRateHz = requested
        try near(try s.plan().candidateRateHz, clock)
    }
    s.channels["A0"]?.enabled = false
    try rejects(s.plan())
    s.channels["A0"]?.enabled = true
    s.channels["C2"] = Channel()
    try rejects(s.plan())
    s = ScopeSettings()
    s.channels["A0"] = nil
    try rejects(s.plan())
}

private func inputsAndTrigger() throws {
    var c = Channel()
    for (ohm, ranges) in Channel.offsets {
        c.impedanceOhm = ohm
        for (range, limit) in ranges {
            c.rangeVpp = range
            for sign in [-1.0, 1] {
                c.offsetV = sign * limit
                try c.validate("A0")
                c.offsetV += sign * 0.001
                try rejects(c.validate("A0"))
            }
        }
    }
    try rejects(Channel(rangeVpp: 10, impedanceOhm: 50).validate("A0"))
    try rejects(Channel(offsetV: .nan).validate("A0"))
    try rejects(Channel(impedanceOhm: 75).validate("A0"))
    try rejects(Channel(bandwidthMHz: 100).validate("A0"))
    try Channel(rangeVpp: 0.05, coupling: .AC, bandwidthMHz: 175).validate("A0")
    let inputs = setting(100).channels
    for t in [
        Trigger(source: "A1"), Trigger(source: "B.TRIG"), Trigger(source: "A.TRIG", levelV: 5.001),
        Trigger(source: "A.TRIG", levelV: 2.51, externalImpedanceOhm: 50),
        Trigger(mode: .digital, source: "PXI_TRIG7"), Trigger(mode: .digital, source: "B.PFI0"),
        Trigger(levelV: .infinity), Trigger(levelV: 1.001), Trigger(hysteresisV: 0.01),
        Trigger(mode: .hysteresis), Trigger(mode: .hysteresis, levelV: -0.9, hysteresisV: 0.2),
        Trigger(mode: .hysteresis, slope: .falling, levelV: 0.9, hysteresisV: 0.2),
        Trigger(holdoffS: 6.39e-9), Trigger(holdoffS: 27.41),
        Trigger(delayS: 73_786_977), Trigger(delayS: -.infinity),
    ] { try rejects(t.validate(inputs)) }
    for t in [
        Trigger(source: "A.TRIG", levelV: -5), Trigger(mode: .digital, source: "PXI_TRIG6"),
        Trigger(mode: .digital, source: "A.PFI1"), Trigger(holdoffS: 6.4e-9, delayS: 73_786_976),
        Trigger(holdoffS: 27.4), Trigger(mode: .software), Trigger(mode: .immediate)
    ] { try t.validate(inputs) }
}

private func detectorAndWindows() throws {
    for slope in Slope.allCases {
        var d = EdgeDetector(Trigger(mode: .hysteresis, slope: slope, hysteresisV: 0.2))
        let raw: [Double] = [0.4, -0.1, 0, -0.2, -0.05, 0, 0.5, -0.01, 0.01, -0.5, 0.1]
        let hits = raw.indices.filter { d.push(raw[$0] * (slope == .rising ? 1 : -1)) }
        try check(hits == [5, 10])
    }
    let a: [Double] = (0..<32).map { $0 % 4 < 2 ? -0.4 : 0.4 }
    let b = a.map { -$0 }
    let wave = try Waveform(startS: -1e-6, intervalS: 10e-9, volts: ["A0": a, "B0": b])
    var s = setting(4, pre: 1, records: 3)
    s.channels["B0"]?.enabled = true
    let first = try wave.windows(s)
    try check(first.map(\.reference) == [2, 6, 10])
    try check(first[0].channels == ["A0", "B0"] && first[0].range == 1..<5)
    s.trigger.source = "B0"
    try check(try wave.windows(s).map(\.reference) == [4, 8, 12])
    s.trigger.source = "A0"
    s.trigger.slope = .falling
    try check(try wave.windows(s).map(\.reference) == [4, 8, 12])
    s.trigger.holdoffS = 50e-9
    try check(try wave.windows(s).map(\.reference) == [4, 12, 20])
    s.trigger.holdoffS = 27.4
    try rejects(wave.windows(s))
    s.trigger = Trigger(mode: .immediate)
    try check(try wave.windows(s).map(\.range) == [0..<4, 4..<8, 8..<12])
    s.trigger.holdoffS = 70e-9
    try check(try wave.windows(s).map(\.reference) == [1, 8, 15])
    s.trigger = Trigger(delayS: 11e-9)
    let delayed = try wave.windows(s)[0]
    try check(delayed.reference == 2 && delayed.range == 3..<7)
    s.trigger.delayS = 1
    try rejects(wave.windows(s))
    s = setting(6, pre: 3, records: 2)
    try check(try wave.windows(s).map(\.reference) == [6, 14])
    s.trigger = Trigger(source: "A.TRIG")
    try rejects(wave.windows(s))
    s.trigger = Trigger(mode: .digital, source: "A.PFI0")
    try rejects(wave.windows(s))
    s.trigger = Trigger(mode: .software)
    try rejects(wave.windows(s))
    s = setting(32, pre: 32)
    s.trigger.mode = .immediate
    let allPre = try wave.windows(s)[0]
    try check(allPre.range == 0..<32 && allPre.reference == 32)
    s.samples = 33
    try rejects(wave.windows(s))
    s = setting(1)
    try check(try wave.windows(s)[0].range == 2..<3)
    s.channels["A1"]?.enabled = true
    try rejects(wave.windows(s))
    try rejects(Waveform(startS: 0, intervalS: 0, volts: ["A0": [1]]))
    try rejects(Waveform(startS: 0, intervalS: .nan, volts: ["A0": [1]]))
    try rejects(Waveform(startS: 1e20, intervalS: 1e-9, volts: ["A0": [1]]))
    try rejects(Waveform(startS: 0, intervalS: 1, volts: ["A0": [1], "B0": [0, 1]]))
    try rejects(Waveform(startS: 0, intervalS: 1, volts: ["A0": [.infinity]]))
    try rejects(Waveform(startS: 0, intervalS: 1, volts: ["A0": []]))
}


private func measurements() throws {
    let flat = Measurement([3, 3, 3][...], intervalS: 1e-9)
    try check(flat.frequencyHz == nil && flat.peakToPeakV == 0 && flat.meanV == 3 && flat.rmsV == 3)
    let pulse = Measurement([1.0, -1, 1, -1, 1][...], intervalS: 0.5e-6)
    try near(pulse.frequencyHz, 1e6, 1e-8)
    try near(pulse.rmsV, 1)
    try near(pulse.peakToPeakV, 2)
    let single = Measurement([Double]([0.5])[...], intervalS: 1)
    try check(single.frequencyHz == nil && single.rmsV == 0.5)
    let rate = 125e6
    for f in [0.5e6, 1e6, 1.5e6, 2e6] {
        let tone = (0..<10_300).map { 0.8 * sin(2 * Double.pi * f * Double($0) / rate) + 0.1 }
        let m = Measurement(tone[230..<10_230], intervalS: 1 / rate)
        try near(m.frequencyHz, f, 1)
        try near(m.rmsV, sqrt(0.33))
        try near(m.meanV, 0.1)
        try near(m.peakToPeakV, 1.6, 0.001)
    }
}

private func fileChecks(_ dir: URL) throws {
    let config = dir.appendingPathComponent("test.json")
    let csv = dir.appendingPathComponent("input.csv")
    func write(_ s: String, _ url: URL) throws {
        try Data(s.utf8).write(to: url)
    }
    var s = setting(4, pre: 2)
    s.trigger = Trigger(mode: .hysteresis, hysteresisV: 0.125, holdoffS: 6.4e-9)
    try json(s).write(to: config)
    try check(try ScopeSettings.load(config) == s)
    let valid = try String(decoding: json(s), as: UTF8.self)
    try write(valid.replacingOccurrences(
        of: "\"delayS\" :", with: "\"typo\" : 0, \"delayS\" :"), config)
    try rejects(ScopeSettings.load(config))
    try write("{}", config)
    try rejects(ScopeSettings.load(config))
    for str in ["", "A0,time_s\n1,2\n2,3", "time_s,A0\n0,1", "time_s,A0,A0\n0,1,1\n1,2,2",
                "time_s,A4\n0,0\n1,0", "time_s,A0\n0,NaN\n1,2", "time_s,A0\n0,1\n1,inf",
                "time_s,A0\n0,\n1,2", "time_s,A0\n0,0\n1,0\n3,0", "time_s,A0\n0,0\n0,1",
                "time_s,A0\n0,0\n-1,1", "time_s,A0\n0,0\n1,1,3",
                "time_s,A0\n0,0\n1," + String(repeating: "0", count: 600)] {
        try write(str, csv)
        try rejects(Waveform.load(csv))
    }
    try write("\u{feff}time_s, B0 , A0\r\n-2e-6, 1, -1\r\n-1e-6,0,-0.5\r\n0, 2, 0.5\r\n1e-6, 0, 1", csv)
    let wave = try Waveform.load(csv)
    try check(wave.whole.channels == ["A0", "B0"] && wave.count == 4)
    try near(wave.startS, -2e-6)
    try near(wave.intervalS, 1e-6)
    let w = try wave.windows(s)[0]
    try check(w.reference == 2 && w.range == 0..<4)
    try wave.export(w, relative: true).write(to: csv)
    let roundtrip = try Waveform.load(csv)
    try check(roundtrip.volts == ["A0": [-1, -0.5, 0.5, 1]])
    try near(roundtrip.startS, -2e-6)
    try check(roundtrip.measurements(roundtrip.whole) == wave.measurements(w))
    let b16 = #"{"startS":0,"intervalS":1e-9,"channels":{"A1":{"codes":[-32768,0,32767],"gain":0.25,"offset":-0.125}}}"#
    try write(b16, config)
    let scaled = try Waveform.load(config)
    try check(scaled.volts["A1"] == [-8192.125, -0.125, 8191.625])
    for bad in [b16.replacingOccurrences(of: "32767", with: "32768"),
                b16.replacingOccurrences(of: "0.25", with: "0"),
                b16.replacingOccurrences(of: "gain", with: "scale"),
                b16.replacingOccurrences(of: "A1", with: "A2")] {
        try write(bad, config)
        try rejects(Waveform.load(config))
    }
}

private func board(_ port: Int, bus: Int, controller: Bool = false, parent: UInt64? = 1,
                   address: String? = nil, update: [String: Int] = [:]) -> Endpoint {
    let defaults = ["BDF": bus << 8, "BAR0Bytes": 0x40000, "BAR0Type": 0, "Revision": 0,
                    "Channels": 2, "IDStatus": 1, "LinkStatus": 0x1041, "PCICommand": 0,
                    "DeviceControl": 0x281f, "Subsystem": 0x76d01093, "ChipSignature": 0xc0107ad0,
                    "ChipSubsystem": 0x76d01093, "CoreDescriptor": 0x50489030,
                    "DMABase": 0x2000, "IOPortDescriptor": 0x02090004, "ProbeVersion": 3]
    return Endpoint(registryID: UInt64(bus) + 0x100000000, switchID: parent, port: port,
                    bdf: address ?? "\(bus):0:0", revision: 0, channels: controller ? 0 : 2,
                    barBytes: 0x40000, resourced: true, generation: 1, lanes: 4,
                    probe: controller ? [:] : defaults.merging(update) { _, v in v })
}

private func chassisChecks() throws {
    let controller = board(4, bus: 5, controller: true), a = board(2, bus: 7), b = board(3, bus: 6)
    let good = Chassis([b, controller, a])
    try check(good.probeOK && good.identityOK && good.capabilitiesOK && !good.acquisitionSupported)
    try check(good.cards == [a, b] && good.channelPorts == ["A0": 2, "A1": 2, "B0": 3, "B1": 3])
    guard let geometry = good.transportByCard["A"] else { throw ScopeError("no transport") }
    try check(geometry.dmaChannels == 16 && geometry.addressBits == 64 && geometry.channelStride == 256)
    try check(geometry.registerOffset == 0x2000 && geometry.descriptorsPerLink == 31)
    try check(geometry.maxLinkBytes == 512 && geometry.ioMaxPayloadBytes == 512)
    try check(geometry.configuredPayloadBytes == 128 && geometry.configuredReadRequestBytes == 512)
    let buffer = HostBufferEstimate(geometry, bytes: 31 * 4096 + 1, pageBytes: 4096)
    try check(buffer?.segmentsIfOnePerPage == 32 && buffer?.linksIfOnePerPage == 2)
    try check(buffer?.linkStorageBytes == 1024)
    try check(HostBufferEstimate(nil, bytes: 4096) == nil)
    for cards in [[a],[board(9,bus:8)],[a,b,board(9,bus:8)]] {
        let modules=Chassis([controller]+cards)
        try check(modules.errors.isEmpty && modules.probeOK && modules.capabilitiesOK)
        try check(modules.channelPorts.count==2*cards.count && modules.transportByCard.count==cards.count)
        for port in cards.compactMap(\.port) {
            try check(modules.channelPorts["P\(port).CH0"]==port && modules.channelPorts["P\(port).CH1"]==port)
        }
        let legacy=try Preflight(modules,ScopeSettings().plan())
        try check(legacy.boards.isEmpty && !legacy.blockers.isEmpty)
    }
    for invalid in [[], [a, b], [a, board(7,bus:5,controller:true)], [controller, a, a], [controller, a, board(2, bus: 6)],
                    [controller, a, board(3, bus: 6, parent: 2)], [controller, a, board(3, bus: 6, parent: nil)]] {
        let bad = Chassis(invalid)
        try check(!bad.errors.isEmpty && !bad.probeOK && bad.channelPorts.isEmpty && !bad.capabilitiesOK)
        try check(try Preflight(bad, ScopeSettings().plan()).boards.isEmpty)
    }
    for addr in ["1:2", "1::3", "255:32:0", "256:0:0", "-1:2:3", "1:2:8", "+1:0:0", "1:2:3:0"] {
        try check(board(2, bus: 7, address: addr).address == nil)
    }
    for (name, value) in ["BDF": 0, "BAR0Type": 1, "LinkStatus": 0x1841, "PCICommand": 0xffff,
                          "Revision": 1, "IDStatus": 8, "ProbeVersion": 0, "Subsystem": 0x76d11093] {
        let bad = board(2, bus: 7, update: [name: value])
        try check(!bad.probeOK && bad.diagnostic != nil && Transport(bad) == nil, name)
    }
    for (name, value) in ["DMABase": 0x3f100, "CoreDescriptor": 0, "IOPortDescriptor": 0xffffffff,
                          "ProbeVersion": 2, "ChipSignature": 0xff, "DeviceControl": 0x6000, "IDStatus": 2] {
        let bad = board(2, bus: 7, update: [name: value])
        try check(bad.probeOK && bad.diagnostic != nil && Transport(bad) == nil, name)
    }
    var s = ScopeSettings()
    let pf = try Preflight(good, s.plan())
    try check(pf.boards["B"]?.enabledChannels == [0, 1] && pf.boards["B"]?.port == 3)
    try near(pf.boards["A"]?.continuousBytesPerSecond, 500e6)
    try near(pf.boards["B"]?.minimumTransferS, 40e-6)
    try check(pf.boards["B"]?.continuousAtOrAboveEndpointLimit == false)
    s.minimumRateHz = 2.5e9
    let fast = try Preflight(good, s.plan())
    try check(fast.boards["A"]?.continuousAtOrAboveEndpointLimit == true)
    try near(fast.boards["B"]?.continuousBytesPerSecond, 10e9)
    try check(try Preflight(good, setting(4).plan()).boards.count == 1)
    let data = ["ProbeVersion": 9, "FPGAProbe": 2, "ConfigStatus": 32,
                "FPGASignature": 0x4f68696f, "SurveyFailure": 0, "TableFailure": 0,
                "SurveyRestored": 1, "TableNodes": 4, "TableReads": 148, "TableCRC": 0x625f,
                "TableRevision": 1, "HardwareWord": 0x101, "OldestHW": 1, "BankTypes": 0x1212,
                "Bank0MiB": 1024, "Bank1MiB": 1024, "ADCStatus": 0x10805, "PLLStatus": 13,
                "ClockStatus": 0x800004c0, "FPGAOptions": 0x728]
    let card = board(2, bus: 7, update: data)
    let inventory = Chassis([controller, card, board(3, bus: 6, update: data)])
    try check(inventory.inventoryOK && inventory.inventoryByCard.count == 2)
    try check(inventory.inventoryByCard["A"]?.hardwareVersion == 1)
    try check(inventory.inventoryByCard["A"]?.versionRangesOverlap == nil)
    let fit = try Preflight(inventory, s.plan())
    try check(fit.boards["B"]?.withinDeclaredCapacity == true && fit.boards["A"]?.adcClockFlag == true)
    try check(fit.boards["B"]?.declaredOnboardBytes == 2147483648 && !inventory.acquisitionSupported)
    try check(fit.blockers.filter { $0.contains("ADC") }.count == 2)
    for (key, value) in ["ProbeVersion": 8, "TableFailure": 11, "SurveyRestored": 0,
                         "FPGASignature": 0, "BankTypes": 0x0101, "TableReads": 149,
                         "TableNodes": 17, "ADCStatus": 0xffffffff, "TableCRC": -1] {
        let bad = board(2, bus: 7, update: data.merging([key: value]) { _, v in v })
        try check(BoardInventory(bad) == nil)
    }
    var live = data
    live.merge(["ProbeVersion": 11, "TopazDoneStatus": 32, "TopazSignature": 0x4f68696f,
                "TopazStage": 8, "TopazRestored": 1, "TopazFailure": 0, "TopazWords": 1_481_666,
                "TopazDrains": 185_209, "Info14": 0, "Info18": 0, "TopazFinalStatus": 32,
                "Recheck": 1, "RecheckRestored": 1, "StartStage": 14, "StartFailure": 0,
                "StartRestored": 1, "StartWrites": 75, "StartFrames": 27, "StartControl": 255,
                "StartRouting": 0x10211, "StartMemory": 7, "StartADC": 0x10805,
                "StartClock": 0x800004c0, "StartPLL": 9, "StartFirst": 13, "StartSecond": 9]) { _, n in n }
    try check(BoardStartup(board(2, bus: 7, update: live))?.adcAligned == false)
    live.merge(["AlignStage": 22, "AlignFailure": 0, "AlignRestored": 1, "AlignFrames": 7,
                "AlignWrites": 2023, "ADCIdentifier": 0x418, "AlignCycles": 1000,
                "AlignFirst": 1, "AlignSecond": 1, "AlignPLL": 1, "AlignADC": 0x860,
                "AlignClock": 0x800004c0, "AlignMemory": 7]) { _, n in n }
    let aligned = Chassis([controller,board(2, bus: 7, update: live),board(3, bus: 6, update: live)])
    try check(aligned.adcAlignmentOK && !aligned.acquisitionSupported)
    #if PXIE_FIFO && PXIE_TOPAZ_A && PXIE_TOPAZ_B
    var matched = live
    if TopazClient.version>=68 { matched["StartWrites"]=76; matched["StartControl"]=0x10df }
    matched.merge(["ProbeVersion":TopazClient.version, "AlignWrites":201+TopazClient.alignFixed, "AlignFrames":TopazClient.alignFrames, "ADCIdentifier":0x41c,
                   "AlignCycles":100,"Recheck":2,"PatternMatched":1,"PatternFailure":0,
                   "PatternRestored":1,"PatternCount":96]) { _, n in n }
    #if PXIE_RESPONSE
    let published = ["ResponseReady":1,"ResponseRestored":1,"ResponseFailure":0,"ResponseCenter":1,
                     "ResponseWrites":56,"ResponseFrame":7,"ResponseCount":7]
    for (k,v) in published {
        var bad = published
        bad[k] = v + 1
        try check(!OffsetResponse.published(bad))
    }
    matched.merge(published) { _, n in n }
    #endif
    let record = matched.merging(["PreviewSequence":1,"PreviewReady":1,"PreviewFailure":0,
                                   "PreviewRestored":1,"PreviewCount":96]) { _, n in n }
    func rig(_ a: [String:Int], _ b: [String:Int]) -> Chassis {
        Chassis([controller,board(2, bus: 7, update: a), board(3, bus: 6, update: b)])
    }
    try check(TopazClient.a.canCapture(rig(matched, matched)))
    try check(!TopazClient.b.canCapture(rig(matched, matched)))
    try check(TopazClient.b.canCapture(rig(record, matched)))
    try check(!TopazClient.a.canCapture(rig(record, matched), fromPanel: true))
    for role in TopazClient.allCases {
        try check(role.canCapture(rig(record, record), fromPanel: true))
        for (key,v) in ["PatternMatched":0, "PatternFailure":1, "PatternRestored":0, "PatternCount":95,
                        "PreviewFailure":10,"PreviewReady":0,"PreviewSequence":65,"Recheck":1,
                        "PreviewCount":95, "PreviewRestored":0] {
            let bad = record.merging([key:v]) { _, n in n }
            try check(!role.canCapture(rig(bad, record)) && !role.canCapture(rig(record, bad)))
        }
    }
    let capped = record.merging(["PreviewSequence":64]) { _, n in n }
    try check(!TopazClient.a.canCapture(rig(capped, record)))
    try check(TopazClient.b.canCapture(rig(capped, record)))
    #endif
    try check(aligned.startupByCard["A"]?.cycles == 1000)
    try check(try Preflight(aligned, s.plan()).boards["B"]?.adcClockFlag == false)
    try check(aligned.inventoryByCard["B"]?.adcClockFlag == true)
    for (key,v) in ["StartWrites":0, "StartMemory":1, "StartSecond":13, "AlignPLL":9,
                    "AlignStage":0, "AlignADC":0x10000, "AlignCycles":100,
                    "ADCIdentifier":0x41c, "AlignWrites":Int.min, "AlignClock":0xffffffff] {
        try check(BoardStartup(board(2, bus: 7, update: live.merging([key:v]) { _, n in n })) == nil)
    }
    let small = board(2, bus: 7, update: data.merging(["Bank0MiB": 32, "Bank1MiB": 32]) { _, v in v })
    s.samples = 20_000_000
    let exceeds = try Preflight(Chassis([controller, small, b]), s.plan())
    try check(exceeds.boards["A"]?.withinDeclaredCapacity == false)
    try check(exceeds.boards["B"]?.withinDeclaredCapacity == nil)
}

private func fpgaChecks(_ dir: URL) throws {
    let ctrl = board(4, bus: 5, controller: true)
    let cold = ["ProbeVersion": 5, "ConfigStatus": 1, "FPGAProbe": 1, "FPGASignature": 0]
    let hot = ["ProbeVersion": 5, "ConfigStatus": 0x21, "FPGAProbe": 2, "FPGASignature": 0x4f68696f]
    let a = board(2, bus: 7, update: cold), b = board(3, bus: 6, update: cold)
    let configured = board(2, bus: 7, update: hot)
    let both = Chassis([ctrl, configured, board(3, bus: 6, update: hot)])
    try check(both.fpgaSignaturesOK && !both.acquisitionSupported)
    try check(!Chassis([ctrl, configured, b]).fpgaSignaturesOK && !a.fpgaSignatureOK)
    var transferred = hot
    transferred.merge(["ProbeVersion": 7, "TopazDoneStatus": 0x20, "TopazSignature": 0x4f68696f,
                       "TopazStage": 8, "TopazRestored": 1, "TopazFailure": 0, "TopazWords": 1_481_666,
                       "TopazDrains": 185_209, "Info14": 0, "Info18": 0]) { _, n in n }
    let good = board(2, bus: 7, update: transferred)
    try check(good.verifiedAtLoad && good.fpgaSignatureOK && FPGAStatus(good).observation == "transfer")
    transferred.merge(["Recheck": 1, "RecheckRestored": 1, "ConfigStatus": 1, "FPGAProbe": 1,
                       "FPGASignature": 0]) { _, n in n }
    let changed = board(2, bus: 7, update: transferred)
    try check(changed.verifiedAtLoad && !changed.fpgaSignatureOK && FPGAStatus(changed).observation == "recheck")
    try check(board(2, bus: 7, update: hot.merging(["ProbeVersion": 4]) { _, n in n }).fpgaSignatureOK)
    for (key, v) in ["ConfigStatus": 0xffffffff, "FPGAProbe": 1, "FPGASignature": 0,
                     "ProbeVersion": 3, "CoreDescriptor": 0, "DMABase": 0x2400] {
        let invalid = board(2, bus: 7, update: hot.merging([key: v]) { _, n in n })
        try check(!invalid.fpgaSignatureOK)
    }
    try rejects(FirmwareReport(Data()))
    try rejects(FirmwareReport(Data(count: 5_926_700)))
    #if PXIE_TOPAZ_CLIENT
    let initial = cold.merging(["ProbeVersion": TopazClient.version]) { _, n in n }
    let first = board(2, bus: 7, update: initial), second = board(3, bus: 6, update: initial)
    for role in TopazClient.allCases {
        let target = role.port == 3 ? second : first, other = role.port == 3 ? first : second
        try check(role.command == (role.port == 3 ? "configure-b-once" : "configure-a-once"))
        try check(try role.target(Chassis([target, other, ctrl])) == target)
        try rejects(role.target(Chassis([configured, b, ctrl])))
        for (key, v) in ["TopazStage": 1, "ProbeVersion": 4, "ConfigStatus": 4, "PCICommand": 2,
                         "FPGASignature": 0x4f68696f, "FPGAProbe": 2] {
            let invalid = board(target.port!, bus: target.address! >> 8,
                                update: initial.merging([key: v]) { _, n in n })
            try rejects(role.target(Chassis([invalid, other, ctrl])))
        }
        let id = TopazClient.id(target)
        try TopazClient.reserve(directory: dir, cardID: id)
        try rejects(TopazClient.reserve(directory: dir, cardID: id))
        let ok: [UInt64] = [8, 0, 1_481_666, 185_209, 0x204, 1, 0xf0, 0x21, 0x4f68696f, 0, 1, 1, 10, 0x20]
        let result = try TopazResult(role, target, ok)
        try check(result.verified && result.doneBeforeRestore && result.card == role.name)
        try rejects(TopazResult(role, other, ok))
        try rejects(TopazResult(role, target, Array(ok.dropLast())))
        for i in [0, 1, 2, 3, 5, 6, 7, 8, 9, 10, 11, 13] {
            var invalid = ok
            invalid[i] = i == 1 ? 9 : ([9, 10, 13].contains(i) ? 0xffffffff : 0)
            try check(try !TopazResult(role, target, invalid).verified)
        }
        let yes: [UInt64] = [2, 0x20, 0x4f68696f, 1, 1]
        try check(try TopazCheck(role, target, yes).verified)
        try rejects(TopazCheck(role, other, yes))
        try rejects(TopazCheck(role, target, []))
        let lost = try TopazCheck(role, target, [1, 1, 0, 1, 1])
        try check(!lost.verified && !lost.done && lost.signature == nil && lost.pciRestored)
        try check(try !TopazCheck(role, target, [2, 0xffffffff, 0x4f68696f, 1, 1]).verified)
        try check(try !TopazCheck(role, target, [2, 0x20, 0x4f68696f, 0, 2]).verified)
        #if PXIE_SURVEY
        let report: [UInt64] = [0x30030000, 0x20, 0x4f68696f, 0x508c, 0, 0x20091,
            0x80100808, 0x30006, 0x4000, 0x10000, 0, 0, 0x0001_0000_0067_abcd,
            0x0000_0001_8002_0002, 0x0000_0100_0200_0000, 0]
        let survey = try BoardSurvey(role, target, report)
        try check(survey.verified && survey.bytesRead == 48 && survey.directoryNodes == 1)
        try check(survey.currentHWVersion == 2 && survey.oldestCompatibleHWVersion == 1)
        try check(survey.bank0MiB == 512 && survey.bank1MiB == 256)
        try check(survey.fields.count == 5 && survey.checksum == "0xABCD")
        try check(!survey.acquisitionSupported && survey.registers["0x20100"] == "0x00010000")
        try rejects(BoardSurvey(role, other, report))
        try rejects(BoardSurvey(role, target, Array(report.dropLast())))
        for (i, v) in [(0, UInt64(0x30010000)), (0, 0x30030100), (0, 0x30030009),
                       (0, 0xd9030000), (1, 1), (2, 1), (3, 0), (4, 1), (5, 0), (6, 0), (7, 0), (9, 0xffffffff),
                       (12, 0x001100000067abcd), (12, 0x000100000065abcd), (15, 1)] {
            var bad = report
            bad[i] = v
            try rejects(BoardSurvey(role, target, bad))
        }
        var failed = report
        failed[0] = 0x30030b09
        failed.replaceSubrange(12...15, with: [0x0001_0000_0000_0000, 0, 0, 0])
        let rejection = try BoardSurvey(role, target, failed)
        try check(!rejection.verified && rejection.fields.isEmpty && rejection.tableError == "checksum")
        #if PXIE_TOMIC
        #if PXIE_FIFO
        try check(role.alignCommand == "align-pattern-" + role.name.lowercased() + "-once")
        #else
        try check(role.alignCommand == "align-" + role.name.lowercased() + "-once")
        #endif
        let clockShared=TopazClient.version>=68
        let boot: [UInt64] = [0x1000e,clockShared ? 76 : 75,27,58,0x20100,0x10805,134000,3,0x10805,
                              0x800004c0,9,13,9,clockShared ? 0x10df : 255,0x10211,1]
        try check(try TomicReport(role,target,boot,align: false).verified)
        var wrongClock=boot
        wrongClock[PXIeTomicControlOrID]=clockShared ? 255 : 0x10df
        try check(try !TomicReport(role,target,wrongClock,align:false).verified)
        try rejects(TomicReport(role,target,boot,align: true))
        let adc: [UInt64] = [0x30016,UInt64(201+TopazClient.alignFixed),UInt64(TopazClient.alignFrames),221,0x21030,3,704000,3,0x860,0x800004c0,
                             1,1,1,0x41c,0,UInt64(100) << 32 | 1]
        try check(try TomicReport(role,target,adc,align: true).verified)
        try rejects(TomicReport(role,other,adc,align: true))
        try rejects(TomicReport(role,target,Array(adc.dropFirst()),align: true))
        try rejects(TomicReport(role,target,adc,align: false))
        for (i,val) in [(0,UInt64(0x20016)),(1,222-1),(2,6),(7,1),(8,0x10000),(9,0),(10,9),
                        (11,4),(12,8),(13,0x418),(15,1)] {
            var bad = adc
            bad[i] = val
            try check(try !TomicReport(role,target,bad,align: true).verified)
        }
        #endif
        #endif
    }
    #endif
}

private func responseChecks() throws {
    let meta: [UInt64] = [0,7,7,56,24,49,249000,1,1,1,1,0x2016c,0,0,35,672]
    var matrix = Array(repeating:[461,482,483,512],count:7)
    matrix[1][0] += 20
    matrix[2][0] -= 19
    matrix[4][3] -= 16
    matrix[5][3] += 15
    var calls = 0
    func read(_ data: [UInt64], wrong: Bool = false) throws -> OffsetResponse {
        try OffsetResponse(card:"A",id:"1",meta:data) { index in
            calls += 1
            var m: [UInt64] = [0x7f00,0x60202004,0x02000301,0,0x02000301,0x60202005,
                               0x60202007,0x60202004,5,96,2,800,0x2016c,0,0x8e0,0]
            m[0] |= UInt64(wrong ? 1 : index) << 16
            let words = matrix[index-1].map { UInt64($0 ^ 512) }
            return try FifoSnapshot(card:"A",id:"1",normal:true,meta:m,diagnostic:true) { _ in
                (0..<16).map { i in words[2*(i%2)] | words[2*(i%2) + 1] << 32 }
            }
        }
    }
    let result = try read(meta)
    try check(result.verified && calls == 7 && result.bothOffsetsDetected)
    try check(result.lanes.map(\.candidate) == [0,nil,nil,1])
    try check(result.lanes[0].delta0 == 39 && result.lanes[3].delta1 == -31)
    try rejects(read(meta,wrong:true))
    try rejects(OffsetResponse.analyze([[1,2,3]]))
    for i in meta.indices {
        var bad = meta
        bad[i] = UInt64.max
        try rejects(read(bad))
    }
    for (k,v) in [(0,UInt64(4)),(1,6),(2,6),(3,49),(4,22),(5,47),(6,238000),(7,0),
                  (8,0),(9,0),(10,0),(11,0),(12,1),(13,1),(14,24),(15,670)] {
        var bad = meta
        bad[k] = v
        if k == 1 { bad[2] = 6 }
        calls = 0
        try check(try !read(bad).verified && calls == 0)
    }
    matrix[3][1] += 6
    try check(try !read(meta).verified)
    matrix[3][1] -= 6
    matrix[4][0] += 17
    try check(try !read(meta).bothOffsetsDetected)
    matrix[4][0] -= 17
    matrix[2][0] += 26
    try check(try !read(meta).bothOffsetsDetected)
}

private func fifoChecks() throws {
    let good: [UInt64] = [0x1e00,0,0x02000301,0,0x02000301,1,3,0,4,96,4,801,0x2016c,0,0x8e0,0]
    var words = (0..<96).map { UInt32(0xabcd0000) | (($0 / 4) % 11 == $0 % 4 ? 511 : 512) }
    var calls = 0
    func frame(_ meta: [UInt64], normal: Bool = false, cut: Bool = false) throws -> FifoSnapshot {
        try FifoSnapshot(card: "A", id: "0x1", normal: normal, meta: meta) { block in
            calls += 1
            let start = 32 * block
            return stride(from: start, to: start + (cut ? 30 : 32), by: 2).map {
                UInt64(words[$0]) | UInt64(words[$0+1]) << 32
            }
        }
    }
    try responseChecks()
    let f = try frame(good)
    try check(calls == 3 && f.patternMatched == true && f.verified)
    try check(f.rawWords == words && f.codes.count == 96 && f.codes[0] == 1023 && f.codes[1] == 0)
    try check(f.indices(lane: -1) == Array(0..<96) && f.indices(lane: 4).isEmpty)
    try check((0..<4).flatMap { f.indices(lane: $0) }.sorted() == Array(0..<96))
    try check(f.indices(lane: 2).count == 24 && f.indices(lane: 2).last == 94)
    let csv = String(decoding: try f.csv(), as: UTF8.self)
    try check(csv.hasPrefix("card,source,sequence,index,word,code10\nA,internalFlash11,0,0,"))
    try check(csv.split(separator: "\n").count == 97)
    var normal = good
    normal[0] |= 0x10100
    try check(try frame(normal, normal: true).patternMatched == nil)
    try check(try frame(normal, normal: true).verified)
    var forced = normal
    forced[0] |= 0x2000
    forced[8] = 5
    try check(try frame(forced, normal: true).completionPulse)
    try check(try frame(forced, normal: true).verified)
    try check(try frame(forced, normal: true).sequence == 1)
    forced[0] &= 0xffff
    try rejects(frame(forced, normal: true))
    forced[0] |= 65 << 16
    try rejects(frame(forced, normal: true))
    try rejects(frame(normal))
    try rejects(frame(good, normal: true))
    try rejects(frame(good, cut: true))
    try rejects(frame(Array(good.dropFirst())))
    for (i, value) in [(0, UInt64(0x1eff)), (2, 0), (8, 6), (9, 97), (10, 8193), (11, UInt64.max)] {
        var bad = good
        bad[i] = value
        try rejects(frame(bad))
    }
    for (i, value) in [(0, UInt64(0x1e0a)), (1, 1), (3, 0x4000), (4, 123), (5, 0), (6, 1),
                       (7, 1), (8, 3), (9, 95), (10, 1), (12, 0), (13, 1), (14, 0x10060), (15, 8)] {
        var bad = good
        bad[i] = value
        calls = 0
        let record = try frame(bad)
        try check(!record.verified && record.codes.isEmpty && calls == 0)
        try rejects(record.csv())
    }
    for i in words.indices {
        words[i] ^= 1
        try check(try !frame(good).verified)
        words[i] ^= 1
    }
    words[64] = UInt32.max
    try rejects(frame(good))
    try check(!FifoSnapshot.isFlash([0, 1]))
    try check(!FifoSnapshot.isFlash(Array(repeating: 1023, count: 96)))
    try check(!FifoSnapshot.isFlash((0..<96).map { $0 % 11 == 0 ? 1024 : 0 }))
}

private func dualMode(_ dir: URL) throws {
    var s = ScopeSettings.preset(.finite)
    let fast = try s.plan()
    try check(fast.payloadScope == "allRecords" && fast.streaming == nil)
    try check(fast.dma.strategy == "captureThenFetch" && !fast.dma.verifiedOnHardware)
    try check(fast.candidateRateHz == 2.5e9 && fast.decimationFrom1250MHz == nil)
    try check(fast.dma.aggregateSourceBytesPerSecond == 20e9 && fast.payloadBytes == 64_000_000)
    try check(fast.dma.chunksPerRecord == 4 && fast.dma.lastChunkSamples == 213_568)
    try check(fast.dma.recordsToArm == 8 && fast.dma.hostPayloadBytesByCard["A"] == 2_097_152)
    try check(fast.synchronization.armOrder == ["B", "A"] && fast.synchronization.event == "referencePerRecord")
    try check(fast.synchronization.referenceClock == "PXI_CLK10" && fast.synchronization.drivesTriggerLine)
    try check(!fast.synchronization.referenceLockVerified && !fast.synchronization.samplePhaseVerified)
    s.samples = 262_144
    try check(try s.plan().dma.lastChunkSamples == 262_144)
    s.samples += 1
    try check(try s.plan().dma.lastChunkSamples == 1)
    s.trigger.source = "B1"
    try check(try s.plan().synchronization.armOrder == ["A", "B"])
    s.trigger = Trigger(mode: .digital, source: "B.PFI1")
    try check(try s.plan().synchronization.leader == "B")
    s.trigger.source = "PXI_TRIG5"
    let external = try s.plan().synchronization
    try check(!external.drivesTriggerLine && external.proposedTriggerLine == "PXI_TRIG5")
    s.channels["A0"]!.enabled = false
    s.channels["A1"]!.enabled = false
    s.trigger = Trigger(mode: .software, source: "A0")
    let one = try s.plan().synchronization
    try check(one.armOrder == ["B"] && one.referenceClock == "onboard" && one.proposedTriggerLine == nil)
    s = ScopeSettings.preset(.continuous)
    let live = try s.plan()
    try check(live.dma.strategy == "decimateThenStream" && live.dma.recordsToArm == nil)
    try check(live.dma.chunksPerRecord == nil && live.dma.lastChunkSamples == nil)
    try check(live.payloadScope == "oneBlock" && live.synchronization.event == "commonStart")
    try check(live.decimationFrom1250MHz == 250 && live.candidateRateHz == 5e6)
    try check(live.dma.aggregateSourceBytesPerSecond == 40e6 && live.payloadBytes == 524_288)
    try check(live.streaming?.ringBytes == 4_194_304 && live.streaming?.throughputVerified == false)
    try check(live.streaming?.maxRateWithBudgetHz == 6.25e6)
    try near(live.streaming?.bufferTimeS, 6 * 0.0131072)
    try check(live.streaming?.rawRateFits==true && live.streaming?.rawRingFits==true)
    try check(live.streaming?.rawRingBytes==8_388_608 && live.streaming?.rawBytesPerSecond==80e6)
    try check(live.streaming?.rawRingBytesByCard==["A":4_194_304,"B":4_194_304])
    var legacyStream=s
    legacyStream.minimumRateHz=10e6
    let old=try legacyStream.plan()
    try check(old.streaming?.rawBytesPerSecond==160e6 && old.streaming?.rawRateFits==false)
    legacyStream.channels["B1"]!.enabled=false
    try check(try legacyStream.plan().streaming?.rawBytesPerSecond==160e6)
    legacyStream.channels["B0"]!.enabled=false
    let oneRaw=try legacyStream.plan()
    try check(oneRaw.streaming?.rawRateFits==true && oneRaw.streaming?.rawBytesPerSecond==80e6)
    try near(oneRaw.streaming?.maxRateWithBudgetHz,12.5e6)
    var huge=s
    huge.samples=1_048_576
    huge.stream.ringDepth=17
    try check(try huge.plan().streaming?.rawRingFits==false)
    try check(live.streaming?.ringBytes == live.dma.hostPayloadBytesByCard.values.reduce(0, +))
    for edit: (inout ScopeSettings) -> Void in [
        { $0.records = 2 }, { $0.pretrigger = 1 }, { $0.trigger.mode = .edge },
        { $0.trigger.delayS = 1 }, { $0.trigger.holdoffS = 1 },
        { $0.minimumRateHz = 12_500_000.0.nextUp }, { $0.minimumRateHz = 2.5e9 },
        { $0.samples = 0 }, { $0.samples = 1025 }, { $0.samples = 1_048_640 },
        { $0.stream.ringDepth = 2 }, { $0.stream.ringDepth = 65 },
        { $0.stream.ringDepth = 33; $0.samples = 1_048_576 },
        { $0.stream.sharedBudgetBytesPerSecond = Int.max },
        { $0.stream.sharedBudgetBytesPerSecond = 49_999_999 }
    ] {
        var bad = s
        edit(&bad)
        try rejects(bad.plan())
    }
    s.minimumRateHz = 12_500_000
    try check(try s.plan().decimationFrom1250MHz == 100)
    s.channels["B1"]!.enabled = false
    s.stream.sharedBudgetBytesPerSecond = 2_000_000_000
    s.minimumRateHz = 180_000_000
    try rejects(s.plan()) // 208 MS/s on busy card exceeds 800 MB/s.
    s.minimumRateHz = 175_000_000
    try near(try s.plan().candidateRateHz, 1.25e9 / 7, 1e-6)
    let file = dir.appendingPathComponent("acquisition.json")
    s = ScopeSettings.preset(.continuous)
    try json(s).write(to: file)
    try check(try ScopeSettings.load(file) == s)
    s = ScopeSettings()
    var legacy = try JSONSerialization.jsonObject(with: json(s)) as! [String: Any]
    legacy["mode"] = nil
    try JSONSerialization.data(withJSONObject: legacy).write(to: file)
    try rejects(ScopeSettings.load(file))
    legacy["stream"] = nil
    try JSONSerialization.data(withJSONObject: legacy).write(to: file)
    try check(try ScopeSettings.load(file) == s)
    legacy["extra"] = false
    try JSONSerialization.data(withJSONObject: legacy).write(to: file)
    try rejects(ScopeSettings.load(file))
}

private func dmaMappingReport() throws {
    func pair(_ low: UInt64, _ high: UInt64) -> UInt64 { low | high << 32 }
    let good: [UInt64] = [pair(0,4),0,pair(1,2),pair(32,48),pair(1234,42),pair(0x21070,9),
        0x10,pair(4,65531),pair(0,1),pair(2,3),pair(4,5),pair(6,7),pair(8,9),pair(4,4),pair(0x99,12),7]
    func report(_ v: [UInt64]) throws -> DMAMapping {
        try DMAMapping(card: "B", id: "0x1234", values: v)
    }
    let map = try report(good)
    try check(map.verified && !map.busMasterRequested && !map.dmaTransferVerified)
    try check(map.completed == 4 && map.prepared == 4 && map.buffersIntact)
    try check(map.elapsedUS == 1234 && map.registerReads == 42 && map.pciRestored)
    try check(map.enginesWithStartBit == [2] && map.enginesWithStopBit.count == 15)
    try check(map.requires64Bit == [false,false,true,true] && map.directionFlags == [1,2,1,2])
    try check(map.registers["0x24800"] == "0x00000004" && map.registers["0x21070"] == map.lastValue)
    try rejects(report(Array(good.dropLast())))
    for (i, v) in [(0,UInt64(1)), (1,3), (2,0), (2,pair(32,1)), (3,pair(32,32)),
                   (4,pair(1234,41)), (5,0), (6,0xffffffff), (8,0xffffffff), (12,0),
                   (13,pair(4,3)), (14,0), (15,3)] {
        var bad = good
        bad[i] = v
        try check(try !report(bad).verified)
    }
    for (i, v) in [(0,UInt64(33)), (1,1<<32), (6,1<<32), (7,65536), (13,pair(3,4)),
                   (14,0x100), (14,pair(1,16)), (15,8)] {
        var bad = good
        bad[i] = v
        try rejects(report(bad))
    }
}

private func streamProof(_ link:[UInt64], _ details:[UInt64], normal:Bool=PXIeStreamNormalADC==1) throws {
    func pair(_ a: Int, _ b: Int) -> UInt64 { UInt64(a) | UInt64(b)<<32 }
    let n=PXIeStreamBlocks, step=PXIeStreamBlockBytes
    let offset=PXIeStreamFirst, first=step+8500, last=first+step*n
    let size=PXIeStreamWindowBytes
    let summary:[UInt64]=[pair(n,n),pair(n-1,1),pair(last,last),pair(PXIeStreamDivisor,PXIeStreamNormalADC),
        pair(step,PXIeStreamOverlap),pair(PXIeStreamStride,PXIeStreamDeadlineUS),pair(75,80),1024,pair(5,0xc03),pair(2,n+1),0,0,0,0,0,0]
    let serial=4+PXIeStreamBiasMinReads
    let reads=92+5*(n+1)+n+3+3+serial+4
    let writes=48+n+1+PXIeStreamBiasWrites+2*(n+3+3)
    var meta:[UInt64]=[pair(0,10),pair(0x7c7f,1),pair(reads,writes),UInt64(PXIeStreamDeadlineUS+60000),0,pair(1,3),pair(5,1),
        pair(n+3,40),UInt64(first),0,UInt64(last),0,pair(0xc03,PXIeStreamDivisor),211,pair(65535,65535),pair(0x402,0x40402)]
    let timing:[UInt64]=[0,pair(2,16),pair(2,211),pair(0x8e0,0x80000440),pair(3,serial),pair(4,2),
        pair(2048,PXIeStreamStride),pair(PXIeStreamDivisor,step),UInt64(0xf004 | PXIeStreamBiasProof<<8),2,pair(0x103,0x205),0,0,0,0,0]
    var count=0
    func block(_ bad:Int=0,_ s:[UInt64]?=nil) throws -> StreamBlocks {
        count=0
        return try StreamBlocks(card:"A",id:"0x123",summary:s ?? summary) { selector in
            if selector==PXIeStreamMeta { return meta }
            if selector==PXIeStreamTrace { return timing }
            let i=(selector-offset)/PXIeStreamSelectorStride, k=(selector-offset)%PXIeStreamSelectorStride
            guard selector>=offset && i<n else { throw ScopeError("bad selector") }
            if k==PXIeStreamProgress {
                let t=1152+step/8*(i+1), b=first+i*step
                return [pair(i,i*step),pair(t+20,t+1950),pair(t,t+10),UInt64(b),pair(5,0xc03),
                        pair(t+step/8,t+step/8+10),UInt64(b+step),pair(bad==1 && i==1 ? 10 : 5,0xc03),0,0,0,0,0,0,0,0]
            }
            if k==PXIeWaveQuery {
                var l=link
                l[PXIeLinkCount]=UInt64(size)
                l[PXIeLinkTiming]=pair(1900,1600)
                return l
            }
            if k==PXIeWaveDetails {
                var v=details
                v[7]=pair(0,size); v[10]=pair(0,size); v[11]=pair(2,size/8)
                v[15]=pair(size,PXIeWaveBufferBytes)
                v[0]=pair(4095,1+((i*step/128)<<16))
                if bad==2 && i==2 { v[0]=pair(4095,1) }
                return v
            }
            guard (PXIeWaveFirst...PXIeStreamLast).contains(k) else { throw ScopeError("bad payload selector") }
            count+=1
            var values=[UInt64]()
            let base=i*step/8+(k-PXIeWaveFirst)*16+(bad==3 && i==1 ? 1 : 0)
            for group in base..<(base+16) {
                var word:UInt64=0
                for lane in 0..<4 {
                    let symbol:UInt64=normal ? UInt64((group+lane)%73)*64 :
                        (group%11==lane ? 0xd540 : 0x7fc0)
                    word |= symbol<<(lane*16)
                }
                values.append(word)
            }
            return values
        }
    }
    let good=try block()
    try check(good.verified && count==size/128*n && good.matched==n-1)
    try check(good.data().count==n*step)
    for bad in 1...3 { try check(!block(bad).verified) }
    for bad in [pair(PXIeStreamStartupPolls+1,n+1),pair(2,n+2)] {
        var tamper=summary
        tamper[9]=bad
        try rejects(block(0,tamper))
    }
    var denied=summary
    denied[1]=UInt64(n-1)
    let rejected=try block(0,denied)
    try check(!rejected.verified && count==0 && rejected.rejected.count==n)
    try rejects(rejected.data())
    meta[8]+=1
    try check(!block().verified)
    try check(StreamBlocks.canStart([[:],[:]],card:"A"))
    try check(!StreamBlocks.canStart([[:],[:]],card:"B"))
    try check(!StreamBlocks.canStart([[:],["StreamFailure":0]],card:"A"))
    var cached=["StreamPrior":0,"StreamReady":1,"StreamFailure":0,"StreamFlags":0x7c7f,"StreamEntered":n,
                "StreamCompleted":n,"StreamMatches":n-1,"StreamDivisor":PXIeStreamDivisor,
                "StreamIdle":1,"StreamStopped":65535,"StreamRetained":0,"StreamRestored":1,"StreamStable":last,"StreamBias":PXIeStreamBiasProof]
    try check(StreamBlocks.canStart([cached,[:]],card:"B"))
    let fresh=["PCICommand":0,"Recheck":2]
    try check(RingReport.canStart([fresh,fresh],card:"A"))
    try check(!RingReport.canStart([fresh,fresh],card:"B"))
    try check(!RingReport.canStart([cached,fresh],card:"B"))
    try check([7,11,13,17,19,31,0,-1].allSatisfy {RingReport.limit($0)==0})
    let sweepDurations=[6,9,15]
    try check(sweepDurations.map(RingReport.limit)==[782,586,391])
    try check(sweepDurations.map(RingReport.divider)==[2500,5000,12500])
    try check(sweepDurations.allSatisfy { seconds in
        RingReport.clockCheck(seconds) && !RingReport.durations.contains(seconds) &&
        !RingReport.duoDurations.contains(seconds) &&
        RingReport.nextRound([fresh,fresh],card:"A",seconds:seconds)==nil
    })
    try check([4,10,30].map(RingReport.limit)==[1042,2605,7813])
    var priorRing=cached.merging(fresh) {_,new in new}
    priorRing["RingLimit"]=1042
    priorRing["RingEarly"]=1
    priorRing["RingRound"]=1
    priorRing["RingClosed"]=1
    priorRing["RingPrevious"]=0
    priorRing["RingHighWater"]=1
    priorRing["RingAck"]=n-1
    priorRing["StreamStable"]=(last+63)&(~63)
    try check(!StreamBlocks.published(priorRing))
    try check(!RingReport.canStart([priorRing,fresh],card:"A"))
    try check(RingReport.canStart([priorRing,fresh],card:"B"))
    try check(RingReport.nextRound([priorRing,priorRing],card:"A")==2)
    for seconds in RingReport.durations {
        var varied=priorRing
        varied["RingLimit"]=RingReport.limit(seconds)
        varied["StreamDivisor"]=RingReport.divider(seconds)
        if RingReport.wraps(seconds) {
            let version=seconds==45 ? 184:186
            let peer=fresh.merging(["ProbeVersion":version]){_,v in v}
            varied["ProbeVersion"]=version-1
            varied["RingSource"]=0
            try check(RingReport.closedRound(varied)==nil)
            varied["ProbeVersion"]=version
            try check(RingReport.closedRound(varied)==1)
            try check(RingReport.nextRound([varied,varied],card:"A")==nil)
            try check(RingReport.nextRound([varied,peer],card:"A",seconds:seconds)==nil)
            try check(RingReport.nextRound([varied,peer],card:"B",seconds:seconds)==1)
            try check(RingReport.nextRound([varied,peer],card:"B",seconds:4)==nil)
            try check(RingReport.nextRound([peer,peer],card:"A",seconds:seconds)==1)
            try check(RingReport.nextRound([peer,fresh],card:"A",seconds:seconds)==nil)
            for other in [45,180,900] where other != seconds {
                try check(RingReport.nextRound([varied,peer],card:"B",seconds:other)==nil)
            }
            for (edge,laps) in [(8738,0),(17479,1),(26220,2),(34961,3),(43702,4)] where edge < RingReport.limit(seconds) {
                for count in edge...edge+4 {
                    var candidate=varied
                    candidate["StreamCompleted"]=count;candidate["StreamEntered"]=count
                    candidate["StreamMatches"]=count-1-laps-(count==edge+4 ? 1:0)
                    candidate["StreamStable"]=(laps+1)*268435456+65536
                    candidate["RingAck"]=count-1
                    try check((RingReport.closedRound(candidate)==1)==(count==edge || count==edge+4))
                }
            }
            continue
        }
        let minVersion:Int
        switch RingReport.divider(seconds) {
        case 500: minVersion=137
        case 750: minVersion=183
        case 6250: minVersion=170
        case 1250,2500,5000,12500: minVersion=86
        default: throw ScopeError("unverified stream divider")
        }
        varied["ProbeVersion"]=minVersion
        if minVersion>=87 {
            try check(!RingReport.canStart([varied,priorRing],card:"A"))
            varied["RingSource"]=0
        }
        try check(RingReport.nextRound([varied,priorRing],card:"A")==2)
        if RingReport.periodNS(seconds) != 1000 {
            varied["ProbeVersion"]=minVersion-1
            try check(!RingReport.canStart([varied,priorRing],card:"A"))
            varied["ProbeVersion"]=minVersion
            varied["RingLimit"]=2605
            try check(!RingReport.canStart([varied,fresh],card:"B"))
        }
        varied["StreamDivisor"]=1249
        try check(!RingReport.canStart([varied,fresh],card:"B"))
    }
    var again=priorRing
    again["RingRound"]=2
    again["RingPrevious"]=priorRing["StreamStable"]
    try check(!RingReport.canStart([again,priorRing],card:"B"))
    try check(!RingReport.canStart([again,priorRing],card:"A"))
    again["RingClosed"]=2
    try check(RingReport.nextRound([again,priorRing],card:"B")==2)
    try check(!RingReport.canStart([again,fresh],card:"B"))
    again["RingRound"]=PXIeRingRounds
    again["RingClosed"]=PXIeRingRounds
    try check(!RingReport.canStart([again,again],card:"A"))
    for key in ["RingEarly","StreamRestored","StreamMatches","StreamStopped","StreamReady","RingLimit","Recheck",
                "RingRound","RingClosed","StreamStable","RingHighWater","RingAck"] {
        var bad=priorRing
        bad[key]=0
        try check(!RingReport.canStart([bad,fresh],card:"B"))
    }
    for key in ["LiveFailure","CrossArmed","ListenReady","RingLimit","StreamFailure","AgainRecordReady"] {
        var bad=fresh
        bad[key]=0
        try check(!RingReport.canStart([priorRing,bad],card:"B"))
    }
    cached["StreamMatches"]=1
    try check(!StreamBlocks.canStart([cached,[:]],card:"B"))
}

private func waveReport(waitReference: Bool = PXIeRecordWaitReference==1) throws {
    func pair(_ a: UInt64, _ b: UInt64) -> UInt64 { a | b<<32 }
    let size=UInt64(PXIeWaveBytes)
    let chunks=PXIeWaveBytes/128
    let link: [UInt64] = [pair(0,12),pair(0xeff,1),pair(3,3),pair(4800,1600),pair(200,81),0,
        pair(65535,65535),2,pair(2,0x4001),pair(1,0x10004001),pair(2,0x1000c001),size,
        pair(0x40402,0x40402),48,pair(1,1),0]
    let v: [UInt64] = [pair(4095,1),pair(0,4096),4096,pair(0,512),0,pair(1,0x401),pair(1+(0xd3<<16),211),
        pair(0,size),pair(0x101,0x40101),pair(512,512),pair(0,size),pair(2,size/8),
        pair(0x40402,1),pair(0x9999c010,0x9999c010),pair(211,0x10004001),pair(size,UInt64(PXIeWaveBufferBytes))]
    var samples=[UInt16]()
    for i in 0..<(PXIeWaveBytes/2) { samples.append(i/4%11==i%4 ? 341 : 1023) }
    var called=0
    func read(_ a:[UInt64],_ b:[UInt64], _ record:Int=1, normal:Bool=false, split:Bool=false) throws -> DMAWave {
        called=0
        return try DMAWave(card:"A",id:"0x123",link:a,details:b,record:record,normal:normal,split:split) { selector in
            let base=PXIeWaveFirst+(record-1)*PXIeWaveSelectorStride
            try check(selector==base+called)
            called+=1
            let start=(selector-base)*64
            var data=[UInt64]()
            for i in stride(from:start,to:start+64,by:4) {
                var word: UInt64=0
                for j in 0..<4 { word |= UInt64(samples[i+j]) << (16*j) }
                data.append(word)
            }
            return data
        }
    }
    #if PXIE_DMA_STAMP
    try streamProof(link,v)
    #endif
    let wave=try read(link,v)
    let retained=samples
    samples=retained.map { ($0 ^ UInt16(512)) << 6 }
    try check(!read(link,v,normal:true).verified)
    try check(read(link,v).payloadQualified)
    let liveMeta:[UInt64]=[pair(0,10),pair(0x7c7f,1),pair(120,67),5800,0,pair(1,3),pair(5,1),
        pair(5,40),40960,0,49152,0,pair(0xc03,250),211,pair(65535,65535),pair(0x402,0x40402)]
    let liveTiming:[UInt64]=[0,pair(2,16),pair(2,211),pair(0x8e0,0x80000440),pair(3,4),pair(4,2),
        pair(2048,262144),pair(250,4160),0xf004,2,pair(259,517),0,0,0,0,0]
    let cursor:[UInt64]=[pair(0,111552),111552,pair(120,130),9088]+Array(repeating:0,count:12)
    let liveProgress:[UInt64]=[pair(3,1),pair(1150,1330),pair(880,900),32768,5,pair(1110,1140),40960,5,
        pair(1340,1360),49152,5,pair(size+4160,5000),pair(1,UInt64(PXIeLiveNormalADC)),1,0,0]
    let pattern=samples
    samples=[pattern,(0..<samples.count).map { UInt16(($0%17)*64) }][PXIeLiveNormalADC]
    var splitLink=link, splitDetails=v
    splitLink[4]=pair(240,82)
    splitDetails[11]=pair(6,size/8)
    let liveWave=try read(splitLink,splitDetails,normal:PXIeLiveNormalADC==1,split:true)
    let credits:[UInt64]=[pair(2,2),pair(8192,8192),pair(1150,1200),pair(0,2),pair(8448,16640),
        pair(1201,1330),pair(0,6),0,0,0,0,0,0,0,0,0]
    samples=pattern
    func window(_ meta:[UInt64],_ trace:[UInt64],_ progress:[UInt64]) throws -> LiveWindow {
        try LiveWindow(wave:liveWave,meta:meta,timing:trace,progress:progress,credits:credits,cursor:cursor)
    }
    for (phase,period) in [([3,2,8,7],22),([0,8,5,2],11),([3,3,3,3],44)] {
        for i in samples.indices { samples[i] = i/4%11==phase[i%4] ? 0xd540 : 0x7fc0 }
        let short=try read(link,v)
        try check(short.shortestPeriodWords==period && short.payloadQualified)
        samples[samples.count-1]^=64
        try check(!read(link,v).payloadQualified)
    }
    samples=pattern
    for i in 1...6 {
        var changed=credits
        changed[i] = (i%3==2) ? pair(1100,1000) : changed[i]^1
        let invalid=try LiveWindow(wave:liveWave,meta:liveMeta,timing:liveTiming,progress:liveProgress,credits:changed,cursor:cursor)
        try check(!invalid.verified && !invalid.creditVerified)
    }
    var second=liveProgress
    second[13]=2
    try rejects(window(liveMeta,liveTiming,second))
    var cursor2=cursor, timing2=liveTiming
    cursor2[0]=pair(111552,111552)
    timing2[14]=111552
    func repeated(_ timing:[UInt64],_ evidence:[UInt64],_ previous:Int=111552) throws -> LiveWindow {
        try LiveWindow(wave:liveWave,meta:liveMeta,timing:timing,progress:second,credits:credits,cursor:evidence,pass:2,previous:previous)
    }
    let again=try repeated(timing2,cursor2)
    try check(repeated(liveTiming,cursor2).verified)
    try check(!repeated(timing2,cursor2,0).verified)
    timing2[14]=111488
    try check(!repeated(timing2,cursor2).verified)
    for (i,value) in [(0,pair(111552,111488)),(1,111488),(2,pair(1000,1100)),(3,111552),(3,pair(1024,1)),(3,0)] {
        var bad=cursor2
        bad[i]=value
        try check(!repeated(liveTiming,bad).verified)
    }
    try check(again.verified && again.pass==2)
    let goodLive=["Ready":1,"Failure":0,"Flags":0x7c7f,"State":5,"Idle":1,"Issued":2,"CompletedGrants":2,"Initial":0,"Fresh":9024,"Stable":111552,
                  "Observed":3,"Ratio":250,"Progress":1,"Payload":1,"DMA":0xeff,"DMAFailure":0,"Stopped":65535,
                  "Completed":3,"Prepared":3,"Bytes":16640,"Restored":1,"Reads":130,"Writes":82]
    var checkpoints=[[String:Int](),[String:Int]()]
    for i in 0...4 {
        for n in 0..<4 {
            let candidate=LiveWindow.canRead(checkpoints,card:n%2==0 ? "A" : "B",pass:1+n/2)
            try check(candidate==(n==i))
        }
        if i<4 {
            let prefix=i<2 ? "Live" : "Repeat"
            for (k,value) in goodLive { checkpoints[i%2][prefix+k]=value }
        }
    }
    let valid=try window(liveMeta,liveTiming,liveProgress)
    try check(valid.verified && !valid.synchronized && !valid.continuousVerified)
    for (i,value) in [(0,pair(2,1)),(1,pair(1139,1330)),(1,pair(1200,1341)),(3,size+64),
                      (4,3),(6,32768),(8,pair(1340,5000)),(9,pair(49152,1)),(9,262144),(10,10),(12,pair(0,UInt64(PXIeLiveNormalADC)))] {
        var bad=liveProgress
        bad[i]=value
        try check(!window(liveMeta,liveTiming,bad).verified)
    }
    try rejects(window(liveMeta,liveTiming,[]))
    for i in [0,1,2,4,5,6,7,8,9,10,11,12,13,14,15] {
        var bad=liveMeta
        bad[i]^=(i==12 ? 256 : 1)
        try check(!window(bad,liveTiming,liveProgress).verified)
    }
    for i in [0,1,2,3,4,5,8,14,15] {
        var bad=liveTiming
        bad[i]^=1
        try check(!window(liveMeta,bad,liveProgress).verified)
    }
    try check(!wave.payloadQualified)
    samples=Array(repeating:UInt16(0x40),count:PXIeWaveBytes/2)
    try check(!read(link,v,normal:true).verified)
    samples[17]=0xffc0
    let adc=try read(link,v,normal:true)
    try check(adc.normalADC && adc.verified && adc.payloadQualified && adc.signed10Aligned && !adc.internalPatternVerified)
    samples[1927]=1
    try check(!read(link,v,normal:true).verified)
    samples=retained
    let bytes=try wave.data()
    for state: UInt64 in [0x13,0xd3,0x1b,0x53,0x93,0x113] {
        for slot in [6,14] {
            var candidate=v
            candidate[slot] = slot==6 ? pair(1+(0x13<<16),state) : pair(state,0x10004001)
            let status=try read(link,candidate)
            let good=state==0x13 || state==0xd3 || (slot==6 && state==0x93)
            try check(status.verified==good && called==(good ? chunks : 0))
        }
    }
    for leading: UInt64 in [0,0x13,0x53,0x93,0xd3,0x193] {
        var first=v
        first[6]=pair(1+(leading<<16),0x93)
        let a=try read(link,first)
        try check(a.firstSeekState==String(format:"0x%08X",leading) && a.seekPolls==1)
        try check(a.verified==[0x13,0x93,0xd3].contains(leading))
    }
    _ = try read(link,v)
    try check(wave.verified && called==chunks && wave.rawWords16==samples && wave.transferVerified)
    try check(wave.shortestPeriodWords==44 && wave.testEncoding=="offset10" && !wave.timebaseVerified)
    try check(bytes.count==PXIeWaveBytes && bytes[0]==85 && bytes[1]==1 && bytes[2]==255 && bytes[3]==3)
    for (shift,xor) in [(6,0),(0,512),(6,512)] {
        let shifted=samples.map { ($0 ^ UInt16(xor)) << shift }
        try check(DMAWave.pattern(shifted) != nil)
    }
    let goodWave = ["Failure":0,"Ready":1,"Restored":1,"Prepared":3,"Completed":3,
                    "DMA":0xeff,"Stopped":65535,"Flags":4095,"Route":1,"Changed":PXIeWaveBytes/8,
                    "Bytes":PXIeWaveBytes,"Reads":200,"Writes":81,"Evidence":48]
    for mask in 0..<16 {
        var boards=[[String:Int](),[String:Int]()]
        for index in 0..<4 where mask & (1<<index) != 0 {
            let prefix=index%2==0 ? "Wave" : "SecondWave"
            for (key,number) in goodWave { boards[index/2][prefix+key]=number }
        }
        for index in 0..<4 {
            let ok=DMAWave.canRead(boards,card:index<2 ? "A" : "B",record:index%2+1)
            try check(ok==(mask==(1<<index)-1))
        }
    }
    try check(!DMAWave.canRead([["WaveFailure":0],[:]],card:"A",record:1))
    try check(!DMAWave.canRead([[:],["SecondWaveFailure":1]],card:"A",record:1))
    try check(!DMAWave.canRead([[:],[:]],card:"A",record:3))
    var next=v
    next[0]=pair(4095,257)
    if waitReference {
        var shifted=next
        shifted[0]=pair(4095,257+(50<<16))
        try check(read(link,shifted,2).slotOffsetBytes==6400)
        shifted[0]=pair(4095,257+(2047<<16))
        try rejects(read(link,shifted,2))
    }
    let segment=try read(link,next,2)
    try check(segment.verified && segment.record==2 && segment.slotStartBytes==262144 && called==chunks)
    try rejects(read(link,next))
    try rejects(read(link,v,2))
    try rejects(read(link,v,0))
    try rejects(read(link,next,3))
    samples[64] ^= 1
    let unexpected=try read(link,v)
    try check(!unexpected.verified && unexpected.transferVerified && unexpected.shortestPeriodWords==nil)
    samples[64] ^= 1
    var bad=link
    bad[PXIeLinkCount]=0
    try check(!read(bad,v).verified && called==0)
    try rejects(DMALink(card:"A",id:"0x123",values:link,wide:true,stamp:true,wave:true))
    try check(!DMALink(card:"A",id:"0x123",values:link,wide:true).verified)
    for i in 0..<15 {
        var wrong=v
        wrong[i] = wrong[i]==0 ? 1 : 0
        if i==9 { wrong[i]=pair(512,size) }
        if i==3 { wrong[i]=pair(512,512) }
        try check(!read(link,wrong).verified && called==0)
    }
    try rejects(DMAWave(card:"A",id:"0x1",link:link,details:v) { _ in [] })
    try rejects(DMAWave(card:"A",id:"0x1",link:link,details:v) { _ in Array(repeating:0x7e7f7c7d7a7b7879,count:16) })
    samples=Array(repeating:0,count:PXIeWaveBytes/2)
    try check(!read(link,v).verified && called==chunks)
}

private func recordReport(waitReference: Bool = PXIeRecordWaitReference==1) throws {
    func pair(_ a: UInt64, _ b: UInt64) -> UInt64 { a | b<<32 }
    let reads=UInt64(PXIeRecordBiasMinReads)
    let writes=UInt64(PXIeRecordRouteWrites+PXIeRecordBiasWrites)
    let source=UInt64(4 | (PXIeRecordBiasProof<<8) | (PXIeRecordWaitReference==1 ? 0xf000 : 0))
    let v: [UInt64] = [pair(0,10),pair(32767,1),pair(100+reads,51+writes),1850+UInt64(PXIeRecordBiasWait),0,pair(1,10),pair(10,1),
        pair(1,1024),4160,2,4160,2,pair(0,UInt64(PXIeRecordDivisor)),211,pair(65535,65535),pair(0x40402,0x402)]
    let t: [UInt64] = [pair(4,4),pair(2,16),pair(2,211),pair(0x8e0,0x80000440),
        pair(3,4+reads),pair(4,2),pair(2048,262144),pair(UInt64(PXIeRecordDivisor),4160),source,1,266,0,0,0,0,0]
    func read(_ a: [UInt64], _ b: [UInt64]) throws -> FiniteRecord {
        try FiniteRecord(card:"A",id:"0x123",meta:a,trace:b)
    }
    if waitReference {
        var delayed=v, trace=t
        delayed[2]=pair(103+reads,61+writes)
        delayed[5]=pair(1,5)
        delayed[7]=pair(4,1064)
        trace[8]=pair(source,12)
        trace[9]=pair(4,2)
        trace[10]=pair(261,515)
        trace[11]=pair(773,1034)
        let dual=try read(delayed,trace)
        try check(dual.verified && dual.softwareReference && dual.referencePulseCount==2 && dual.referenceRouteCommands==15)
        var progress=[UInt64](repeating:0,count:16)
        progress[0]=6
        progress[1]=1
        for i in 0..<6 {
            let raw=UInt64(8256+(i%3)*16000)
            progress[2+2*i]=pair(UInt64(1300+i*500),UInt64(1330+i*500))
            progress[3+2*i]=pair(raw,UInt64(i/3))
        }
        var counted=delayed
        counted[2]=pair(127+reads,67+writes)
        func measured(_ snaps:[UInt64]) throws -> FiniteRecord {
            try FiniteRecord(card:"A",id:"0x123",meta:counted,trace:trace,progress:snaps)
        }
        let measuredRecord=try measured(progress)
        try check(measuredRecord.verified && measuredRecord.progressVerified && measuredRecord.writeProgress.count==6)
        try check(!measured(Array(repeating:0,count:16)).verified)
        for (idx,value) in [(0,UInt64(7)),(1,0),(4,pair(100,1600)),(5,64),(7,262145),
                            (9,8256),(12,pair(3700,12000)),(14,1)] {
            var tampered=progress
            tampered[idx]=value
            try rejects(measured(tampered))
        }
        trace[11]=pair(771,1034)
        try rejects(read(delayed,trace))
    }
    let observations = waitReference ? 6 : 0
    var status = ["RecordPolls":1,"RecordSources":4,"RecordPulses":0,"RecordProgressCount":observations,
                  "RecordIdlePolls":3,"RecordBytes":0,"RecordAfterBytes":0,"RecordState":10,
                  "RecordStatus":0xc03,"RecordReady":1,"RecordFailure":0,"RecordFlags":32767,
                  "RecordRestored":1,"RecordIdle":1,"RecordReads":100+4*observations,
                  "RecordWrites":51+observations+PXIeRecordRouteWrites+PXIeRecordBiasWrites,
                  "RecordStopped":65535,"RecordInitialBytes":0,"RecordInitialCount":0,
                  "RecordCount":2,"RecordAfterCount":2]
    try check(FiniteRecord.published(status))
    try check(FinitePass.first.canArm([[:],[:]],card:"A"))
    try check(!FinitePass.second.canArm([[:],[:]],card:"A"))
    try check(!FinitePass.first.canArm([[:],[:]],card:"B"))
    try check(!FinitePass.first.canArm([[:],["AgainEventsFailure":0]],card:"A"))
    try check(FinitePass.second.fields(["RecordState":5,"AgainRecordState":10])==["RecordState":10])
    try check(FinitePass.first.fields(["RecordState":5,"AgainRecordState":10])==["RecordState":5])
    try check(FinitePass.second.offset==2*PXIeWaveSelectorStride && FinitePass.first.offset==0)
    status["RecordInitialCount"]=2
    try check(!FiniteRecord.published(status) && FiniteRecord.published(status,rearmed:true))
    status["RecordInitialCount"]=0
    for count in [0,1,2,3] {
        var meta=v, trace=t
        meta[15]=pair(0x402,0x402)
        trace[15]=UInt64(count)
        try check(!read(meta,trace).verified)
        try check(FiniteRecord(card:"A",id:"0x123",meta:meta,trace:trace,rearmed:true).verified == (count==0 || count==2))
        trace[14]=64
        try check(!FiniteRecord(card:"A",id:"0x123",meta:meta,trace:trace,rearmed:true).verified)
    }
    status["RecordProgressCount"]=6-observations
    status["RecordWrites"]=51+(6-observations)+PXIeRecordRouteWrites+PXIeRecordBiasWrites
    try check(!FiniteRecord.published(status))
    let record = try read(v,t)
    try check(record.verified && !record.waveformDMAVerified && !record.calibrated)
    for missing in [0x100,0x400,0x800] {
        var trace=t
        trace[8]^=UInt64(missing)
        try check(!read(v,trace).verified)
    }
    var wait=v
    wait[2]=pair(101+reads,53+writes)
    wait[5]=pair(1,7)
    wait[7]=pair(2,1152)
    var wt=t
    wt[9]=2
    wt[10]=pair(263,522)
    try check(read(wait,wt).verified)
    wait[2]=pair(104+reads,65+writes)
    wait[5]=pair(1,2)
    wait[7]=pair(4,1076)
    wait[12]=pair(8,UInt64(PXIeRecordDivisor))
    wt[4]=pair(4,4+reads)
    wt[8]=pair(source,7)
    wt[9]=pair(4,3)
    wt[10]=pair(258,516)
    wt[11]=pair(773,1034)
    try check(read(wait,wt).verified)
    wt[10]=pair(258,260)
    try rejects(read(wait,wt))
    for (i,x) in [(0,pair(17,8)),(1,UInt64(0)),(2,pair(96,46)),(3,UInt64(250)),(4,UInt64(99)),
                  (5,pair(7,10)),(6,pair(10,10)),(7,pair(1,0)),(8,UInt64.max),(9,UInt64(1)),
                  (10,UInt64(2048)),(11,UInt64(0)),(12,UInt64(256)),(13,UInt64(3)),(14,UInt64(0)),(15,UInt64(0))] {
        var bad=v
        bad[i]=x
        do { try check(!read(bad,t).verified) } catch let error as ScopeError {
            if error.message != "Invalid onboard recording state sequence" { throw error }
        }
    }
    for i in 0...5 {
        var bad=t
        bad[i] = i==0 ? pair(4,0) : 0
        try check(!read(v,bad).verified)
    }
    try rejects(read(Array(v.dropLast()),t))
    try rejects(read(v,Array(t.dropLast())))
    var bad=t
    bad[13]=1
    try rejects(read(v,bad))
    var closed=v
    closed[8]=0
    closed[10]=0
    closed[12]=pair(0xc03,UInt64(PXIeRecordDivisor))
    let c=try read(closed,t)
    try check(c.verified && !c.recordLengthVerified && !c.triggerMetadataVerified)
    var stale=t
    stale[15]=1
    try check(!read(closed,stale).verified)
    closed[12]=0
    try check(!read(closed,t).verified)
}

private func eventsReport(hasTDC: Bool = PXIeEventHasTDC==1) throws {
    func pair(_ a: UInt64, _ b: UInt64) -> UInt64 { a | (b<<32) }
    let link: [UInt64] = [pair(0,12),pair(0xeff,1),pair(3,3),pair(4300,1600),
        pair(222,74),0,pair(65535,65535),2,pair(2,0x4002),pair(1,0x10004002),pair(2,0x1000c002),
        80,pair(0x40402,0x402),0x30,pair(1,1),0]
    let v: [UInt64] = [pair(13959,1),pair(0,2),0,pair(0x401,1),pair(0x101,0x40101),pair(0x402,1),
        pair(80,10),pair(0,88),pair(8,8),pair(2,2),pair(0xd3,0xd3),pair(0x9999c010,0x9999c010),
        pair(0,8192),pair(8192,0),pair(0xbc,1),pair(88,256)]
    let t:[UInt64]=[0x4000000156BF1A2C,0x6000000156BF1C4B,0xE000000156BF1C4B,
        0xA000156BF1C4E572,0x8000000000000462,
        0x4000000156BF2A2C,0x6000000156BF2C4B,0xE000000156BF2C4B,0xA000156BF2C4E572,
        0x8000000000000462,0,pair(2,88),0,5000,5900,0]
    func read(_ a:[UInt64],_ b:[UInt64],_ trace:[UInt64]) throws -> DMAEvents {
        try DMAEvents(card:"B",id:"0x123",link:a,details:b,trace:trace)
    }
    if !hasTDC {
        var short=link, meta=v, words=t
        short[11]=64
        meta[6]=pair(64,8)
        meta[8]=pair(24,24)
        meta[14]=pair(0x9c,1)
        words[0..<11]=[0x400000011CAE3F83,0x600000011CAE89B3,0xE00000011CAE89B3,0x8000000000000120,
                       0x400000011CAECD36,0x600000011CAF1C4F,0xE00000011CAF1C4F,0x800000000000012A,0,0,0]
        let result=try read(short,meta,words)
        try check(result.verified && result.events.count==8 && result.segments.count==2)
        try check(result.segments.allSatisfy{$0.tdc==nil} && result.segments[1].referenceSpacing=="37532")
        try check(!read(link,v,t).verified)
        for i in 0..<8 {
            var broken=words
            broken[i] &= 0xe000_0000_0000_0000
            try check(!read(short,meta,broken).verified)
            broken=words
            broken.swapAt(i,(i+1)%8)
            try check(!read(short,meta,broken).verified)
        }
        for i in 0..<16 {
            var bad=meta
            bad[i] ^= i==1 ? 8 : (i==9 ? pair(0,1) : 1)
            try check((try? read(short,bad,words).verified) != true)
        }
        for i in [8,9,10,11,12,13,14,15] {
            var bad=words
            bad[i] = i==14 ? 4999 : 60000
            try rejects(read(short,meta,bad))
        }
    }
    let result=try read(link,v,t)
    try check(result.verified==(PXIeEventHasTDC==1) && result.pairObserved && !result.grantExhausted && result.events.count==10)
    try check(result.hostWindowUS==[5000,5900])
    var resumed=link
    resumed[PXIeLinkStreams]=pair(0x402,0x402)
    try check((try? read(resumed,v,t).verified) != true)
    for previous:UInt64 in [1,0x156BF1A2B,0x156BF1A2C,0x156BF2C4B] {
        var trace=t
        trace[15]=previous
        try rejects(read(resumed,v,trace))
        try rejects(DMAEvents(card:"B",id:"0x123",link:resumed,details:v,trace:trace,previousReference:previous+1))
        let report=try DMAEvents(card:"B",id:"0x123",link:resumed,details:v,trace:trace,previousReference:previous)
        try check(report.previousReference==String(previous))
        try check(report.verified==(hasTDC && previous<0x156BF1A2C))
    }
    for index in [13,14,15] {
        var broken=t
        broken[index]=index==14 ? 4999 : 60000
        try rejects(read(link,v,broken))
    }
    if PXIeEventHasTDC==1 { try check(result.segments.count==2 && result.segments[1].referenceSpacing=="4096") }
    var mixed=t
    mixed.swapAt(4,5)
    try check(read(link,v,mixed).segments==result.segments)
    mixed=t
    mixed[5]=t[0]
    try check(!read(link,v,mixed).verified)
    try check(result.referenceRaw=="0x6000000156BF1C4B" && result.stopRaw=="0x8000000000000462")
    try check(result.transferVerified && !result.timebaseVerified && !result.synchronizationVerified)
    for (i,tag): (Int,UInt64) in [(0,0),(0,1),(1,2),(1,3),(0,4),(1,5),(0,6),(0,7)] {
        var words=t
        words[i]=(tag<<61) | 0x111
        try check(!read(link,v,words).verified)
    }
    for index in 0..<16 {
        var bad=v
        bad[index] ^= index==1 ? 8 : (index==9 ? pair(0,1) : 1)
        let accepted=(try? read(link,bad,t).verified) ?? false
        try check(!accepted)
    }
    for i in 0...9 {
        var invalid=t
        invalid[i] &= 0xe000_0000_0000_0000
        try check(!read(link,v,invalid).verified)
    }
    var late=t
    late[0]=0x4000000156BF1C4B
    try check(!read(link,v,late).verified)
    var spill=t
    spill[10]=1
    try rejects(read(link,v,spill))
    for i in [11,12,15] {
        var bad=t
        bad[i] ^= 1
        try rejects(read(link,v,bad))
    }
    var missingStart=link, missingDetails=v, pairOnly=t
    missingStart[11]=16
    missingDetails[6]=pair(16,2)
    missingDetails[8]=pair(72,72)
    missingDetails[14]=pair(24,1)
    pairOnly[0]=t[1]
    pairOnly[1]=t[4]
    for i in 2...9 { pairOnly[i]=0 }
    let incomplete=try read(missingStart,missingDetails,pairOnly)
    try check(incomplete.transferVerified && incomplete.pairObserved && !incomplete.verified)
    try rejects(read(link,Array(v.dropLast()),t))
    try rejects(read(link,v,[]))
    var full=link, d=v, all=t
    full[11]=88
    d[6]=pair(88,11)
    d[8]=0
    d[14]=pair(0xbe,1)
    all[10]=0x2000000000000001
    let saturated=try read(full,d,all)
    try check(saturated.transferVerified && saturated.grantExhausted && !saturated.verified)
    try rejects(DMALink(card:"B",id:"0x123",values:link,wide:true,eventReadout:true))
}

private func stampReport() throws {
    func pair(_ a: UInt64, _ b: UInt64) -> UInt64 { a | (b<<32) }
    let link: [UInt64] = [pair(0,12), pair(0xeff,1), pair(3,3), pair(4200,1800),
        pair(350,84),0,pair(65535,65535),2,pair(2,0x4002),pair(1,0x10004002),pair(2,0x1000c002),
        8,pair(0x40402,0x402),0x30,pair(1,1),0]
    let v: [UInt64] = [pair(30719,1),4,pair(16,32),pair(0x101,0x101),pair(0x402,1),pair(2,16),
        pair(0x60202004,0x60202005),pair(0x60202007,0x60202004),pair(96,5),
        pair(8,1),1,0,0x2000010203040506,0,0,0]
    let trace: [UInt64] = [0,pair(1,0x401),pair(0,40),pair(32,32),pair(0x9999c010,0x9999c010),
                           pair(0x10004002,48),pair(0,0x2000),pair(0x2000,0),1000,1550,0,0,0,0,0,0]
    func report(_ a: [UInt64], _ b: [UInt64], _ t: [UInt64]? = nil) throws -> DMAStamp {
        try DMAStamp(card:"B",id:"0x123",link:a,details:b,trace:t ?? trace)
    }
    let rec: [UInt64] = [pair(0,1),pair(65535,65535),pair(0x1999c010,0x19990010),
                         pair(84,3),0x1000c002,pair(0x448,1),1]
    try check(try DMARecovery(id:"0x123",rec).verified)
    var stale = rec
    stale[2] = pair(0x19990010,0x19990010)
    stale[3] = pair(83,2)
    try check(try DMARecovery(id:"0x123",stale).verified)
    stale[4] = 2
    try check(try !DMARecovery(id:"0x123",stale).verified)
    stale[3] = pair(80,0)
    try check(try DMARecovery(id:"0x123",stale).verified)
    stale[3] = pair(77,0)
    try check(try !DMARecovery(id:"0x123",stale).verified)
    for i in rec.indices {
        var bad = rec
        bad[i] = 0
        try check(try !DMARecovery(id:"0x123",bad).verified)
    }
    let stamp = try report(link,v)
    var prefix = v
    prefix[PXIeStampPolls] = pair(1,8)
    try check(try !report(link,prefix).verified)
    var earlier = link
    earlier[PXIeLinkCount] = 16
    earlier[PXIeLinkStreams] = pair(0x40402,0x40402)
    prefix[PXIeStampReset] = pair(0x40402,1)
    prefix[PXIeStampLimits] = pair(16,24)
    prefix[PXIeStampCount] = pair(16,2)
    prefix[PXIeStampWord1] = 0x2000010203040507
    var earlierTrace=trace
    earlierTrace[2]=pair(0,32)
    earlierTrace[3]=pair(24,24)
    try check(try report(earlier,prefix,earlierTrace).verified)
    try check(!stamp.fineTimingVerified && !stamp.tdcWordPresent && stamp.dataPathTick==stamp.events[0].value61)
    var real=prefix
    real[PXIeStampWord0]=0x200000003adab745
    real[PXIeStampWord1]=0x20000006cf391d6b
    try check(try report(earlier,real,earlierTrace).dataPathTick=="29246430571")
    for word in [UInt64(0x200000003adab745),0x2000000000000001,0xc0000006cf391d6b,0xa0000006cf391d6b] {
        real[PXIeStampWord1]=word
        try check(try !report(earlier,real,earlierTrace).verified)
    }
    var both=prefix
    both[PXIeStampPolls]=1
    both[PXIeStampWord0]=0xa000000003000002
    both[PXIeStampStatus]=pair(32767,1)
    var afterArm=earlierTrace
    afterArm[2]=pair(0,40)
    let qualified=try report(earlier,both,afterArm)
    try check(qualified.verified && qualified.tdcWordPresent && !qualified.fineTimingVerified)
    var full=prefix, all=earlier, longTrace=earlierTrace
    all[PXIeLinkCount]=40
    full[PXIeStampCount]=pair(40,5)
    full[PXIeStampLimits]=pair(16,0)
    full[PXIeStampWord2]=0x4000000000000001
    full[PXIeStampWord3]=0x6000000000000002
    longTrace[0]=0x8000000000000003
    longTrace[3]=pair(8,0)
    let five = try report(all,full,longTrace)
    try check(!five.verified && five.events.count==5 && five.events[4].kind=="StopCount")
    for i in 1...7 {
        var damaged = trace
        damaged[i] = i==2 ? pair(8,40) : 0
        try check(try !report(link,v,damaged).verified)
    }
    try check(stamp.hostWindowUS==[1000,1550])
    for index in [8,9] {
        var damaged=trace
        damaged[index]=0
        try check(!report(link,v,damaged).verified)
    }
    try rejects(report(link,v,Array(trace.dropLast())))
    try check(stamp.verified && stamp.events.count==1 && !stamp.synchronizationVerified)
    try check(stamp.events[0].kind=="DataPathTrig" && stamp.events[0].value61==String(0x010203040506))
    var edge = v, other = link
    edge[0] = pair(30687,1)
    edge[1] = 0
    edge[2] = pair(0,32)
    edge[5] = 2
    edge[8] = pair(96,4)
    other[4] = pair(334,81)
    try check(try report(other,edge).verified)
    var bound=trace
    bound[6]=pair(0x2000,0x2000)
    bound[7]=pair(0x2000,0x2000)
    try check(try !report(other,edge,bound).verified)
    other[4] = pair(334,79)
    try check(try report(other,edge,bound).verified)
    for n in [UInt64(1),0x1000,0x3000,0x2001,0xffffffff] {
        bound[6]=pair(n,0x2000)
        bound[7]=pair(0x2000,n)
        try check(try !report(other,edge,bound).verified)
    }
    try check(try !DMALink(card:"B",id:"0x123",values:other,wide:true).verified)
    for (i,value) in [(0,pair(4095,0)),(1,1),(2,16),(3,pair(0x4101,0x101)),(4,0x402),(5,0),(5,2),(5,pair(2,15)),
                      (6,1),(7,1),(8,pair(95,5)),(9,pair(16,1)),(10,0),(12,0),(12,UInt64.max)] {
        var b = v
        b[i] = value
        try check(try !report(link,b).verified)
    }
    var bad = v
    bad[13] = 5
    try rejects(report(link,bad))
    for (i,value) in [(1,pair(0xeff,0)),(2,pair(3,2)),(3,pair(60000,51000)),(4,pair(319,80)),
                      (9,pair(1,0x10004001)),(10,pair(2,0x10004002)),(11,0),(11,16),(11,40),(13,0)] {
        var a = link
        a[i] = value
        try check(try !report(a,v).verified)
    }
    try rejects(report(Array(link.dropLast()),v))
    try rejects(report(link,Array(v.dropLast())))
    let names = ["DataPathTrig","DataPathTrig","StartOrAdvTrig","RefTrig","StopCount","TDC","DataPathTrig","SyncTrig"]
    for i in 0..<8 {
        let event = TopazEvent(UInt64(i)<<61 | 23)
        try check(event.tag==i && event.value61=="23" && event.kind==names[i])
    }
}

private func linkReport() throws {
    func pair(_ lo: UInt64,_ hi: UInt64) -> UInt64 { lo | hi<<32 }
    let good: [UInt64] = [pair(0,12),pair(0x2ff,1),pair(2,2),pair(765,213),pair(136,54),0,
        pair(65535,65535),2,pair(2,1),pair(1,0x4001),pair(2,0x04008001),0,
        pair(0x40402,0x402),15,pair(1,1),0]
    func report(_ data: [UInt64]) throws -> DMALink {
        try DMALink(card:"A",id:"0x123",values:data)
    }
    let r = try report(good)
    try check(r.verified && !r.dmaTransferVerified && r.linkFetched && r.engineStopped && !r.buffersRetained)
    try check(r.busMasterRequested && r.busMasterEnabled && r.busMasterDisabled && r.engineStarted)
    try check(r.transferredBytes == 0 && r.buffersIntact && r.busMasterWindowUS == 213)
    try check(r.engineStates == ["0x00000001","0x00004001","0x04008001"])
    var w = good
    w[1] = pair(0xeff,1)
    w[2] = pair(3,3)
    w[4] = pair(149,57)
    w[9] = pair(1,0x10000001)
    func wideReport(_ v: [UInt64]) throws -> DMALink {
        try DMALink(card: "A",id:"0x123",values:v,wide:true)
    }
    for token: UInt64 in [0x232,0x30,0x20e] {
        w[13] = token
        let next = try wideReport(w)
        try check(next.verified && next.addressMode64 && next.addressModeRestored &&
                  next.prepared == 3 && next.completed == 3 && next.nextLinkBytes == 48)
        try rejects(report(w))
    }
    for token: UInt64 in [0,2,8,48|128,48|8,16,0x4d,0x222|256,0x200] {
        w[13] = token
        try check(try !wideReport(w).verified)
    }
    w[13] = 0x4d
    w[9] = pair(1,0x10004001)
    try check(try wideReport(w).verified)
    w[13] = 0x800
    try rejects(wideReport(w))
    w[13] = 0x273
    for (i,value) in [(1,pair(0xaff,1)),(1,pair(0x6ff,1)),(2,pair(2,2)),(4,pair(138,57)),(4,pair(149,54))] {
        var invalid = w
        invalid[i] = value
        try check(try !wideReport(invalid).verified)
    }
    var stale = good
    stale[8] = pair(2,0x4001)
    try check(try !report(stale).verified)
    stale[13] = 6
    try check(try report(stale).verified)
    try rejects(report(Array(good.dropLast())))
    for (i,v) in [(0,pair(1,1)),(1,pair(0x3ff,1)),(1,0x2ff),(2,pair(2,1)),(3,pair(123,124)),
                  (4,pair(136,53)),(4,pair(92,54)),(5,2),(6,65535),(7,3),(8,pair(1,1)),
                  (9,pair(1,0x08004001)),(9,pair(2,0x4001)),(10,pair(2,1)),(11,1),
                  (12,pair(0x40502,0x402)),(13,0),(14,1),(15,1)] {
        var bad = good
        bad[i] = v
        try check(try !report(bad).verified)
    }
    for (i,v) in [(0,pair(26,0)),(0,pair(0,13)),(1,1024),(2,pair(1,2)),(6,65536),
                  (7,1<<32),(13,16),(14,pair(1,2049)),(15,1<<32)] {
        var bad = good
        bad[i] = v
        try rejects(report(bad))
    }
}

@main enum Tests {
    static func main() {
        do {
            let dir = URL(fileURLWithPath: "build", isDirectory: true).appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            try planning()
            try dualMode(dir)
            try dmaMappingReport()
            try linkReport()
            try stampReport()
            try eventsReport()
            try recordReport()
            try waveReport()
            try inputsAndTrigger()
            try detectorAndWindows()
            try measurements()
            try fileChecks(dir)
            try chassisChecks()
            try fpgaChecks(dir)
            try fifoChecks()
            print("Scope and chassis: \(checks) checks passed")
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
            exit(1)
        }
    }
}
