import SwiftUI

/// Shared by File and Import. Only File owns the shortcut.
struct DeskOpenAcquisitionButton: View {
    @ObservedObject var desk:DeskModel
    @ObservedObject private var fleet:DeskFleetConsole
    #if PXIE_NATIVE_DESK
    @ObservedObject private var scope:DeskScopeGroup
    #endif
    @Environment(\.openWindow) private var openWindow

    init(desk:DeskModel) {
        self.desk=desk
        fleet=desk.fleet
        #if PXIE_NATIVE_DESK
        scope=desk.scopeGroup
        #endif
    }

    var body:some View {
        Button(L("Open acquisition recording…")) {
            if desk.chooseAcquisitionRecording() {openWindow(id:"scope")}
        }
        .disabled(!desk.canOpenAcquisitionRecording)
        .accessibilityIdentifier("desk.openAcquisitionRecording")
    }
}

struct DeskImportMenu:View {
    @ObservedObject var desk:DeskModel

    var body:some View {
        Menu {
            DeskOpenAcquisitionButton(desk:desk)
            #if PXIE_NATIVE_DESK && os(macOS)
            Button(L("View recordings…")) {desk.scopeGroup.showRecordings(desk.fleet)}
                .disabled(desk.scopeGroup.anyRunning || desk.continuous != nil)
                .accessibilityIdentifier("desk.import.recordings")
            #endif
        } label:{
            Label(L("Import"),systemImage:"square.and.arrow.down").labelStyle(ToolbarLabelStyle())
        }
        .help(L("Import")).fixedSize().accessibilityIdentifier("desk.import")
    }
}

struct DeskCommands: Commands {
    @ObservedObject var desk: DeskModel
    @ObservedObject var guide: GuideLibrary
    @ObservedObject var language: DeskLanguage
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .newItem) {
            #if PXIE_NATIVE_DESK && os(macOS)
            Button(L("Live hardware trigger")) {desk.enterHardwareCanvas();openWindow(id:"scope")}
                .keyboardShortcut("t",modifiers:[.command,.shift])
            #endif
            Button(L("In-memory recordings")) {desk.showingStreamMemory=true}
                .keyboardShortcut("m",modifiers:[.command,.shift])
                .disabled(desk.showingStreamMemory)
            DeskOpenAcquisitionButton(desk:desk)
                .keyboardShortcut("o",modifiers:[.command,.shift])
        }
        CommandMenu("Debug") {
            Button(L("Four-Channel Simulator")) { load { desk.showAnalogDemo() } }.disabled(desk.locked)
            Button(L("Digital Multimeter · Supply Ripple")) { load { desk.showMeterDemo(.dmm) } }.disabled(desk.locked)
            Button(L("Frequency Counter · Sweep")) { load { desk.showMeterDemo(.counter) } }.disabled(desk.locked)
            Button(L("Audio Test Tone · Harmonics and Noise")) { load { desk.showAudioDemo() } }.disabled(desk.locked)
            Menu(L("RF and Vector")) {
                ForEach(RFDemo.allCases, id: \.self) { demo in
                    Button(demo.title) { load { desk.showRadioDemo(demo) } }.disabled(desk.locked)
                }
            }
            Button(L("PWM Modulation")) { load { desk.showSignalDemo(.pwm) } }.disabled(desk.locked)
            Button(L("NRZ Eye and TIE")) { load { desk.showSignalDemo(.integrity) } }.disabled(desk.locked)
            Divider()
            Menu(L("Serial and Automotive")) { examples([.uart, .rs232, .lin, .can, .canfd, .flexray, .modbus, .dmx512]) }
            Menu(L("Avionics")) { examples([.mil1553, .arinc429]) }
            Menu(L("Synchronous and Peripheral")) { examples([.i2c, .spi, .onewire, .nec, .ws2812]) }
            Menu(L("Digital Audio")) { examples([.i2s, .lj, .rj, .tdm]) }
            Menu(L("USB and Power Delivery")) { examples([.usbls, .usbfs, .usbpd]) }
            Menu(L("Debug and Trace")) { examples([.swd, .swo, .jtag]) }
            Menu(L("Memory and Power Management")) { examples([.spiflash, .i2creg, .smbus, .pmbus]) }
        }
        CommandGroup(replacing: .help) {
            Button(L("Help for Current View")) { read(.current(desk)) }.keyboardShortcut("?", modifiers: .command)
            Button(L("ScopeDesk User Guide")) { read(.start) }
            Button(L("Multimeter and Frequency Counter")) { read(.meters) }
            Button(L("Audio Analysis and PCM Extraction")) { read(.audio) }
            Menu(L("RF and Vector")) {
                Button(L("Spectrum Analyzer and Waterfall")) { read(.rf) }
                Button(L("Digital Downconversion (DDC)")) { read(.ddc) }
                Button(L("I/Q Waveforms")) { read(.iq) }
                Button(L("VSA and Modulation Errors")) { read(.vsa) }
                Button(L("SigMF Files")) { read(.sigmf) }
            }
            Button(L("Logic Analyzer and Protocols")) { read(.logic) }
            Button(L("MCP Setup and Calls")) { read(.mcp) }
        }
    }

    private func examples(_ protocols: [LogicBus]) -> some View {
        ForEach(protocols, id: \.self) { bus in
            Button(bus.title) { load { desk.showLogicDemo(bus) } }.disabled(desk.locked)
        }
    }

    @MainActor private func load(_ action: () -> Void) {
        openWindow(id: "scope")
        action()
    }

    @MainActor private func read(_ topic: GuideTopic) {
        guide.open(topic)
        openWindow(id: "guide")
    }
}

struct GuideView: View {
    @ObservedObject var library: GuideLibrary

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            DeskDivider(vertical: true)
            if let article = library.articles.first(where: { $0.topic == library.selection }) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 13) {
                        Text(article.title).font(.system(size: 26, weight: .semibold)).padding(.bottom, 4)
                        if article.text.isEmpty {
                            Text(L("This article is missing from the app. Check the ScopeDesk resources.")).foregroundStyle(DeskColor.amber)
                        }
                        ForEach(Array(article.blocks.enumerated()), id: \.offset) { _, block in
                            content(block)
                        }
                    }.textSelection(.enabled).frame(maxWidth: 850, alignment: .leading)
                        .padding(.horizontal, 36).padding(.vertical, 30).frame(maxWidth: .infinity)
                }.id(article.topic)
            }
        }
        .frame(minWidth: 910, minHeight: 580)
        .foregroundStyle(DeskColor.ink).background(DeskColor.background)
        .tint(DeskColor.accent).preferredColorScheme(.dark)
        .environment(\.openURL, OpenURLAction { url in
            if url.scheme == "https" { return .systemAction }
            if url.pathExtension == "md", let page = GuideTopic(rawValue: url.deletingPathExtension().lastPathComponent) {
                library.open(page)
                return .handled
            }
            return .discarded
        })
    }

    private var sidebar: some View {
        let found = library.articles.filter { $0.matches(library.query) }
        return VStack(alignment: .leading, spacing: 13) {
            Label(L("ScopeDesk User Guide"), systemImage: "book").font(.headline)
                .padding(.top, 21).padding(.horizontal, 16)
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(DeskColor.muted)
                TextField(L("Search titles and text"), text: $library.query).textFieldStyle(.plain)
                if !library.query.isEmpty {
                    Button { library.query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
            }.padding(9).background(DeskColor.raised, in: RoundedRectangle(cornerRadius: 7)).padding(.horizontal, 12)
            if found.isEmpty {
                Text(L("No matching topics")).foregroundStyle(DeskColor.muted).padding(16)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(found, id: \.topic) { item in
                            let active = library.selection == item.topic
                            Button { library.selection = item.topic } label: {
                                Text(item.title).lineLimit(2).multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10).padding(.vertical, 8)
                                    .foregroundStyle(active ? DeskColor.accent : DeskColor.ink)
                                    .background(active ? DeskColor.accent.opacity(0.12) : .clear,
                                                in: RoundedRectangle(cornerRadius: 6))
                            }.buttonStyle(.plain).id(item.topic)
                        }
                    }.padding(.horizontal, 9).padding(.bottom, 18)
                }
                .onAppear { proxy.scrollTo(library.selection) }
                .onChange(of: library.selection) { topic in proxy.scrollTo(topic) }
            }
        }.frame(width: 248).background(DeskColor.panel)
    }

    private func inline(_ source: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let base = URL(string: "scopedesk-guide://manual/Docs/")
        guard var value = try? AttributedString(markdown: source, options: options, baseURL: base) else {
            return Text(verbatim: source)
        }
        // Source file links belong to the repository copy of the manual.
        for run in value.runs {
            if let url = run.link, url.scheme != "https", url.pathExtension != "md" {
                value[run.range].link = nil
            }
        }
        return Text(value)
    }

    @ViewBuilder private func content(_ block: GuideArticle.Block) -> some View {
        switch block {
        case .heading(let title, let level):
            inline(title).font(.system(size: level == 2 ? 19 : 16, weight: .semibold)).padding(.top, 13)
        case .content(let line):
            inline(line).font(.system(size: 14)).lineSpacing(5).fixedSize(horizontal: false, vertical: true)
        case .code(let source):
            GuideCode(source: source)
        case .table(let rows):
            if (rows.first?.count ?? 0) > 4 {
                ScrollView(.horizontal) { table(rows).fixedSize(horizontal: true, vertical: false) }
            } else {
                table(rows)
            }
        }
    }

    private func table(_ rows: [[String]]) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 9) {
            ForEach(rows.indices, id: \.self) { i in
                GridRow {
                    ForEach(rows[i].indices, id: \.self) { j in
                        inline(rows[i][j]).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                            .frame(minWidth: 58, maxWidth: j == 0 && rows[i].count == 2 ? 170 : .infinity,
                                   alignment: .leading)
                    }
                }.foregroundStyle(i == 0 ? DeskColor.accent : DeskColor.ink)
                if i + 1 < rows.count { DeskDivider().gridCellUnsizedAxes(.horizontal) }
            }
        }.font(.system(size: 12.5)).padding(13)
            .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct GuideCode: View {
    let source: String
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top) {
            ScrollView(.horizontal) {
                Text(verbatim: source).font(mono(12)).lineSpacing(4).padding(.bottom, 5)
            }
            Button(copied ? L("Copied") : L("Copy")) {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(source, forType: .string)
            }.controlSize(.small)
        }.padding(13).background(DeskColor.well, in: RoundedRectangle(cornerRadius: 8))
    }
}
