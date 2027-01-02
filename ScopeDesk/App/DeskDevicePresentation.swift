import SwiftUI

extension DeskDeviceState {
    var title: String {
        switch self {
        case .idle: return L("Discover instruments")
        case .searching: return L("Searching…")
        case .verifying: return L("Reconnecting…")
        case .paused: return L("Disconnected")
        case .empty: return L("No instruments")
        case .controller: return L("Controller detected")
        case .missingController: return L("Controller missing")
        case .single: return L("One digitizer detected")
        #if PXIE_NATIVE_DESK && os(macOS)
        case .modules: return L("Chassis modules")
        #endif
        case .unsupported: return L("Inventory only")
        case .ambiguous: return L("Check chassis layout")
        case .resources: return L("PCIe link unavailable")
        case .hostMissing: return L("Install ScopeDesk")
        case .hostInvalid: return L("Signature check failed")
        case .noService: return L("Driver unavailable")
        case .incompatible: return L("Driver version mismatch")
        case .changed: return L("Binding changed")
        case .interrupted: return L("Connection changed")
        case .accessDenied: return L("Driver handshake failed")
        case .fault: return L("Device check failed")
        case .cold: return L("Connected · setup required")
        case .ready: return L("Connected · ready")
        #if os(iOS)
        case .hostContinuation: return L("Clock check pending")
        #else
        case .hostContinuation: return L("Connected · continue in PXIeHost")
        #endif
        case .finished: return L("Connected · session complete")
        }
    }

    var explanation: String {
        switch self {
        #if os(iOS)
        case .idle: return L("Connect the chassis to this iPad or scan again.")
        #else
        case .idle: return L("Connect the chassis to this Mac or scan again.")
        #endif
        case .searching: return L("Checking the Thunderbolt link and PCI services.")
        case .verifying: return L("Rechecking both cards before enabling hardware operations.")
        case .paused: return L("Automatic connection is off. Connect once or enable automatic discovery.")
        case .empty: return L("Check chassis power and the Thunderbolt cable. ScopeDesk will detect the chassis when it appears.")
        case .controller: return L("The PXIe-8379 is online. No compatible digitizers have appeared on its backplane.")
        case .missingController: return L("A digitizer is visible, but the PCI route to the PXIe-8379 could not be confirmed.")
        #if PXIE_NATIVE_DESK && os(macOS)
        case .single,.modules: return L("Open Groups to check individual modules or use one digitizer on its own.")
        #else
        case .single: return L("The current driver needs two dual-input PXIe-5160 modules on ports 2 and 3.")
        #endif
        case .unsupported: return L("This model or revision is outside the two-channel 5160 acquisition profile.")
        case .ambiguous: return L("The controller and both digitizers must have distinct addresses and share one PCIe switch.")
        #if os(iOS)
        case .resources: return L("Check both Gen1 ×4 links and the PCI resources assigned by iPadOS.")
        case .hostMissing, .hostInvalid: return L("Check the signing team and both iPad provisioning profiles.")
        case .noService: return L("Enable ScopeDesk in Settings → General → Drivers, then reconnect the chassis.")
        #else
        case .resources: return L("Check both Gen1 ×4 links and the PCI resources assigned by macOS.")
        case .hostMissing: return L("Install the signed ScopeDesk app in Applications to connect the driver.")
        case .hostInvalid: return L("Check the installed host, its signature and the development team.")
        case .noService: return L("Enable ScopeDesk (PXIeProbe) in System Settings → General → Login Items → Extensions → By Category → Driver Extensions.")
        #endif
        case .incompatible: return L("The active services must match this version of ScopeDesk. Check the version on each card.")
        case .changed: return L("The driver could not verify the chassis, port or current PCI identity. Refresh after the correct driver attaches.")
        case .interrupted: return L("The device list changed during verification. Scan again once the connection is stable.")
        case .accessDenied: return L("ScopeDesk could not verify access to both driver instances. Check the signed host before reconnecting.")
        case .fault: return L("Inspect the driver report before continuing. Hardware operations are disabled.")
        case .cold: return L("Both driver connections passed. Disconnect signal, probe, trigger and external clock cables before initializing.")
        case .ready: return L("Select a mode to see the operations available in this driver session.")
        #if os(iOS)
        case .hostContinuation: return L("Finish the existing clock check before starting a new capture.")
        #else
        case .hostContinuation: return L("Open the signed PXIeHost app to continue the clock check in its built-in ScopeDesk.")
        #endif
        case .finished: return L("Open the saved data to review this session. The driver has no further operations available.")
        }
    }

    var tint: Color {
        if linked { return DeskColor.accent }
        switch self {
        case .idle, .paused, .empty, .searching, .verifying: return DeskColor.muted
        default: return DeskColor.amber
        }
    }
}

struct DeskDriverLabel: View {
    let card: InstrumentStatus.Card
    var missing: String = L("No service")
    @State private var resolved: (service: UInt64, build: String)?

    var body: some View {
        if let api = card.probe["ProbeVersion"] {
            #if os(macOS)
            let build = resolved?.service == card.serviceID ? resolved?.build : nil
            Text(L("Driver build {0} · Interface {1}", build ?? L("Unknown"), deskContract(api)))
                .task(id: card.serviceID) {
                    resolved = nil
                    guard let id = card.serviceID, let value = await DeskDriverBuild.shared.lookup(id),
                          !Task.isCancelled else { return }
                    resolved = (id, value)
                }
            #else
            Text(L("Interface {0}", deskContract(api)))
            #endif
        } else {
            Text(missing)
        }
    }
}
