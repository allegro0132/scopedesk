import SwiftUI

struct PadConnectionSheet: View {
    @ObservedObject var owner: DeskModel
    @Environment(\.dismiss) private var dismiss
    @State private var report: PadConnectionReport?
    @State private var revision=0
    @State private var share:PadShare?
    @State private var error:String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("iPad Pro → TB3 → TB2 → PXIe-8379",systemImage:"bolt.fill")
                        .foregroundStyle(DeskColor.accent)
                    if let report {
                        Text(detail(report)).font(.subheadline).foregroundStyle(DeskColor.muted)
                    } else {ProgressView(L("Checking…"))}
                }
                if let report {
                    Section("PCIe") {
                        count("PXIe-8379",report.visibleControllers,1)
                        count("PXIe-5160",report.visibleDigitizers,2)
                        count(L("Ports on the same switch"),report.inventoryReadable ? report.routed:nil,3)
                        count(L("Other devices"),report.otherTunnelFunctions,0)
                    }
                    if !report.ports.isEmpty {
                        ForEach([2,3],id:\.self) {port in
                            Section(port==2 ? "P2 · A":"P3 · B") {
                                if let node=report.digitizer(port) {
                                    reading("PCIe",node.link,node.linkOK)
                                    reading("BAR0",node.barBytes.map {ByteCountFormatter.string(
                                        fromByteCount:Int64($0),countStyle:.memory)},node.barOK)
                                    reading("PXIeProbe",node.driver.map {"v\($0)"},node.driverOK(capture:report.captureBuild))
                                } else {
                                    Text(L("Not detected")).foregroundStyle(DeskColor.muted)
                                }
                            }
                        }
                    }
                    Section("DriverKit") {
                        #if targetEnvironment(simulator)
                        Text(L("Live acquisition requires a physical iPad Pro.")).foregroundStyle(DeskColor.muted)
                        #else
                        LabeledContent(report.captureBuild ? L("Acquisition driver"):L("Read-only driver"),
                                       value:"v\(report.expectedDriver)")
                        count("PXIeProbe",report.probeServices,2)
                        if let visible=report.commonEndpointVisible {
                            count(L("Shared Thunderbolt endpoint"),visible ? 1:0,1)
                        }
                        #endif
                    }
                    Section {
                        Button {revision+=1} label:{Label(L("Check again"),systemImage:"arrow.clockwise")}
                        #if !targetEnvironment(simulator)
                        Button {
                            do {share=PadShare(url:try report.export())}
                            catch {self.error=error.scopeDescription}
                        } label:{Label(L("Export connection report"),systemImage:"square.and.arrow.up")}
                        #endif
                        if let error {Text(error).foregroundStyle(DeskColor.amber)}
                    } footer:{
                        Text(L("Read-only check. No serial numbers, PCI addresses or samples are included."))
                    }
                }
            }
            .navigationTitle(L("Check connection")).navigationBarTitleDisplayMode(.inline)
            .toolbar {Button(L("Done")) {dismiss()}.accessibilityIdentifier("pad.diagnostics.done")}
        }
        .task(id:revision) {
            error=nil
            report=nil
            let last=owner.devices.observation
            let measurement=await Task.detached {PadConnectionReport.measure(last)}.value
            if !Task.isCancelled {report=measurement}
        }
        .sheet(item:$share) {PadShareView(item:$0)}
    }

    private func detail(_ report:PadConnectionReport) -> String {
        #if targetEnvironment(simulator)
        return L("Simulator · offline")
        #else
        switch report.result {
        case .unavailable: return L("iPadOS did not return a PCIe inventory. Check driver permissions and reconnect.")
        case .noDevices: return L("No NI device visible. Check chassis power, the Thunderbolt 2 cable and the adapter. This adapter path is unverified on iPad Pro.")
        case .route: return L("A device or driver is visible, but the complete PCIe route to the chassis is missing. Check ports 2, 3 and 4.")
        case .unsupported: return DeskDeviceState.unsupported.explanation
        case .resources: return DeskDeviceState.resources.explanation
        case .service: return DeskDeviceState.noService.explanation
        case .conflict: return L("Unexpected devices on the PXIe backplane. Check the chassis layout.")
        case .changed: return DeskDeviceState.interrupted.explanation
        case .identity: return L("iPadOS did not expose the Thunderbolt endpoint identity. The chassis cannot be bound.")
        case .survey: return L("Export this iPad’s port map for the chassis-bound acquisition build.")
        case .inventory: return owner.devices.state.explanation
        }
        #endif
    }

    private func count(_ label:String,_ actual:Int?,_ target:Int) -> some View {
        reading(label,actual.map {target==0 ? "\($0)":"\($0) / \(target)"},actual==target)
    }

    private func reading(_ label:String,_ actual:String?,_ ok:Bool) -> some View {
        LabeledContent(label) {
            if let actual {
                HStack {
                    Text(verbatim:actual).monospacedDigit()
                    Image(systemName:ok ? "checkmark.circle":"exclamationmark.circle")
                }.foregroundStyle(ok ? DeskColor.accent:DeskColor.amber)
            } else {Text(verbatim:"—").foregroundStyle(DeskColor.muted)}
        }
    }
}
