import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ScopeApp: App {
    var body: some Scene {
        Window("NI SD200", id: "scope") {
            ScopePanel()
                .frame(minWidth: 1010, minHeight: 680)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1180, height: 755)
        .windowResizability(.contentMinSize)
    }
}

func metric(_ value: Double, _ unit: String) -> String {
    let prefixes: [(Double, String)] = [(1e9,"G"), (1e6,"M"), (1e3,"k"), (1,""),
                                        (1e-3,"m"), (1e-6,"µ"), (1e-9,"n"), (1e-12,"p")]
    let (scale, prefix) = prefixes.first { abs(value) >= $0.0 } ?? (1, "")
    return String(format: "%.5g", value / scale) + " " + prefix + unit
}

func traceColor(_ name: String) -> Color {
    switch name {
    case "A0": return Color(red: 1, green: 0.81, blue: 0.24)
    case "A1": return .cyan
    case "B0": return Color(red: 0.52, green: 0.92, blue: 0.56)
    default: return Color(red: 0.91, green: 0.55, blue: 0.97)
    }
}

@MainActor
final class ScopeModel: ObservableObject {
    @Published var chassis: Chassis?
    @Published var scanError: String?
    @Published var settings = ScopeSettings()
    private var timingPresets = [AcquisitionMode: ScopeSettings]()

    func selectMode(_ mode: AcquisitionMode) {
        guard settings.mode != mode else { return }
        timingPresets[settings.mode] = settings
        var next = timingPresets[mode] ?? ScopeSettings.preset(mode)
        next.channels = settings.channels
        settings = next
    }
    @Published var message: String?
    @Published var busy = false
    @Published var preview:PreviewMailbox?
    @Published var streamStop:StreamStop?
    private var ringFolder:URL?
    private var depthManifest:URL?
    @Published var wave: Waveform?
    @Published var playback: Playback?
    @Published var codeTraces: [CodeTrace] = []
    private var sourceURL: URL?
    var hasData: Bool { wave != nil || !codeTraces.isEmpty }
    @Published var source = ""
    @Published var records: [Waveform.Window] = []
    @Published var index = 0
    @Published var stats: [String: Measurement] = [:]
    @Published var hidden = Set<String>()
    @Published var selection = 0
    @Published var note: String?
    @Published var firmware: FirmwareReport?
    private var request: ExtensionRequest?

    var window: Waveform.Window? { records.indices.contains(index) ? records[index] : wave?.whole }
    var triggered: Bool { !records.isEmpty }
    var triggerRelative: Bool { triggered && settings.mode == .finite }
    var readyForRequest: Bool { request == nil }

    #if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
    @Published var lastCaptureFolder:URL?
    @Published var lastPreparation:URL?
    func prepare(_ plan:NativePrepare) {
        guard !busy,readyForRequest else {return}
        busy=true
        note="正在检查双卡与签名…"
        Task {
            do {
                let file=try await Task.detached(priority:.userInitiated) {
                    let storage=FileManager.default
                    let root=try storage.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                             appropriateFor:nil,create:true)
                        .appendingPathComponent("PXIeHost/Preparations",isDirectory:true)
                    try storage.createDirectory(at:root,withIntermediateDirectories:true)
                    let dir=root.appendingPathComponent("SD200-"+UUID().uuidString,isDirectory:true)
                    return try plan.run(directory:dir) { status in
                        DispatchQueue.main.async { if self.busy { self.note=status } }
                    }
                }.value
                lastPreparation=file.deletingLastPathComponent()
                note="双卡已准备，可选择采集模式"
            } catch {
                note="双卡准备已停止，未自动重试"
                message=error.localizedDescription
            }
            busy=false
            scan()
        }
    }
    @Published var depthStop:StreamStop?
    func capture(_ plan:DepthRequest,all:Bool=false) {
        guard !busy,readyForRequest else {return}
        let manifest:URL
        if let saved=depthManifest,FileManager.default.fileExists(atPath:saved.path) {
            manifest=saved
        } else {
            let picker=NSOpenPanel()
            picker.allowedContentTypes=[.json]
            picker.message="请选择本次全速共用触发的 v\(TopazClient.version)-session.json"
            guard picker.runModal() == .OK,let url=picker.url else {return}
            manifest=url
        }
        let folder=manifest.deletingLastPathComponent().appendingPathComponent("depth",isDirectory:true)
        let stop=StreamStop()
        if all {depthStop=stop}
        busy=true
        note="正在读取 \(plan.label) 的长记录并核对每个窗口…"
        Task {
            do {
                let files:[DepthFile]=try await Task.detached(priority:.userInitiated) {
                    if all {
                        return try plan.runRemaining(manifest:manifest,directory:folder,stop:stop) { label in
                            DispatchQueue.main.async {
                                if self.depthStop === stop && !stop.requested {
                                    self.note="正在读取 \(label)，核对 688 个窗口及短窗…"
                                }
                            }
                        }
                    }
                    return [try plan.run(manifest:manifest,directory:folder)]
                }.value
                depthManifest=manifest
                depthStop=nil
                busy=false
                scan()
                guard let file=files.last else {note="已停止，未开始下一段";return}
                lastCaptureFolder=folder
                let saved=files.map(\.report.label).joined(separator:"、")
                let paused=all && file.report.label != "B2"
                note=paused ? "\(saved) 已核对并保存，本次批量读取已停止" :
                              "\(saved) 已保存，每段 688 窗和参考点附近的短窗均通过校验"
                select(file,number:file.referencePage)
            } catch {
                depthStop=nil
                depthManifest=nil
                if FileManager.default.fileExists(atPath:folder.path) {lastCaptureFolder=folder}
                busy=false;note="长记录读取已停止，未重试"
                message=error.localizedDescription
                scan()
            }
        }
    }

    func stopDepth() {
        guard let stop=depthStop,!stop.requested else {return}
        stop.request()
        note="停止请求已收到，当前段完成后保存并停止"
    }

    func capture(_ plan:RingRequest) {
        guard !busy,readyForRequest else {return}
        let folder:URL
        if plan.role == .a {
            do {
                let storage=FileManager.default
                let root=try storage.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                         appropriateFor:nil,create:true)
                    .appendingPathComponent("PXIeHost/Captures",isDirectory:true)
                try storage.createDirectory(at:root,withIntermediateDirectories:true)
                folder=root.appendingPathComponent("SD200-stream-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))",
                                                   isDirectory:true)
            } catch {message=error.localizedDescription;return}
        } else if let ringFolder {
            folder=ringFolder
        } else {
            let panel=NSOpenPanel()
            panel.canChooseDirectories=true; panel.canChooseFiles=false
            panel.message="选择本次准备后 A 卡写入的录制目录"
            guard panel.runModal() == .OK,let url=panel.url else {return}
            folder=url
        }
        let box=PreviewMailbox(),stop=StreamStop()
        busy=true; preview=box; streamStop=stop
        note="\(plan.role.name) 卡正在连续写盘…"
        Task {
            do {
                let file=try await Task.detached(priority:.userInitiated) {
                    try plan.run(directory:folder,stop:stop,preview:{box.accept($0)})
                }.value
                ringFolder=folder;lastCaptureFolder=folder
                note="\(file.report.card) 卡已保存 \(file.report.logicalWindows) 窗，已核对所有重叠区和停机状态"
                streamStop=nil;preview=nil;busy=false
                scan()
                select(file,number:1)
            } catch {
                streamStop=nil;preview=nil;busy=false
                note="已停止，未自动重试"
                message=error.localizedDescription
                scan()
            }
        }
    }
    func capture(_ plan: DirectRequest) {
        guard !busy, readyForRequest else { return }
        busy=true
        let box = !plan.cached && plan.mode == .continuous ? PreviewMailbox() : nil
        preview=box
        note=plan.cached ? "正在验证两卡缓存…" : plan.shared ? "正在核对共用触发并分卡回传…" : "正在按 A、B 顺序采集…"
        Task {
            do {
                let file=try await Task.detached(priority:.userInitiated) {
                    let storage=FileManager.default
                    let root=try storage.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                             appropriateFor:nil,create:true)
                        .appendingPathComponent("PXIeHost/Captures",isDirectory:true)
                    try storage.createDirectory(at:root,withIntermediateDirectories:true)
                    let name="SD200-\(plan.mode.rawValue)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
                    return try plan.run(directory:root.appendingPathComponent(name,isDirectory:true)) { update in
                        box?.accept(update)
                    }
                }.value
                preview=nil
                lastCaptureFolder=file.deletingLastPathComponent()
                if plan.shared && (!plan.cached || depthManifest==nil) {depthManifest=file}
                note=plan.cached ? "双卡缓存已保存" : "双卡采集已保存"
                busy=false
                scan()
                load(file)
            } catch {
                busy=false
                preview=nil
                note="已停止，未自动重试"
                message=error.localizedDescription
                scan()
            }
        }
    }
    #endif

    func scan() {
        do {
            let current = try Chassis.scan()
            if current != chassis { chassis = current }
            if scanError != nil { scanError = nil }
        } catch {
            chassis = nil
            scanError = error.localizedDescription
        }
    }

    func activate() {
        guard request == nil else { return }
        request = ExtensionRequest { [weak self] text, code in
            if code != nil { self?.request = nil }
            self?.note = text
            self?.scan()
        }
        note = "正在提交扩展请求…"
        request?.submit(activate: true)
    }

    func show(_ position: Int) {
        index = records.indices.contains(position) ? position : 0
        if let window, let wave { stats = wave.measurements(window) }
    }

    func closeWaveform() {
        wave = nil
        sourceURL = nil
        playback = nil
        codeTraces = []
        source = ""
        records = []
        stats = [:]
        hidden = []
        index = 0
    }

    func resetWindows() {
        if triggered {
            records = []
            show(0)
        }
    }

    func trigger() {
        guard let wave else { return }
        do {
            records = try wave.windows(settings)
            hidden = []
            show(0)
        } catch { message = error.localizedDescription }
    }

    func load(_ url: URL) {
        present(url:url) { try Playback.read(url) }
    }

    func select(_ file:DepthFile,number:Int) {
        present(url:file.url) {.depth(try file.page(number))}
    }

    func select(_ page:DepthPage,number:Int) {
        present(url:page.file.url) {.depth(try page.file.page(number,peer:page.peer))}
    }

    func compare(_ page:DepthPage) {
        present(url:page.file.url) {
            let b=try page.file.counterpart()
            return .depth(try page.file.page(page.number,peer:b))
        }
    }

    func select(_ file:RingFile,number:Int) {
        present(url:file.url) {.stream(try file.page(number))}
    }

    func exportDepthPair(_ page:DepthPage) {
        guard let b=page.peer else {return}
        exportAll(name:"v\(page.file.report.probeVersion)-\(page.label)-depth.csv") {url in
            try page.file.exportPair(b,to:url)
        }
    }

    func exportStream(_ file:RingFile) {
        exportAll(name:file.url.deletingPathExtension().lastPathComponent+"-all.csv") {url in try file.export(url)}
    }

    private func exportAll(name:String,export:@escaping @Sendable (URL)throws->Void) {
        guard !busy else {return}
        let dialog=NSSavePanel()
        dialog.allowedContentTypes=[.commaSeparatedText]
        dialog.nameFieldStringValue=name
        dialog.message="导出全部原始码，请使用新文件名"
        guard dialog.runModal() == .OK,let url=dialog.url,canWrite(url) else {return}
        busy=true;note="正在按页核对并导出全部原始码…"
        Task {
            defer {busy=false}
            do {
                try await Task.detached(priority:.userInitiated) {try export(url)}.value
                note="已导出 "+url.lastPathComponent
            } catch {note=nil;message=error.localizedDescription}
        }
    }

    func select(_ page: CapturePage, record: Int, number: UInt64) {
        present(url:page.url) { .capture(try page.selecting(record:record,page:number)) }
    }

    func compare(_ window:DMAWindow, record:Int) {
        present(url:window.manifest) {
            .paired(try SharedWindow(window.manifest,record:record,expectedDigest:window.digest))
        }
    }

    func select(_ window: DMAWindow, id: String) {
        present(url:window.manifest) {
            .dma(try DMAWindow.open(window.manifest, selection:id, expectedDigest:window.digest))
        }
    }

    private func present(url: URL, read: @escaping @Sendable () throws -> Playback?) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let (play,volts,raw) = try await Task.detached(priority: .userInitiated) {
                    let format = try read()
                    let values = try format == nil ? Waveform.load(url) : format?.calibrated
                    let traces: [CodeTrace] = values == nil ? (format?.codeTraces ?? []) : []
                    return (format,values,traces)
                }.value
                closeWaveform()
                playback = play
                codeTraces = raw
                wave = volts
                sourceURL = url
                source = play?.title ?? url.lastPathComponent
                show(0)
            } catch { message = error.localizedDescription }
        }
    }

    private func canWrite(_ url: URL) -> Bool {
        guard let old=sourceURL else { return true }
        let sourcePath=old.resolvingSymlinksInPath().standardizedFileURL
        let newPath=url.resolvingSymlinksInPath().standardizedFileURL
        let oldID=try? old.resourceValues(forKeys:[.fileResourceIdentifierKey]).fileResourceIdentifier
        let newID=try? url.resourceValues(forKeys:[.fileResourceIdentifierKey]).fileResourceIdentifier
        if sourcePath==newPath || oldID?.isEqual(newID)==true {
            message="请换一个文件名，避免覆盖当前波形"
            return false
        }
        return true
    }

    func open(settingsFile: Bool) {
        let panel = NSOpenPanel()
        let extras = ["pxcap","raw","pxstream","pxdepth"].compactMap { UTType(filenameExtension:$0) }
        panel.allowedContentTypes = settingsFile ? [.json] : [.commaSeparatedText, .json] + extras
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if settingsFile { settings = try ScopeSettings.load(url) } else { load(url) }
        } catch { message = error.localizedDescription }
    }

    func save(settingsFile: Bool) {
        guard !busy else { return }
        if settingsFile {
            do { _ = try settings.plan() } catch {
                message = error.localizedDescription
                return
            }
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = settingsFile ? [.json] : [.commaSeparatedText]
        let basename = playback?.suggestedName ?? "waveform-\(index+1)"
        panel.nameFieldStringValue = settingsFile ? "sd200.json" : basename+".csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard canWrite(url) else { return }
        if settingsFile {
            do { try json(settings).write(to: url, options: .atomic) }
            catch { message = error.localizedDescription }
        } else if wave == nil, let playback {
            busy = true
            Task {
                defer { busy = false }
                do {
                    try await Task.detached(priority:.userInitiated) {
                        try playback.unscaledCSV().write(to:url,options:.atomic)
                    }.value
                } catch { message = error.localizedDescription }
            }
        } else if let wave, let window {
            let relative = triggerRelative
            busy = true
            Task {
                defer { busy = false }
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try wave.export(window, relative: relative).write(to: url, options: .atomic)
                    }.value
                } catch { message = error.localizedDescription }
            }
        }
    }

    func saveStatus() {
        scan()
        guard let chassis else { message = scanError; return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "sd200-status.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard canWrite(url) else { return }
        do { try json(chassis).write(to: url, options: .atomic) }
        catch { message = error.localizedDescription }
    }

    func checkFirmware() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "cfg") ?? .data]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        firmware = nil
        do { firmware = try FirmwareReport.inspect(url) }
        catch { message = error.localizedDescription }
    }
}

struct ScopePanel: View {
    @StateObject private var model = ScopeModel()
    @State private var tab = 0
    @State private var zoom = 1.0
    @State private var pan = 0.0
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 14) {
                    if let box=model.preview {
                        StreamPreview(mailbox:box,stop:model.streamStop)
                    } else {
                        fileBar
                        if let playback = model.playback {
                            PlaybackBar(model: model, playback: playback)
                        }
                        if !model.codeTraces.isEmpty, let playback = model.playback {
                            CodeOverview(playback: playback, traces: model.codeTraces, zoom: $zoom, pan: $pan)
                        } else {
                            TraceArea(model: model, zoom: $zoom, pan: $pan)
                            recordBar
                            readings
                        }
                    }
                }
                .padding(18)
                .background(Color(nsColor: .windowBackgroundColor))
                Divider()
                ScopeInspector(model: model, tab: $tab)
                    .frame(width: 325)
            }
            Divider()
            HStack {
                #if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
                Label("双卡 DMA",systemImage:"waveform")
                Text("在实卡采集中打开缓存或使用固定配置。原始码值尚未标定电压和时基。").foregroundStyle(.secondary)
                #elseif PXIE_FIFO
                Label("ADC 原始短记录", systemImage: "waveform")
                Text("在接口诊断中查看。BNC 与时基未标定，主视图分析本地文件。").foregroundStyle(.secondary)
                #else
                Label("硬件采集尚未接通", systemImage: "info.circle")
                Text("前端与时基设置仅供预检，波形分析使用本地文件。").foregroundStyle(.secondary)
                #endif
                Spacer()
                Text("NI SD200  /  MAC").font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
            }.font(.callout).padding(.horizontal, 18).padding(.vertical, 10)
        }
        .task {
            repeat {
                if scenePhase == .active || model.chassis == nil { model.scan() }
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            } while !Task.isCancelled
        }
        .onChange(of: model.settings) { _ in model.resetWindows() }
        .onChange(of: model.source) { _ in zoom = 1; pan = 0 }
        .onChange(of: model.triggered) { _ in zoom = 1; pan = 0 }
        .alert("PXIeHost", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("好") { model.message = nil }
        } message: { Text(model.message ?? "") }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.path.ecg.rectangle").font(.system(size: 27)).foregroundStyle(.cyan)
            VStack(alignment: .leading, spacing: 3) {
                Text("NI SD200").font(.title3.bold())
                Text("PXIe-8379   /   2 × PXIe-5160").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            }
            Spacer()
            Button { tab = 2; model.scan() } label: {
                HStack(spacing: 7) {
                    Circle().fill(model.chassis?.probeOK == true ? Color.green : .orange).frame(width: 8)
                    Text(model.chassis?.fpgaSignaturesOK == true ? "双卡 FPGA 标识匹配" :
                        model.chassis?.probeOK == true ? "双卡已绑定" : "检查机箱连接")
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
            }.buttonStyle(.plain)
            Divider().frame(height: 20)
            #if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
            Button { tab=3; model.scan() } label: { Label("实卡采集",systemImage:"waveform") }.disabled(model.busy)
            #endif
            Button { model.open(settingsFile: false) } label: { Label("打开波形", systemImage: "folder") }
                .keyboardShortcut("o").disabled(model.busy)
            Button { model.save(settingsFile: false) } label: { Label(model.playback?.pagedCodes==true ? "导出本页 CSV":"导出 CSV", systemImage: "square.and.arrow.up") }
                .disabled(!model.hasData || model.busy)
        }.padding(.horizontal, 18).padding(.vertical, 12)
    }

    private var fileBar: some View {
        HStack(spacing: 12) {
            if !model.codeTraces.isEmpty {
                Label("原始码值", systemImage: "waveform.path")
                    .font(.headline).foregroundStyle(.cyan)
                Text("无电压标定").foregroundStyle(.secondary)
            }
            ForEach(model.codeTraces.isEmpty ? ScopeSettings.names : [], id: \.self) { name in
                let visible = !model.hidden.contains(name)
                Button {
                    if visible { model.hidden.insert(name) } else { model.hidden.remove(name) }
                } label: {
                    Label(name, systemImage: visible ? "waveform.path" : "eye.slash")
                        .foregroundStyle(traceColor(name)).opacity(visible ? 1 : 0.5)
                        .font(.system(.body, design: .monospaced).bold())
                }
                .buttonStyle(.plain)
                .disabled(model.window?.channels.contains(name) != true)
                .help("显示或隐藏 \(name)，不影响测量与导出")
            }
            Spacer()
            if model.busy { ProgressView().controlSize(.small) }
            Text(!model.hasData ? "等待打开文件" : "文件回放   " + model.source)
                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            if model.hasData {
                Button { model.closeWaveform() } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.plain).disabled(model.busy).help("关闭波形并清空测量值")
            }
        }
    }

    private var recordBar: some View {
        HStack {
            Button(model.settings.mode == .continuous ? "文件分块" : "文件触发") { model.trigger() }
                .disabled(model.busy || model.wave == nil)
                .help("按块或参考触发截取本地波形，采样间隔取自文件")
            Button("完整波形") { model.resetWindows() }.disabled(!model.triggered)
            if model.triggered {
                Stepper("\(model.index + 1) / \(model.records.count)",
                        value: Binding(get: { model.index }, set: model.show),
                        in: 0...max(0, model.records.count - 1))
                    .fixedSize()
            }
            Spacer()
            if let wave = model.wave, let window = model.window {
                Text("\(window.range.count) 点  ·  " + metric(1 / wave.intervalS, "S/s"))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }

    private var readings: some View {
        Grid(horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                ForEach(["通道","峰峰值","有效值","均值","频率估计"], id: \.self) { title in
                    Text(title).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: title == "通道" ? 52 : .infinity, alignment: .leading)
                }
            }
            Divider()
            ForEach(ScopeSettings.names, id: \.self) { name in
                let info = model.stats[name]
                GridRow {
                    Text(name).bold().foregroundStyle(traceColor(name)).gridColumnAlignment(.leading)
                    Text(info.map { metric($0.peakToPeakV, "V") } ?? "—").gridColumnAlignment(.leading)
                    Text(info.map { metric($0.rmsV, "V") } ?? "—").gridColumnAlignment(.leading)
                    Text(info.map { metric($0.meanV, "V") } ?? "—").gridColumnAlignment(.leading)
                    Text(info?.frequencyHz.map { metric($0, "Hz") } ?? "—").gridColumnAlignment(.leading)
                }.lineLimit(1)
            }
        }.font(.system(.body, design: .monospaced))
    }
}
