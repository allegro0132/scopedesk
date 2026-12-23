import Foundation
import SystemExtensions

final class ExtensionRequest: NSObject, OSSystemExtensionRequestDelegate {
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
        .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        update("Approve the driver in System Settings → General → Login Items & Extensions.", nil)
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        update(result == .completed ? "Extension request completed. Use status to confirm both driver bindings." : "The system reports that a restart is required. Check again with status.", 0)
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        update(String(describing: error as NSError), 1)
    }
}
