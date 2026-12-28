import Foundation

/// Stop is asynchronous. Returning to the foreground must not let an old
/// initialization sequence open its next user client. Existing clients may
/// finish their current command, release DMA and close unconditionally.
final class PadDriverAccess: @unchecked Sendable {
    static let shared=PadDriverAccess()
    private let lock=NSLock()
    private var foreground=false
    private var operating=false
    private var interrupted=false

    func setForeground(_ value:Bool) {
        lock.withLock {
            foreground=value
            if !value && operating {interrupted=true}
        }
    }

    func requireNewClient() throws {
        try lock.withLock {
            guard foreground && !interrupted else {throw SD200Plan.changed}
        }
    }

    /// Called inside SD200Native's exclusive gate. The lock here only
    /// protects the flags, so a background notification never waits for I/O.
    func perform<T>(_ work:() throws -> T) throws -> T {
        try lock.withLock {
            guard foreground,!operating else {throw SD200Plan.changed}
            operating=true
            interrupted=false
        }
        defer {lock.withLock {operating=false;interrupted=false}}
        return try work()
    }
}
