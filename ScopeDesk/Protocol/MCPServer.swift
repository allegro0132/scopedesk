import Foundation
import Darwin

/// One client per process. Process requests serially so that frame handles,
/// cache eviction and writes to stdout are ordered, with pipe backpressure.
struct MCPServer {
    typealias Object = [String: Any]
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private static let lineLimit = 64 * 1024
    private static let resultLimit = 1024 * 1024
    private let tools: [Object]
    private let mirrorText: Bool
    private let call: (String, Object) throws -> Object

    /// The handler validates the arguments of each tool against its advertised
    /// schema. ScopeError messages are intended for clients, other errors are not.
    init(tools: [Object], mirrorText: Bool = false,
         call: @escaping (String, Object) throws -> Object) {
        self.tools = tools
        self.mirrorText = mirrorText
        self.call = call
    }

    private struct Session {
        var version: String?
        var ready = false
        var structured: Bool { version == "2025-11-25" || version == "2025-06-18" }
    }

    /// Use read(2) so a short request on an open pipe is handled immediately.
    /// Discard overlong lines through their delimiter, then resume normally.
    func run(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) throws {
        guard JSONSerialization.isValidJSONObject(tools) else { throw ScopeError(L("Invalid tool catalog")) }
        // A client can close its read end while a measurement is in progress.
        // Handle EPIPE locally, without changing the process signal handler.
        let fd = output.fileDescriptor
        let restore = fcntl(fd, F_GETNOSIGPIPE) == 0 && fcntl(fd, F_SETNOSIGPIPE, 1) == 0
        defer { if restore { _ = fcntl(fd, F_SETNOSIGPIPE, 0) } }
        var session = Session()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var line = Data()
        var overlong = false
        func flush() throws -> Bool {
            defer { line.removeAll(keepingCapacity: true); overlong = false }
            return try autoreleasepool {
                let response: Any?
                if overlong {
                    response = failure(-32600, "Request exceeds 64 KiB")
                } else {
                    guard !line.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) else { return true }
                    response = receive(line, session: &session)
                }
                guard let response else { return true }
                var bytes = try JSONSerialization.data(withJSONObject: response, options: .withoutEscapingSlashes)
                bytes.append(10)
                do { try output.write(contentsOf: bytes) }
                catch {
                    let cause = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError ?? error as NSError
                    if cause.domain == NSPOSIXErrorDomain && cause.code == EPIPE { return false }
                    throw error
                }
                return true
            }
        }
        while true {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(input.fileDescriptor, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if n == 0 {
                if overlong || !line.isEmpty { _ = try flush() }
                return
            }
            var start = 0
            while start < n {
                let end = buffer[start..<n].firstIndex(of: 10) ?? n
                if !overlong {
                    if line.count + (end - start) > Self.lineLimit { overlong = true }
                    else { line.append(contentsOf: buffer[start..<end]) }
                }
                if end < n, try !flush() { return }
                start = end + 1
            }
        }
    }

    /// Foundation also accepts UTF-16/32 and trailing commas. Exclude both
    /// before dispatching a tool, without rejecting commas in quoted strings.
    private func validLine(_ line: Data) -> Bool {
        guard String(data: line, encoding: .utf8) != nil else { return false }
        var quoted = false, escaped = false, comma = false
        for byte in line {
            if byte == 0 { return false }
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
            } else if byte != 32, byte != 9, byte != 13 {
                if comma && (byte == 125 || byte == 93) { return false }
                comma = byte == 44
                quoted = byte == 34
            }
        }
        return true
    }

    private func receive(_ line: Data, session: inout Session) -> Any? {
        guard validLine(line),
              let message = try? JSONSerialization.jsonObject(with: line, options: .fragmentsAllowed)
        else { return failure(-32700, "Parse error") }

        // Only the March revision requires receiving batches. Cap the number
        // of retained replies as well as the byte size of each individual one.
        if session.version == "2025-03-26", let requests = message as? [Any] {
            guard (1...8).contains(requests.count) else { return failure(-32600, "Expected 1 to 8 requests") }
            let replies = requests.compactMap { dispatch($0, session: &session) }
            return replies.isEmpty ? nil : replies
        }
        return dispatch(message, session: &session)
    }

    private func failure(_ code: Int, _ message: String, id: Any? = nil) -> Object {
        var response: Object = ["jsonrpc": "2.0", "error": ["code": code, "message": L(message)]]
        response["id"] = id
        return response
    }

    private func dispatch(_ message: Any, session: inout Session) -> Object? {
        guard let request = message as? Object else { return failure(-32600, "Invalid Request") }
        // This server never originates requests. Do not answer a response.
        if request["method"] == nil, request["result"] != nil || request["error"] != nil { return nil }
        let requestID = request["id"]
        if let number = requestID as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), number is Int || number is UInt64 else {
                return failure(-32600, "Expected a string or integer id")
            }
        } else if requestID != nil && !(requestID is String) {
            return failure(-32600, "Expected a string or integer id")
        }
        guard request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String,
              request["result"] == nil, request["error"] == nil else {
            return failure(-32600, "Invalid Request", id: requestID)
        }
        let params = (request["params"] ?? Object()) as? Object
        guard let id = requestID else {
            if method == "notifications/initialized", session.version != nil, params != nil {
                session.ready = true
            }
            // Never invoke a tool in response to a notification.
            return nil
        }
        func success(_ result: Object) -> Object { ["jsonrpc": "2.0", "id": id, "result": result] }
        func invalid(_ text: String) -> Object { failure(-32602, text, id: id) }
        guard let params else { return invalid("Expected an object for params") }
        if method == "ping" { return success([:]) }
        if method == "initialize" {
            guard session.version == nil else { return failure(-32600, "Already initialized", id: id) }
            guard let requested = params["protocolVersion"] as? String, !requested.isEmpty,
                  params["capabilities"] is Object, let client = params["clientInfo"] as? Object,
                  client["name"] is String, client["version"] is String else {
                return invalid("Expected protocolVersion, capabilities and clientInfo with name and version")
            }
            let version = Self.versions.contains(requested) ? requested : Self.versions[0]
            session.version = version
            return success(["protocolVersion": version, "capabilities": ["tools": ["listChanged": false]],
                            "serverInfo": ["name": "scopedesk", "version": "1.0.0"]])
        }
        guard session.ready else { return failure(-32002, "Server not initialized", id: id) }
        switch method {
        case "tools/list":
            guard params["cursor"] == nil else { return invalid("Invalid cursor, all tools fit on one page") }
            if session.version == "2025-11-25" { return success(["tools": tools]) }
            let legacy = tools.map { tool in
                var item = tool
                item["icons"] = nil
                item["execution"] = nil
                if !session.structured { item["title"] = nil; item["outputSchema"] = nil }
                if session.version == "2024-11-05" { item["annotations"] = nil }
                return item
            }
            return success(["tools": legacy])
        case "tools/call":
            guard let name = params["name"] as? String,
                  tools.contains(where: { $0["name"] as? String == name }) else {
                return invalid("Unknown tool. See tools/list for supported names")
            }
            guard let arguments = (params["arguments"] ?? Object()) as? Object else {
                return invalid("Expected an object for arguments")
            }
            guard params["task"] == nil else { return invalid("Tasks are not supported") }
            do {
                let value = try call(name, arguments)
                guard JSONSerialization.isValidJSONObject(value) else {
                    return failure(-32603, "Invalid tool output", id: id)
                }
                let encoded = try JSONSerialization.data(withJSONObject: value, options: .withoutEscapingSlashes)
                guard encoded.count <= Self.resultLimit else {
                    throw ScopeError(L("Result exceeds 1 MiB. Request a smaller window or fewer channels."))
                }
                var result = Object()
                if session.structured { result["structuredContent"] = value }
                let text: String
                if session.structured && !mirrorText && encoded.count > 1024 {
                    text = try summary(value, name: name, bytes: encoded.count)
                } else {
                    text = String(decoding: encoded, as: UTF8.self)
                }
                result["content"] = [["type": "text", "text": text]]
                result["isError"] = false
                return success(result)
            } catch let error as ScopeError {
                return success(["isError": true, "content": [["type": "text",
                               "text": String(error.scopeDescription.prefix(2048))]]])
            } catch {
                return failure(-32603, "Internal tool error", id: id)
            }
        default:
            return failure(-32601, "Method not found", id: id)
        }
    }

    /// Avoid duplicating sample arrays in modern clients' context windows.
    /// Retain enough context to identify the response in text-only logs.
    private func summary(_ value: Object, name: String, bytes: Int) throws -> String {
        var brief: Object = ["tool": name, "data": "structuredContent", "bytes": bytes]
        for key in ["frameId", "first", "count", "channel", "unit", "total", "next", "channels",
                    "protocol", "baud", "dataBaud", "errorCount", "firstErrorOffset"] {
            if let scalar = value[key] as? NSNumber { brief[key] = scalar }
            else if let text = value[key] as? String, text.utf8.count <= 96 { brief[key] = text }
            else if let names = value[key] as? [String], names.count <= 8,
                    names.allSatisfy({ $0.utf8.count <= 16 }) { brief[key] = names }
        }
        let data = try JSONSerialization.data(withJSONObject: brief, options: .withoutEscapingSlashes)
        return String(decoding: data, as: UTF8.self)
    }
}
