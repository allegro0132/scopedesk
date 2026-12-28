import Darwin
import Foundation

/// Fixed signed host and argument shapes. No shell, output path, executable
/// override, inherited stdin, or automatic retry of a hardware operation.
enum ScopeHost {
    static let executable = DeskHostIdentity.executable

    static func accepts(_ arguments: [String]) -> Bool {
        if arguments == ["status"] { return true }
        if arguments.count == 2, ["single-a", "single-b"].contains(arguments[0]) {
            let id = arguments[1]
            guard id.hasPrefix("0x"), id.utf8.count <= 18,
                  let n = UInt64(id.dropFirst(2), radix: 16), n > 0 else { return false }
            return id == "0x" + String(n, radix: 16)
        }
        guard arguments.count >= 2 else { return false }
        return ScopeCacheKind.allCases.contains { (try? $0.arguments(card: arguments[1])) == arguments }
    }

    static func run(_ arguments: [String]) throws -> Data {
        guard accepts(arguments) else { throw ScopeError(L("Unsupported host command or target.")) }
        #if PXIE_NATIVE_DESK
        return try SD200Native.read(arguments)
        #elseif os(macOS)
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ScopeError(L("Could not find /Applications/PXIeHost.app. Check the host installation."))
        }
        let task = Process()
        task.executableURL = executable
        task.arguments = arguments
        return try collect(task)
        #else
        throw ScopeError(L("This build opens recordings and examples only."))
        #endif
    }

    #if os(macOS)
    /// Drain both pipes concurrently, with bounded output and wall time. The
    /// process is prepared by run() or by a self-contained pipe test.
    static func collect(_ task: Process, timeout: Double = 10, interrupt: () -> Bool = { false }) throws -> Data {
        let pipes = [Pipe(), Pipe()]
        let finished = DispatchSemaphore(value: 0)
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipes[0]
        task.standardError = pipes[1]
        task.terminationHandler = { _ in finished.signal() }
        try task.run()
        defer {
            if task.isRunning { task.terminate() }
            for pipe in pipes { try? pipe.fileHandleForReading.close() }
        }
        var fds = pipes.map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var streams = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let deadline = DispatchTime.now() + timeout
        let expired = ScopeError(L("The host timed out. Check the card status before trying again. No automatic retry was made."))
        var interrupted = false
        while fds.contains(where: { $0.fd >= 0 }) {
            if !interrupted && interrupt() && task.isRunning {
                task.interrupt()
                interrupted = true
            }
            guard DispatchTime.now() < deadline else { throw expired }
            let ready = fds.withUnsafeMutableBufferPointer { Darwin.poll($0.baseAddress, nfds_t($0.count), 100) }
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { throw ScopeError(L("Could not read the host response.")) }
            for i in fds.indices where fds[i].fd >= 0 && fds[i].revents != 0 {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fds[i].fd, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count >= 0, streams[i].count + count <= 1_048_576 else {
                    throw ScopeError(L("The host response is invalid or exceeds 1 MiB."))
                }
                if count == 0 { fds[i].fd = -1 }
                else { streams[i].append(contentsOf: buffer.prefix(count)) }
            }
        }
        guard finished.wait(timeout: deadline) == .success else { throw expired }
        let code = task.terminationStatus
        let diagnostic = task.arguments == ["status"] && [2, 3, 4].contains(code)
        guard task.terminationReason == .exit, code == 0 || diagnostic, !streams[0].isEmpty else {
            let error = String(decoding: streams[1].prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ScopeError(error.isEmpty ? L("The host returned no valid record (exit code {0}).", code) : error)
        }
        return streams[0]
    }
    #endif
}
