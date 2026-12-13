import SwiftUI

struct SignalReadouts: View {
    @ObservedObject var desk: DeskModel
    private var pwm: PWMReport? { desk.current?.pwm }
    private var integrity: IntegrityReport? { desk.current?.integrity }
    private var unit: String { desk.page.unit(desk.primary) }
    private var maskList: Bool { desk.showMaskEvents && (integrity?.eye?.maskEvents ?? 0) > 0 }

    var body: some View {
        VStack(spacing: 6) {
            heading
            if let pwm {
                cycleList(pwm)
            } else if let integrity {
                if let eye = integrity.eye, maskList { hitList(eye) }
                else { metrics(integrity) }
            } else {
                Spacer()
                Text(desk.analysisError == nil ? "正在计算…" : "请检查分析参数或更换选区")
                    .foregroundStyle(DeskColor.muted).font(.callout)
                Spacer()
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10).frame(height: 207)
        .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(DeskColor.line))
    }

    private var heading: some View {
        HStack(spacing: 10) {
            Image(systemName: desk.plot == .pwm ? "list.bullet.rectangle" : "ruler").foregroundStyle(DeskColor.muted)
            if desk.plot == .pwm {
                Text("PWM 周期").font(.headline)
                if let pwm {
                    Text("共 \(pwm.total)").font(mono(11.5)).foregroundStyle(DeskColor.muted)
                    Toggle("仅异常 \(pwm.issueCount)", isOn: $desk.pwm.issuesOnly)
                        .foregroundStyle(pwm.issueCount > 0 ? DeskColor.amber : DeskColor.muted)
                        .toggleStyle(.checkbox).controlSize(.small)
                }
            } else {
                Text("信号完整性").font(.headline)
                if let e = integrity?.eye, e.maskEvents > 0 {
                    Button(maskList ? "返回测量" : "查看 \(e.maskEvents) 处越界") { desk.showMaskEvents.toggle() }
                        .foregroundStyle(DeskColor.amber)
                } else if let r = integrity {
                    Text("交越 \(r.crossings)").foregroundStyle(DeskColor.muted)
                    if r.rising.unresolved + r.falling.unresolved + r.incompleteEdges > 0 {
                        Text("不完整或欠采样 \(r.rising.unresolved + r.falling.unresolved + r.incompleteEdges)")
                            .foregroundStyle(DeskColor.amber)
                    }
                }
            }
            Spacer(minLength: 4)
            if let pwm, pwm.matches > pwm.cycles.count {
                pages(pwm.offset, pwm.cycles.count, pwm.next, total: pwm.matches)
            } else if maskList, let eye = integrity?.eye, eye.maskEvents > eye.violations.count {
                pages(eye.offset, eye.violations.count, eye.next, total: eye.maskEvents)
            }
            DeskDivider(vertical: true).frame(height: 13)
            Picker("分析范围", selection: Binding(get: { desk.gate }, set: desk.setGate)) {
                Text("记录").tag(DeskGate.record)
                Text("时域视窗").tag(DeskGate.visible)
                Text("游标间").tag(DeskGate.cursors)
            }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 193)
        }.frame(height: 26).font(.system(size: 11.5)).buttonStyle(.plain).lineLimit(1)
    }

    private func pages(_ offset: Int, _ count: Int, _ next: Int?, total: Int) -> some View {
        HStack(spacing: 8) {
            Button { desk.turnSignalPage(0) } label: { Image(systemName: "backward.end") }.disabled(offset == 0)
            Button { desk.turnSignalPage(max(0, offset - 96)) } label: { Image(systemName: "chevron.left") }
                .disabled(offset == 0)
            Text("\(offset + 1)–\(offset + count)").font(mono(11))
            Button { if let next { desk.turnSignalPage(next) } } label: { Image(systemName: "chevron.right") }
                .disabled(next == nil)
            Button { desk.turnSignalPage((total - 1) / 96 * 96) } label: { Image(systemName: "forward.end") }
                .disabled(next == nil)
        }.disabled(desk.locked)
    }

    private func cycleList(_ r: PWMReport) -> some View {
        VStack(spacing: 6) {
            columns(["#", desk.frame.intervalS == nil ? "源点号" : "起始时间", "频率", "周期", "高脉宽", "低脉宽", "占空比", "检查"],
                    color: DeskColor.muted, header: true)
            DeskDivider()
            if r.cycles.isEmpty {
                Spacer()
                Text(r.settings.issuesOnly ? "当前没有符合筛选条件的异常周期" : "没有完整的 PWM 周期").foregroundStyle(DeskColor.muted)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(r.cycles, id: \.index) { cycle in
                            Button { desk.showCycleInTime(cycle) } label: {
                                columns(cycleText(cycle), color: cycle.issues.isEmpty ? DeskColor.accent : DeskColor.amber)
                                    .background(cycle.index % 2 == 0 ? Color.clear : Color.white.opacity(0.025))
                            }.help("在时域中查看第 \(cycle.index + 1) 个周期")
                        }
                    }
                }.buttonStyle(.plain).disabled(desk.locked).id(r.offset)
            }
        }
    }

    private func cycleText(_ c: PWMCycle) -> [String] {
        let issues = ["lowDuty": "占空比低", "highDuty": "占空比高", "shortHigh": "高脉宽短",
                      "shortLow": "低脉宽短", "frequency": "频率偏差"]
        let time = desk.frame.intervalS.flatMap { dt in desk.frame.startS.map { $0 + dt * c.crossingSample } }
        let label = time.map { compact($0, "s", digits: 6) } ?? String(desk.frame.first + c.first)
        return [String(c.index + 1), label, compact(c.frequencyHz, "Hz"), timeValue(c.periodS, c.periodSamples),
                timeValue(c.highS, c.highSamples), timeValue(c.lowS, c.lowSamples), compact(c.dutyPercent, "%"),
                c.issues.isEmpty ? "OK" : c.issues.map { issues[$0] ?? $0 }.joined(separator: " · ")]
    }

    private func hitList(_ e: EyeReport) -> some View {
        VStack(spacing: 6) {
            columns(["#", desk.frame.intervalS == nil ? "源点号" : "起始时间", "点数", "最小值", "最大值", "操作"],
                    color: DeskColor.muted, header: true)
            DeskDivider()
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(e.violations.enumerated()), id: \.element.first) { i, v in
                        Button { desk.showSignalInTime(v.first, v.count) } label: {
                            columns([String(e.offset + i + 1), desk.xValue(v.first), String(v.count),
                                     compact(v.minimum, unit), compact(v.maximum, unit), "定位到时域 →"], color: DeskColor.amber)
                                .background(i % 2 == 0 ? Color.clear : Color.white.opacity(0.025))
                        }
                    }
                }
            }.buttonStyle(.plain).disabled(desk.locked).id(e.offset)
        }
    }

    private func columns(_ labels: [String], color: Color, header: Bool = false) -> some View {
        HStack(spacing: 9) {
            ForEach(labels.indices, id: \.self) { k in
                let accent = k == labels.count - 1 || (k == 6 && labels.count == 8)
                Text(labels[k]).lineLimit(1).minimumScaleFactor(0.78)
                    .foregroundStyle(header || k == 0 ? DeskColor.muted : accent ? color : DeskColor.ink)
                    .frame(minWidth: k == 1 ? 89 : k == labels.count - 1 ? 94 : 0,
                           maxWidth: k == 0 ? 44 : .infinity, alignment: k == 0 ? .trailing : .leading)
            }
        }.padding(.horizontal, 5).frame(height: header ? 16 : 23)
            .font(header ? .system(size: 11) : mono(11.5)).contentShape(Rectangle())
    }

    private func metrics(_ r: IntegrityReport) -> some View {
        HStack(alignment: .top, spacing: 15) {
            VStack(spacing: 11) {
                readout("上升时间", timeValue(r.rising.durationS?.mean, r.rising.durationSamples?.mean))
                readout("下降时间", timeValue(r.falling.durationS?.mean, r.falling.durationSamples?.mean))
                readout("高电平过冲", compact(r.overshootPercent, "%"))
                readout("低电平下冲", compact(r.undershootPercent, "%"))
                readout("电平摆幅", compact(r.swing, unit))
            }
            DeskDivider(vertical: true)
            VStack(spacing: 11) {
                readout("高电平 σ", compact(r.nearHigh?.sigma, unit))
                readout("低电平 σ", compact(r.nearLow?.sigma, unit))
                readout("上升压摆率", compact(r.rising.slewPerSecond?.mean, unit + "/s"))
                readout("下降压摆率", compact(r.falling.slewPerSecond?.mean, unit + "/s"))
                if let e = r.eye {
                    readout("抖动峰峰值", e.jitterPeakToPeakS.map { compact($0, "s") } ?? compact(e.jitterPeakToPeakUI, "UI"))
                } else { readout("不完整边沿", String(r.incompleteEdges)) }
            }
            DeskDivider(vertical: true)
            if let eye = r.eye { histogram(eye) }
            else {
                VStack(alignment: .leading, spacing: 10) {
                    Label("眼图暂不可用", systemImage: "info.circle").foregroundStyle(DeskColor.amber)
                    DeskHint(r.warnings.last ?? "请选择双电平信号。")
                    Button("载入 PRBS7 示例") { desk.showSignalDemo(.integrity) }.disabled(desk.locked)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(.top, 9).frame(maxHeight: .infinity, alignment: .top)
    }

    private func readout(_ title: String, _ value: String) -> some View {
        HStack(spacing: 5) {
            Text(title).foregroundStyle(DeskColor.muted).font(.system(size: 12))
            Spacer(minLength: 3)
            Text(value).font(mono(12.5, .medium)).textSelection(.enabled)
        }.lineLimit(1).minimumScaleFactor(0.8).frame(height: 17)
    }

    private func histogram(_ e: EyeReport) -> some View {
        let counts = e.tieHistogram, largest = max(1, counts.max() ?? 0)
        let peak = max(abs(e.tieUI.minimum), abs(e.tieUI.maximum))
        let radius = min(32, max(4, Int(ceil(peak * 64)) + 1))
        let scale = compact(Double(radius) / 64)
        return VStack(spacing: 9) {
            HStack {
                Text("TIE 分布").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("σ " + compact(e.tieUI.sigma, "UI")).foregroundStyle(DeskColor.accent).font(mono(11))
            }
            Canvas { c, size in
                let step = size.width / Double(2 * radius)
                for j in 0..<(2 * radius) {
                    let height = size.height * Double(counts[32 - radius + j]) / Double(largest)
                    let bar = CGRect(x: Double(j) * step, y: size.height - height, width: max(1, step - 2), height: height)
                    c.fill(Path(bar), with: .color(DeskColor.accent.opacity(0.86)))
                }
                var baseline = Path()
                baseline.move(to: CGPoint(x: 0, y: size.height))
                baseline.addLine(to: CGPoint(x: size.width, y: size.height))
                c.stroke(baseline, with: .color(DeskColor.muted))
            }.frame(height: 81)
            HStack { Text("−" + scale); Spacer(); Text("0 UI"); Spacer(); Text("+" + scale) }
                .font(mono(10)).foregroundStyle(DeskColor.muted)
        }.frame(maxWidth: .infinity)
    }
}
