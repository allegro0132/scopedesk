import Foundation
import SystemExtensions

final class ExtensionRequest: NSObject, OSSystemExtensionRequestDelegate {
    private(set) var restartRequired = false
    private(set) var extensionNotFound = false
    private let update: (String, Int32?) -> Void

    init(update: @escaping (String, Int32?) -> Void) { self.update = update }

    func submit(activate: Bool) {
        guard let id = Bundle.main.bundleIdentifier else {
            update("Run the signed app in /Applications", 1)
            return
        }
        let identifier = id + ".probe"
        let request = activate
            ? OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: identifier, queue: .main)
            : OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: identifier, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension old: OSSystemExtensionProperties,
                 withExtension new: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        guard let current = Int(old.bundleVersion), let incoming = Int(new.bundleVersion),
              incoming >= current else { return .cancel }
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        update("Approve the driver in System Settings → General → Login Items → Extensions → By Category → Driver Extensions.", nil)
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        restartRequired = result != .completed
        update(result == .completed ? "Extension request completed. Use status to confirm both driver bindings." : "The system reports that a restart is required. Check again with status.", 0)
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        let nsError = error as NSError
        extensionNotFound = nsError.domain == OSSystemExtensionErrorDomain &&
            nsError.code == OSSystemExtensionError.Code.extensionNotFound.rawValue
        update(String(describing: nsError), 1)
    }
}
