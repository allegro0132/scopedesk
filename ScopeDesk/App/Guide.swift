import Foundation
import Combine

/// The same sources ship in the app and in the repository. Keep this list
/// ordered for the sidebar and give every decoder a directly reachable page.
enum GuideTopic: String, CaseIterable {
    case start = "README", acquisition = "Acquisition", measurement = "Analysis", xy = "XY"
    case meters = "Meters", audio = "Audio", waveAudio = "WaveAudio"
    case rf = "RFSpectrum", ddc = "DDC", iq = "IQ", vsa = "VSA", sigmf = "SigMF"
    case signal = "SignalAnalysis", generator = "SignalDemo", mcp = "MCP", logic = "Logic"
    case serial = "Serial", synchronous = "Synchronous", can = "CAN", canfd = "CANFD"
    case industrial = "Industrial", peripheral = "Peripheral", pulse = "PulseCodes"
    case usb = "USB", pd = "PowerDelivery", debug = "DebugPort", trace = "TracePort"
    case flash = "SPIFlash", management = "Management"
    case flexray = "FlexRay", mil1553 = "MIL1553", arinc429 = "ARINC429"
    case serialAudio = "SerialAudio"

    var filename: String { (self == .start ? "" : "Docs/") + rawValue + ".md" }

    init(_ bus: LogicBus) {
        switch bus {
        case .uart, .rs232, .lin: self = .serial
        case .i2c, .spi: self = .synchronous
        case .can: self = .can
        case .canfd: self = .canfd
        case .modbus, .dmx512: self = .industrial
        case .onewire: self = .peripheral
        case .i2s, .lj, .rj, .tdm: self = .serialAudio
        case .ws2812, .nec: self = .pulse
        case .usbls, .usbfs: self = .usb
        case .usbpd: self = .pd
        case .swd, .jtag: self = .debug
        case .swo: self = .trace
        case .spiflash: self = .flash
        case .i2creg, .smbus, .pmbus: self = .management
        case .flexray: self = .flexray
        case .mil1553: self = .mil1553
        case .arinc429: self = .arinc429
        }
    }

    @MainActor static func current(_ desk: DeskModel) -> Self {
        if desk.inspector == 3 { return .mcp }
        switch desk.plot {
        case .logic: return GuideTopic(desk.logic.bus)
        case .pwm, .integrity: return .signal
        case .dmm, .counter: return .meters
        case .audio: return .audio
        case .rf: return .rf
        case .iq: return .iq
        case .vsa: return .vsa
        case .xy: return .xy
        case .spectrum, .histogram: return .measurement
        case .time: return desk.inspector == 0 ? .acquisition : .measurement
        }
    }
}

struct GuideArticle {
    enum Block {
        case heading(String, level: Int)
        case content(String)
        case code(String)
        case table([[String]])
    }

    let topic: GuideTopic
    let title, text: String
    let blocks: [Block]

    init(topic: GuideTopic, root: URL, fallback: URL? = nil) {
        self.topic = topic
        let file = root.appendingPathComponent(topic.filename)
        text = (try? String(contentsOf: file, encoding: .utf8)) ??
            fallback.flatMap { try? String(contentsOf: $0.appendingPathComponent(topic.filename), encoding: .utf8) } ?? ""
        let lines = text.components(separatedBy: .newlines)
        title = text.hasPrefix("# ") ? String(lines[0].dropFirst(2)) : topic.rawValue
        var result = [Block]()
        var i = 1
        while i < lines.count {
            let line = lines[i]
            i += 1
            if line.isEmpty { continue }
            if line.hasPrefix("```") {
                let start = i
                while i < lines.count && !lines[i].hasPrefix("```") { i += 1 }
                result.append(.code(lines[start..<i].joined(separator: "\n")))
                i += 1
            } else if line.hasPrefix("|") {
                let start = i - 1
                while i < lines.count && lines[i].hasPrefix("|") { i += 1 }
                let rows = lines[start..<i].enumerated().compactMap { index, row -> [String]? in
                    guard index != 1 else { return nil }
                    return row.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                }
                result.append(.table(rows))
            } else if line.hasPrefix("##") {
                let depth = line.prefix(while: { $0 == "#" }).count
                result.append(.heading(String(line.dropFirst(depth + 1)), level: depth))
            } else {
                result.append(.content(line.hasPrefix("- ") ? "•  " + line.dropFirst(2) : line))
            }
        }
        blocks = result
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || topic.rawValue.localizedCaseInsensitiveContains(query) ||
            text.localizedCaseInsensitiveContains(query)
    }
}

@MainActor final class GuideLibrary: ObservableObject {
    @Published private(set) var articles = [GuideArticle]()
    @Published var selection: GuideTopic = .start
    @Published var query = ""
    private var languageChanges: AnyCancellable?

    /// The in-app guide and command-line renderer read the same Markdown.
    /// The source checkout holds the original Chinese guide at its root.
    init(language: DeskLanguage, sourceRoot: URL? = nil, bundle: Bundle = .main) {
        let resources = bundle.resourceURL ?? bundle.bundleURL
        let en = sourceRoot?.appendingPathComponent("Manual/en") ?? resources.appendingPathComponent("en.lproj/Manual")
        let zh = sourceRoot ?? resources.appendingPathComponent("zh-Hans.lproj/Manual")
        languageChanges = language.$active.removeDuplicates().sink { [weak self] selected in
            guard let self else { return }
            let root = selected == .simplifiedChinese ? zh : en
            self.query = ""
            self.articles = GuideTopic.allCases.map { GuideArticle(topic: $0, root: root, fallback: en) }
        }
    }

    func open(_ topic: GuideTopic) {
        query = ""
        selection = topic
    }
}
