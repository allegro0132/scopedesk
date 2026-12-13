import SwiftUI

struct DeskCommands: Commands {
    @ObservedObject var desk: DeskModel
    @ObservedObject var guide: GuideLibrary
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu("示例") {
            Button("四路模拟源") { load { desk.showAnalogDemo() } }.disabled(desk.locked)
            Button("数字万用表 · 电源纹波") { load { desk.showMeterDemo(.dmm) } }.disabled(desk.locked)
            Button("频率计数器 · 扫频") { load { desk.showMeterDemo(.counter) } }.disabled(desk.locked)
            Button("音频测试音 · 谐波与噪声") { load { desk.showAudioDemo() } }.disabled(desk.locked)
            Menu("射频与矢量") {
                ForEach(RFDemo.allCases, id: \.self) { demo in
                    Button(demo.title) { load { desk.showRadioDemo(demo) } }.disabled(desk.locked)
                }
            }
            Button("PWM 调制") { load { desk.showSignalDemo(.pwm) } }.disabled(desk.locked)
            Button("NRZ 眼图与 TIE") { load { desk.showSignalDemo(.integrity) } }.disabled(desk.locked)
            Divider()
            Menu("串行与车载") { examples([.uart, .rs232, .lin, .can, .canfd, .flexray, .modbus, .dmx512]) }
            Menu("航电总线") { examples([.mil1553, .arinc429]) }
            Menu("同步与外设") { examples([.i2c, .spi, .onewire, .nec, .ws2812]) }
            Menu("数字音频") { examples([.i2s, .lj, .rj, .tdm]) }
            Menu("USB 与供电") { examples([.usbls, .usbfs, .usbpd]) }
            Menu("调试与追踪") { examples([.swd, .swo, .jtag]) }
            Menu("存储与电源管理") { examples([.spiflash, .i2creg, .smbus, .pmbus]) }
        }
        CommandGroup(replacing: .help) {
            Button("当前视图帮助") { read(.current(desk)) }.keyboardShortcut("?", modifiers: .command)
            Button("ScopeDesk 使用指南") { read(.start) }
            Button("万用表与频率计数器") { read(.meters) }
            Button("音频分析与 PCM 提取") { read(.audio) }
            Menu("射频与矢量") {
                Button("频谱仪与瀑布图") { read(.rf) }
                Button("数字下变频 DDC") { read(.ddc) }
                Button("I/Q 波形") { read(.iq) }
                Button("VSA 与调制误差") { read(.vsa) }
                Button("SigMF 文件") { read(.sigmf) }
            }
            Button("逻辑分析仪与协议") { read(.logic) }
            Button("MCP 配置与调用") { read(.mcp) }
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
                            Text("安装包中缺少此文档，请检查 ScopeDesk 应用资源。").foregroundStyle(DeskColor.amber)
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
            Label("ScopeDesk 使用指南", systemImage: "book").font(.headline)
                .padding(.top, 21).padding(.horizontal, 16)
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(DeskColor.muted)
                TextField("搜索主题与正文", text: $library.query).textFieldStyle(.plain)
                if !library.query.isEmpty {
                    Button { library.query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
            }.padding(9).background(DeskColor.raised, in: RoundedRectangle(cornerRadius: 7)).padding(.horizontal, 12)
            if found.isEmpty {
                Text("没有匹配的主题").foregroundStyle(DeskColor.muted).padding(16)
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
            Button(copied ? "已复制" : "复制") {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(source, forType: .string)
            }.controlSize(.small)
        }.padding(13).background(DeskColor.well, in: RoundedRectangle(cornerRadius: 8))
    }
}
